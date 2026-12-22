const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const test = require('node:test');
const vm = require('node:vm');

const page = fs.readFileSync(path.join(__dirname, 'index.html'), 'utf8').replace(/\r\n/g, '\n');
const between = (start, end) => {
  const first = page.indexOf(start), last = page.indexOf(end, first + start.length);
  assert.ok(first >= 0 && last > first, 'Time Clock code anchors');
  return page.slice(first, last);
};
new vm.Script(between('<script>', '</script>').slice('<script>'.length));

function harness(initial) {
  const saved = new Map([['timeClock.v2', JSON.stringify(initial)]]);
  const alerts = [];
  let download, saves = 0, confirmations = 0;
  const controls = new Map();
  const $ = (id) => {
    if (!controls.has(id)) controls.set(id, {});
    return controls.get(id);
  };
  const context = vm.createContext({
    $, localStorage: { getItem: (key) => saved.get(key), setItem: (key, value) => saved.set(key, value) },
    document: { createElement: () => ({ click() {} }) },
    URL: { createObjectURL(blob) { download = blob; }, revokeObjectURL() {} },
    Blob, crypto: { randomUUID: () => 'new-id' }, dayStr: () => '2026-01-02',
    hosted: false, save() { saves++; }, render() {},
    alert: (message) => alerts.push(message), confirm() { confirmations++; return true; }
  });
  const defs = [
    between('  const KEY = ', '  // Each tab holds'),
    // On the old source newId is a later binding; on the new source it is part of the shared helpers.
    page.includes('  const newId = ') ? between('  const newId = ', '\n') : '',
    between("  $('export').onclick", '  // Lines of'),
    between('  // Copies of backup entries', '  // Browser lock tracking')
  ];
  vm.runInContext(defs.join('\n'), context);
  const data = (expr = 'db') => JSON.parse(vm.runInContext('JSON.stringify(' + expr + ')', context));
  const restore = (value) => $('file').onchange({ target: { files: [{ text: async () => JSON.stringify(value) }] } });
  const exportCsv = () => { $('export').onclick(); return download.text(); };
  return { saved, alerts, data, restore, exportCsv, saves: () => saves, confirmations: () => confirmations };
}

const limit = 8.64e15;
const ordinary = 1_767_312_000_000;

test('load keeps valid boundary dates and the original saved text; corrupt rows cannot break export', async () => {
  const input = {
    punches: [
      { type: 'In', t: ordinary, id: 0 },
      { type: 'Out', t: limit, id: 'last-valid' },
      { type: 'In', t: limit + 1, id: 'too-late' },
      { type: 'Out', t: -limit - 1, id: 'too-early' },
      { type: 'In', t: String(ordinary), id: 'wrong-type' }
    ],
    events: [{ type: 'Lock', t: -limit, id: 'first-valid' }, { type: 'Unlock', t: limit + 1 }]
  };
  const h = harness(input);
  assert.deepEqual(h.data().punches.map((e) => e.id), ['0', 'last-valid']);
  assert.deepEqual(h.data().events.map((e) => e.id), ['first-valid']);
  assert.equal(h.saved.get('timeClock.v2.unreadable'), JSON.stringify(input));
  assert.equal(h.data('readData(' + JSON.stringify(input) + ').dropped'), 4);
  const csv = await h.exportCsv();
  assert.equal(csv.split('\r\n').length, 4);
  assert.ok(csv.includes(new Date(limit).toISOString()));
  assert.ok(csv.includes(new Date(-limit).toISOString()));
});

test('restore rejects a bad date in punches or lock events before replacing the current data', async () => {
  const current = [{ type: 'In', t: ordinary, id: 'current' }];
  const h = harness({ punches: current });
  await h.restore({ punches: [{ type: 'In', t: limit + 1 }, ...current] });
  await h.restore({ punches: current, events: [{ type: 'Lock', t: -limit - 1 }] });
  assert.deepEqual(h.data().punches, [{ ...current[0], desc: '' }]);
  assert.equal(h.alerts.length, 2);
  assert.equal(h.saves(), 0);
  assert.equal(h.confirmations(), 0);
});

test('restore and reload use the same IDs and keep only string links', async () => {
  const h = harness({ punches: [] });
  const input = {
    punches: [
      { type: 'In', t: ordinary, id: 12, desc: 'Start' },
      { type: 'Out', t: ordinary + 1, id: 13, of: '12' },
      { type: 'In', t: ordinary + 2, id: { toString: 'not an ID' }, of: 12 }
    ]
  };
  await h.restore(input);
  const restored = h.data();
  assert.deepEqual(restored.punches, [
    { ...input.punches[0], id: '12' },
    { ...input.punches[1], id: '13', desc: '' },
    { type: 'In', t: ordinary + 2, id: 'new-id', desc: '' }
  ]);
  assert.deepEqual(h.data('readData(' + JSON.stringify(restored) + ').data.punches'), restored.punches);
  assert.equal(h.confirmations(), 1);
  assert.equal(h.saves(), 1);
});
