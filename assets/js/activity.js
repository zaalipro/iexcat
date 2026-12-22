// phx-hook="Activity" on the Activity tab: the arrow keys and the reader's
// Previous and Next choose the line above or below, and Copy copies an answer.
// A line is chosen by clicking it, which its own phx-click sends to the server.
// `chosen` is that line until the server has answered every click, so a held
// arrow key goes on from there.

const KEYS = {ArrowUp: -1, ArrowDown: 1}

export const Activity = {
  mounted() {
    this.el.addEventListener("keydown", event => {
      const by = KEYS[event.key]
      if (!by || !event.target.closest("#transcript")) return
      event.preventDefault()
      this.step(by)
    })
    this.el.addEventListener("click", event => {
      const step = event.target.closest("[data-step]")
      const copy = event.target.closest("[data-copy]")
      const line = event.target.closest("[role=option]")
      if (line) this.chosen = line.id
      if (step) this.step(Number(step.dataset.step))
      else if (copy) this.copy(copy)
    })
  },

  updated() {
    if (!this.el.querySelector(".phx-click-loading")) this.chosen = null
  },

  lines() { return [...this.el.querySelectorAll("#transcript [role=option]")] },
  selected() { return this.lines().find(line => line.getAttribute("aria-selected") === "true") },

  step(by) {
    const lines = this.lines()
    const from = lines.find(line => line.id === this.chosen) ?? this.selected()
    // While a search is in the reader no line is chosen: start at the newest.
    const line = from ? lines[lines.indexOf(from) + by] : lines.at(-1)
    if (!line) return
    line.click()
    line.scrollIntoView({block: "nearest"})
  },

  async copy(button) {
    try {
      await navigator.clipboard.writeText(this.el.querySelector(".reader-text").textContent)
      button.textContent = "Copied"
    } catch {
      button.textContent = "Could not copy"
    }
    setTimeout(() => { button.textContent = "Copy answer" }, 1400)
  },
}
