export const defaults = {hold: "Space", toggle: "Alt+KeyV"}
const modifiers = {ctrlKey: "Ctrl", altKey: "Alt", shiftKey: "Shift", metaKey: "Meta"}
const hint = "Shortcuts work on the conversation screen when you’re not typing."

export function keyBinding(event) {
  const code = event.code
  if (!code || /^(Unidentified|Escape|Tab|CapsLock|Control|Alt|Shift|Meta|Fn)/.test(code)) return null
  const keys = Object.keys(modifiers).filter(key => event[key]).map(key => modifiers[key])
  return [...keys, code].join("+")
}

function describe(binding) {
  if (!binding) return "Off"
  return binding.split("+").map(key => key.replace(/^(Key|Digit)/, "")).join(" + ")
}

export function voiceAction(event, shortcuts) {
  const {target} = event
  if (event.repeat || event.defaultPrevented || event.isComposing || event.keyCode === 229 ||
      target.isContentEditable || target.closest?.("input, textarea, select, [role=textbox]")) return null
  if ([" ", "Enter"].includes(event.key) && target.closest?.("button, a, summary, [role=button]")) return null
  const binding = keyBinding(event)
  if (!binding) return null
  return binding === shortcuts.hold ? "hold" : binding === shortcuts.toggle ? "toggle" : null
}

export function bindShortcuts(voice, signal) {
  let held
  const release = () => {
    if (!held) return
    held = null
    voice.endHold()
  }
  window.addEventListener("keydown", event => {
    // The held key repeats: it must not scroll a list that has the focus.
    if (held && event.repeat && event.code === held.code) return event.preventDefault()
    if (!voice.currentSession || voice.el.dataset.settingsOpen === "true" || document.hidden ||
        // A sheet left open stays marked when the window grows to a laptop's width, where nothing covers the conversation.
        (voice.el.closest(".proj-open, .side-open") && !matchMedia("(min-width: 1024px)").matches) ||
        voice.el.querySelector("#device-panel:not([hidden])")) return
    const action = voiceAction(event, voice.settings?.shortcuts ?? defaults)
    if (!action) return
    event.preventDefault()
    if (action === "toggle") voice.toggleVoice()
    else if (!held && (!voice.mode || voice.mode === "ptt-reply")) {
      // In ptt-reply mode the key starts a new turn over the reply (Voice.rehold).
      held = {code: event.code, modifiers: Object.keys(modifiers).filter(key => event[key])}
      voice.begin("ptt")
    }
  }, {signal})
  window.addEventListener("keyup", event => {
    if (held && (event.code === held.code || held.modifiers.some(key => !event[key]) || event.key === "Meta")) release()
  }, {signal, capture: true})
  window.addEventListener("blur", release, {signal})
  document.addEventListener("visibilitychange", () => { if (document.hidden) release() }, {signal})
  window.addEventListener("pagehide", release, {signal})
}

export const VoiceShortcuts = {
  mounted() {
    const status = this.el.querySelector("#shortcut-status")
    const buttons = this.el.querySelectorAll("[data-record]")
    let recording = null
    const render = (message = hint, error = false) => {
      for (const button of buttons) {
        const action = button.dataset.record
        const active = recording === action
        button.textContent = active ? "Press keys…" : describe(this.el.dataset[action])
        button.setAttribute("aria-pressed", String(active))
        button.setAttribute("aria-label", `${action === "hold" ? "Push to talk" : "Toggle voice mode"}: ${button.textContent}`)
      }
      status.textContent = message
      status.toggleAttribute("data-error", error)
    }
    const cancel = () => { recording = null; render() }
    const save = async (action, binding) => {
      recording = null
      render("Saving…")
      try {
        const reply = action ? await this.pushEvent("save_shortcut", {action, binding})
          : await this.pushEvent("reset_shortcuts", {})
        if (reply.error === "duplicate") return render("That shortcut is already in use.", true)
        if (!reply.ok) throw new Error("Not saved")
        render("Saved on the server.")
      } catch {
        render("Could not save. Check your connection and try again.", true)
      }
    }
    this.el.onclick = event => {
      const button = event.target.closest("button")
      if (!button) return
      const {record, clear} = button.dataset
      if (record && record !== recording) {
        recording = record
        button.focus()
        render("Press a key or combination. Escape cancels.")
        return
      }
      if (clear) return save(clear, "")
      if (button.id === "shortcut-reset") return save()
      cancel()
    }
    this.el.onfocusout = () => { if (recording) cancel() }
    this.el.onkeydown = event => {
      if (!recording || event.key === "Tab") return
      event.preventDefault()
      event.stopPropagation()
      if (event.key === "Escape") return cancel()
      if (event.repeat || event.isComposing || event.keyCode === 229) return
      const binding = keyBinding(event)
      if (!binding) return
      if (this.el.dataset[recording === "hold" ? "toggle" : "hold"] === binding) {
        render("That shortcut is already in use. Press another combination or Escape.", true)
        return
      }
      save(recording, binding)
    }
    this.sync = () => render(status.textContent, status.hasAttribute("data-error"))
    render()
  },
  updated() { this.sync() },
}
