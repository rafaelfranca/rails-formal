// The other snapshots of the connected_callback finding and the reset
// between two connected callbacks (reset_callback). As in
// connected_callback_test.mjs, the assertions fail on c656bf2570c.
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
