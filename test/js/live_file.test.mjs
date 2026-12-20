import {test, beforeEach, afterEach} from "node:test"
import assert from "node:assert/strict"
import {LiveFile} from "../../assets/js/live_file.js"

beforeEach(() => { globalThis.document = {activeElement: null} })
afterEach(() => { delete globalThis.document })

// The hook on a Memory (or Notes) field. `patch` plays one LiveView update the
// way LiveView does it: beforeUpdate, then the new value only when the field
// isn't focused, then updated.
function mount(value, focusEvent = "focus_memory") {
  const pushes = []
  const el = {value, getAttribute: name => (name === "phx-focus" ? focusEvent : null)}
  const hook = Object.assign(Object.create(LiveFile), {
    el,
    pushEvent(event, payload, onReply) {
      pushes.push([event, payload])
      onReply?.({})
    },
  })
  hook.mounted()

  const patch = text => {
    hook.beforeUpdate({value: text})
    if (document.activeElement !== el) el.value = text
    hook.updated()
  }

  return {el, pushes, patch, focus: () => { document.activeElement = el }}
}

const blur = () => { document.activeElement = null }

test("an unfocused field takes the saved line and sends nothing", () => {
  const {el, pushes, patch} = mount("")
  patch("- 12345\n")
  assert.equal(el.value, "- 12345\n")
  assert.deepEqual(pushes, [])
})

test("a focused field the user hasn't typed in shows each saved line and sends focus again", () => {
  const {el, pushes, patch, focus} = mount("")
  focus()
  patch("- 12345\n")
  patch("- 12345\n- 67890\n")
  assert.equal(el.value, "- 12345\n- 67890\n")
  assert.deepEqual(pushes, [
    ["focus_memory", {value: "- 12345\n"}],
    ["focus_memory", {value: "- 12345\n- 67890\n"}],
  ])
})

test("a focused field the user typed in keeps their text", () => {
  const {el, pushes, patch, focus} = mount("")
  focus()
  el.value = "- mine"
  patch("- 12345\n")
  assert.equal(el.value, "- mine")
  assert.deepEqual(pushes, [])
})

test("the merged text after a blur counts as untouched once focused again", () => {
  const {el, pushes, patch, focus} = mount("")
  focus()
  el.value = "- mine"
  patch("- 12345\n")
  blur()
  patch("- mine\n- 12345\n")
  focus()
  patch("- mine\n- 12345\n- 67890\n")
  assert.equal(el.value, "- mine\n- 12345\n- 67890\n")
  assert.deepEqual(pushes, [["focus_memory", {value: "- mine\n- 12345\n- 67890\n"}]])
})

test("an update that leaves the text as it is sends nothing", () => {
  const {el, pushes, patch, focus} = mount("- 12345\n")
  focus()
  patch("- 12345\n")
  assert.equal(el.value, "- 12345\n")
  assert.deepEqual(pushes, [])
})

test("the Notes field sends its own focus event", () => {
  const {pushes, patch, focus} = mount("Be blunt.\n", "focus_notes")
  focus()
  patch("Be blunt. Post at 7pm.\n")
  assert.deepEqual(pushes, [["focus_notes", {value: "Be blunt. Post at 7pm.\n"}]])
})
