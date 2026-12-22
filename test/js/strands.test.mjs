import {test} from "node:test"
import assert from "node:assert/strict"
import {reach} from "../../assets/js/strands.js"

test("a running strand grows by time, slower and slower, and never ends", () => {
  const at = [0, 1, 3, 10, 60, 3600].map(age => reach(0, "running", age))
  assert.equal(at[0], 0)
  for (let i = 1; i < at.length; i++) assert.ok(at[i] > at[i - 1] || at[i] > 0.899)
  assert.ok(at.at(-1) <= 0.9)
  // A clock that jumps back doesn't shorten it.
  assert.equal(reach(0.5, "running", 0), 0.5)
})

test("the result fills the rest of it", () => {
  for (const status of ["ready", "failed", "telling"]) {
    let covered = 0.3
    for (let frame = 0; frame < 120; frame++) covered = reach(covered, status, 1)
    assert.ok(covered > 0.999 && covered <= 1)
  }
})
