# `action_cable/client`

The subscriptions of the Action Cable JavaScript client against the commands of one connection on the server, as of rails/rails `57a91c19de7`, the merge of [#58698](https://github.com/rails/rails/pull/58698): `Subscriptions`, `SubscriptionGuarantor` and `Connection` of the client, and `Connection::Subscriptions`, `Channel::Base` and `Server::Socket` of the server. "Current main" below means that commit.

A page creates up to three subscriptions to one identifier and removes any of them at any moment. The channel may confirm later, from `stream_from`, or reject; the socket may close and open again; the guarantor sends its subscribe again.

The server is modelled twice. Main runs one connection's commands in order, since [#59371](https://github.com/rails/rails/pull/59371). That pull request is in no release and is not backported: every release up to 8.1 runs each command as a task of the worker pool, two at once on two threads. The `before_59371*` configurations are that server.

## Findings

| Finding | Configurations | Fix | Test | Fails on |
|---|---|---|---|---|
| A second subscription to a confirmed identifier is never connected, and the guarantor retries forever | `before_58698_overlap` | [#58698](https://github.com/rails/rails/pull/58698) | `in_order_server_test.mjs`, first test | `961e845a168` |
| A subscription made after an unsubscribe takes the confirmation of the subscribe before it, and is told twice that it is connected | `before_58698` | [#58698](https://github.com/rails/rails/pull/58698) | `in_order_server_test.mjs`, second test | `961e845a168` |
| On a server that runs commands out of order, an unsubscribe that runs before its subscribe leaves the next subscription pending forever ([#44652](https://github.com/rails/rails/issues/44652)) | `before_59371_and_58698` | [#58698](https://github.com/rails/rails/pull/58698) for the client, [#59371](https://github.com/rails/rails/pull/59371) for the server | `out_of_order_server_test.mjs`, first test | `961e845a168` |
| On that server, an unsubscribe that runs after the next subscribe leaves a subscription that was told it is connected, and that the server does not have: a ghost | `before_59371`, `before_59371_cooldown` | [#59371](https://github.com/rails/rails/pull/59371) | `command_order_test.rb`, first test; `out_of_order_server_test.mjs`, third test | `01cd56551da` |
| On that server, two subscribes that run at once make two channels, and the connection keeps one | `before_59371_duplicate` | [#59371](https://github.com/rails/rails/pull/59371) | `command_order_test.rb`, second test | `01cd56551da` |

Each of these tests asserts the fixed behaviour. The JavaScript ones pass on `57a91c19de7` and fail on `961e845a168`, the first parent of the merge of #58698. The Ruby ones pass on `57a91c19de7` and fail on `01cd56551da`, the first parent of the merge of #59371. The third test of `out_of_order_server_test.mjs` is the ghost with a server written in JavaScript: no client closes it, so it fails on both.

Two findings are open. Both need `Subscriptions.subscribeCooldownInterval`, which is 0 unless an application sets it:

| Finding | Configurations | Design | Test |
|---|---|---|---|
| A subscription that waits for the cooldown, and another made once the cooldown ended and removed again: the guarantor retries forever, on any server | `cooldown_overlap` | `fix_cooldown_joins` | `cooldown_test.mjs` |
| On a server that runs commands out of order, a cooldown longer than the server takes turns #44652 back on: the confirmation finds a subscription that waits, and is ignored | `before_59371_cooldown_long` | `fix_idle_confirm` | `out_of_order_server_test.mjs`, second test |

Both tests assert what should hold, and fail on `57a91c19de7`.

For main, without the cooldown, every property holds (`main`). For a release up to 8.1, the ghost and the two channels stay whatever the client does: #59371 is what closes them.

## The model

### The code

The diagrams of this page are of the code, with its names. A participant is the page, the client, a thread of the server or the connection's `@subscriptions`; the step that breaks a property is in red, with the name of the property.

**The threads.** The client is one thread: a handler runs to its end. On the server nothing takes a lock: `@subscriptions` is a `Hash` that the commands of one connection read and write, and what keeps two of them apart is the executor they are posted to.

```mermaid
flowchart LR
  P["page<br/>subscriptions.create, subscription.unsubscribe"]
  C["JavaScript client, one thread<br/>Subscriptions, SubscriptionGuarantor,<br/>the timers of the guarantor and of the cooldown"]
  E["event loop thread of the server<br/>Socket#receive: send_async"]
  S[["@serial_executor, since #59371<br/>one task of the connection at a time, in order"]]
  W["worker pool, several threads<br/>Subscriptions#execute_command: add, remove"]
  X["streamer executor<br/>the callback of pubsub.subscribe:<br/>ensure_confirmation_sent"]
  H[("@subscriptions of the connection<br/>identifier => channel, no lock")]
  P --> C
  C -- "subscribe, unsubscribe" --> E
  E -- "posts each command" --> S
  S -- "runs on" --> W
  W -- "key?, []=, delete" --> H
  W -- "confirm_subscription,<br/>reject_subscription" --> C
  X -- "confirm_subscription" --> C
```

Before #59371 there is no `@serial_executor`: the event loop posts each command to the pool, and two commands of one connection run at once.

**The main flow** on current main: a page that replaces an element unsubscribes and subscribes again.

```mermaid
sequenceDiagram
  autonumber
  participant P as page
  participant C as client<br/>Subscriptions
  participant W as worker pool<br/>one command at a time
  participant H as @subscriptions
  P->>C: create A: state pending, guarantor.guarantee(identifier)
  C->>W: subscribe
  P->>C: A.unsubscribe: guarantor.forget(identifier)
  C->>W: unsubscribe
  P->>C: create B: state pending, guarantee
  C->>W: subscribe
  W->>H: add: key? is false, []= channel 1, subscribed
  W-->>C: confirm_subscription
  C->>C: confirmSubscription: B is pending, so B is subscribed,<br/>connected is called, guarantor.forget
  W->>H: remove: unsubscribed, delete
  W->>H: add: key? is false, []= channel 2, subscribed
  W-->>C: confirm_subscription
  C->>C: confirmSubscription: no subscription is pending, nothing is called
  Note over C,H: B is subscribed, and the server has channel 2
```

B is told that it is connected by the confirmation of A's subscribe, before the server has unsubscribed A; the model states this as what the code does. The second confirmation changes nothing.

**The state of a subscription** in the client, since #58698. `Subscriptions#subscribe` sends a command only from idle, and only when no other subscription of the identifier is pending or subscribed.

```mermaid
stateDiagram-v2
  [*] --> idle: create
  idle --> idle: a cooldown runs, the subscribe is postponed
  idle --> pending: subscribe is sent, or another subscription<br/>of the identifier is pending
  idle --> subscribed: another subscription of the identifier is subscribed
  pending --> subscribed: confirm_subscription
  pending --> idle: the socket closes, reset
  subscribed --> idle: the socket closes, reset
  pending --> [*]: unsubscribe, or reject_subscription
  subscribed --> [*]: unsubscribe, or reject_subscription
  idle --> [*]: unsubscribe
```

### Steps

A client step is one handler, whole: JavaScript runs one at a time. A server step is one read or write of `@subscriptions`, one callback of the channel, or one transmit; a thread of the pool may stop between two.

### Switches

| Constant | Pull request | `TRUE`, the code as it is | `FALSE` |
|---|---|---|---|
| `TracksState` | [#58698](https://github.com/rails/rails/pull/58698) | each subscription has a state, one subscribe is sent for an identifier, the guarantor watches identifiers, and `reset` clears all of it when the socket closes | every subscription sends its subscribe, a confirmation calls `connected` on every subscription of the identifier, and the guarantor watches subscriptions |
| `Ordered` | [#59371](https://github.com/rails/rails/pull/59371) | a thread takes a command once the one before has ended | any idle thread takes the next command |

`Cooldown` is `"none"` for the default, and `"timer"` for an application that sets `subscribeCooldownInterval`. `Timing` says when a timer of the client may fire: `"any"` is at any moment, so the interval may be shorter than the server takes, and `"executed"` is once the pool has run every command the client sent.

Three designs, none of them in rails/rails:

| Constant | Design |
|---|---|
| `Joins` | a subscribe that finds a postponed one for its identifier waits with it, also once the cooldown has ended |
| `IdleConfirm = "unsubscribe"` | a confirmation that finds only subscriptions that wait for the cooldown sends an unsubscribe, as the code does when it finds no subscription |
| `Cooldown = "ack"` with `Acks` | the server answers every unsubscribe ([#24874](https://github.com/rails/rails/issues/24874)), and the client holds its subscribes until every answer has come, with no timer |

`N` is the number of subscriptions and `Overlap` whether the page may hold two at once. `Defers` has the channel call `stream_from`, `Rejects` has the channel of some runs reject, `MaxDrops` and `MaxRetries` bound the reconnects and the guarantor's retries.

### Actions

| Action | Code |
|---|---|
| `Opens`, `Welcome` | `Connection.events.open`; the welcome message, `Subscriptions#reload` |
| `Create(s)`, `Remove(s)` | `Subscriptions#create`, `add` and `subscribe`; `Subscription#unsubscribe`, `Subscriptions#remove` and `unsubscribe` |
| `Deliver` | `Connection.events.message`: `confirmSubscription` and `connected`, `reject`, and the answer of the `"ack"` design |
| `CooldownEnds`, `PostponedFires` | the timer of `resetUnsubscribeCooldownLater`; the timer of `postponedSubscribes` |
| `Retry` | the interval of `SubscriptionGuarantor#startGuaranteeing` |
| `Drop` | the socket closes: `Connection.events.close` and `Subscriptions#reset`; the server's connection, its tasks and its subscriptions are gone |
| `Take(t)` | a thread of the pool starts `Socket#dispatch_websocket_message` |
| `AddCheck`, `AddSet`, `AddRun`, `AddConfirm` | `Subscriptions#add`: `subscriptions.key?`, `subscriptions[id_key] = subscription`, `subscribe_to_channel` with `subscribed`, `ensure_confirmation_sent` |
| `RejectDelete`, `RejectTx` | `reject_subscription`: `remove_subscription(self)`, `transmit_subscription_rejection` |
| `DeferredConfirm` | the callback `stream_from` gives `pubsub.subscribe` |
| `RemFind`, `RemUnsubscribe`, `RemDelete` | `Subscriptions#remove`: `find`, `unsubscribe_from_channel`, `subscriptions.delete(subscription.identifier)` |
| `AckTx` | the `"ack"` design: an answer to the unsubscribe |

### Properties

All are invariants. The first five are about a state where nothing is on its way: no command queued or running, no message unread, no confirmation deferred, no timer of the cooldown.

| Property | Meaning |
|---|---|
| `NoEndlessRetry` | while the guarantor retries, the server has no subscription for the identifier. With one, every subscribe it sends raises `AlreadySubscribedError`, and nothing answers |
| `NoGhost` | a subscription that was told it is connected is one the server has |
| `NoServerOnly` | the server has no subscription that the client has let go of |
| `AllConnected` | every subscription the page keeps was told it is connected |
| `NoLostChannel` | no channel whose `subscribed` ran is left that `@subscriptions` does not hold. Nothing unsubscribes such a channel until the socket closes |
| `ConnectedOnce` | `connected` is called once on a subscription, for one socket |
| `TypeOK` | the variables keep their types |

Eventual agreement, "the client is connected exactly when the server has the subscription", is `NoGhost`, `NoServerOnly` and `AllConnected` together.

## Configurations

Every configuration has two threads in the pool. "Everything" is `Defers`, `Rejects`, one reconnect and two retries.

### Current main

| Configuration | What it allows | Result |
|---|---|---|
| `main` | three subscriptions that may overlap, everything | holds, 59,622 states |
| `cooldown` | the same with the cooldown, where the page holds one subscription at a time | holds, 156,701 states |

### Open

| Configuration | What it allows | Result |
|---|---|---|
| `cooldown_overlap` | the cooldown, and three subscriptions that may overlap | `NoEndlessRetry` violated in 18 states |
| `before_59371_cooldown_long` | the server before #59371, and a cooldown longer than the server takes | `NoEndlessRetry` violated in 18 states |

### Replays

| Configuration | What it allows | Result |
|---|---|---|
| `before_58698` | the client before #58698, one subscription at a time, everything | `ConnectedOnce` violated in 22 states |
| `before_58698_overlap` | the client before #58698, two subscriptions that overlap | `NoEndlessRetry` violated in 13 states |
| `before_59371` | the server before #59371, current client, no cooldown; checks `NoGhost` | violated in 16 states |
| `before_59371_and_58698` | both before, one subscription at a time; checks `NoEndlessRetry` | violated in 16 states |
| `before_59371_duplicate` | the server before #59371, current client; checks `NoLostChannel` | violated in 16 states |
| `before_59371_cooldown` | the server before #59371, and a cooldown of any length; checks `NoGhost` | violated in 17 states |
| `before_59371_cooldown_long_no_ghost` | the server before #59371, a cooldown longer than the server takes, three subscriptions: every property but `NoEndlessRetry` and `NoLostChannel` | holds, 671,818 states |

### Designs that are not in rails/rails

| Configuration | What it allows | Result |
|---|---|---|
| `fix_cooldown_joins` | `cooldown_overlap` with `Joins`, everything | holds, 132,613 states |
| `fix_idle_confirm` | `before_59371_cooldown_long` with `IdleConfirm = "unsubscribe"` and `Joins`, three subscriptions: every property but `NoLostChannel` | holds, 465,944 states |
| `fix_ack` | the server before #59371 with the `"ack"` design and `IdleConfirm = "unsubscribe"`, timers at any moment: every property but `NoLostChannel` | holds, 250,765 states |
| `fix_ack_three` | the same with three subscriptions and two retries | holds, 501,691 states |
| `fix_ack_alone` | the `"ack"` design without `IdleConfirm` | `NoEndlessRetry` violated in 18 states |
| `fix_ack_in_order` | the `"ack"` design on main's server, everything | holds, 42,709 states |

`fix_ack_alone` and `cooldown_overlap` are what show these checks can fail: each is its design with one half taken out.

## Open findings

### With the cooldown, a subscribe sent while another waits

`cooldown_overlap`, on main's server. `Subscriptions#subscribe` postpones a subscribe while `pendingUnsubscribes[identifier]` is set, and sends one at once when it is not, also when a postponed subscribe of the same identifier still waits for its timer. The two timers have the same length and the second starts later, so there is a window between them.

```mermaid
sequenceDiagram
  autonumber
  participant P as page
  participant C as client<br/>Subscriptions
  participant W as worker pool
  participant H as @subscriptions
  P->>C: A.unsubscribe: pendingUnsubscribes[identifier], a timer
  P->>C: create B: postponedSubscribes[identifier], a later timer
  C->>C: the first timer: delete pendingUnsubscribes[identifier]
  P->>C: create C: nothing pending, so subscribe is sent
  C->>W: subscribe
  W->>H: add: []= channel 1
  W-->>C: confirm_subscription: C is subscribed
  P->>C: C.unsubscribe: B is of the identifier, so no unsubscribe is sent
  C->>C: the second timer: subscribe(B), B is pending, guarantee
  C->>W: subscribe
  W->>H: add: key? is true, AlreadySubscribedError
  rect rgb(255, 225, 225)
    Note over C,H: ✗ NoEndlessRetry: B is pending, the server has channel 1,<br/>and every retry raises the same error
  end
```

**Design.** `Joins`: a subscribe that finds `postponedSubscribes[identifier]` waits with it.

```diff
-    if (this.pendingUnsubscribes[identifier]) {
+    if (this.pendingUnsubscribes[identifier] || this.postponedSubscribes[identifier]) {
```

The timer deletes `postponedSubscribes[identifier]` before it calls `subscribe`, so its own subscribe is not held.

```mermaid
sequenceDiagram
  autonumber
  participant P as page
  participant C as client<br/>Subscriptions
  participant W as worker pool
  P->>C: A.unsubscribe: pendingUnsubscribes[identifier]
  P->>C: create B: postponedSubscribes[identifier]
  C->>C: the first timer: delete pendingUnsubscribes[identifier]
  P->>C: create C
  alt current main
    C->>W: subscribe, at once
  else with the design
    C->>C: postponedSubscribes[identifier] is set: C waits with B
    C->>C: the second timer: subscribe(B) sends, subscribe(C) is pending with it
    C->>W: one subscribe
    W-->>C: confirm_subscription: B and C are subscribed
  end
```

`fix_cooldown_joins` holds every property. `cooldown_test.mjs` fails on `57a91c19de7` and passes with the line above.

### With the cooldown, on a server that runs commands out of order

`before_59371_cooldown_long`. This is the server the cooldown is for. The page unsubscribes and subscribes again; the second subscription waits for the cooldown, so it is idle when the confirmation of the first subscribe arrives. `confirmSubscription` marks only pending subscriptions, and ignores this one.

```mermaid
sequenceDiagram
  autonumber
  participant P as page
  participant C as client<br/>Subscriptions
  participant T1 as worker thread 1
  participant T2 as worker thread 2
  participant H as @subscriptions
  P->>C: create A
  C->>T1: subscribe
  P->>C: A.unsubscribe: the cooldown starts
  C->>T2: unsubscribe
  P->>C: create B: postponed, B is idle
  T1->>H: add: key? is false
  T2->>H: remove: find is nil, nothing to do
  T1->>H: []= channel 1, subscribed
  T1-->>C: confirm_subscription
  C->>C: confirmSubscription: B is idle, the confirmation is ignored
  C->>C: the cooldown ends: subscribe(B), B is pending
  C->>T1: subscribe
  T1->>H: add: key? is true, the command does nothing
  rect rgb(255, 225, 225)
    Note over C,H: ✗ NoEndlessRetry: B is pending for ever, and the server has channel 1
  end
```

Without the cooldown the same commands leave B pending when the confirmation arrives, and B takes it: `before_59371` has no endless retry. The cooldown trades the ghost for this.

**Design.** `IdleConfirm = "unsubscribe"`: a confirmation that finds only idle subscriptions is of a subscribe sent before the unsubscribe, so the client sends the unsubscribe again, as it already does when it finds no subscription, and the postponed subscribe follows it.

```mermaid
sequenceDiagram
  autonumber
  participant C as client<br/>Subscriptions
  participant W as worker pool
  participant H as @subscriptions
  W-->>C: confirm_subscription, and B waits for the cooldown
  alt current main
    C->>C: ignored
    C->>W: the cooldown ends: subscribe
    W->>H: add: key? is true, nothing answers
  else with the design
    C->>W: unsubscribe, and the cooldown starts again
    W->>H: remove: delete channel 1
    C->>W: the cooldown ends: subscribe
    W->>H: add: []= channel 2
    W-->>C: confirm_subscription: B is subscribed
  end
```

`fix_idle_confirm` holds every property but `NoLostChannel`, with a cooldown longer than the server takes. With a shorter one the ghost of `before_59371_cooldown` stays: no interval is long enough for every server.

## Acknowledging unsubscribes

Whether an answer to every unsubscribe ([#24874](https://github.com/rails/rails/issues/24874)) makes the timer unnecessary, on a server that runs commands out of order.

- **The answer alone does not** (`fix_ack_alone`): the trace is the one of `before_59371_cooldown_long`, with the answer in place of the timer.
- **The answer and `IdleConfirm = "unsubscribe"` do**, for everything the client sees (`fix_ack`, `fix_ack_three`): no endless retry, no ghost, no subscription only the server has, every subscription connected, once, with the timers of the guarantor firing at any moment.
- **`NoLostChannel` stays violated**, as with every client: it is between two commands on the server, below.

```mermaid
sequenceDiagram
  autonumber
  participant P as page
  participant C as client<br/>Subscriptions
  participant W as worker pool, out of order
  participant H as @subscriptions
  P->>C: A.unsubscribe
  C->>W: unsubscribe
  P->>C: create B
  alt current main, no cooldown
    C->>W: subscribe, at once
    W->>H: add runs first: key? is true, nothing
    W->>H: remove: delete
    Note over C,H: ✗ NoGhost, once the confirmation of A's subscribe reaches B
  else with the design
    C->>C: an answer is awaited: B waits
    W->>H: remove: delete
    W-->>C: the answer
    C->>W: subscribe
    W->>H: add: []= channel 2
    W-->>C: confirm_subscription: B is subscribed
  end
```

It is a change of the protocol, in the server and the client, and it was not applied to Rails here. On main's server it changes nothing (`fix_ack_in_order` holds, as `main` does).

## Replays

### #58698: a second subscription to a confirmed identifier retried forever

`before_58698_overlap`. Every subscription sent its own subscribe, and the server confirms an identifier once.

```mermaid
sequenceDiagram
  autonumber
  participant P as page
  participant C as client<br/>Subscriptions
  participant W as worker pool
  participant H as @subscriptions
  P->>C: create A
  C->>W: subscribe
  W->>H: add: []= channel 1
  W-->>C: confirm_subscription: A is connected
  P->>C: create B
  alt before #35;58698
    C->>W: subscribe, guarantor.guarantee(B)
    W->>H: add: key? is true, AlreadySubscribedError
    rect rgb(255, 225, 225)
      Note over C,H: ✗ NoEndlessRetry: B is never connected, and a subscribe is sent every 500 ms
    end
  else since #35;58698
    C->>C: A is subscribed: B is subscribed, connected is called, nothing is sent
  end
```

### #58698: a subscription made after an unsubscribe was told twice that it is connected

`before_58698`, on main's server, with the commands of the main flow above. A confirmation called `connected` on every subscription of the identifier, so B got the confirmation of A's subscribe and then its own.

```mermaid
sequenceDiagram
  autonumber
  participant C as client<br/>Subscriptions
  participant W as worker pool
  C->>W: subscribe for A, unsubscribe, subscribe for B
  W-->>C: confirm_subscription, of the first subscribe
  C->>C: connected is called on B
  W-->>C: confirm_subscription, of the second
  alt before #35;58698
    rect rgb(255, 225, 225)
      Note over C,W: ✗ ConnectedOnce: connected is called on B again
    end
  else since #35;58698
    C->>C: B is subscribed already: nothing is called
  end
```

### #59371 and #58698: an unsubscribe that ran before its subscribe (#44652)

`before_59371_and_58698`.

```mermaid
sequenceDiagram
  autonumber
  participant P as page
  participant C as client<br/>Subscriptions
  participant T1 as worker thread 1
  participant T2 as worker thread 2
  participant H as @subscriptions
  P->>C: create A
  C->>T1: subscribe
  P->>C: A.unsubscribe
  C->>T2: unsubscribe
  T1->>H: add: key? is false
  T2->>H: remove: find is nil
  T1->>H: []= channel 1
  T1-->>C: confirm_subscription: no subscription, nothing is done
  P->>C: create B
  C->>T1: subscribe
  T1->>H: add: key? is true
  rect rgb(255, 225, 225)
    Note over C,H: ✗ NoEndlessRetry: B is never connected
  end
```

Since #58698 the confirmation that finds no subscription sends an unsubscribe, which removes channel 1, and B's subscribe is answered. Since #59371 the unsubscribe does not run before its subscribe.

### #59371: an unsubscribe that ran after the next subscribe

`before_59371`: the ghost, with the client as it is.

```mermaid
sequenceDiagram
  autonumber
  participant P as page
  participant C as client<br/>Subscriptions
  participant T1 as worker thread 1
  participant T2 as worker thread 2
  participant H as @subscriptions
  P->>C: A.unsubscribe
  C->>T1: unsubscribe
  P->>C: create B: pending
  C->>T2: subscribe
  T2->>H: add: key? is false, []= channel 1
  T1->>H: remove: find is channel 1, unsubscribed, delete
  T2->>T2: subscribed
  T2-->>C: confirm_subscription: B is subscribed
  rect rgb(255, 225, 225)
    Note over C,H: ✗ NoGhost: B was told it is connected, and @subscriptions is empty
  end
```

The first test of `command_order_test.rb` is this on the real `Server::Socket`, with the subscribe of A still in `subscribed` when the other two commands arrive.

### #59371: two subscribes at once

`before_59371_duplicate`. The client sends a second subscribe for an identifier when the guarantor retries after 500 ms, and when the welcome arrives while a subscribe sent on the open socket is unanswered.

```mermaid
sequenceDiagram
  autonumber
  participant C as client<br/>Subscriptions
  participant T1 as worker thread 1
  participant T2 as worker thread 2
  participant H as @subscriptions
  C->>T1: subscribe
  C->>T2: subscribe, again
  T1->>H: add: key? is false
  T2->>H: add: key? is false
  T1->>H: []= channel 1, subscribed
  T2->>H: []= channel 2, subscribed
  rect rgb(255, 225, 225)
    Note over T1,H: ✗ NoLostChannel: channel 1 streams, and nothing unsubscribes it<br/>until the socket closes
  end
```

The model reaches the same state a second way: an unsubscribe whose `unsubscribed` runs before the `subscribed` of the subscribe it follows.

## The tests

The JavaScript tests load the client from the source of a rails/rails checkout, with Node and nothing else. `harness.mjs` gives them a WebSocket that is an object of the test and the server's side of one connection, which the test steps command by command, or step by step as two threads would.

```sh
RAILS=<rails/rails checkout> node --test action_cable/client/
```

| Test | `57a91c19de7` | `961e845a168` |
|---|---|---|
| `in_order_server_test.mjs`, both | pass | fail |
| `out_of_order_server_test.mjs`, first: #44652 | passes | fails |
| `out_of_order_server_test.mjs`, second: the cooldown, open | fails | passes, having no cooldown |
| `out_of_order_server_test.mjs`, third: the ghost | fails | fails |
| `cooldown_test.mjs`, open | fails | fails, on its second assertion, having no cooldown |

With the two client designs applied to `57a91c19de7`, every test passes but the ghost.

`command_order_test.rb` runs as the Action Cable tests of the top-level README do. Both tests pass on `57a91c19de7` and on `bac9db48d2e`, and fail on `01cd56551da`, three runs each.

## Not modelled

- **More than one identifier.** The guarantor's timer and `reset` are shared by all of them; the cooldown's timers are per identifier.
- **`perform` and broadcasts.** A message for a subscription the server does not have raises there; the model stops at the subscription.
- **A channel that raises** in `subscribed` or `unsubscribed`, and `ChannelNotFound`.
- **The connection monitor,** its reconnect delays and `Connection#reopen`. A close is one step, and the next socket starts with an empty server: commands of the old socket that still run on the server are not followed.
- **Time.** A timer fires at any moment, or once the server has run every command; no two intervals are compared, so "the guarantor fires before the cooldown" is allowed everywhere.
- **More than two threads** of the pool, and more than three subscriptions.
- **The pub/sub** behind `stream_from`: [`action_cable/pubsub`](../pubsub/README.md) is that model. Here the deferred confirmation is one step, sent at any moment.
- **Liveness.** `NoEndlessRetry` is an invariant about the state the retries start from, not a temporal property.
