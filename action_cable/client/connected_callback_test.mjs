// A subscription removed from the `connected` callback of a sibling that the
// same confirmation connected: the open finding of
// connected_after_unsubscribe.cfg.
//
//   RAILS=<rails/rails checkout> node --test action_cable/client/connected_callback_test.mjs
//
// The assertion describes what should hold: it fails on c656bf2570c.
import test from "node:test"
import assert from "node:assert/strict"
import { connect, settle } from "./harness.mjs"

test("a subscription removed by a sibling's connected callback is not told it is connected", async () => {
  const { consumer, server, stop } = connect()
  let connected = 0

  // A sends the subscribe; B finds A pending, and waits with it
  consumer.subscriptions.create("NotificationsChannel", {
    connected() { b.unsubscribe() }
  })
  const b = consumer.subscriptions.create("NotificationsChannel", { connected() { connected++ } })
  assert.deepEqual(server.commands, ["subscribe"])

  // the confirmation marks A and B subscribed, then calls connected on each
  await settle(server)
  stop()

  assert.equal(connected, 0, "connected was called on a subscription that was unsubscribed")
})
