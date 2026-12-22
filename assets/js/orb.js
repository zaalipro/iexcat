// The orb: a vermilion halftone dot grid drawn on a canvas.
//
// The STATES table, the 0.055 easing, the level smoothing and the draw maths
// are ported verbatim from the approved mockup engine
// (docs/ui/iexcat-ui-proposal.html, "talk screen" tab). Only the wiring
// changed: each orb owns its own animation loop, and the level comes from
// setLevel() instead of the mockup's synthetic voice.

const EMBER = "#EC4E14"

// Shape parameters per state, eased toward each frame.
export const STATES = {
  idle:      {spread: .90, gain: .60, breath: .10, hot: 0, wave: 0, listen: 0},
  listening: {spread: 1.10, gain: .80, breath: .03, hot: 0, wave: 0, listen: 1},
  thinking:  {spread: .80, gain: .46, breath: .03, hot: 1, wave: 0, listen: 0},
  speaking:  {spread: 1.00, gain: .66, breath: .02, hot: 0, wave: 1, listen: 0},
}

// createOrb(canvas, {cols}) :: {setState(name), setLevel(0..1), level, destroy()}
export function createOrb(canvas, {cols}) {
  const reduce = matchMedia("(prefers-reduced-motion: reduce)").matches
  const ctx = canvas.getContext("2d")
  const cur = {...STATES.idle}
  let state = "idle"
  let raw = 0
  let level = 0
  let W = 0, H = 0
  let t = 0
  let frame = null

  function resize() {
    const dpr = Math.min(2, window.devicePixelRatio || 1)
    const r = canvas.getBoundingClientRect()
    W = r.width; H = r.height
    canvas.width = Math.round(W * dpr); canvas.height = Math.round(H * dpr)
    ctx.setTransform(dpr, 0, 0, dpr, 0, 0)
  }
  resize()
  // A new size clears the canvas after this frame was drawn, so draw it again.
  const observer = new ResizeObserver(() => { resize(); draw(t, cur, level) })
  observer.observe(canvas)

  function draw(t, p, lv) {
    if (!W) return
    ctx.clearRect(0, 0, W, H)
    ctx.fillStyle = EMBER
    const cx = W / 2, cy = H / 2
    const step = W / (cols + 1)
    const R = W * .44 * p.spread * (1 + p.breath * Math.sin(t * 2 * Math.PI * .3))
    const maxR = step * .46
    const hx = cx + (Math.sin(t * .85) * .36 + Math.sin(t * 2.1 + 1.3) * .12) * R
    const hy = cy + (Math.cos(t * .67 + .4) * .32 + Math.sin(t * 1.7) * .10) * R
    const half = (cols - 1) / 2
    for (let i = 0; i < cols; i++) for (let j = 0; j < cols; j++) {
      const x = cx + (i - half) * step, y = cy + (j - half) * step
      const d = Math.hypot(x - cx, y - cy) / R
      if (d > 1.18) continue
      const env = Math.pow(Math.max(0, 1 - d * d), 1.35)
      let s = env * p.gain
      s += p.listen * lv * .62 * Math.pow(Math.max(0, 1 - d * .85), 1.1)
      s += p.listen * .05 * Math.sin(t * 3 - d * 6) * env
      const hd = Math.hypot(x - hx, y - hy) / (R * .36)
      s += p.hot * Math.exp(-hd * hd) * .85 * Math.pow(env + .15, .4)
      const ring = Math.max(0, Math.sin((d * 2.1 - t * 1.5) * Math.PI * 2))
      s += p.wave * (.12 + lv * .75) * ring * Math.pow(Math.max(0, 1 - d), .7)
      s += p.wave * lv * .22 * env
      const r = Math.max(.55, Math.min(1.08, s) * maxR)
      ctx.globalAlpha = Math.min(1, .3 + env * .9 + s * .3)
      ctx.beginPath(); ctx.arc(x, y, r, 0, Math.PI * 2); ctx.fill()
    }
    ctx.globalAlpha = 1
  }

  function loop(now) {
    t = now / 1000 * (reduce ? .45 : 1)
    const k = .055
    const tgt = STATES[state]
    for (const key in cur) cur[key] += (tgt[key] - cur[key]) * k
    level += (raw - level) * (raw > level ? .35 : .09)
    draw(t, cur, level)
    frame = requestAnimationFrame(loop)
  }
  frame = requestAnimationFrame(loop)

  return {
    setState(name) { if (STATES[name]) state = name },
    setLevel(value) { raw = Math.min(1, Math.max(0, Number(value) || 0)) },
    get level() { return level },
    destroy() { cancelAnimationFrame(frame); observer.disconnect() },
  }
}

// phx-hook="Orb" on a <canvas phx-update="ignore" data-state="idle">.
// data-cols sets the grid size; data-cols-wide overrides it at 1024 px and up.
export const Orb = {
  mounted() {
    this.wide = matchMedia("(min-width: 1024px)")
    this.build = () => {
      if (this.orb) this.orb.destroy()
      const {cols, colsWide} = this.el.dataset
      this.orb = createOrb(this.el, {cols: Number(this.wide.matches && colsWide ? colsWide : cols)})
      this.orb.setState(this.el.dataset.state)
      this.el.orb = this.orb
    }
    this.build()
    if (this.el.dataset.colsWide) this.wide.addEventListener("change", this.build)
  },
  updated() { this.orb.setState(this.el.dataset.state) },
  destroyed() {
    this.wide.removeEventListener("change", this.build)
    this.orb.destroy()
  },
}

// Pages rendered without LiveView (sign in) draw their orb directly:
// <canvas data-orb="idle" data-cols="11">.
export function mountStaticOrbs(root = document) {
  root.querySelectorAll("canvas[data-orb]").forEach(el => {
    createOrb(el, {cols: Number(el.dataset.cols || 11)}).setState(el.dataset.orb)
  })
}
