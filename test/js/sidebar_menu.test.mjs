import {test, beforeEach, afterEach} from "node:test"
import assert from "node:assert/strict"
import {SidebarMenu, placeMenu} from "../../assets/js/sidebar_menu.js"

const view = {width: 1280, height: 800}
const size = {width: 200, height: 160}

test("the menu opens right of and below the pointer when it fits", () => {
  assert.deepEqual(placeMenu({x: 100, y: 120}, size, view), {left: 100, top: 120})
})

test("near the far edges it flips to the other side of the pointer", () => {
  assert.deepEqual(placeMenu({x: 1200, y: 700}, size, view), {left: 1000, top: 540})
})

test("under an item it flips above the item, not over it", () => {
  // From a long press or the keyboard: below the item's bottom (y), or
  // ending at its top (above).
  assert.deepEqual(placeMenu({x: 40, y: 724, above: 676}, size, view), {left: 40, top: 516})
})

test("it never crosses the viewport's edges, even on a small screen", () => {
  assert.deepEqual(placeMenu({x: 2, y: 3}, size, view), {left: 8, top: 8})
  assert.deepEqual(placeMenu({x: 150, y: 100}, size, {width: 320, height: 180}), {left: 8, top: 8})
})

// The hook with the menu rendered by sidebar_menu/1, as plain objects.
let focused

function classes() {
  const set = new Set()
  return {add: name => set.add(name), remove: name => set.delete(name), contains: name => set.has(name)}
}

function menuItem(action, kind) {
  const item = {
    dataset: kind ? {action, kind} : {action},
    hidden: false,
    classList: classes(),
    label: {textContent: ""},
    focus() { focused = item },
    closest: selector => (selector === "[role=menuitem]" ? item : null),
  }
  return item
}

function mount() {
  const items = ["rename", "pin", "new_session", "delete"].map(action =>
    menuItem(action, action === "new_session" ? "project" : undefined))
  const hint = {textContent: "", hidden: true}
  const keyboard = {focus() { focused = keyboard }, blur() { focused = null }}
  const el = {
    style: {},
    offsetWidth: 200,
    offsetHeight: 160,
    classList: classes(),
    addEventListener() {},
    setAttribute(name, value) { this[name] = value },
    contains: node => items.includes(node) || node === keyboard,
    querySelectorAll: () => items,
    querySelector: selector =>
      ({"[data-hint]": hint, ".ctx-keyboard": keyboard})[selector] ??
      items.find(item => selector.includes(`"${item.dataset.action}"`)).label,
  }
  const pushes = []
  const replies = [] // pushEvent's callbacks, which LiveView runs once the page is patched
  const handlers = {}
  const hook = Object.assign(Object.create(SidebarMenu), {
    el,
    pushEvent: (event, payload, onReply) => {
      pushes.push([event, payload])
      replies.push(onReply)
    },
    handleEvent: (event, handler) => { handlers[event] = handler },
    js: () => ({addClass() {}, removeClass() {}}),
  })
  hook.mounted()
  const [rename, pin, newSession, del] = items
  return {hook, el, hint, keyboard, pushes, replies, handlers, rename, pin, newSession, del}
}

function item(menu, id, data = {}) {
  const entry = {
    dataset: {menu, id, pinned: "false", ...data},
    id: `${menu}-${id}`,
    isConnected: true,
    focus() { focused = this },
    getBoundingClientRect: () => ({left: 10, right: 250, top: 40, bottom: 72}),
    closest: selector =>
      selector === "[data-menu]" ? entry : {querySelectorAll: () => [], querySelector: () => null},
  }
  return entry
}

// The elements of the page by id. `body` is where focus falls when the
// focused element leaves the page.
let page
const body = {}

// The rail's (or the sheet's) `menu` items with its button for a new one.
// `open` puts the list's open item on the page, marked as the rail
// ([aria-current=true]) or the sheet (.now) marks it.
function list(menu, ids, addId) {
  const items = ids.map(id => item(menu, id))
  const add = {id: addId, focus() { focused = this }}
  let current
  const container = {
    querySelectorAll: selector => (selector === `button[data-menu="${menu}"]` ? items : []),
    querySelector: selector => {
      const parts = selector.split(", ")
      if (current && parts.includes(current.match)) return current.entry
      return parts.includes(`#${addId}`) ? add : null
    },
  }
  const open = (id, mark) => {
    const entry = items.find(one => one.dataset.id === id) ?? item(menu, id)
    page.set(entry.id, entry)
    current = {match: `button[data-menu="${menu}"]${mark}`, entry}
    return entry
  }
  for (const entry of items) entry.closest = () => container
  for (const element of [...items, add]) page.set(element.id, element)
  return {items, add, open}
}

// Chooses `action` in the item's menu (Delete twice), then plays the patch and
// the reply. `detail` is the click count: 0 from the keyboard.
function act(menu, target, action, {detail = 0, patch = () => {}} = {}) {
  menu.hook.open(target, {x: 20, y: 60})
  menu.hook.choose({target: menu[action], detail})
  if (action === "del") menu.hook.choose({target: menu[action], detail})
  patch()
  menu.replies.at(-1)()
}

// The patch of a Delete: the item leaves the page, and its focus with it.
const removed = target => () => {
  page.delete(target.id)
  focused = body
}

const key = name => ({key: name, preventDefault() {}, stopPropagation() {}})

beforeEach(() => {
  focused = null
  page = new Map()
  globalThis.window = Object.assign(new EventTarget(), {innerWidth: 1280, innerHeight: 800})
  globalThis.document = Object.defineProperties(new EventTarget(), {
    getElementById: {value: id => (id === "app" ? {} : page.get(id) ?? null)},
    activeElement: {get: () => focused},
    body: {value: body},
  })
})

afterEach(() => {
  delete globalThis.window
  delete globalThis.document
})

test("a project's Delete asks to be chosen again and says what goes with it", () => {
  const {hook, el, hint, pushes, del} = mount()
  hook.open(item("project", "7", {sessions: "3"}), {x: 20, y: 60})
  assert.ok(el.classList.contains("open"))
  assert.equal(el["aria-label"], "Project actions")

  hook.choose({target: del})
  assert.deepEqual(pushes, [])
  assert.equal(del.label.textContent, "Delete? Click again")
  assert.equal(hint.textContent, "Also deletes its 3 sessions, notes and memory")
  assert.equal(hint.hidden, false)
  assert.ok(el.classList.contains("open"))

  hook.choose({target: del})
  assert.deepEqual(pushes, [["delete_project", {id: "7"}]])
  assert.ok(!el.classList.contains("open"))
})

test("closing forgets a half-made delete, and a long press asks for a tap", () => {
  const {hook, hint, pushes, del} = mount()
  hook.open(item("session", "4"), {x: 20, y: 60}, true)
  hook.choose({target: del})
  assert.equal(del.label.textContent, "Delete? Tap again")
  assert.equal(hint.hidden, true)

  hook.close()
  hook.open(item("session", "4"), {x: 20, y: 60})
  assert.equal(del.label.textContent, "Delete")
  hook.choose({target: del})
  assert.deepEqual(pushes, [])
})

test("a session's menu offers Unpin when pinned, and no New session", () => {
  const {hook, pushes, pin, newSession} = mount()
  hook.open(item("session", "12", {pinned: "true"}), {x: 20, y: 60})
  assert.equal(pin.label.textContent, "Unpin")
  assert.equal(newSession.hidden, true)

  hook.choose({target: pin})
  assert.deepEqual(pushes, [["pin_session", {id: "12", pinned: false}]])
})

test("Rename and New session push for the item the menu is for", () => {
  const {hook, pushes, rename, newSession} = mount()
  hook.open(item("project", "3"), {x: 20, y: 60})
  assert.equal(newSession.hidden, false)
  hook.choose({target: newSession})
  hook.open(item("session", "9"), {x: 20, y: 60})
  hook.choose({target: rename})
  assert.deepEqual(pushes, [
    ["new_session", {project_id: "3"}],
    ["edit_name", {kind: "session", id: "9"}],
  ])
})

test("Rename from a long press keeps the keyboard up for the field to come", t => {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const {hook, keyboard, pushes, rename} = mount()
  const target = item("session", "5")

  hook.open(target, {x: 20, y: 60})
  hook.choose({target: rename})
  assert.equal(focused, target) // with a mouse, focus goes back to the item

  hook.open(target, {x: 20, y: 60}, true)
  hook.choose({target: rename})
  assert.equal(focused, keyboard)
  assert.deepEqual(pushes.at(-1), ["edit_name", {kind: "session", id: "5"}])
  // If no field takes the focus, the keyboard goes away again.
  t.mock.timers.tick(2000)
  assert.equal(focused, null)
})

test("scrolling the list under the item closes the menu; other scrolling doesn't", () => {
  const {hook, el} = mount()
  const target = item("session", "1")
  hook.open(target, {x: 20, y: 60})

  hook.scrolled({target: {contains: () => false}}) // the chat thread, say
  assert.ok(el.classList.contains("open"))
  hook.scrolled({target: {contains: node => node === target}}) // the rail's list
  assert.ok(!el.classList.contains("open"))
})

test("after a long press the lifted finger's click is dropped, but not a tap in the menu", () => {
  const {hook, del} = mount()
  let stopped = 0
  const click = target => ({target, preventDefault() {}, stopPropagation() { stopped++ }})
  hook.longPressed()

  hook.swallowClick(click(del))
  assert.equal(stopped, 0)
  hook.swallowClick(click(item("session", "1")))
  assert.equal(stopped, 1)
  hook.swallowClick(click(item("session", "1")))
  assert.equal(stopped, 1)
})

test("the arrow keys, Home and End move between the shown items; Escape gives focus back", () => {
  const {hook, el, rename, pin, del} = mount()
  const target = item("session", "1")
  hook.open(target, {x: 20, y: 60})
  assert.equal(focused, rename)

  hook.navigate(key("ArrowDown"))
  assert.equal(focused, pin)
  hook.navigate(key("ArrowDown"))
  assert.equal(focused, del) // New session is hidden for a session
  hook.navigate(key("ArrowDown"))
  assert.equal(focused, rename)
  hook.navigate(key("ArrowUp"))
  assert.equal(focused, del)
  hook.navigate(key("Home"))
  assert.equal(focused, rename)
  hook.navigate(key("End"))
  assert.equal(focused, del)

  hook.navigate(key("Escape"))
  assert.ok(!el.classList.contains("open"))
  assert.equal(focused, target)
})

// Enter on a menu button: the keydown the menu sees, and the click the browser
// then makes of it unless the keydown was cancelled.
function enter(hook, target, repeat = false) {
  let cancelled = false
  hook.navigate({...key("Enter"), repeat, preventDefault: () => { cancelled = true }})
  if (!cancelled) hook.choose({target, detail: 0})
}

test("a held Enter or Space doesn't give a Delete its second press", () => {
  const {hook, el, pushes, rename, pin, del} = mount()
  hook.open(item("session", "4"), {x: 20, y: 60})
  enter(hook, del)
  enter(hook, del, true)
  enter(hook, del, true)
  assert.deepEqual(pushes, [])
  assert.ok(el.classList.contains("open"))
  assert.equal(del.label.textContent, "Delete? Click again")

  // The browser clicks on Space's release, but its repeats are cancelled too.
  let cancelled = false
  hook.navigate({...key(" "), repeat: true, preventDefault: () => { cancelled = true }})
  assert.ok(cancelled)
  // A held arrow still moves.
  rename.focus()
  hook.navigate({...key("ArrowDown"), repeat: true})
  assert.equal(focused, pin)

  enter(hook, del) // pressed again
  assert.deepEqual(pushes, [["delete_session", {id: "4"}]])
})

test("the second click of a double click doesn't confirm a Delete", () => {
  const {hook, el, pushes, del} = mount()
  hook.open(item("session", "4"), {x: 20, y: 60})
  hook.choose({target: del, detail: 1})
  hook.choose({target: del, detail: 2})
  hook.choose({target: del, detail: 3})
  assert.deepEqual(pushes, [])
  assert.ok(el.classList.contains("open"))
  assert.equal(del.label.textContent, "Delete? Click again")

  hook.choose({target: del, detail: 1}) // a later click of its own
  assert.deepEqual(pushes, [["delete_session", {id: "4"}]])
})

test("after a Delete from the keyboard the focus goes to the item's neighbour", () => {
  const menu = mount()
  const {items: [, second, third]} = list("session", ["1", "2", "3"], "new-session")
  act(menu, second, "del", {patch: removed(second)})
  assert.equal(focused, third) // the one after it

  const {items: [first, last]} = list("session", ["4", "5"], "new-session")
  act(menu, last, "del", {patch: removed(last)})
  assert.equal(focused, first) // the one before, for the last one

  const {items: [only], add} = list("session", ["9"], "new-session")
  act(menu, only, "del", {patch: removed(only)})
  assert.equal(focused, add)
})

test("after a project's only session is deleted, the focus goes to the fresh one that opens", () => {
  const menu = mount()
  // In the rail, then in the sheet.
  for (const mark of ["[aria-current=true]", ".now"]) {
    const {items: [only], open} = list("session", ["9"], "new-session")
    let fresh
    act(menu, only, "del", {patch: () => { removed(only)(); fresh = open("10", mark) }})
    assert.equal(focused, fresh, mark)
  }

  // With a neighbour, that comes first, wherever the open one is.
  const {items: [, second, third], open} = list("session", ["1", "2", "3"], "new-session")
  open("1", "[aria-current=true]")
  act(menu, second, "del", {patch: removed(second)})
  assert.equal(focused, third)
})

test("a project without a neighbour hands the focus to New project", () => {
  const menu = mount()
  const {items: [only], add} = list("project", ["5"], "rail-new-project")
  act(menu, only, "del", {patch: removed(only)})
  assert.equal(focused, add)
})

test("after Pin or New session from the keyboard the focus returns to the item that moved", () => {
  const menu = mount()
  const {items: [, project]} = list("project", ["1", "2"], "rail-new-project")
  const moved = () => { focused = body }

  act(menu, project, "pin", {patch: moved})
  assert.equal(focused, project)
  act(menu, project, "newSession", {patch: moved})
  assert.equal(focused, project)
})

test("a focus that moved on stays, and so does a pointer's", () => {
  const menu = mount()
  const {items: [first, second]} = list("session", ["1", "2"], "new-session")
  const elsewhere = {}

  act(menu, first, "pin", {patch: () => { focused = elsewhere }})
  assert.equal(focused, elsewhere)

  // A button that holds the focus takes Space away from push-to-talk.
  act(menu, second, "del", {detail: 1, patch: removed(second)})
  assert.equal(focused, body)
})

test("after Enter or Escape in a rename field the focus goes to the renamed item", () => {
  const {hook, handlers} = mount()
  const field = {matches: selector => selector === "[data-rename]"}
  // Below 1024 px the rail's item can't take the focus; the sheet's can.
  const hidden = {id: "session-4", focus() {}}
  const shown = {id: "sheet-session-4", focus() { focused = this }}
  for (const element of [hidden, shown]) page.set(element.id, element)
  const renamed = () => handlers.focus_item({ids: ["session-4", "sheet-session-4"]})

  for (const name of ["Enter", "Escape"]) {
    focused = body
    hook.renameKey({key: name, target: field})
    renamed()
    assert.equal(focused, shown, name)
  }

  // Once only, and not for a field the pointer left.
  focused = body
  renamed()
  assert.equal(focused, body)
  hook.renameKey({key: "Enter", target: field})
  hook.pointerDown({target: {closest: () => null}, pointerType: "mouse"})
  renamed()
  assert.equal(focused, body)
  // Enter that only ends an input method's composition saves nothing.
  hook.renameKey({key: "Enter", isComposing: true, target: field})
  renamed()
  assert.equal(focused, body)
})

test("Shift+F10 and the Menu key open the focused item's menu, and other keys do not", () => {
  const {hook, el, rename} = mount()
  const target = item("session", "2")
  const press = props => {
    const e = {target, prevented: false, preventDefault() { this.prevented = true }, ...props}
    hook.menuKey(e)
    return e
  }

  press({key: "F10", shiftKey: true})
  assert.ok(el.classList.contains("open"))
  assert.equal(hook.target, target)
  assert.equal(focused, rename)
  hook.close()

  press({key: "ContextMenu"})
  assert.ok(el.classList.contains("open"))
  assert.equal(hook.target, target)
  assert.equal(focused, rename)
  hook.close()

  for (const props of [{key: "F10"}, {key: "Enter"}]) {
    const e = press(props)
    assert.ok(!el.classList.contains("open"))
    assert.equal(hook.target, null)
    assert.equal(e.prevented, false)
  }
})

test("a double click renames a rail item and does nothing to a sheet item", () => {
  const {hook, pushes} = mount()
  const rail = item("project", "7")
  rail.closest = selector =>
    (selector === "[data-menu]" || selector === ".rail [data-menu]") ? rail : null
  const sheet = item("project", "8")
  // The sheet's item matches [data-menu] but is not inside .rail.
  sheet.closest = selector => (selector === "[data-menu]" ? sheet : null)

  hook.doubleClick({target: sheet})
  assert.deepEqual(pushes, [])

  hook.doubleClick({target: rail})
  assert.deepEqual(pushes, [["edit_name", {kind: "project", id: "7"}]])
})

test("holding a touch opens the item's menu after the delay, unless the finger moves too far or lifts first", t => {
  t.mock.timers.enable({apis: ["setTimeout"]})
  const down = (hook, target) =>
    hook.pointerDown({pointerType: "touch", target, clientX: 20, clientY: 60})

  {
    const {hook, el, rename} = mount()
    const target = item("session", "1")
    down(hook, target)
    hook.pointerMove({clientX: 29, clientY: 60}) // 9 px of the 10 px allowed
    t.mock.timers.tick(499)
    assert.ok(!el.classList.contains("open"))
    t.mock.timers.tick(1)
    assert.ok(el.classList.contains("open"))
    assert.equal(hook.target, target)
    assert.equal(focused, rename)
  }

  {
    const {hook, el} = mount()
    const target = item("session", "2")
    down(hook, target)
    hook.pointerMove({clientX: 31, clientY: 60}) // 11 px, beyond the limit
    assert.equal(hook.press, null)
    t.mock.timers.tick(1000)
    assert.ok(!el.classList.contains("open"))
  }

  {
    const {hook, el} = mount()
    const target = item("session", "3")
    down(hook, target)
    hook.pointerUp()
    t.mock.timers.tick(1000)
    assert.ok(!el.classList.contains("open"))
  }
})
