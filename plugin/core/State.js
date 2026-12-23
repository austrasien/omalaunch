// Persistent user state (docs/SPEC.md §8). Pure functions over a plain object
// so they can be tested outside QML; the Store service persists the object.

var VERSION = 1
var HALF_LIFE_MS = 7 * 24 * 3600 * 1000
var TERM_TTL_MS = 30 * 24 * 3600 * 1000
var TERMS_PER_ITEM = 50
var HISTORY_LIMIT = 50

function empty() {
  return {
    version: VERSION,
    frecency: {},   // key -> { score, at }
    terms: {},      // key -> [{ q, at, n }] (n: launches after typing q)
    aliases: {},    // key -> alias
    favorites: [],  // keys, in display order
    disabled: {},   // key -> true
    history: [],    // recent queries, newest first
    combos: {},     // combo id -> { apps: [app row keys, launch order], at }
    zoom: 1
  }
}

// Fill in anything missing from an older or hand-edited file.
function upgrade(raw) {
  var s = empty()
  if (!raw || typeof raw !== "object") return s
  for (var k in s) {
    if (raw[k] === undefined) continue
    if (Array.isArray(s[k]) !== Array.isArray(raw[k])) continue
    if (typeof s[k] !== typeof raw[k]) continue
    s[k] = raw[k]
  }
  s.version = VERSION
  return s
}

function decayed(entry, now) {
  if (!entry) return 0
  var age = Math.max(0, now - (Number(entry.at) || 0))
  return (Number(entry.score) || 0) * Math.pow(0.5, age / HALF_LIFE_MS)
}

function frecency(state, key, now) {
  return decayed(state.frecency[key], now)
}

// Record a launch of `key`, optionally after typing `query`.
function recordUse(state, key, query, now) {
  state.frecency[key] = { score: decayed(state.frecency[key], now) + 1, at: now }
  var q = String(query || "").trim().toLowerCase()
  if (q) {
    var n = 1
    var list = (state.terms[key] || []).filter(function(t) {
      if (t.q === q && now - t.at < TERM_TTL_MS) n += Number(t.n) || 1
      return t.q !== q && now - t.at < TERM_TTL_MS
    })
    list.unshift({ q: q, at: now, n: n })
    state.terms[key] = list.slice(0, TERMS_PER_ITEM)
  }
}

function terms(state, key, now) {
  return (state.terms[key] || []).filter(function(t) { return now - t.at < TERM_TTL_MS }).map(function(t) { return t.q })
}

// query -> how many times the row was launched after typing it.
function picks(state, key, now) {
  var out = {}
  ;(state.terms[key] || []).forEach(function(t) { if (now - t.at < TERM_TTL_MS) out[t.q] = Number(t.n) || 1 })
  return out
}

function resetRanking(state, key) {
  delete state.frecency[key]
  delete state.terms[key]
}

function pushHistory(state, query) {
  var q = String(query || "").trim()
  if (!q) return
  state.history = [q].concat(state.history.filter(function(h) { return h !== q })).slice(0, HISTORY_LIMIT)
}

function isFavorite(state, key) {
  return state.favorites.indexOf(key) >= 0
}

function toggleFavorite(state, key) {
  var i = state.favorites.indexOf(key)
  if (i >= 0) state.favorites.splice(i, 1)
  else state.favorites.push(key)
  return i < 0
}

// Move a favourite up (delta -1) or down (+1). Returns true if it moved.
function moveFavorite(state, key, delta) {
  var i = state.favorites.indexOf(key)
  var j = i + delta
  if (i < 0 || j < 0 || j >= state.favorites.length) return false
  state.favorites.splice(i, 1)
  state.favorites.splice(j, 0, key)
  return true
}

function setAlias(state, key, alias) {
  var a = String(alias || "").trim()
  if (a) state.aliases[key] = a
  else delete state.aliases[key]
}

function setDisabled(state, key, disabled) {
  if (disabled) state.disabled[key] = true
  else delete state.disabled[key]
  if (disabled) {
    var i = state.favorites.indexOf(key)
    if (i >= 0) state.favorites.splice(i, 1)
  }
}

// ------------------------------------------------------------ combos
// Apps launched together (docs/SPEC.md §3, "Combos"). A combo is a list of
// app row keys ("apps:<desktop id>") in launch order; its id is that list
// joined with "+", so the same set in the same order is never stored twice.

var COMBO_MAX = 6

function comboId(apps) {
  return apps.join("+")
}

// Add `app` to the combo `id` (or create the combo `base` + `app` when `id`
// is not stored yet). Returns the new combo id, or "" when nothing changed.
function addToCombo(state, base, app, now) {
  var apps = base.slice()
  if (!app || apps.indexOf(app) >= 0 || apps.length >= COMBO_MAX) return ""
  apps.push(app)
  if (apps.length < 2) return ""
  var oldId = comboId(base)
  var id = comboId(apps)
  var old = state.combos[oldId]
  state.combos[id] = { apps: apps, at: now }
  if (old && base.length >= 2) {
    delete state.combos[oldId]
    renameKey(state, "combos:" + oldId, "combos:" + id)
  }
  return id
}

function removeCombo(state, id) {
  delete state.combos[id]
  var key = "combos:" + id
  delete state.frecency[key]
  delete state.terms[key]
  delete state.aliases[key]
  delete state.disabled[key]
  var i = state.favorites.indexOf(key)
  if (i >= 0) state.favorites.splice(i, 1)
}

// Keep ranking, alias and favourite when a combo grows.
function renameKey(state, from, to) {
  ;["frecency", "terms", "aliases", "disabled"].forEach(function(field) {
    if (state[field][from] !== undefined) { state[field][to] = state[field][from]; delete state[field][from] }
  })
  var i = state.favorites.indexOf(from)
  if (i >= 0) state.favorites[i] = to
}

// Stored combos that contain the app row `key`, most used first.
function combosWith(state, key, now) {
  var out = []
  for (var id in state.combos) {
    var c = state.combos[id]
    if (c && Array.isArray(c.apps) && c.apps.indexOf(key) >= 0 && !state.disabled["combos:" + id]) out.push(id)
  }
  out.sort(function(a, b) { return frecency(state, "combos:" + b, now) - frecency(state, "combos:" + a, now) || (state.combos[b].at || 0) - (state.combos[a].at || 0) })
  return out
}

if (typeof module !== "undefined") {
  module.exports = { empty: empty, upgrade: upgrade, frecency: frecency, recordUse: recordUse,
    terms: terms, picks: picks, resetRanking: resetRanking, pushHistory: pushHistory, isFavorite: isFavorite,
    toggleFavorite: toggleFavorite, moveFavorite: moveFavorite, setAlias: setAlias,
    setDisabled: setDisabled, comboId: comboId, addToCombo: addToCombo, removeCombo: removeCombo,
    combosWith: combosWith, COMBO_MAX: COMBO_MAX, HALF_LIFE_MS: HALF_LIFE_MS, TERM_TTL_MS: TERM_TTL_MS }
}
