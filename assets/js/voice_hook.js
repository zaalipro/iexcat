import {Socket} from "phoenix"
import {MicVAD} from "@ricky0123/vad-web/dist/real-time-vad"
import {createPlayer} from "./player"
import {conversationOutput, openMicrophone} from "./audio_devices"
import {bindShortcuts} from "./shortcuts"
import {attaching} from "./attach"

const THRESHOLD = {low: 0.8, normal: 0.6, high: 0.4}
const PRE_ROLL = 15
const PLAYFUL = ["let him cook…", "hold up, wait…", "deep thinking…", "cooking in the dark…"]
const ECHO_HINT = "Headphones work best. Speakers can make me hear myself."
const UNMUTE_FOR_PTT = "Unmute the microphone to use push-to-talk."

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
    this.currentSession = this.el.dataset.sessionId
    this.muted = false
    this.micLevel = 0
    this.clearSpeech()

    this.events = new AbortController()
    const {signal} = this.events
    bindShortcuts(this, signal)
    // On the document: Activity, with its list of searches, is in the right pane, outside #talk.
    document.addEventListener("click", e => {
      // A pointer-focused button would eat Space, the push-to-talk key: Play would start
      // continuous recording on keyup, and a search's button would be clicked again.
      if (e.detail > 0) e.target.closest("#orb, #pause, #mute, .icon-btn, .rail button, .tabs button, #chat-send, #device-toggle, #attach, #attachments button, #search-bar, #search-progress button, #p-transcript button")?.blur()
      if (e.target.closest("#orb")) this.tap()
      else if (e.target.closest("#mute")) this.toggleMute()
      else if (e.target.closest("#pause")) this.toggleVoice()
      // Only the first click of a double click: once it removed its search, the next one may be under the pointer.
      else if (e.detail > 1) return
      else if (e.target.closest("[data-cancel]")) this.searchAction("cancel_search", e.target.closest("li").dataset.id)
      else if (e.target.closest("[data-read]")) this.searchAction("read_search", e.target.closest("li").dataset.id)
      else if (e.target.closest("[data-replay]")) this.replay(e.target.closest("[data-replay]"))
    }, {signal})
    this.el.addEventListener("submit", e => {
      if (e.target.id !== "chat-form") return
      e.preventDefault()
      this.sendText(e.target)
    }, {signal})
    this.el.addEventListener("keydown", e => {
      if (e.isComposing || e.keyCode === 229) return
      if (e.target.id === "chat-input" && e.key === "Enter" && !e.shiftKey) {
        e.preventDefault()
        if (!e.repeat) e.target.form.requestSubmit()
      }
      if (e.target.id === "orb" && (e.key === "Enter" || e.key === " ")) {
        e.preventDefault()
        if (!e.repeat) this.tap()
      }
    }, {signal})
    navigator.mediaDevices?.addEventListener("devicechange", () => {
      if (this.audio && this.settings.speaker) this.routeSpeaker(this.audio, true)
    }, {signal})
    document.addEventListener("visibilitychange", () => {
      if (!document.hidden && this.audio) this.audio.ctx.resume().catch(() => {})
    }, {signal})
  },

  updated() {
    const previous = this.settings
    this.settings = JSON.parse(this.el.dataset.settings || "{}")
    this.capture?.vad?.setOptions(vadOptions(this.settings))
    if (this.el.dataset.sessionId !== this.currentSession) {
      this.leave()
      this.currentSession = this.el.dataset.sessionId
      const form = this.el.querySelector("#chat-form")
      if (form) {
        form.reset()
        form.querySelector("#chat-send").disabled = false
      }
      this.note("")
    } else {
      if (this.settings.speaker !== previous.speaker) this.deviceChanged("speaker")
      if (this.settings.microphone !== previous.microphone) this.deviceChanged("microphone")
    }
    this.label()
    this.syncControls()
  },

  destroyed() {
    this.events.abort()
    this.leave()
    this.socket?.disconnect()
    clearTimeout(this.noteTimer)
  },

  connect() {
    if (!this.socket) {
      this.socket = new Socket("/socket", {params: () => ({token: this.el.dataset.token})})
      this.socket.connect()
    }
    if (!this.channel) this.join()
  },

  sendText(form) {
    const input = form.querySelector("textarea")
    const button = form.querySelector("#chat-send")
    const text = input.value.trim()
    // Files need no words. They are saved already, and the server adds them to the message.
    if ((!text && !this.el.querySelector("#attachments [data-file]")) || button.disabled) return
    if (attaching() || this.el.querySelector("#attachments [data-uploading]")) return this.note("Wait until your files are uploaded.", 6000)
    // A message stops an answer that plays with the microphone closed. The server's idle then closes the speaker.
    if (this.mode && this.mode !== "ptt-reply" && (this.mode !== "continuous" || !this.started)) {
      return this.note("Finish starting voice mode or push-to-talk before sending.", 6000)
    }
    this.note("")
    this.connect()
    const channel = this.channel
    button.disabled = true
    const finish = error => {
      if (this.channel !== channel) return
      button.disabled = false
      if (error) this.note(error, 10000)
      else if (input.value.trim() === text) input.value = ""
    }
    channel.push("text", {text, audio_response: this.mode === "continuous" && this.started === true})
      .receive("ok", () => finish())
      .receive("error", ({reason}) => finish(reason || "Could not send this message."))
      .receive("timeout", () => finish("No confirmation. Check Activity before resending."))
  },

  // A search on the main screen or in Activity: "read_search" reads it out now, "cancel_search" removes it.
  searchAction(event, id) {
    // Before "start" the server takes voice as off: it would answer in text, which ends voice mode here.
    if (event === "read_search" && this.mode && !this.started) {
      return this.note("Finish starting voice mode before reading a result.", 6000)
    }
    this.request(event, id)
  },

  // Like typing, it joins the channel first, which takes the session over from another tab.
  request(event, id, onError = () => {}) {
    this.connect()
    const channel = this.channel
    const failed = text => {
      if (this.channel !== channel) return
      onError()
      this.note(text, 6000)
    }
    channel.push(event, {id: Number(id)})
      .receive("error", ({reason}) => failed(reason))
      .receive("timeout", () => failed("No confirmation. Try again."))
  },

  // The reader's play button says a saved answer again, and stops it. With voice off only the
  // speaker is opened, as it stays for the reply after a push-to-talk: the "idle" at the end closes it.
  async replay(button) {
    if (button.getAttribute("aria-pressed") === "true") return this.interrupt()
    if (this.mode && !this.started) return this.note("Finish starting voice mode before playing an answer.", 6000)
    const id = button.dataset.replay
    if (this.mode === "continuous") return this.request("replay", id)
    if (!this.currentSession || this.stopping) return
    const opened = !this.mode
    const audio = opened ? this.openAudio("ptt-reply") : this.audio
    if (!audio) return
    await audio.route
    if (this.audio !== audio || this.mode !== "ptt-reply") return
    this.started = true
    // Until its "thinking" arrives, an idle is of an earlier reply: see setState().
    this.replayPushed = true
    this.request("replay", id, () => {
      this.replayPushed = false
      if (this.audio === audio && (opened || this.state === "idle")) this.closeAudio()
    })
  },

  tap() {
    if (this.state === "speaking" && this.audio && this.started) {
      this.audio.ctx.resume().catch(() => {})
      return this.interrupt()
    }
    this.toggleVoice()
  },

  toggleVoice() {
    if (this.mode || this.state === "chatting") this.pause()
    else this.begin("continuous")
  },

  begin(mode) {
    if (mode === "ptt" && this.mode === "ptt-reply") return this.rehold()
    if (!this.currentSession || this.mode || this.stopping || this.state === "chatting") return
    if (mode === "ptt" && this.muted) {
      this.note(UNMUTE_FOR_PTT, 6000)
      return
    }
    const audio = this.openAudio(mode)
    if (audio) this.startMic(audio)
  },

  // The speaker of a conversation in `mode`. Call it from a click or key, or the browser keeps it silent.
  openAudio(mode) {
    this.note("")
    try {
      const ctx = new AudioContext()
      const output = conversationOutput(ctx)
      const player = createPlayer(ctx, output.destination)
      const audio = this.audio = {ctx, output, player}
      player.onSentencePlayed((turn, idx) => {
        if (this.audio === audio && this.channel?.canPush()) this.channel.push("played", {turn, idx})
      })
      this.mode = mode
      this.started = false
      this.connect()
      ctx.resume().catch(() => {})
      this.routeSpeaker(audio)
      this.tick()
      this.syncControls()
      this.label()
      return audio
    } catch {
      this.pause()
      this.note("Audio is unavailable in this browser.", 8000)
    }
  },

  routeSpeaker(audio, checkDevice = false) {
    const wanted = this.settings.speaker
    audio.route = (audio.route || Promise.resolve()).then(async () => {
      if (this.audio !== audio || wanted !== this.settings.speaker) return
      if (!checkDevice && audio.sink === wanted) return
      try {
        await audio.output.route(wanted)
        audio.sink = wanted
        this.startIfReady()
      } catch {
        if (this.audio !== audio || wanted !== this.settings.speaker) return
        this.pause()
        this.note("Could not use that speaker. Reconnect it or pick another output in the menu.", 10000)
      }
    })
  },

  async startMic(audio) {
    const capture = this.capture = {device: this.settings.microphone}
    const current = () => this.capture === capture && this.audio === audio
    const readStream = async () => {
      if (!current()) throw new Error("Capture ended")
      const stream = await openMicrophone(capture.device)
      if (!current()) {
        stream.getTracks().forEach(track => track.stop())
        throw new Error("Capture ended")
      }
      capture.stream = stream
      for (const track of stream.getAudioTracks()) {
        track.enabled = this.canRecord()
        track.addEventListener("ended", () => {
          if (!current()) return
          this.pause()
          this.note("Microphone disconnected. Reconnect it or choose another input.", 10000)
        }, {once: true})
      }
      return stream
    }
    let vad
    try {
      await audio.ctx.audioWorklet.addModule("/assets/js/capture_worklet.js")
      if (!current()) return
      if (this.mode === "continuous") {
        vad = await MicVAD.new({
          model: "v5",
          baseAssetPath: "/vad/",
          onnxWASMBasePath: "/vad/",
          audioContext: audio.ctx,
          startOnLoad: false,
          getStream: readStream,
          pauseStream: async () => {},
          resumeStream: async stream => stream,
          onSpeechStart: () => { if (current()) this.speechStart() },
          onSpeechRealStart: () => { if (current()) this.speechConfirmed() },
          onSpeechEnd: () => { if (current()) this.speechEnd() },
          onVADMisfire: () => { if (current()) { this.pending = null; this.ignored = false } },
          ...vadOptions(this.settings),
        })
        if (!current()) return
        await vad.start()
      } else {
        await readStream()
      }
      if (!current()) return
      capture.node = new AudioWorkletNode(audio.ctx, "capture")
      capture.node.port.onmessage = ({data}) => { if (current()) this.frame(data) }
      capture.source = audio.ctx.createMediaStreamSource(capture.stream)
      capture.source.connect(capture.node)
      capture.node.connect(audio.ctx.destination)
      capture.vad = vad
      capture.ready = true
      if (this.mode === "continuous") this.echoHint(capture.stream)
      this.el.querySelector("#audio-devices")?.dispatchEvent(new Event("audio-devices-refresh"))
      this.startIfReady()
      this.syncMic()
    } catch (error) {
      if (!current()) return
      this.pause()
      this.note(
        ["NotFoundError", "OverconstrainedError"].includes(error.name)
          ? "Microphone unavailable. Reconnect it or choose another input in the menu."
          : error.name === "NotAllowedError"
            ? "Allow microphone access for this site, then try again."
            : "Could not start the microphone. Check your device and try again.",
        10000
      )
    } finally {
      if (vad && !current() && capture.vad !== vad) this.destroyVad(vad)
    }
  },

  destroyVad(vad) {
    // MicVAD's destroy requires a completed start; release the model if startup ended earlier.
    vad.destroy().catch(() => vad.model.release()).catch(() => {})
  },

  releaseMic() {
    const capture = this.capture
    this.capture = null
    if (!capture) return
    capture.stream?.getTracks().forEach(track => track.stop())
    capture.source?.disconnect()
    if (capture.node) {
      capture.node.port.onmessage = null
      capture.node.disconnect()
    }
    if (capture.vad) this.destroyVad(capture.vad)
    this.micLevel = 0
    this.clearSpeech()
  },

  deviceChanged(kind) {
    const {audio} = this
    if (!audio) return
    if (kind === "speaker") return this.routeSpeaker(audio)
    if (this.mode === "ptt") return this.pause()
    if (this.mode !== "continuous") return
    this.speechEnd()
    this.releaseMic()
    this.startMic(audio)
  },

  startIfReady() {
    if (this.started || !this.capture?.ready || this.audio?.sink !== this.settings.speaker || !this.channel?.canPush()) return
    this.started = true
    // Until its "listening" arrives, an idle doesn't end a rehold: see setState().
    this.reholdPushed = this.reholding
    this.reholding = false
    this.channel.push(this.mode === "ptt" ? "ptt_start" : "start")
    this.syncMic()
    this.label()
  },

  // The hold key during a push-to-talk reply, or an answer read out after it:
  // a new turn on the open audio. Only ptt_start is sent, once the mic is
  // ready, and the server then stops the reply without going idle (an
  // interrupt would go idle, which closes the audio). Until then the reply
  // goes on, so a rehold that ends sooner (key released, mic failure, mute,
  // voice toggle) pushes "pause" instead: see pause() and endHold().
  rehold() {
    if (this.muted) {
      this.note(UNMUTE_FOR_PTT, 6000)
      return
    }
    this.audio.player.stop()
    this.mode = "ptt"
    this.started = false
    this.reholding = true
    this.startMic(this.audio)
    this.syncControls()
    this.label()
  },

  endHold() {
    if (this.mode !== "ptt") return
    this.releaseMic()
    if (this.started && this.channel?.canPush()) {
      this.mode = "ptt-reply"
      this.channel.push("turn_end")
    } else if (this.reholding) {
      this.pause()
    } else {
      this.closeAudio()
    }
  },

  join() {
    const channel = this.channel = this.socket.channel(`voice:${this.currentSession}`)
    const active = () => this.channel === channel
    channel.on("state", ({state}) => { if (active()) this.setState(state) })
    channel.on("audio", buffer => { if (active()) this.playAudio(buffer) })
    channel.on("sentence_done", ({turn, idx}) => { if (active()) this.audio?.player.done(turn, idx) })
    channel.on("error", ({text}) => { if (active()) this.note(text, 10000) })
    channel.on("taken_over", () => {
      if (!active()) return
      this.leave()
      this.note("Opened on another device")
    })
    channel.onError(() => {
      if (!active()) return
      this.stopping = false
      this.started = false
      this.clearSpeech()
      this.audio?.player.stop()
      if (this.mode !== "continuous") this.closeAudio()
      this.syncMic()
    })
    channel.join()
      .receive("ok", ({state, turn}) => {
        if (!active()) return
        this.audio?.player.stop(turn + 1)
        this.setState(state, true)
        this.startIfReady()
      })
      .receive("error", () => {
        if (!active()) return
        if (!this.mode) return
        this.closeAudio()
        this.note("This session is gone. Pick another one.")
      })
  },

  leave() {
    const channel = this.channel
    this.channel = null
    channel?.leave()
    this.stopping = false
    // No "listening" or "thinking" can come any more, so this idle ends a rehold or a replay too.
    this.reholdPushed = false
    this.replayPushed = false
    this.setState("idle")
    // Voice that was still starting.
    if (this.mode) this.closeAudio()
  },

  closeAudio() {
    const audio = this.audio
    this.mode = null
    this.started = false
    this.reholding = false
    this.reholdPushed = false
    this.replayPushed = false
    this.audio = null
    this.releaseMic()
    cancelAnimationFrame(this.raf)
    if (audio) {
      audio.player.stop()
      audio.output.close()
      audio.ctx.close().catch(() => {})
    }
    this.syncControls()
    this.label()
  },

  pause() {
    const shouldStop = this.started || this.reholding || this.state === "chatting"
    this.closeAudio()
    if (shouldStop && this.channel?.canPush()) {
      this.stopping = true
      this.channel.push("pause")
    }
  },

  interrupt() {
    this.audio?.player.stop()
    this.channel?.push("interrupt")
  },

  toggleMute() {
    this.muted = !this.muted
    if (this.muted && this.mode === "ptt") this.pause()
    if (this.muted) this.speechEnd()
    this.syncMic()
    this.syncControls()
    this.label()
  },

  setState(state, joining = false) {
    const previous = this.state
    this.state = state
    if (state === "idle") {
      this.stopping = false
      // A rehold's ptt_start can cross the idle that ended the reply. The
      // server takes it from idle and answers "listening", so the hold goes on.
      if (!joining && this.started && !this.reholdPushed && !this.replayPushed) this.closeAudio()
    } else if (state === "chatting" && this.mode && !this.started) {
      this.closeAudio()
    }
    if (state === "listening" || state === "chatting") this.reholdPushed = false
    if (state === "thinking") this.replayPushed = false
    if (state === "idle" || state === "listening") this.audio?.player.stop()
    this.playful(previous, state)
    this.syncMic()
    this.syncControls()
    if (previous === "speaking" && state === "listening" && this.ignored) this.restartVad()
  },

  restartVad() {
    this.ignored = false
    const capture = this.capture
    const vad = capture?.vad
    if (!vad || !vad.listening) return
    vad.pause().then(() => {
      if (this.capture === capture) return vad.start()
    }).catch(() => {})
  },

  canRecord() {
    return this.started && !this.muted && this.channel?.canPush() &&
      (this.mode === "ptt" ? this.state === "listening" :
        this.mode === "continuous" && !["idle", "chatting"].includes(this.state))
  },

  syncMic() {
    const enabled = !!this.canRecord()
    this.capture?.stream?.getAudioTracks().forEach(track => { track.enabled = enabled })
    if (!enabled) this.clearSpeech()
  },

  frame(buffer) {
    if (!this.canRecord()) return
    this.micLevel = Math.min(1, rms(new Int16Array(buffer)) * 5)
    if (this.mode === "ptt" || this.streaming) this.channel.push("audio", buffer)
    else if (this.pending) this.pending.push(buffer)
    else {
      this.ring.push(buffer)
      if (this.ring.length > PRE_ROLL) this.ring.shift()
    }
  },

  speechStart() {
    if (this.canRecord() && !this.streaming) this.pending = this.ring.splice(0)
  },

  speechConfirmed() {
    if (!this.pending || !this.canRecord()) return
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
    if (this.streaming && this.channel?.canPush()) this.channel.push("turn_end")
    this.clearSpeech()
  },

  clearSpeech() {
    this.streaming = false
    this.pending = null
    this.ignored = false
    this.ring = []
  },

  playAudio(buffer) {
    if (!this.audio) return
    const head = new DataView(buffer, 0, 10)
    const pcm = new Int16Array(buffer, 10, (buffer.byteLength - 10) >> 1)
    this.audio.player.enqueue(head.getUint32(0), head.getUint16(4), head.getUint32(6), pcm)
  },

  tick() {
    const orb = this.el.querySelector("#orb")
    let level = 0
    if (this.state === "speaking") level = this.audio?.player.level() ?? 0
    else if (this.state === "listening" && !this.muted) level = this.micLevel
    orb?.orb?.setLevel(level)
    this.raf = requestAnimationFrame(() => this.tick())
  },

  syncControls() {
    const button = this.el.querySelector("#pause")
    const mute = this.el.querySelector("#mute")
    if (button) {
      const active = !!this.mode || this.state === "chatting"
      const label = this.state === "chatting" ? "Stop reply" : active ? "Stop voice mode" : "Start voice mode"
      button.classList.toggle("start", !active)
      button.classList.toggle("end", active)
      button.setAttribute("aria-label", label)
      button.title = label
    }
    if (mute) {
      const label = this.muted ? "Unmute microphone" : "Mute microphone"
      mute.setAttribute("aria-pressed", String(this.muted))
      mute.setAttribute("aria-label", label)
      mute.title = label
    }
  },

  playful(previous, state) {
    clearInterval(this.playTimer)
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

  label() {
    const line = this.el.querySelector("#state-line")
    if (!line) return
    const text = this.mode && this.mode !== "ptt-reply" && !this.started ? "Getting microphone ready…"
      : this.muted && this.mode === "continuous" ? "Muted" : this.playLine
    if (text) this.js().setAttribute(line, "data-say", text)
    else this.js().removeAttribute(line, "data-say")
  },

  note(text, ms) {
    const el = this.el.querySelector("#voice-note")
    if (!el) return
    clearTimeout(this.noteTimer)
    el.textContent = text || ""
    if (ms) this.noteTimer = setTimeout(() => { el.textContent = "" }, ms)
  },

  echoHint(stream) {
    if (this.settings.echo_hint || !matchMedia("(min-width: 1024px)").matches) return
    if (/head(set|phone)|earphone|airpods|buds/i.test(stream.getAudioTracks()[0]?.label)) return
    this.pushEvent("echo_hint_seen", {}, () => {})
    this.note(ECHO_HINT, 8000)
  },
}
