// Reorders a provider's saved keys in Settings: drag a bar by its handle, or
// press Up or Down on the handle. The server renders the bars and owns the
// order. On a drop the hook moves the bar into place right away and sends the
// new order; each bar's id follows its key, so the server's patch finds the
// bars already in place. If the server refuses (the list changed meanwhile),
// the bars go back to the order it rendered (their data-pos). The hook also
// keeps a double click from removing more than one key.

const DRAG_PX = 4

// Rects are {top, height} in one coordinate space, in list order.

// The index the dragged bar takes when its centre is at `y`. It has passed a
// bar once its leading edge (its bottom going down, its top going up) reaches
// that bar's centre, so a drag to the clamp always reaches the end.
export function targetIndex(rects, from, y) {
  const half = rects[from].height / 2
  let to = 0
  rects.forEach((r, i) => {
    const centre = r.top + r.height / 2
    if (i < from ? y - half > centre : i > from && y + half >= centre) to++
  })
  return to
}

// Keeps the dragged bar between the top of the first bar and the bottom of the last.
export function clampOffset(rects, from, dy) {
  const first = rects[0]
  const last = rects[rects.length - 1]
  const bar = rects[from]
  const min = first.top - bar.top
  const max = last.top + last.height - (bar.top + bar.height)
  return Math.min(max, Math.max(min, dy))
}

const gap = rects => (rects.length > 1 ? rects[1].top - rects[0].top - rects[0].height : 0)

// How far each bar slides to open a slot at `to`.
export function shifts(rects, from, to) {
  const step = rects[from].height + gap(rects)
  return rects.map((_, i) => {
    if (from < to && i > from && i <= to) return -step
    if (to < from && i >= to && i < from) return step
    return 0
  })
}

// The top of the slot the dragged bar drops into.
export function slotTop(rects, from, to) {
  return to > from ? rects[to].top + rects[to].height - rects[from].height : rects[to].top
}

// The new index for an arrow key on a handle, or null for any other key.
export function keyTarget(key, from, count) {
  if (key === "ArrowUp") return Math.max(0, from - 1)
  if (key === "ArrowDown") return Math.min(count - 1, from + 1)
  return null
}

export function moved(list, from, to) {
  const copy = [...list]
  copy.splice(to, 0, ...copy.splice(from, 1))
  return copy
}

export const announcement = (to, count) => `Moved to position ${to + 1} of ${count}.`

// What a move comes to once the server answers. `results` is pushEventTo's
// (Promise.allSettled of {reply, ref}); a lost connection is rejected.
export function replyAnnouncement(results, to, count) {
  const r = results?.[0]
  if (r?.status !== "fulfilled") return "Couldn't save the order; it's back as it was."
  return r.value?.reply?.ok
    ? announcement(to, count)
    : "Your keys changed; here is the current order."
}

const REMOVE = "[phx-click=remove_key]"

const positions = bars => bars.map(bar => Number(bar.dataset.pos))

export const KeyOrder = {
  mounted() {
    // Only the pointer that started the drag (not a second finger) moves or drops it.
    const own = fn => e => { if (e.pointerId === this.drag?.pointerId) fn(e) }
    this.onMove = own(e => this.move(e))
    this.onUp = own(() => this.up())
    this.onCancel = own(() => this.cancel())
    this.onEscape = e => {
      if (e.key !== "Escape") return
      // Escape also closes the phone sheets; here it only drops the drag.
      e.preventDefault()
      e.stopPropagation()
      this.cancel()
    }
    this.el.addEventListener("pointerdown", e => this.down(e))
    this.el.addEventListener("keydown", e => this.key(e))
    // The second click of a double click: the first one removed its bar, and
    // the next bar's Remove is now under the pointer. LiveView listens on
    // window, so a click stopped here never reaches it. Keyboard clicks have
    // detail 0.
    this.el.addEventListener("click", e => {
      if (e.detail > 1 && e.target.closest(REMOVE)) {
        e.preventDefault()
        e.stopPropagation()
      }
    }, true)
  },

  updated() {
    // Another device changed the list mid-drag; the positions no longer hold.
    if (this.drag && this.el.dataset.version !== this.drag.version) this.cancel()
  },

  destroyed() { this.release() },

  bars() { return Array.from(this.el.querySelectorAll(":scope > li")) },

  // Bar tops relative to the list, so scrolling the panel mid-drag is harmless.
  listTop() { return this.el.getBoundingClientRect().top },

  down(e) {
    const grip = e.target.closest("[data-grip]")
    if (!grip || e.button !== 0 || this.pending || this.drag) return
    e.preventDefault()
    const bars = this.bars()
    const bar = grip.closest("li")
    const from = bars.indexOf(bar)
    const top = this.listTop()
    grip.setPointerCapture(e.pointerId)
    this.drag = {
      grip, bar, bars, from, to: from, lifted: false, pointerId: e.pointerId,
      start: e.clientY - top,
      // Layout positions (the list is their offsetParent), so bars still
      // settling from the last drop don't skew them.
      rects: bars.map(b => ({top: b.offsetTop, height: b.offsetHeight})),
      version: this.el.dataset.version,
    }
    grip.addEventListener("pointermove", this.onMove)
    grip.addEventListener("pointerup", this.onUp)
    grip.addEventListener("pointercancel", this.onCancel)
    grip.addEventListener("lostpointercapture", this.onCancel)
    window.addEventListener("keydown", this.onEscape, true)
  },

  move(e) {
    const d = this.drag
    const dy = e.clientY - this.listTop() - d.start
    if (!d.lifted) {
      if (Math.abs(dy) < DRAG_PX) return
      this.lift()
    }
    const offset = clampOffset(d.rects, d.from, dy)
    d.bar.style.transform = `translateY(${offset}px)`
    const r = d.rects[d.from]
    const to = targetIndex(d.rects, d.from, r.top + r.height / 2 + offset)
    if (to !== d.to) {
      d.to = to
      this.open()
    }
  },

  lift() {
    const d = this.drag
    d.lifted = true
    // A key check finishing mid-drag patches the list; keep the drag's styles.
    for (const el of [this.el, ...d.bars]) this.js().ignoreAttributes(el, ["style", "data-drag"])
    d.bar.dataset.drag = "lift"
    this.open()
    // The slot appears where the bar was, then follows the target.
    void getComputedStyle(this.el, "::before").transform
    this.el.dataset.drag = "on"
  },

  // Slides the bars between the dragged bar's place and its target aside,
  // and moves the drop slot there.
  open() {
    const {bars, bar, rects, from, to} = this.drag
    shifts(rects, from, to).forEach((px, i) => {
      if (bars[i] !== bar) bars[i].style.transform = px ? `translateY(${px}px)` : ""
    })
    this.el.style.setProperty("--slot-y", `${slotTop(rects, from, to)}px`)
    this.el.style.setProperty("--slot-h", `${rects[from].height}px`)
  },

  up() {
    const d = this.drag
    this.release()
    if (!d?.lifted) return
    if (d.to === d.from) return this.settle(d)
    const order = moved(positions(d.bars), d.from, d.to)
    this.settle(d, () => this.place(d.bar, d.to))
    this.push(order, d.version, d.to)
  },

  cancel() {
    const d = this.drag
    this.release()
    if (d?.lifted) this.settle(d)
  },

  release() {
    const d = this.drag
    if (!d) return
    this.drag = null
    d.grip.removeEventListener("pointermove", this.onMove)
    d.grip.removeEventListener("pointerup", this.onUp)
    d.grip.removeEventListener("pointercancel", this.onCancel)
    d.grip.removeEventListener("lostpointercapture", this.onCancel)
    window.removeEventListener("keydown", this.onEscape, true)
  },

  // Lands the dragged bar (in its new place, after `mutate`) and puts it down.
  settle(d, mutate) {
    // Stays above the bars it passes until it lands (the slide is 0.2 s).
    d.bar.style.zIndex = "2"
    setTimeout(() => { d.bar.style.zIndex = "" }, 250)
    this.flip(mutate, () => {
      delete d.bar.dataset.drag
      delete this.el.dataset.drag
    })
  },

  key(e) {
    const grip = e.target.closest("[data-grip]")
    if (!grip || this.drag || e.altKey || e.ctrlKey || e.metaKey || e.shiftKey) return
    const bars = this.bars()
    const bar = grip.closest("li")
    const from = bars.indexOf(bar)
    const to = keyTarget(e.key, from, bars.length)
    if (to === null) return
    e.preventDefault()
    if (to === from || this.pending) return
    const order = moved(positions(bars), from, to)
    this.flip(() => this.place(bar, to))
    // Moving the bar took the focus off its handle.
    grip.focus()
    this.push(order, this.el.dataset.version, to, grip.id)
  },

  place(bar, to) {
    const others = this.bars().filter(b => b !== bar)
    this.el.insertBefore(bar, others[to] ?? null)
  },

  // Moves bars from where they are on screen to where `mutate` puts them,
  // without a jump (FLIP). With reduced motion the CSS has no transitions.
  flip(mutate, after) {
    const bars = this.bars()
    const before = bars.map(b => b.getBoundingClientRect().top)
    for (const b of bars) {
      b.style.transition = "none"
      b.style.transform = ""
    }
    mutate?.()
    bars.forEach((b, i) => {
      const dy = before[i] - b.getBoundingClientRect().top
      if (Math.abs(dy) >= 1) b.style.transform = `translateY(${dy}px)`
    })
    void this.el.offsetHeight
    for (const b of bars) {
      b.style.transition = ""
      b.style.transform = ""
    }
    after?.()
  },

  push(order, version, to, focusId) {
    this.pending = true
    this.pushEventTo(this.el, "reorder_keys", {provider: this.el.dataset.provider, order, version})
      .then(results => {
        this.pending = false
        // The server's patch has landed by now: refused, it rendered the old
        // (or another device's) order, which data-pos holds.
        this.restore()
        this.say(replyAnnouncement(results, to, order.length))
        const active = document.activeElement
        if (focusId && (active === document.body || this.el.contains(active))) {
          document.getElementById(focusId)?.focus()
        }
      })
  },

  restore() {
    const bars = this.bars()
    const sorted = [...bars].sort((a, b) => a.dataset.pos - b.dataset.pos)
    if (sorted.some((b, i) => b !== bars[i])) this.flip(() => this.el.append(...sorted))
  },

  // Through the list's aria-live region, which LiveView leaves alone.
  say(text) {
    const live = document.getElementById(`${this.el.id}-live`)
    if (!live) return
    clearTimeout(this.sayTimer)
    live.textContent = ""
    this.sayTimer = setTimeout(() => { live.textContent = text }, 100)
  },
}
