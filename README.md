# OmaControl

A task manager in your Omarchy top bar: live CPU, memory, GPU, disk and
network stats, per-app history, process control, and alerts when an app uses
your camera, microphone or location.

<img width="1600" height="1120" alt="OmaControl preview" src="https://github.com/user-attachments/assets/df68baa0-a1b8-4d63-8e0e-78bf6dcaf091" />

This is a fork of [Davedes83/OmaControl](https://github.com/Davedes83/OmaControl)
with performance, privacy and accuracy fixes (see below).

**Tested on Omarchy 4.6.3** (2026-12-24). This fork keeps the OmaControl
name and plugin ID and selectively backports fixes from upstream.

## Install

```bash
omarchy plugin add https://github.com/spaghetticodez/OmaControl.git --enable
```

Pick a bar section when asked. Update later with
`omarchy plugin update davedes.omcontrol`.

Needs `sqlite3` and `python3`. GPU stats use `nvidia-smi` or AMD's sysfs.

## Use

- **Left-click** opens the app window: live graphs, running apps, alerts,
  events and settings.
- **Middle-click** refreshes.
- **Right-click** opens a menu: jump to a tab, apply rules, stop the top
  process.

From the app window you can stop, pause, resume or reprioritize an app, or
block it from starting again. History is kept in
`~/.local/share/omcontrol/history.db`.

In **Activity**, select CPU, memory or I/O under **Pressure** to see how
much time at least one task spent waiting for that resource. These are Linux
PSI `some` 10-second averages, not utilization. The live reading updates on
each poll; history keeps one snapshot per minute for 24 hours. An em dash
means unavailable. Pressure is system-wide, not attributed to specific apps.

Activity has one **Health** chip, right of the pressure pills. It reads
`Health · OK`, or names the problem in amber or red. A click opens a panel
with every fan, every drive and the collector's cost; a click elsewhere or
Escape closes it.

A problem also shows on the bar without opening the window: the widget's
icon becomes a warning sign in amber (a warning) or red (a failure), and the
tooltip names it. The bar reads the collector's once-a-minute summary.

The collector row shows approximate CPU and elapsed milliseconds per poll,
including completed helpers, not the cost of the whole shell. `omcontrol
status --json` exposes `psi`, `collector_cpu_ms`, `collector_wall_ms` and
`collector_engine` when a fresh sample is available.

Boot, resume (at least a minute asleep) and completed package upgrades appear
as read events without notifications. Upgrade tracking starts at the end of
`/var/log/pacman.log` if readable. Only counts and versions of Omarchy,
linux-omarchy, NVIDIA utilities, Hyprland and Quickshell are recorded.

**Drive health** is read once an hour from UDisks, when it is already
running: the SMART verdict of each fixed drive, bad sectors or media errors,
and NVMe wear, listed per drive in the Health panel. A drive that starts
reporting a failure turns the chip red (`Drive failing · <model> · <why>`),
is logged as an event and raises one critical notification (none when alerts
are switched off). Serial numbers are not read. `omcontrol status --json`
lists the drives under `drives`.

**Fans** are read once a minute from the kernel's hwmon sensors
(`/sys/class/hwmon/*/fan*_input`), when the board's sensor driver is loaded.
The Health panel lists each fan with its speed. Fans seen spinning since
boot count, and so do the ones you named or marked critical, so a named fan
that is dead at boot is reported; other empty headers stay out of it. A fan that was spinning
and then reads 0 twice in a row turns the chip amber (`Fan stopped ·
fan2`); there is no event or notification, because some fans stop
on purpose at low temperature. `omcontrol status --json` lists each fan
under `fans`. Without a sensor driver the panel has no Fans section. To name
a fan,
add `fanNames` to `barstats.json`, keyed by sensor chip and channel:
`printf '{"fanNames":{"nct6687/2":"Pump"}}' | backend/prefs.py merge`.
A fan that must never stop, such as a pump, can be listed in `fanCritical`
(`{"fanCritical":["nct6687/2"]}`): when it stops the chip turns red, an
event is logged and one critical notification is raised (none when alerts
are switched off).

**Temperatures** are read once a minute from the same hwmon sensors: the
hottest reading of each kind of part (CPU, RAM, NVMe, chipset, network,
board), plus an NVIDIA card's temperature from the collector's cached device
dump. The chip turns amber when a part raises its own temperature alarm or
the card reports thermal throttling, and red when a part reaches its
critical limit. There is no event or notification for these; CPU and GPU
temperature alerts are separate and unchanged.

**CPU errors** (machine checks) are read from the kernel log every five
minutes with `journalctl -k`, when your user may read it. Each one becomes
an event with the CPU, the bank and the status word it came with (the
status word tells one kind of error from another). The Health panel counts
them over 14 days from its own record, so clearing the Events list does not
reset the count. Corrected ones do not change the chip. An uncorrected one
turns the chip red and raises one critical notification (none when alerts
are switched off); clearing its event calms the chip, the count stays. Only the AMD status line the kernel decodes is recognised.
`omcontrol status --json` has the counts under `mce`.

The plugin folder also has a command-line tool:

```bash
~/.config/omarchy/plugins/davedes.omcontrol/omcontrol status
~/.config/omarchy/plugins/davedes.omcontrol/omcontrol --help
```

### Keep the sampler loaded between polls (optional, off by default)

Every poll normally starts the collector, Python and `nvidia-smi` from
scratch. The resident engine keeps the process sampler and one NVML handle
loaded in a helper process instead. On the development machine (Ryzen 9
7950X, NVIDIA) that cut collector CPU by about 28% per poll for about 43 MiB
of memory. The same collector still writes history, events and alerts.

```bash
printf '{"residentCollector":true}' |
  python3 ~/.config/omarchy/plugins/davedes.omcontrol/backend/prefs.py merge
```

The bar picks the change up within 30 seconds; `false` switches back the
same way. While it is active, **Activity** shows `· resident` after the
collector cost and `omcontrol status --json` reports
`"collector_engine": "resident"`.

The helper has no socket and takes no commands; it ends with the shell. If
it exits, stalls or returns nothing five times in a row, the bar goes back
to the normal collector and tries the helper again later (5 seconds, then
doubling up to 5 minutes). With NVML the GPU temperature is in whole
degrees. The optional systemd sampler below always uses the normal collector.

### Record history while the shell is closed (optional)

```bash
systemctl --user enable --now ~/.config/omarchy/plugins/davedes.omcontrol/systemd/omcontrol-collect.service
```

## What this fork changes

- **Lighter:** the collector uses about 70% less CPU per update and no
  longer pauses on each update.
- **Live CPU:** the process list shows what is using the CPU right now, like
  `top`, instead of an average over each process's lifetime.
- **Private:** command lines (which can hold passwords or tokens) are no
  longer saved to the history database, and old ones are wiped.
- **AMD CPU temperature** works (it showed 0 °C on Ryzen boards).
- Smaller fixes: btrfs subvolumes show as one disk, short-lived state lives
  in RAM instead of on disk, and collector errors are no longer hidden.

## Remove

```bash
systemctl --user disable --now omcontrol-collect
omarchy plugin remove davedes.omcontrol
rm -rf ~/.local/share/omcontrol   # optional: permanently deletes history and settings
```

## Development

```bash
tests/run-tests.sh bash
tests/run-tests.sh "bash --posix"
```

CI runs the tests under `dash`, `bash` and `bash --posix`, plus shellcheck
and shfmt. Tests use throwaway data, never your real history.

## Credits

OmaControl was created by **Davedes83**:
[github.com/Davedes83/OmaControl](https://github.com/Davedes83/OmaControl).
Like the plugin? ♥️ it on the Omarchy Marketplace to help others find it,
and support the author:

<a href='https://ko-fi.com/O3N726LJT4' target='_blank'><img height='36' style='border:0px;height:36px;' src='https://storage.ko-fi.com/cdn/kofi5.png?v=6' border='0' alt='Buy Me a Coffee at ko-fi.com' /></a>

MIT license.
