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
fi

finish
