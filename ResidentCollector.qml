import QtQuick
import Quickshell.Io
import "Model.js" as Model

// Optional collector engine (barstats.json "residentCollector": true).
//
// Keeps backend/resident.py alive and asks it for one sample per poll over
// its stdin/stdout pipes, instead of starting collect.sh, Python and
// nvidia-smi from scratch every time. The worker still runs the unchanged
// collect.sh for each sample; see backend/resident.py.
//
// The one-shot collector stays the fallback for every poll the worker does
// not take: while it is off, starting, backing off after an exit or a run of
// empty replies, or after its code changed on disk. A poll is never sent
// twice.
Item {
  id: res
  visible: false

  property bool wanted: false
  property var environment: ({})
  property string script: ""
  // No reply for this long: SIGTERM, and SIGKILL one interval later. The
  // worker gives collect.sh 10 s + 2 s itself, so this only fires when the
  // worker is the part that hangs.
  property int stallMs: 20000

  readonly property bool running: worker.running
  readonly property int pid: worker.running ? worker.processId : 0
  property bool busy: false
  property bool stalled: false
  property bool stopping: false
  property int empty: 0
  property int failures: 0
  property double retryAt: 0
  property int exitCode: -1

  // One line per answered poll: collect.sh's JSON, or "null".
  signal sampled(string text)

  // true: the worker has this poll. false: run collect.sh now.
  function poll() {
    switch (Model.residentPoll(res, Date.now())) {
      case "tick":
        res.busy = true
        watchdog.restart()
        worker.write("tick\n")
        return true
      case "wait":
        return true
      case "start":
        res.exitCode = -1
        worker.running = true
        return false
      case "stop":
        res.stopping = true
        worker.running = false
        return false
    }
    return false
  }

  Process {
    id: worker
    clearEnvironment: true
    environment: res.environment
    stdinEnabled: true
    command: ["/usr/bin/python3", "-I", res.script]
    stdout: SplitParser {
      onRead: function(line) {
        watchdog.stop()
        if (Model.residentReplied(res, line !== "null")) worker.running = false
        res.sampled(line)
      }
    }
    onExited: function(exitCode, exitStatus) { res.exitCode = exitCode }
    onRunningChanged: {
      if (running) return
      watchdog.stop()
      Model.residentExited(res, res.exitCode, Date.now())
    }
  }

  Timer {
    id: watchdog
    interval: res.stallMs
    repeat: true
    onTriggered: {
      if (res.stalled) {
        worker.signal(9)
      } else {
        res.stalled = true
        worker.running = false
      }
    }
  }
}
