#!/bin/sh
# Binding contracts for the popup. CI has no Quickshell runtime.
set -u

DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
. "$DIR/lib.sh"

widget="$DIR/../BarWidget.qml"
# Bar.qml injects the scoped facade after loading the widget. The popup's
# text, hover and title bindings exist even before the first right click.
check_run "popup: theme foreground until the bar is attached" \
  grep -Fq 'property color barFg: root.bar ? root.bar.foreground : Commons.Color.foreground' "$widget"
check_run "popup: no direct foreground access in menu bindings" \
  awk '/id: contextMenu/ { menu = 1 }
       menu && /root\.bar\.foreground/ { bad = 1 }
       menu && /color: .*root\.barFg/ { guarded = 1 }
       END { exit (bad || !guarded) }' "$widget"
check_run "bar: keep both the shared helpers and qualified theme colors" \
  awk '/^import qs\.Commons$/ { helpers = 1 }
       /^import qs\.Commons as Commons$/ { colors = 1 }
       END { exit !(helpers && colors) }' "$widget"

window="$DIR/../AppWindow.qml"
check_run "events: menu and details both pass the full row to markEventRead" \
  awk '/onChosen: evr.markRead\(evr.event\)/ { menu = 1 }
       /onMarkRead: .*root.markEventRead\(ev\)/ { handler = 1 }
       /if \(!ev.read\) root.markEventRead\(ev\)/ { details = 1 }
       END { exit !(menu && handler && details) }' "$window"
check_run "events: the row menu clears one event through clearEvent" \
  awk '/onChosen: evr.clear\(evr.event\)/ { menu = 1 }
       /onClear: .*root.clearEvent\(ev\)/ { handler = 1 }
       END { exit !(menu && handler) }' "$window"
check_eq "text: every computed label is plain text" "" \
  "$(python3 "$DIR/check-plaintext.py" "$window" "$widget" | tr '\n' ' ')"
# A component nobody instantiates is dead weight the shell still compiles.
unused=""
for c in $(sed -n 's/^  component \([A-Za-z]*\):.*/\1/p' "$window"); do
  [ "$(grep -c "\\b$c\\b" "$window")" -gt 1 ] || unused="$unused $c"
done
check_eq "window: every inline component is used" "" "$unused"

check_run "health: one chip carries fans, drives and collector cost; its panel opens on click and closes on Escape, tab change and window close" \
  awk '/readonly property var health: Model.healthSummary\(root.sample\)/ { summary = 1 }
       /onChosen: root.healthOpen = !root.healthOpen/ { toggle = 1 }
       /idleColor: health.level === "danger" \|\| health.level === "warn" \? pillColor : root.dim1/ { colour = 1 }
       /visible: root.healthOpen && !root.compact/ { panel = 1 }
       /model: healthChip.health.rows/ { rows = 1 }
       /height: Math.min\(hpCol.height \+ Style.space\(24\), parent.height - y\)/ { fits = 1 }
       /interactive: hpCol.height > hpFlick.height/ { scrolls = 1 }
       /enabled: root.healthOpen$/ { esc = 1 }
       /enabled: root.rangeSummary !== null && !root.healthOpen/ { other = 1 }
       /^  on(Open|ActiveTab)Changed: \{/ { handler = 1; next }
       handler { if (/root.healthOpen = false/) reset++; handler = 0 }
       /drivesLine|fansLine|"Collector · /{ old = 1 }
       END { exit !(summary && toggle && colour && panel && rows && fits && scrolls && esc && other && reset == 2 && !old) }' "$window"

check_run "health panel: dimmed backdrop, a status dot and a stripe per row" \
  awk '/id: healthPopup/ { inside = 1 }
       inside && /color: Qt.rgba\(0, 0, 0, 0.3\)/ { dim = 1 }
       /readonly property color levelColor: modelData.level === "danger" \? root.urgent/ { level = 1 }
       /id: hpDot/ { dot = 1 }
       /color: hpRow.levelColor/ { coloured = 1 }
       /visible: !hpRow.head && hpRow.index % 2 === 0/ { stripe = 1 }
       /anchors.left: hpDot.right/ { after = 1 }
       END { exit !(dim && level && dot && coloured && stripe && after) }' "$window"
check_run "hints: how-to text only while the pointer is on the chart or the process pane" \
  awk '/: !graph.pointerInside \? ""/ { chart = 1 }
       /readonly property alias pointerInside: hgMouse.containsMouse/ { alias = 1 }
       /"Running processes" \+ \(paneHover.hovered \? " · click a row/ { pane = 1 }
       /HoverHandler \{ id: paneHover \}/ { handler = 1 }
       END { exit !(chart && alias && pane && handler) }' "$window"
check_run "events: the badge and a row's unread look use the same rule" \
  awk '/if \(root.eventUnread\(ev\[j\]\)\) unread\+\+/ { badge = 1 }
       /readonly property bool unread: root.eventUnread\(event\)/ { row = 1 }
       /return Model.eventUnread\(ev, root.alertPrefs.enabled, sens \? root.alertMode\(sens\) : ""\)/ { rule = 1 }
       /unread: !\(event.read\)/ { old = 1 }
       END { exit !(badge && row && rule && !old) }' "$window"
check_run "events: actions sit apart from the filters, fit their text, and clearing everything takes two clicks" \
  awk '/label: "\\uf00c  Mark all read"/ { mark = 1 }
       /label: armed \? "\\uf00d  Click again to clear all" : "\\uf00d  Clear all"/ { label = 1 }
       /if \(!armed\) \{ armed = true; return \}/ { arm = 1 }
       /Timer \{ interval: 4000; running: clearAllPill.armed; onTriggered: clearAllPill.armed = false \}/ { disarm = 1 }
       /function onActiveTabChanged\(\) \{ clearAllPill.armed = false \}/ { tab = 1 }
       /width: Style.space\((112|84)\)/ { fixed = 1 }
       /text: Model.eventLine\(event.app, event.msg\)/ { line = 1 }
       /color: evr.labelColor/ { contrast++ }
       END { exit !(mark && label && arm && disarm && tab && !fixed && line && contrast == 2) }' "$window"
check_run "processes: one row per program in the live list and at a past moment; the chart scale follows the data" \
  awk '/out = Model.groupProcs\(out\)/ { live = 1 }
       /return Model.groupProcs\(out\)/ { past = 1 }
       /var yMax = Model.chartCeiling\(hg.maxValue, mx\)/ { scale = 1 }
       END { exit !(live && past && scale) }' "$window"
check_run "bar: a health problem marks the widget, amber or red, and is named in the tooltip" \
  awk '/readonly property var health: Model.barHealth\(lastData\)/ { read = 1 }
       /var icon = \(alert \|\| stale \|\| health.level !== ""\)/ { icon = 1 }
       /active: root.alert \|\| root.bellActive \|\| root.stale \|\| root.health.level !== ""/ { active = 1 }
       /activeColor: \(root.alert \|\| root.stale \|\| root.health.level === "danger"\)/ { red = 1 }
       /: root.health.level === "warn" \? root.warnColor : root.bellColor/ { amber = 1 }
       /if \(root.health.level !== ""\) tip \+= "\\n⚠ " \+ root.health.text/ { tip = 1 }
       END { exit !(read && icon && active && red && amber && tip) }' "$widget"
check_eq "events: a stopped critical fan has a title, a row label and an explanation" 3 \
  "$(grep -c '"system_fan"' "$window")"
check_eq "events: corrected and uncorrected CPU errors have a title, a row label and an explanation each" "3 3" \
  "$(grep -c '"system_mce"' "$window") $(grep -c '"system_mce_uc"' "$window")"

check_run "NET: process and app rows never substitute host traffic" \
  awk '/id: arNet$/ { app = 1 }
       app && /text: .*ar.app/ { own = 1 }
       /id: arDisk$/ { app = 0 }
       /text: .*pr.net >= 0/ && /:/ { proc = 1 }
       /root.sample.net_rx_kbs/ && !/case "net"/ { bad = 1 }
       END { exit !(own && proc && !bad) }' "$window"
if command -v node >/dev/null 2>&1; then
  node - "$window" <<'JS'
const src = require('fs').readFileSync(process.argv[2], 'utf8');
const assert = require('assert').strict;
const root = {perProcNet: true};
for (const name of ['netRate', 'sortVal']) {
  const body = src.match(new RegExp('function ' + name + '\\([^]*?\\n  }'));
  // Only the two named functions from the checked-in QML, never sample data.
  if (body) root[name] = require('vm').runInNewContext('(' + body[0] + ')', {root});
}
const rate = p => root.sortVal(p, 'net');
assert.equal(rate({nr: 2, nt: 5}), 7);
assert.equal(rate({nt: 3}), 3);
assert.equal(rate({nr: 0}), 0);
assert.equal(rate({}), -1);
root.perProcNet = false;
assert.equal(rate({nr: 1}), -1);
JS
  check_eq "NET: actual sort function uses both directions and respects opt-out" 0 "$?"
  node - "$window" "$widget" "$DIR/../Model.js" <<'JS'
const fs = require('fs'), vm = require('vm'), assert = require('assert').strict;
const Model = {};
vm.runInNewContext(fs.readFileSync(process.argv[4], 'utf8').replace(/^\.pragma library/m, ''), Model);
for (const [file, setters] of [[2, ['setBarShowBell', 'setBarPrefMode']], [3, ['setBarStats', 'setBarStatMode']]]) {
  const src = fs.readFileSync(process.argv[file], 'utf8');
  const root = {barPrefs:{stats:['cpu'], showBuyButton:false}, runBackend:()=>assert.fail('duplicate writer')};
  const proc = {pending:'', running:false, stdinEnabled:true, write(s) { this.sent = s; }};
  const ctx = {root, Model, barPrefsSaveProc:proc, barStatsSaveProc:proc};
  for (const name of ['saveBarPrefs', ...setters]) {
    // Match the root handler, not the identically named typed IPC wrapper.
    const body = src.match(new RegExp('^  function ' + name + '\\([^]*?\\n  }', 'm'));
    root[name] = vm.runInNewContext('(' + body[0] + ')', ctx);
  }
  root[setters[0]](file === 2 ? false : ['gpu']);
  assert.equal(proc.running, true);
  assert.deepEqual(JSON.parse(proc.pending), file === 2 ? {barShowBell:false} : {stats:['gpu']});
  root[setters[1]]('none');
  assert.deepEqual(JSON.parse(proc.pending), file === 2 ? {barShowBell:false, mode:'none'} : {stats:['gpu'], mode:'none'});
  assert.match(src, /prefsPath, "merge"/);
  Model.sendPrefs(proc);
  root[setters[1]]('name');
  assert.equal(JSON.parse(proc.sent).mode, 'none');
  proc.running = false;
  Model.finishPrefs(proc);
  assert.equal(proc.running, true);
  assert.deepEqual(JSON.parse(proc.pending), {mode:'name'});
}
JS
  check_eq "prefs: QML queues just the edited fields, one bell writer" 0 "$?"
  node - "$window" "$DIR/../Model.js" <<'JS'
const fs = require('fs'), vm = require('vm'), assert = require('assert').strict;
const src = fs.readFileSync(process.argv[2], 'utf8');
const Model = {}, root = {runnerPath:'/runner'};
vm.runInNewContext(fs.readFileSync(process.argv[3], 'utf8').replace(/^\.pragma library/m, ''), Model);
const ctx = {root, Model, Qt:{resolvedUrl:s=>s}, actionProc:{}, backendProc:{queue:[], active:false}};
function bind(name) {
  const body = src.match(new RegExp('^  function ' + name + '\\([^]*?\\n  }', 'm'));
  root[name] = vm.runInNewContext('(' + body[0] + ')', ctx);
}
bind('runBackend');
root.runBackend('focus-browser.sh', []);
root.runBackend('events.sh', ['read','42','privacy']);
assert.equal(ctx.actionProc.command, undefined);
assert.equal(ctx.backendProc.command.at(-1), 'backend/focus-browser.sh');
Model.nextAction(ctx.backendProc);
assert.equal(ctx.backendProc.command.slice(-4).join(' '), 'backend/events.sh read 42 privacy');
// Clearing one event: its own row and source, and the open details close.
let refreshed = 0;
root.refreshSoon = () => refreshed++;
bind('clearEvent');
const shown = {id:7, source:'privacy'};
root.eventDetail = shown;
root.clearEvent({id:9, source:'nowhere'});
root.clearEvent(null);
assert.deepEqual([ctx.backendProc.queue.length, refreshed, root.eventDetail], [0, 0, shown]);
root.clearEvent({id:9, source:'event'});
assert.equal(root.eventDetail, shown);
root.clearEvent(shown);
assert.deepEqual(ctx.backendProc.queue.map(c => c.slice(-3).join(' ')), ['delete 9 event', 'delete 7 privacy']);
assert.deepEqual([refreshed, root.eventDetail], [2, null]);
assert.match(src, /id: backendProc\s+clearEnvironment: true\s+environment: root.trustedEnv/);
assert.match(src, /id: actionProc[^}]*environment: root.guiEnv/);
JS
  check_eq "actions: preserve backend environment and order independently of file reveal" 0 "$?"
  node - "$window" "$DIR/../Model.js" <<'JS'
const fs = require('fs'), vm = require('vm'), assert = require('assert').strict;
const src = fs.readFileSync(process.argv[2], 'utf8');
const Model = {}, root = {runnerPath:'/runner'};
vm.runInNewContext(fs.readFileSync(process.argv[3], 'utf8').replace(/^\.pragma library/m, ''), Model);
for (const [fn, id, prop] of [['loadStats','statsProc','detailStats'], ['loadNet','netProc','detailNet'],
                             ['loadProcDetail','procDetailProc','procDetail'], ['loadEventContext','eventCtxProc','eventCtx']]) {
  const p = {active:false, queue:[]};
  const ctx = {root, Model, Qt:{resolvedUrl:s=>s}, [id]:p};
  const body = src.match(new RegExp('^  function ' + fn + '\\([^]*?\\n  }', 'm'));
  const load = vm.runInNewContext('(' + body[0] + ')', ctx);
  const input = s => fn === 'loadEventContext' ? {app:s,ts:123,kind:'test'} : s;
  root[prop] = 'previous';
  load(input('A')); load(input('B')); load(input('C'));
  assert.notEqual(root[prop], 'previous');
  assert.ok(p.command.includes('A'));
  assert.equal(Model.finishDetail(p), false);
  assert.ok(p.command.includes('C'));
  assert.equal(Model.finishDetail(p), true);
  load(input('D')); load(input('E')); load(null);
  assert.equal(Model.finishDetail(p), false);
  assert.equal(p.active, false);
  assert.equal(root[prop + 'Busy'], false);
}
assert.match(src, /onEventChanged: root.loadEventContext\(root.eventDetail\)/);
JS
  check_eq "details: ignore late replies, run only latest selection and invalidate on close" 0 "$?"
  node - "$window" "$DIR/../Model.js" <<'JS'
const fs = require('fs'), vm = require('vm'), assert = require('assert').strict;
const src = fs.readFileSync(process.argv[2], 'utf8'), Model = {};
vm.runInNewContext(fs.readFileSync(process.argv[3], 'utf8').replace(/^\.pragma library/m, ''), Model);
const snap = {ts:120, procs:[
  {name:'CPU',cpu:72,mem:1,gpu:2,io_kbs:10},
  {name:'RAM',cpu:4,mem:33.5,gpu:3,io_kbs:2048,nr:0,nt:0},
  {name:'Video',cpu:2,mem:5,gpu:18.5,io_kbs:0,nr:1,nt:6}]};
const root = {sample:{snaps:[snap],p_list:[]},chartPtsRaw:[{ts:120,v:321}],fmtTime:String,perProcNet:true};
for (const name of ['nearestSnap','netRate','snapshotValue','rankSnapshot','hoverRows','topAt','fmtRangePeak','fmtRangeVal',
                    'rangeMetricLabel','snapHasMetric','buildRangeSummary','seriesFor','computeChartEvents']) {
  const body = src.match(new RegExp('^  function ' + name + '\\([^]*?\\n  }', 'm'));
  if (body) root[name] = vm.runInNewContext('(' + body[0] + ')', {root,Model});
}
for (const [metric, first, label, value] of [['mem','RAM','33.5%',33.5],['gpu','Video','18.5% VRAM',18.5],
    ['cpu','CPU','72.0%',72],['disk','RAM','2.0 MB/s',2048],['net','Video','7 KB/s',7]]) {
  root.selMetric = metric;
  assert.equal(root.topAt(120,1)[0].name,first);
  const row = root.hoverRows(snap)[0];
  assert.equal(row.name,first); assert.equal(row.pctText,label);
  const range = root.buildRangeSummary(121,119);
  assert.equal(range.rows[0].name,first); assert.equal(range.rows[0].v,value);
}
assert.equal(root.hoverRows(snap).length,2); // measured idle is not missing
root.perProcNet = false;
assert.equal(root.hoverRows(snap).length,0);
assert.equal(root.buildRangeSummary(119,121).rows.length,0);
root.selMetric = 'procs';
const range = root.buildRangeSummary(119,121);
assert.equal(range.devPeak,321); assert.equal(range.rows.length,0);
assert.equal(root.hoverRows(snap).length,0);
assert.equal(snap.procs[0].name,'CPU');
root.sample.history_1h = [];
root.sample.pressure_history = [{ts:60,cpu:null,mem:null,io:null},{ts:120,cpu:0,mem:1,io:2}];
for (const [key,v] of [['cpu',0],['mem',1],['io',2]]) {
  root.selMetric = 'psi_' + key;
  const points = root.seriesFor(root.selMetric,900);
  assert.equal(points.length,1); assert.equal(points[0].v,v);
  assert.equal(root.fmtRangePeak(root.selMetric,0.03),'0.03%');
  assert.equal(root.hoverRows(snap).length,0);
  assert.equal(root.topAt(120,1).length,0);
  assert.equal(root.buildRangeSummary(119,121).rows.length,0);
}
root.sample.events = []; root.sample.milestones = [{kind:'system_boot',ts:60}];
root.alertPrefs = {}; root.chartShown = () => true; root.sensitivityForKind = () => null;
assert.equal(root.computeChartEvents().length,1);
root.alertPrefs.enabled = false; assert.equal(root.computeChartEvents().length,0);
assert.match(src, /root\.hoverRows\(sel\)/);
JS
  check_eq "charts: hover, click and range use the selected metric, never CPU as a process count" 0 "$?"
  node - "$widget" "$DIR/../Model.js" "$DIR/../ResidentCollector.qml" <<'JS'
const fs = require('fs'), vm = require('vm'), assert = require('assert').strict;
const Model = {};
vm.runInNewContext(fs.readFileSync(process.argv[3], 'utf8').replace(/^\.pragma library/m, ''), Model);
const st = {wanted:false, running:false, busy:false, stalled:false, stopping:false, failures:0, retryAt:0, empty:0};
assert.equal(Model.residentPoll(st, 1000), 'oneshot');
st.running = true;
assert.equal(Model.residentPoll(st, 1000), 'stop');
Object.assign(st, {wanted:true, running:false, retryAt:2000});
assert.equal(Model.residentPoll(st, 1999), 'oneshot');
assert.equal(Model.residentPoll(st, 2000), 'start');
st.running = true;
assert.equal(Model.residentPoll(st, 0), 'tick');
st.busy = true;
assert.equal(Model.residentPoll(st, 0), 'wait');
st.failures = 2;
for (const [sample, restart] of [[false,false],[false,false],[false,false],[false,false],[true,false],
                                 [false,false],[false,false],[false,false],[false,false],[false,true]]) {
  st.busy = true;
  assert.equal(Model.residentReplied(st, sample), restart);
  assert.equal(st.busy, false);
  if (sample) assert.equal(st.failures, 0);
}
const waits = [];
for (let i = 0; i < 9; i++) {
  Object.assign(st, {busy:true, stalled:true});
  Model.residentExited(st, i % 2 ? 4 : -1, 1000);
  assert.equal(st.busy || st.stalled || st.empty > 0, false);
  waits.push(st.retryAt - 1000);
}
assert.deepEqual(waits, [5000, 10000, 20000, 40000, 80000, 160000, 300000, 300000, 300000]);
Model.residentExited(st, 3, 7000);
assert.deepEqual([st.failures, st.retryAt], [9, 7000]);
st.stopping = true;
Model.residentExited(st, -1, 9000);
assert.deepEqual([st.failures, st.retryAt, st.stopping], [9, 7000, false]);

const src = fs.readFileSync(process.argv[2], 'utf8');
const collectProc = {running:false}, resident = {answer:true, poll() { return this.answer }};
const refresh = vm.runInNewContext('(' + src.match(/^  function refresh\([^]*?\n  }/m)[0] + ')', {collectProc, resident});
refresh();
assert.equal(collectProc.running, false);
resident.answer = false;
refresh();
assert.equal(collectProc.running, true);
assert.match(src, /property bool residentCollector: false\s+ResidentCollector \{[^}]*wanted: root\.residentCollector\s+environment: root\.trustedEnv/);
assert.match(src, /onTriggered: \{\s+root\.recomputePoll\(\)\s+root\.refresh\(\)/);
const worker = fs.readFileSync(process.argv[4], 'utf8');
assert.match(worker, /clearEnvironment: true\s+environment: res\.environment\s+stdinEnabled: true\s+command: \["\/usr\/bin\/python3", "-I", res\.script\]/);
JS
  check_eq "resident: one decision per poll, fallback after empty replies, capped backoff, off by default" 0 "$?"
  check_run "labels: total CPU capacity, VRAM share for processes, GPU load for device" \
    awk '/100% means one core|100% = one core|PEAK GPU/ { bad = 1 }
         /share of total CPU capacity/ { cpu++ }
         /PEAK VRAM/ { vram++ }
         /key: "gpu".*label: "VRAM"/ { col = 1 }
         /OMCPill .*label: "GPU"/ { device = 1 }
         END { exit !(!bad && cpu && vram == 2 && col && device) }' "$window"
  node - "$DIR/../Model.js" <<'JS'
const fs = require('fs'), vm = require('vm'), assert = require('assert').strict;
const Model = {};
vm.runInNewContext(fs.readFileSync(process.argv[2], 'utf8').replace(/^\.pragma library/m, ''), Model);
const d = (status, extra) => Object.assign({name:'Fast One', status, why:''}, extra);
const sum = list => { const s = Model.driveSummary(list); return s.level + '|' + s.text; };
assert.equal(sum(undefined), '|');
assert.equal(sum([]), '|');
assert.equal(sum([d('ok', {wear_pct:7}), d('ok', {wear_pct:1})]), 'ok|Drives · 2 healthy · wear up to 7%');
assert.equal(sum([d('ok')]), 'ok|Drives · 1 healthy');
assert.equal(sum([d('ok'), d('unknown')]), 'ok|Drives · 1 healthy · 1 without health data');
assert.equal(sum([d('unknown')]), 'ok|Drives · 1 without health data');
assert.equal(sum([d('ok'), d('warn', {name:'Old', why:'3 bad sectors'})]), 'warn|Drive warning · Old · 3 bad sectors');
assert.equal(sum([d('warn', {name:'Old', why:'x'}), d('failing', {name:'Dying', why:'spare'})]), 'danger|Drive failing · Dying · spare');
assert.equal(Model.eventRole('system_drive'), 'danger');
assert.equal(Model.eventRole('system_boot'), 'info');
assert.notEqual(Model.eventIcon('system_drive'), Model.eventIcon('unheard_of'));
const fan = (name, rpm, status) => ({name, rpm, status: status || 'ok'});
const fs_ = list => { const s = Model.fanSummary(list); return s.level + '|' + s.text; };
assert.equal(fs_(undefined), '|');
assert.equal(fs_([]), '|');
assert.equal(fs_([fan('fan1', 850), fan('fan2', 1840), fan('fan12', 1450)]), 'ok|Fans · 3 running · 850–1840 rpm');
assert.equal(fs_([fan('fan1', 850)]), 'ok|Fans · 1 running · 850 rpm');
assert.equal(fs_([fan('fan1', 900), fan('fan2', 900)]), 'ok|Fans · 2 running · 900 rpm');
assert.equal(fs_([fan('fan1', 850), fan('fan2', 0)]), 'ok|Fans · 1 running · 850 rpm');
assert.equal(fs_([fan('fan1', 0)]), 'ok|Fans · 0 running');
assert.equal(fs_([fan('fan1', 850), fan('Pump', 0, 'stopped')]), 'warn|Fan stopped · Pump');
assert.equal(fs_([fan('fan1', 0, 'stopped'), fan('Pump', 0, 'stopped')]), 'warn|Fans stopped · fan1, Pump');
const hs = s => { const h = Model.healthSummary(s); return h.level + '|' + h.text; };
const rows = s => Model.healthSummary(s).rows.map(r => r.head ? '# ' + r.head : r.name + '=' + r.value + '/' + r.level);
assert.equal(hs(undefined), 'ok|Health · no data');
assert.deepEqual([...rows({})], []);
const healthy = {fans: [fan('CPU', 850), fan('Pump', 1840)], drives: [d('ok', {wear_pct: 4, hours: 5774}), d('unknown', {name: 'Blind'})],
                 collector_cpu_ms: 32, collector_wall_ms: 40, collector_engine: 'resident'};
assert.equal(hs(healthy), 'ok|Health · OK');
assert.deepEqual([...rows(healthy)], ['# Fans', 'CPU=850 rpm/ok', 'Pump=1840 rpm/ok',
  '# Drives', 'Fast One=healthy · wear 4% · 5774 h/ok', 'Blind=no health data/ok',
  '# Collector', 'Per poll · resident=~32 ms CPU · 40 ms elapsed/ok']);
assert.equal(hs({fans: [fan('CPU', 850)]}), 'ok|Health · OK');
assert.deepEqual([...rows({collector_cpu_ms: 90, collector_wall_ms: 120})], ['# Collector', 'Per poll=~90 ms CPU · 120 ms elapsed/ok']);
const pumpDead = {fans: [fan('CPU', 850), fan('Pump', 0, 'stopped')], drives: [d('ok')]};
assert.equal(hs(pumpDead), 'warn|Fan stopped · Pump');
assert.equal(rows(pumpDead)[2], 'Pump=stopped/warn');
const oldDrive = {fans: pumpDead.fans, drives: [d('warn', {name: 'Old', why: '3 bad sectors'})]};
assert.equal(hs(oldDrive), 'warn|Drive warning · Old · 3 bad sectors');       // a drive outranks a fan on the chip
assert.equal(rows(oldDrive)[4], 'Old=3 bad sectors/warn');
const dying = {fans: pumpDead.fans, drives: [d('ok'), d('failing', {name: 'Dying', why: 'spare'})]};
assert.equal(hs(dying), 'danger|Drive failing · Dying · spare');
assert.equal(rows(dying)[5], 'Dying=spare/danger');
assert.equal(rows(dying)[2], 'Pump=stopped/warn');                             // and the panel still shows both
const crit = {fans: [fan('CPU', 850), Object.assign(fan('Pump', 0, 'stopped'), {critical: true})], drives: [d('warn', {name: 'Old', why: 'x'})]};
assert.equal(hs(crit), 'danger|Fan stopped · Pump');                           // a stopped pump outranks a drive warning
assert.equal(rows(crit)[2], 'Pump=stopped/danger');
assert.equal(hs({fans: crit.fans, drives: dying.drives}), 'danger|Drive failing · Dying · spare');
assert.equal(fs_(crit.fans), 'danger|Fan stopped · Pump');
assert.equal(Model.eventRole('system_fan'), 'danger');
assert.notEqual(Model.eventIcon('system_fan'), Model.eventIcon('unheard_of'));
const when = new Date(2026, 11, 25, 16, 5), at = when.getTime() / 1000;      // local time, like the window
assert.equal(Model.shortTime(at), '25 Dec 16:05');
assert.equal(hs({mce: {corrected: 0, uncorrected: 0, day: 0}}), 'ok|Health · OK');
assert.deepEqual([...rows({mce: {corrected: 0, uncorrected: 0, day: 0}})], ['# CPU errors', 'Corrected=none in 14 days/ok']);
const errs = {fans: healthy.fans, mce: {corrected: 3, uncorrected: 0, day: 1, last_ts: at, last: 'CPU17 · bank 1'}};
assert.equal(hs(errs), 'ok|Health · OK');                                      // corrected ones are counted, not flagged
assert.deepEqual([...rows(errs)].slice(3), ['# CPU errors', 'Corrected=3 in 14 days · 1 in 24 h/ok', 'Last=25 Dec 16:05 · CPU17 · bank 1/ok']);
assert.equal(rows({mce: {corrected: 2, uncorrected: 0, day: 0, last_ts: at, last: ''}})[1], 'Corrected=2 in 14 days/ok');
const fatal = {fans: crit.fans, drives: dying.drives, mce: {corrected: 3, uncorrected: 1, unacked: 1, day: 1, last_ts: at, last: 'CPU3 · bank 5'}};
assert.equal(hs(fatal), 'danger|CPU error · 1 uncorrected');                    // outranks everything else
assert.ok(rows(fatal).includes('Uncorrected=1 in 14 days/danger'));
const acked = {mce: {corrected: 3, uncorrected: 1, unacked: 0, day: 0, last_ts: at, last: 'CPU3 · bank 5'}};
assert.equal(hs(acked), 'ok|Health · OK');                                     // its event was cleared: chip calm,
assert.ok(rows(acked).includes('Uncorrected=1 in 14 days/danger'));            // the count stays
assert.deepEqual([...rows({mce: null})], []);
const t = (name, c, status) => ({name, c, status: status || 'ok'});
const th = list => { const s = Model.thermalSummary(list); return s.level + '|' + s.text; };
assert.equal(th(undefined), '|');
assert.equal(th([t('CPU', 58), t('NVMe', 59)]), '|');
assert.equal(th([t('CPU', 58), t('GPU', 87, 'throttling')]), 'warn|GPU throttling · 87°C');
assert.equal(th([t('GPU', 87, 'throttling'), t('NVMe', 86, 'alarm')]), 'warn|Thermal alarm · NVMe 86°C');
assert.equal(th([t('NVMe', 86, 'alarm'), t('RAM', 90, 'critical'), t('GPU', 87, 'throttling')]), 'danger|Overheating · RAM 90°C');
const warm = {temps: [t('CPU', 58), t('NVMe', 86, 'alarm'), t('RAM', 90, 'critical')]};
assert.equal(hs({temps: [t('CPU', 58)]}), 'ok|Health · OK');
assert.deepEqual([...rows(warm)], ['# Temperatures', 'CPU=58°C/ok', 'NVMe=86°C · alarm/warn', 'RAM=90°C · critical/danger']);
assert.equal(hs(warm), 'danger|Overheating · RAM 90°C');
assert.equal(hs({temps: [t('NVMe', 86, 'alarm')], fans: pumpDead.fans}), 'warn|Fan stopped · Pump');   // fan before temperature
assert.equal(hs({temps: warm.temps, fans: pumpDead.fans, drives: oldDrive.drives}), 'danger|Overheating · RAM 90°C');
assert.equal(hs({temps: warm.temps, fans: crit.fans}), 'danger|Fan stopped · Pump');
assert.equal(rows({fans: healthy.fans, temps: warm.temps, drives: healthy.drives})[3], '# Temperatures');
assert.deepEqual([...rows({mce: {}})], []);
assert.equal(Model.eventUnread({read: 0}, true, 'notify'), true);
assert.equal(Model.eventUnread({read: 0}, true, ''), true);             // a kind without an alert setting (a spike)
assert.equal(Model.eventUnread({read: 0}, undefined, 'toast'), true);   // prefs not loaded yet: alerts default on
assert.equal(Model.eventUnread({read: 0}, true, 'none'), false);        // muted kind: logged, never "unread"
assert.equal(Model.eventUnread({read: 0}, false, 'notify'), false);     // alerts off
assert.equal(Model.eventUnread({read: 1}, true, 'notify'), false);
assert.equal(Model.eventUnread(null, true, 'notify'), false);
assert.equal(Model.eventLine('qs', 'App closed: qs'), 'qs — App closed');
assert.equal(Model.eventLine('colab', 'App started: colab'), 'colab — App started');
assert.equal(Model.eventLine('Firefox', 'Firefox started using the microphone'), 'Firefox started using the microphone');
assert.equal(Model.eventLine('steam', 'Blocked from launching'), 'steam — Blocked from launching');
assert.equal(Model.eventLine('', 'System booted'), 'System booted');
assert.equal(Model.eventLine('x', ': x'), ': x');
assert.equal(Model.eventLine(undefined, undefined), '');
assert.equal(Model.chartCeiling(100, 2), 10);        // CPU idling: a 0-10 scale
assert.equal(Model.chartCeiling(100, 8.6), 10);
assert.equal(Model.chartCeiling(100, 9), 25);
assert.equal(Model.chartCeiling(100, 21), 25);
assert.equal(Model.chartCeiling(100, 40), 50);
assert.equal(Model.chartCeiling(100, 79), 100);
assert.equal(Model.chartCeiling(100, 250), 100);     // never past the metric's own limit
assert.equal(Model.chartCeiling(100, 0), 10);
assert.equal(Model.chartCeiling(-1, 0), 10);         // unbounded metrics keep their own rule
assert.equal(Model.chartCeiling(-1, 1000), 1150);
const pr = (name, pid, cpu, extra) => Object.assign({name, pid, cpu, mem: 1, io_kbs: 2, gpu: 0, instances: 1}, extra);
const grouped = Model.groupProcs([pr('Hermes', 10, 0.47, {instances: 3, rss_mb: 512.6, nr: 3, publisher: 'Unknown'}),
  pr('quickshell', 20, 1.5), pr('Hermes', 11, 0.9, {instances: 3, rss_mb: 369.9, nt: 4}), pr('hermes', 12, 0.3),
  pr('Hermes', 13, 0.13, {instances: 3, rss_mb: null})]);
assert.deepEqual([...grouped].map(g => g.name + ':' + g.pid + ':' + g.cpu + ':' + g.instances), ['Hermes:11:1.5:3', 'quickshell:20:1.5:1', 'hermes:12:0.3:1']);
assert.deepEqual([grouped[0].mem, grouped[0].io_kbs, grouped[0].rss_mb, grouped[0].nr, grouped[0].nt, grouped[0].publisher], [3, 6, 882.5, 3, 4, 'Unknown']);
assert.ok(!('nr' in grouped[1]) && !('topCpu' in grouped[0]));                 // no traffic claimed where none was measured
assert.equal(Model.groupProcs([pr('a', 1, 1, {instances: 7})])[0].instances, 7);   // more of them outside the top list
assert.deepEqual([...Model.groupProcs(undefined)], []);
assert.equal(Model.groupProcs([pr('constructor', 1, 1), pr('constructor', 2, 1)]).length, 1);
const bh = d => { const b = Model.barHealth(d); return b.level + '|' + b.text; };
const tickAt = (ts, health) => ({ts, health});
assert.equal(bh(null), '|');
assert.equal(bh(tickAt(1000, null)), '|');
assert.equal(bh(tickAt(1000, Object.assign({ts: 990}, healthy))), '|');                 // all well: the bar says nothing
assert.equal(bh(tickAt(1000, Object.assign({ts: 990}, pumpDead))), 'warn|Fan stopped · Pump');
assert.equal(bh(tickAt(1000, Object.assign({ts: 990}, fatal))), 'danger|CPU error · 1 uncorrected');
assert.equal(bh(tickAt(1000, Object.assign({ts: 820}, fatal))), 'danger|CPU error · 1 uncorrected');
assert.equal(bh(tickAt(1000, Object.assign({ts: 819}, fatal))), '|');                   // minute pass stopped: no claim
assert.equal(bh(tickAt(1000, Object.assign({ts: 1006}, fatal))), '|');
assert.equal(bh(tickAt(1000, Object.assign({}, fatal))), '|');
assert.equal(bh(tickAt(1000, {ts: 990, fans: [fan('<b>A&B</b>', 0, 'stopped')]})), 'warn|Fan stopped · bAB/b');   // tooltip-safe
assert.equal(Model.eventRole('system_mce'), 'info');
assert.equal(Model.eventRole('system_mce_uc'), 'danger');
assert.notEqual(Model.eventIcon('system_mce_uc'), Model.eventIcon('unheard_of'));
JS
  check_eq "health: chip names the worst drive or a stopped fan, the panel lists every fan and drive" 0 "$?"
  # The window is created with the bar and stays loaded: nothing in it may
  # tick while it is closed.
  check_run "window: no timer runs unconditionally while it is closed" \
    awk '/^ *Timer \{/ { timer = 1; n++ }
         timer && /running: true/ { bad = 1 }
         timer && /\}/ && !/\{/ { timer = 0 }
         END { exit !(n && !bad) }' "$window"
fi

finish
