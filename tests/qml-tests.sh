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
fi

finish
