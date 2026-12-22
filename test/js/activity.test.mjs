import {test} from "node:test"
import assert from "node:assert/strict"
import {Activity} from "../../assets/js/activity.js"

// The hook over lines "a", "b" and "c". Clicking a line only notes it, as the
// page does until the server's answer; answer() is that answer. A line waits for
// its own, and LiveView patches nothing for a click on the selected line.
function activity(selected) {
  const handlers = {}
  const clicked = []
  const waiting = []
  const lines = ["a", "b", "c"].map(id => ({
    id,
    getAttribute: () => String(id === selected),
    closest: selector => selector === "[role=option]" ? lines.find(l => l.id === id) : null,
    click() { clicked.push(id); if (id !== selected) waiting.push(id); handlers.click({target: this}) },
    scrollIntoView() {},
  }))
  const el = {
    addEventListener: (name, fn) => { handlers[name] = fn },
    querySelectorAll: () => lines,
    querySelector: selector => selector === ".phx-click-loading" ? waiting[0] ?? null : null,
  }
  const hook = Object.assign(Object.create(Activity), {el})
  hook.mounted()
  const press = (key, inList = true) => {
    let prevented = false
    const target = {closest: selector => inList && selector === "#transcript" ? el : null}
    handlers.keydown({key, target, preventDefault() { prevented = true }})
    return prevented
  }
  const patch = id => { selected = id; hook.updated() }
  const answer = id => { waiting.shift(); patch(id) }
  return {hook, press, answer, patch, clicked, lines}
}

test("the arrow keys choose the line above or below, and stop at the ends", () => {
  const {press, answer, clicked} = activity("b")
  assert.equal(press("ArrowDown"), true)
  answer("c")
  press("ArrowDown")
  assert.deepEqual(clicked, ["c"])
  press("ArrowUp")
  answer("b")
  press("ArrowUp")
  assert.deepEqual(clicked, ["c", "b", "a"])
})

test("a held key doesn't wait for the server", () => {
  const {press, answer, clicked} = activity("a")
  press("ArrowDown")
  press("ArrowDown")
  assert.deepEqual(clicked, ["b", "c"])
  // The answer to the first press comes late.
  answer("b")
  press("ArrowUp")
  assert.deepEqual(clicked, ["b", "c", "b"])
})

test("a line clicked by hand is where the keys go on from", () => {
  const {press, clicked, lines} = activity("a")
  lines[2].click()
  press("ArrowUp")
  assert.deepEqual(clicked, ["c", "b"])
})

test("the keys go on from the selected line once every click is answered", () => {
  const {press, patch, clicked, lines} = activity("b")
  // A click on the selected line changes nothing; then a new line is selected.
  lines[1].click()
  patch("c")
  press("ArrowUp")
  assert.deepEqual(clicked, ["b", "b"])
})

test("with no selected line, the keys start at the newest", () => {
  const {press, clicked} = activity(null)
  press("ArrowUp")
  assert.deepEqual(clicked, ["c"])
})

test("Copy twice leaves the button as it was", async t => {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const copied = []
  const clipboard = {writeText: async text => copied.push(text)}
  Object.defineProperty(navigator, "clipboard", {value: clipboard, configurable: true})
  t.after(() => delete navigator.clipboard)
  const button = {textContent: "Copy answer"}
  const hook = Object.assign(Object.create(Activity), {el: {querySelector: () => ({textContent: "The RAV4."})}})
  await hook.copy(button)
  assert.equal(button.textContent, "Copied")
  await hook.copy(button)
  t.mock.timers.tick(1400)
  assert.equal(button.textContent, "Copy answer")
  assert.deepEqual(copied, ["The RAV4.", "The RAV4."])
})

test("other keys, and keys outside the list, are left alone", () => {
  const {press, clicked} = activity("a")
  assert.equal(press("ArrowDown", false), false)
  assert.equal(press(" "), false)
  assert.equal(press("Enter"), false)
  assert.deepEqual(clicked, [])
})
