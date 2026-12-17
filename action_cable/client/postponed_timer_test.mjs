// before_60688_timer.cfg: a stale confirmation renews the cooldown while a
// subscribe waits. The cleanup alone (ad99326b5d2) sends it at 100 ms, not 75 ms.
// Both tests pass on bf2834b342d and fail on ababcb46789, before rails/rails#60688,
// where the confirmation sends no cleanup at all.
import test from "node:test"
import assert from "node:assert/strict"
import { ActionCable, connect, retrying } from "./harness.mjs"

function postpone(t) {
  t.mock.timers.enable({ apis: ["setTimeout"] })
  const { consumer, server, stop } = connect({ cooldown: 50 })
  t.after(stop)
  consumer.subscriptions.create("NotificationsChannel").unsubscribe()
  consumer.subscriptions.create("NotificationsChannel")
  t.mock.timers.tick(25)
  return { consumer, server }
}

test("cleanup sends the postponed subscribe one cooldown later", (t) => {
  const { consumer, server } = postpone(t)
  server.run(0)
  const cleanup = ["subscribe", "unsubscribe", "unsubscribe"]
  assert.deepEqual(server.commands, cleanup)
  t.mock.timers.tick(25) // old deadline, 50 ms
  t.mock.timers.tick(24)
  assert.deepEqual(server.commands, cleanup)
  t.mock.timers.tick(1) // new deadline, 75 ms
  assert.deepEqual(server.commands, [...cleanup, "subscribe"])
  assert.equal(retrying(consumer), true)
})

test("cleanup flushes the postponed subscribe if the cooldown is now zero", (t) => {
  const { consumer, server } = postpone(t)
  ActionCable.Subscriptions.subscribeCooldownInterval = 0
  server.run(0)
  assert.deepEqual(server.commands, ["subscribe", "unsubscribe", "unsubscribe", "subscribe"])
  assert.equal(retrying(consumer), true)
})
