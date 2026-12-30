import {test} from "node:test"
import assert from "node:assert/strict"
import {createPlayer} from "../../assets/js/player.js"

const LEAD = 0.05
const RATE = 8
const chunk = (n = 4) => new Int16Array(n).fill(16384)

// A player on a stub AudioContext, which collects the sources it creates and
// the sentences it reports as played. end(i) is the browser ending source i.
function setup() {
  const sources = []
  const played = []
  const ctx = {
    currentTime: 0,
    destination: {},
    createAnalyser: () => ({connect() {}, getFloatTimeDomainData() {}}),
    createBuffer: (_channels, n, rate) => ({data: new Float32Array(n), getChannelData() { return this.data }, duration: n / rate}),
    createBufferSource() {
      const src = {connect() {}, start(at) { this.startedAt = at }, stop() { this.stopped = true }}
      sources.push(src)
      return src
    },
  }
  const player = createPlayer(ctx)
  player.onSentencePlayed((turn, idx) => played.push([turn, idx]))
  return {player, sources, played, end: i => sources[i].onended?.()}
}

test("chunks of the current turn are scheduled back to back", () => {
  const {player, sources} = setup()
  player.enqueue(1, 0, RATE, chunk(4))
  player.enqueue(1, 0, RATE, chunk(8))
  player.enqueue(1, 1, RATE, chunk(4))
  player.enqueue(1, 1, RATE, chunk(0))
  assert.deepEqual(sources.map(s => s.startedAt), [LEAD, LEAD + 0.5, LEAD + 0.5 + 1])
  assert.deepEqual([...sources[0].buffer.data], [0.5, 0.5, 0.5, 0.5])
})

test("audio of an older turn, or of a turn below the one a join set, is ignored", () => {
  const {player, sources, played} = setup()
  player.enqueue(2, 0, RATE, chunk())
  player.enqueue(1, 0, RATE, chunk())
  player.done(1, 0)
  assert.deepEqual([sources.length, sources[0].stopped, played.length], [1, undefined, 0])
  player.stop(5)
  player.enqueue(4, 0, RATE, chunk())
  assert.equal(sources.length, 1)
  player.enqueue(5, 0, RATE, chunk())
  assert.equal(sources.length, 2)
})

test("a flush stops what is queued and nothing of that turn plays after it", () => {
  const {player, sources, played, end} = setup()
  player.enqueue(1, 0, RATE, chunk())
  player.enqueue(1, 1, RATE, chunk())
  player.done(1, 0)
  player.stop()
  player.stop()
  assert.deepEqual(sources.map(s => s.stopped), [true, true])
  end(0)
  player.enqueue(1, 2, RATE, chunk())
  player.done(1, 1)
  assert.deepEqual([sources.length, played.length, player.level()], [2, 0, 0])
  // Two flushes in a row moved past turn 1 only: the next turn is heard.
  player.enqueue(2, 0, RATE, chunk())
  assert.equal(sources[2].startedAt, LEAD)
})

test("a sentence is reported once, in order, when its last chunk has ended", () => {
  const {player, played, end} = setup()
  player.enqueue(1, 0, RATE, chunk())
  player.enqueue(1, 0, RATE, chunk())
  player.enqueue(1, 1, RATE, chunk())
  player.done(1, 0)
  end(0)
  assert.deepEqual(played, [])
  end(1)
  assert.deepEqual(played, [[1, 0]])
  end(2)
  assert.deepEqual(played, [[1, 0]])
  player.done(1, 1)
  assert.deepEqual(played, [[1, 0], [1, 1]])
})

test("a new turn replaces the audio still queued for the one before", () => {
  const {player, sources, played, end} = setup()
  player.enqueue(1, 0, RATE, chunk())
  player.enqueue(1, 0, RATE, chunk())
  player.done(1, 0)
  player.enqueue(2, 0, RATE, chunk())
  assert.deepEqual(sources.map(s => s.stopped), [true, true, undefined])
  assert.equal(sources[2].startedAt, LEAD)
  end(0)
  end(1)
  assert.deepEqual(played, [])
  player.done(2, 0)
  end(2)
  assert.deepEqual(played, [[2, 0]])
})
