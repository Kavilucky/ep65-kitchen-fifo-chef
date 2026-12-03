-- Эп. 65: сроки годности, очередь списания и остатки кухни и бара.
-- Все продукты, партии, количества и даты ниже выдуманы (пример).
-- Шаблон НЕ заказывает у поставщика и не заменяет санитарный контроль: этикетку и продукт проверяет человек.
-- «Осталось дней» = срок годности минус сегодняшняя дата (часовой пояс задаётся PGTZ).
-- 0 и меньше: партия считается просроченной и не принимается никем (консервативное правило шаблона).
-- 1-2 дня: приёмка стоит, решает только шеф-повар. 3 и больше: принимается.

CREATE TABLE products (
  sku        text PRIMARY KEY CHECK (sku ~ '^[A-Z0-9-]{3,32}$'),
  name       text NOT NULL,
  min_days   int NOT NULL DEFAULT 3 CHECK (min_days BETWEEN 1 AND 60),    -- меньше: нужна кнопка шефа
  near_days  int NOT NULL DEFAULT 7 CHECK (near_days BETWEEN 1 AND 90)    -- «близкий срок» в другой зоне
);

CREATE TABLE batches (
  id          bigserial PRIMARY KEY,
  sku         text NOT NULL REFERENCES products(sku),
  zone        text NOT NULL CHECK (zone IN ('kitchen', 'bar')),
  qty         int NOT NULL CHECK (qty >= 0),
  expires_on  date NOT NULL,
  arrived_on  date NOT NULL DEFAULT current_date,
  chef_risk   boolean NOT NULL DEFAULT false,     -- принята кнопкой шефа под его ответственность
  written_off int NOT NULL DEFAULT 0
);
-- Очередь выдачи: сначала то, что истекает раньше (FEFO), при равном сроке то, что пришло раньше.
CREATE INDEX batches_fefo ON batches (sku, zone, expires_on, arrived_on, id) WHERE qty > 0;

CREATE TABLE intakes (
  id          bigserial PRIMARY KEY,
  sku         text NOT NULL REFERENCES products(sku),
  zone        text NOT NULL CHECK (zone IN ('kitchen', 'bar')),
  qty         int NOT NULL CHECK (qty BETWEEN 1 AND 10000),
  status      text NOT NULL DEFAULT 'NEED_PHOTO'
              CHECK (status IN ('NEED_PHOTO', 'ACCEPTED', 'HOLD_UNREADABLE', 'HOLD_SHORT', 'REJECTED_EXPIRED', 'RETURNED')),
  made_on     date,
  expires_on  date,
  file_id     text NOT NULL DEFAULT '',           -- идентификатор фото в Telegram
  created_by  bigint NOT NULL,
  decided_by  bigint,
  batch_id    bigint REFERENCES batches(id),
  created_at  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE order_checks (
  id          bigserial PRIMARY KEY,
  sku         text NOT NULL REFERENCES products(sku),
  zone        text NOT NULL CHECK (zone IN ('kitchen', 'bar')),    -- куда хотят заказать
  qty         int NOT NULL CHECK (qty BETWEEN 1 AND 10000),
  move_qty    int NOT NULL DEFAULT 0,                              -- сколько предложено переместить
  status      text NOT NULL CHECK (status IN ('ORDER_OK', 'PAUSED', 'MOVED', 'KEPT')),
  created_by  bigint NOT NULL,
  decided_by  bigint,
  created_at  timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE events (
  id          bigserial PRIMARY KEY,
  event       text NOT NULL,
  sku         text NOT NULL DEFAULT '',
  detail      text NOT NULL DEFAULT '',
  actor       bigint NOT NULL,
  created_at  timestamptz NOT NULL DEFAULT now()
);

CREATE FUNCTION intake_json(p_id bigint) RETURNS jsonb LANGUAGE sql STABLE AS $$
  SELECT jsonb_build_object('ok', true, 'intake_id', i.id, 'sku', i.sku, 'product', p.name, 'zone', i.zone, 'qty', i.qty,
    'status', i.status, 'expires', to_char(i.expires_on, 'DD.MM.YYYY'), 'days_left', i.expires_on - current_date, 'min_days', p.min_days)
  FROM intakes i JOIN products p ON p.sku = i.sku WHERE i.id = p_id
$$;

-- Начать приёмку: партия не попадает в остатки, пока дата не проверена.
CREATE FUNCTION open_intake(p_sku text, p_qty int, p_zone text, p_actor bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_id bigint;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM products WHERE sku = upper(p_sku)) THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'такого артикула нет в справочнике');
  END IF;
  INSERT INTO intakes (sku, zone, qty, created_by) VALUES (upper(p_sku), p_zone, p_qty, p_actor) RETURNING id INTO v_id;
  INSERT INTO events (event, sku, detail, actor) VALUES ('INTAKE_OPEN', upper(p_sku), 'приёмка ' || v_id, p_actor);
  RETURN intake_json(v_id);
END $$;

-- Единое правило срока. Вызывается и после чтения фото, и после даты, введённой шефом.
CREATE FUNCTION apply_date(p_id bigint, p_expires date, p_actor bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE i intakes%ROWTYPE; p products%ROWTYPE; v_days int; v_status text; v_batch bigint;
BEGIN
  SELECT * INTO i FROM intakes WHERE id = p_id FOR UPDATE;
  SELECT * INTO p FROM products WHERE sku = i.sku;
  v_days := p_expires - current_date;
  IF p_expires IS NULL THEN v_status := 'HOLD_UNREADABLE';
  ELSIF v_days <= 0 THEN v_status := 'REJECTED_EXPIRED';
  ELSIF v_days < p.min_days THEN v_status := 'HOLD_SHORT';
  ELSE
    v_status := 'ACCEPTED';
    INSERT INTO batches (sku, zone, qty, expires_on) VALUES (i.sku, i.zone, i.qty, p_expires) RETURNING id INTO v_batch;
  END IF;
  UPDATE intakes SET status = v_status, expires_on = p_expires, batch_id = v_batch WHERE id = p_id;
  INSERT INTO events (event, sku, detail, actor)
  VALUES (v_status, i.sku, 'приёмка ' || p_id || coalesce(', срок ' || to_char(p_expires, 'DD.MM.YYYY'), ''), p_actor);
  RETURN intake_json(p_id);
END $$;

-- Результат чтения фото. Пустая дата = «не читается»: гадать нельзя.
CREATE FUNCTION record_label(p_id bigint, p_made text, p_expires text, p_file text, p_actor bigint)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE i intakes%ROWTYPE; v_made date; v_exp date;
BEGIN
  SELECT * INTO i FROM intakes WHERE id = p_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'reason', 'приёмка не найдена'); END IF;
  IF i.status <> 'NEED_PHOTO' THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'приёмка уже в статусе ' || i.status || '; переснять «до нужной даты» нельзя');
  END IF;
  v_made := nullif(p_made, '')::date;
  v_exp := nullif(p_expires, '')::date;
  -- дата изготовления из будущего или позже срока годности: чтению не верим
  IF v_made IS NOT NULL AND (v_made > current_date OR v_made > v_exp) THEN v_exp := NULL; END IF;
  UPDATE intakes SET made_on = v_made, file_id = coalesce(p_file, '') WHERE id = p_id;
  RETURN apply_date(p_id, v_exp, p_actor);
END $$;

-- Шеф смотрит этикетку и накладную глазами и вводит дату. Просроченная всё равно не пройдёт.
CREATE FUNCTION chef_date(p_id bigint, p_expires text, p_chef bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE i intakes%ROWTYPE;
BEGIN
  SELECT * INTO i FROM intakes WHERE id = p_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'reason', 'приёмка не найдена'); END IF;
  IF i.status <> 'HOLD_UNREADABLE' THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'дату вручную вводят только для нечитаемой этикетки, сейчас ' || i.status);
  END IF;
  INSERT INTO events (event, sku, detail, actor) VALUES ('CHEF_DATE', i.sku, 'приёмка ' || p_id || ', ' || p_expires, p_chef);
  RETURN apply_date(p_id, p_expires::date, p_chef);
END $$;

-- Решение шефа. approve: только HOLD_SHORT и только пока срок ещё не вышел. return: вернуть поставщику.
CREATE FUNCTION decide_intake(p_id bigint, p_action text, p_chef bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE i intakes%ROWTYPE; v_batch bigint;
BEGIN
  SELECT * INTO i FROM intakes WHERE id = p_id FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'reason', 'приёмка не найдена'); END IF;
  IF p_action = 'approve' AND i.status = 'HOLD_SHORT' THEN
    IF i.expires_on <= current_date THEN
      UPDATE intakes SET status = 'REJECTED_EXPIRED', decided_by = p_chef WHERE id = p_id;
      INSERT INTO events (event, sku, detail, actor) VALUES ('REJECTED_EXPIRED', i.sku, 'приёмка ' || p_id || ': срок вышел до решения', p_chef);
      RETURN intake_json(p_id);
    END IF;
    INSERT INTO batches (sku, zone, qty, expires_on, chef_risk) VALUES (i.sku, i.zone, i.qty, i.expires_on, true) RETURNING id INTO v_batch;
    UPDATE intakes SET status = 'ACCEPTED', decided_by = p_chef, batch_id = v_batch WHERE id = p_id;
    INSERT INTO events (event, sku, detail, actor) VALUES ('CHEF_APPROVE', i.sku, 'приёмка ' || p_id, p_chef);
  ELSIF p_action = 'return' AND i.status IN ('NEED_PHOTO', 'HOLD_UNREADABLE', 'HOLD_SHORT') THEN
    UPDATE intakes SET status = 'RETURNED', decided_by = p_chef WHERE id = p_id;
    INSERT INTO events (event, sku, detail, actor) VALUES ('RETURNED', i.sku, 'приёмка ' || p_id, p_chef);
  ELSE
    RETURN jsonb_build_object('ok', false, 'reason', 'действие «' || p_action || '» недоступно в статусе ' || i.status);
  END IF;
  RETURN intake_json(p_id);
END $$;

-- Что брать первым. Просроченные партии в очередь не входят, они перечисляются отдельно.
CREATE FUNCTION next_batches(p_sku text, p_zone text) RETURNS jsonb LANGUAGE sql STABLE AS $$
  SELECT jsonb_build_object('ok', true, 'sku', upper(p_sku), 'zone', p_zone,
    'queue', coalesce(jsonb_agg(jsonb_build_object('batch_id', id, 'qty', qty, 'expires', to_char(expires_on, 'DD.MM'), 'days_left', expires_on - current_date)
             ORDER BY expires_on, arrived_on, id) FILTER (WHERE expires_on > current_date), '[]'::jsonb),
    'expired', coalesce(jsonb_agg(id ORDER BY id) FILTER (WHERE expires_on <= current_date), '[]'::jsonb))
  FROM batches WHERE sku = upper(p_sku) AND zone = p_zone AND qty > 0
$$;

-- Расход по очереди. Если годного не хватает, не списывается ничего.
CREATE FUNCTION use_stock(p_sku text, p_zone text, p_qty int, p_actor bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE b record; v_left int := p_qty; v_have int; v_take int; v_plan jsonb := '[]'::jsonb;
BEGIN
  PERFORM 1 FROM batches WHERE sku = upper(p_sku) AND zone = p_zone AND qty > 0 FOR UPDATE;
  SELECT coalesce(sum(qty), 0) INTO v_have FROM batches WHERE sku = upper(p_sku) AND zone = p_zone AND expires_on > current_date;
  IF p_qty < 1 OR v_have < p_qty THEN
    RETURN jsonb_build_object('ok', false, 'reason', 'годного остатка ' || v_have || ', запрошено ' || p_qty);
  END IF;
  FOR b IN SELECT id, qty, expires_on FROM batches
           WHERE sku = upper(p_sku) AND zone = p_zone AND qty > 0 AND expires_on > current_date
           ORDER BY expires_on, arrived_on, id LOOP
    EXIT WHEN v_left = 0;
    v_take := least(b.qty, v_left);
    UPDATE batches SET qty = qty - v_take WHERE id = b.id;
    v_left := v_left - v_take;
    v_plan := v_plan || jsonb_build_object('batch_id', b.id, 'qty', v_take, 'expires', to_char(b.expires_on, 'DD.MM'));
  END LOOP;
  INSERT INTO events (event, sku, detail, actor) VALUES ('USE', upper(p_sku), p_zone || ': ' || p_qty, p_actor);
  RETURN jsonb_build_object('ok', true, 'sku', upper(p_sku), 'zone', p_zone, 'taken', v_plan);
END $$;

CREATE FUNCTION write_off(p_batch bigint, p_chef bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE b batches%ROWTYPE;
BEGIN
  SELECT * INTO b FROM batches WHERE id = p_batch FOR UPDATE;
  IF NOT FOUND OR b.qty = 0 THEN RETURN jsonb_build_object('ok', false, 'reason', 'партия не найдена или пуста'); END IF;
  UPDATE batches SET written_off = written_off + qty, qty = 0 WHERE id = p_batch;
  INSERT INTO events (event, sku, detail, actor) VALUES ('WRITE_OFF', b.sku, 'партия ' || p_batch || ', ' || b.qty || ' шт', p_chef);
  RETURN jsonb_build_object('ok', true, 'batch_id', p_batch, 'sku', b.sku, 'qty', b.qty);
END $$;

-- Перед заявкой поставщику: нет ли того же продукта с близким сроком в другой зоне.
CREATE FUNCTION check_order(p_sku text, p_qty int, p_zone text, p_actor bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE p products%ROWTYPE; v_other text; v_have int; v_days int; v_move int; v_id bigint; v_status text;
BEGIN
  SELECT * INTO p FROM products WHERE sku = upper(p_sku);
  IF NOT FOUND THEN RETURN jsonb_build_object('ok', false, 'reason', 'такого артикула нет в справочнике'); END IF;
  v_other := CASE p_zone WHEN 'kitchen' THEN 'bar' ELSE 'kitchen' END;
  SELECT coalesce(sum(qty), 0), min(expires_on) - current_date INTO v_have, v_days FROM batches
    WHERE sku = p.sku AND zone = v_other AND qty > 0 AND expires_on > current_date AND expires_on - current_date <= p.near_days;
  v_move := least(v_have, p_qty);
  v_status := CASE WHEN v_move > 0 THEN 'PAUSED' ELSE 'ORDER_OK' END;
  INSERT INTO order_checks (sku, zone, qty, move_qty, status, created_by) VALUES (p.sku, p_zone, p_qty, v_move, v_status, p_actor) RETURNING id INTO v_id;
  INSERT INTO events (event, sku, detail, actor) VALUES (v_status, p.sku, 'заявка ' || v_id, p_actor);
  RETURN jsonb_build_object('ok', true, 'check_id', v_id, 'status', v_status, 'sku', p.sku, 'product', p.name, 'zone', p_zone,
    'other_zone', v_other, 'qty', p_qty, 'move_qty', v_move, 'order_qty', p_qty - v_move, 'days_left', v_days);
END $$;

-- Шеф: move переносит партии с близким сроком (по очереди), keep оставляет заявку как есть.
CREATE FUNCTION decide_order(p_id bigint, p_action text, p_chef bigint) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE c order_checks%ROWTYPE; p products%ROWTYPE; b record; v_other text; v_left int; v_take int; v_moved int := 0;
BEGIN
  SELECT * INTO c FROM order_checks WHERE id = p_id FOR UPDATE;
  IF NOT FOUND OR c.status <> 'PAUSED' THEN RETURN jsonb_build_object('ok', false, 'reason', 'заявка не найдена или уже решена'); END IF;
  IF p_action = 'keep' THEN
    UPDATE order_checks SET status = 'KEPT', decided_by = p_chef WHERE id = p_id;
    INSERT INTO events (event, sku, detail, actor) VALUES ('ORDER_KEPT', c.sku, 'заявка ' || p_id, p_chef);
    RETURN jsonb_build_object('ok', true, 'status', 'KEPT', 'check_id', p_id, 'order_qty', c.qty, 'moved', 0);
  END IF;
  IF p_action <> 'move' THEN RETURN jsonb_build_object('ok', false, 'reason', 'неизвестное действие'); END IF;
  SELECT * INTO p FROM products WHERE sku = c.sku;
  v_other := CASE c.zone WHEN 'kitchen' THEN 'bar' ELSE 'kitchen' END;
  v_left := c.move_qty;
  FOR b IN SELECT id, qty, expires_on, arrived_on, chef_risk FROM batches
           WHERE sku = c.sku AND zone = v_other AND qty > 0 AND expires_on > current_date AND expires_on - current_date <= p.near_days
           ORDER BY expires_on, arrived_on, id FOR UPDATE LOOP
    EXIT WHEN v_left = 0;
    v_take := least(b.qty, v_left);
    UPDATE batches SET qty = qty - v_take WHERE id = b.id;
    INSERT INTO batches (sku, zone, qty, expires_on, arrived_on, chef_risk) VALUES (c.sku, c.zone, v_take, b.expires_on, b.arrived_on, b.chef_risk);
    v_left := v_left - v_take;
    v_moved := v_moved + v_take;
  END LOOP;
  UPDATE order_checks SET status = 'MOVED', move_qty = v_moved, decided_by = p_chef WHERE id = p_id;
  INSERT INTO events (event, sku, detail, actor) VALUES ('MOVED', c.sku, v_other || ' -> ' || c.zone || ': ' || v_moved, p_chef);
  RETURN jsonb_build_object('ok', true, 'status', 'MOVED', 'check_id', p_id, 'moved', v_moved, 'order_qty', c.qty - v_moved);
END $$;

-- Утренняя сводка: просроченное (списать) и то, что истекает в ближайшие min_days дней.
CREATE FUNCTION queue_digest() RETURNS jsonb LANGUAGE sql STABLE AS $$
  SELECT jsonb_build_object('ok', true, 'rows', coalesce(jsonb_agg(jsonb_build_object('batch_id', b.id, 'sku', b.sku, 'product', p.name,
    'zone', b.zone, 'qty', b.qty, 'days_left', b.expires_on - current_date) ORDER BY b.expires_on, b.arrived_on, b.id), '[]'::jsonb))
  FROM batches b JOIN products p ON p.sku = b.sku WHERE b.qty > 0 AND b.expires_on - current_date < p.min_days
$$;

-- Выдуманные примеры. Замените своим справочником и остатками.
INSERT INTO products (sku, name) VALUES ('SKU-000', 'Соус (пример)'), ('SKU-001', 'Креветки (пример)');
INSERT INTO batches (sku, zone, qty, expires_on) VALUES
  ('SKU-000', 'kitchen', 2, current_date + 12),
  ('SKU-000', 'bar', 3, current_date + 4),
  ('SKU-001', 'kitchen', 4, current_date + 2),
  ('SKU-001', 'kitchen', 5, current_date + 9);
