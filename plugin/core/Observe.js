// Learn which apps are used together on a workspace, where, and how their
// windows are laid out (docs/SPEC.md §3.1). Pure functions over a plain
// object, persisted by services/Observer.qml in observed.json, apart from
// state.json: windows open all day, and the list should not be rebuilt each
// time one does.
//
// Every count decays with a half-life (7 days by default). A pair of window
// instances counts once when it starts: `sequence` when the second opened
// within `sequenceMs` of the first on the same workspace (or within
// `burstMs` of a fresh session, when everything is reopened), else
// `together` once they have shared a workspace for `togetherMs`. Time on a
// visible workspace adds `perHour` per hour, at most `dailyCap` a day for a
// pair as for an app alone.
//
// The values are first guesses, to be revised on real data: each can be
// overridden in ~/.config/omalaunch/combos.json, and combos-log.jsonl
// records what was offered and what was done with it.

var DEFAULTS = {
  halfLifeDays: 7,
  sequenceMs: 60 * 1000,
  burstMs: 5 * 60 * 1000,
  togetherMs: 2 * 60 * 1000,
  sequence: 1,
  together: 0.5,
  perHour: 0.25,
  dailyCap: 1,
  minPair: 2,          // decayed pair score to suggest (about three recent times)
  minJaccard: 0.35,    // together / either: an app open everywhere matches nothing
  ignoreLimit: 5,      // passed over this many times: no longer offered
  maxSize: 4,
  idleSuggestions: 2,  // learned combos shown in the empty-query view
  pruneBelow: 0.05
}

var config = Object.assign({}, DEFAULTS)

// Overrides from combos.json; unknown keys and non-numbers are ignored.
function configure(raw) {
  var next = Object.assign({}, DEFAULTS)
  if (raw && typeof raw === "object")
    for (var k in DEFAULTS) if (typeof raw[k] === "number" && isFinite(raw[k])) next[k] = raw[k]
  config = next
  return config
}

// The values in use (QML reads them through this, not the variable).
function current() { return config }

function empty() {
  return { version: 2, seen: {}, pairs: {}, dismissed: {}, ignored: {}, daily: {}, places: {}, layouts: {} }
}

function upgrade(raw) {
  var s = empty()
  if (!raw || typeof raw !== "object") return s
  for (var k in s) if (k !== "version" && raw[k] && typeof raw[k] === "object" && !Array.isArray(raw[k])) s[k] = raw[k]
  return s
}

function halfLife() { return config.halfLifeDays * 24 * 3600 * 1000 }

function decayed(entry, now) {
  if (!entry) return 0
  var age = Math.max(0, now - (Number(entry.at) || 0))
  return (Number(entry.score) || 0) * Math.pow(0.5, age / halfLife())
}

function bump(entry, weight, now) {
  return { score: decayed(entry, now) + weight, at: now }
}

// Unordered key for apps a and b.
function pairKey(a, b) {
  return a < b ? a + "|" + b : b + "|" + a
}

function dayOf(now) {
  var d = new Date(now)
  return d.getFullYear() + "-" + (d.getMonth() + 1) + "-" + d.getDate()
}

// ------------------------------------------------------------- counting

// A window of `app` opened.
function noteOpen(obs, app, now) {
  obs.seen[app] = bump(obs.seen[app], 1, now)
}

// `first` and `second` were used together; `first` opened earlier.
function notePair(obs, first, second, weight, now) {
  if (!first || !second || first === second) return
  var key = pairKey(first, second)
  var p = obs.pairs[key] || {}
  var lead = decayed(p.lead !== undefined ? { score: p.lead, at: p.at } : null, now) + (first < second ? weight : 0)
  var next = bump(p, weight, now)
  next.lead = lead
  obs.pairs[key] = next
}

// Time spent on a visible workspace. `apps` are the distinct apps on it,
// `hours` the time since the last sample. Capped per day, per app and pair.
function noteTime(obs, apps, hours, now) {
  var day = dayOf(now)
  var w = config.perHour * Math.max(0, hours)
  if (!w) return
  var capped = function(key) {
    var d = obs.daily[key]
    if (!d || d.day !== day) d = { day: day, sum: 0 }
    var add = Math.max(0, Math.min(w, config.dailyCap - d.sum))
    d.sum += add
    obs.daily[key] = d
    return add
  }
  apps.forEach(function(a) {
    var add = capped(a)
    if (add) obs.seen[a] = bump(obs.seen[a], add, now)
  })
  for (var i = 0; i < apps.length; i++)
    for (var j = i + 1; j < apps.length; j++) {
      var add = capped(pairKey(apps[i], apps[j]))
      if (!add) continue
      var p = obs.pairs[pairKey(apps[i], apps[j])]
      var lead = p ? decayed({ score: p.lead || 0, at: p.at }, now) : 0
      var share = p && p.score ? lead / decayed(p, now) : 0.5
      var next = bump(p, add, now)
      next.lead = lead + add * (isFinite(share) ? share : 0.5)   // time says nothing of order
      obs.pairs[pairKey(apps[i], apps[j])] = next
    }
}

// The workspace an app was used on.
function notePlace(obs, app, ws, weight, now) {
  if (!app || !ws) return
  var places = obs.places[app] || {}
  places[ws] = bump(places[ws], weight, now)
  obs.places[app] = places
}

// Where a group of apps usually is: the workspace with most of the use (60 %)
// summed over the group, "" when none stands out.
function habitualPlace(obs, apps, now) {
  var sums = {}
  apps.forEach(function(a) {
    var p = obs.places[a] || {}
    for (var ws in p) sums[ws] = (sums[ws] || 0) + decayed(p[ws], now)
  })
  var best = "", bestScore = 0, total = 0
  for (var ws in sums) { total += sums[ws]; if (sums[ws] > bestScore) { best = ws; bestScore = sums[ws] } }
  return total > 0 && bestScore / total >= 0.6 ? best : ""
}

// ----------------------------------------------------------- suggesting

function together(obs, a, b, now) {
  return decayed(obs.pairs[pairKey(a, b)], now)
}

function jaccard(obs, a, b, now) {
  var both = together(obs, a, b, now)
  var either = decayed(obs.seen[a], now) + decayed(obs.seen[b], now) - both
  return either > 0 ? Math.min(1, both / either) : 0
}

function strong(obs, a, b, now) {
  if (obs.dismissed[pairKey(a, b)]) return false
  return together(obs, a, b, now) >= config.minPair && jaccard(obs, a, b, now) >= config.minJaccard
}

// True when a usually opens before b.
function leads(obs, a, b, now) {
  var p = obs.pairs[pairKey(a, b)]
  if (!p) return true
  var share = (Number(p.lead) || 0) / Math.max(1e-9, Number(p.score) || 0)
  return a < b ? share >= 0.5 : share < 0.5
}

// The apps to suggest with `app`, in learned launch order, `app` included;
// [] when nothing is strong enough. Every pair in the group must be strong
// (a trio is offered only if its three pairs are). `candidates`, if given,
// limits the group to those apps (the installed ones).
function suggestFor(obs, app, now, candidates) {
  var others = []
  for (var key in obs.pairs) {
    var parts = key.split("|")
    if (parts.length !== 2) continue
    var other = parts[0] === app ? parts[1] : (parts[1] === app ? parts[0] : "")
    if (!other || (candidates && !candidates[other])) continue
    if (strong(obs, app, other, now)) others.push({ app: other, score: together(obs, app, other, now) })
  }
  others.sort(function(x, y) { return y.score - x.score })
  var group = [app]
  for (var i = 0; i < others.length && group.length < config.maxSize; i++) {
    var ok = group.every(function(g) { return strong(obs, g, others[i].app, now) })
    if (ok) group.push(others[i].app)
  }
  if (group.length < 2) return []
  return order(obs, group, now)
}

// Sort a group into learned launch order.
function order(obs, group, now) {
  var g = group.slice()
  g.sort(function(x, y) { return x === y ? 0 : (leads(obs, x, y, now) ? -1 : 1) })
  return g
}

// Weakest pair score in a group, its strength.
function groupScore(obs, group, now) {
  var min = Infinity
  for (var i = 0; i < group.length; i++)
    for (var j = i + 1; j < group.length; j++) min = Math.min(min, together(obs, group[i], group[j], now))
  return isFinite(min) ? min : 0
}

// The strongest distinct learned groups, best first, leaving out any whose
// set of apps is in `skip` (sets as sorted keys joined with "+").
function topGroups(obs, now, candidates, skip, limit) {
  var apps = {}
  for (var key in obs.pairs) key.split("|").forEach(function(a) { apps[a] = true })
  var seen = {}
  var out = []
  for (var a in apps) {
    if (candidates && !candidates[a]) continue
    var g = suggestFor(obs, a, now, candidates)
    if (!g.length) continue
    var set = g.slice().sort().join("+")
    if (seen[set] || (skip && skip[set])) continue
    seen[set] = true
    out.push({ apps: g, score: groupScore(obs, g, now), set: set })
  }
  out.sort(function(x, y) { return y.score - x.score })
  return out.slice(0, limit === undefined ? config.idleSuggestions : limit)
}

function dismiss(obs, a, b) {
  obs.dismissed[pairKey(a, b)] = true
  delete obs.ignored[pairKey(a, b)]
}

// `app` was launched alone while the group was offered. Returns true when
// that made a pair stop being offered.
function noteIgnored(obs, app, group) {
  var stopped = false
  group.forEach(function(other) {
    if (other === app) return
    var key = pairKey(app, other)
    obs.ignored[key] = (Number(obs.ignored[key]) || 0) + 1
    if (obs.ignored[key] >= config.ignoreLimit) { dismiss(obs, app, other); stopped = true }
  })
  return stopped
}

// Accepting a suggestion resets its ignore count.
function noteAccepted(obs, group) {
  for (var i = 0; i < group.length; i++)
    for (var j = i + 1; j < group.length; j++) delete obs.ignored[pairKey(group[i], group[j])]
}

// ------------------------------------------------------------- layouts
//
// A combo's layout is recorded while its apps, one window each, are alone
// on a workspace: each window as fractions of the monitor, floating or not.
// Under dwindle the order windows open in makes the tiling, so the layout
// gives the launch order (tiled windows in reading order, floating ones
// last) and the sizes to restore.

// windows: [{ app, x, y, w, h, floating }] in pixels; monitor { x, y, w, h }.
function snapshot(windows, monitor, now) {
  if (!monitor || !(monitor.w > 0) || !(monitor.h > 0)) return null
  var r = function(v) { return Math.round(v * 10000) / 10000 }
  var wins = windows.map(function(w) {
    return { app: w.app, x: r((w.x - monitor.x) / monitor.w), y: r((w.y - monitor.y) / monitor.h),
      w: r(w.w / monitor.w), h: r(w.h / monitor.h), floating: !!w.floating }
  })
  wins.sort(readingOrder)
  return { wins: wins, at: now }
}

function readingOrder(a, b) {
  if (a.floating !== b.floating) return a.floating ? 1 : -1
  // Same column when their left edges are close: top first.
  if (Math.abs(a.x - b.x) > 0.02) return a.x - b.x
  return a.y - b.y
}

// The same layout up to small moves (a window nudged by a few pixels).
function sameLayout(a, b) {
  if (!a || !b || a.wins.length !== b.wins.length) return false
  for (var i = 0; i < a.wins.length; i++) {
    var x = a.wins[i], y = b.wins[i]
    if (x.app !== y.app || x.floating !== y.floating) return false
    if (Math.abs(x.x - y.x) > 0.01 || Math.abs(x.y - y.y) > 0.01 || Math.abs(x.w - y.w) > 0.01 || Math.abs(x.h - y.h) > 0.01) return false
  }
  return true
}

// Launch order for a combo: its layout's, else the combo's own.
function launchOrder(layout, apps) {
  if (!layout || !layout.wins || layout.wins.length !== apps.length) return apps.slice()
  var ordered = layout.wins.map(function(w) { return w.app })
  var same = ordered.slice().sort().join("+") === apps.slice().sort().join("+")
  return same ? ordered : apps.slice()
}

// Pixel targets for a layout on `monitor`: [{ app, x, y, w, h, floating }].
function targets(layout, monitor) {
  return layout.wins.map(function(w) {
    return { app: w.app, floating: w.floating,
      x: Math.round(monitor.x + w.x * monitor.w), y: Math.round(monitor.y + w.y * monitor.h),
      w: Math.round(w.w * monitor.w), h: Math.round(w.h * monitor.h) }
  })
}

// --------------------------------------------------------------- misc

// Window class or StartupWMClass to compare: web apps report "brave-…" for
// a "chrome-…" StartupWMClass, so their browser prefix goes (only theirs:
// "brave-browser" stays as it is).
function normalizeClass(c) {
  var v = String(c || "").toLowerCase()
  var m = /^(brave|chrome|chromium|vivaldi|microsoft-edge|msedge)-(.*__.*)$/.exec(v)
  return m ? m[2] : v
}

function prune(obs, now) {
  for (var a in obs.seen) if (decayed(obs.seen[a], now) < config.pruneBelow) delete obs.seen[a]
  for (var k in obs.pairs) if (decayed(obs.pairs[k], now) < config.pruneBelow) delete obs.pairs[k]
  for (var app in obs.places) {
    for (var ws in obs.places[app]) if (decayed(obs.places[app][ws], now) < config.pruneBelow) delete obs.places[app][ws]
    if (!Object.keys(obs.places[app]).length) delete obs.places[app]
  }
  var today = dayOf(now)
  for (var d in obs.daily) if (obs.daily[d].day !== today) delete obs.daily[d]
}

if (typeof module !== "undefined") {
  module.exports = { DEFAULTS: DEFAULTS, configure: configure, config: current, current: current,
    empty: empty, upgrade: upgrade, pairKey: pairKey, noteOpen: noteOpen, notePair: notePair, noteTime: noteTime,
    notePlace: notePlace, habitualPlace: habitualPlace, together: together, jaccard: jaccard, strong: strong,
    suggestFor: suggestFor, order: order, topGroups: topGroups, groupScore: groupScore, dismiss: dismiss,
    noteIgnored: noteIgnored, noteAccepted: noteAccepted, snapshot: snapshot, sameLayout: sameLayout,
    launchOrder: launchOrder, targets: targets, normalizeClass: normalizeClass, prune: prune, decayed: decayed }
}
