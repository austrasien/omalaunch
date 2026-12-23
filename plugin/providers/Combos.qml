import QtQuick
import Quickshell
import "../core/State.js" as State

// Combos: apps launched together, in order, on the current workspace
// (docs/SPEC.md §3). Each stored combo is one catalog row, so it gets
// frecency, aliases, favourites and hotkeys like any app. An app's
// "Launch With…" action builds one; Tab on an app runs its top combo.
Item {
  id: root

  property var host: null
  property string title: "Combos"
  required property var store           // services/Store.qml
  required property var apps            // providers/Apps.qml
  property var items: []

  // Gap between two launches, so windows land in a stable order.
  property int stagger: 350

  property string signature: ""

  function start() { rebuild() }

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

  function rebuildIfChanged() {
    var sig = JSON.stringify(root.store.state.combos || {})
    if (sig !== root.signature) rebuild()
  }

  function rebuild() {
    var combos = root.store.state.combos || {}
    root.signature = JSON.stringify(combos)
    var rows = []
    for (var id in combos) {
      var c = combos[id]
      if (!c || !Array.isArray(c.apps)) continue
      var parts = c.apps.map(root.appRow)
      if (parts.some(function(p) { return !p })) continue   // an app was uninstalled
      var keywords = []
      parts.forEach(function(p) { keywords = keywords.concat([p.title], p.keywords || []) })
      keywords.push("combo", "together")
      rows.push({
        id: id,
        title: parts.map(function(p) { return p.title }).join(" + "),
        subtitle: "",
        keywords: keywords,
        iconSource: parts[0].iconSource,
        iconsExtra: parts.slice(1).map(function(p) { return p.iconSource }),
        apps: c.apps.slice(),
        type: "Combo",
        group: "apps",
        boost: 110
      })
    }
    root.items = rows
    if (root.host) root.host.changed()
  }

  // Every combo containing the app row `key`, most used first:
  // [{ id, key, title, others }].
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
    return [
      { id: "open", title: "Launch Together" },
      { id: "add", title: "Add App…" },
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
      if (actionId === "pick-save") return { close: false, toast: "Combo saved" }
      launch(root.store.state.combos[made].apps)
      return { close: true }
    }
    switch (actionId) {
    case "add":
      return { close: false, push: { id: "combos:add", title: "Add to " + row.title, rows: pickerRows(row.apps) } }
    case "delete":
      root.store.update(function(s) { State.removeCombo(s, row.id) })
      return { close: false, toast: "Deleted " + row.title }
    }
    launch(row.apps)
    return { close: true }
  }

  // ------------------------------------------------------------ launch

  property var queue: []

  // Launch the apps that have no window on the current workspace yet.
  function launch(keys) {
    root.host.capture(["bash", "-c", "hyprctl -j clients; echo '\u0001'; hyprctl -j activeworkspace"], function(code, out) {
      var present = ({})
      try {
        var parts = String(out).split("\u0001")
        var ws = JSON.parse(parts[1]).id
        JSON.parse(parts[0]).forEach(function(c) {
          if (c.workspace && c.workspace.id === ws) present[root.normalizeClass(c["class"])] = true
        })
      } catch (e) { present = ({}) }
      var todo = keys.map(root.appRow).filter(function(r) { return r && !root.isPresent(r, present) })
      root.queue = todo
      root.next()
    }, 3000)
  }

  // Web app classes differ by browser (StartupWMClass "chrome-…" while the
  // window is "brave-…"), so the browser prefix is ignored.
  function normalizeClass(c) {
    return String(c || "").toLowerCase().replace(/^(brave|chrome|chromium|vivaldi|microsoft-edge)-/, "")
  }

  function isPresent(row, present) {
    var e = DesktopEntries.byId(row.id)
    var cls = e && e.startupClass ? root.normalizeClass(e.startupClass) : ""
    return (cls && present[cls]) || present[root.normalizeClass(row.id)] || false
  }

  function next() {
    if (!root.queue.length) return
    var row = root.queue[0]
    root.queue = root.queue.slice(1)
    root.apps.run(row, "open")
    if (root.queue.length) staggerTimer.restart()
  }

  Timer { id: staggerTimer; interval: root.stagger; onTriggered: root.next() }
}
