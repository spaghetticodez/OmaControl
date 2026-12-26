// Data parsing + formatting for OmaControl.
// Pure JS so it stays testable; all input is shell script JSON output.

.pragma library

// Coalesce edits before start; edits after stdin closes wait for the next
// process. Never terminate a writer or replay an unrelated, stale setting.
function queuePrefs(proc, changes) {
  var patch = proc.pending ? JSON.parse(proc.pending) : {}
  for (var key in changes) patch[key] = changes[key]
  proc.pending = JSON.stringify(patch)
  if (!proc.running && proc.stdinEnabled) proc.running = true
}

function sendPrefs(proc) {
  proc.write(proc.pending)
  proc.pending = ""
  proc.stdinEnabled = false
}

function finishPrefs(proc) {
  proc.stdinEnabled = true
  if (proc.pending && !proc.running) proc.running = true
}

// Mutations must run in order, even during the gap between process exit and
// the deferred callback. Detail reads instead need only the last selection.
function nextAction(proc) {
  proc.active = proc.queue.length > 0
  if (!proc.active) return
  proc.command = proc.queue[0]
  proc.queue = proc.queue.slice(1)
  proc.running = true
}

function requestDetail(proc, command) {
  if (proc.active) {
    proc.superseded = true
    proc.pending = command // null when the panel was closed
  } else if (command) {
    proc.active = true
    proc.command = command
    proc.running = true
  }
}

function finishDetail(proc) {
  var accept = !proc.superseded
  var pending = proc.pending
  proc.active = false
  proc.superseded = false
  proc.pending = null
  if (pending) requestDetail(proc, pending)
  return accept
}

// ---- resident collector supervision (ResidentCollector.qml)
// One decision per poll. Whenever the worker cannot take the poll the caller
// starts collect.sh as before, so a dead or disabled worker costs nothing.

function residentPoll(st, now) {
  if (!st.wanted) return st.running ? "stop" : "oneshot"
  if (!st.running) return now >= st.retryAt ? "start" : "oneshot"
  return st.busy ? "wait" : "tick"
}

// A reply arrived. true: five polls in a row brought no sample, so stop the
// worker and let the one-shot collector try (it backs off like any failure).
function residentReplied(st, sample) {
  st.busy = false
  if (sample) {
    st.failures = 0
    st.empty = 0
    return false
  }
  st.empty += 1
  return st.empty >= 5
}

// Exit 3 means its code changed on disk: start a fresh one on the next poll.
// Any other unrequested exit backs off 5 s, 10 s, ... up to 5 minutes.
function residentExited(st, code, now) {
  st.busy = false
  st.stalled = false
  st.empty = 0
  if (st.stopping) {
    st.stopping = false
  } else if (code === 3) {
    st.retryAt = now
  } else {
    st.failures += 1
    st.retryAt = now + Math.min(300000, 5000 * Math.pow(2, st.failures - 1))
  }
}

// ---- formatting

function fmtPct(v) {
  if (!isFinite(v) || v < 0) return "--"
  return v.toFixed(1) + "%"
}

function fmtTemp(v) {
  if (!isFinite(v) || v <= 0) return "--"
  return Math.round(v) + "°C"
}

function fmtMem(mb) {
  if (!isFinite(mb) || mb < 0) return "--"
  if (mb >= 1024) return (mb / 1024).toFixed(1) + " GB"
  return Math.round(mb) + " MB"
}

function fmtMemShort(mb) {
  if (!isFinite(mb) || mb <= 0) return "-"
  if (mb >= 1024) return (mb / 1024).toFixed(1) + "G"
  return Math.round(mb) + "M"
}

function fmtRateShort(kbs) {
  if (!isFinite(kbs) || kbs <= 0) return "-"
  if (kbs >= 1024) return (kbs / 1024).toFixed(1) + "M"
  if (kbs < 1) return "<1K"
  return Math.round(kbs) + "K"
}

// ---- rate/size/time formatting (theme colors live in QML, not here) ----

// Compact one-token forms for the bar label.
function fmtPctShort(v) { return isFinite(v) && v >= 0 ? Math.round(v) + "%" : "--" }
function fmtTempShort(v) { return isFinite(v) && v > 0 ? Math.round(v) + "°" : "--" }
function fmtFreqShort(mhz) { return isFinite(mhz) && mhz > 0 ? (mhz >= 1000 ? (mhz / 1000).toFixed(2) + "G" : Math.round(mhz) + "M") : "--" }

function fmtRate(kbs) {
  if (!isFinite(kbs) || kbs < 0) return "--"
  if (kbs >= 1048576) return (kbs / 1048576).toFixed(1) + " GB/s"
  if (kbs >= 1024) return (kbs / 1024).toFixed(1) + " MB/s"
  return Math.round(kbs) + " KB/s"
}

function fmtUptime(secs) {
  if (!isFinite(secs) || secs < 0) return "--"
  var d = Math.floor(secs / 86400)
  var h = Math.floor((secs % 86400) / 3600)
  var m = Math.floor((secs % 3600) / 60)
  var out = ""
  if (d > 0) out += d + "d "
  if (h > 0) out += h + "h "
  out += m + "m"
  return out
}

// ---- aggregator helpers (used by the bar-stats catalog) ----

function netSumKbs(data, field) {
  if (!data || !data.nets) return 0
  var total = 0
  for (var i = 0; i < data.nets.length; i++) {
    total += data.nets[i][field] || 0
  }
  return total
}

function topDiskPct(data) {
  if (!data || !data.disks) return 0
  var top = 0
  for (var i = 0; i < data.disks.length; i++) {
    if (data.disks[i].pct > top) top = data.disks[i].pct
  }
  return top
}

function batteryPct(data) {
  if (!data || !data.battery || !data.battery.present) return 0
  return data.battery.percent
}

// ---- bar-stats catalog: every readable stat that can be shown in the bar
// icon label. Each entry returns a short one-token string for the label.
// The value functions return "--" when the stat isn't meaningful, which the
// label builder drops so only live values are shown.

function barStatsCatalog() {
  return [
    { id: "cpu",      label: "CPU",       value: function(d) { return fmtPctShort(d ? d.cpu_pct : -1) } },
    { id: "cputemp",  label: "CPU temp",  value: function(d) { return fmtTempShort(d ? d.cpu_temp : 0) } },
    { id: "cpufreq",  label: "CPU freq",  value: function(d) { return fmtFreqShort(d ? d.cpu_hz_mhz : 0) } },
    { id: "gpu",      label: "GPU",       value: function(d) { return fmtPctShort(d ? d.gpu_pct : -1) } },
    { id: "gputemp",  label: "GPU temp",  value: function(d) { return fmtTempShort(d ? d.gpu_temp : 0) } },
    { id: "gpuclock", label: "GPU clock", value: function(d) { return fmtFreqShort(d ? d.gpu_clock_mhz : 0) } },
    { id: "gpuram",   label: "GPU mem",   value: function(d) { return fmtMemShort(d ? d.gpu_mem_mb : 0) } },
    { id: "gpupwr",   label: "GPU power", value: function(d) { return isFinite(d && d.gpu_power_w) && d.gpu_power_w > 0 ? d.gpu_power_w.toFixed(0) + "W" : "--" } },
    { id: "ram",      label: "RAM",       value: function(d) { return fmtMemShort(d ? d.mem_used_mb : 0) } },
    { id: "rampct",   label: "RAM %",     value: function(d) { return d && d.mem_total_mb > 0 ? fmtPctShort(d.mem_used_mb / d.mem_total_mb * 100) : "--" } },
    { id: "swap",     label: "Swap",      value: function(d) { return fmtMemShort(d ? d.swap_used_mb : 0) } },
    { id: "load",     label: "Load",      value: function(d) { return d && isFinite(d.load_1) ? d.load_1.toFixed(1) : "--" } },
    { id: "dpct",     label: "Disk %",    value: function(d) { return fmtPctShort(topDiskPct(d)) } },
    { id: "down",     label: "Net ↓",     value: function(d) { var r = fmtRateShort(netSumKbs(d, "rx_kbs")); return r === "-" ? "0" : r } },
    { id: "up",       label: "Net ↑",     value: function(d) { var r = fmtRateShort(netSumKbs(d, "tx_kbs")); return r === "-" ? "0" : r } },
    { id: "procs",    label: "Processes", value: function(d) { return d ? String(d.proc_count) : "--" } },
    { id: "uptime",   label: "Uptime",    value: function(d) { return d ? fmtUptime(d.uptime_s) : "--" } },
    { id: "batt",     label: "Battery",   value: function(d) { return batteryPct(d) > 0 ? batteryPct(d) + "%" : "--" } }
  ]
}

function barStatById(id) {
  var cat = barStatsCatalog()
  for (var i = 0; i < cat.length; i++) {
    if (cat[i].id === id) return cat[i]
  }
  return null
}

// Value for a single selected stat id, or "" when it's not meaningful.
// Used by the bar label builder to drop dead values from multi-stat labels.
function barStatValue(data, id) {
  var entry = barStatById(id)
  if (!entry || !data) return ""
  var v = entry.value(data)
  return v && v !== "--" && v !== "-" ? v : ""
}

function barStatLabel(id) {
  var entry = barStatById(id)
  return entry ? entry.label : ""
}

// ---- alert detection
// Thresholds are read from the data itself (data.alert_thresholds — emitted
// by collect.sh / sample-json.sh from alert_prefs.json via backend/omc_prefs.py).
// The defaults below mirror that "medium" profile as a safety fallback so the
// bar keeps working even if a payload predates the thresholds field.

function alertThresholds(data) {
  if (data && data.alert_thresholds) return data.alert_thresholds
  return { cpu_pct: 90, cpu_temp: 85, gpu_temp: 85 }
}

function hasAlert(data) {
  if (!data) return false
  var th = alertThresholds(data)
  if (data.cpu_pct > th.cpu_pct) return true
  if (data.cpu_temp > th.cpu_temp) return true
  if (data.gpu_temp > th.gpu_temp) return true
  return false
}

function alertReason(data) {
  if (!data) return ""
  var th = alertThresholds(data)
  var reasons = []
  if (data.cpu_pct > th.cpu_pct) reasons.push("High CPU")
  if (data.cpu_temp > th.cpu_temp) reasons.push("CPU hot")
  if (data.gpu_temp > th.gpu_temp) reasons.push("GPU hot")
  return reasons.join(", ")
}

// ---- unread: one rule for the Events badge and for a row's unread look.
// `mode` is the alert mode of the event's kind ("" when it has none). A
// kind the user set to "none", or everything while alerts are off, is
// logged but never asks for attention.

function eventUnread(ev, alertsOn, mode) {
  return !!ev && !ev.read && alertsOn !== false && mode !== "none"
}

// ---- one line for an event row. Most messages already end with the app's
// name ("App closed: qs"); lead with the name once instead of twice.

function eventLine(app, msg) {
  app = app || ""
  msg = msg || ""
  if (!app) return msg
  var tail = ": " + app
  if (msg.length > tail.length && msg.slice(-tail.length) === tail) return app + " — " + msg.slice(0, -tail.length)
  if (msg.indexOf(app) >= 0) return msg
  return app + " — " + msg
}

// ---- chart ceiling: a percentage that stays low gets a closer scale, so 2%
// is a visible line and not a flat one at the bottom of 0-100.

function chartCeiling(maxValue, peak) {
  if (maxValue < 0) return Math.max(10, peak * 1.15)
  var steps = [0.1, 0.25, 0.5]
  for (var i = 0; i < steps.length; i++)
    if (peak * 1.15 <= maxValue * steps[i]) return maxValue * steps[i]
  return maxValue
}

// ---- one row per program. A browser or an Electron app is many processes
// under one name, and a row's actions act on that name anyway. Usage is
// summed; the PID shown is the busiest member's.

function groupProcs(list) {
  var by = {}, out = [], sums = ["cpu", "mem", "io_kbs", "gpu", "rss_mb", "swap", "gpu_mem", "nr", "nt"]
  for (var i = 0; list && i < list.length; i++) {
    var p = list[i], key = "n:" + (p.name || ""), g = by[key]
    if (!g) {
      g = {}
      for (var k in p) g[k] = p[k]
      g.members = 1
      g.topCpu = Number(p.cpu) || 0
      by[key] = g
      out.push(g)
      continue
    }
    g.members++
    for (var j = 0; j < sums.length; j++) {
      var f = sums[j]
      if (p[f] === undefined || p[f] === null) continue
      g[f] = Math.round(((Number(g[f]) || 0) + (Number(p[f]) || 0)) * 1000) / 1000
    }
    if ((Number(p.cpu) || 0) > g.topCpu) {
      g.topCpu = Number(p.cpu) || 0
      g.pid = p.pid
    }
  }
  for (var n = 0; n < out.length; n++) {
    out[n].instances = Math.max(Number(out[n].instances) || 1, out[n].members)
    delete out[n].topCpu
  }
  return out
}

// ---- health on the bar: the minute pass's summary, passed on by each tick.
// Only a problem is reported; an old summary says nothing about now.

function barHealth(data) {
  var h = data && data.health, none = { level: "", text: "" }
  if (!h || typeof h.ts !== "number" || data.ts - h.ts > 180 || data.ts - h.ts < -5) return none
  var s = healthSummary(h)
  if (s.level !== "warn" && s.level !== "danger") return none
  return { level: s.level, text: s.text.replace(/[<>&]/g, "") }
}

// ---- parse collect.sh output

function parseCollect(text) {
  try {
    return JSON.parse(text)
  } catch (e) {
    return null
  }
}

// ---- parse privacy.sh output

function parsePrivacy(text) {
  try {
    var obj = JSON.parse(text)
    return {
      devices: obj.devices || [],
      events: obj.events || []
    }
  } catch (e) {
    return { devices: [], events: [] }
  }
}

// ---- event kind styling (category color + glyph, shared by EventRow and
// EventDetailPanel so the list and the detail view always agree)

// Event kinds map to a semantic ROLE rather than a fixed color, so the QML
// layer can resolve the role against the live Omarchy theme (see
// AppWindow's `eventColor`) while these functions stay pure JS with no
// access to the Color singleton. `eventTypeColor` remains for back-compat.
function eventRole(kind) {
  if (!kind) return "neutral"
  if (kind === "app_launch" || kind === "new_app") return "ok"
  if (kind === "system_drive" || kind === "system_fan" || kind === "system_mce_uc") return "danger"
  if (kind.indexOf("system_") === 0) return "info"
  if (kind === "app_exit") return "neutral"
  if (kind === "cpu_spike" || kind === "mem_spike") return "danger"
  if (kind === "mic_access" || kind === "cam_access" || kind === "location_access") return "info"
  if (kind === "publisher_block" || kind === "unsigned_launch" || kind === "unknown_app"
      || kind === "suspicious_app") return "warn"
  if (kind.indexOf("user_") === 0) return "action"
  return "neutral"
}

// Back-compat: role -> the historical fixed hex. The app window no longer
// uses this for paint (it resolves the role through the theme instead).
function eventTypeColor(kind) {
  switch (eventRole(kind)) {
    case "ok": return "#22c55e"
    case "danger": return "#ef4444"
    case "info": return "#3b82f6"
    case "warn": return "#f59e0b"
    case "action": return "#8b5cf6"
    default: return "#94a3b8"
  }
}

function eventIcon(kind) {
  if (kind === "system_boot") return "\uf011"
  if (kind === "system_resume") return "\uf186"
  if (kind === "system_update") return "\uf019"
  if (kind === "system_drive") return "\uf0a0"
  if (kind === "system_fan") return "\uf071"
  if (kind === "system_mce" || kind === "system_mce_uc") return "\uf2db"
  if (kind === "app_launch" || kind === "new_app") return "\uf00a"
  if (kind === "app_exit") return "\uf2d8"
  if (kind === "cpu_spike" || kind === "mem_spike") return "\uf496"
  if (kind === "mic_access" || kind === "cam_access" || kind === "location_access") return "\uf124"
  if (kind === "publisher_block" || kind === "unsigned_launch" || kind === "unknown_app"
      || kind === "suspicious_app") return "\uf132"
  if (kind.indexOf("user_") === 0) return "\uf013"
  return "\uf0c3"
}

// ---- drive health (hourly reading from the collector)

function driveSummary(drives) {
  if (!drives || !drives.length) return { text: "", level: "" }
  var worst = null, healthy = 0, blind = 0, wear = -1
  for (var i = 0; i < drives.length; i++) {
    var d = drives[i]
    if (d.status === "failing" && (!worst || worst.status !== "failing")) worst = d
    else if (d.status === "warn" && !worst) worst = d
    else if (d.status === "ok") healthy++
    else if (d.status === "unknown") blind++
    if (typeof d.wear_pct === "number" && d.wear_pct > wear) wear = d.wear_pct
  }
  if (worst)
    return { text: (worst.status === "failing" ? "Drive failing" : "Drive warning") + " · " + worst.name
                   + (worst.why ? " · " + worst.why : ""),
             level: worst.status === "failing" ? "danger" : "warn" }
  var parts = []
  if (healthy) parts.push(healthy + " healthy")
  if (blind) parts.push(blind + " without health data")
  if (wear >= 0) parts.push("wear up to " + wear + "%")
  return { text: "Drives · " + parts.join(" · "), level: "ok" }
}

// ---- fans (read once a minute by the collector; only fans seen spinning)

function fanSummary(fans) {
  if (!fans || !fans.length) return { text: "", level: "" }
  var stopped = [], running = 0, lo = 0, hi = 0, critical = false
  for (var i = 0; i < fans.length; i++) {
    var f = fans[i]
    if (f.status === "stopped") {
      stopped.push(f.name)
      if (f.critical) critical = true
    }
    else if (f.rpm > 0) {
      lo = running ? Math.min(lo, f.rpm) : f.rpm
      hi = Math.max(hi, f.rpm)
      running++
    }
  }
  if (stopped.length)
    return { text: (stopped.length > 1 ? "Fans stopped · " : "Fan stopped · ") + stopped.join(", "),
             level: critical ? "danger" : "warn" }
  return { text: "Fans · " + running + " running" + (running ? " · " + (lo === hi ? hi : lo + "–" + hi) + " rpm" : ""),
           level: "ok" }
}

// ---- health chip and its panel: fans, drives, CPU machine checks and the
// collector's own cost

function shortTime(ts) {
  var d = new Date(ts * 1000), two = function(n) { return (n < 10 ? "0" : "") + n }
  return d.getDate() + " " + ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"][d.getMonth()]
         + " " + two(d.getHours()) + ":" + two(d.getMinutes())
}

// Temperatures: the worst part's own alarm, critical limit or throttling.
function thermalSummary(temps) {
  var rank = { throttling: 1, alarm: 2, critical: 3 }, worst = null
  for (var i = 0; temps && i < temps.length; i++)
    if (rank[temps[i].status] && (!worst || rank[temps[i].status] > rank[worst.status])) worst = temps[i]
  if (!worst) return { text: "", level: "" }
  if (worst.status === "throttling") return { text: worst.name + " throttling · " + worst.c + "°C", level: "warn" }
  return { text: (worst.status === "critical" ? "Overheating · " : "Thermal alarm · ") + worst.name + " " + worst.c + "°C",
           level: worst.status === "critical" ? "danger" : "warn" }
}

function healthSummary(sample) {
  var s = sample || {}, fans = s.fans || [], drives = s.drives || [], temps = s.temps || [], rows = [], i
  var fs = fanSummary(fans), ds = driveSummary(drives), ts = thermalSummary(temps)
  if (fans.length) {
    rows.push({ head: "Fans" })
    for (i = 0; i < fans.length; i++) {
      var stopped = fans[i].status === "stopped"
      rows.push({ name: fans[i].name, value: stopped ? "stopped" : fans[i].rpm + " rpm",
                  level: !stopped ? "ok" : fans[i].critical ? "danger" : "warn" })
    }
  }
  if (temps.length) {
    rows.push({ head: "Temperatures" })
    for (i = 0; i < temps.length; i++)
      rows.push({ name: temps[i].name, value: temps[i].c + "°C" + (temps[i].status === "ok" ? "" : " · " + temps[i].status),
                  level: temps[i].status === "critical" ? "danger" : temps[i].status === "ok" ? "ok" : "warn" })
  }
  if (drives.length) {
    rows.push({ head: "Drives" })
    for (i = 0; i < drives.length; i++) {
      var d = drives[i]
      var parts = [d.status === "ok" ? "healthy" : d.status === "failing" ? (d.why || "failing")
                   : d.status === "warn" ? (d.why || "warning") : "no health data"]
      if (typeof d.wear_pct === "number") parts.push("wear " + d.wear_pct + "%")
      if (typeof d.hours === "number") parts.push(d.hours + " h")
      rows.push({ name: d.name, value: parts.join(" · "),
                  level: d.status === "failing" ? "danger" : d.status === "warn" ? "warn" : "ok" })
    }
  }
  var mce = s.mce && typeof s.mce.corrected === "number" ? s.mce : null, cs = { text: "", level: "" }
  if (mce) {
    rows.push({ head: "CPU errors" })
    rows.push({ name: "Corrected", level: "ok",
                value: mce.corrected ? mce.corrected + " in 14 days" + (mce.day ? " · " + mce.day + " in 24 h" : "")
                                     : "none in 14 days" })
    if (mce.uncorrected) {
      rows.push({ name: "Uncorrected", value: mce.uncorrected + " in 14 days", level: "danger" })
      // The chip stays red until the event is cleared; the count stays.
      if (mce.unacked) cs = { text: "CPU error · " + mce.unacked + " uncorrected", level: "danger" }
    }
    if (typeof mce.last_ts === "number")
      rows.push({ name: "Last", value: shortTime(mce.last_ts) + (mce.last ? " · " + mce.last : ""), level: "ok" })
  }
  if (typeof s.collector_cpu_ms === "number") {
    rows.push({ head: "Collector" })
    rows.push({ name: s.collector_engine === "resident" ? "Per poll · resident" : "Per poll",
                value: "~" + s.collector_cpu_ms + " ms CPU · " + s.collector_wall_ms + " ms elapsed", level: "ok" })
  }
  // Worst first: an uncorrected CPU error, a failing drive, a stopped pump,
  // a part at its critical temperature, then the warnings. Corrected CPU
  // errors are counted, not flagged.
  var found = [cs, ds, fs, ts, ds, fs, ts], level = "ok", text = ""
  var want = ["danger", "danger", "danger", "danger", "warn", "warn", "warn"]
  for (i = 0; i < found.length && !text; i++)
    if (found[i].level === want[i]) { level = want[i]; text = found[i].text }
  if (!text) text = (fans.length || drives.length || temps.length || mce) ? "Health · OK" : "Health · no data"
  return { text: text, level: level, rows: rows }
}
