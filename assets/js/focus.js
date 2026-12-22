// Settings names the control to focus when its patch takes the focused one
// away ("focus", which LiveView dispatches once it has patched). Only a focus
// the patch dropped is given back, so a field the user has moved to keeps it,
// and only the keyboard's: after a click or a tap it is left to fall, as after
// the sidebar menu's actions. A focused key handle would show no ring then, and
// an Up or Down meant to scroll would reorder the keys.
export function bindFocus() {
  let keyboard = false
  window.addEventListener("pointerdown", () => (keyboard = false), {capture: true})
  window.addEventListener("keydown", () => (keyboard = true), {capture: true})
  // A screen reader may press a button with a click alone (detail 0).
  window.addEventListener("click", e => { if (e.detail === 0) keyboard = true }, {capture: true})
  window.addEventListener("phx:focus", e => {
    const active = document.activeElement
    if (keyboard && (!active || active === document.body)) document.getElementById(e.detail.id)?.focus()
  })
}
