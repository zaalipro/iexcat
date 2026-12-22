// Plays the sample named by a [data-preview] button inside the element, one at a time.
export const VoicePreview = {
  mounted() {
    this.audio = this.el.querySelector("audio")
    this.playing = null
    this.audio.addEventListener("ended", () => this.stop())
    this.el.addEventListener("click", e => {
      const button = e.target.closest("[data-preview]")
      if (!button) return
      const url = button.dataset.preview
      if (this.playing === url) return this.stop()
      this.audio.pause()
      this.audio.src = url
      this.playing = url
      this.mark()
      const output = this.el.dataset.speaker
      if (this.audio.setSinkId && this.audio.sinkId !== output) {
        this.audio.setSinkId(output).then(() => {
          if (this.playing === url) return this.audio.play()
        }).catch(() => this.stop())
      } else {
        this.audio.play().catch(() => this.stop())
      }
    })
  },
  updated() { this.mark() },
  destroyed() { this.audio.pause() },
  stop() {
    this.audio.pause()
    this.playing = null
    this.mark()
  },
  mark() {
    this.el.querySelectorAll("[data-preview]").forEach(b => {
      const on = b.dataset.preview === this.playing
      b.classList.toggle("on", on)
      b.setAttribute("aria-pressed", String(on))
    })
  }
}
