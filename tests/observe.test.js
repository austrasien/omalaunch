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
  assert.deepStrictEqual(O.suggestFor(obs, "mail", now), ["mail", "chat"])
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
  assert.deepStrictEqual(O.suggestFor(obs, "chat", now), ["chat", "mail", "agenda"])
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
  for (let i = 0; i < O.IGNORE_LIMIT - 1; i++) assert.strictEqual(O.noteIgnored(obs, "mail", ["mail", "chat"]), false)
  O.noteAccepted(obs, ["mail", "chat"])
  for (let i = 0; i < O.IGNORE_LIMIT - 1; i++) O.noteIgnored(obs, "mail", ["mail", "chat"])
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
