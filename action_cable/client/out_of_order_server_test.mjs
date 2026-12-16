// The client against a server that runs one connection's commands on several
// threads at once, which is every release up to 8.1, before rails/rails#59371:
// the findings of the before_59371_* configurations. The Server of harness.mjs
// stands for Connection::Subscriptions, and each test steps two commands as
// two threads of the worker pool interleave them.
//
//   RAILS=<rails/rails checkout> node --test action_cable/client/out_of_order_server_test.mjs
//
// The assertions describe what should hold. Each test says where it fails.
import test from "node:test"
import assert from "node:assert/strict"
import { connect, retrying, settle, sleep } from "./harness.mjs"

// before_59371_and_58698.cfg, rails/rails#44652. Passes on 57a91c19de7, the
// merge of #58698, and fails on 961e845a168, its first parent.
test("an unsubscribe that runs before the subscribe it follows", async () => {
  const { consumer, server, stop } = connect()
  let connected = 0

  const first = consumer.subscriptions.create("NotificationsChannel")
  first.unsubscribe()

  server.check(0)  // the subscribe: no subscription yet
  server.run(1)    // the unsubscribe, on another thread: nothing to remove
  server.add(0)
  server.confirm(0) // no subscription of the client is left to take it
  server.next = 2

  consumer.subscriptions.create("NotificationsChannel", { connected() { connected++ } })
  await settle(server)
  const stillRetrying = retrying(consumer)
  stop()

  assert.equal(stillRetrying, false, `the guarantor retries for ever: ${JSON.stringify(server.commands)}`)
  assert.equal(connected, 1)
  assert.notEqual(server.subscription, 0)
})

// before_59371_cooldown_long.cfg: the same, with the cooldown, and a server
// that is done long before the cooldown ends. Fails on bf8b363f87f: the second
// subscription waits for the cooldown, the confirmation finds it idle and is
// ignored, and the postponed subscribe is a duplicate. (961e845a168 has no
// cooldown, and no second subscribe is sent before the server is done.)
test("with the cooldown, an unsubscribe that runs before the subscribe it follows", async () => {
  const { consumer, server, stop } = connect({ cooldown: 50 })
  let connected = 0

  const first = consumer.subscriptions.create("NotificationsChannel")
  first.unsubscribe()
  consumer.subscriptions.create("NotificationsChannel", { connected() { connected++ } })

  server.check(0)
  server.run(1)
  server.add(0)
  server.confirm(0)
  server.next = 2

  await sleep(150) // the cooldown ends, and the postponed subscribe is sent
  await settle(server)
  const stillRetrying = retrying(consumer)
  stop()

  assert.equal(stillRetrying, false, `the guarantor retries for ever: ${JSON.stringify(server.commands)}`)
  assert.equal(connected, 1)
})

// before_59371.cfg and before_59371_cooldown.cfg: the ghost, by another of
// its traces, where the first subscribe is still running. Fails on
// bf8b363f87f and on 961e845a168, with any cooldown that ends before the
// server runs the unsubscribe; here there is none. The first test of
// command_order_test.rb is this trace on the real server.
test("an unsubscribe that runs after the subscribe that follows it", async () => {
  const { consumer, server, stop } = connect()
  let connected = 0

  const first = consumer.subscriptions.create("NotificationsChannel")
  server.check(0)
  server.add(0)     // thread 1 is in `subscribed`
  first.unsubscribe()
  consumer.subscriptions.create("NotificationsChannel", { connected() { connected++ } })

  server.run(2)     // thread 2, the second subscribe: a duplicate
  server.confirm(0) // thread 1: the confirmation, which the second subscription takes
  server.run(1)     // the unsubscribe
  await settle(server)
  const stillRetrying = retrying(consumer)
  stop()

  assert.equal(connected, 1)
  assert.equal(stillRetrying, false)
  assert.notEqual(server.subscription, 0, "the subscription was told it is connected, and the server has none")
})
