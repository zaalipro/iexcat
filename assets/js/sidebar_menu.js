// The context menu of the projects and sessions in the rail and the phone
// sheet (WorkspaceComponents.sidebar_menu/1). Items carry data-menu
// ("project" or "session"), data-id and data-pinned; projects also carry
// data-sessions. A right-click opens the menu at the pointer; Shift+F10 or
// the context-menu key, and a long press on a touch screen, open it under
// the item. It stays inside the viewport. Escape, Tab, a click or tap
// elsewhere, scrolling the item away, resizing or choosing an item closes it;
// the arrow keys, Home and End move between the items. Delete asks to be
// chosen again, by a second click of its own.
// The keyboard keeps its place: after an action that removes or moves the item,
// or Enter or Escape in a rename field, the focus returns to the rail or sheet.
// A double click on a rail item renames it in place, and the text of that
// field (data-rename) is selected when it takes focus.

const LONG_PRESS_MS = 500
const SLOP = 10 // px a finger may move during a long press
const EDGE = 8 // px kept free at the viewport's edges

const clamp = (value, min, max) => Math.max(min, Math.min(value, max))

// The menu's top-left corner for an anchor point: right of it and below,
// or left of it and above `above` (the point, or the item's top) where it
// would cross the viewport's far edges, and never past the edges.
export function placeMenu({x, y, above = y}, {width, height}, view) {
  const left = x + width > view.width - EDGE ? x - width : x
  const top = y + height > view.height - EDGE ? above - height : y
  return {
    left: clamp(left, EDGE, view.width - width - EDGE),
    top: clamp(top, EDGE, view.height - height - EDGE),
  }
}

// Where the keyboard goes when `item` is gone: the next one of its kind in the
// rail or the sheet, else the one before, else the list's open one, else that
// list's button for a new one. The siblings are read now, before the push; the
// returned function is for after the patch, since a Delete of a project's only
// session opens a fresh one.
function neighbour(item) {
  const kind = item.dataset.menu
  const list = item.closest(".rail, .proj-sheet")
  const all = [...list.querySelectorAll(`button[data-menu="${kind}"]`)]
  const at = all.indexOf(item)
  const sibling = (all[at + 1] || all[at - 1])?.id
  // The rail marks its open item with aria-current, the sheet with .now.
  const current = `button[data-menu="${kind}"][aria-current=true], button[data-menu="${kind}"].now`
  const add = kind === "session" ? "#new-session, #sheet-new-session" : "#rail-new-project, #sheet-new-project"
  return () => sibling ? document.getElementById(sibling) : list.querySelector(current) || list.querySelector(add)
}

// At the pointer, or under the item for a finger (`under`) and the keyboard
// (whose event has no point on the item).
function anchor(item, x, y, under = false) {
  const box = item.getBoundingClientRect()
  const onItem = x >= box.left && x <= box.right && y >= box.top && y <= box.bottom
  if (onItem && !under) return {x, y}
  return {x: onItem ? x : box.left + 12, y: box.bottom + 4, above: box.top - 4}
}

export const SidebarMenu = {
  mounted() {
    this.items = [...this.el.querySelectorAll("[role=menuitem]")]
    this.keyboard = this.el.querySelector(".ctx-keyboard")
    this.target = null
    this.events = new AbortController()
    const on = (target, type, listener, options = {}) =>
      target.addEventListener(type, listener, {...options, signal: this.events.signal})
    const capture = {capture: true}

    on(window, "contextmenu", e => this.contextMenu(e))
    on(window, "keydown", e => this.menuKey(e))
    on(window, "keydown", e => this.renameKey(e), capture)
    on(window, "dblclick", e => this.doubleClick(e))
    on(window, "pointerdown", e => this.pointerDown(e), capture)
    on(window, "pointermove", e => this.pointerMove(e), {...capture, passive: true})
    on(window, "pointerup", () => this.pointerUp(), capture)
    on(window, "pointercancel", () => this.cancelPress(), capture)
    on(window, "click", e => this.swallowClick(e), capture)
    on(window, "scroll", e => this.scrolled(e), {...capture, passive: true})
    on(window, "resize", () => this.close())
    on(window, "blur", () => this.close())
    on(document, "focusin", e => e.target.matches?.("[data-rename]") && e.target.select())
    on(this.el, "click", e => this.choose(e))
    on(this.el, "keydown", e => this.navigate(e))
    // A rename is over: `ids` are its item in the rail and in the sheet, and
    // the first that can take the focus gets it.
    this.handleEvent("focus_item", ({ids}) => {
      if (!this.leftByKey) return
      this.leftByKey = false
      for (const id of ids) {
        if (document.activeElement !== document.body) return
        document.getElementById(id)?.focus()
      }
    })
  },

  destroyed() {
    this.events.abort()
    this.cancelPress()
  },

  contextMenu(e) {
    if (this.el.contains(e.target)) return e.preventDefault()
    const item = e.target.closest?.("[data-menu]")
    if (!item) return
    e.preventDefault()
    // Android opens it itself on a long press: as with ours, no click follows.
    const touch = !!this.press || e.pointerType === "touch"
    if (touch) this.longPressed()
    if (this.target !== item) this.open(item, anchor(item, e.clientX, e.clientY, touch), touch)
  },

  // A scroll that moves the item away from its menu closes it; one elsewhere
  // (the menu itself, a streaming chat thread) doesn't.
  scrolled(e) {
    const scroller = e.target === document ? document.documentElement : e.target
    if (this.target && scroller.contains?.(this.target)) this.close()
  },

  menuKey(e) {
    if (e.key !== "ContextMenu" && !(e.shiftKey && e.key === "F10")) return
    const item = e.target.closest?.("[data-menu]")
    if (!item) return
    e.preventDefault()
    this.open(item, anchor(item, -1, -1))
  },

  // Enter or Escape in a rename field takes it off the page with the focus in
  // it, so "focus_item" gives that back. A field left by a click or a tap keeps
  // the focus where it went.
  renameKey(e) {
    if (e.isComposing || e.keyCode === 229 || (e.key !== "Enter" && e.key !== "Escape")) return
    if (e.target.matches?.("[data-rename]")) this.leftByKey = true
  },

  doubleClick(e) {
    const item = e.target.closest?.(".rail [data-menu]")
    if (!item) return
    this.close()
    this.push("edit_name", {kind: item.dataset.menu, id: item.dataset.id})
  },

  pointerDown(e) {
    this.leftByKey = false
    if (this.target && !this.el.contains(e.target)) this.close()
    this.cancelPress()
    const item = e.pointerType === "touch" && e.target.closest?.("[data-menu]")
    if (!item) return
    const {clientX: x, clientY: y} = e
    const timer = setTimeout(() => {
      this.longPressed()
      this.open(item, anchor(item, x, y, true), true)
    }, LONG_PRESS_MS)
    this.press = {x, y, timer}
  },

  pointerMove(e) {
    const press = this.press
    if (press && Math.hypot(e.clientX - press.x, e.clientY - press.y) > SLOP) this.cancelPress()
  },

  pointerUp() {
    this.cancelPress()
    if (this.swallow) setTimeout(() => (this.swallow = false), 350)
  },

  cancelPress() {
    clearTimeout(this.press?.timer)
    this.press = null
  },

  // The finger lifting after a long press may still click the item, which
  // would open it. That click never lands in the menu, which opens below.
  longPressed() {
    this.cancelPress()
    this.swallow = true
  },

  swallowClick(e) {
    if (!this.swallow || this.el.contains(e.target)) return
    this.swallow = false
    e.preventDefault()
    e.stopPropagation()
  },

  open(target, point, touch = false) {
    this.close()
    const kind = target.dataset.menu
    Object.assign(this, {target, point, touch, confirming: false})
    for (const item of this.items) {
      item.hidden = !!item.dataset.kind && item.dataset.kind !== kind
      item.classList.remove("confirm")
    }
    this.label("pin", target.dataset.pinned === "true" ? "Unpin" : "Pin")
    this.label("delete", "Delete")
    this.hint("")
    this.el.setAttribute("aria-label", kind === "project" ? "Project actions" : "Session actions")
    this.place()
    this.el.classList.add("open")
    this.js().addClass(target, "menu-target")
    this.visible()[0]?.focus({preventScroll: true})
  },

  close() {
    const target = this.target
    if (!target) return
    const hadFocus = this.el.contains(document.activeElement)
    this.target = null
    this.confirming = false
    this.el.classList.remove("open")
    if (!target.isConnected) return
    this.js().removeClass(target, "menu-target")
    if (hadFocus) target.focus({preventScroll: true})
  },

  choose(e) {
    const item = e.target.closest("[role=menuitem]")
    const target = this.target
    if (!item || !target) return
    const {menu: kind, id, pinned} = target.dataset
    const action = item.dataset.action
    if (action === "delete" && !this.confirming) return this.confirm(item)
    // The second click of a double click isn't the "click again" asked for.
    if (action === "delete" && e.detail > 1) return
    this.close()

    if (action === "rename") {
      if (this.touch) this.holdKeyboard()
      this.push("edit_name", {kind, id})
    }
    if (action === "pin") this.act(`pin_${kind}`, {id, pinned: pinned !== "true"}, target, e)
    if (action === "delete") this.act(`delete_${kind}`, {id}, target, e)
    if (action === "new_session") {
      // As the sheet's own New session row: the new conversation comes forward.
      this.js().removeClass(document.getElementById("app"), "proj-open side-open")
      this.act("new_session", {project_id: id}, target, e)
    }
  },

  // iOS raises the keyboard only for a focus made during the tap itself, not
  // once the name field arrives from the server: a stand-in holds the focus,
  // and with it the keyboard, until the field takes it (phx-mounted).
  holdKeyboard() {
    const keyboard = this.keyboard
    keyboard.focus({preventScroll: true})
    setTimeout(() => document.activeElement === keyboard && keyboard.blur(), 2000)
  },

  confirm(item) {
    this.confirming = true
    item.classList.add("confirm")
    this.label("delete", this.touch ? "Delete? Tap again" : "Delete? Click again")
    if (this.target.dataset.menu === "project") {
      const n = Number(this.target.dataset.sessions) || 0
      const sessions = n === 0 ? "" : n === 1 ? "its session, " : `its ${n} sessions, `
      this.hint(`Also deletes ${sessions}notes and memory`)
    }
    this.place()
    item.focus({preventScroll: true})
  },

  navigate(e) {
    if (!this.target) return
    // A held Enter or Space clicks again with each repeat, which would answer
    // a Delete's "click again" without a second press.
    if (e.repeat && (e.key === "Enter" || e.key === " ")) return e.preventDefault()
    const items = this.visible()
    const at = items.indexOf(document.activeElement)
    const last = items.length - 1
    const next = {
      ArrowDown: at < 0 || at === last ? 0 : at + 1,
      ArrowUp: at <= 0 ? last : at - 1,
      Home: 0,
      End: last,
    }[e.key]

    if (next !== undefined) items[next].focus({preventScroll: true})
    else if (e.key === "Escape" || e.key === "Tab") this.close()
    else return
    // Escape closes only the menu, not the phone sheet under it.
    e.preventDefault()
    e.stopPropagation()
  },

  place() {
    const {style} = this.el
    style.left = style.top = "0px"
    const size = {width: this.el.offsetWidth, height: this.el.offsetHeight}
    const view = {width: window.innerWidth, height: window.innerHeight}
    const {left, top} = placeMenu(this.point, size, view)
    style.left = `${left}px`
    style.top = `${top}px`
    style.transformOrigin = `${this.point.x - left}px ${this.point.y - top}px`
  },

  visible() {
    return this.items.filter(item => !item.hidden)
  },

  label(action, text) {
    this.el.querySelector(`[data-action="${action}"] [data-label]`).textContent = text
  },

  hint(text) {
    const hint = this.el.querySelector("[data-hint]")
    hint.textContent = text
    hint.hidden = !text
  },

  push(event, payload) {
    this.pushEvent(event, payload, () => {})
  },

  // Pushes an action that can drop the focus: Delete takes `item` off the page,
  // and Pin and New session can move it. The reply comes once the page is
  // patched, and the keyboard's focus then goes back to the item, or to its
  // neighbour. A click's focus (`detail`) is left to fall: on a button it would
  // take Space from push-to-talk.
  act(event, payload, item, {detail}) {
    if (detail) return this.push(event, payload)
    const next = neighbour(item)
    this.pushEvent(event, payload, () => {
      if (document.activeElement !== document.body) return
      ;(document.getElementById(item.id) || next())?.focus()
    })
  },
}
