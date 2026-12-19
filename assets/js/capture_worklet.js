// Mic capture: turns the context-rate input into 20 ms frames of 16 kHz mono
// Int16 (320 samples) and posts each frame's ArrayBuffer to the main thread.
// Each output sample is the mean of the input samples it covers, which also
// acts as a simple low-pass filter before decimating.

const OUT_RATE = 16000
const FRAME = 320

class CaptureProcessor extends AudioWorkletProcessor {
  constructor() {
    super()
    this.step = sampleRate / OUT_RATE
    this.pos = 0
    this.sum = 0
    this.count = 0
    this.frame = new Int16Array(FRAME)
    this.n = 0
  }

  process(inputs) {
    const input = inputs[0] && inputs[0][0]
    if (!input) return true

    for (let i = 0; i < input.length; i++) {
      this.sum += input[i]
      this.count++
      if (++this.pos < this.step) continue

      this.pos -= this.step
      const v = Math.max(-1, Math.min(1, this.sum / this.count))
      this.frame[this.n++] = v < 0 ? v * 0x8000 : v * 0x7fff
      this.sum = 0
      this.count = 0

      if (this.n === FRAME) {
        this.port.postMessage(this.frame.buffer, [this.frame.buffer])
        this.frame = new Int16Array(FRAME)
        this.n = 0
      }
    }
    return true
  }
}

registerProcessor("capture", CaptureProcessor)
