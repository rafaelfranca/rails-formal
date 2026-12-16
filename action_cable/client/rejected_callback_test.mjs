// A subscription made from the `rejected` callback of another, while a
// sibling of the identifier is still to be rejected: the finding of
// before_60633.cfg, which rails/rails#60633 closes.
//
//   RAILS=<rails/rails checkout> node --test action_cable/client/rejected_callback_test.mjs
//
// The assertions describe the fixed behaviour: they pass on c656bf2570c, the
// merge of #60633, and fail on 17e0ede56b1, its first parent.
import test from "node:test"
import assert from "node:assert/strict"
import { connect, retrying, settle } from "./harness.mjs"

test("a subscription made from a rejected callback sends its own subscribe", async () => {
  const { consumer, server, stop } = connect()
  let connected = 0

  // A sends the subscribe; B finds A pending, and sends nothing
  consumer.subscriptions.create("NotificationsChannel", {
    rejected() {
      consumer.subscriptions.create("NotificationsChannel", { connected() { connected++ } })
    }
  })
  consumer.subscriptions.create("NotificationsChannel")
  assert.deepEqual(server.commands, ["subscribe"])

  // the channel rejects A's subscribe: A's callback makes C, while B is pending
  server.next = 1
  server.transmit({ type: "reject_subscription" })

  // a server that confirms whatever comes now
  await settle(server)
  const stillRetrying = retrying(consumer)
  stop()

  assert.deepEqual(server.commands, ["subscribe", "subscribe"], "the subscription made in rejected sent nothing")
  assert.equal(stillRetrying, false)
  assert.equal(connected, 1, "the subscription made in rejected was never connected")
})
