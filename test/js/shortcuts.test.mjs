import {test} from "node:test"
import assert from "node:assert/strict"
import {bindShortcuts, defaults, voiceAction, keyBinding} from "../../assets/js/shortcuts.js"

const target = {closest: () => null}
const space = {target, code: "Space", key: " "}
const v = {target, code: "KeyV", key: "v"}

test("the defaults distinguish a hold from a continuous toggle", () => {
  assert.equal(voiceAction(space, defaults), "hold")
  assert.equal(voiceAction(v, defaults), null)
  assert.equal(voiceAction({...v, altKey: true, key: "√"}, defaults), "toggle")
  assert.equal(voiceAction({...v, ctrlKey: true}, defaults), null)
  assert.equal(voiceAction(space, {...defaults, hold: ""}), null)
})

test("a binding matches the exact modifiers, independent of caps lock", () => {
  const toggle = keyBinding({...v, ctrlKey: true, shiftKey: true})
  const shortcuts = {...defaults, toggle}
  assert.equal(voiceAction({...v, key: "V", ctrlKey: true, shiftKey: true}, shortcuts), "toggle")
  assert.equal(voiceAction({...v, ctrlKey: true}, shortcuts), null)
  assert.equal(voiceAction(v, shortcuts), null)
})

test("repeats, composition, editing and native activation never start recording", () => {
  for (const flags of [
    {isComposing: true}, {repeat: true}, {keyCode: 229}, {defaultPrevented: true},
    {target: {...target, isContentEditable: true}},
    {target: {closest: selector => selector.includes("textarea")}},
    {target: {closest: selector => selector.includes("button")}},
  ]) assert.equal(voiceAction({...space, ...flags}, defaults), null)
})

test("server shortcut changes take effect without reloading or reading browser storage", t => {
  const events = new AbortController()
  globalThis.window = new EventTarget()
  globalThis.document = new EventTarget()
  t.after(() => {
    events.abort()
    delete globalThis.window
    delete globalThis.document
  })
  const calls = []
  const voice = {
    el: {...target, dataset: {}, querySelector: () => null}, currentSession: "1",
    settings: {shortcuts: {hold: "", toggle: "KeyB"}},
    begin(mode) { calls.push(mode) },
    toggleVoice() { calls.push("toggle") },
  }
  bindShortcuts(voice, events.signal)
  const press = code => window.dispatchEvent(Object.assign(new Event("keydown"), {code}))
  press("Space")
  press("KeyB")
  voice.settings = {shortcuts: {hold: "KeyC", toggle: ""}}
  press("KeyB")
  press("KeyC")
  assert.deepEqual(calls, ["toggle", "ptt"])
})

test("releasing during startup, losing focus or switching tabs ends a hold exactly once", t => {
  const events = new AbortController()
  const calls = []
  globalThis.window = new EventTarget()
  globalThis.document = new EventTarget()
  t.after(() => {
    events.abort()
    delete globalThis.window
    delete globalThis.document
  })
  bindShortcuts({
    el: {...target, dataset: {}, querySelector: () => null}, currentSession: "1",
    begin(mode) { calls.push(mode) },
    endHold() { calls.push("release") },
  }, events.signal)
  const press = (type, flags) => window.dispatchEvent(Object.assign(new Event(type), {code: "Space", key: " "}, flags))
  press("keydown")
  press("keydown", {repeat: true})
  press("keyup")
  press("keydown")
  window.dispatchEvent(new Event("blur"))
  press("keyup")
  press("keydown")
  document.hidden = true
  document.dispatchEvent(new Event("visibilitychange"))
  press("keydown")
  assert.deepEqual(calls, ["ptt", "release", "ptt", "release", "ptt", "release"])
})

test("repeats of the held key are kept from the page, which would scroll", t => {
  const events = new AbortController()
  const calls = []
  globalThis.window = new EventTarget()
  globalThis.document = new EventTarget()
  t.after(() => {
    events.abort()
    delete globalThis.window
    delete globalThis.document
  })
  bindShortcuts({
    el: {...target, dataset: {}, querySelector: () => null}, currentSession: "1",
    begin(mode) { calls.push(mode) },
    endHold() { calls.push("release") },
  }, events.signal)
  const press = (type, flags) => {
    const event = Object.assign(new Event(type, {cancelable: true}), {code: "Space", key: " "}, flags)
    window.dispatchEvent(event)
    return event.defaultPrevented
  }
  assert.equal(press("keydown", {repeat: true}), false)
  assert.equal(press("keydown"), true)
  assert.equal(press("keydown", {repeat: true}), true)
  press("keyup")
  assert.equal(press("keydown", {repeat: true}), false)
  assert.deepEqual(calls, ["ptt", "release"])
})

test("the hold key acts in ptt-reply mode", t => {
  const events = new AbortController()
  const calls = []
  globalThis.window = new EventTarget()
  globalThis.document = new EventTarget()
  t.after(() => {
    events.abort()
    delete globalThis.window
    delete globalThis.document
  })
  const voice = {
    el: {...target, dataset: {}, querySelector: () => null}, currentSession: "1",
    begin(mode) { calls.push(`${this.mode}: ${mode}`) },
    endHold() { calls.push(`${this.mode}: release`) },
  }
  bindShortcuts(voice, events.signal)
  const press = type => window.dispatchEvent(Object.assign(new Event(type), {code: "Space", key: " "}))
  for (const mode of ["continuous", "ptt", "ptt-reply"]) {
    voice.mode = mode
    press("keydown")
    press("keyup")
  }
  assert.deepEqual(calls, ["ptt-reply: ptt", "ptt-reply: release"])
})

test("an open sheet stops shortcuts on a phone only", t => {
  const events = new AbortController()
  const calls = []
  let laptop = false
  globalThis.window = new EventTarget()
  globalThis.document = new EventTarget()
  globalThis.matchMedia = () => ({matches: laptop})
  t.after(() => {
    events.abort()
    delete globalThis.window
    delete globalThis.document
    delete globalThis.matchMedia
  })
  bindShortcuts({
    el: {closest: () => ({}), dataset: {}, querySelector: () => null}, currentSession: "1",
    toggleVoice() { calls.push("toggle") },
  }, events.signal)
  const press = () => window.dispatchEvent(Object.assign(new Event("keydown"), {code: "KeyV", altKey: true}))
  press()
  assert.deepEqual(calls, [])
  laptop = true
  press()
  assert.deepEqual(calls, ["toggle"])
})
