// Gapless playback of the assistant's speech.
//
// createPlayer(ctx) :: {enqueue(turn, idx, rate, Int16Array), done(turn, idx),
//                       stop(nextTurn?), level(): number, onSentencePlayed(cb)}
//
// Chunks are scheduled back to back on AudioBufferSourceNodes. Audio from a
// turn below the current one is dropped; audio from a newer turn replaces
// whatever is still queued. cb(turn, idx) runs once a sentence's last chunk
// has ended and its sentence_done (done/2) has arrived.
//
// stop(nextTurn) sets the lowest turn still accepted (the join reply's turn
// plus one: a new channel may belong to a session with lower turn ids).
// stop() only moves past a turn that was actually heard, so repeated stops
// (pause, then the server's idle) never skip the server's next turn.

const LEAD = 0.05

export function createPlayer(ctx, destination = ctx.destination) {
  const out = ctx.createAnalyser()
  out.fftSize = 512
  out.connect(destination)
  const probe = new Float32Array(out.fftSize)

  let turn = 0
  let heard = false
  let next = 0
  let sources = new Set()
  let sentences = new Map()
  let onPlayed = () => {}

  function stop(nextTurn) {
    if (nextTurn !== undefined) turn = nextTurn
    else if (heard) turn++
    heard = false
    for (const src of sources) {
      src.onended = null
      try { src.stop() } catch (_) { /* never started */ }
    }
    sources = new Set()
    sentences = new Map()
    next = 0
  }

  // False for a stale turn; a newer turn drops what the older one queued.
  function current(t) {
    if (t < turn) return false
    if (t > turn) stop(t)
    heard = true
    return true
  }

  function sentence(idx) {
    if (!sentences.has(idx)) sentences.set(idx, {playing: 0, done: false})
    return sentences.get(idx)
  }

  function settle(idx) {
    const s = sentences.get(idx)
    if (s && s.done && s.playing === 0) {
      sentences.delete(idx)
      onPlayed(turn, idx)
    }
  }

  return {
    enqueue(t, idx, rate, pcm) {
      if (!current(t) || pcm.length === 0) return
      const buffer = ctx.createBuffer(1, pcm.length, rate)
      const ch = buffer.getChannelData(0)
      for (let i = 0; i < pcm.length; i++) ch[i] = pcm[i] / 32768

      const src = ctx.createBufferSource()
      src.buffer = buffer
      src.connect(out)
      next = Math.max(next, ctx.currentTime + LEAD)
      src.start(next)
      next += buffer.duration

      const s = sentence(idx)
      s.playing++
      sources.add(src)
      src.onended = () => {
        sources.delete(src)
        s.playing--
        settle(idx)
      }
    },

    done(t, idx) {
      if (!current(t)) return
      sentence(idx).done = true
      settle(idx)
    },

    stop,

    level() {
      if (sources.size === 0) return 0
      out.getFloatTimeDomainData(probe)
      let sum = 0
      for (const v of probe) sum += v * v
      return Math.min(1, Math.sqrt(sum / probe.length) * 4)
    },

    onSentencePlayed(cb) { onPlayed = cb },
  }
}
