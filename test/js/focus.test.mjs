import {test, beforeEach, afterEach} from "node:test"
import assert from "node:assert/strict"
import {bindFocus} from "../../assets/js/focus.js"

// The page: the control to focus, and `body`, where focus falls when the
// focused element leaves the page.
let focused
const body = {}
const field = {id: "brain-backup-input", focus() { focused = this }}

beforeEach(() => {
  focused = body
  globalThis.window = new EventTarget()
  globalThis.document = Object.defineProperties({}, {
    getElementById: {value: id => (id === field.id ? field : null)},
    activeElement: {get: () => focused},
    body: {value: body},
  })
  bindFocus()
})

afterEach(() => {
  delete globalThis.window
  delete globalThis.document
})

const input = type => window.dispatchEvent(new Event(type))
// The "focus" event Settings pushes, as LiveView dispatches it after a patch.
const push = (id = field.id) => window.dispatchEvent(new CustomEvent("phx:focus", {detail: {id}}))

test("after the keyboard, the pushed focus lands where the patch dropped it", () => {
  input("keydown")
  push("gone") // not on the page
  assert.equal(focused, body)
  push()
  assert.equal(focused, field)

  focused = null // no active element at all
  push()
  assert.equal(focused, field)
})

test("a field the user has moved to keeps the focus", () => {
  const elsewhere = {}
  input("keydown")
  focused = elsewhere
  push()
  assert.equal(focused, elsewhere)
})

test("after a click or a tap nothing is focused, until a key is pressed again", () => {
  push() // no input yet
  assert.equal(focused, body)
  input("keydown")
  input("pointerdown")
  push()
  assert.equal(focused, body)
  input("keydown")
  push()
  assert.equal(focused, field)
})

test("a click without a pointer, as a screen reader makes, counts as the keyboard", () => {
  const click = detail => window.dispatchEvent(Object.assign(new Event("click"), {detail}))
  input("pointerdown")
  click(1)
  push()
  assert.equal(focused, body)
  click(0)
  push()
  assert.equal(focused, field)
})
