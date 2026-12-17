# `action_cable/client`

The subscriptions of the Action Cable JavaScript client against the commands of one connection on the server, as of rails/rails `bf2834b342d`, the merge of [#60688](https://github.com/rails/rails/pull/60688): `Subscriptions`, `SubscriptionGuarantor` and `Connection` of the client, and `Connection::Subscriptions`, `Channel::Base`, `Server::Socket` and its `MessageBuffer` on the server. "Current main" below means that commit.

A page creates up to three subscriptions to one identifier and removes any of them at any moment, also from inside a `rejected`, `connected`, `received` or `disconnected` callback of another. The channel may confirm later, from `stream_from`, or reject; the socket may close and open again; the guarantor sends its subscribe again.

The server is modelled twice. Main runs one connection's commands in order, since [#59371](https://github.com/rails/rails/pull/59371). That pull request is in no release and is not backported: every release up to 8.1 runs each command as a task of the worker pool, two at once on two threads. The `before_59371*` configurations are that server.

## Findings

| Finding | Configurations | Fix | Test | Fails on |
|---|---|---|---|---|
| A second subscription to a confirmed identifier is never connected, and the guarantor retries forever | `before_58698_overlap` | [#58698](https://github.com/rails/rails/pull/58698) | `in_order_server_test.mjs`, first test | `961e845a168` |
| A subscription made after an unsubscribe takes the confirmation of the subscribe before it, and is told twice that it is connected | `before_58698` | [#58698](https://github.com/rails/rails/pull/58698) | `in_order_server_test.mjs`, second test | `961e845a168` |
| With the cooldown, a subscription that waits for it is never connected once another was made after the cooldown ended and removed again | `before_60631` | [#60631](https://github.com/rails/rails/pull/60631) | `cooldown_test.mjs` | `13f677740e2` |
| On a server that runs commands out of order, an unsubscribe that runs before its subscribe leaves the next subscription pending forever ([#44652](https://github.com/rails/rails/issues/44652)) | `before_59371_and_58698` | [#58698](https://github.com/rails/rails/pull/58698) for the client, [#59371](https://github.com/rails/rails/pull/59371) for the server | `out_of_order_server_test.mjs`, first test | `961e845a168` |
| On that server, an unsubscribe that runs after the next subscribe leaves a subscription that was told it is connected, and that the server does not have: a ghost | `before_59371`, `before_59371_cooldown` | [#59371](https://github.com/rails/rails/pull/59371) | `command_order_test.rb`, first test; `out_of_order_server_test.mjs`, third test | `01cd56551da` |
| On that server, two subscribes that run at once make two channels, and the connection keeps one | `before_59371_duplicate` | [#59371](https://github.com/rails/rails/pull/59371) | `command_order_test.rb`, second test | `01cd56551da` |
| On that server, a retry confirms before the first subscribe sends its rejection, leaving a channel only the server has | `before_59371_rejection` | [#59371](https://github.com/rails/rails/pull/59371) | `command_order_test.rb`, third test | `01cd56551da` |
| A command that arrives while `Socket#handle_open` posts the buffered ones runs before commands the client sent earlier. An unsubscribe and a subscribe swap, and the client keeps a ghost, on main's server | `before_60649` | [#60649](https://github.com/rails/rails/pull/60649) | `open_buffer_test.rb`, first test | `8414acd9856` |
| A command that arrives as `handle_open` ends is buffered once the buffer was emptied, and never runs | `before_60649_stuck` | [#60649](https://github.com/rails/rails/pull/60649) | `open_buffer_test.rb`, second test | `8414acd9856` |
| A subscription made from a `rejected` callback while a sibling of the identifier is still to be rejected stays pending, with no subscribe sent and nothing retrying | `before_60633` | [#60633](https://github.com/rails/rails/pull/60633) | `rejected_callback_test.mjs` | `17e0ede56b1` |
| A callback that unsubscribes a sibling leaves it on the list still to be notified. A `connected` that replaces the socket leaves the next subscription on the list too, though it is idle | `before_60671`, `before_60671_rejected`, `before_60671_received`, `before_60671_disconnected`, `before_60671_reset` | [#60671](https://github.com/rails/rails/pull/60671) | `connected_callback_test.mjs`, `sibling_callback_test.mjs` | `734da2e653b` |
| With the cooldown, a rejection reaches a waiting subscription before its subscribe is sent | `before_60688_rejection` | [#60688](https://github.com/rails/rails/pull/60688) | `stale_rejection_test.mjs` | `ababcb46789` |
| On an out-of-order server, an ignored confirmation leaves a waiting subscription retrying forever | `before_60688_confirmation` | [#60688](https://github.com/rails/rails/pull/60688) | `out_of_order_server_test.mjs`, second test | `ababcb46789` |
| If cleanup renews the cooldown but not the postponed timer, a waiting subscribe needs a second interval | `before_60688_timer` | [#60688](https://github.com/rails/rails/pull/60688) | `postponed_timer_test.mjs`, both tests | `ababcb46789` |

Rails found the first `rejected` bug in review of #60633. The model had treated a client handler as one step that never called the page. Giving each callback its own step let the model find the sibling notification bug fixed in #60671.

These tests assert the fixed behaviour and fail on the first parent of the merge of each fix, listed in the last column. The third test of `out_of_order_server_test.mjs` is the ghost with a server written in JavaScript: no client closes it, so it fails on every client.

On main, the checked properties of the commands, guarantor and callbacks hold. The checks vary the cooldown and `MessageBuffer` and let callbacks create and remove subscriptions. For a release up to 8.1, the ghost and the two channels stay whatever the client does: #59371 is what closes them, and it is not backported.

## The model

### The code

The diagrams of this page are of the code, with its names. A participant is the page, the client, a thread of the server or the connection's `@subscriptions`; the step that breaks a property is in red, with the name of the property.

**The threads.** The client is one thread: a handler runs to its end. On the server, but for `MessageBuffer`, nothing takes a lock: `@subscriptions` is a `Hash` that the commands of one connection read and write, and what keeps two of them apart is the executor they are posted to.

```mermaid
flowchart LR
  P["page<br/>subscriptions.create, subscription.unsubscribe"]
  C["JavaScript client, one thread<br/>Subscriptions, SubscriptionGuarantor,<br/>the timers of the guarantor and of the cooldown"]
  E["event loop thread of the server<br/>Socket#on_message: MessageBuffer#append,<br/>which buffers until handle_open, then send_async"]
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

`MessageBuffer` has a lock since #60649. The event loop thread calls `append`, and a thread of the pool calls `process!` from `Socket#handle_open`; each runs under the lock, and both read and write `@processing` and `@buffered_messages`.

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

B is told that it is connected by the confirmation of A's subscribe, before the server has unsubscribed A, and has no subscription on the server between steps 11 and 12; the model states this as what the code does. The second confirmation changes nothing.

**The state of a subscription** in the client, since #58698, with the `rejected` mark since #60671. `Subscriptions#subscribe` sends a command only from idle, and only when no other subscription of the identifier is pending or subscribed.

```mermaid
stateDiagram-v2
  [*] --> idle: create
  idle --> idle: a cooldown runs, the subscribe is postponed
  idle --> pending: subscribe is sent, or another subscription<br/>of the identifier is pending
  idle --> subscribed: another subscription of the identifier is subscribed
  pending --> subscribed: confirm_subscription
  pending --> idle: the socket closes, reset
  subscribed --> idle: the socket closes, reset
  pending --> [*]: unsubscribe
  subscribed --> [*]: unsubscribe
  idle --> [*]: unsubscribe
  pending --> rejected: reject_subscription forgets and marks
  subscribed --> rejected: reject_subscription forgets and marks
  idle --> rejected: reject_subscription without FilterIdle
  idle --> idle: reject_subscription skips it since #60688
  idle --> idle: all-idle confirmation sends cleanup and renews the cooldown
  rejected --> [*]: unsubscribe clears the mark
```

### Steps

A client step is one handler, whole, but for the callbacks it calls: JavaScript runs one at a time. A handler that calls the page for each of several subscriptions takes one step per callback. The first runs in the step that takes the list. Between callbacks the page may call `create` and `unsubscribe`, which are steps of their own. With `Fanout` it may also replace the socket from `connected`. No other event or timer of the client runs in between. A subscription that was rejected may still be unsubscribed by the page, once, from a callback or later: `Subscriptions#remove` then sends an unsubscribe when no subscription of the identifier is left. A server step is one read or write of `@subscriptions`, of `@processing` or of `@buffered_messages`, one callback of the channel, or one transmit; a thread may stop between two.

One client step is two handlers: a subscription that joins a subscribed one is told that it is connected from a timer of 0 ms, and the model calls `connected` in the step that marks it. In the code a subscription removed or reset to idle in between is not told at all. The model does not check that interval.

### Switches

| Constant | Pull request | `TRUE`, the code as it is | `FALSE` |
|---|---|---|---|
| `TracksState` | [#58698](https://github.com/rails/rails/pull/58698) | each subscription has a state, one subscribe is sent for an identifier, the guarantor watches identifiers, and `reset` clears all of it when the socket closes | every subscription sends its subscribe, a confirmation calls `connected` on every subscription of the identifier, and the guarantor watches subscriptions |
| `Ordered` | [#59371](https://github.com/rails/rails/pull/59371) | a thread takes a command once the one before has ended | any idle thread takes the next command |
| `Joins` | [#60631](https://github.com/rails/rails/pull/60631) | with the cooldown, a subscribe that finds a postponed one for its identifier waits with it, also once the cooldown has ended | it is sent at once |
| `ForgetsFirst` | [#60633](https://github.com/rails/rails/pull/60633) | `reject` forgets every subscription of the identifier, then notifies each `rejected` | it forgets one and notifies it, then the next |
| `BufferLocked` | [#60649](https://github.com/rails/rails/pull/60649) | `MessageBuffer#append` and `#process!` each run under one lock | `append` reads `@processing` and then posts or buffers, and `process!` sets it and then posts the buffered commands, each a step of its own |
| `NotifiesLive` | [#60671](https://github.com/rails/rails/pull/60671) | check registration at each callback, also the subscribed state for `connected`; for `rejected` check a mark left by `reject` instead of registration | notify each subscription on the list taken before the first callback |
| `FilterIdle` | [#60688](https://github.com/rails/rails/pull/60688) | `reject` skips idle subscriptions and returns before forgetting the guarantee if none remain to reject | reject every match |
| `IdleConfirm` | [#60688](https://github.com/rails/rails/pull/60688) | `"unsubscribe"`: send cleanup when every match is idle, including an empty list | `"ignore"`: send cleanup only for an empty list |
| `Reschedules` | [#60688](https://github.com/rails/rails/pull/60688) | when an unsubscribe renews the cooldown, move a waiting subscribe to the new deadline, or send it now if the interval dropped to zero | leave the postponed timer where it was |

`Cooldown` is `"none"` for the default, and `"timer"` for an application that sets `subscribeCooldownInterval`. With `"lower"` the interval drops to zero just before the first unsubscribe that finds a postponed timer and stays zero. `Timing` says when a timer of the client may fire, the two of the cooldown and the guarantor's: `"any"` is at any moment consistent with the order of the two cooldown timers, so the interval may be shorter than the server takes, and `"executed"` is once the server has run every command the client sent.

The design not in rails/rails is `Cooldown = "ack"` with `Acks`: the server answers every unsubscribe ([#24874](https://github.com/rails/rails/issues/24874)), and the client holds its subscribes until every answer has come, with no timer.

`Fanout` adds the callbacks of `received` and `disconnected` and the replacement of a socket from `connected`. Without it only confirmations and rejections call back into the page.

`N` is the number of subscriptions and `Overlap` whether the page may hold two at once. `Buffers` has the `MessageBuffer`; without it the open is one step, and no command arrives while `handle_open` runs. `Defers` lets the channel call `stream_from`. With `Rejects = "any"` each `subscribed` may reject independently, including on a retry. `"never"` rules out rejection and `"fixed"` keeps the earlier check in which a channel either always rejects or never does. `MaxDrops` and `MaxRetries` bound the reconnects and the guarantor's retries.

### Actions

| Action | Code |
|---|---|
| `Opens`, `Welcome` | `Connection.events.open`; the welcome message, `Subscriptions#reload` |
| `Create(s)`, `Remove(s)` | `Subscriptions#create`, `add` and `subscribe`; `Subscription#unsubscribe`, `Subscriptions#remove` and `unsubscribe` |
| `Deliver` | `Connection.events.message`: `confirmSubscription` and the first `connected`, `reject` and its first `rejected`, and the answer of the `"ack"` design |
| `Receive` | a data message: `notify(identifier, "received", message)` and the first `received` |
| `NotifyNext` | the next subscription of the list taken by the handler; before #60633 also its `forget` in `reject` |
| `CooldownEnds`, `PostponedFires` | the timer of `resetUnsubscribeCooldownLater`; the timer of `postponeSubscribes`, which calls `subscribeAll` |
| `Retry` | the interval of `SubscriptionGuarantor#startGuaranteeing` |
| `Drop`, `FinishClose` | `Connection.events.close`: with `Fanout`, the first `disconnected` and, after the last, `Subscriptions#reset` in `finally`. Without it, reset at once. A `Drop` inside `connected` is `disconnect` then `connect`: `Connection#open` resets without calling `disconnected` |
| `AppendLocked` | `MessageBuffer#append` on the event loop thread, under the lock: `processing?`, then `receive`, which posts the command, or `buffer` |
| `AppendReads`, `AppendActs` | the same before #60649, in two steps |
| `OpenWelcomes`, `OpenProcesses`, `OpenDrains` | `Socket#handle_open` on a thread of the pool: `@connection.handle_open`, which sends the welcome; `process!`, which under the lock sets `@processing` and posts the buffered commands; before #60649, each `receive buffered_messages.shift` was a step of its own |
| `Take(t)` | a thread of the pool starts `Socket#dispatch_websocket_message` |
| `AddCheck`, `AddSet`, `AddRun`, `AddConfirm` | `Subscriptions#add`: `subscriptions.key?`, `subscriptions[id_key] = subscription`, `subscribe_to_channel` with `subscribed`, `ensure_confirmation_sent` |
| `RejectDelete`, `RejectTx` | `reject_subscription`: `remove_subscription(self)`, `transmit_subscription_rejection` |
| `DeferredConfirm` | the callback `stream_from` gives `pubsub.subscribe` |
| `RemFind`, `RemUnsubscribe`, `RemDelete` | `Subscriptions#remove`: `find`, `unsubscribe_from_channel`, `subscriptions.delete(subscription.identifier)` |
| `AckTx` | the `"ack"` design: an answer to the unsubscribe |

### Properties

All are invariants. Two states are named in them. The connection is *settled* when nothing is on its way: no command buffered on its way, queued or running, no message unread or being handled, no confirmation deferred, no timer of the cooldown. It is *quiet* when it is settled and the guarantor has nothing to send again.

| Property | Meaning |
|---|---|
| `NoEndlessRetry` | settled, while the guarantor retries, the server has no subscription for the identifier. With one, every subscribe it sends raises `AlreadySubscribedError`, and nothing answers |
| `NoGhost` | quiet, a subscription that was told it is connected is one the server has |
| `NoServerOnly` | quiet, the server has no subscription that the client has let go of |
| `AllConnected` | quiet, every subscription the page keeps was told it is connected |
| `NoLostChannel` | settled, no channel whose `subscribed` ran is left that `@subscriptions` does not hold. Nothing unsubscribes such a channel until the socket closes |
| `PendingIsCovered` | outside a handler that has callbacks still to call, a subscription that is pending has the guarantor watching its identifier. The client calls `guarantee` with every subscribe it sends, and forgets the identifier only once it is answered, so this is "a subscribe on its way, or the guarantor sending one again". Without it nothing sends a subscribe before the next reconnect |
| `IdleIsCovered` | after the welcome, a live idle subscription still has a postponed subscribe |
| `RejectedOnlyAfterOwnSubscribe` | when each `rejected` runs, that subscription had sent or joined a subscribe on this socket before `reject` forgot it. The handler remembers which recipients were idle before the state was overwritten |
| `PostponedWithinCooldown` | on a ready socket, a subscribe already waiting when an unsubscribe renews the cooldown needs no later timer when that cooldown ends. The timer due alongside it sends one subscribe |
| `ConnectedOnce` | `connected` is called once on a subscription, for one socket |
| `NoConnectedAfterUnsubscribe` | `connected` is not called on a subscription the page has unsubscribed |
| `NoRejectedAfterUnsubscribe`, `NoReceivedAfterUnsubscribe`, `NoDisconnectedAfterUnsubscribe` | likewise for `rejected`, `received` and `disconnected`; forgetting for rejection alone is not an unsubscribe by the page |
| `ConnectedOnlySubscribed` | a registered subscription told it is connected since the last reset is subscribed |
| `NoStuckCommand` | once `handle_open` has ended, no command is left in `@buffered_messages` |
| `TypeOK` | the variables keep their types |

Eventual agreement, "the client is connected exactly when the server has the subscription", is `NoGhost`, `NoServerOnly` and `AllConnected` together, and they say it of a quiet connection only. A connection whose guarantor retries forever is never quiet, so they say nothing of it: there `NoEndlessRetry` is the property, and a configuration that leaves it out, as `before_59371_cooldown_long_no_ghost` does, shows agreement only where the retries end.

## Configurations

Every configuration has two threads in the pool. "Everything" is `Defers`, `Rejects = "any"`, one reconnect and two retries. The tables give manyan's trace lengths. In the earlier TLC checks, the traces have one more state for `before_60671_disconnected`, `before_60649_stuck` and `before_59371_rejection`.

### Current main

| Configuration | What it allows | Result |
|---|---|---|
| `main` | three subscriptions that may overlap, everything, and `Fanout` | holds, 348,413 states |
| `main_buffers` | `main` with `Buffers`, one retry and `NoStuckCommand` | holds, 333,192 states |
| `cooldown` | `main` with the cooldown | holds, 547,903 states |
| `cooldown_lower` | `cooldown` with the interval dropping to zero, one retry | holds, 244,454 states |
| `cooldown_buffers` | `cooldown` with `Buffers` and no retries | holds, 146,319 states |

These check the commands, guarantor, callback properties, `IdleIsCovered` and `RejectedOnlyAfterOwnSubscribe`. The three cooldown configurations also check `PostponedWithinCooldown`. Without `Buffers` every command arrives once `handle_open` has ended.

### Current client on the server before #59371

| Configuration | What it allows | Result |
|---|---|---|
| `cooldown_unordered` | long cooldown, fixed rejection decision and one retry; omits `NoLostChannel` | holds, 570,393 states |
| `cooldown_unordered_mixed` | the same with two subscriptions and independent rejection decisions; also omits `NoServerOnly` and `NoEndlessRetry` | holds, 214,949 states |

### Replays

The three `before_60688_*` configurations each check a different part of the fix. The timer replay keeps the cleanup on: there is no renewal to reschedule without it.

`NotifiesLive` is off before #60671, and in the replays without subscription state (#58698) or without forgetting every subscription before rejection (#60633). `before_58698` keeps the fixed rejection decision to reach `ConnectedOnce`: otherwise a rejection followed by a confirmation on an empty list violates `NoServerOnly` first. That client sends no cleanup.

| Configuration | What it allows | Result |
|---|---|---|
| `before_60688_rejection` | `cooldown` before the fix, without the deadline check | `RejectedOnlyAfterOwnSubscribe` violated in 13 states |
| `before_60688_confirmation` | the server before #59371, fixed rejection decision and a cooldown longer than the server takes, client before #60688 | `NoEndlessRetry` violated in 18 states |
| `before_60688_timer` | `cooldown` without rescheduling | `PostponedWithinCooldown` violated in 14 states |
| `before_60671` | two subscriptions that may overlap, no deferred confirmation, rejection or reconnect; checks `NoConnectedAfterUnsubscribe` | violated in 13 states |
| `before_60671_rejected` | two subscriptions and rejection; `NoRejectedAfterUnsubscribe` | violated in 14 states |
| `before_60671_received` | two subscriptions and a data message; `NoReceivedAfterUnsubscribe` | violated in 12 states |
| `before_60671_disconnected` | two subscriptions and a close; `NoDisconnectedAfterUnsubscribe` | violated in 7 states |
| `before_60671_reset` | two subscriptions and a socket replaced in `connected`; `ConnectedOnlySubscribed` | violated in 13 states |
| `before_60633` | three subscriptions that may overlap, rejections, one retry, without `ForgetsFirst`; checks `PendingIsCovered` | violated in 14 states |
| `before_60649` | two subscriptions that may overlap, no cooldown, `Buffers` without the lock; checks `NoGhost` | violated in 24 states |
| `before_60649_stuck` | the same; checks `NoStuckCommand` | violated in 8 states |
| `before_60631` | the cooldown and three subscriptions that may overlap, without `Joins` | `NoEndlessRetry` violated in 18 states |
| `before_58698` | the client before #58698, one subscription at a time, everything but with a fixed rejection decision | `ConnectedOnce` violated in 22 states |
| `before_58698_overlap` | the client before #58698, two subscriptions that overlap; checks `NoEndlessRetry` | violated in 13 states |
| `before_59371` | the server before #59371, current client, no cooldown; checks `NoGhost` | violated in 16 states |
| `before_59371_and_58698` | both before, one subscription at a time; checks `NoEndlessRetry` | violated in 16 states |
| `before_59371_duplicate` | the server before #59371, current client; checks `NoLostChannel` | violated in 16 states |
| `before_59371_rejection` | the server before #59371, one subscription, a duplicate subscribe and independent decisions; checks `NoServerOnly` | violated in 17 states |
| `before_59371_cooldown` | the server before #59371, and a cooldown of any length; checks `NoGhost` | violated in 17 states |
| `before_59371_cooldown_long_no_ghost` | the server before #59371, a cooldown longer than the server takes, three subscriptions, fixed rejection decision, client before #60688: also leaves out `NoEndlessRetry` and `NoLostChannel` | holds, 577,901 states |

### Partial fixes and designs

| Configuration | What it allows | Result |
|---|---|---|
| `idle_filter_only` | `before_60688_rejection` with the idle filter alone | holds, 566,610 states |
| `idle_cleanup_only` | `before_60688_confirmation` with cleanup alone, three subscriptions | holds, 609,961 states |
| `cooldown_without_reschedule` | `before_60688_timer` without the deadline check | holds, 577,626 states |
| `fix_ack` | the server before #59371 with the `"ack"` design and `IdleConfirm = "unsubscribe"`, timers at any moment, two subscriptions, deferred confirmations, fixed rejection decision and a reconnect: also leaves out `NoLostChannel` | holds, 267,249 states |
| `fix_ack_three` | the same with three subscriptions and two retries, and without deferred confirmations, rejections and reconnects | holds, 513,682 states |
| `fix_ack_alone` | the `"ack"` design without `IdleConfirm` | `NoEndlessRetry` violated in 18 states |
| `fix_ack_in_order` | the `"ack"` design on main's server and client, everything | holds, 228,686 states |

## Replays

[#60688](https://github.com/rails/rails/pull/60688) carries William T. Nelson's stale-response fix (`d649c6a8e04`) from [#60670](https://github.com/rails/rails/pull/60670), which closed unmerged, and extracts helpers for postponing subscribes, retrying them and clearing timers. The first-parent JavaScript diff is just those two commits in `subscriptions.js`. The helpers keep the order of the commands and timers, so the model needs no new steps. The only other change in `actioncable/app/javascript` or `actioncable/lib` since `7e7389cdaaa` is a type annotation on `Server::Base#allow_request_origin?` ([#60681](https://github.com/rails/rails/pull/60681)).

### #60688: a rejection before the subscribe

`before_60688_rejection`. The page replaces A with B for the same identifier, with the cooldown set. The rejection of A is not an answer to B: the client has not sent B's subscribe. Before the fix the page saw `B.rejected()`, and the timer later found nothing to send. This needs no reordering on the server.

```mermaid
sequenceDiagram
  autonumber
  participant P as page
  participant C as Subscriptions
  participant G as SubscriptionGuarantor
  participant W as server, in order
  P->>C: create A
  C->>W: subscribe A
  P->>C: A.unsubscribe
  C->>G: forget identifier
  C->>W: unsubscribe, cooldown starts
  P->>C: create B, postponed and idle
  W-->>C: reject_subscription for A
  alt before #35;60688
    C->>C: forget B, mark rejected
    rect rgb(255, 225, 225)
      C->>P: B.rejected()
      Note over P,C: ✗ RejectedOnlyAfterOwnSubscribe, B never sent
    end
  else since #35;60688
    C->>C: no non-idle matches, return before forget
    C->>W: postponed timer after cooldown, subscribe B
    C->>G: guarantee identifier
    W-->>C: confirm_subscription
    C->>G: forget identifier
    C->>P: B.connected()
  end
```

**Fix.** Filter first, then keep both loops of #60671: forget and mark every selected subscription before any callback, and check its mark again at its turn. A callback may still remove a sibling or create another subscription. An idle B keeps its timer (`IdleIsCovered`), not a guarantee for A. Once sent it is pending and guaranteed (`PendingIsCovered`).

The filter alone suffices for this property on the ordered server (`idle_filter_only`). Cleanup alone still rejects B in 13 states; checked once without `RejectedOnlyAfterOwnSubscribe`, it holds the remaining properties in 669,126 states. Neither change identifies the command a reply belongs to: once B has sent or joined a subscribe, it can take A's reply. The protocol names only the identifier.

### #60688: a confirmation before the subscribe

`before_60688_confirmation`, on the server the cooldown is for. The page unsubscribes and subscribes again; B is idle when A's confirmation arrives. Before #60688, `confirmSubscription` ignored it. On the ordered server the original unsubscribe runs after A's subscribe and removes the channel anyway. Flipping only `Ordered` in this replay holds in 7,566 states; the endless retry needs the out-of-order server.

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

Without the cooldown, B is pending when this confirmation arrives and takes it, so this trace has no endless retry. A rejection that arrives after a retry confirmed can still leave the next subscribe retrying forever, even without a cooldown (`before_59371_rejection`).

**Fix.** `IdleConfirm = "unsubscribe"`: a confirmation that finds only idle subscriptions is of a subscribe sent before the unsubscribe, so the client sends the unsubscribe again, as it already does when it finds no subscription, and the postponed subscribe follows it.

```mermaid
sequenceDiagram
  autonumber
  participant C as client<br/>Subscriptions
  participant W as worker pool
  participant H as @subscriptions
  W-->>C: confirm_subscription, and B waits for the cooldown
  alt before #35;60688
    C->>C: ignored
    C->>W: the cooldown ends: subscribe
    W->>H: add: key? is true, nothing answers
  else since #35;60688
    C->>W: unsubscribe, and the cooldown starts again
    W->>H: remove: delete channel 1
    C->>W: the cooldown ends: subscribe
    W->>H: add: []= channel 2
    W-->>C: confirm_subscription: B is subscribed
  end
```

`idle_cleanup_only` and `cooldown_unordered` hold the checked command and guarantor properties with a cooldown longer than the server takes and a fixed rejection decision; neither checks `NoLostChannel`. With changing decisions, even a long cooldown does not order two subscribes: see `before_59371_rejection`. With a shorter cooldown the ghost of `before_59371_cooldown` stays: no interval is long enough for every server.

### #60688: a second wait after cleanup

`before_60688_timer`, on the ordered server, with the new cleanup but the old timer reset. The cleanup restarts the cooldown while B's timer still runs. When that timer fires, it deletes its entry and calls `subscribe`. Seeing `pendingUnsubscribes`, it postpones again. This is safe (`cooldown_without_reschedule`) but late. A check only at a quiet connection misses the extra wait.

```mermaid
sequenceDiagram
  participant W as server
  participant C as Subscriptions
  participant T as timers
  C->>T: B postponed until 50 ms
  W-->>C: at 25 ms, stale confirmation for A
  C->>W: every match idle, cleanup unsubscribe
  alt without rescheduling
    C->>T: renew cooldown until 75 ms
    T->>C: 50 ms, delete postponed entry and call subscribe
    C->>T: cooldown still runs, postpone until 100 ms
    rect rgb(255, 225, 225)
      T->>C: 75 ms, delete pending unsubscribe
      Note over C,T: ✗ PostponedWithinCooldown, B still waits
    end
    C->>W: 100 ms, subscribe B
  else since #35;60688
    C->>T: cancel both timers, set cooldown then postponed timer
    T->>C: 75 ms, delete pending unsubscribe
    T->>C: 75 ms, delete postponed entry and call subscribe
    C->>W: subscribe B, guaranteed
  else since #35;60688, with interval lowered to zero
    C->>T: cancel both timers
    C->>W: subscribe B now, guaranteed
  end
```

**Fix.** `resetUnsubscribeCooldownLater` clears both timers. If the interval is positive it sets the cooldown timer first, then postpones again if a timer was cleared and subscriptions remain. The two timers are due together (`Renew` records the cooldown timer first). If the interval is now zero it instead calls `subscribeAll` immediately when it cleared a postponed timer. Removing the last subscription cancels any postponed timer without replacing it.

The times are from `postponed_timer_test.mjs` with Node's clock, not wall-clock guarantees. The bound is for B **already waiting at renewal**. B created later can start a full interval of its own. The model checks which timer is due and what its handler sends, not when the browser runs a due task or the server replies.

Two changes to `cooldown`, checked once:

- Forget the guarantee even when the filter returns nothing: all properties still hold in 547,903 states. Once ready, an all-idle or empty list never has a guarantee, and idle and non-idle subscriptions never coexist for this identifier. The early return avoids a redundant call.
- Replace `every` with `some`: `NoServerOnly` fails in 17 states. A subscribe sent before the welcome is repeated by `reload`. The first rejects and clears the list, the second confirms. On an empty list `some` is false and the server keeps the channel.

### #60671: a callback that unsubscribed a sibling or replaced the socket

`before_60671`, on main's server. Two subscriptions of an identifier wait for one subscribe. Its confirmation marks both subscribed, and the handler then calls `connected` on each, from the list `confirmSubscription` returned. The first one's callback unsubscribes the second: `forget` takes it out of `subscriptions` and makes it idle, and sends nothing, the first being still there. Before #60671, the handler went on with the list and called `connected` on the second.

```mermaid
sequenceDiagram
  autonumber
  participant P as page
  participant C as client<br/>Connection, Subscriptions
  participant W as worker pool
  P->>C: create A: pending, subscribe
  C->>W: subscribe
  P->>C: create B: A is pending, so B is pending
  W-->>C: confirm_subscription
  C->>C: confirmSubscription: A and B are subscribed, [A, B] is returned
  C->>P: A.connected
  P->>C: B.unsubscribe: forget B, which is idle, nothing is sent
  C->>P: B.connected
  rect rgb(255, 225, 225)
    Note over C,P: ✗ NoConnectedAfterUnsubscribe: B was unsubscribed, and is told it is connected
  end
```

What the page sees: a subscription it let go of runs its `connected`, which commonly calls `perform` or starts work on the page. A `perform` goes out under the identifier, which the server still has for A, so it runs as A's. The subscription that joins a subscribed one gets its `connected` from a timer of 0 ms that already checked that it was still subscribed; before #60671 the confirmation did not. `rejected` and `received`, and `disconnected` from `notifyAll`, also take a list before the first callback. Before #60671, each notified a sibling that an earlier callback had removed.

**Fix.** #60671 keeps the list and its order, but `notify` checks membership just before each call, as `NotifiesLive` models. That covers `received` (`findAll`), `disconnected` (`notifyAll`) and, through `notifyConnected`, `connected`. `initialized` already runs after `add` has registered the subscription.

```mermaid
sequenceDiagram
  autonumber
  participant C as Connection, Subscriptions
  participant P as page
  Note over C,P: confirmed, findAll or notifyAll has A and B
  C->>P: A.connected, A.received or A.disconnected
  P->>C: B.unsubscribe: forget B, state idle
  alt before #35;60671
    rect rgb(255, 225, 225)
      C->>P: B.connected, B.received or B.disconnected
      Note over C,P: ✗ NoConnectedAfterUnsubscribe, NoReceivedAfterUnsubscribe<br/>or NoDisconnectedAfterUnsubscribe
    end
  else since #35;60671
    C->>C: B is no longer registered, skip B
  end
```

`reject` cannot use that check: since #60633 it forgets **every** subscription before the first callback. #60671 marks each one `rejected` as it forgets it and tests the mark at its turn. It is the private state of the object, not an entry in `subscriptions`.

```mermaid
sequenceDiagram
  autonumber
  participant P as page
  participant C as Subscriptions
  participant G as SubscriptionGuarantor
  participant W as server
  W-->>C: reject_subscription for A and B
  C->>G: forget(identifier)
  C->>C: forget both, since #35;60671 mark both rejected
  C->>P: A.rejected
  P->>C: create C for the same identifier
  C->>W: subscribe, neither A nor B is in findAll
  C->>G: guarantee(identifier)
  P->>C: B.unsubscribe: B is idle, C is still registered
  alt before #35;60671
    rect rgb(255, 225, 225)
      C->>P: B.rejected
      Note over P,C: ✗ NoRejectedAfterUnsubscribe
    end
  else since #35;60671
    C->>C: B is no longer marked rejected, skip B
    Note over C,G: C is pending and guaranteed
  end
```

`subscribe` looks for subscribed or pending siblings in `findAll` only. Neither `reload` nor the timer of the cooldown visits forgotten objects. C alone is registered, pending, with a subscribe queued and the guarantor watching. `PendingIsCovered` holds.

An unsubscribe in a `rejected` callback or later calls `forget`, setting the state to idle. If no subscription of the identifier remains, `remove` forgets the guarantee, sends an unsubscribe on an open socket and starts any cooldown. With C there it does none of the three.

**Why `connected` also checks the state.** A callback can replace a closing socket. `Connection#open` then skips the old close handler and resets the subscriptions itself. B is still registered, but the confirmation is no longer good.

```mermaid
sequenceDiagram
  autonumber
  participant C as Connection, Subscriptions
  participant P as page
  C->>C: confirmSubscription marks A and B subscribed
  C->>P: A.connected
  P->>C: consumer.disconnect() then consumer.connect()
  C->>C: open replaces the socket, reset makes A and B idle
  alt before #35;60671, or with registration alone
    rect rgb(255, 225, 225)
      C->>P: B.connected
      Note over C,P: ✗ ConnectedOnlySubscribed
    end
  else since #35;60671
    C->>C: notifyConnected skips B until it is subscribed again
  end
```

Two changes to the fix, checked once: marking the subscriptions but calling every `rejected` violates `NoRejectedAfterUnsubscribe` in 14 states; checking registration alone for `connected` violates `ConnectedOnlySubscribed` in 13. The timer of 0 ms and the confirmation share `notifyConnected`. With the state check removed in JavaScript, both the confirmation above and a timer that runs after the socket closes call `connected` on idle B. With it, neither does.

`connected_callback_test.mjs` and all four cases of `sibling_callback_test.mjs` pass on `7e7389cdaaa` and fail on `734da2e653b`, three runs each. The JavaScript diff of #60671 against its first parent is the checked change. The only other change to `actioncable/app/javascript` or `actioncable/lib` since `c656bf2570c` is [#60389](https://github.com/rails/rails/pull/60389), which documents that broadcast delivery order is not guaranteed.

### #60633: a subscription made from a `rejected` callback

`before_60633`, on main's server. Rails found it in review of #60633, which fixes it; the model had not, as each handler of the client was one step that did not call into the page. `reject` forgot the guarantor's identifier, then, for each subscription of the identifier, forgot it and called its `rejected`. A `rejected` that subscribes again, as an application that retries does, made a subscription while a sibling was still in `subscriptions` and pending.

```mermaid
sequenceDiagram
  autonumber
  participant P as page
  participant C as client<br/>Subscriptions
  participant G as SubscriptionGuarantor
  participant W as worker pool
  P->>C: create A: pending, subscribe
  C->>G: guarantee(identifier)
  C->>W: subscribe
  P->>C: create B: A is pending, so B is pending, nothing is sent
  W-->>C: reject_subscription
  C->>G: forget(identifier)
  alt before #35;60633
    C->>C: forget A
    C->>P: A.rejected
    P->>C: create C: B is pending, so C is pending, nothing is sent
    C->>C: forget B
    C->>P: B.rejected
    rect rgb(255, 225, 225)
      Note over C,G: ✗ PendingIsCovered: C is pending, no subscribe is on its way, and the guarantor watches nothing
    end
  else since #35;60633
    C->>C: forget A, forget B
    C->>P: A.rejected
    P->>C: create C: no other subscription, so subscribe, guarantee
    C->>W: subscribe
    C->>P: B.rejected
  end
```

C stays pending until the socket closes and the welcome of the next one sends the subscribe again; with a server that would confirm, it is never connected before that. `AllConnected` is broken by the same trace. #60633 is the shape `ForgetsFirst` models: every `forget`, then every `rejected`. `rejected_callback_test.mjs` passes on `c656bf2570c` and fails on `17e0ede56b1`, three runs each.

#60633 also sets `reconnectAttempted = false` in the constructor of `Connection`, so that the first `connected` gets `{reconnected: false}` rather than `undefined`. That is deterministic, and not in the model.

### #60649: a command that arrived while `handle_open` ran

`before_60649` and `before_60649_stuck`, on main's server. A socket's commands are buffered until `Socket#handle_open` has run `connect` and sent the welcome. Then `process!` sets `@processing` and posts the buffered commands one by one, on a thread of the pool, while the event loop thread goes on calling `append`. Before #60649 neither took a lock.

A client sends commands in that window: a page that subscribes while the socket opens has its commands buffered, and the welcome makes `Subscriptions#reload` send more.

```mermaid
sequenceDiagram
  autonumber
  participant C as client<br/>Subscriptions
  participant E as event loop thread<br/>MessageBuffer#append
  participant O as worker thread<br/>Socket#handle_open
  participant W as @serial_executor
  C->>E: unsubscribe, of a subscription made before the socket opened
  E->>E: append: processing? is false, buffer
  O-->>C: welcome
  O->>O: process!: @processing = true
  C->>E: subscribe, of a new subscription B
  alt before #35;60649
    E->>W: append: processing? is true, receive: posted
    O->>W: receive buffered_messages.shift: the unsubscribe, posted after it
    W->>W: add: []= channel 1, confirm_subscription: B is subscribed
    W->>W: remove: delete channel 1
    rect rgb(255, 225, 225)
      Note over C,W: ✗ NoGhost: B was told it is connected, and @subscriptions is empty
    end
  else since #35;60649
    Note over O: process! holds @lock
    E->>E: append waits for @lock
    O->>W: the unsubscribe, posted
    Note over O: leaves @lock
    E->>W: append, under @lock: the subscribe, posted after it
  end
```

The other window is one step earlier: `append` read `@processing` as false, `process!` set it and found the buffer empty, and `append` then buffered its command, which nothing read again. The client's guarantor sends a subscribe again after 500 ms; an unsubscribe or a `perform` was lost.

```mermaid
sequenceDiagram
  autonumber
  participant E as event loop thread<br/>MessageBuffer#append
  participant O as worker thread<br/>Socket#handle_open
  participant W as @serial_executor
  alt before #35;60649
    E->>E: append: processing? is false
    O->>O: process!: @processing = true, the buffer is empty
    E->>E: buffer the command
    rect rgb(255, 225, 225)
      Note over E,O: ✗ NoStuckCommand: handle_open has ended, and the command is in @buffered_messages
    end
  else since #35;60649
    E->>E: append, under @lock: processing? is false, buffer
    O->>O: process! waits for @lock
    O->>W: process!, under @lock: @processing = true, the command is posted
  end
```

#60649 is the design the model had checked: one lock around the test and the act of `append`, and around `process!`. `receive` only posts to the executor, so the lock is held for no longer than that. `main_buffers` holds every property it checks with it. `open_buffer_test.rb` puts the event loop's call at each of the two points: its two tests pass on `6fa15bd5620` and fail on `8414acd9856`, three runs each.

On 8-1-stable, `ActionCable::Connection::MessageBuffer` has the same lock since [#60653](https://github.com/rails/rails/pull/60653), the backport of #60649, merged as `3c8e70eb6f3`: the lost command is closed there. The first window is not a window of the buffer on 8.1: its `receive` posts each command to the worker pool, which runs two of a connection's commands at once in any order, so a subscribe posted after the unsubscribe it follows may still run before it. That is the ghost of `before_59371`, which #59371 closes on main only.

### #60631: with the cooldown, a subscribe sent while another waited

`before_60631`, on main's server. `Subscriptions#subscribe` postponed a subscribe while `pendingUnsubscribes[identifier]` was set, and sent one at once when it was not, also when a postponed subscribe of the same identifier still waited for its timer. The two timers have the same length and the second starts later, so there is a window between them.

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
  P->>C: create C
  alt before #35;60631
    C->>W: subscribe, at once
    W->>H: add: []= channel 1
    W-->>C: confirm_subscription: C is subscribed
    P->>C: C.unsubscribe: B is of the identifier, so no unsubscribe is sent
    C->>C: the second timer: subscribe(B), B is pending, guarantee
    C->>W: subscribe
    W->>H: add: key? is true, AlreadySubscribedError
    rect rgb(255, 225, 225)
      Note over C,H: ✗ NoEndlessRetry: B is pending, the server has channel 1,<br/>and every retry raises the same error
    end
  else since #35;60631
    C->>C: postponedSubscribes[identifier] is set: C waits with B
    C->>C: the second timer: subscribe(B) sends, subscribe(C) is pending with it
    C->>W: one subscribe
    W-->>C: confirm_subscription: B and C are subscribed
  end
```

The model found it in #58698 as it merged, and checked the fix as a design before it was written: #60631 is that line. Its own QUnit test is the same schedule with the third subscription removed 10 ms after it is made, by when it is confirmed: on `13f677740e2` it leaves the guarantor retrying, as `cooldown_test.mjs` does.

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

`before_59371`: the ghost, with the client as it is, in the trace TLC reports.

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

The tests are another trace of the same finding, which the model has too: the subscribe of A is still in `subscribed` when the other two commands arrive. B's subscribe finds A's channel and does nothing, the confirmation of A's subscribe reaches B, and the unsubscribe deletes the channel. The first test of `command_order_test.rb` is that on the real `Server::Socket`, with three threads of the pool, and the third of `out_of_order_server_test.mjs` on the server of the harness.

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

### #59371: a retry confirmed before the first rejection

`before_59371_rejection`. The two subscribes of the previous replay can have different answers. The first removes its channel before sending the rejection. Another worker can then confirm the second. Nothing is idle, so #60688 does not affect the trace. It needs no cooldown.

```mermaid
sequenceDiagram
  autonumber
  participant C as client
  participant T1 as worker 1
  participant T2 as worker 2
  participant H as @subscriptions
  C->>T1: subscribe before welcome
  C->>T2: reload sends subscribe again
  T1->>H: add channel 1, reject, delete channel 1
  alt before #35;59371
    T2->>H: add channel 2
    T2-->>C: confirm, subscription is subscribed
    T1-->>C: reject, forget subscription
    rect rgb(255, 225, 225)
      Note over C,H: ✗ NoServerOnly, channel 2 remains on the server
    end
  else since #35;59371, commands serialized
    T1-->>C: reject, forget subscription
    T2->>H: add channel 2
    T2-->>C: confirm, no subscriptions left
    C->>T2: cleanup unsubscribe
    T2->>H: delete channel 2
  end
```

A subsequent subscribe finds channel 2 and gets no reply. With filter and cleanup, two subscriptions and the long cooldown on the old server, `NoServerOnly` fails in 17 states and `NoEndlessRetry` in 20. Those are the two additional exclusions in `cooldown_unordered_mixed`. The third test of `command_order_test.rb` stops the first worker after the delete. Before #59371 the replies are confirmation then rejection. On the merge and on current main the rejection comes first.

## Design: acknowledging unsubscribes

Whether an answer to every unsubscribe ([#24874](https://github.com/rails/rails/issues/24874)) makes the timer unnecessary, on a server that runs commands out of order.

- **The answer alone does not** (`fix_ack_alone`): the trace is the one of `before_60688_confirmation`, with the answer in place of the timer.
- **The answer and `IdleConfirm = "unsubscribe"` do**, for the command properties checked with a fixed rejection decision or no rejections (`fix_ack`, `fix_ack_three`): no endless retry, no ghost, no subscription only the server has, every subscription connected, once, with the timers of the guarantor firing at any moment.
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
  alt no cooldown, out-of-order server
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

## The tests

The JavaScript tests load the client from the source of a rails/rails checkout, with Node and nothing else. `harness.mjs` gives them a WebSocket that is an object of the test and the server's side of one connection, which the test steps command by command, or step by step as two threads would.

```sh
RAILS=<rails/rails checkout> node --test action_cable/client/
```

| Test | `bf2834b342d` | `ababcb46789`, before #60688 | `734da2e653b`, before #60671 | `13f677740e2`, before #60631 | `961e845a168`, before #58698 |
|---|---|---|---|---|---|
| `in_order_server_test.mjs`, both | pass | pass | | pass | fail |
| `rejected_callback_test.mjs` | passes | passes | | | |
| `connected_callback_test.mjs` | passes | passes | fails | | |
| `sibling_callback_test.mjs`, all four | pass | pass | fail | | |
| `postponed_timer_test.mjs`, both | pass | fail | | | |
| `stale_rejection_test.mjs` | passes | fails | | | |
| `cooldown_test.mjs` | passes | passes | | fails | fails, on its second assertion, having no cooldown |
| `out_of_order_server_test.mjs`, first: #44652 | passes | passes | | passes | fails |
| `out_of_order_server_test.mjs`, second: stale confirmation | passes | fails | | fails | passes, having no cooldown |
| `out_of_order_server_test.mjs`, third: the ghost | fails | fails | | fails | fails |

On `bf2834b342d` fourteen of fifteen pass, and on `ababcb46789` ten pass, three runs each. On the first parent the two timer tests fail because there is no cleanup; with filter and cleanup but no rescheduling they fail at the deadlines instead. The one failure on the merge is the ghost, which needs the server fix of #59371. `rejected_callback_test.mjs` is the replay of #60633, not #60671.

The Ruby tests run as the Action Cable tests of the top-level README do, three runs each:

| Test | Passes on | Fails on |
|---|---|---|
| `command_order_test.rb`, all three | `bac9db48d2e`, `7e7389cdaaa` | `01cd56551da`, before #59371 |
| `open_buffer_test.rb`, both | `6fa15bd5620`, `c656bf2570c` | `8414acd9856`, before #60649 |

`command_order_test.rb` waits a fixed 0.3 s for the commands that can run to run, and `open_buffer_test.rb` for a thread that should be blocked to stay blocked.

## Not modelled

- **More than one identifier.** The guarantor's timer and `reset` are shared by all of them; the cooldown's timers are per identifier.
- **`perform` and the source of broadcasts.** `Receive` delivers a message to two or more subscriptions while a channel is active; there is no queue of data messages.
- **A channel that raises** in `subscribed` or `unsubscribed`, and `ChannelNotFound`.
- **The connection monitor,** its reconnect delays and `Connection#reopen`. The next socket starts with an empty server: commands of the old socket that still run on the server are not followed.
- **Elapsed time.** Only the order of the two cooldown timers is compared. The guarantor may fire before either. Changes to the interval other than the drop in `"lower"`, and browser scheduling delays, are not modelled.
- **The timer of 0 ms** between a subscription that joins a subscribed one and its `connected`.
- **`initialized` calling back into the client**, callbacks that throw, and calls from callbacks other than `create`, `unsubscribe` and the immediate `disconnect` and `connect` pair in `connected`.
- **`perform`** from a callback, a subscription's `connected` with `{reconnected}`.
- **The `MessageBuffer` together with the server before #59371, or with acknowledgements:** `Buffers` is on in `main_buffers`, `cooldown_buffers`, `before_60649` and `before_60649_stuck` only.
- **More than two threads** of the pool, and more than three subscriptions.
- **The pub/sub** behind `stream_from`: [`action_cable/pubsub`](../pubsub/README.md) is that model. Here the deferred confirmation is one step, sent at any moment.
- **Liveness.** `NoEndlessRetry` is an invariant about the state the retries start from, not a temporal property.
