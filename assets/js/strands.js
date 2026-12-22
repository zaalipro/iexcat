// The searches' progress: a glowing strand for each one, drawn on a canvas.
//
// phx-hook="Strands" on #search-progress. Closed, the strands are braided on
// .track, so there are always as many moving lines as searches: lively while
// one runs, calm while they wait to be read out. Open, each moves onto its own
// row's .strand. The one being read out moves with the voice.
//
// A search reports no progress, so a strand grows by time: fast at first, then
// slower and slower towards 90 %. The rest comes with the result.

const EMBER = [236, 78, 20]
const CREAM = [246, 235, 221], GREY = [94, 90, 85]
// Ember, gold, peach, coral and amber: neighbours in the braid look different.
const TINTS = [EMBER, [255, 190, 84], [255, 220, 190], [226, 100, 92], [255, 146, 72]]
// The canvas is this much larger than its box on each side, for the glow.
const BLEED = 24

const ease = (from, to, k) => from + (to - from) * k
const mix = (a, b, k) => a.map((v, i) => v + (b[i] - v) * k)
const rgba = (c, a = 1) => `rgba(${c.map(Math.round)}, ${a})`

// How much of its line a strand covers, `age` seconds after its search started.
export function reach(covered, status, age) {
  if (status === "running") return Math.max(covered, 0.9 * (1 - Math.exp(-age / 3)))
  return ease(covered, 1, 0.1)
}

// The height, about -1 to 1, of strand `at` of `count` at `x`. They are the same
// wave, evenly shifted, so two strands cross but never lie on each other.
export function braid(x, at, count, drift) {
  return Math.sin(x * 0.043 - drift + 2 * Math.PI * at / count) * 0.85 + Math.sin(x * 0.019 + drift * 0.6) * 0.15
}

export const Strands = {
  mounted() {
    this.still = matchMedia("(prefers-reduced-motion: reduce)").matches
    this.canvas = this.el.querySelector("canvas")
    this.ctx = this.canvas.getContext("2d")
    this.strands = new Map()
    this.count = 0
    this.opened = 0
    this.drift = 0
    this.speed = 0
    this.last = 0
    const frame = now => {
      this.draw(now / 1000)
      this.raf = requestAnimationFrame(frame)
    }
    this.raf = requestAnimationFrame(frame)
  },

  destroyed() { cancelAnimationFrame(this.raf) },

  // An element's line inside the progress: its left, middle and width.
  line(el, root) {
    const r = el.getBoundingClientRect()
    return {x: r.left - root.left, y: r.top - root.top + r.height / 2, w: r.width}
  },

  // Sizes the canvas to its box and clears it.
  clear() {
    const {canvas, ctx, el} = this
    const w = el.offsetWidth + 2 * BLEED, h = el.offsetHeight + 2 * BLEED
    const dpr = Math.min(2, window.devicePixelRatio || 1)
    const width = Math.round(w * dpr), height = Math.round(h * dpr)
    if (canvas.width !== width || canvas.height !== height) {
      Object.assign(canvas, {width, height})
      Object.assign(canvas.style, {width: `${w}px`, height: `${h}px`})
    }
    ctx.setTransform(dpr, 0, 0, dpr, BLEED * dpr, BLEED * dpr)
    ctx.clearRect(-BLEED, -BLEED, w, h)
  },

  draw(t) {
    this.clear()
    const {ctx, strands} = this
    const root = this.el.getBoundingClientRect()
    const open = this.el.classList.contains("open")
    const home = this.line(this.el.querySelector(".track"), root)
    const list = this.el.querySelector("#search-list")
    const rows = [...list.children]
    const level = document.getElementById("orb")?.orb?.level ?? 0
    this.opened = ease(this.opened, open ? 1 : 0, 0.14)
    this.speed = ease(this.speed, rows.some(row => row.dataset.status === "running") ? 2.8 : 1.3, 0.05)
    if (!this.still) this.drift += Math.min(0.1, t - this.last) * this.speed
    this.last = t

    const ids = new Set(rows.map(row => row.dataset.id))
    for (const id of strands.keys()) if (!ids.has(id)) strands.delete(id)

    ctx.save()
    ctx.lineCap = ctx.lineJoin = "round"
    if (open && list.scrollHeight > list.clientHeight + 1) {
      // Rows scrolled out of a long list keep their strands to themselves.
      ctx.beginPath()
      ctx.rect(-BLEED, list.getBoundingClientRect().top - root.top, root.width + 2 * BLEED, list.clientHeight)
      ctx.clip()
    }
    for (const [at, row] of rows.entries()) {
      const to = open ? this.line(row.querySelector(".strand"), root) : home
      let s = strands.get(row.dataset.id)
      if (!s) {
        s = {n: this.count++, at, count: rows.length, since: t - Number(row.dataset.age), covered: 0, wave: 0, voice: 0, done: 0, failed: 0, ...to}
        strands.set(row.dataset.id, s)
      }
      // The others make room when one comes or goes.
      s.at = ease(s.at, at, 0.08)
      s.count = ease(s.count, rows.length, 0.08)
      this.move(s, row, to, t, level)
    }
    ctx.globalCompositeOperation = "lighter"
    for (const s of strands.values()) this.strand(s, t)
    ctx.restore()
  },

  // One step of a strand towards what its row says.
  move(s, row, to, t, level) {
    const {status} = row.dataset
    s.status = status
    for (const key of ["x", "y", "w"]) s[key] = ease(s[key], to[key], 0.18)
    s.covered = reach(s.covered, status, t - s.since)
    const calm = 1 - this.opened
    const waves = {running: 1, telling: 0.35 + level * 1.1, ready: 0.25 + 0.4 * calm, failed: 0.4 * calm}
    s.wave = ease(s.wave, waves[status], 0.09)
    s.voice = ease(s.voice, status === "telling" ? 1 : 0, 0.1)
    s.done = ease(s.done, status === "ready" || status === "failed" ? 1 : 0, 0.07)
    s.failed = ease(s.failed, status === "failed" ? 1 : 0, 0.1)
    // Shown after "Searching the web" (app.css). A patch drops it; the next frame puts it back.
    const detail = row.querySelector(".search-detail")
    const seconds = status === "running" ? String(Math.floor(t - s.since)) : undefined
    if (detail.dataset.seconds !== seconds) {
      if (seconds) detail.dataset.seconds = seconds
      else delete detail.dataset.seconds
    }
  },

  // A strand moves along its whole line from the start. The part it has covered
  // glows, with a bright head while its search runs.
  strand(s, t) {
    const {ctx} = this
    const length = Math.max(2, s.w * s.covered)
    const height = s.wave * ease(Math.min(18, 10 + 2 * s.count), 5.5, this.opened)
    const tint = mix(mix(mix(TINTS[s.n % TINTS.length], CREAM, s.done * 0.25), EMBER, s.voice), GREY, s.failed)
    const at = x => {
      const taper = Math.pow(Math.sin(Math.PI * Math.min(1, x / s.w)), 0.6)
      const voice = this.still ? 0 : Math.sin(x * 0.15 - t * 9) * Math.cos(x * 0.043 + t * 2.2)
      return s.y + height * taper * ease(braid(x, s.at, s.count, this.drift), voice, s.voice)
    }
    const wave = to => {
      const path = new Path2D()
      path.moveTo(s.x, at(0))
      for (let x = 2; x <= to; x += 2) path.lineTo(s.x + x, at(x))
      return path
    }

    ctx.strokeStyle = rgba(tint)
    ctx.lineWidth = 2
    ctx.globalAlpha = 0.34
    ctx.stroke(wave(s.w))
    const path = wave(length)
    ctx.globalAlpha = 0.2 * (1 - s.done * 0.6)
    ctx.lineWidth = 8
    ctx.stroke(path)
    ctx.globalAlpha = 0.95
    ctx.lineWidth = 2.2
    ctx.shadowColor = rgba(tint, 0.8 - s.done * 0.5)
    ctx.shadowBlur = 9
    ctx.stroke(path)
    ctx.shadowBlur = 0

    if (s.status === "running") {
      const x = s.x + length, y = at(length)
      const glow = ctx.createRadialGradient(x, y, 0, x, y, 9)
      glow.addColorStop(0, rgba(tint, 0.9))
      glow.addColorStop(1, rgba(tint, 0))
      ctx.fillStyle = glow
      ctx.beginPath()
      ctx.arc(x, y, 9, 0, 7)
      ctx.fill()
      ctx.fillStyle = "#FFF3E6"
      ctx.beginPath()
      ctx.arc(x, y, 2, 0, 7)
      ctx.fill()
    }
  },
}
