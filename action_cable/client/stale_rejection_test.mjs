// stale_rejection.cfg. A's rejection reaches B before its subscribe was sent.
// Fails on 7e7389cdaaa, passes with the idle filter of rails/rails#60670.
import test from "node:test"
import assert from "node:assert/strict"
import { connect, retrying } from "./harness.mjs"

test("a rejection during the cooldown leaves the postponed subscription alone", (t) => {
  t.mock.timers.enable({ apis: ["setTimeout"] })
  const { consumer, server, stop } = connect({ cooldown: 50 })
  t.after(stop)
  const calls = []
  consumer.subscriptions.create("NotificationsChannel").unsubscribe()
  const b = consumer.subscriptions.create("NotificationsChannel", {
    rejected() { calls.push("rejected") },
    connected() { calls.push("connected") }
  })
  assert.deepEqual(server.commands, ["subscribe", "unsubscribe"])

  server.transmit({ type: "reject_subscription" }) // A, so nothing on the server
  server.run(1) // unsubscribe
  assert.deepEqual(calls, [])
  assert.deepEqual(consumer.subscriptions.findAll(b.identifier), [b])
  assert.equal(retrying(consumer), false)

  t.mock.timers.tick(50)
  assert.deepEqual(server.commands, ["subscribe", "unsubscribe", "subscribe"])
  assert.equal(retrying(consumer), true)
  server.drain() // confirm B
  assert.deepEqual(calls, ["connected"])
  assert.equal(retrying(consumer), false)
})
