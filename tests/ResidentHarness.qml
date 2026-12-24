import QtQuick
import Quickshell
import Quickshell.Io

// Drives the checked-in ResidentCollector.qml and a real worker in an
// offscreen Quickshell. tests/resident.py copies this file next to private
// copies of ResidentCollector.qml and Model.js: Quickshell only resolves
// types inside the folder it was started on.
ShellRoot {
  id: root

  property int step: 0
  property int waited: 0
  property int samples: 0
  property int empties: 0
  property string engine: ""
  property int firstPid: 0
  property int secondPid: 0

  function workerEnv() {
    var env = {}
    var keys = ["PATH", "HOME", "LC_ALL", "OMCONTROL_DATA_DIR", "OMCONTROL_DB", "OMCONTROL_RUN_DIR",
                "OMC_PROC_ROOT", "OMC_NVIDIA_SMI", "OMC_PACMAN_LOG"]
    for (var i = 0; i < keys.length; i++) env[keys[i]] = String(Quickshell.env(keys[i]))
    return env
  }

  property bool finished: false
  function done(verdict) {
    if (!root.finished) console.log("RESIDENT_TEST " + verdict)
    root.finished = true
    Qt.quit()
  }

  function expect(ok, what) {
    if (!ok) done("FAIL step " + root.step + ": " + what)
    return ok
  }

  function next() {
    root.step += 1
    root.waited = 0
  }

  function send(signal, pid) {
    killer.command = ["/usr/bin/kill", "-" + signal, String(pid)]
    killer.running = true
  }

  ResidentCollector {
    id: res
    environment: root.workerEnv()
    script: Quickshell.env("OMC_TEST_BACKEND") + "/resident.py"
    onSampled: function(text) {
      if (text === "null") {
        root.empties += 1
        return
      }
      root.samples += 1
      try { root.engine = JSON.parse(text).collector_engine } catch (e) { root.engine = "unparsed" }
    }
  }

  Process { id: killer }
  Process {
    id: holder
    command: ["/usr/bin/flock", "-x", Quickshell.env("OMCONTROL_DATA_DIR") + "/.omc_collect.lock", "/usr/bin/sleep", "3"]
  }

  Timer {
    interval: 100
    running: true
    repeat: true
    onTriggered: {
      if (root.finished) return
      root.waited += 1
      if (root.waited > 80) return root.done("FAIL step " + root.step + ": timed out")
      switch (root.step) {
        case 0: // off: every poll belongs to the one-shot collector
          if (root.expect(res.poll() === false && !res.running, "started while off")) root.next()
          break
        case 1: // on: start it, but this poll is still a one-shot
          res.wanted = true
          if (root.expect(res.poll() === false, "took the poll that started it")) root.next()
          break
        case 2:
          if (!res.running || !res.pid) break
          root.firstPid = res.pid
          if (root.expect(res.poll() === true && res.busy, "did not take a poll")
              && root.expect(res.poll() === true, "second poll while busy went to the one-shot")) root.next()
          break
        case 3:
          if (root.samples < 1) break
          if (root.expect(root.samples === 1 && root.engine === "resident" && !res.busy, "first sample: "
                          + root.samples + " " + root.engine)
              && root.expect(res.poll() === true, "second tick")) root.next()
          break
        case 4: // same process, and the poll made while busy was not queued
          if (root.samples < 2 || root.waited < 12) break
          if (root.expect(root.samples === 2 && res.pid === root.firstPid, "samples " + root.samples)) {
            root.send("KILL", res.pid)
            root.next()
          }
          break
        case 5: // unrequested exit: back off, polls go to the one-shot
          if (res.running) break
          if (root.expect(res.failures === 1 && res.retryAt > Date.now() + 3000, "no backoff")
              && root.expect(res.poll() === false && !res.running, "restarted inside the backoff")) {
            res.retryAt = 0
            root.expect(res.poll() === false, "restart poll")
            root.next()
          }
          break
        case 6:
          if (!res.running || !res.pid) break
          root.secondPid = res.pid
          if (root.expect(root.secondPid !== root.firstPid && res.poll() === true, "fresh worker")) root.next()
          break
        case 7: // a good sample clears the failure count; then "update" the backend
          if (root.samples < 3) break
          if (root.expect(res.failures === 0, "failures kept after a good sample")) {
            // sed -i replaces the file: same bytes, new inode.
            killer.command = ["/usr/bin/sed", "-i", "s/^$//", Quickshell.env("OMC_TEST_BACKEND") + "/nvml.py"]
            killer.running = true
            root.next()
          }
          break
        case 8:
          if (root.waited < 3) break
          if (root.expect(res.poll() === true, "poll after the update")) root.next()
          break
        case 9: // changed on disk: no sample from stale code, no backoff, restart at once
          if (res.running) break
          if (root.expect(root.samples === 3 && res.failures === 0 && res.retryAt <= Date.now(), "update: "
                          + res.exitCode + " " + res.failures)
              && root.expect(res.poll() === false, "restart after update")) root.next()
          break
        case 10: // someone else keeps the collector lock: replies carry no sample
          if (!res.running || !res.pid) break
          if (root.expect(res.pid !== root.secondPid, "same worker after update")) {
            holder.running = true
            root.next()
          }
          break
        case 11: // five in a row: hand the polls back to the one-shot collector
          if (root.waited < 3) break
          if (res.running) {
            if (!res.busy) res.poll()
            break
          }
          if (root.expect(root.samples === 3 && root.empties === 5 && res.failures === 1, "empty replies: "
                          + root.empties + " " + res.failures)) {
            res.retryAt = 0
            root.expect(res.poll() === false, "restart after empty replies")
            root.next()
          }
          break
        case 12: // freeze the fresh worker
          if (!res.running || !res.pid) break
          res.stallMs = 700
          root.send("STOP", res.pid)
          root.next()
          break
        case 13:
          if (root.waited < 3) break
          if (root.expect(res.poll() === true && res.busy, "poll to the frozen worker")) root.next()
          break
        case 14: // no reply: SIGTERM stays pending on a stopped process, SIGKILL ends it
          if (res.running) break
          if (root.expect(root.samples === 3 && res.failures === 2 && !res.busy && !res.stalled, "stall")) {
            res.retryAt = 0
            root.expect(res.poll() === false, "restart after stall")
            root.next()
          }
          break
        case 15: // switched off while running: stop, and no failure recorded
          if (!res.running) break
          res.wanted = false
          if (root.expect(res.poll() === false, "stop poll")) root.next()
          break
        case 16:
          if (res.running) break
          if (root.expect(res.failures === 2 && !res.stopping && res.poll() === false && !res.running, "stop"))
            root.done("PASS")
          break
      }
    }
  }
}
