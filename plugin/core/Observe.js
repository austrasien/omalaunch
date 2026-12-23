// Learn which apps are used together on a workspace (docs/SPEC.md §3,
// "Combos"). Pure functions over a plain object, persisted by
// services/Observer.qml in observed.json, apart from state.json: windows open
// all day, and the list should not be rebuilt each time one does.
//
// Counts decay with a 7-day half-life, so "3 times in about two weeks" is a
// decayed score near 2. A pair of window instances counts once: 1 when the
// second opened within SEQUENCE_MS of the first on the same workspace (the
// strong signal), else 0.5 once they have shared a workspace for
// TOGETHER_MS.

var HALF_LIFE_MS = 7 * 24 * 3600 * 1000
var SEQUENCE_MS = 60 * 1000
var TOGETHER_MS = 2 * 60 * 1000
var MIN_PAIR = 2        // decayed pair score to suggest (~3 recent times)
var MIN_JACCARD = 0.35  // together / either: an app open everywhere matches nothing
var IGNORE_LIMIT = 5    // suggestion passed over this many times: stop offering it
var MAX_SIZE = 4
var PRUNE_BELOW = 0.05

function empty() {
  return { version: 1, seen: {}, pairs: {}, dismissed: {}, ignored: {} }
}

function upgrade(raw) {
  var s = empty()
  if (!raw || typeof raw !== "object") return s
  for (var k in s) if (raw[k] && typeof raw[k] === "object" && !Array.isArray(raw[k])) s[k] = raw[k]
  return s
}

function decayed(entry, now) {
  if (!entry) return 0
  var age = Math.max(0, now - (Number(entry.at) || 0))
  return (Number(entry.score) || 0) * Math.pow(0.5, age / HALF_LIFE_MS)
}

function bump(entry, weight, now) {
  return { score: decayed(entry, now) + weight, at: now }
}

// Unordered key for apps a and b.
function pairKey(a, b) {
  return a < b ? a + "|" + b : b + "|" + a
}

// A window of `app` opened.
function noteOpen(obs, app, now) {
  obs.seen[app] = bump(obs.seen[app], 1, now)
}

// `first` and `second` were used together; `first` opened earlier.
function notePair(obs, first, second, weight, now) {
  if (!first || !second || first === second) return
  var key = pairKey(first, second)
  var p = obs.pairs[key] || {}
  var next = bump(p, weight, now)
  // How often the alphabetically smaller app came first, decayed alike.
  next.lead = bump(p.lead ? { score: p.lead, at: p.at } : null, first < second ? weight : 0, now).score
  obs.pairs[key] = next
}

function together(obs, a, b, now) {
  return decayed(obs.pairs[pairKey(a, b)], now)
}

function strong(obs, a, b, now) {
  var key = pairKey(a, b)
  if (obs.dismissed[key]) return false
  var both = together(obs, a, b, now)
  if (both < MIN_PAIR) return false
  var either = decayed(obs.seen[a], now) + decayed(obs.seen[b], now) - both
  return either > 0 && both / either >= MIN_JACCARD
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
// (a trio is offered only if its three pairs are), and `app` comes first
// whatever the order, since it is the one being launched.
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
  var group = []
  for (var i = 0; i < others.length && group.length < MAX_SIZE - 1; i++) {
    var ok = group.every(function(g) { return strong(obs, g, others[i].app, now) })
    if (ok) group.push(others[i].app)
  }
  if (!group.length) return []
  group.sort(function(x, y) { return leads(obs, x, y, now) ? -1 : 1 })
  return [app].concat(group)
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
    if (obs.ignored[key] >= IGNORE_LIMIT) { dismiss(obs, app, other); stopped = true }
  })
  return stopped
}

// Accepting a suggestion resets its ignore count.
function noteAccepted(obs, group) {
  for (var i = 0; i < group.length; i++)
    for (var j = i + 1; j < group.length; j++) delete obs.ignored[pairKey(group[i], group[j])]
}

// Window class or StartupWMClass to compare: web apps report "brave-…" for
// a "chrome-…" StartupWMClass, so their browser prefix goes (only theirs:
// "brave-browser" stays as it is).
function normalizeClass(c) {
  var v = String(c || "").toLowerCase()
  var m = /^(brave|chrome|chromium|vivaldi|microsoft-edge|msedge)-(.*__.*)$/.exec(v)
  return m ? m[2] : v
}

function prune(obs, now) {
  for (var a in obs.seen) if (decayed(obs.seen[a], now) < PRUNE_BELOW) delete obs.seen[a]
  for (var k in obs.pairs) if (decayed(obs.pairs[k], now) < PRUNE_BELOW) delete obs.pairs[k]
}

if (typeof module !== "undefined") {
  module.exports = { empty: empty, upgrade: upgrade, pairKey: pairKey, noteOpen: noteOpen, notePair: notePair,
    together: together, strong: strong, suggestFor: suggestFor, dismiss: dismiss, noteIgnored: noteIgnored,
    noteAccepted: noteAccepted, normalizeClass: normalizeClass, prune: prune, decayed: decayed,
    HALF_LIFE_MS: HALF_LIFE_MS, SEQUENCE_MS: SEQUENCE_MS, TOGETHER_MS: TOGETHER_MS, IGNORE_LIMIT: IGNORE_LIMIT }
}
