// phx-hook="Voice" on <main id="talk" data-token data-session-id data-settings>.
//
// The first orb tap creates the one AudioContext, opens the mic once
// (getUserMedia), starts Silero VAD (self-hosted under /vad/) on the same
// stream and joins "voice:<session>". The capture worklet turns the mic into
// 20 ms frames of 16 kHz PCM16; a 300 ms ring of them is kept as pre-roll.
// A turn starts once the VAD has heard 250 ms of speech: the pre-roll and the
// frames since the speech began are sent, then frames stream until it ends.
//
// The LiveView renders the state line, captions and toasts; this hook only
// overrides the state line's text (Muted, playful lines) through data-say,
// and writes errors and hints into #voice-note.

import {Socket} from "phoenix"
// Only the real-time VAD: the package index also pulls in the full ONNX runtime.
import {MicVAD} from "@ricky0123/vad-web/dist/real-time-vad"
import {createPlayer} from "./player"

const THRESHOLD = {low: 0.8, normal: 0.6, high: 0.4}
const PRE_ROLL = 15
const PLAYFUL = ["let him cook…", "hold up, wait…", "deep thinking…", "cooking in the dark…"]
const ECHO_HINT = "Headphones work best. Speakers can make me hear myself."
const ECHO_KEY = "iexcat:echo-hint"
const MIC = {echoCancellation: true, noiseSuppression: true, autoGainControl: true, channelCount: 1}

function vadOptions({sensitivity, wait_ms}) {
  const positive = THRESHOLD[sensitivity] ?? THRESHOLD.normal
  return {
    positiveSpeechThreshold: positive,
    negativeSpeechThreshold: positive - 0.15,
    redemptionMs: wait_ms ?? 800,
    preSpeechPadMs: 300,
    minSpeechMs: 250,
  }
}

function rms(pcm) {
  let sum = 0
  for (const v of pcm) sum += v * v
  return Math.sqrt(sum / pcm.length) / 32768
}

export const Voice = {
  mounted() {
    this.settings = JSON.parse(this.el.dataset.settings || "{}")
    this.state = "idle"
    this.muted = false
    this.micLevel = 0
    this.ring = []
    this.pending = null
    this.streaming = false
    this.ignored = false

    this.onClick = e => {
      if (e.target.closest("#orb")) this.tap()
      else if (e.target.closest("#mute")) this.toggleMute()
      else if (e.target.closest("#pause")) this.pause()
    }
    this.onKey = e => {
      if (e.target.id === "orb" && (e.key === "Enter" || e.key === " ")) {
        e.preventDefault()
        this.tap()
      }
    }
    this.onVisible = () => {
      if (!document.hidden && this.ctx && this.ctx.state !== "running") this.ctx.resume()
    }
    this.el.addEventListener("click", this.onClick)
    this.el.addEventListener("keydown", this.onKey)
    document.addEventListener("visibilitychange", this.onVisible)
  },

  updated() {
    this.settings = JSON.parse(this.el.dataset.settings || "{}")
    if (this.vad) this.vad.setOptions(vadOptions(this.settings))
    if (this.channel && this.el.dataset.sessionId !== this.sessionId) this.leave()
    this.label()
  },

  destroyed() {
    this.el.removeEventListener("click", this.onClick)
    this.el.removeEventListener("keydown", this.onKey)
    document.removeEventListener("visibilitychange", this.onVisible)
    clearInterval(this.playTimer)
    clearTimeout(this.playTimer)
    this.shutdown()
  },

  // Releases the mic, audio and socket; the next tap starts from scratch.
  shutdown() {
    cancelAnimationFrame(this.raf)
    if (this.vad) this.vad.destroy().catch(() => {})
    if (this.stream) this.stream.getTracks().forEach(t => t.stop())
    if (this.socket) this.socket.disconnect()
    if (this.ctx) this.ctx.close().catch(() => {})
    this.vad = this.stream = this.socket = this.channel = this.ctx = null
    this.state = "idle"
  },

  // Orb: idle -> start, speaking -> interrupt, otherwise -> pause.
  tap() {
    if (!this.el.dataset.sessionId) return
    if (!this.ctx) return this.begin()
    // iOS leaves the context "interrupted" after a call or backgrounding and
    // may only resume it inside a user gesture.
    if (this.ctx.state !== "running") this.ctx.resume()
    if (!this.channel) return this.join(true)

    if (this.state === "idle") this.channel.push("start")
    else if (this.state === "speaking") this.interrupt()
    else this.pause()
  },

  // Runs inside the first tap, so the AudioContext may start.
  begin() {
    this.ctx = new AudioContext()
    this.ctx.resume()
    this.player = createPlayer(this.ctx)
    this.player.onSentencePlayed((turn, idx) => {
      if (this.channel) this.channel.push("played", {turn, idx})
    })
    // Read on every (re)connect: the token expires after a day, and the
    // LiveView renders a fresh one whenever it remounts.
    this.socket = new Socket("/socket", {params: () => ({token: this.el.dataset.token})})
    this.socket.connect()
    this.join(true)
    this.tick()
    const ctx = this.ctx
    this.startMic(ctx).catch(error => {
      if (this.ctx !== ctx) return
      console.error(`Microphone failed: ${error.name}: ${error.message}\n${error.stack}`)
      this.shutdown()
      this.note(
        error.name === "NotFoundError"
          ? "Connect a microphone, then tap the orb again."
          : "Allow the microphone for this site, then tap the orb again."
      )
    })
  },

  // The VAD model loads first, so it is ready before the mic gives audio.
  // `ctx` tells whether the hook was shut down (destroyed, or the session
  // left the page) while a step was pending: then the mic is released.
  async startMic(ctx) {
    const stale = () => this.ctx !== ctx
    const vad = await MicVAD.new({
      model: "v5",
      baseAssetPath: "/vad/",
      onnxWASMBasePath: "/vad/",
      audioContext: this.ctx,
      startOnLoad: false,
      getStream: async () => {
        const stream = await navigator.mediaDevices.getUserMedia({audio: MIC})
        if (stale()) {
          stream.getTracks().forEach(t => t.stop())
          throw new Error("The voice client was closed")
        }
        return (this.stream = stream)
      },
      pauseStream: async () => {},
      resumeStream: async stream => stream,
      onSpeechStart: () => this.speechStart(),
      onSpeechRealStart: () => this.speechConfirmed(),
      onSpeechEnd: () => this.speechEnd(),
      onVADMisfire: () => {
        this.pending = null
        this.ignored = false
      },
      ...vadOptions(this.settings),
    })
    if (stale()) return
    this.vad = vad
    await vad.start()

    await ctx.audioWorklet.addModule("/assets/js/capture_worklet.js")
    if (stale()) return
    const capture = new AudioWorkletNode(this.ctx, "capture")
    capture.port.onmessage = ({data}) => this.frame(data)
    this.ctx.createMediaStreamSource(this.stream).connect(capture)
    capture.connect(this.ctx.destination)

    this.echoHint()
    this.syncMic()
  },

  join(start) {
    this.sessionId = this.el.dataset.sessionId
    const channel = this.socket.channel(`voice:${this.sessionId}`)
    channel.on("state", ({state}) => this.setState(state))
    channel.on("audio", buffer => this.audio(buffer))
    channel.on("sentence_done", ({turn, idx}) => this.player.done(turn, idx))
    channel.on("error", ({text}) => this.note(text, 10000))
    channel.on("taken_over", () => {
      this.leave()
      this.note("Opened on another device")
    })
    // Runs again on every rejoin: take the server's state and turn. The
    // server goes idle when the connection drops, so a client that was live
    // starts it again.
    channel.join()
      .receive("ok", ({state, turn}) => {
        const resume = start || this.state !== "idle"
        this.streaming = false
        this.pending = null
        this.player.stop(turn + 1)
        this.setState(state)
        if (resume && state === "idle") channel.push("start")
        start = false
      })
      .receive("error", () => this.note("This session is gone. Pick another one."))
    this.channel = channel
  },

  leave() {
    if (this.channel) this.channel.leave()
    this.channel = null
    this.setState("idle")
  },

  pause() {
    if (!this.channel) return
    this.player.stop()
    this.channel.push("pause")
  },

  interrupt() {
    this.player.stop()
    this.channel.push("interrupt")
  },

  toggleMute() {
    this.muted = !this.muted
    const button = document.getElementById("mute")
    if (button) {
      this.js().setAttribute(button, "aria-pressed", String(this.muted))
      this.js().setAttribute(button, "aria-label", this.muted ? "Unmute microphone" : "Mute microphone")
    }
    this.syncMic()
    this.label()
  },

  setState(state) {
    const previous = this.state
    this.state = state
    // The server only goes back to listening once every sentence was played,
    // or after dropping the reply; either way, audio still on its way is stale.
    if ((state === "idle" || state === "listening") && this.player) this.player.stop()
    this.playful(previous, state)
    this.syncMic()
    if (previous === "speaking" && state === "listening" && this.ignored) this.restartVad()
  },

  // Speech ignored while the assistant spoke can run past its last word. The
  // VAD reports a speech start once per segment, so end that segment: if the
  // user keeps talking, a new one opens (with its pre-roll) and becomes a turn.
  restartVad() {
    this.ignored = false
    const vad = this.vad
    if (!vad || !vad.listening) return
    vad.pause().then(() => {
      if (this.vad === vad) this.syncMic()
    })
  },

  // Frames flow, and the VAD runs, only in a live, unmuted session.
  live() {
    return !!this.channel && this.channel.canPush() && !this.muted && this.state !== "idle"
  },

  syncMic() {
    if (!this.vad || !this.stream) return
    if (this.live()) {
      if (!this.vad.listening) this.vad.start()
    } else if (this.vad.listening) {
      this.vad.pause()
      this.speechEnd()
      this.ring = []
    }
  },

  frame(buffer) {
    const pcm = new Int16Array(buffer)
    this.micLevel = Math.min(1, rms(pcm) * 5)
    if (!this.live()) return
    if (this.streaming) this.channel.push("audio", buffer)
    else if (this.pending) this.pending.push(buffer)
    else {
      this.ring.push(buffer)
      if (this.ring.length > PRE_ROLL) this.ring.shift()
    }
  },

  speechStart() {
    if (this.live() && !this.streaming) this.pending = this.ring.splice(0)
  },

  // 250 ms of speech: a real turn. While the assistant speaks it interrupts
  // only when interrupt by voice is on; otherwise the speech is ignored.
  speechConfirmed() {
    if (!this.pending || !this.live()) return
    if (this.state === "speaking") {
      if (!this.settings.interrupt_by_voice) {
        this.pending = null
        this.ignored = true
        return
      }
      this.interrupt()
    }
    this.channel.push("turn_start")
    for (const buffer of this.pending) this.channel.push("audio", buffer)
    this.pending = null
    this.streaming = true
  },

  speechEnd() {
    if (this.streaming && this.channel) this.channel.push("turn_end")
    this.streaming = false
    this.pending = null
    this.ignored = false
  },

  // <<turn::32, idx::16, rate::32, pcm16le::binary>>
  audio(buffer) {
    const head = new DataView(buffer, 0, 10)
    const pcm = new Int16Array(buffer, 10, (buffer.byteLength - 10) >> 1)
    this.player.enqueue(head.getUint32(0), head.getUint16(4), head.getUint32(6), pcm)
  },

  tick() {
    const orb = document.getElementById("orb")
    let level = 0
    if (this.state === "speaking") level = this.player.level()
    else if (this.state === "listening" && !this.muted) level = this.micLevel
    if (orb && orb.orb) orb.orb.setLevel(level)
    this.raf = requestAnimationFrame(() => this.tick())
  },

  playful(previous, state) {
    clearInterval(this.playTimer)
    clearTimeout(this.playTimer)
    this.playLine = null
    if (this.settings.playful && state === "thinking") {
      let i = 0
      this.playLine = PLAYFUL[0]
      this.playTimer = setInterval(() => {
        this.playLine = PLAYFUL[++i % PLAYFUL.length]
        this.label()
      }, 1800)
    } else if (this.settings.playful && previous === "thinking" && state === "speaking") {
      this.playLine = "done bestie"
      this.playTimer = setTimeout(() => {
        this.playLine = null
        this.label()
      }, 900)
    }
    this.label()
  },

  // data-say replaces the state line's text (see app.css); it survives patches.
  label() {
    const line = document.getElementById("state-line")
    if (!line) return
    const text = this.muted && this.ctx ? "Muted" : this.playLine
    if (text) this.js().setAttribute(line, "data-say", text)
    else this.js().removeAttribute(line, "data-say")
  },

  note(text, ms) {
    const el = document.getElementById("voice-note")
    if (!el) return
    clearTimeout(this.noteTimer)
    el.textContent = text || ""
    if (ms) this.noteTimer = setTimeout(() => { el.textContent = "" }, ms)
  },

  // Once per device, on a laptop-width layout without a headset. The mic's
  // label is the headset check: enumerateDevices() can block WebKit's main
  // thread for many seconds.
  echoHint() {
    if (localStorage.getItem(ECHO_KEY) || !matchMedia("(min-width: 1024px)").matches) return
    localStorage.setItem(ECHO_KEY, "1")
    const mic = this.stream.getAudioTracks()[0]
    if (mic && /head(set|phone)|earphone|airpods|buds/i.test(mic.label)) return
    this.note(ECHO_HINT, 8000)
  },
}
