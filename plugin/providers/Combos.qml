import QtQuick
import Quickshell
import Quickshell.Hyprland
import "../core/State.js" as State
import "../core/Observe.js" as Observe

// Combos: apps launched together, in order, on the current workspace
// (docs/SPEC.md §3). Each stored combo is one catalog row, so it gets
// frecency, aliases, favourites and hotkeys like any app. An app's
// "Launch With…" action builds one; Tab on an app runs its top combo.
// Learned combos (services/Observer.qml) not stored yet show in the
// empty-query view; launching one stores it.
Item {
  id: root

  property var host: null
  property string title: "Combos"
  required property var store           // services/Store.qml
  required property var apps            // providers/Apps.qml
  required property var observer        // services/Observer.qml
  property var items: []

  // Longest wait for an app's window before launching the next one.
  property int windowWaitMs: 4000

  property string signature: ""
  property string here: ""              // workspace shown when the launcher opened
  property var learned: []              // [{ apps, score, set }]

  function start() { rebuild() }

  // Learned combos and the current workspace are read when the launcher
  // opens, not on every window event.
  function opened() {
    root.here = Hyprland.focusedWorkspace ? String(Hyprland.focusedWorkspace.name) : ""
    var stored = ({})
    var combos = root.store.state.combos || {}
    for (var id in combos) if (combos[id] && combos[id].apps) stored[combos[id].apps.slice().sort().join("+")] = true
    root.learned = root.observer.topGroups(stored)
    rebuildIfChanged()
  }

  Connections {
    target: root.store
    function onRevisionChanged() { root.rebuildIfChanged() }
  }
  Connections {
    target: root.apps
    function onItemsChanged() { root.rebuild() }
  }

  function appRow(key) {
    var id = String(key).replace(/^apps:/, "")
    var list = root.apps.items || []
    for (var i = 0; i < list.length; i++) if (list[i].id === id) return list[i]
    return null
  }

  function currentSignature() {
    return JSON.stringify([root.store.state.combos || {}, root.learned.map(function(g) { return g.set }), root.here])
  }

  function rebuildIfChanged() {
    if (currentSignature() !== root.signature) rebuild()
  }

  function comboRow(id, appKeys, extra) {
    var parts = appKeys.map(root.appRow)
    if (parts.some(function(p) { return !p })) return null   // an app was uninstalled
    var keywords = []
    parts.forEach(function(p) { keywords = keywords.concat([p.title], p.keywords || []) })
    keywords.push("combo", "together")
    var row = {
      id: id,
      title: parts.map(function(p) { return p.title }).join(" + "),
      subtitle: "",
      keywords: keywords,
      iconSource: parts[0].iconSource,
      iconsExtra: parts.slice(1).map(function(p) { return p.iconSource }),
      apps: appKeys.slice(),
      type: "Combo",
      group: "apps",
      boost: 110
    }
    for (var k in extra) row[k] = extra[k]
    return row
  }

  function rebuild() {
    var combos = root.store.state.combos || {}
    root.signature = currentSignature()
    var rows = []
    for (var id in combos) {
      var c = combos[id]
      if (!c || !Array.isArray(c.apps)) continue
      var place = root.observer.habitualPlace(c.apps)
      var row = comboRow(id, c.apps, { here: !!place && place === root.here, place: place })
      if (row) rows.push(row)
    }
    root.learned.forEach(function(g) {
      var place = root.observer.habitualPlace(g.apps)
      var row = comboRow("learned:" + g.set, g.apps, { type: "Suggested", subtitle: "used together", visibility: "idle-only",
        suggestion: true, ephemeral: true, here: !!place && place === root.here, place: place })
      if (row) rows.push(row)
    })
    root.items = rows
    if (root.host) root.host.changed()
  }

  // Every stored combo containing the app row `key`, most used first:
  // [{ id, key, title, others, row }].
  function combosWith(appKey) {
    var now = Date.now()
    var ids = State.combosWith(root.store.state, appKey, now)
    var out = []
    ids.forEach(function(id) {
      var row = null
      for (var i = 0; i < root.items.length; i++) if (root.items[i].id === id) { row = root.items[i]; break }
      if (!row) return
      var others = row.apps.filter(function(k) { return k !== appKey }).map(function(k) { return root.appRow(k).title })
      out.push({ id: id, key: "combos:" + id, title: row.title, others: others, row: row })
    })
    return out
  }

  // Store a learned group as a combo; returns its id ("" if it failed).
  function save(group) {
    var id = ""
    var now = Date.now()
    root.store.update(function(s) {
      var base = [group[0]]
      for (var i = 1; i < group.length; i++) {
        var made = State.addToCombo(s, base, group[i], now)
        if (made) { id = made; base = s.combos[made].apps }
      }
      if (id) State.recordUse(s, "combos:" + id, "", now)
    })
    rebuild()
    return id
  }

  // Rows of the "Launch With…" / "Add App…" picker: every app not in `base`.
  function pickerRows(base) {
    var have = ({})
    base.forEach(function(k) { have[k] = true })
    return (root.apps.items || []).filter(function(a) { return !have["apps:" + a.id] }).map(function(a) {
      return {
        id: "pick:" + a.id,
        title: a.title,
        subtitle: a.subtitle,
        keywords: a.keywords,
        iconSource: a.iconSource,
        type: "Add",
        ephemeral: true,
        base: base.slice(),
        target: "apps:" + a.id
      }
    })
  }

  function actions(row) {
    if (String(row.id).indexOf("pick:") === 0) return [{ id: "pick", title: "Launch Together" }, { id: "pick-save", title: "Save Without Launching" }]
    if (row.suggestion) return [
      { id: "open", title: "Launch Together" },
      { id: "dismiss", title: "Don't Suggest" }
    ]
    return [
      { id: "open", title: "Launch Together" },
      { id: "add", title: "Add App…" },
      { id: "forget-layout", title: "Forget Window Layout" },
      { id: "delete", title: "Delete Combo" }
    ]
  }

  function run(row, actionId) {
    if (String(row.id).indexOf("pick:") === 0) {
      var made = ""
      var now = Date.now()
      root.store.update(function(s) {
        made = State.addToCombo(s, row.base, row.target, now)
        if (made && actionId === "pick") State.recordUse(s, "combos:" + made, "", now)
      })
      if (!made) return { close: false, toast: "Already in the combo" }
      root.rebuild()
      if (actionId === "pick-save") return { close: false, toast: "Combo saved" }
      launch(root.store.state.combos[made].apps, row.base[0], made)
      return { close: true }
    }
    if (row.suggestion) {
      if (actionId === "dismiss") {
        root.observer.dismiss(row.apps[0], row.apps.slice(1))
        root.learned = root.learned.filter(function(g) { return "learned:" + g.set !== row.id })
        root.rebuild()
        return { close: false, toast: "No longer suggested" }
      }
      var id = save(row.apps)
      root.observer.noteAccepted(row.apps, "idle")
      if (!id) return { close: false, toast: "Could not save the combo" }
      launch(root.store.state.combos[id].apps, row.apps[0], id)
      return { close: true }
    }
    switch (actionId) {
    case "add":
      return { close: false, push: { id: "combos:add", title: "Add to " + row.title, rows: pickerRows(row.apps) } }
    case "forget-layout":
      root.observer.update(function(o) { delete o.layouts[row.id] })
      return { close: false, toast: "Layout forgotten" }
    case "delete":
      root.store.update(function(s) { State.removeCombo(s, row.id) })
      root.observer.update(function(o) { delete o.layouts[row.id] })
      return { close: false, toast: "Deleted " + row.title }
    }
    launch(row.apps, row.apps[0], row.id)
    return { close: true }
  }

  // ------------------------------------------------------------ launch
  //
  // One app at a time: the next starts when the previous one's window has
  // appeared (or after windowWaitMs), so under dwindle the windows tile in
  // order. All land on the workspace the combo was launched from, even if
  // the user moves away meanwhile. Apps already there are not relaunched.
  // Then the recorded layout is put back, if the workspace holds exactly
  // the combo's windows, and the first app gets the focus.

  property var job: null

  function launch(keys, focusKey, comboId) {
    var cmd = "hyprctl -j clients; printf '\\001'; hyprctl -j activeworkspace; printf '\\001'; hyprctl -j monitors"
    root.host.capture(["bash", "-c", cmd], function(code, out) {
      var parts = String(out).split("\u0001")
      var clients = [], active = null, monitors = []
      try { clients = JSON.parse(parts[0]); active = JSON.parse(parts[1]); monitors = JSON.parse(parts[2]) } catch (e) {}
      if (!active) return
      var ws = String(active.name)
      var present = ({})
      clients.forEach(function(c) {
        if (c.workspace && String(c.workspace.name) === ws) {
          var app = root.observer.appFor(c["class"] || c.initialClass)
          if (app) present[app] = true
        }
      })
      var layout = comboId ? root.observer.layoutFor(comboId) : null
      var order = Observe.launchOrder(layout, keys)
      root.job = {
        ws: ws, monitorId: active.monitorID, keys: keys, focus: focusKey || keys[0], comboId: comboId || "",
        layout: layout, todo: order.filter(function(k) { return !present[k] && root.appRow(k) }),
        skipped: order.filter(function(k) { return present[k] }).length, waiting: "", timeouts: 0, started: Date.now()
      }
      root.next()
    }, 3000)
  }

  function next() {
    var j = root.job
    if (!j) return
    if (!j.todo.length) { j.waiting = ""; settleTimer.restart(); return }
    var key = j.todo[0]
    j.todo = j.todo.slice(1)
    j.waiting = key
    root.apps.run(root.appRow(key), "open")
    waitTimer.restart()
  }

  Connections {
    target: root.observer
    function onWindowOpened(address, app, ws) {
      var j = root.job
      if (!j || !j.waiting || app !== j.waiting) return
      if (ws !== j.ws) root.dispatch(['hl.dsp.window.move({ workspace = ' + root.lua(j.ws) + ', follow = false, window = ' + root.lua("address:" + address) + ' })'])
      waitTimer.stop()
      j.waiting = ""
      root.next()
    }
  }

  Timer {
    id: waitTimer
    interval: root.windowWaitMs
    onTriggered: { if (root.job) { root.job.timeouts += 1; root.job.waiting = ""; root.next() } }
  }

  // Let the last window take its size before measuring.
  Timer { id: settleTimer; interval: 700; onTriggered: root.finish() }

  function finish() {
    var j = root.job
    root.job = null
    if (!j) return
    var cmd = "hyprctl -j clients; printf '\\001'; hyprctl -j monitors"
    root.host.capture(["bash", "-c", cmd], function(code, out) {
      var parts = String(out).split("\u0001")
      var clients = [], monitors = []
      try { clients = JSON.parse(parts[0]); monitors = JSON.parse(parts[1]) } catch (e) {}
      var on = clients.filter(function(c) { return c.workspace && String(c.workspace.name) === j.ws })
      var byApp = ({})
      var exact = on.length === j.keys.length
      on.forEach(function(c) {
        var app = root.observer.appFor(c["class"] || c.initialClass)
        if (!app || byApp[app] || j.keys.indexOf(app) < 0) exact = false
        else byApp[app] = c
      })
      var cmds = []
      var restored = false
      if (j.layout && exact) {
        var m = monitors.filter(function(x) { return x.id === j.monitorId })[0]
        if (m) {
          var s = Number(m.scale) || 1
          var rot = (Number(m.transform) || 0) % 2 === 1
          var mon = { x: m.x, y: m.y, w: (rot ? m.height : m.width) / s, h: (rot ? m.width : m.height) / s }
          var targets = Observe.targets(j.layout, mon)
          var tiled = targets.filter(function(t) { return !t.floating })
          targets.forEach(function(t) {
            var c = byApp[t.app]
            if (!c) return
            var win = root.lua("address:" + c.address)
            if (t.floating !== !!c.floating) cmds.push('hl.dsp.window.float({ action = "' + (t.floating ? "on" : "off") + '", window = ' + win + ' })')
            // The last tiled window takes what the others leave.
            if (t.floating || tiled.indexOf(t) < tiled.length - 1)
              cmds.push('hl.dsp.window.resize({ x = ' + t.w + ', y = ' + t.h + ', relative = false, window = ' + win + ' })')
            if (t.floating) cmds.push('hl.dsp.window.move({ x = ' + t.x + ', y = ' + t.y + ', relative = false, window = ' + win + ' })')
          })
          restored = true
        }
      }
      var focus = byApp[j.focus]
      if (focus) cmds.push('hl.dsp.focus({ window = ' + root.lua("address:" + focus.address) + ' })')
      if (cmds.length) root.dispatch(cmds)
      root.observer.log({ ev: "launched", combo: j.comboId, ws: j.ws, launched: j.keys.length - j.skipped, skipped: j.skipped,
        timeouts: j.timeouts, layout: !!j.layout, restored: restored, exact: exact, ms: Date.now() - j.started })
    }, 3000)
  }

  // ------------------------------------------------------------ helpers

  function lua(text) {
    return '"' + String(text).replace(/\\/g, "\\\\").replace(/"/g, '\\"') + '"'
  }

  // Hyprland dispatchers, one after the other.
  function dispatch(cmds) {
    root.host.exec(["bash", "-c", 'for c in "$@"; do hyprctl dispatch "$c" >/dev/null; done', "bash"].concat(cmds))
  }
}
