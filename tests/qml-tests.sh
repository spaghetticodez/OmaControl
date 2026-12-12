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

finish
