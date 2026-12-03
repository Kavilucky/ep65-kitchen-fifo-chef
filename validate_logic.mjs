// Локальные проверки без Docker: разбор команд и подписей к фото, даты, ответы модели, права,
// зеркало правил PostgreSQL (порог приёмки, очередь по сроку, подсказка перемещения).
// Функции из верхней части подставляются в узлы Code сценария n8n. SQL этим скриптом НЕ выполняется.
// Запуск: node validate_logic.mjs
import { pathToFileURL } from 'node:url';

export function isUser(fromId, allowedId) {
  return Number(allowedId) !== 0 && String(fromId) === String(allowedId);
}

export function parseZone(word) {
  const w = String(word || '').toLowerCase();
  if (w === 'kitchen' || w === 'кухня') return 'kitchen';
  if (w === 'bar' || w === 'бар') return 'bar';
  return '';
}

// Только полная дата: ДД.ММ.ГГГГ или ДД.ММ.ГГ. Без года не угадываем. Несуществующие даты отбрасываются.
export function parseDate(text) {
  const m = /^\s*(\d{1,2})[.\/-](\d{1,2})[.\/-](\d{4}|\d{2})\s*$/.exec(String(text ?? ''));
  if (!m) return '';
  const d = Number(m[1]);
  const mo = Number(m[2]);
  const y = m[3].length === 2 ? 2000 + Number(m[3]) : Number(m[3]);
  const x = new Date(Date.UTC(y, mo - 1, d));
  if (y < 2020 || y > 2099 || x.getUTCMonth() !== mo - 1 || x.getUTCDate() !== d) return '';
  return x.toISOString().slice(0, 10);
}

export function parseCommand(text) {
  const t = String(text || '').trim();
  const help = { kind: 'help' };
  if (/^\/start\b/.test(t)) return { kind: 'start' };
  if (/^\/queue$/.test(t)) return { kind: 'queue' };
  let m = /^\/(accept|order|use)\s+([A-Za-z0-9-]{3,32})\s+(\d{1,4})\s+(\S+)$/.exec(t);
  if (m) {
    const zone = parseZone(m[4]);
    const qty = Number(m[3]);
    return zone && qty > 0 ? { kind: m[1], sku: m[2].toUpperCase(), qty, zone } : help;
  }
  m = /^\/next\s+([A-Za-z0-9-]{3,32})\s+(\S+)$/.exec(t);
  if (m) return parseZone(m[2]) ? { kind: 'next', sku: m[1].toUpperCase(), zone: parseZone(m[2]) } : help;
  m = /^\/date\s+(\d{1,12})\s+(\S+)$/.exec(t);
  if (m) return parseDate(m[2]) ? { kind: 'date', id: Number(m[1]), expires: parseDate(m[2]) } : help;
  m = /^\/(approve|return|move|keep|writeoff)\s+(\d{1,12})$/.exec(t);
  if (m) {
    const kind = m[1] === 'approve' || m[1] === 'return' ? 'decide' : m[1] === 'writeoff' ? 'writeoff' : 'moveDecide';
    return { kind, action: m[1], id: Number(m[2]) };
  }
  return help;
}

// Подпись к фото этикетки: «date 5» или «дата 5».
export function parseCaption(caption) {
  const m = /^(date|дата)\s+(\d{1,12})$/.exec(String(caption || '').trim().toLowerCase());
  return m ? { kind: 'label', id: Number(m[2]) } : null;
}

export function parseCallback(data) {
  const m = /^(approve|return|move|keep):(\d{1,12})$/.exec(String(data || ''));
  if (!m) return null;
  return { kind: m[1] === 'approve' || m[1] === 'return' ? 'decide' : 'moveDecide', action: m[1], id: Number(m[2]) };
}

// Ответ модели. Не readable true, кривой JSON или неполная дата: пустой срок, то есть «не читается».
export function labelFromModel(response) {
  const none = { made: '', expires: '' };
  let o;
  try { o = JSON.parse(response || '{}'); } catch (e) { return none; }
  if (o?.readable !== true) return none;
  const expires = parseDate(o.expires);
  return expires ? { made: parseDate(o.made), expires } : none;
}

// ---------- зеркало SQL (только для проверки правил) ----------
export function daysLeft(expires, today) {
  return Math.round((Date.parse(expires) - Date.parse(today)) / 86400000);
}

export function intakeStatus(expires, today, minDays = 3, made = '') {
  if (!expires || (made && (made > today || made > expires))) return 'HOLD_UNREADABLE';
  const d = daysLeft(expires, today);
  if (d <= 0) return 'REJECTED_EXPIRED';
  return d < minDays ? 'HOLD_SHORT' : 'ACCEPTED';
}

export function decideMirror(status, action, expires = '', today = '') {
  if (action === 'approve' && status === 'HOLD_SHORT') return daysLeft(expires, today) <= 0 ? 'REJECTED_EXPIRED' : 'ACCEPTED';
  if (action === 'return' && ['NEED_PHOTO', 'HOLD_UNREADABLE', 'HOLD_SHORT'].includes(status)) return 'RETURNED';
  return null;
}

export function fefo(batches, today) {
  return batches.filter((b) => b.qty > 0 && daysLeft(b.expires, today) > 0)
    .sort((a, b) => a.expires.localeCompare(b.expires) || a.arrived.localeCompare(b.arrived) || a.id - b.id);
}

export function useMirror(batches, qty, today) {
  const q = fefo(batches, today);
  if (qty < 1 || q.reduce((s, b) => s + b.qty, 0) < qty) return null;
  const plan = [];
  let left = qty;
  for (const b of q) {
    if (!left) break;
    const take = Math.min(b.qty, left);
    plan.push([b.id, take]);
    left -= take;
  }
  return plan;
}

export function orderMirror(batches, zone, qty, today, nearDays = 7) {
  const have = fefo(batches, today).filter((b) => b.zone !== zone && daysLeft(b.expires, today) <= nearDays).reduce((s, b) => s + b.qty, 0);
  const move = Math.min(have, qty);
  return { status: move > 0 ? 'PAUSED' : 'ORDER_OK', move, order: qty - move };
}

// ---------- проверки ----------
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  let ok = 0;
  let all = 0;
  const t = (name, got, want) => {
    all++;
    const pass = JSON.stringify(got) === JSON.stringify(want);
    if (pass) ok++;
    console.log((pass ? 'OK   ' : 'FAIL ') + name + (pass ? '' : ' -> ' + JSON.stringify(got)));
  };
  const D = '2026-12-03';
  t('права: свой чат', isUser(5, '5'), true);
  t('права: чужой чат', isUser(6, '5'), false);
  t('права: чат не задан', isUser(0, '0'), false);
  t('приёмка по-русски', parseCommand('/accept sku-000 3 бар'), { kind: 'accept', sku: 'SKU-000', qty: 3, zone: 'bar' });
  t('приёмка без зоны', parseCommand('/accept SKU-000 3').kind, 'help');
  t('приёмка с нулём', parseCommand('/accept SKU-000 0 бар').kind, 'help');
  t('заявка', parseCommand('/order SKU-000 3 кухня').kind, 'order');
  t('очередь продукта', parseCommand('/next SKU-001 kitchen').zone, 'kitchen');
  t('решение', parseCommand('/approve 7'), { kind: 'decide', action: 'approve', id: 7 });
  t('перемещение', parseCommand('/move 2').kind, 'moveDecide');
  t('дата шефа', parseCommand('/date 7 08.12.2026'), { kind: 'date', id: 7, expires: '2026-12-08' });
  t('дата шефа без года', parseCommand('/date 7 08.12').kind, 'help');
  t('подпись к фото', parseCaption('Дата 7'), { kind: 'label', id: 7 });
  t('подпись без номера', parseCaption('дата'), null);
  t('кнопка', parseCallback('move:4'), { kind: 'moveDecide', action: 'move', id: 4 });
  t('кнопка: мусор', parseCallback('approve:7;drop'), null);
  t('дата: две цифры года', parseDate('01.12.26'), '2026-12-01');
  t('дата: 31 февраля', parseDate('31.02.2027'), '');
  t('модель: читает', labelFromModel('{"made":"01.12.2026","expires":"08.12.2026","readable":true}'), { made: '2026-12-01', expires: '2026-12-08' });
  t('модель: не читается', labelFromModel('{"expires":"08.12.2026","readable":false}').expires, '');
  t('модель: без года', labelFromModel('{"expires":"08.12","readable":true}').expires, '');
  t('модель: мусор', labelFromModel('не вижу').expires, '');
  t('приёмка: 5 дней', intakeStatus('2026-12-08', D), 'ACCEPTED');
  t('приёмка: ровно 3 дня', intakeStatus('2026-12-06', D), 'ACCEPTED');
  t('приёмка: 2 дня', intakeStatus('2026-12-05', D), 'HOLD_SHORT');
  t('приёмка: срок сегодня', intakeStatus(D, D), 'REJECTED_EXPIRED');
  t('приёмка: просрочено', intakeStatus('2026-12-01', D), 'REJECTED_EXPIRED');
  t('приёмка: нет даты', intakeStatus('', D), 'HOLD_UNREADABLE');
  t('приёмка: изготовлено в будущем', intakeStatus('2026-12-20', D, 3, '2026-12-10'), 'HOLD_UNREADABLE');
  t('шеф: принять короткий срок', decideMirror('HOLD_SHORT', 'approve', '2026-12-05', D), 'ACCEPTED');
  t('шеф: срок вышел до кнопки', decideMirror('HOLD_SHORT', 'approve', D, D), 'REJECTED_EXPIRED');
  t('шеф: просрочку принять нельзя', decideMirror('REJECTED_EXPIRED', 'approve', '2026-12-01', D), null);
  t('шеф: нечитаемую без даты нельзя', decideMirror('HOLD_UNREADABLE', 'approve'), null);
  t('шеф: вернуть поставщику', decideMirror('HOLD_UNREADABLE', 'return'), 'RETURNED');
  const stock = [
    { id: 1, zone: 'kitchen', qty: 5, expires: '2026-12-12', arrived: '2026-12-01' },
    { id: 2, zone: 'kitchen', qty: 4, expires: '2026-12-05', arrived: '2026-12-02' },
    { id: 3, zone: 'kitchen', qty: 2, expires: '2026-12-02', arrived: '2026-11-25' },
  ];
  t('очередь: сначала раньше истекающее, не раньше пришедшее', fefo(stock, D).map((b) => b.id), [2, 1]);
  t('расход по очереди', useMirror(stock, 6, D), [[2, 4], [1, 2]]);
  t('расход: просрочка не в счёт', useMirror(stock, 10, D), null);
  const two = [
    { id: 1, zone: 'kitchen', qty: 2, expires: '2026-12-15', arrived: D },
    { id: 2, zone: 'bar', qty: 3, expires: '2026-12-07', arrived: D },
  ];
  t('заявка: переместить из бара', orderMirror(two, 'kitchen', 3, D), { status: 'PAUSED', move: 3, order: 0 });
  t('заявка: частично', orderMirror(two, 'kitchen', 5, D), { status: 'PAUSED', move: 3, order: 2 });
  t('заявка: в другой зоне срок не близкий', orderMirror(two, 'bar', 2, D), { status: 'ORDER_OK', move: 0, order: 2 });
  console.log(`Итого: ${ok}/${all}`);
  process.exit(ok === all ? 0 : 1);
}
