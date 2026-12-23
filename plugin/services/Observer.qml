import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Hyprland
import "../core/Observe.js" as Observe

// Watches Hyprland's windows to learn which apps are used together on a
// workspace (core/Observe.js). Windows are read back with `hyprctl clients`
// after each window event rather than parsed from the event, which is the
// same for opens, closes and moves and does not depend on the event format.
Item {
  id: root

  required property var apps            // providers/Apps.qml
  property string dir: Quickshell.env("HOME") + "/.local/share/omalaunch"
  readonly property string path: dir + "/observed.json"

  property var obs: Observe.empty()
  property bool loaded: false
  property int revision: 0
  property var windows: ({})            // address -> { app, ws, at }
  property var counted: ({})            // "addrA|addrB" -> true, once a pair counted
  property var pending: []              // [{ a, b, due }] co-presence checks
  property var classIndex: ({})         // normalized class -> app row key
  property bool primed: false

  // ------------------------------------------------------------ queries

  // Suggested group for an app row key ([] when none), only among installed apps.
  function suggestFor(appKey) {
    if (!root.loaded) return []
    var known = ({})
    for (var c in root.classIndex) known[root.classIndex[c]] = true
    return Observe.suggestFor(root.obs, appKey, Date.now(), known)
  }

  function update(fn) {
    fn(root.obs)
    root.revision += 1
    saveTimer.restart()
  }

  function dismiss(appKey, others) { update(function(o) { others.forEach(function(b) { Observe.dismiss(o, appKey, b) }) }) }
  function noteIgnored(appKey, group) { var stopped = false; update(function(o) { stopped = Observe.noteIgnored(o, appKey, group) }); return stopped }
  function noteAccepted(group) { update(function(o) { Observe.noteAccepted(o, group) }) }

  // ------------------------------------------------------- class -> app

  Connections {
    target: root.apps
    function onItemsChanged() { root.rebuildIndex() }
  }

  function rebuildIndex() {
    var index = ({})
    ;(root.apps.items || []).forEach(function(a) {
      var key = "apps:" + a.id
      var e = DesktopEntries.byId(a.id)
      if (e && e.startupClass) index[Observe.normalizeClass(e.startupClass)] = key
      var byId = Observe.normalizeClass(a.id)
      if (!index[byId]) index[byId] = key
    })
    root.classIndex = index
    if (!root.primed && (root.apps.items || []).length) { root.primed = true; refresh() }
  }

  function appFor(cls) {
    return root.classIndex[Observe.normalizeClass(cls)] || ""
  }

  // ------------------------------------------------------------ windows

  Connections {
    target: Hyprland
    function onRawEvent(event) {
      var name = event ? String(event.name) : ""
      if (name === "openwindow" || name === "closewindow" || name === "movewindow" || name === "movewindowv2")
        refreshTimer.restart()
    }
  }

  Timer { id: refreshTimer; interval: 400; onTriggered: root.refresh() }

  Process {
    id: clients
    command: ["hyprctl", "-j", "clients"]
    stdout: StdioCollector { id: clientsOut }
    onExited: root.diff(clientsOut.text)
  }

  function refresh() {
    if (!root.primed) return
    if (clients.running) { refreshTimer.restart(); return }
    clients.running = true
  }

  // Windows present when the launcher starts are taken as found: they
  // neither count as opened nor pair with each other.
  property bool firstRead: true

  function diff(text) {
    var list = []
    try { list = JSON.parse(text) } catch (e) { return }
    var now = Date.now()
    var next = ({})
    var opened = []
    var moved = []
    list.forEach(function(c) {
      var addr = String(c.address || "")
      var ws = c.workspace ? String(c.workspace.name || c.workspace.id) : ""
      if (!addr || !ws || ws.indexOf("special") === 0) return
      var app = root.appFor(c["class"] || c.initialClass)
      if (!app) return
      var old = root.windows[addr]
      next[addr] = { app: app, ws: ws, at: old ? old.at : (root.firstRead ? 0 : now) }
      if (!old && !root.firstRead) opened.push(addr)
      else if (old && old.ws !== ws) moved.push(addr)
    })
    root.windows = next
    var first = root.firstRead
    root.firstRead = false
    if (first || (!opened.length && !moved.length)) return

    var adds = []
    update(function(o) {
      opened.forEach(function(addr) {
        var w = next[addr]
        Observe.noteOpen(o, w.app, now)
        for (var other in next) {
          var v = next[other]
          if (other === addr || v.ws !== w.ws || v.app === w.app) continue
          var key = other < addr ? other + "|" + addr : addr + "|" + other
          if (root.counted[key]) continue
          if (v.at && now - v.at <= Observe.SEQUENCE_MS) {
            Observe.notePair(o, v.app, w.app, 1, now)
            root.counted[key] = true
          } else {
            adds.push({ a: other, b: addr, due: now + Observe.TOGETHER_MS })
          }
        }
      })
    })
    // A window moved next to others: only time spent together counts.
    moved.forEach(function(addr) {
      var w = next[addr]
      for (var other in next) {
        var v = next[other]
        if (other !== addr && v.ws === w.ws && v.app !== w.app) adds.push({ a: other, b: addr, due: now + Observe.TOGETHER_MS })
      }
    })
    if (adds.length) { root.pending = root.pending.concat(adds); togetherTimer.start() }
  }

  Timer {
    id: togetherTimer
    interval: 30000
    repeat: true
    onTriggered: root.checkTogether()
  }

  function checkTogether() {
    var now = Date.now()
    var keep = []
    var due = []
    root.pending.forEach(function(p) { (p.due <= now ? due : keep).push(p) })
    root.pending = keep
    if (!keep.length) togetherTimer.stop()
    var pairs = []
    due.forEach(function(p) {
      var a = root.windows[p.a], b = root.windows[p.b]
      var key = p.a < p.b ? p.a + "|" + p.b : p.b + "|" + p.a
      if (!a || !b || a.ws !== b.ws || a.app === b.app || root.counted[key]) return
      root.counted[key] = true
      pairs.push(a.at <= b.at ? [a.app, b.app] : [b.app, a.app])
    })
    if (pairs.length) update(function(o) { pairs.forEach(function(p) { Observe.notePair(o, p[0], p[1], 0.5, now) }) })
  }

  // ------------------------------------------------------------ storage

  Component.onCompleted: mkdir.running = true
  Component.onDestruction: flush()

  Process {
    id: mkdir
    command: ["mkdir", "-p", root.dir]
    onExited: file.path = root.path
  }

  FileView {
    id: file
    watchChanges: false
    printErrors: false
    atomicWrites: true
    onLoaded: {
      var raw = null
      try { raw = JSON.parse(text()) } catch (e) { raw = null }
      root.obs = Observe.upgrade(raw)
      Observe.prune(root.obs, Date.now())
      root.loaded = true
      root.revision += 1
    }
    onLoadFailed: { root.obs = Observe.empty(); root.loaded = true }
  }

  Timer {
    id: saveTimer
    interval: 5000
    onTriggered: if (root.loaded) file.setText(JSON.stringify(root.obs))
  }

  function flush() {
    if (!saveTimer.running) return
    saveTimer.stop()
    if (root.loaded) file.setText(JSON.stringify(root.obs))
  }
}
