// What the JavaScript tests of this directory share: the Action Cable client of
// a rails/rails checkout, loaded from its source, a WebSocket that is an object
// of the test, and the server's side of one connection, which the test steps.
//
//   RAILS=<rails/rails checkout> node --test action_cable/client/
//
// The client's modules import each other without an extension, which Node does
// not resolve by itself: resolve.mjs adds it.
import { register } from "node:module"
import { pathToFileURL } from "node:url"
import path from "node:path"

if (!process.env.RAILS) throw new Error("set RAILS to a rails/rails checkout")
register("./resolve.mjs", import.meta.url)

// what ConnectionMonitor asks of a browser
globalThis.addEventListener = () => {}
globalThis.removeEventListener = () => {}
globalThis.document = { visibilityState: "visible" }

const source = path.join(process.env.RAILS, "actioncable/app/javascript/action_cable/index.js")
export const ActionCable = await import(pathToFileURL(source).href)

export const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms))

// One connection of the server: Connection::Subscriptions with one identifier.
// Nothing runs by itself. The test runs each command the client sent: whole,
// with `run`, which is all the server of rails/rails#59371 does; or step by
// step, as two threads of the worker pool of 8.1 interleave.
export class Server {
  constructor() {
    this.commands = []    // every command received, in order
    this.subscription = 0 // @subscriptions[identifier]: the number of the channel, or 0
    this.channels = 0     // the channels made
    this.next = 0         // the first command `drain` has still to run
    this.seen = {}
  }

  // subscribe: `subscriptions.key?(id_key)`
  check(index) { this.expect(index, "subscribe"); this.seen[index] = this.subscription }
  // subscribe: `subscriptions[id_key] = subscription`, unless it was there
  add(index) { if (!this.seen[index]) this.subscription = ++this.channels }
  // subscribe: `subscribe_to_channel`, which transmits the confirmation
  confirm(index) { if (!this.seen[index]) this.transmit({ type: "confirm_subscription" }) }
  // unsubscribe: `find(data)`
  find(index) { this.expect(index, "unsubscribe"); this.seen[index] = this.subscription }
  // unsubscribe: `unsubscribe_from_channel` and `subscriptions.delete(identifier)`
  remove(index) { if (this.seen[index]) this.subscription = 0 }

  run(index) {
    if (this.commands[index] === "subscribe") {
      this.check(index); this.add(index); this.confirm(index)
    } else {
      this.find(index); this.remove(index)
    }
    if (index >= this.next) this.next = index + 1
  }

  // every command from `from` on, in the order the client sent them
  drain(from = this.next) {
    for (let index = from; index < this.commands.length; index++) this.run(index)
  }

  expect(index, command) {
    if (this.commands[index] !== command) {
      throw new Error(`command ${index} is not ${command}: ${JSON.stringify(this.commands)}`)
    }
  }

  transmit(message) {
    this.socket.onmessage({ data: JSON.stringify({ identifier: this.identifier, ...message }) })
  }
}

// A consumer on a socket that is open and has had its welcome. `cooldown` is
// Subscriptions.subscribeCooldownInterval, which the client before the pull
// request does not read.
export function connect({ cooldown = 0 } = {}) {
  const server = new Server()

  class Socket {
    static CONNECTING = 0
    static OPEN = 1
    static CLOSING = 2
    static CLOSED = 3

    constructor() {
      this.readyState = Socket.CONNECTING
      this.protocol = "actioncable-v1-json"
      server.socket = this
    }

    send(data) {
      const { command, identifier } = JSON.parse(data)
      server.identifier = identifier
      server.commands.push(command)
    }

    close() { this.readyState = Socket.CLOSED }
  }

  ActionCable.adapters.WebSocket = Socket
  ActionCable.adapters.logger = { log() {} }
  ActionCable.Subscriptions.subscribeCooldownInterval = cooldown

  const consumer = ActionCable.createConsumer("ws://cable.example.com/")
  consumer.connect()
  server.socket.readyState = Socket.OPEN
  server.socket.onopen()
  server.socket.onmessage({ data: JSON.stringify({ type: "welcome" }) })

  // the timers of the guarantor and of the monitor would keep the process alive
  const stop = () => {
    consumer.disconnect()
    const guarantor = consumer.subscriptions.guarantor
    guarantor.stopGuaranteeing()
    for (const subscription of [...consumer.subscriptions.subscriptions]) consumer.subscriptions.forget(subscription)
  }

  return { consumer, server, stop }
}

// whether the guarantor has something to send again
export function retrying(consumer) {
  const guarantor = consumer.subscriptions.guarantor
  return (guarantor.pendingIdentifiers ? guarantor.pendingIdentifiers.size : guarantor.pendingSubscriptions.length) > 0
}

// The guarantor sends again every 500 ms. Lets it, twice, and has the server
// run what it sent, so that what is left is what stays.
export async function settle(server) {
  for (let i = 0; i < 2; i++) {
    server.drain()
    await sleep(600)
  }
  server.drain()
}
