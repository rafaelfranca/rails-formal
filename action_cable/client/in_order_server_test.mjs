// The client against a server that runs one connection's commands in order,
// which is rails/rails main since #59371: the findings of before_58698.cfg and
// before_58698_overlap.cfg, which rails/rails#58698 closes.
//
//   RAILS=<rails/rails checkout> node --test action_cable/client/in_order_server_test.mjs
//
// The assertions describe the fixed behaviour: they pass on 57a91c19de7, the
// merge of #58698, and fail on 961e845a168, its first parent.
import test from "node:test"
import assert from "node:assert/strict"
import { connect, retrying, settle } from "./harness.mjs"

test("a second subscription to a confirmed identifier is connected, and nothing retries", async () => {
  const { consumer, server, stop } = connect()
  let connected = 0

  consumer.subscriptions.create("NotificationsChannel")
  server.drain()

  // the server has the identifier: this subscribe raises AlreadySubscribedError
  consumer.subscriptions.create("NotificationsChannel", { connected() { connected++ } })
  await settle(server)

  const subscribes = server.commands.filter((command) => command === "subscribe").length
  const stillRetrying = retrying(consumer)
  stop()

  assert.equal(stillRetrying, false, `the guarantor still retries, after ${subscribes} subscribes`)
  assert.equal(connected, 1, "the second subscription was not told it is connected")
})

test("a subscription made after an unsubscribe is told once that it is connected", async () => {
  const { consumer, server, stop } = connect()
  let connected = 0

  const first = consumer.subscriptions.create("NotificationsChannel")
  first.unsubscribe()
  consumer.subscriptions.create("NotificationsChannel", { connected() { connected++ } })

  // subscribe, unsubscribe, subscribe, in order: two confirmations
  await settle(server)
  const stillRetrying = retrying(consumer)
  stop()

  assert.deepEqual(server.commands, ["subscribe", "unsubscribe", "subscribe"])
  assert.notEqual(server.subscription, 0)
  assert.equal(stillRetrying, false)
  assert.equal(connected, 1, "the confirmation of the first subscribe was taken for the second's")
})
