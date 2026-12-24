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

function harness({ blocked = 0, hosted = false, loadNote = '', serviceNote = '' } = {}) {
  const item = { id: 'one', type: 'In', t: 1_767_312_000_000, desc: 'Old text' };
  const warning = { hidden: true, textContent: '' };
  const removed = [], writes = [];
  let pushes = 0;
  const di = { value: '  Edited text  ' };
  const context = vm.createContext({
    di, x: { start: item }, current: (e) => e, KEY: 'timeClock.v2',
    db: { punches: [item], events: [] }, hosted, keepFile: false, pushUser: false,
    loadNote, serviceNote, saveFailed: false,
    $: (id) => { assert.equal(id, 'dataWarn'); return warning; },
    render() { assert.fail('Saving a description should not rebuild the focused row'); },
    pushData() { pushes++; },
    localStorage: {
      setItem(key, value) {
        writes.push(key);
        assert.ok(JSON.parse(value).savedAt);
        if (blocked > 0) { blocked--; throw new Error('test quota'); }
      },
      removeItem(key) { removed.push(key); }
    }
  });
  vm.runInContext([
    between('  // auto: the change was not made by the user', '  function pushData('),
    between('    di.onchange = ', '    dc.appendChild(di)')
  ].join('\n'), context);
  return { item, warning, removed, writes, edit: () => di.onchange(), pushes: () => pushes };
}

test('a failed description save shows a backup warning without rebuilding the log', () => {
  const h = harness({ blocked: 2 });
  h.edit();
  assert.equal(h.item.desc, 'Edited text');
  assert.deepEqual(h.writes, ['timeClock.v2', 'timeClock.v2']);
  assert.deepEqual(h.removed, ['timeClock.diag']);
  assert.equal(h.warning.hidden, false);
  assert.match(h.warning.textContent, /could not be saved.*Click Backup now/);
});

test('a later successful save clears only the failure and keeps the existing load notice', () => {
  const h = harness({ blocked: 2, loadNote: 'Original data was kept.' });
  h.edit();
  assert.match(h.warning.textContent, /Click Backup now.*Original data was kept/);
  h.edit();
  assert.equal(h.warning.textContent, 'Original data was kept.');
  assert.equal(h.warning.hidden, false);
});

test('a successful retry after clearing the diagnostic log leaves no warning', () => {
  const h = harness({ blocked: 1 });
  h.edit();
  assert.equal(h.writes.length, 2);
  assert.deepEqual(h.removed, ['timeClock.diag']);
  assert.equal(h.warning.hidden, true);
  assert.equal(h.warning.textContent, '');
});

test('hosted mode keeps its service notice, with no browser-only save warning', () => {
  const h = harness({ blocked: 2, hosted: true, serviceNote: 'Service file was kept.' });
  h.edit();
  assert.equal(h.pushes(), 1);
  assert.equal(h.warning.textContent, 'Service file was kept.');
  assert.equal(h.warning.hidden, false);
});
