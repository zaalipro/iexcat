import {test, afterEach} from "node:test"
import assert from "node:assert/strict"
import {
  targetIndex, clampOffset, shifts, slotTop, keyTarget, moved, announcement, KeyOrder,
} from "../../assets/js/key_order.js"

// Three 44 px bars 8 px apart, as getBoundingClientRect() reports them.
const bars = [{top: 100, height: 44}, {top: 152, height: 44}, {top: 204, height: 44}]
// The middle bar's status wrapped to a second line.
const tall = [{top: 100, height: 44}, {top: 152, height: 70}, {top: 230, height: 44}]

// Bar centres are 122, 174 and 226; the dragged 44 px bar's edges are 22 px
// either side of its centre `y`.
test("the target counts the bars whose centre the dragged bar's leading edge reached", () => {
  assert.equal(targetIndex(bars, 0, 122), 0)
  assert.equal(targetIndex(bars, 0, 151), 0)
  assert.equal(targetIndex(bars, 0, 152), 1)
  assert.equal(targetIndex(bars, 0, 203), 1)
  assert.equal(targetIndex(bars, 0, 204), 2)
  assert.equal(targetIndex(bars, 0, 900), 2)
  assert.equal(targetIndex(bars, 2, 197), 2)
  assert.equal(targetIndex(bars, 2, 196), 1)
  assert.equal(targetIndex(bars, 2, 145), 1)
  assert.equal(targetIndex(bars, 2, 144), 0)
  assert.equal(targetIndex(bars, 1, 174), 1)
  // The tall middle bar's centre is 187.
  assert.equal(targetIndex(tall, 0, 165), 1)
  assert.equal(targetIndex(tall, 0, 164), 0)
})

// The target for a pointer moved by `dy`, as move() computes it.
const drag = (rects, from, dy) => {
  const r = rects[from]
  return targetIndex(rects, from, r.top + r.height / 2 + clampOffset(rects, from, dy))
}

test("a bar dragged all the way reaches the first or last place", () => {
  assert.equal(drag(bars, 0, 500), 2)
  assert.equal(drag(bars, 1, 500), 2)
  assert.equal(drag(bars, 2, -500), 0)
  assert.equal(drag(bars, 1, -500), 0)
  // Two keys: the main key can go below its backup.
  assert.equal(drag(bars.slice(0, 2), 0, 500), 1)
  assert.equal(drag(bars.slice(0, 2), 1, -500), 0)
  // A tall bar over a short last bar, and up past a short first bar.
  assert.equal(drag(tall, 1, 500), 2)
  assert.equal(drag(tall, 1, -500), 0)
  // A short bar past a tall one.
  assert.equal(drag(tall, 0, 500), 2)
  assert.equal(drag(tall, 2, -500), 0)
  // Barely moved stays put.
  assert.equal(drag(bars, 1, 10), 1)
  assert.equal(drag(bars, 1, -10), 1)
})

test("a dragged bar stays between the first and last bars", () => {
  assert.equal(clampOffset(bars, 0, -40), 0)
  assert.equal(clampOffset(bars, 0, 60), 60)
  assert.equal(clampOffset(bars, 0, 500), 104)
  assert.equal(clampOffset(bars, 2, -500), -104)
  assert.equal(clampOffset(tall, 1, 500), 52)
})

test("the bars passed slide over by the dragged bar's height and the gap", () => {
  assert.deepEqual(shifts(bars, 0, 2), [0, -52, -52])
  assert.deepEqual(shifts(bars, 0, 1), [0, -52, 0])
  assert.deepEqual(shifts(bars, 2, 0), [52, 52, 0])
  assert.deepEqual(shifts(bars, 1, 1), [0, 0, 0])
  assert.deepEqual(shifts([bars[0]], 0, 0), [0])
})

test("the drop slot is where the dragged bar will land", () => {
  assert.equal(slotTop(bars, 0, 0), 100)
  assert.equal(slotTop(bars, 0, 2), 204)
  assert.equal(slotTop(bars, 2, 0), 100)
  assert.equal(slotTop(bars, 2, 1), 152)
  // Moving down past a taller bar lands below it, not at its old top.
  assert.equal(slotTop(tall, 0, 1), 178)
})

test("Up and Down move a key one place and stop at the ends", () => {
  assert.equal(keyTarget("ArrowUp", 1, 3), 0)
  assert.equal(keyTarget("ArrowDown", 1, 3), 2)
  assert.equal(keyTarget("ArrowUp", 0, 3), 0)
  assert.equal(keyTarget("ArrowDown", 2, 3), 2)
  assert.equal(keyTarget("Enter", 1, 3), null)
  assert.equal(keyTarget(" ", 1, 3), null)
  assert.equal(keyTarget("ArrowLeft", 1, 3), null)
})

test("a moved item takes its new place in the list", () => {
  assert.deepEqual(moved([0, 1, 2], 0, 2), [1, 2, 0])
  assert.deepEqual(moved([0, 1, 2], 2, 0), [2, 0, 1])
  assert.deepEqual(moved([0, 1, 2], 1, 1), [0, 1, 2])
  assert.deepEqual(moved(["a", "b"], 1, 0), ["b", "a"])
})

// pushEventTo resolves with Promise.allSettled results.
test("a move is announced by its new position, once the server has it", () => {
  const saved = [{status: "fulfilled", value: {reply: undefined, ref: 1}}]
  const lost = [{status: "rejected", reason: "timeout"}]

  assert.equal(announcement(saved, 0, 3), "Moved to position 1 of 3.")
  assert.equal(announcement(saved, 2, 3), "Moved to position 3 of 3.")
  assert.equal(announcement(lost, 1, 3), "Couldn't save the order; it's back as it was.")
  assert.equal(announcement([], 1, 3), "Couldn't save the order; it's back as it was.")
})

// The hook on a fake list. `send` gives an event to the list's listeners for
// its type; `on` is the selector the target is inside of.
function mount() {
  const listeners = []
  const el = {addEventListener: (type, fn) => listeners.push({type, fn})}
  const hook = {...KeyOrder, el}
  hook.mounted()

  return (type, on, props) => {
    const e = {
      prevented: false,
      stopped: false,
      target: {closest: selector => (selector === on ? {} : null)},
      preventDefault() { this.prevented = true },
      stopPropagation() { this.stopped = true },
      ...props,
    }
    for (const l of listeners) if (l.type === type) l.fn(e)
    return [e.prevented, e.stopped]
  }
}

const remove = "[phx-click=remove_key]"

// The first click removes its bar, and the next bar's Remove moves under the
// pointer. LiveView listens on window, so stopping the click here drops it.
test("the second click of a double click never removes a key", () => {
  const send = mount()
  assert.deepEqual(send("click", remove, {detail: 2}), [true, true])
  assert.deepEqual(send("click", remove, {detail: 3}), [true, true])
  assert.deepEqual(send("click", remove, {detail: 1}), [false, false])
  // Enter or Space on a button clicks with detail 0.
  assert.deepEqual(send("click", remove, {detail: 0}), [false, false])
  assert.deepEqual(send("click", "[data-grip]", {detail: 2}), [false, false])
})

// A fake key list for the hook's keyboard and drag paths. Moving a bar in
// this fake drops the focus off its grip, as it does in a browser, so the
// hook has to put it back itself.
let focused
const body = {}

afterEach(() => {
  delete globalThis.window
  delete globalThis.document
  delete globalThis.getComputedStyle
})

function mountList() {
  const listeners = []
  const byId = new Map()
  const live = {textContent: ""}
  const grips = {}
  const barsByName = {}
  let domOrder = []

  const el = {
    id: "keys",
    dataset: {provider: "acme"},
    style: {setProperty(name, value) { this[name] = value }},
    offsetHeight: 0,
    addEventListener: (type, fn) => listeners.push({type, fn}),
    querySelectorAll: selector => (selector === ":scope > li" ? [...domOrder] : []),
    getBoundingClientRect: () => ({top: 0}),
    insertBefore(bar, ref) {
      domOrder = domOrder.filter(b => b !== bar)
      domOrder.splice(ref ? domOrder.indexOf(ref) : domOrder.length, 0, bar)
      if (focused === bar.grip) focused = body
      return bar
    },
    append(...nodes) {
      for (const node of nodes) if (focused === node.grip) focused = body
      domOrder = [...domOrder.filter(b => !nodes.includes(b)), ...nodes]
    },
    contains: node => domOrder.some(b => b === node || b.grip === node),
  }

  const entries = ["a", "b", "c"].map((name, i) => {
    const bar = {
      name,
      dataset: {pos: String(i), key: `id-${name}`},
      style: {},
      offsetTop: i * 52,
      offsetHeight: 44,
      getBoundingClientRect: () => ({top: i * 52}),
    }
    const gripListeners = []
    const grip = {
      id: `grip-${name}`,
      focus() { focused = grip },
      setPointerCapture() {},
      addEventListener: (type, fn) => gripListeners.push({type, fn}),
      removeEventListener(type, fn) {
        const at = gripListeners.findIndex(l => l.type === type && l.fn === fn)
        if (at >= 0) gripListeners.splice(at, 1)
      },
      closest: selector =>
        selector === "[data-grip]" ? grip : selector === "li" ? bar : null,
    }
    bar.grip = grip
    grips[name] = grip
    barsByName[name] = bar
    byId.set(grip.id, grip)
    return {grip, gripListeners}
  })
  domOrder = ["a", "b", "c"].map(name => barsByName[name])
  byId.set("keys-live", live)

  focused = body
  globalThis.window = {addEventListener() {}, removeEventListener() {}}
  globalThis.document = {
    getElementById: id => byId.get(id) ?? null,
    get activeElement() { return focused },
    body,
  }
  globalThis.getComputedStyle = () => ({transform: ""})

  const pushes = []
  const resolvers = []
  const hook = {
    ...KeyOrder,
    el,
    pushEventTo: (target, event, payload) => {
      pushes.push([event, payload])
      return new Promise(resolve => resolvers.push(resolve))
    },
    js: () => ({ignoreAttributes() {}}),
  }
  hook.mounted()

  const send = (list, type, target, props) => {
    const e = {
      target,
      prevented: false,
      preventDefault() { this.prevented = true },
      stopPropagation() {},
      ...props,
    }
    for (const l of list) if (l.type === type) l.fn(e)
    return e
  }

  return {
    hook, el, live, pushes, grips, bars: barsByName,
    order: () => domOrder.map(b => b.name),
    key: (grip, props) => send(listeners, "keydown", grip, props),
    down: (grip, props) =>
      send(listeners, "pointerdown", grip, {button: 0, pointerId: 1, clientY: 10, ...props}),
    move: (grip, props) => {
      const entry = entries.find(en => en.grip === grip)
      return send(entry.gripListeners, "pointermove", grip, {pointerId: 1, clientY: 70, ...props})
    },
    up: grip => {
      const entry = entries.find(en => en.grip === grip)
      return send([...entry.gripListeners], "pointerup", grip, {pointerId: 1})
    },
    drop: name => { domOrder = domOrder.filter(b => b.name !== name) },
    reply: async results => {
      resolvers.shift()(results)
      await Promise.resolve()
      await Promise.resolve()
    },
  }
}

test("an arrow key moves the bar one place, keeps focus on its handle, and sends the key ids in their new order", () => {
  const {grips, order, pushes, key} = mountList()
  focused = grips.a

  key(grips.a, {key: "ArrowDown"})

  assert.deepEqual(order(), ["b", "a", "c"])
  assert.equal(focused, grips.a)
  assert.deepEqual(pushes, [
    ["reorder_keys", {provider: "acme", ids: ["id-b", "id-a", "id-c"]}],
  ])
})

test("an arrow key at either end of the list moves nothing and sends nothing", () => {
  const {grips, order, pushes, key} = mountList()

  key(grips.a, {key: "ArrowUp"})
  key(grips.c, {key: "ArrowDown"})

  assert.deepEqual(order(), ["a", "b", "c"])
  assert.deepEqual(pushes, [])
})

test("a second arrow key while the first waits for its reply is ignored", () => {
  const {grips, order, pushes, key} = mountList()
  focused = grips.a

  key(grips.a, {key: "ArrowDown"})
  key(grips.a, {key: "ArrowDown"})

  assert.deepEqual(order(), ["b", "a", "c"])
  assert.deepEqual(pushes, [
    ["reorder_keys", {provider: "acme", ids: ["id-b", "id-a", "id-c"]}],
  ])
})

test("when the connection is lost the bars go back to the rendered order and it is announced", async t => {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const {grips, order, live, key, reply} = mountList()
  focused = grips.a

  key(grips.a, {key: "ArrowDown"})
  assert.deepEqual(order(), ["b", "a", "c"])

  await reply([{status: "rejected", reason: "timeout"}])

  assert.deepEqual(order(), ["a", "b", "c"])
  t.mock.timers.tick(100)
  assert.equal(live.textContent, "Couldn't save the order; it's back as it was.")
})

test("dropping a dragged bar sends the key ids in their new order", t => {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const {grips, order, pushes, down, move, up} = mountList()

  down(grips.a, {clientY: 10})
  move(grips.a, {clientY: 70})
  up(grips.a)

  assert.deepEqual(order(), ["b", "a", "c"])
  assert.deepEqual(pushes, [
    ["reorder_keys", {provider: "acme", ids: ["id-b", "id-a", "id-c"]}],
  ])
  t.mock.timers.tick(250)
})

test("a key removed on another device mid-drag cancels the drag and sends nothing", t => {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const {hook, el, grips, pushes, down, move, drop} = mountList()

  down(grips.a, {clientY: 10})
  move(grips.a, {clientY: 70})
  // A check finishing also renders the list; the drag goes on.
  hook.updated()
  assert.ok(hook.drag)

  drop("c")
  hook.updated()

  assert.equal(hook.drag, null)
  assert.deepEqual(pushes, [])
  assert.equal(el.dataset.drag, undefined)
  t.mock.timers.tick(250)
})
