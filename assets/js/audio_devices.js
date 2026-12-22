const MIC = {echoCancellation: true, noiseSuppression: true, autoGainControl: true, channelCount: 1}
const OUTPUT_HINT = "Choose the speaker in your system sound settings."

export function openMicrophone(device) {
  const audio = device ? {...MIC, deviceId: {exact: device}} : MIC
  return navigator.mediaDevices.getUserMedia({audio})
}

function contextCanRoute() { return typeof window.AudioContext?.prototype.setSinkId === "function" }
function elementCanRoute() { return typeof window.HTMLMediaElement?.prototype.setSinkId === "function" }

export function conversationOutput(ctx) {
  if (contextCanRoute()) {
    return {destination: ctx.destination, route: id => ctx.setSinkId(id), close() {}}
  }
  if (elementCanRoute()) {
    const destination = ctx.createMediaStreamDestination()
    const audio = new Audio()
    audio.srcObject = destination.stream
    const ready = audio.play()
    ready.catch(() => {})
    return {
      destination,
      async route(id) { await audio.setSinkId(id); await ready },
      close() {
        audio.pause()
        audio.srcObject = null
        destination.stream.getTracks().forEach(track => track.stop())
      },
    }
  }
  return {destination: ctx.destination, route: async () => {}, close() {}}
}

// The microphone and speaker part of the menu; also opens and closes the menu.
export const AudioDevices = {
  mounted() {
    const panel = document.getElementById("device-panel")
    const toggle = document.getElementById("device-toggle")
    const mic = this.el.querySelector("#microphone-device")
    const out = this.el.querySelector("#speaker-device")
    const allowMic = this.el.querySelector("#allow-devices")
    const allowOut = this.el.querySelector("#allow-speaker")
    const status = this.el.querySelector("#device-status")
    const media = navigator.mediaDevices
    const canRoute = contextCanRoute() || elementCanRoute()
    let revision = 0
    let enabled = !!media?.enumerateDevices
    let authorizedOutput

    const close = (focus = false) => {
      panel.hidden = true
      toggle.setAttribute("aria-expanded", "false")
      if (focus) toggle.focus()
    }
    const apply = async (kind, value) => {
      const select = kind === "microphone" ? mic : out
      select.disabled = true
      status.textContent = "Saving…"
      try {
        const reply = await this.pushEvent("save_device", {kind, value})
        if (!reply.ok) throw new Error("Not saved")
        await refresh()
      } catch {
        select.value = this.el.dataset[kind]
        status.textContent = "Could not save this device. Check your connection and try again."
      } finally {
        select.disabled = false
      }
    }
    const options = (select, devices, preferred, kind) => {
      const available = devices.filter(device => device.deviceId && device.deviceId !== "default")
      select.replaceChildren(new Option("System default", ""), ...available.map((device, i) =>
        new Option(device.label || `${kind} ${i + 1}`, device.deviceId)))
      const missing = !!preferred && !available.some(device => device.deviceId === preferred)
      if (missing) select.add(new Option(`Saved ${kind.toLowerCase()} unavailable`, preferred))
      select.value = preferred
      return missing
    }
    const refresh = async () => {
      if (!enabled || panel.hidden) return
      const request = ++revision
      try {
        const devices = await media.enumerateDevices()
        if (request !== revision) return
        const inputs = devices.filter(device => device.kind === "audioinput")
        const outputs = devices.filter(device => device.kind === "audiooutput")
        if (authorizedOutput && !outputs.some(device => device.deviceId === authorizedOutput.deviceId)) {
          outputs.push(authorizedOutput)
        }
        const missingMic = options(mic, inputs, this.el.dataset.microphone, "Microphone")
        const missingOut = canRoute && options(out, outputs, this.el.dataset.speaker, "Speaker")
        allowMic.hidden = !media.getUserMedia || inputs.some(device => device.label)
        allowOut.hidden = !canRoute || !media.selectAudioOutput
        const unavailable = [missingMic && "microphone", missingOut && "speaker"].filter(Boolean)
        status.textContent = !canRoute ? OUTPUT_HINT
          : unavailable.length ? `Saved ${unavailable.join(" and ")} unavailable. Reconnect or choose another device.`
          : ""
      } catch {
        if (request === revision) status.textContent = "Could not list audio devices. Check this site's permissions."
      }
    }

    mic.disabled = !enabled
    out.disabled = !enabled || !canRoute
    toggle.onclick = () => {
      if (!panel.hidden) return close()
      panel.hidden = false
      toggle.setAttribute("aria-expanded", "true")
      this.pushEvent("open_menu", {}, () => {})
      if (!enabled) status.textContent = "Audio devices are unavailable here. Open the app over HTTPS or localhost."
      refresh()
    }
    mic.onchange = () => apply("microphone", mic.value)
    out.onchange = () => apply("speaker", out.value)
    allowMic.onclick = async () => {
      allowMic.disabled = true
      try {
        const stream = await openMicrophone("")
        try { await refresh() }
        finally { stream.getTracks().forEach(track => track.stop()) }
      } catch {
        status.textContent = "Allow microphone access in your browser, then try again."
      } finally { allowMic.disabled = false }
    }
    allowOut.onclick = async () => {
      try {
        authorizedOutput = await media.selectAudioOutput()
        if (!enabled) return
        await apply("speaker", authorizedOutput.deviceId)
      } catch (error) {
        if (error.name !== "NotAllowedError") status.textContent = OUTPUT_HINT
      }
    }
    const outside = event => {
      if (!panel.hidden && !panel.contains(event.target) && !toggle.contains(event.target)) close()
    }
    const escape = event => {
      if (event.key === "Escape" && !panel.hidden) close(panel.contains(document.activeElement))
    }
    const deviceChange = () => { authorizedOutput = null; refresh() }
    document.addEventListener("click", outside)
    document.addEventListener("keydown", escape)
    media?.addEventListener("devicechange", deviceChange)
    this.el.addEventListener("audio-devices-refresh", refresh)
    this.refresh = refresh
    this.cleanup = () => {
      enabled = false
      revision++
      document.removeEventListener("click", outside)
      document.removeEventListener("keydown", escape)
      media?.removeEventListener("devicechange", deviceChange)
      this.el.removeEventListener("audio-devices-refresh", refresh)
    }
  },
  updated() { this.refresh() },
  destroyed() { this.cleanup() },
}
