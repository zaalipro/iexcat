// Sizes this browser remembers: the two side panels, Activity's reader and the
// reader's text. Each is a CSS variable on <html>, such as --rail-size, which
// LiveView never patches. app.css has the defaults and the limits.
//
// A panel's handle has data-resize with the panel's id: drag it, use the arrow
// keys, or double-click it for the default size.

const KEY = "iexcat:sizes"
const STEP = 16
const TEXT = [0.85, 1, 1.15, 1.3, 1.5, 1.75, 2]
// Which way a panel's edge moves to make it larger: 1 is right or down.
const GROWS = {rail: 1, side: -1, reader: -1}

export function bindSizes(storage = () => localStorage) {
  const root = document.documentElement
  const sizes = read(storage)
  let drag = null

  const apply = name => {
    const value = sizes[name]
    if (value === undefined) root.style.removeProperty(`--${name}-size`)
    else root.style.setProperty(`--${name}-size`, name === "reader-text" ? String(value) : `${value}px`)
  }
  const save = () => {
    // Storage can be off or full: the sizes then last until the page is closed.
    try { storage().setItem(KEY, JSON.stringify(sizes)) } catch { /* see above */ }
  }
  const measure = name => {
    const box = document.getElementById(name).getBoundingClientRect()
    return Math.round(name === "reader" ? box.height : box.width)
  }
  const position = event => drag.name === "reader" ? event.clientY : event.clientX
  // What the panel got is kept, not what was asked for: app.css limits it.
  const settle = (name, handle) => {
    sizes[name] = measure(name)
    apply(name)
    handle.setAttribute("aria-valuenow", sizes[name])
    save()
  }

  // The panels slide open and shut. They must not slide to the remembered size on every load.
  root.classList.add("resizing")
  Object.keys(sizes).forEach(apply)
  requestAnimationFrame(() => requestAnimationFrame(() => { if (!drag) root.classList.remove("resizing") }))

  document.addEventListener("pointerdown", event => {
    const handle = event.target.closest("[data-resize]")
    if (!handle || event.button !== 0) return
    const name = handle.dataset.resize
    drag = {name, handle, size: measure(name), moved: false}
    drag.from = position(event)
    handle.setPointerCapture(event.pointerId)
    root.classList.add("resizing")
  })
  document.addEventListener("pointermove", event => {
    if (!drag) return
    const by = position(event) - drag.from
    if (by === 0 && !drag.moved) return
    drag.moved = true
    sizes[drag.name] = Math.max(1, Math.round(drag.size + GROWS[drag.name] * by))
    apply(drag.name)
  })
  const drop = () => {
    if (!drag) return
    if (drag.moved) settle(drag.name, drag.handle)
    drag = null
    root.classList.remove("resizing")
  }
  document.addEventListener("pointerup", drop)
  document.addEventListener("pointercancel", drop)

  document.addEventListener("dblclick", event => {
    const name = event.target.closest("[data-resize]")?.dataset.resize
    if (!name) return
    delete sizes[name]
    apply(name)
    save()
  })
  document.addEventListener("focusin", event => {
    const handle = event.target.closest("[data-resize]")
    handle?.setAttribute("aria-valuenow", measure(handle.dataset.resize))
  })
  document.addEventListener("keydown", event => {
    const handle = event.target.closest?.("[data-resize]")
    if (!handle) return
    const name = handle.dataset.resize
    const keys = name === "reader" ? ["ArrowUp", "ArrowDown"] : ["ArrowLeft", "ArrowRight"]
    const way = keys.indexOf(event.key)
    if (way < 0) return
    event.preventDefault()
    sizes[name] = measure(name) + GROWS[name] * (way ? STEP : -STEP)
    root.classList.add("resizing")
    apply(name)
    settle(name, handle)
    root.classList.remove("resizing")
  })

  document.addEventListener("click", event => {
    const by = Number(event.target.closest("[data-reader-text]")?.dataset.readerText)
    if (!by) return
    const next = TEXT[TEXT.indexOf(sizes["reader-text"] ?? 1) + by]
    if (!next) return
    sizes["reader-text"] = next
    apply("reader-text")
    save()
  })
}

// Only what this file could have saved.
function read(storage) {
  let saved
  try { saved = JSON.parse(storage().getItem(KEY)) } catch { /* no storage, or not ours */ }
  const sizes = {}
  for (const name of Object.keys(GROWS)) if (Number.isFinite(saved?.[name]) && saved[name] > 0) sizes[name] = saved[name]
  if (TEXT.includes(saved?.["reader-text"])) sizes["reader-text"] = saved["reader-text"]
  return sizes
}
