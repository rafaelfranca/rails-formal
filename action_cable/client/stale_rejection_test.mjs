// before_60688_rejection.cfg: A's rejection reaches B before B sends a subscribe.
// Passes on bf2834b342d, the merge of rails/rails#60688, and fails on ababcb46789, its first parent.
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
