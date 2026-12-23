import QtQuick
import Quickshell
import Quickshell.Io
import Quickshell.Hyprland
import "../core/Observe.js" as Observe

// Watches Hyprland's windows to learn which apps are used together, on
// which workspace, and how a combo's windows are laid out (core/Observe.js,
// docs/SPEC.md §3.1). Windows are read back with `hyprctl clients` after each
// window event rather than parsed from it: the same for opens, closes and
// moves, whatever the event format.
Item {
  id: root

  required property var apps            // providers/Apps.qml
  required property var store           // services/Store.qml (stored combos)
  property string dir: Quickshell.env("HOME") + "/.local/share/omalaunch"
  readonly property string path: dir + "/observed.json"
  readonly property string logPath: dir + "/combos-log.jsonl"
  readonly property string configPath: (Quickshell.env("XDG_CONFIG_HOME") || Quickshell.env("HOME") + "/.config") + "/omalaunch/combos.json"

  property var obs: Observe.empty()
  property bool loaded: false
  property int revision: 0
  property var windows: ({})            // address -> { app, ws, at, x, y, w, h, floating }
  property var others: ({})             // workspace -> windows of no known app
  property var monitors: []             // [{ id, x, y, w, h, ws }] logical pixels
  property var counted: ({})            // "addrA|addrB" -> true once a pair counted
  property var pending: []              // [{ a, b, due }] co-presence checks
  property var classIndex: ({})         // normalized class -> app row key
  property bool primed: false
  property bool firstRead: true
  property double burstUntil: 0         // a fresh session: reopening everything counts as together
  property double lastSample: 0

  signal windowOpened(string address, string app, string ws)

  // ------------------------------------------------------------ queries

  function known() {
    var k = ({})
    for (var c in root.classIndex) k[root.classIndex[c]] = true
    return k
  }

  // Suggested group for an app row key ([] when none), among installed apps.
  function suggestFor(appKey) {
    return root.loaded ? Observe.suggestFor(root.obs, appKey, Date.now(), known()) : []
  }

  // Strongest learned groups not stored yet: [{ apps, score, set }].
  function topGroups(skipSets) {
    return root.loaded ? Observe.topGroups(root.obs, Date.now(), known(), skipSets) : []
  }

  function habitualPlace(apps) { return Observe.habitualPlace(root.obs, apps, Date.now()) }
  function layoutFor(comboId) { return root.obs.layouts[comboId] || null }
  function scores(group) {
    var now = Date.now()
    return { pair: Math.round(Observe.groupScore(root.obs, group, now) * 100) / 100,
      jaccard: group.length === 2 ? Math.round(Observe.jaccard(root.obs, group[0], group[1], now) * 100) / 100 : null }
  }

  function update(fn) {
    fn(root.obs)
    root.revision += 1
    saveTimer.restart()
  }

  function dismiss(appKey, others) {
    update(function(o) { others.forEach(function(b) { Observe.dismiss(o, appKey, b) }) })
    log({ ev: "dismissed", app: appKey, with: others })
  }
  function noteIgnored(appKey, group) {
    var stopped = false
    update(function(o) { stopped = Observe.noteIgnored(o, appKey, group) })
    log({ ev: "ignored", app: appKey, group: group, stopped: stopped, scores: scores(group) })
    return stopped
  }
  function noteAccepted(group, how) {
    update(function(o) { Observe.noteAccepted(o, group) })
    log({ ev: "accepted", how: how, group: group, scores: scores(group) })
  }

  // One line per event in combos-log.jsonl, to revise the values on real data.
  function log(entry) {
    entry.t = new Date().toISOString()
    Quickshell.execDetached(["sh", "-c", 'printf "%s\\n" "$1" >> "$2"', "sh", JSON.stringify(entry), root.logPath])
  }

  // ------------------------------------------------------------- config

  FileView {
    path: root.configPath
    watchChanges: true
    printErrors: false
    onFileChanged: reload()
    onLoaded: { var raw = null; try { raw = JSON.parse(text()) } catch (e) {} ; Observe.configure(raw); root.revision += 1 }
    onLoadFailed: Observe.configure(null)
  }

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

  function appFor(cls) { return root.classIndex[Observe.normalizeClass(cls)] || "" }

  // ------------------------------------------------------------ windows

  Connections {
    target: Hyprland
    function onRawEvent(event) {
      var name = event ? String(event.name) : ""
      if (name === "openwindow" || name === "closewindow" || name === "movewindow" || name === "movewindowv2" || name === "changefloatingmode")
        refreshTimer.restart()
    }
  }

  Timer { id: refreshTimer; interval: 400; onTriggered: root.refresh() }

  // Also on demand: when the launcher opens (the layout the user just made)
  // and every 15 minutes (time spent together, layouts after a resize).
  function sample() { refresh() }

  Process {
    id: clients
    command: ["bash", "-c", "hyprctl -j clients; printf '\\001'; hyprctl -j monitors"]
    stdout: StdioCollector { id: clientsOut }
    onExited: root.diff(clientsOut.text)
  }

  function refresh() {
    if (!root.primed) return
    if (clients.running) { refreshTimer.restart(); return }
    clients.running = true
  }

  function diff(text) {
    var parts = String(text).split("\u0001")
    var list = [], mons = []
    try { list = JSON.parse(parts[0]); mons = JSON.parse(parts[1]) } catch (e) { return }
    var now = Date.now()
    root.monitors = mons.map(function(m) {
      var s = Number(m.scale) || 1
      var rot = (Number(m.transform) || 0) % 2 === 1
      var w = (rot ? m.height : m.width) / s, h = (rot ? m.width : m.height) / s
      return { id: m.id, x: m.x, y: m.y, w: w, h: h, ws: m.activeWorkspace ? String(m.activeWorkspace.name) : "" }
    })
    var next = ({}), stray = ({})
    var opened = [], moved = []
    list.forEach(function(c) {
      var addr = String(c.address || "")
      var ws = c.workspace ? String(c.workspace.name || c.workspace.id) : ""
      if (!addr || !ws || ws.indexOf("special") === 0 || !c.mapped && c.mapped !== undefined) return
      var app = root.appFor(c["class"] || c.initialClass)
      if (!app) { stray[ws] = (stray[ws] || 0) + 1; return }
      var old = root.windows[addr]
      next[addr] = { app: app, ws: ws, at: old ? old.at : (root.firstRead ? 0 : now), monitor: c.monitor,
        x: c.at[0], y: c.at[1], w: c.size[0], h: c.size[1], floating: !!c.floating }
      if (!old && !root.firstRead) opened.push(addr)
      else if (old && old.ws !== ws) moved.push(addr)
    })
    root.windows = next
    root.others = stray
    if (root.firstRead) {
      root.firstRead = false
      // Nothing open yet: the session is new, and what opens in the next
      // minutes is the day's set of apps being put back.
      if (Object.keys(next).length <= 1) root.burstUntil = now + Observe.current().burstMs
      root.lastSample = now
      return
    }
    var cfg = Observe.current()
    var adds = []
    if (opened.length) update(function(o) {
      opened.forEach(function(addr) {
        var w = next[addr]
        Observe.noteOpen(o, w.app, now)
        Observe.notePlace(o, w.app, w.ws, 1, now)
        var span = now < root.burstUntil ? cfg.burstMs : cfg.sequenceMs
        for (var other in next) {
          var v = next[other]
          if (other === addr || v.ws !== w.ws || v.app === w.app) continue
          var key = other < addr ? other + "|" + addr : addr + "|" + other
          if (root.counted[key]) continue
          if (v.at && now - v.at <= span) {
            Observe.notePair(o, v.app, w.app, cfg.sequence, now)
            root.counted[key] = true
          } else {
            adds.push({ a: other, b: addr, due: now + cfg.togetherMs })
          }
        }
      })
    })
    // A window moved next to others: only time spent together counts.
    moved.forEach(function(addr) {
      var w = next[addr]
      for (var other in next) {
        var v = next[other]
        if (other !== addr && v.ws === w.ws && v.app !== w.app) adds.push({ a: other, b: addr, due: now + cfg.togetherMs })
      }
    })
    if (adds.length) { root.pending = root.pending.concat(adds); togetherTimer.start() }
    opened.forEach(function(addr) { root.windowOpened(addr, next[addr].app, next[addr].ws) })
    noteTime(now)
    layoutTimer.restart()
  }

  // Time on the workspaces being shown, since the last sample.
  function noteTime(now) {
    var hours = Math.min(1, (now - root.lastSample) / 3600000)
    root.lastSample = now
    if (hours <= 0) return
    var visible = ({})
    root.monitors.forEach(function(m) { if (m.ws) visible[m.ws] = ({}) })
    for (var addr in root.windows) {
      var w = root.windows[addr]
      if (visible[w.ws]) visible[w.ws][w.app] = true
    }
    update(function(o) {
      for (var ws in visible) {
        var apps = Object.keys(visible[ws])
        if (!apps.length) continue
        Observe.noteTime(o, apps, hours, now)
        apps.forEach(function(a) { Observe.notePlace(o, a, ws, hours, now) })
      }
    })
  }

  Timer {
    interval: 15 * 60 * 1000
    running: root.primed
    repeat: true
    onTriggered: root.refresh()
  }

  Timer {
    id: togetherTimer
    interval: 30000
    repeat: true
    onTriggered: root.checkTogether()
  }

  function checkTogether() {
    var now = Date.now()
    var keep = [], due = []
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
    if (pairs.length) update(function(o) { pairs.forEach(function(p) { Observe.notePair(o, p[0], p[1], Observe.current().together, now) }) })
  }

  // ------------------------------------------------------------ layouts

  // Windows settle (sizes, splits) a moment after they open.
  Timer { id: layoutTimer; interval: 8000; onTriggered: root.recordLayouts() }

  // The windows on a workspace when they are exactly one per app of `apps`,
  // and nothing else; else null.
  function windowsFor(ws, apps) {
    if (root.others[ws]) return null
    var on = []
    for (var addr in root.windows) if (root.windows[addr].ws === ws) on.push({ address: addr, win: root.windows[addr] })
    if (on.length !== apps.length) return null
    var want = apps.slice().sort().join("+")
    var have = on.map(function(o) { return o.win.app }).sort().join("+")
    return want === have ? on : null
  }

  function monitorById(id) {
    for (var i = 0; i < root.monitors.length; i++) if (root.monitors[i].id === id) return root.monitors[i]
    return null
  }

  function recordLayouts() {
    var combos = root.store.state.combos || {}
    var wsList = ({})
    for (var addr in root.windows) wsList[root.windows[addr].ws] = true
    var now = Date.now()
    var changes = ({})
    for (var id in combos) {
      var apps = combos[id].apps || []
      for (var ws in wsList) {
        var on = windowsFor(ws, apps)
        if (!on) continue
        var mon = monitorById(on[0].win.monitor)
        var snap = Observe.snapshot(on.map(function(o) { return o.win }), mon, now)
        if (snap && !Observe.sameLayout(snap, root.obs.layouts[id])) changes[id] = snap
        break
      }
    }
    if (Object.keys(changes).length) update(function(o) { for (var k in changes) o.layouts[k] = changes[k] })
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
