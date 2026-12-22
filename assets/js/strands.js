// The searches' progress: a glowing thread for each one, drawn on a canvas.
//
// phx-hook="Strands" on #search-progress. A single search is one line on the
// .track of #search-bar, or below its row when that is unfolded. Several run
// from the orb to their questions, each on a thread of its own. It gets there
// when the answer is in, and while that is told it moves with the voice and
// carries light back into the orb. Folded, they are braided on the .track.
//
// A search reports no progress, so a thread grows by time: fast at first, then
// slower and slower towards 90 %. The rest comes with the result.

// The threads: searching, answered, being told, failed.
const EMBER = [236, 78, 20], CREAM = [246, 235, 221], AMBER = [255, 146, 72], GREY = [94, 90, 85]
// The braid. Ember, gold, peach, coral and amber: neighbours look different.
const TINTS = [EMBER, [255, 190, 84], [255, 220, 190], [226, 100, 92], AMBER]
const STEPS = 64

const ease = (from, to, k) => from + (to - from) * k
const mix = (a, b, k) => a.map((v, i) => v + (b[i] - v) * k)
const rgba = (c, a = 1) => `rgba(${c.map(Math.round)}, ${a})`

// How much of its way a thread has gone, `age` seconds after its search started.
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
    this.stage = this.el.closest(".c-mid")
    this.canvas = this.el.querySelector("canvas")
    this.ctx = this.canvas.getContext("2d")
    this.threads = new Map()
    this.count = 0
    // How far the threads have left the braid, and a single line its place below the orb.
    this.opened = this.is("fan") && this.is("open") ? 1 : 0
    this.lowered = 0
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

  is(name) { return this.el.classList.contains(name) },

  // Sizes the canvas to the stage and clears it.
  clear() {
    const {canvas, ctx, stage} = this
    const w = stage.clientWidth, h = stage.clientHeight
    const dpr = Math.min(2, window.devicePixelRatio || 1)
    const width = Math.round(w * dpr), height = Math.round(h * dpr)
    if (canvas.width !== width || canvas.height !== height) {
      Object.assign(canvas, {width, height})
      Object.assign(canvas.style, {width: `${w}px`, height: `${h}px`})
    }
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0)
    ctx.clearRect(0, 0, w, h)
  },

  draw(t) {
    this.clear()
    const {ctx, threads} = this
    const root = this.stage.getBoundingClientRect()
    const box = el => {
      const r = el.getBoundingClientRect()
      return {x: r.left - root.left, y: r.top - root.top, w: r.width, h: r.height}
    }
    const orb = document.getElementById("orb")
    const list = this.el.querySelector("#search-list")
    // A row that leaves fades out by itself, and its thread goes back into the orb.
    const rows = [...list.children].filter(row => !row.closest(".is-gone"))
    const level = orb.orb?.level ?? 0
    this.opened = ease(this.opened, this.is("fan") && this.is("open") ? 1 : 0, 0.12)
    this.lowered = ease(this.lowered, !this.is("fan") && this.is("open") ? 1 : 0, 0.14)
    this.speed = ease(this.speed, rows.some(row => row.dataset.status === "running") ? 2.8 : 1.3, 0.05)
    if (!this.still) this.drift += Math.min(0.1, t - this.last) * this.speed
    this.last = t
    const track = box(document.querySelector("#search-bar .track") ?? this.el), below = box(list)
    const home = {
      x: ease(track.x, below.x + 10, this.lowered),
      y: ease(track.y + track.h / 2, below.y + below.h + 10, this.lowered),
      w: ease(track.w, below.w - 20, this.lowered),
    }
    const places = {orb: box(orb), home, level, t: this.still ? 0 : t}

    const left = new Set(threads.keys())
    ctx.save()
    ctx.lineCap = ctx.lineJoin = "round"
    ctx.globalCompositeOperation = "lighter"
    for (const [at, row] of rows.entries()) {
      const {id, status} = row.dataset
      const node = box(row.querySelector(".node"))
      // The thread of a row scrolled out of a long list ends at the list's edge.
      const y = Math.min(below.y + below.h, Math.max(below.y, node.y + node.h / 2))
      const end = {x: node.x + node.w / 2 - 7, y}
      let s = threads.get(id)
      if (!s) {
        s = {n: this.count++, at, count: rows.length, since: t - Number(row.dataset.age), covered: 0, wave: 0, woven: 0, voice: 0, done: 0, failed: 0, back: status === "running" ? 0 : 1, ...end}
        threads.set(id, s)
      }
      left.delete(id)
      s.status = status
      s.covered = reach(s.covered, status, t - s.since)
      // The others make room when one comes or goes.
      s.at = ease(s.at, at, 0.1)
      s.count = ease(s.count, rows.length, 0.1)
      s.x = ease(s.x, end.x, 0.3)
      s.y = ease(s.y, end.y, 0.3)
      this.seconds(row, status === "running" ? String(Math.floor(t - s.since)) : undefined)
      this.thread(s, places)
    }
    for (const id of left) {
      const s = threads.get(id)
      s.covered = ease(s.covered, 0, 0.12)
      if (s.covered < 0.03) threads.delete(id)
      else this.thread(s, places)
    }
    ctx.restore()
  },

  // Shown after "Searching" (app.css). A patch drops it; the next frame puts it back.
  seconds(row, seconds) {
    const {dataset} = row.querySelector(".search-detail")
    if (dataset.seconds === seconds) return
    if (seconds) dataset.seconds = seconds
    else delete dataset.seconds
  },

  // One step of a thread towards what its search is doing, and its drawing.
  thread(s, {orb, home, level, t}) {
    const {ctx, opened, lowered, drift} = this
    const {status} = s
    s.wave = ease(s.wave, {running: 1, telling: 0.2 + level, ready: 0.25, failed: 0.2}[status], 0.09)
    s.woven = ease(s.woven, {running: 1, telling: 0.35 + level * 1.1, ready: 0.65, failed: 0.4}[status], 0.09)
    s.voice = ease(s.voice, status === "telling" ? 1 : 0, 0.09)
    s.done = ease(s.done, status === "running" ? 0 : 1, 0.07)
    s.failed = ease(s.failed, status === "failed" ? 1 : 0, 0.1)
    // The answer's light runs from the question back to the orb, once.
    if (status === "ready" || s.back > 0) s.back = Math.min(1, s.back + 0.018)
    const own = mix(EMBER, TINTS[s.n % TINTS.length], Math.min(1, s.count - 1))
    const braided = mix(mix(own, CREAM, s.done * 0.25), EMBER, s.voice)
    const spread = mix(mix(EMBER, CREAM, s.done), AMBER, s.voice)
    const tint = mix(mix(braided, spread, opened), GREY, s.failed)

    // They leave the orb side by side, in a fan.
    const angle = (s.at - (s.count - 1) / 2) * Math.min(0.42, 1.7 / s.count)
    const r = orb.w * 0.36
    // A short window hides the orb while you type: then only the last bit shows.
    const from = orb.w
      ? {x: orb.x + orb.w / 2 + r * Math.cos(angle), y: orb.y + orb.h / 2 + r * Math.sin(angle)}
      : {x: s.x - 30, y: s.y}
    const bend = (s.x - from.x) / 2
    const height = s.wave * ease(5, 12, s.voice)
    const woven = s.woven * ease(Math.min(18, 10 + 2 * s.count), 5.5, lowered)

    // The point at `u`, 0 at the orb and 1 at the question.
    const at = u => {
      const v = 1 - u, a = v * v * v, b = 3 * v * v * u, c = 3 * v * u * u, d = u * u * u
      const taper = Math.pow(Math.max(0, Math.sin(Math.PI * u)), 0.65)
      const calm = Math.sin(u * 8 - drift * 1.3 + s.at * 2.1)
      const voice = Math.sin(u * 24 + t * 10) * Math.cos(u * 6 + t * 2.3)
      const x = a * from.x + b * (from.x + bend) + c * (s.x - bend) + d * s.x
      const y = (a + b) * from.y + (c + d) * s.y + taper * height * ease(calm, voice, s.voice)
      if (opened > 0.999) return [x, y]
      const along = home.w * u
      const said = this.still ? 0 : Math.sin(along * 0.15 - t * 9) * Math.cos(along * 0.043 + t * 2.2)
      const wave = ease(braid(along, s.at, s.count, drift), said, s.voice)
      return [ease(home.x + along, x, opened), ease(home.y + taper * woven * wave, y, opened)]
    }
    const line = (start, end) => {
      const path = new Path2D()
      path.moveTo(...at(start))
      for (let i = 1; i <= STEPS; i++) path.lineTo(...at(start + (end - start) * i / STEPS))
      return path
    }

    ctx.strokeStyle = rgba(tint)
    if (status === "running") {
      ctx.globalAlpha = 0.2
      ctx.lineWidth = 1.5
      ctx.stroke(line(s.covered, 1))
    }
    const lively = Math.max(1 - s.done, s.voice)
    const path = line(0, s.covered)
    ctx.globalAlpha = 0.12 + 0.12 * lively
    ctx.lineWidth = 7
    ctx.stroke(path)
    ctx.globalAlpha = 0.95
    ctx.lineWidth = 2
    ctx.shadowColor = rgba(tint, 0.35 + 0.5 * lively)
    ctx.shadowBlur = 9
    ctx.stroke(path)
    ctx.shadowBlur = 0
    ctx.globalAlpha = 1

    if (status === "running") {
      this.light(at(s.covered), 10, EMBER, 0.95)
      this.light(at(s.covered), 3, [255, 243, 230], 1)
    }
    if (s.back > 0 && s.back < 1) this.light(at(s.covered * (1 - s.back)), 14, CREAM, 0.9 * opened)
    if (s.voice * opened > 0.1 && !this.still) for (let i = 0; i < 3; i++) {
      const u = 1 - (t * 0.5 + i / 3) % 1
      this.light(at(s.covered * u), 8 + level * 5, [255, 214, 170], 0.85 * s.voice * opened * Math.sin(Math.PI * u))
    }
  },

  light([x, y], r, tint, alpha) {
    const {ctx} = this
    const glow = ctx.createRadialGradient(x, y, 0, x, y, r)
    glow.addColorStop(0, rgba(tint, alpha))
    glow.addColorStop(1, rgba(tint, 0))
    ctx.fillStyle = glow
    ctx.beginPath()
    ctx.arc(x, y, r, 0, 7)
    ctx.fill()
  },
}
