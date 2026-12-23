const test = require("node:test")
const assert = require("node:assert")
const path = require("node:path")
const O = require(path.join(__dirname, "..", "plugin", "core", "Observe.js"))

const DAY = 24 * 3600 * 1000

// `times` sessions where `apps` open in order on one workspace.
function sessions(obs, apps, times, start) {
  for (let t = 0; t < times; t++) {
    const now = start + t * DAY
    apps.forEach((a, i) => {
      O.noteOpen(obs, a, now)
      for (let j = 0; j < i; j++) O.notePair(obs, apps[j], a, 1, now)
    })
  }
  return start + (times - 1) * DAY
}

test("a pair seen three times is suggested, in learned order", () => {
  const obs = O.empty()
  const now = sessions(obs, ["chat", "mail"], 3, 0)
  assert.deepStrictEqual(O.suggestFor(obs, "mail", now), ["chat", "mail"])
  assert.deepStrictEqual(O.suggestFor(obs, "chat", now), ["chat", "mail"])
  // Twice is not enough.
  const two = O.empty()
  const t2 = sessions(two, ["chat", "mail"], 2, 0)
  assert.deepStrictEqual(O.suggestFor(two, "mail", t2), [])
})

test("an app open everywhere is not suggested", () => {
  const obs = O.empty()
  let now = sessions(obs, ["browser", "mail"], 3, 0)
  for (let i = 0; i < 20; i++) O.noteOpen(obs, "browser", now)
  assert.deepStrictEqual(O.suggestFor(obs, "mail", now), [])
})

test("a trio needs all three pairs", () => {
  const obs = O.empty()
  let now = sessions(obs, ["mail", "chat", "agenda"], 3, 0)
  assert.deepStrictEqual(O.suggestFor(obs, "chat", now), ["mail", "chat", "agenda"])
  const weak = O.empty()
  now = sessions(weak, ["mail", "chat"], 3, 0)
  sessions(weak, ["chat", "agenda"], 3, 0)
  assert.strictEqual(O.suggestFor(weak, "chat", now).length, 2)
})

test("old habits fade", () => {
  const obs = O.empty()
  const now = sessions(obs, ["chat", "mail"], 3, 0)
  assert.deepStrictEqual(O.suggestFor(obs, "mail", now + 14 * DAY), [])
  O.prune(obs, now + 60 * DAY)
  assert.deepStrictEqual(obs.pairs, {})
})

test("dismissed or ignored five times: no longer offered", () => {
  const obs = O.empty()
  const now = sessions(obs, ["chat", "mail"], 4, 0)
  for (let i = 0; i < O.DEFAULTS.ignoreLimit - 1; i++) assert.strictEqual(O.noteIgnored(obs, "mail", ["mail", "chat"]), false)
  O.noteAccepted(obs, ["mail", "chat"])
  for (let i = 0; i < O.DEFAULTS.ignoreLimit - 1; i++) O.noteIgnored(obs, "mail", ["mail", "chat"])
  assert.strictEqual(O.suggestFor(obs, "mail", now).length, 2)
  assert.strictEqual(O.noteIgnored(obs, "mail", ["mail", "chat"]), true)
  assert.deepStrictEqual(O.suggestFor(obs, "mail", now), [])
})

test("candidates limit the suggestion to known apps", () => {
  const obs = O.empty()
  const now = sessions(obs, ["chat", "mail"], 3, 0)
  assert.deepStrictEqual(O.suggestFor(obs, "mail", now, { mail: true }), [])
  assert.deepStrictEqual(O.upgrade({ pairs: [] }).pairs, {})
})

test("web app classes lose their browser prefix, browsers keep theirs", () => {
  assert.strictEqual(O.normalizeClass("chrome-chat.google.com__u_1_app_home-Default"), O.normalizeClass("brave-chat.google.com__u_1_app_home-Default"))
  assert.strictEqual(O.normalizeClass("brave-browser"), "brave-browser")
})

test("time together counts, capped per day", () => {
  const obs = O.empty()
  const t0 = new Date(2026, 11, 1, 9).getTime()
  for (let d = 0; d < 3; d++) O.noteTime(obs, ["mail", "chat"], 10, t0 + d * DAY)
  // 10 h a day is capped at 1 a day: three days make a suggestion.
  assert.strictEqual(O.suggestFor(obs, "mail", t0 + 2 * DAY).length, 2)
  const one = O.empty()
  O.noteTime(one, ["mail", "chat"], 10, t0)
  O.noteTime(one, ["mail", "chat"], 10, t0 + 3600 * 1000)
  assert.ok(O.together(one, "mail", "chat", t0 + 3600 * 1000) <= 1 + 1e-9)
})

test("habitual workspace needs a clear majority", () => {
  const obs = O.empty()
  O.notePlace(obs, "mail", "1", 3, 0)
  O.notePlace(obs, "chat", "1", 2, 0)
  O.notePlace(obs, "chat", "4", 1, 0)
  assert.strictEqual(O.habitualPlace(obs, ["mail", "chat"], 0), "1")
  O.notePlace(obs, "mail", "4", 5, 0)
  assert.strictEqual(O.habitualPlace(obs, ["mail", "chat"], 0), "")
})

test("top groups skip stored sets and keep the best", () => {
  const obs = O.empty()
  let now = sessions(obs, ["chat", "mail"], 4, 0)
  sessions(obs, ["term", "editor"], 3, 0)
  const all = O.topGroups(obs, now, null, {}, 5)
  assert.deepStrictEqual(all.map((g) => g.set), ["chat+mail", "editor+term"])
  assert.deepStrictEqual(O.topGroups(obs, now, null, { "chat+mail": true }, 5).map((g) => g.set), ["editor+term"])
})

test("layouts: reading order gives the launch order, targets scale back", () => {
  const mon = { x: 0, y: 0, w: 2304, h: 1536 }
  const lay = O.snapshot([
    { app: "chat", x: 1159, y: 2, w: 1130, h: 1532 },
    { app: "mail", x: 15, y: 2, w: 1130, h: 1532 },
    { app: "calc", x: 800, y: 500, w: 400, h: 300, floating: true },
  ], mon, 0)
  assert.deepStrictEqual(O.launchOrder(lay, ["chat", "mail", "calc"]), ["mail", "chat", "calc"])
  assert.deepStrictEqual(O.launchOrder(lay, ["chat", "mail"]), ["chat", "mail"])
  const t = O.targets(lay, { x: 0, y: 0, w: 2304, h: 1536 })
  assert.strictEqual(t[0].x, 15)
  assert.strictEqual(t[2].floating, true)
  const nudged = O.snapshot([
    { app: "mail", x: 17, y: 2, w: 1130, h: 1532 },
    { app: "chat", x: 1159, y: 2, w: 1128, h: 1532 },
    { app: "calc", x: 800, y: 500, w: 400, h: 300, floating: true },
  ], mon, 1)
  assert.ok(O.sameLayout(lay, nudged))
})

test("overrides from combos.json", () => {
  assert.strictEqual(O.configure({ minPair: 3, bogus: 1, minJaccard: "x" }).minPair, 3)
  assert.strictEqual(O.config().minJaccard, O.DEFAULTS.minJaccard)
  O.configure(null)
  assert.strictEqual(O.config().minPair, O.DEFAULTS.minPair)
})
