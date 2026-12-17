// Replays the other callback lists and the reset between connected callbacks
// (before_60671_*.cfg). Like connected_callback_test.mjs, these pass on
// 7e7389cdaaa (#60671) and fail on its first parent, 734da2e653b.
//
//   RAILS=<rails/rails checkout> node --test action_cable/client/sibling_callback_test.mjs
import test from "node:test"
import assert from "node:assert/strict"
import { connect } from "./harness.mjs"

test("a sibling still registered after a socket replacement is not connected by the old socket", () => {
  const { consumer, server, stop } = connect()
  const calls = []
  consumer.subscriptions.create("NotificationsChannel", {
    connected() {
      calls.push("A")
      consumer.disconnect()
      consumer.connect()
    }
  })
  const b = consumer.subscriptions.create("NotificationsChannel", {
    connected() { calls.push("B") }
  })

  server.drain()
  const registered = consumer.subscriptions.findAll(b.identifier)
  stop()
  assert.ok(registered.includes(b))
  assert.deepEqual(calls, ["A"])
})

for (const callback of ["rejected", "received", "disconnected"]) {
  test(`a sibling removed in ${callback} does not get ${callback}`, () => {
    const { consumer, server, stop } = connect()
    const calls = []
    consumer.subscriptions.create("NotificationsChannel", {
      [callback]() { calls.push("A"); b.unsubscribe() }
    })
    const b = consumer.subscriptions.create("NotificationsChannel", {
      [callback]() { calls.push("B") }
    })
    consumer.subscriptions.create("NotificationsChannel", {
      [callback]() { calls.push("C") }
    })

    if (callback === "rejected") {
      server.transmit({ type: "reject_subscription" })
    } else if (callback === "received") {
      server.drain()
      server.transmit({ message: "hello" })
    } else {
      server.socket.close()
      server.socket.onclose()
    }
    stop()
    assert.deepEqual(calls, ["A", "C"])
  })
}
