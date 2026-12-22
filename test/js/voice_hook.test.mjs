import {test} from "node:test"
import assert from "node:assert/strict"
import {registerHooks} from "node:module"

// voice_hook.js imports Phoenix and the voice detector by package name, which
// only esbuild resolves, and its own files without ".js": stub the packages and
// add the extension (node 22.15 and later).
const stub = "data:text/javascript,export class Socket {}; export const MicVAD = {}"

registerHooks({
  resolve(specifier, context, nextResolve) {
    if (specifier === "phoenix" || specifier.startsWith("@ricky0123/"))
      return {url: stub, format: "module", shortCircuit: true}
    const own = /^\.\/[a-z_]+$/.test(specifier)
    return nextResolve(own ? `${specifier}.js` : specifier, context)
  },
})

const {Voice} = await import("../../assets/js/voice_hook.js")

// The hook joined to a session's channel, with `state` as it is now.
function voice(state) {
  const pushes = []
  const notes = []
  const reply = {receive: () => reply}
  const hook = Object.assign(Object.create(Voice), {
    socket: {},
    channel: {push: (event, payload) => { pushes.push([event, payload]); return reply }},
    note(text) { notes.push(text) },
    ...state,
  })
  return {hook, pushes, notes}
}

test("a result isn't asked for while voice is still starting", () => {
  // Before "start" the server would answer in text, which ends voice mode here.
  for (const mode of ["continuous", "ptt"]) {
    const {hook, pushes, notes} = voice({mode, started: false})
    hook.searchAction("read_search", "3")
    assert.deepEqual(pushes, [])
    assert.deepEqual(notes, ["Finish starting voice mode before reading a result."])
  }
})

test("removing a search works while voice starts", () => {
  const {hook, pushes, notes} = voice({mode: "continuous", started: false})
  hook.searchAction("cancel_search", "3")
  assert.deepEqual(pushes, [["cancel_search", {id: 3}]])
  assert.deepEqual(notes, [])
})

test("a result is asked for with voice off, and once voice runs", () => {
  for (const state of [{mode: null, started: false}, {mode: "continuous", started: true}]) {
    const {hook, pushes} = voice(state)
    hook.searchAction("read_search", "3")
    assert.deepEqual(pushes, [["read_search", {id: 3}]])
  }
})

test("the list of searches works in the right pane, outside the hook's element", t => {
  globalThis.window = new EventTarget()
  globalThis.document = new EventTarget()
  const {hook, pushes} = voice({el: {dataset: {}, addEventListener() {}}})
  t.after(() => {
    hook.events.abort()
    delete globalThis.window
    delete globalThis.document
  })
  hook.mounted()
  let blurred = 0
  const click = (action, detail) => {
    const button = {blur() { blurred++ }}
    const target = {closest: selector =>
      selector === "li" ? {dataset: {id: "3"}} :
        selector.includes("#searches button") ? button :
          selector === `#searches [data-${action}]` ? button : null}
    const event = Object.assign(new Event("click"), {detail})
    Object.defineProperty(event, "target", {value: target})
    document.dispatchEvent(event)
  }
  click("read", 1)
  click("cancel", 1)
  click("cancel", 2)
  assert.deepEqual(pushes, [["read_search", {id: 3}], ["cancel_search", {id: 3}]])
  // A focused button would take Space, the push-to-talk key.
  assert.equal(blurred, 3)
})
