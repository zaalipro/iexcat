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
    el: {querySelector: () => null},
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

const playButton = pressed => ({dataset: {replay: "7"}, getAttribute: () => String(pressed)})

test("an answer is said again on the open audio, or not while voice starts", async () => {
  const on = voice({mode: "continuous", started: true})
  await on.hook.replay(playButton(false))
  assert.deepEqual(on.pushes, [["replay", {id: 7}]])

  const starting = voice({mode: "continuous", started: false})
  await starting.hook.replay(playButton(false))
  assert.deepEqual(starting.pushes, [])
  assert.deepEqual(starting.notes, ["Finish starting voice mode before playing an answer."])
})

test("with voice off an answer waits for the speaker, without the microphone", async () => {
  let routed
  const audio = {route: new Promise(resolve => { routed = resolve })}
  const off = {
    mode: null, currentSession: "1",
    openAudio(mode) { Object.assign(this, {audio, mode, started: false}); return audio },
    startMic() { assert.fail("the microphone was opened") },
  }
  const {hook, pushes} = voice(off)
  const replaying = hook.replay(playButton(false))
  assert.deepEqual(pushes, [])
  routed()
  await replaying
  assert.equal(hook.started, true)
  assert.deepEqual(pushes, [["replay", {id: 7}]])

  // The push-to-talk key was pressed meanwhile, or voice was stopped.
  for (const change of [{mode: "ptt"}, {audio: null}]) {
    const {hook, pushes} = voice(off)
    const replaying = hook.replay(playButton(false))
    Object.assign(hook, change)
    await replaying
    assert.deepEqual(pushes, [])
  }
})

// The hook with an open speaker, whose state changes and requests the test drives.
function playing(state) {
  const requests = []
  const audio = {route: Promise.resolve()}
  const {hook} = voice({
    mode: "ptt-reply", started: true, audio, state: "speaking", currentSession: "1",
    closeAudio() { Object.assign(this, {audio: null, mode: null, started: false, replayPushed: false}) },
    request(event, id, onError) { requests.push(onError) },
    playful() {}, syncMic() {}, syncControls() {},
    ...state,
  })
  const quiet = {player: {stop() {}}}
  Object.assign(audio, quiet)
  return {hook, audio, requests}
}

test("the idle of an earlier reply leaves the speaker open for the replay, whose own closes it", async () => {
  const {hook, audio} = playing()
  await hook.replay(playButton(false))
  hook.setState("idle")
  assert.equal(hook.audio, audio)
  hook.setState("thinking")
  hook.setState("speaking")
  hook.setState("idle")
  assert.equal(hook.audio, null)
})

test("a refused replay closes the speaker, unless a reply still uses it", async () => {
  const after = playing()
  await after.hook.replay(playButton(false))
  after.hook.setState("idle")
  after.requests[0]()
  assert.equal(after.hook.audio, null)

  const during = playing()
  await during.hook.replay(playButton(false))
  during.requests[0]()
  assert.equal(during.hook.audio, during.audio)
  during.hook.setState("idle")
  assert.equal(during.hook.audio, null)

  const opened = playing({mode: null, audio: null, state: "chatting", openAudio(mode) {
    return Object.assign(this, {audio: {route: Promise.resolve(), player: {stop() {}}}, mode}).audio
  }})
  await opened.hook.replay(playButton(false))
  opened.requests[0]()
  assert.equal(opened.hook.audio, null)
})

test("files can be sent without words once they are uploaded", () => {
  const form = {querySelector: name => name === "textarea" ? {value: " "} : {disabled: false}}
  const send = shown => {
    const {hook, pushes, notes} = voice({mode: null, el: {querySelector: selector => shown.some(name => selector.endsWith(`[data-${name}]`)) || null}})
    hook.sendText(form)
    return [pushes.length, notes.at(-1)]
  }
  assert.deepEqual(send([]), [0, undefined])
  assert.deepEqual(send(["file"]), [1, ""])
  assert.deepEqual(send(["file", "uploading"]), [0, "Wait until your files are uploaded."])
})

test("a message can be sent over an answer that is playing, but not while voice starts", () => {
  const form = text => ({querySelector: name => name === "textarea" ? {value: text} : {disabled: false}})
  const playing = voice({mode: "ptt-reply", started: true})
  playing.hook.sendText(form("Hello."))
  assert.deepEqual(playing.pushes, [["text", {text: "Hello.", audio_response: false}]])
  const starting = voice({mode: "ptt", started: false})
  starting.hook.sendText(form("Hello."))
  assert.deepEqual(starting.pushes, [])
})

test("the play button stops an answer it is playing", async () => {
  const {hook, pushes} = voice({mode: "ptt-reply", started: true})
  await hook.replay(playButton(true))
  assert.deepEqual(pushes, [["interrupt", undefined]])
})

test("the searches' buttons work in the right pane, outside the hook's element", t => {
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
        selector.includes("#p-transcript button") ? button :
          selector === `[data-${action}]` ? button : null}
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

test("a button clicked with the pointer gives the focus back, so Space stays push-to-talk", t => {
  globalThis.window = new EventTarget()
  globalThis.document = new EventTarget()
  const {hook} = voice({el: {dataset: {}, addEventListener() {}}})
  t.after(() => {
    hook.events.abort()
    delete globalThis.window
    delete globalThis.document
  })
  hook.mounted()
  let blurred = 0
  const click = (part, detail) => {
    const button = {blur() { blurred++ }}
    const event = Object.assign(new Event("click"), {detail})
    Object.defineProperty(event, "target", {value: {closest: selector => selector.split(", ").includes(part) ? button : null}})
    document.dispatchEvent(event)
  }
  // A conversation in the rail, a panel's toggle, a side tab and Send.
  for (const part of [".rail button", ".icon-btn", ".tabs button", "#chat-send"]) click(part, 1)
  assert.equal(blurred, 4)
  // A key's click leaves the focus where the keyboard put it.
  click(".rail button", 0)
  assert.equal(blurred, 4)
})

test("leaving a conversation while voice starts gives the microphone back", () => {
  let closed = 0
  const {hook} = playing({mode: "continuous", started: false, state: "idle", channel: {leave() {}}, closeAudio() { closed++; this.mode = null }})
  hook.leave()
  assert.equal(closed, 1)
  hook.leave()
  assert.equal(closed, 1)
})
