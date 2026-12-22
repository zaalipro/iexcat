// The searches' progress: a glowing strand for each one, drawn on a canvas.
//
// phx-hook="Strands" on #search-progress. Closed, the strands are woven into
// one bar on .track. Open, each moves onto its own row's .strand. A strand
// waves while its search runs, goes straight once the result is in, and moves
// with the voice while it is read out.
//
// A search reports no progress, so a strand grows by time: fast at first, then
// slower and slower towards 90 %. The rest comes with the result.

const EMBER = [236, 78, 20], AMBER = [255, 146, 72], PEACH = [255, 214, 178]
const CREAM = [246, 235, 221], GREY = [94, 90, 85]
const TINTS = [EMBER, AMBER, PEACH]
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

export const Strands = {
  mounted() {
    this.still = matchMedia("(prefers-reduced-motion: reduce)").matches
    this.canvas = this.el.querySelector("canvas")
    this.ctx = this.canvas.getContext("2d")
    this.strands = new Map()
    this.count = 0
    this.opened = 0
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
    for (const row of rows) {
      const to = open ? this.line(row.querySelector(".strand"), root) : home
      let s = strands.get(row.dataset.id)
      if (!s) {
        s = {n: this.count++, since: t - Number(row.dataset.age), covered: 0, wave: 0, voice: 0, done: 0, failed: 0, ...to}
        strands.set(row.dataset.id, s)
      }
      this.move(s, row, to, t, level)
    }
    this.track(home, 1 - this.opened * 2)
    for (const s of strands.values()) this.track(s, this.opened)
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
    s.wave = ease(s.wave, status === "running" ? 1 : status === "telling" ? 0.35 + level * 1.1 : 0, 0.09)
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

  // The dim line a strand grows along.
  track({x, y, w}, alpha) {
    if (alpha <= 0) return
    const {ctx} = this
    ctx.globalAlpha = Math.min(1, alpha)
    ctx.strokeStyle = "#2C2A27"
    ctx.lineWidth = 2
    ctx.beginPath()
    ctx.moveTo(x, y)
    ctx.lineTo(x + w, y)
    ctx.stroke()
  },

  strand(s, t) {
    const {ctx} = this
    const length = Math.max(2, s.w * s.covered)
    const height = s.wave * (11 - 5.5 * this.opened)
    const drift = this.still ? 0 : t * (2.6 + (s.n % 3) * 0.5)
    const phase = (s.n % 3) * 2.1
    const tint = mix(mix(mix(TINTS[s.n % 3], CREAM, s.done * 0.55), EMBER, s.voice), GREY, s.failed)
    // Closed, straight strands lie on top of each other, so each one is fainter.
    const stacked = s.done * (1 - this.opened)

    const path = new Path2D()
    for (let i = 0; i <= length; i += 2) {
      const taper = Math.pow(Math.sin(Math.PI * Math.min(1, i / length)), 0.7)
      const calm = Math.sin(i * (0.047 + (s.n % 3) * 0.009) - drift + phase) * 0.75 + Math.sin(i * 0.021 + drift * 0.7 + phase) * 0.4
      const voice = this.still ? 0 : Math.sin(i * 0.15 - t * 9) * Math.cos(i * 0.043 + t * 2.2)
      const y = s.y + height * taper * ease(calm, voice, s.voice)
      if (i) path.lineTo(s.x + i, y)
      else path.moveTo(s.x, y)
    }
    ctx.strokeStyle = rgba(tint)
    ctx.globalAlpha = 0.2 * (1 - s.done * 0.7) * (1 - stacked * 0.8)
    ctx.lineWidth = 8
    ctx.stroke(path)
    ctx.globalAlpha = 0.95 - stacked * 0.6
    ctx.lineWidth = 2.2
    ctx.shadowColor = rgba(tint, 0.8 - s.done * 0.5)
    ctx.shadowBlur = 9
    ctx.stroke(path)
    ctx.shadowBlur = 0

    if (s.status === "running") {
      const x = s.x + length
      const glow = ctx.createRadialGradient(x, s.y, 0, x, s.y, 9)
      glow.addColorStop(0, rgba(tint, 0.9))
      glow.addColorStop(1, rgba(tint, 0))
      ctx.fillStyle = glow
      ctx.beginPath()
      ctx.arc(x, s.y, 9, 0, 7)
      ctx.fill()
      ctx.fillStyle = "#FFF3E6"
      ctx.beginPath()
      ctx.arc(x, s.y, 2, 0, 7)
      ctx.fill()
    }
  },
}
