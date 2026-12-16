// The client with Subscriptions.subscribeCooldownInterval set, against a server
// that runs one connection's commands in order: the finding of
// before_60631.cfg.
//
//   RAILS=<rails/rails checkout> node --test action_cable/client/cooldown_test.mjs
//
// The assertions describe the fixed behaviour: they pass on bf8b363f87f, the
// merge of rails/rails#60631, and fail on 13f677740e2, its first parent.
import test from "node:test"
import assert from "node:assert/strict"
import { connect, retrying, settle, sleep } from "./harness.mjs"

test("a subscription that waits for the cooldown, and one made once it ended", async () => {
  const { consumer, server, stop } = connect({ cooldown: 100 })
  let connected = 0

  const first = consumer.subscriptions.create("NotificationsChannel")
  first.unsubscribe() // the cooldown ends at 100 ms
  await sleep(50)

  // postponed, to 150 ms
  consumer.subscriptions.create("NotificationsChannel", { connected() { connected++ } })
  await sleep(75)

  // at 125 ms no cooldown runs: this one is sent, and confirmed
  const third = consumer.subscriptions.create("NotificationsChannel")
  server.drain()
  // the second is still of the identifier, so no unsubscribe is sent
  third.unsubscribe()

  await sleep(75) // the postponed subscribe is sent: a duplicate
  await settle(server)
  const stillRetrying = retrying(consumer)
  stop()

  assert.equal(stillRetrying, false, `the guarantor retries for ever: ${JSON.stringify(server.commands)}`)
  assert.equal(connected, 1, "the subscription that waited was never told it is connected")
})
