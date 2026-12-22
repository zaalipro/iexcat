import {test} from "node:test"
import assert from "node:assert/strict"
import {bindSizes} from "../../assets/js/sizes.js"

// A page with panels of these sizes, whose CSS allows a panel at most 600 px.
function page(t, saved) {
  const vars = {}
  const classes = new Set()
  const store = {value: saved}
  const defaults = {rail: 264, side: 360, reader: 268}
  const size = name => Math.min(600, parseInt(vars[`--${name}-size`]) || defaults[name])
  globalThis.document = Object.assign(new EventTarget(), {
    documentElement: {
      style: {setProperty: (name, value) => { vars[name] = value }, removeProperty: name => { delete vars[name] }},
      classList: {add: name => classes.add(name), remove: name => classes.delete(name)},
    },
    getElementById: name => ({getBoundingClientRect: () => ({width: size(name), height: size(name)})}),
  })
  globalThis.requestAnimationFrame = run => run()
  t.after(() => { delete globalThis.document; delete globalThis.requestAnimationFrame })
  bindSizes(() => ({getItem: () => store.value ?? null, setItem: (_key, value) => { store.value = value }}))

  const send = (type, data, props = {}) => {
    const el = {dataset: data, attrs: {}, setPointerCapture() {}, setAttribute(name, value) { this.attrs[name] = value }}
    const names = {resize: "[data-resize]", readerText: "[data-reader-text]"}
    el.closest = selector => Object.keys(data).some(key => names[key] === selector) ? el : null
    const event = Object.assign(new Event(type, {cancelable: true}), props)
    Object.defineProperty(event, "target", {value: el})
    document.dispatchEvent(event)
    return {el, event}
  }
  return {vars, classes, send, saved: () => JSON.parse(store.value)}
}

test("remembered sizes are back at once, without sliding there", t => {
  const {vars, classes} = page(t, JSON.stringify({rail: 300, "reader-text": 1.3}))
  assert.deepEqual(vars, {"--rail-size": "300px", "--reader-text-size": "1.3"})
  assert.equal(classes.has("resizing"), false)
})

test("anything else in storage is left out", t => {
  const {vars} = page(t, JSON.stringify({rail: "300px; x", side: -4, reader: null, "reader-text": 9, other: 1}))
  assert.deepEqual(vars, {})
})

test("broken storage doesn't stop the page", t => {
  assert.deepEqual(page(t, "{").vars, {})
})

test("a drag resizes a panel by its own edge, within the page's limits", t => {
  const {vars, classes, send, saved} = page(t)
  const drag = (name, from, to) => {
    send("pointerdown", {resize: name}, {button: 0, clientX: from, clientY: from})
    assert.equal(classes.has("resizing"), true)
    send("pointermove", {}, {clientX: to, clientY: to})
    send("pointerup", {})
    assert.equal(classes.has("resizing"), false)
  }
  drag("rail", 264, 300)
  drag("side", 1000, 900)
  drag("reader", 500, 540)
  assert.deepEqual(vars, {"--rail-size": "300px", "--side-size": "460px", "--reader-size": "228px"})

  drag("side", 900, 0)
  assert.deepEqual(saved(), {rail: 300, side: 600, reader: 228})
})

test("a click on an edge keeps the default, and a double click brings it back", t => {
  const {vars, send} = page(t)
  send("pointerdown", {resize: "rail"}, {button: 0, clientX: 264, clientY: 0})
  send("pointerup", {})
  assert.deepEqual(vars, {})

  send("keydown", {resize: "rail"}, {key: "ArrowRight"})
  assert.deepEqual(vars, {"--rail-size": "280px"})
  send("dblclick", {resize: "rail"})
  assert.deepEqual(vars, {})
})

test("the arrow keys move the edge", t => {
  const {vars, send} = page(t)
  const {el, event} = send("keydown", {resize: "side"}, {key: "ArrowLeft"})
  assert.equal(event.defaultPrevented, true)
  assert.equal(el.attrs["aria-valuenow"], 376)
  send("keydown", {resize: "reader"}, {key: "ArrowDown"})
  assert.equal(send("keydown", {resize: "reader"}, {key: "ArrowLeft"}).event.defaultPrevented, false)
  assert.deepEqual(vars, {"--side-size": "376px", "--reader-size": "252px"})
})

test("the reader's text grows and shrinks in steps, and stops at the ends", t => {
  const {vars, send, saved} = page(t)
  send("click", {readerText: "1"})
  assert.deepEqual(saved(), {"reader-text": 1.15})
  for (let i = 0; i < 9; i++) send("click", {readerText: "1"})
  assert.equal(vars["--reader-text-size"], "2")
  for (let i = 0; i < 9; i++) send("click", {readerText: "-1"})
  assert.equal(vars["--reader-text-size"], "0.85")
})
