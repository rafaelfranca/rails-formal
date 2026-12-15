# `action_cable/pubsub`

The pub/sub of Action Cable with the Redis, the PostgreSQL and the async subscription adapters, as of rails/rails `6b44454ea38`: `SubscriberMap::Async`, the `Listener` of the Redis adapter and of the PostgreSQL one, and the confirmation of a channel that streams. "Current main" below means that commit.

Two subscriptions, each on a connection of its own, subscribe to a channel that calls `stream_from` once; they may be rejected or unsubscribe. The listener's connection to Redis may drop, Redis may be unreachable for a while, and the adapter may be shut down.

## Findings

Every finding of the model is fixed and replayed, and nothing is open. The first four pull requests are the ones the model was written with.

| Finding | Configurations | Fix | Ruby test | Fails on |
|---|---|---|---|---|
| The worker and the callback of `stream_from` both send the confirmation | `before_59751` | [#59751](https://github.com/rails/rails/pull/59751) | `double_confirmation_test.rb` | `2f95bdff2db1` |
| A subscriber that was rejected or unsubscribed stays in `@subscribers` | `before_59969`, `before_59969_unsubscribe`, `before_59969_async` | [#59969](https://github.com/rails/rails/pull/59969) | the tests of #59969 in rails/rails | `49ed62d584f` |
| A confirmation kept across a reconnect is taken by the next subscriber | `before_59023`, `before_59023_in_backoff` | [#59023](https://github.com/rails/rails/pull/59023) | `stale_confirmation_test.rb` | `3e89f77a1f0` |
| A listener that gave up stays dead, and a new one forgets the channels | `before_59043`, `before_59043_gives_up`, `before_59043_shutdown_after_drop` | [#59043](https://github.com/rails/rails/pull/59043) | `listener_gives_up_test.rb`, and the lost `UNSUBSCRIBE` of `listener_shutdown_test.rb` | `81294c50497` |
| The windows of the listener: seven findings | `before_60422_*` | [#60422](https://github.com/rails/rails/pull/60422) | `listener_races_test.rb`, `listener_shutdown_test.rb` | `0393f0a41c1` |
| A subscribe that reaches the adapter once it was shut down starts a listener that nothing ends | `before_60441`, `before_60441_subscription`, `before_60441_subscribe`, `before_60441_restart` | [#60441](https://github.com/rails/rails/pull/60441) | `listener_after_shutdown_test.rb`, and the first two tests of `server_restart_redis_test.rb` | `c3e5b4626f0` |
| `Server#restart` shuts the executor down before the adapter, and the listener's next post raises | `before_60442`, `before_60442_shutdown_anytime` | [#60442](https://github.com/rails/rails/pull/60442) | the third test of `server_restart_redis_test.rb` | `2f43647cb57` |
| A subscriber added once the Redis listener was shut down is confirmed when its channel still has one | `before_60450` | [#60450](https://github.com/rails/rails/pull/60450) | `confirmation_after_shutdown_test.rb` | `1bb275c5ef0` |
| The PostgreSQL listener has no stopped state | `before_60472`, `before_60472_subscribe`, `before_60472_confirmation`, `before_60472_restart` | [#60472](https://github.com/rails/rails/pull/60472) | `postgresql_shutdown_test.rb` | `86f940161bd` |
| An `add_channel` that raised leaves its subscriber | `before_60480`, `before_60480_pg`, `before_60480_timeout` | [#60480](https://github.com/rails/rails/pull/60480) | the first two tests of `add_channel_raises_test.rb` | `b4eacc76e43` |

Each replay test asserts the fixed behaviour. It passes on the merge of its pull request and on `6b44454ea38`, and fails on the merge's parent, the commit in the last column.

Four things the model states as what the code does, which are not findings:

| Behaviour | Configurations | Ruby test |
|---|---|---|
| The PostgreSQL listener does not reconnect | `pg_drop` | |
| An `add_channel` that raises once the backend has the channel, which no code path does, leaves a subscriber that is confirmed and sent nothing | `raises_after`, `pg_raises_after`, `raises_after_idle` | the third test of `add_channel_raises_test.rb` |
| A subscription added before a shutdown returned may be confirmed after it | `sent_after_shutdown`, `sent_after_shutdown_one_stream` | |
| Two broadcasts to one subscriber may arrive out of order, which is documented | `broadcast_order`, `async_broadcast_order` | `broadcast_order_test.rb` |

## The model

### The code

The diagrams of this page are of the Ruby, with its names. A participant is a thread or what it talks to, a note says which locks the thread holds from there on, and the step that breaks a property is in red, with the name of the property.

**The threads and the locks** of the Redis adapter. `@sync` is the lock of `SubscriberMap`, and `@subscription_lock` the one of the Redis `Listener`, always taken in that order.

```mermaid
flowchart LR
  W["worker thread<br/>subscribe_to_channel:<br/>stream_from, stop_all_streams"]
  X["streamer executor, up to ten threads<br/>add_subscriber, remove_subscriber,<br/>ensure_confirmation_sent, invoke_callback"]
  L["listener thread<br/>Listener#listen"]
  S["restart thread<br/>Server#restart, Listener#shutdown"]
  sync[["@sync<br/>guards @subscribers"]]
  lock[["@subscription_lock<br/>guards @subscribe_callbacks, @when_connected,<br/>@subscribed_client, @thread, @stopping"]]
  W -- "posts add_subscriber<br/>and remove_subscriber" --> X
  L -- "posts callbacks<br/>and broadcasts" --> X
  X -- "first" --> sync
  X -- "second" --> lock
  L -- "first, in listen" --> sync
  L -- "second, or alone" --> lock
  S -- "alone" --> lock
  S -- "thread.join,<br/>holding no lock" --> L
```

**The first subscribe of a process,** on current main with the Redis adapter. Every finding below is another order of these steps, or one of them missing.

```mermaid
sequenceDiagram
  autonumber
  participant W as worker thread<br/>subscribe_to_channel
  participant T as streamer task<br/>add_subscriber
  participant L as listener thread<br/>Listener#35;listen
  participant R as Redis
  participant C as client
  W->>T: stream_from: defer_subscription_confirmation!,<br/>pubsub.subscribe posts add_subscriber
  W->>W: ensure_confirmation_sent:<br/>the counter goes from 2 to 1
  Note over T: holds @sync
  T->>T: @subscribers[channel] << subscriber
  Note over T: holds @sync and @subscription_lock
  T->>L: ensure_listener_running: Thread.new
  T->>T: @subscribe_callbacks[channel] << on_success,<br/>@when_connected << the SUBSCRIBE
  Note over L: holds @sync and @subscription_lock
  L->>R: SUBSCRIBE _action_cable_internal
  L->>L: @subscribed_client = pubsub_client
  L->>R: @when_connected.shift.call: SUBSCRIBE channel
  Note over L: holds no lock
  R-->>L: next_event: the acknowledgement
  Note over L: holds @subscription_lock
  L->>L: @subscribe_callbacks[channel].shift
  Note over L: holds no lock
  L->>T: @executor.post(&callback)
  T->>C: ensure_confirmation_sent: the counter is 0,<br/>confirm_subscription
```

**The listener's thread.** `StaysListening`, `NoCrash`, `ShutdownEnds` and `StaysShutDown` are about where it is.

```mermaid
stateDiagram-v2
  direction LR
  [*] --> connecting: add_channel,<br/>Thread.new
  connecting --> listening: listen has emptied<br/>@when_connected
  connecting --> reconnecting: ConnectionError
  listening --> reconnecting: ConnectionError
  reconnecting --> connecting: retry_connecting?,<br/>retry
  connecting --> ended: @stopping
  reconnecting --> ended: @stopping
  listening --> ended: @stopping, or an unsubscribe<br/>that leaves no subscription
  listening --> crashed: an exception<br/>it does not rescue
  ended --> connecting: add_channel replaces a dead<br/>thread, unless @stopping
```

In `reconnecting` the thread runs `reset` and `retry_connecting?`, which waits in `@stopped.wait(@subscription_lock, delay)`.

**The confirmation of one subscription.** `ConfirmedOnce` and `Confirmed` are about it. The worker and the success callback of `stream_from` each call `ensure_confirmation_sent`, in either order.

```mermaid
stateDiagram-v2
  [*] --> deferred: stream_from, the counter is 2
  deferred --> one_left: the worker or the callback decrements
  one_left --> claimed: the other decrements to 0,<br/>@subscription_confirmation_claimed.make_true
  claimed --> confirmed: transmit confirm_subscription
  deferred --> rejected: reject
  one_left --> rejected: reject
  confirmed --> [*]
  rejected --> [*]
```

**A shutdown,** as `Server#restart` runs it on current main.

```mermaid
sequenceDiagram
  autonumber
  participant S as restart thread<br/>Server#35;restart
  participant L as listener thread<br/>Listener#35;listen
  participant R as Redis
  participant X as streamer executor
  Note over S: @pubsub.shutdown, holds @subscription_lock
  S->>S: @stopping = true, @stopped.broadcast
  S->>R: UNSUBSCRIBE, if there is a @subscribed_client
  S->>S: @subscribed_client = nil, reads @thread
  Note over S: holds no lock
  S->>L: thread.join
  R-->>L: next_event: an unsubscribe that leaves<br/>no subscription, or nil after 60 seconds
  L-->>S: the thread ends: break, or until @stopping
  S->>X: @executor.shutdown
```

**The PostgreSQL adapter** has the same map, executor and channel, and a listener of its own. Its `Listener` has a lock, `@lock`, and a `@queue` that its thread reads.

```mermaid
sequenceDiagram
  autonumber
  participant W as worker thread<br/>subscribe_to_channel
  participant T as streamer task<br/>add_subscriber
  participant L as listener thread<br/>Listener#35;listen
  participant P as PostgreSQL
  W->>W: PostgreSQL#35;listener: @listener,<br/>or Listener.new under @mutex
  W->>T: posts add_subscriber
  Note over T: holds @sync
  T->>T: @subscribers[channel] << subscriber
  Note over T: holds @sync and @lock
  T->>T: return if @stopping
  T->>L: @thread ||= Thread.new
  T->>L: @queue.push([:listen, channel, on_success])
  Note over L: holds no lock
  L->>L: @queue.pop(true)
  L->>P: LISTEN channel
  L->>T: @executor.post(&callback)
  L->>P: wait_for_notify(1)
```

### Steps

One step of the model is one critical section, or one read or write that the Ruby does outside any lock.

- **Tasks.** Every `add_subscriber`, `remove_subscriber` and confirmation callback is a task of the "streamer" executor, a pool of up to ten threads that keeps no order between its tasks. Posting a task is one step, and each critical section of the task is another. A task that waits for `@subscription_lock` keeps `@sync`, as in Ruby.
- **The confirmation.** `ensure_confirmation_sent` is four steps: the decrement, the read of the counter, the test of the flag, and the transmit with the write of the flag.
- **Redis** is the set of channels the listener's connection is subscribed to and the queue of what it has still to read from it, with one acknowledgement for each `SUBSCRIBE`, and one for an `UNSUBSCRIBE` that leaves no subscription.
- **The wait on `@stopped`** is three steps, at the granularity of Ruby's `ConditionVariable`. The read of `@stopping` and the start of the wait, which leaves `@subscription_lock`, are one step under the lock. The wake-up may come at any step after it: for a broadcast, at the end of the delay or for no reason. And the thread takes the lock back before it leaves it. A broadcast wakes only a thread that is waiting, so one that comes before the wait starts is lost, and only the read under the lock covers it.
- **Time.** The model has none. The delay of a reconnect is not modelled, and a delay of 0, which the first attempt of the default schedule has, skips the wait.

What must happen in the end is checked as an invariant of the states in which nothing is left to run (`Quiet`), and `Settles` says that such a state is reached.

**The PostgreSQL adapter** is a third value of `Adapter` in the same module. It shares the channel, the executor's tasks, `SubscriberMap` and its `@sync`, the shutdown of the executor and every property with the Redis adapter, and its connection is the same variables: the channels it listens to, and the notifications it has still to read. Its own part is four variables and fourteen actions.

### Switches

Each merged pull request is one or more constants of the model. The default is the code as it is. The other values are the code before it, and the designs it was chosen from.

| Fix | Constant | The code as it is | The code before | Other designs |
|---|---|---|---|---|
| #59751 | `ClaimsConfirmation` | `TRUE` | `FALSE` | |
| #59969 | `OrdersMap` | `TRUE` | `FALSE` | |
| #59023 | `MergesCallbacks` | `TRUE` | `FALSE` | |
| #59043 | `RestartResubscribes`, `KeepsReconnecting`, one for each of its commits | `TRUE` | `FALSE` | |
| #60422 | `ConnectsLocked`, `LocksCallbacks`, `Stops` | `"sync"`, `TRUE`, `"flag"` | `"no"`, `FALSE`, `"unsubscribe"` | `"order"`, `"lock"`; `"guard"` |
| #60441 | `StaysStopped` | `"channel"` | `"no"` | `"listener"` |
| #60442 | `Restart` | `"adapter"` | `"executor"` | |
| #60450 | `Forgets`, for the Redis adapter | `{"guard"}` | `{}` | `"drop"` and `"clear"` |
| #60472 | `PgStops`, for the PostgreSQL adapter | `{"listener", "guard"}` | `{}` | `"adapter"` with `"guard"` |
| #60480 | `OnRaise` | `{"forget", "rescue", "reraise", "pop"}` | `{}` | `"close"` with `"reads_once"` |

Four constants say what a configuration allows:

- **`Races`** is the set of unlocked windows of the listener's thread that other threads may enter before #60422. The configurations that replay it name the ones they allow, so that each finding has a configuration with nothing else in it.
- **`ShutdownAnytime`** lets a shutdown start while tasks are queued or running, and lets clients subscribe and leave after it.
- **`Restart`** says that the shutdown is the one of `Server#restart`, which shuts the executor down too: after the adapter with `"adapter"`, before it with `"executor"`. `"no"` is `Listener#shutdown` alone. Every configuration of current main with the Redis adapter and a shutdown has `"adapter"`.
- **`AddFails`** is how `add_channel` may raise, besides the `ConnectionError` of a write to a connection that dropped, which the model always had:
  - `"thread"`: before anything is done, as a `Thread.new` that raises;
  - `"timeout"`: the write of the SUBSCRIBE raises `WriteTimeoutError` on a connection that stays open, so Redis is sent nothing and the listener's read does not raise;
  - `"after"`: it raises once Redis was sent the SUBSCRIBE, or the PostgreSQL listener's queue has the `LISTEN`.

### Actions

| Model action | Ruby |
|---|---|
| `Subscribe`, `SetReject` | the start of `Channel::Base#subscribe_to_channel`, in the connection's serial executor: `subscribed`, which may call `reject` before or after `stream_from`; `Streams#stream_from` with `defer_subscription_confirmation!`, and `pubsub.subscribe`, which posts the `add_subscriber` |
| `LockRaise`, `Raises`, `Unwind` | with `AddFails`, an `add_channel` that raises: `Thread.new` in `ensure_listener_running`, before the callback is added; the SUBSCRIBE of `when_connected`, in `Send`, after which the task leaves `@subscription_lock`; and the exception leaving `SubscriberMap#add_subscriber` and `@sync`, where the rescue of #60480 deletes the channel from `@subscribers`. Since #60480 the Redis `add_channel` rescues the `ConnectionError` of a SUBSCRIBE and returns, and takes its callback back out of `@subscribe_callbacks` before it raises a `TimeoutError` again |
| `Leave` | `Streams#stop_all_streams`, which posts the `remove_subscriber`: in `reject_subscription`, for an `unsubscribe` command, or in `handle_close` |
| `WDec`, `WRead`, `WCheck`, `WSend` | `ensure_confirmation_sent` at the end of `subscribe_to_channel`, and `transmit_subscription_confirmation` |
| `Add`, `Remove` | `SubscriberMap#add_subscriber` and `#remove_subscriber` under `@sync`, as tasks of `SubscriberMap::Async`, through a `Concurrent::SerializedExecution` since #59969 |
| `Lock`, `LockStopped`, `ReadClient`, `Send`, `Queue` | `Listener#add_channel` and `#remove_channel` under `@subscription_lock`: `ensure_listener_running`, which since #59043 replaces a dead thread with one that resubscribes, and the write of `@subscribe_callbacks`, then `when_connected`, which reads `@subscribed_client` and sends the command or adds the block to `@when_connected`. Since #60441 they return once `@stopping` is set, which is `LockStopped` |
| `CDec`, `CRead`, `CCheck`, `CSend` | the success callback of `stream_from`, `ensure_confirmation_sent`: in the task of `add_subscriber` under `@sync` for a channel that has subscribers and for the async adapter, or in a task the listener posts |
| `LConnect`, `LTakeSync`, `LTakeLock`, `LSentinel`, `LDrain` | the thread of `ensure_listener_running`: `redis_connection_for_subscriptions`, and the start of `Listener#listen`: since #60422, under `@sync` and then `@subscription_lock`, it returns if `@stopping` is set, subscribes to `INTERNAL_CHANNEL`, writes `@subscribed_client` and empties `@when_connected`, one block for each step. Before it, without a lock, it wrote `@subscribed_client` first |
| `LSnap`, `LPrune`, `LResend` | `Listener#resubscribe`: the channels of `@subscribers`, where since #59023 it drops the callbacks of channels without subscribers and merges the others; then one `SUBSCRIBE` for all of them. Since #60422 it runs with the two locks of `listen` and takes none; before it, it took `@sync` and then `@subscription_lock` |
| `LAck`, `LAckLock`, `LAckPost`, `LAckEmpty`, `LAckDel` | the listener reads the acknowledgement of a `SUBSCRIBE`: since #60422 `callbacks.shift`, `callbacks.empty?` and `@subscribe_callbacks.delete(chan)` under `@subscription_lock`, before it each a step without a lock; one post for each callback of the entry, outside the lock |
| `LMessage`, `LMsgPost`, `PubPost`, `Deliver` | the listener reads a message, or the async adapter broadcasts: `SubscriberMap#broadcast` copies the subscribers under `@sync`, posts an `invoke_callback` for each outside it, one step for each post, and the task runs |
| `LStop`, `LTimeout`, `LFail`, `LZero` | since #60422, `until @stopping` before each `next_event`, and `next_event` returning after 60 seconds without an event; `next_event` or a command raises `ConnectionError`; the listener reads an `unsubscribe` that left no subscription, as the one of a shutdown does, and its thread ends |
| `LReset`, `LRetry`, `LWaitLock`, `LWake`, `LWakeLock`, `LRecheck`, `LRequeue` | `Listener#reset`; `retry_connecting?`, since #59043: `return false if @stopping`, `wait_to_reconnect`, which takes `@subscription_lock` and waits on `@stopped` unless `@stopping` is set, wakes, takes the lock back and leaves it, and `!@stopping`; then `when_connected { resubscribe }` and `retry`. Before #59043 the thread ended after its attempts |
| `SStart`, `SRead`, `SSend`, `SQueue`, `SWait` | `Listener#shutdown`: under `@subscription_lock`, `@stopping = true` and `@stopped.broadcast` since #59043, since #60441 before it looks for a thread, and the `UNSUBSCRIBE` if there is a client, rescuing `ConnectionError`, and `@subscribed_client = nil`; then it joins the thread it read there. Before #60422 it went through `when_connected`, and waited with `Thread.pass while @thread.alive?` |
| `Listen`, `ListenNew`, `ListenPublish` | `PostgreSQL#listener`, which `subscribe` calls in the worker: the read of `@listener` without a lock; when it is `nil`, `@listener \|\|= Listener.new` under the adapter's `@mutex`, where before #60472 `Listener.new` started the thread; and the write of `@listener`, which the thread may run before |
| `PLock`, `PushChannel`, `PushDone` | the PostgreSQL `Listener#add_channel` and `#remove_channel`, under the `@sync` of their caller: since #60472, under the listener's `@lock`, they return if `@stopping` is set, and `add_channel` starts the thread if there is none (`PLock`); a push to `@queue`, under that lock since #60472, and the task leaving `@sync`, which the thread may pop before |
| `PConnect`, `PPop`, `PExec`, `PPost` | the thread of the PostgreSQL `Listener`: `with_subscriptions_connection`, which makes a connection of its own with `connection_pool.new_connection`, not one the pool counts; `until @queue.empty?` with `@queue.pop(true)`; `LISTEN` or `UNLISTEN`; and `@executor.post(&callback)` after a `LISTEN`. `:shutdown` throws, and the `ensure` disconnects |
| `PTimeout`, `PNotify`, `PBroadcast`, `PMsgPost`, `PFail` | `wait_for_notify(1)`: it returns after a second, and the thread looks at the queue again; it yields a notification, which the thread then has whatever becomes of the connection, and `SubscriberMap#broadcast` copies the subscribers under `@sync` and posts as with Redis; or it raises on a connection that dropped, which nothing rescues |
| `PShutdown`, `PStop`, `PPush`, and `SWait` | `PostgreSQL#shutdown`: since #60472 `listener.shutdown`, which makes a listener under `@mutex` if there is none, one without a thread; before it `@listener.shutdown if @listener`, read without a lock, since [#57702](https://github.com/rails/rails/pull/57702) without making one. `Listener#shutdown`: since #60472, under `@lock`, `@stopping = true` and the read of `@thread`, returning without one (`PStop`); `@queue.push([:shutdown])` and `Thread.pass while thread.alive?` |
| `XShutdown` | `Server#restart` shuts the "streamer" executor down, since #60442 once the adapter's shutdown has returned. It still runs the tasks it has, and rejects a post: `SerializedExecution` then runs an `add_subscriber` or a `remove_subscriber` in the caller, which is a task of the model all the same, and a post of the listener raises `RejectedExecutionError` |
| `Drop`, `Restore`, `Publish` | the listener's connection drops, with or without Redis becoming unreachable; Redis is back; `Server#broadcast` |

### Variables

| Model variable | Ruby |
|---|---|
| `map`, `sync` | `SubscriberMap` `@subscribers`, and who holds `@sync` |
| `cbs`, `wc`, `client`, `slock`, `attempt`, `stopping`, `woken` | `Listener` `@subscribe_callbacks`, `@when_connected`, whether `@subscribed_client` is set, who holds `@subscription_lock`, `@reconnect_attempt`, `@stopping`, and whether a broadcast of `@stopped` woke the listener |
| `spc`, `sgen`, `lost`, `xdown` | where `Listener#shutdown` is, the thread it joins, whether Redis never answered its `UNSUBSCRIBE`, and whether the executor was shut down |
| `cnt`, `sflag`, `claimed`, `rej` | `Channel::Base` `@defer_subscription_confirmation_counter`, `@subscription_confirmation_sent`, `@subscription_confirmation_claimed` (since #59751), `@reject_subscription` |
| `rsub`, `acks`, `connok`, `up` | Redis: the channels the listener's connection is subscribed to, what it has still to read, whether it is open, whether Redis can be reached |
| `pgl`, `pmx`, `pq`, `pcur` | `PostgreSQL` `@listener` is set, who holds its `@mutex`, the listener's `@queue`, and what its thread popped from it or was notified of |
| `conf`, `recv` | what each client was sent: the number of `confirm_subscription`, and the broadcasts in order |

### Properties

| Property | Meaning |
|---|---|
| `NoLeak` | a subscription that was rejected or has unsubscribed is not left in `@subscribers` |
| `Tracked` | a subscription that stays is in `@subscribers` |
| `Confirmed` | a subscription that stays is sent `confirm_subscription`, while the listener listens |
| `ConfirmedOnce` | no subscription is sent `confirm_subscription` twice |
| `Listening` | Redis has the listener subscribed to every channel that has subscribers, while the listener listens |
| `NoIdleChannel` | and to no other channel |
| `StaysListening` | while Redis can be reached, the listener has not ended |
| `NoCrash` | the listener's thread does not end with an exception it does not rescue |
| `ShutdownEnds` | `Listener#shutdown` does not wait forever |
| `ShutdownWakes` | a listener that waits to reconnect once a shutdown has set `@stopping` was woken by its broadcast, so the shutdown does not wait for the delay |
| `StaysShutDown` | once the adapter's shutdown has returned, the listener has no thread |
| `NoSubscriptionLeft` | and Redis has its connection subscribed to nothing, unless Redis never answered the `UNSUBSCRIBE` of the shutdown; PostgreSQL has no connection of the listener that listens to a channel |
| `NoSubscribeAfterShutdown` | an action property: and Redis is sent no `SUBSCRIBE`, and PostgreSQL no `LISTEN` |
| `NoConfirmationAfterShutdown` | and a subscription whose `add_subscriber` ran after that is never sent `confirm_subscription`, by the success callback or by the worker |
| `NothingSentAfterShutdown` | an action property, which holds with no design: and no client is sent `confirm_subscription` at all. A subscription added before the shutdown returned may be sent it afterwards |
| `InOrder` | a subscription is sent the broadcasts of its stream in their order |
| `ConfirmedListens` | a subscription that was sent `confirm_subscription` is in `@subscribers`, and the backend has the listener subscribed to its channel: it is sent the broadcasts of its stream. Without an `add_channel` that raises, `Tracked` and `Listening` say as much |
| `FailedForgotten` | a subscriber whose `add_channel` raised is not left in `@subscribers` |
| `AllConfirmed` | `Confirmed`, also for a subscription whose `add_subscriber` rescued an error: one that the listener mends by itself loses no subscriber |
| `Settles` | a temporal property: every task and thread comes to rest, so no lock is waited for forever. It assumes that whatever can take a step takes it, and that Redis comes back |
| `ShutdownReturns` | a temporal property: a shutdown returns, with the same assumption except that Redis may stay unreachable |

## Configurations

### Current main: the Redis and async adapters

| Configuration | Meaning | Result |
|---|---|---|
| `main`, `two_streams` | two subscriptions to one stream, and to two: every property but `InOrder` | holds, 4,873 and 5,875 states |
| `drop` | the connection may drop twice: the same | holds, 100,243 states |
| `never_gives_up` | two streams, two drops, and Redis may be unreachable: the same | holds, 370,084 states |
| `shutdown`, `shutdown_drop` | the adapter may be shut down once no task is left, with no drop and with one, one subscription for the second: also `StaysShutDown`, `NoSubscriptionLeft`, `NoSubscribeAfterShutdown` and `NoConfirmationAfterShutdown` | holds, 5,179 and 1,082 states |
| `shutdown_outage` | a drop, Redis may be unreachable, and a shutdown: the same | holds, 69,951 states |
| `shutdown_returns` | the same: `ShutdownReturns`, Redis may stay unreachable | holds, 69,951 states |
| `shutdown_anytime` | one subscription, a drop, and a shutdown at any moment, tasks queued or running, and a subscribe after it: `NoCrash`, `ShutdownEnds`, `ShutdownWakes`, `StaysShutDown`, `NoSubscriptionLeft`, `NoSubscribeAfterShutdown`, `NoConfirmationAfterShutdown` | holds, 4,203 states |
| `shutdown_then_subscribe` | two streams, and a shutdown at any moment, no drop: the same | holds, 59,763 states |
| `no_confirmation_after_shutdown` | the same with one stream, which is where a subscriber finds a channel that still has one | holds, 52,563 states |
| `shutdown_anytime_returns` | two subscriptions, a drop, an outage and a shutdown at any moment, Redis may stay unreachable: `ShutdownReturns` | holds, 441,807 states |
| `async` | the async adapter: `ConfirmedOnce`, `Tracked` and `Confirmed` | holds, 508 states |
| `settles`, `settles_drops` | rejections, unsubscribes, a drop or two, an outage and a shutdown: `Settles` only | holds, 586,106 and 1,723,359 states |
| `settles_shutdown_anytime` | unsubscribes, a drop, an outage and a shutdown at any moment: `Settles` | holds, 1,271,432 states |
| `confirmed_once`, `async_confirmed_once` | rejections, unsubscribes and a drop, Redis and async: `ConfirmedOnce` | holds, 328,222 and 2,308 states |
| `no_leak`, `async_no_leak` | rejections and unsubscribes, Redis and async: every property of `main`, and of `async` with `NoLeak` | holds, 34,995 and 2,308 states |
| `async_leaves` | the same with a shutdown, async | holds, 2,333 states |
| `confirmed_after_drops` | unsubscribes at any time, also while the listener waits to reconnect, and two drops: `Confirmed` | holds, 356,943 states |
| `leaves`, `leaves_two_streams` | rejections, unsubscribes at any time, a drop and an outage, one stream and two: every property of `main` | holds, 547,008 and 1,496,306 states |
| `leaves_drops` | unsubscribes, two drops and an outage: the same | holds, 649,758 states |
| `leaves_shutdown` | unsubscribes, a drop, an outage and a shutdown at any moment: the same, and `StaysShutDown`, `NoSubscriptionLeft`, `NoSubscribeAfterShutdown` and `NoConfirmationAfterShutdown` | holds, 1,271,432 states |

### Current main: the PostgreSQL adapter

| Configuration | Meaning | Result |
|---|---|---|
| `pg_main`, `pg_two_streams` | two subscriptions to one stream, and to two: `ConfirmedOnce`, `NoLeak`, `Tracked`, `Confirmed`, `Listening`, `NoIdleChannel`, `NoCrash` | holds, 5,575 and 9,985 states |
| `pg_leaves` | the same with rejections, unsubscribes and a broadcast | holds, 301,624 states |
| `pg_shutdown` | the adapter may be shut down once no task is left, and nothing subscribes after it: those, and `ShutdownEnds`, `StaysShutDown`, `NoSubscriptionLeft`, `NoSubscribeAfterShutdown`, `NoConfirmationAfterShutdown` | holds, 5,882 states |
| `pg_shutdown_then_subscribe`, `pg_no_confirmation_after_shutdown` | two streams and one, a shutdown at any moment and subscribes after it, no drop: the properties of `pg_shutdown` | holds, 38,470 and 29,650 states |
| `pg_leaves_shutdown` | the same with rejections and unsubscribes, one stream | holds, 212,704 states |
| `pg_quiet_shutdown` | one stream, unsubscribes and a broadcast, and a shutdown once no task is left: the same | holds, 136,970 states |
| `pg_shutdown_anytime`, `pg_settles` | two streams, unsubscribes, and a shutdown at any moment with subscribes after it: `ConfirmedOnce`, `NoLeak`, `Tracked`, `ShutdownEnds`; and `Settles` and `ShutdownReturns` | holds, 180,877 states |

### Current main: an `add_channel` that raises

| Configuration | Meaning | Result |
|---|---|---|
| `thread_raises`, `thread_raises_two_streams` | `Thread.new` may raise in `add_channel`, a drop, one stream and two: every property of `main`, `ConfirmedListens` and `FailedForgotten` | holds, 44,254 and 79,108 states |
| `thread_raises_drops` | two streams, two drops and an outage: the same | holds, 392,857 states |
| `thread_raises_shutdown` | one stream, a shutdown of `Server#restart` at any moment, subscribes after it, a drop: the properties of `no_confirmation_after_shutdown`, and `ConfirmedOnce`, `ConfirmedListens`, `FailedForgotten` | holds, 296,580 states |
| `subscribe_drop_rescued` | two streams and a drop, nothing else raises: the properties of `thread_raises`, and `AllConfirmed` | holds, 74,317 states |
| `subscribe_timeout` | three subscriptions to two streams, the write of a SUBSCRIBE may time out on a connection that stays open, no drop: the properties of `thread_raises` | holds, 309,013 states |
| `subscribe_timeout_drop` | the same with two subscriptions to two streams and a drop | holds, 81,985 states |
| `raises_leaves`, `raises_shutdown`, `raises_settles` | a timeout and a `Thread.new` that raises, with rejections, unsubscribes, a drop and an outage; with two streams and a shutdown at any moment, as `thread_raises_shutdown`; and in `settles`: their properties | holds, 649,663, 520,863 and 700,353 states |
| `pg_thread_raises`, `pg_thread_raises_leaves`, `pg_thread_raises_shutdown` | the PostgreSQL adapter, `Thread.new` may raise: the properties of `pg_main`, `pg_leaves` and `pg_no_confirmation_after_shutdown`, and `ConfirmedListens` and `FailedForgotten` | holds, 6,574, 345,618 and 33,430 states |

### What the code does

No fix here changes these. Each is expected to fail.

| Configuration | Meaning | Result |
|---|---|---|
| `pg_drop` | the PostgreSQL adapter, no shutdown, the listener's connection may drop: `NoCrash` | violated in 11 states |
| `raises_after` | three subscriptions to two streams, `add_channel` may raise once Redis was sent the SUBSCRIBE, which no code path does: `ConfirmedListens` | violated in 41 states |
| `pg_raises_after` | the same with the PostgreSQL adapter, once the listener's queue has the `LISTEN`, and two subscriptions to one stream | violated in 21 states |
| `raises_after_idle` | the same as `raises_after`: `NoIdleChannel` | violated in 41 states |
| `sent_after_shutdown` | two streams, a shutdown at any moment, no drop: `NothingSentAfterShutdown` | violated in 27 states |
| `sent_after_shutdown_one_stream` | the same with one stream, where `add_subscriber` calls the callback itself | violated in 21 states |
| `broadcast_order`, `async_broadcast_order` | one subscription and two broadcasts, Redis and async: `InOrder` | violated in 26 and 11 states |

### Replays

Each has the switch of its pull request off, and the configurations of current main hold with it on.

| Configuration | Meaning | Result |
|---|---|---|
| `before_59751` | the code before #59751, one subscription, nothing else: `ConfirmedOnce` | violated in 20 states |
| `before_59969`, `before_59969_async` | the code before #59969, one subscription that rejects and then streams, Redis and async: `NoLeak` | violated in 15 and 6 states |
| `before_59969_unsubscribe` | the same, one subscription that unsubscribes | violated in 20 states |
| `before_59023` | the code before #59023, unsubscribes and a drop, none while the listener waits to reconnect: `Confirmed` | violated in 37 states |
| `before_59023_in_backoff` | the same, an unsubscribe may run while the listener waits to reconnect | violated in 37 states |
| `before_59043` | the code before #59043, two streams, Redis may be unreachable: `Listening` | violated in 33 states |
| `before_59043_gives_up` | the same, one stream: `StaysListening` | violated in 16 states |
| `before_59043_shutdown_after_drop` | the same, one subscription, a drop and a shutdown: `ShutdownEnds` | violated in 29 states |
| `before_60422_when_connected` | the code before #60422, one subscription, `Races = {"when_connected"}`: `Listening` | violated in 11 states |
| `before_60422_when_connected_unsubscribe` | the same with an unsubscribe: `NoIdleChannel` | violated in 23 states |
| `before_60422_sentinel` | two streams, an unsubscribe, `Races = {"when_connected"}`: `StaysListening` | violated in 18 states |
| `before_60422_callbacks` | `Races = {"callbacks"}`, unsubscribes: `Confirmed` | violated in 35 states |
| `before_60422_shutdown_during_reconnect` | one subscription, a drop and a shutdown: `NoCrash` | violated in 25 states |
| `before_60422_shutdown_while_connecting` | one subscription, `Races = {"when_connected"}` and a shutdown, no drop: `NoCrash` | violated in 14 states |
| `before_60422_shutdown_then_subscribe` | two streams, a shutdown at any moment, no drop: `ShutdownEnds` | violated in 45 states |
| `before_60441` | the code before #60441, two streams, a shutdown at any moment, no drop: `StaysShutDown` | violated in 5 states |
| `before_60441_subscription`, `before_60441_subscribe` | the same: `NoSubscriptionLeft`, and `NoSubscribeAfterShutdown` | violated in 11 states each |
| `before_60441_restart` | the same with the order of #60442: `NoCrash` | violated in 18 states |
| `before_60442` | the code before #60442, `Restart = "executor"`, a shutdown once no task is left, no drop: `NoCrash` | violated in 17 states |
| `before_60442_shutdown_anytime` | the same with two streams and a shutdown at any moment | violated in 17 states |
| `before_60450` | the code before #60450, one stream, a shutdown at any moment and subscribes after it, no drop: `NoConfirmationAfterShutdown` | violated in 12 states |
| `before_60472` | the code before #60472, the PostgreSQL adapter, two streams, a shutdown at any moment and subscribes after it, no drop: `StaysShutDown` | violated in 4 states |
| `before_60472_subscribe` | the same: `NoSubscribeAfterShutdown` | violated in 11 states |
| `before_60472_confirmation` | the same with one stream: `NoConfirmationAfterShutdown` | violated in 17 states |
| `before_60472_restart` | the same with two streams: `NoCrash` | violated in 13 states |
| `before_60480` | the code before #60480, two subscriptions to one stream, `Thread.new` may raise in `add_channel`: `ConfirmedListens` | violated in 16 states |
| `before_60480_pg` | the same with the PostgreSQL adapter | violated in 20 states |
| `before_60480_timeout` | three subscriptions to two streams, the write of a SUBSCRIBE may time out on a connection that stays open: `ConfirmedListens` | violated in 41 states |

### Designs that are not in rails/rails

The designs each fix was chosen from, and each half of a fix alone. Their tables are with the replay they belong to, below:

- [#60422](#the-designs-60422-was-chosen-from): `fix_order`, `fix_order_sentinel`, `fix_lock_settle`, `fix_guard`, `fix_flag_while_connecting`;
- [#60441](#the-design-60441-was-not): `fix_stopped_listener*`;
- [#60450](#the-design-60450-was-not): `fix_forgets*`;
- [#60472](#the-design-60472-was-not): `fix_pg_stopped*`, `pg_listener_alone`, `pg_guard_alone`;
- [#60480](#60480-needs-each-of-its-parts): `forget_alone`, `forget_alone_stale`, `rescue_alone`, `timeout_rescued`, `timeout_rescued_unconfirmed`, `reraise_no_pop`, `fix_close*`.


### Checked once, not in `bin/check`

These have more than a million states, so they are not in `bin/check`. Each was checked once with manyan when it was moved out; the tables above say what each checks.

| Configuration | Result |
|---|---|
| `fix_stopped_listener_restart_leaves` | holds, 1,076,225 states |
| `forget_alone_stale` | `ConfirmedListens` violated, as expected, after 4,317,942 states |
| `leaves_shutdown` | holds, 1,271,432 states |
| `leaves_two_streams` | holds, 1,496,306 states |
| `settles_drops` | holds, 1,723,359 states |
| `settles_shutdown_anytime` | holds, 1,271,432 states |

## Replays

### #59751: the worker and the callback of `stream_from` both sent the confirmation

`before_59751`: a channel that streams has two callers of `ensure_confirmation_sent`, the end of `subscribe_to_channel` on the worker, and the success callback of `stream_from`, which the subscription adapter runs on another thread once the stream is subscribed. Each decrements the counter, reads it, and calls `transmit_subscription_confirmation`, which tested `subscription_confirmation_sent?` and set it only once the confirmation was transmitted. Both read the counter at zero and both passed the test before either set the flag, so the client was sent `confirm_subscription` twice. It takes one subscription and no fault.

**Fix.** [#59751](https://github.com/rails/rails/pull/59751) has `transmit_subscription_confirmation` claim the confirmation with `Concurrent::AtomicBoolean#make_true` before it sends it, and return when another caller has claimed it. The model had checked the pull request before it was merged, and its change to `actioncable/lib` was merged as it was. With it `ConfirmedOnce` holds with rejections, unsubscribes and a drop (`confirmed_once` and `async_confirmed_once`).

```mermaid
sequenceDiagram
  autonumber
  participant W as worker thread<br/>subscribe_to_channel
  participant T as streamer task<br/>the callback of stream_from
  participant C as client
  W->>W: ensure_confirmation_sent:<br/>the counter goes from 2 to 1
  T->>T: ensure_confirmation_sent:<br/>the counter goes from 1 to 0
  W->>W: defer_subscription_confirmation? is false
  T->>T: defer_subscription_confirmation? is false
  alt before #35;59751
    W->>W: subscription_confirmation_sent? is false
    T->>T: subscription_confirmation_sent? is false
    W->>C: confirm_subscription
    rect rgb(255, 225, 225)
      T->>C: confirm_subscription
      Note over T,C: ✗ ConfirmedOnce
    end
  else since #35;59751
    W->>W: @subscription_confirmation_claimed.make_true is true
    T->>T: make_true is false: return
    W->>C: confirm_subscription
  end
```

**Ruby.** `double_confirmation_test.rb` replays it on the real `Channel::Base`, through `subscribe_to_channel` and the success callback of `stream_from`: it holds the worker between its decrement and its read of the counter, and the callback inside the transmit of its confirmation. It passes on `5a046ace6cf`, `81294c50497` and `00014aad7de`, and fails on `2f95bdff2db1`, the parent of #59751, with two confirmations.

### #59969: a subscriber that was rejected or unsubscribed stayed in `@subscribers`

`before_59969`, `before_59969_unsubscribe`, `before_59969_async`: a subscription that rejects after `stream_from`, or that unsubscribes, posts a `remove_subscriber` task after the `add_subscriber` task of its stream. `SubscriberMap::Async` posted each to the "streamer" executor, a pool that keeps no order between its tasks: the `remove_subscriber` ran first and found nothing, and the subscriber was added afterwards and stayed. The broadcasts of its stream went on to a subscription that was gone.

**Before #59969,** `before_59969`:

```mermaid
sequenceDiagram
  autonumber
  participant W as worker thread
  participant X as streamer executor<br/>any of its threads
  participant M as SubscriberMap
  W->>X: stream_from: @executor.post { add_subscriber }
  W->>X: stop_all_streams: @executor.post { remove_subscriber }
  X->>M: remove_subscriber: the channel<br/>is not in @subscribers, return
  X->>M: add_subscriber: @subscribers[channel] << subscriber
  rect rgb(255, 225, 225)
    Note over X,M: ✗ NoLeak: the subscriber stays
  end
```

The description of #59969 says the Redis adapter adds subscribers in the calling thread and was not run. On `5a046ace6cf` its `Listener` is a `SubscriberMap::Async`, so it had the same leak.

**Fix.** [#59969](https://github.com/rails/rails/pull/59969) posts both through one `Concurrent::SerializedExecution`, so they run one at a time in the order they were posted. That fixes the Redis adapter's listener too, and #59969 has a test for it. The change to `actioncable/lib` was merged as the model had checked it. With it `NoLeak` holds with rejections and unsubscribes (`no_leak` and `async_no_leak`).

**Since #59969:**

```mermaid
sequenceDiagram
  autonumber
  participant W as worker thread
  participant E as @serial_execution<br/>on the streamer executor
  participant M as SubscriberMap
  W->>E: stream_from: @serial_execution.post(@executor) { add_subscriber }
  W->>E: stop_all_streams: @serial_execution.post(@executor) { remove_subscriber }
  E->>M: add_subscriber: @subscribers[channel] << subscriber
  E->>M: remove_subscriber: @subscribers.delete channel
  Note over E,M: one task at a time, in the order of the posts
```

**Ruby.** No test here is for the leak: #59969 has its own, with an executor that runs the newest task first. They were run on `1a2f7b3483a`, the merge of #59969, and on `49ed62d584f`, its parent. `test/channel/rejection_test.rb`, `subscriber_map_test.rb` and `subscription_adapter/redis_test.rb` pass on the first. On the second, two tests of the rejection test fail and one test of each of the other two, each with the subscriber left in the map.

### #59023: a confirmation kept across a reconnect was taken by the next subscriber

`before_59023` is the second case of [#58940](https://github.com/rails/rails/issues/58940). A channel that had a `SUBSCRIBE` in flight when the connection dropped kept its callback in `@subscribe_callbacks`. When its last subscriber left before the listener resubscribed, `resubscribe` skipped the channel, and the callback stayed. The next subscriber of that channel queued its own behind it, so the acknowledgement of its `SUBSCRIBE` ran the callback of the subscriber that left, and the one that stays was never confirmed.

A channel with several callbacks pending across a reconnect got one acknowledgement for all of them, and ran only the first.

**Fix.** [#59023](https://github.com/rails/rails/pull/59023) has `Listener#resubscribe` drop the callbacks of the channels that have no subscriber, and merge the callbacks of each other channel into one entry, which the one acknowledgement runs. The listener posts each callback of that entry.

`before_59023`, with subscription 1 that leaves and subscription 2 that stays, both of one channel:

```mermaid
sequenceDiagram
  autonumber
  participant T as streamer tasks<br/>add_subscriber, remove_subscriber
  participant L as listener thread
  participant R as Redis
  T->>T: add_channel for 1:<br/>@subscribe_callbacks[channel] is [1]
  L--xR: the connection drops
  T->>T: remove_subscriber for 1: the channel<br/>leaves @subscribers, the callback stays
  T->>T: add_channel for 2:<br/>@subscribe_callbacks[channel] is [1, 2]
  L->>L: reset, retry_connecting?, and it connects again
  alt before #35;59023
    L->>R: resubscribe: one SUBSCRIBE for the channel
    R-->>L: one acknowledgement
    L->>T: callbacks.shift: posts the callback of 1
    rect rgb(255, 225, 225)
      Note over T,L: ✗ Confirmed: 2 stays and is never confirmed
    end
  else since #35;59023
    L->>L: resubscribe: @subscribe_callbacks[channel] is [[1, 2]]
    L->>R: one SUBSCRIBE for the channel
    R-->>L: one acknowledgement
    L->>T: posts each callback of the entry: 2 is confirmed
  end
```

**What the model found in its first version.** The model was written with the first version of #59023, which did that in `Listener#reset`. There, a subscriber that leaves while the listener sleeps in `retry_connecting?` removes its channel after the callbacks were dropped, and its callback stayed: the same bug, in the window where a client is most likely to leave, since its stream is silent. The merged version does it in `resubscribe`, once the listener is connected again, so it sees every subscriber that left while it was away. With it `Confirmed` holds with unsubscribes at any time and two drops (`confirmed_after_drops`).

`before_59023_in_backoff` replays the code before #59023, where the shortest trace needs no unsubscribe in the backoff.

**Ruby.** `stale_confirmation_test.rb` replays the case of the backoff on the real `Listener`, with stand-ins for Redis: it drops the connection before Redis acknowledges a `SUBSCRIBE`, removes the subscriber while the listener sleeps, and subscribes another. It passes on `81294c50497`, the merge of #59023, and on `00014aad7de`, and fails on `3e89f77a1f0`, its parent, where the callback of the subscriber that left takes the acknowledgement.

### #59043: a listener that gave up stayed dead, and a new one forgot the channels

`before_59043` is [#58939](https://github.com/rails/rails/issues/58939): the listener gave up once its `reconnect_attempts` ran out, a new channel started another thread, and the channels the first one had were never sent to Redis.

**Before #59043,** `before_59043`, with `reconnect_attempts: 1`:

```mermaid
sequenceDiagram
  autonumber
  participant T as streamer tasks<br/>add_subscriber
  participant L as listener thread
  participant N as the thread<br/>that replaces it
  participant R as Redis
  T->>L: add_channel "a": Thread.new,<br/>@when_connected << SUBSCRIBE a
  L--xR: ConnectionError: Redis is unreachable
  L->>L: reset: @when_connected.clear,<br/>retry_connecting?, when_connected { resubscribe }
  L--xR: ConnectionError again
  L->>L: reset, and retry_connecting? is false:<br/>the thread ends
  T->>N: add_channel "b": ensure_listener_running<br/>replaces the dead thread
  N->>R: SUBSCRIBE _action_cable_internal, SUBSCRIBE b
  rect rgb(255, 225, 225)
    Note over N,R: ✗ Listening: "a" has a subscriber,<br/>and Redis is never sent SUBSCRIBE a
  end
```

`before_59043_gives_up` is what the review of #59043 found: a listener that gave up stays dead until a channel that has no subscriber yet is subscribed. Until then no broadcast arrives, and a subscriber of a channel the listener tracks is confirmed all the same.

`before_59043_shutdown_after_drop`: the `UNSUBSCRIBE` of a shutdown is written to a connection that drops before Redis answers it. The listener connected again and resubscribed, and nothing told it to stop: `Thread.pass while @thread.alive?` spun forever.

**Fix.** [#59043](https://github.com/rails/rails/pull/59043) is two commits.

- The first has `ensure_listener_running`, when it replaces a dead thread, forget the client and queue a `resubscribe`.
- The second has the listener never give up: once the schedule of `reconnect_attempts` is used up it keeps retrying, waiting 1, 2, 4, 8, 16 and then 30 seconds, with 20% of jitter. So that a shutdown can still end it, `shutdown` sets `@stopping` under `@subscription_lock` and broadcasts `@stopped`, and `retry_connecting?` reads `@stopping` before it waits, under the lock before the wait on `@stopped`, and after it.

**Since #59043,** the same outage:

```mermaid
sequenceDiagram
  autonumber
  participant T as streamer tasks<br/>add_subscriber
  participant L as listener thread
  participant R as Redis
  T->>L: add_channel "a": Thread.new,<br/>@when_connected << SUBSCRIBE a
  L--xR: ConnectionError: Redis is unreachable
  L->>L: reset: @when_connected.clear
  loop until Redis is back, also once reconnect_attempts is used up
    L->>L: retry_connecting?: wait_to_reconnect(delay),<br/>then when_connected { resubscribe }, retry
  end
  T->>T: add_channel "b":<br/>@when_connected << SUBSCRIBE b
  L->>R: SUBSCRIBE _action_cable_internal
  L->>R: resubscribe: SUBSCRIBE a, b
  Note over T,L: a thread that died for another reason is replaced<br/>by one that has resubscribe in @when_connected too
```

The shutdown after a drop, `before_59043_shutdown_after_drop`:

```mermaid
sequenceDiagram
  autonumber
  participant S as restart thread<br/>Listener#35;shutdown
  participant L as listener thread
  participant R as Redis
  L--xR: the connection drops
  alt before #35;59043
    S--xR: UNSUBSCRIBE, which is lost
    S->>S: Thread.pass while @thread.alive?
    L->>L: reset, retry_connecting? is true
    L->>R: connects again, resubscribe
    rect rgb(255, 225, 225)
      Note over S,L: ✗ ShutdownEnds: nothing tells<br/>the listener to stop
    end
  else since #35;59043
    Note over S: holds @subscription_lock
    S->>L: @stopping = true, @stopped.broadcast
    S--xR: UNSUBSCRIBE, which is lost
    Note over S: holds no lock
    L->>L: reset, retry_connecting?:<br/>return false if @stopping
    L-->>S: the thread ends, and shutdown returns
  end
```

With both, `StaysListening` holds with drops and an outage (`drop`, `never_gives_up`), and `Listening` too. Since #59043 the listener reads `@stopping` in `retry_connecting?` and ends, which closes the shutdown after a drop. The model also has that write raising in `shutdown`, which then does not wait.

**The shutdown of a listener that never gives up.** The model checks it at its granularity in Ruby (`shutdown_drop`, `shutdown_outage`, `shutdown_anytime`, `leaves_shutdown`):

- `ShutdownEnds` holds, and `ShutdownReturns` holds with Redis that never comes back (`shutdown_returns`), as the listener reads `@stopping` before it connects again.
- `ShutdownWakes` holds: a listener that waits on `@stopped` once `@stopping` is set was woken.
- Two changes to the code each break `ShutdownWakes`, checked once: reading `@stopping` outside the lock before the wait, where a broadcast that comes between the read and the wait is lost and the listener sleeps for its delay; and a `shutdown` without the broadcast. Neither would make the shutdown wait forever, since the wait has a timeout of at most 36 seconds.

**Ruby.** `listener_gives_up_test.rb` replays the first two against a real Redis server (8.10), after the script of #59043's review: it kills the listener's connection with `reconnect_attempts: 0`. Once the schedule is used up the listener reconnects all the same, the channel it had gets broadcasts again, a second subscriber of it too, and a new channel works alongside it. Both tests pass on `66c520b0966` and `00014aad7de`, and fail on `81294c50497`, where the listener stays dead and the new one forgets the channel.

`listener_shutdown_test.rb` replays the shutdown after a drop with a stand-in for Redis that takes the `UNSUBSCRIBE` and then drops. The test passes on `66c520b0966` and `00014aad7de`, and fails on `81294c50497`, where the shutdown never returns.

### #60422: the windows of the listener

#60422 closes six findings of this model, and one that this work found on the way:

- **`before_60422_when_connected`:** `Listener#listen` wrote `@subscribed_client` and emptied `@when_connected` without `@subscription_lock`. `add_channel`, under that lock, read `@subscribed_client` as `nil`; the listener set it, found `@when_connected` empty and went on to wait for events; `add_channel` then added its `SUBSCRIBE` to `@when_connected`, where nothing looked until the connection dropped. No broadcast arrived, the first subscriber was never confirmed, and later ones were confirmed at once. It took one subscription and no fault, at the first subscribe of a process or after any reconnect.
- **`before_60422_when_connected_unsubscribe`:** with an `UNSUBSCRIBE` in that place the listener stayed subscribed to a channel nobody had.
- **`before_60422_sentinel`:** `listen` wrote `@subscribed_client` before it subscribed to `INTERNAL_CHANNEL`, the subscription that keeps Redis's count above zero ([#57690](https://github.com/rails/rails/pull/57690)). In between, a `remove_channel` found a client and sent its `UNSUBSCRIBE` at once, before the `SUBSCRIBE` of that channel, which still waited in `@when_connected`. Redis answered it with a count of zero, and the listener's loop ended on it, without any outage.
- **`before_60422_callbacks`:** the listener shifted a callback, tested `callbacks.empty?` and deleted the channel from `@subscribe_callbacks`, in three steps without `@subscription_lock`. Between the test and the delete, the last subscriber left and another came: `add_channel` added its callback to the array the listener then deleted, and that subscription was never confirmed, though it got broadcasts.
- **`before_60422_shutdown_during_reconnect`:** `Listener#shutdown` found no client and added its block to `@when_connected`, the listener added `resubscribe` behind it and connected, and the block of the shutdown sent `UNSUBSCRIBE` and set `@subscribed_client` to `nil`, which `resubscribe` then called: `NoMethodError`, in a thread with `abort_on_exception`, so it is raised in the main thread. `Server#restart` calls `shutdown` on every code reload in development. On `81294c50497` the shutdown could come at any time while the listener slept; since #59043 the listener reads `@stopping` after its wait, and the shutdown has to come between that read and `when_connected { resubscribe }`, a few method returns.
- **`before_60422_shutdown_while_connecting`:** the same error without any drop. The listener had written `@subscribed_client` and not yet emptied `@when_connected`, where the `SUBSCRIBE` of the first channel waited. `shutdown` found a client, sent `UNSUBSCRIBE` and set `@subscribed_client` to `nil`, and the block of that channel then called it.
- **`before_60422_shutdown_then_subscribe`**, which this work found: a shutdown at any moment, while a task of the executor is still queued. The shutdown's `UNSUBSCRIBE` ends the listener, and an `add_subscriber` of a channel without subscribers then runs `ensure_listener_running`, which replaces the dead thread with a new one, and since #59043 clears `@stopping`. `Thread.pass while @thread.alive?` reads `@thread` each time, and spins on the new thread, which never ends. It is on `81294c50497` too, which replaced a dead thread already.

**Before #60422.** `before_60422_when_connected`, the first subscribe of a process:

```mermaid
sequenceDiagram
  autonumber
  participant T as streamer task<br/>add_subscriber
  participant L as listener thread<br/>Listener#35;listen
  participant R as Redis
  Note over T: holds @sync and @subscription_lock
  T->>L: ensure_listener_running: Thread.new
  T->>T: when_connected: @subscribed_client is nil
  Note over L: holds no lock
  L->>L: @subscribed_client = pubsub_client
  L->>R: SUBSCRIBE _action_cable_internal
  L->>L: @when_connected is empty: on to next_event
  rect rgb(255, 225, 225)
    T->>T: @when_connected << the SUBSCRIBE
    Note over T,R: ✗ Listening: nothing looks at @when_connected<br/>until the connection drops
  end
```

`before_60422_sentinel`, a subscriber that leaves while the listener connects:

```mermaid
sequenceDiagram
  autonumber
  participant T as streamer tasks<br/>add_subscriber, remove_subscriber
  participant L as listener thread<br/>Listener#35;listen
  participant R as Redis
  T->>T: add_channel: @subscribed_client is nil,<br/>@when_connected << SUBSCRIBE channel
  Note over L: holds no lock
  L->>L: @subscribed_client = pubsub_client
  Note over T: remove_subscriber, holds @sync and @subscription_lock
  T->>R: remove_channel: there is a client,<br/>UNSUBSCRIBE channel
  R-->>L: unsubscribe, with a count of 0
  L->>R: SUBSCRIBE _action_cable_internal
  L->>R: @when_connected.shift.call: SUBSCRIBE channel
  rect rgb(255, 225, 225)
    L->>L: next_event: the unsubscribe with 0, break
    Note over L,R: ✗ StaysListening: the thread ends,<br/>with no outage
  end
```

`before_60422_shutdown_during_reconnect`, a shutdown as the listener comes back from `retry_connecting?`:

```mermaid
sequenceDiagram
  autonumber
  participant S as restart thread<br/>Listener#35;shutdown
  participant L as listener thread
  participant R as Redis
  L->>L: retry_connecting? returns true:<br/>@stopping is not set yet
  Note over S: holds @subscription_lock
  S->>S: @stopping = true
  S->>S: when_connected: no client,<br/>@when_connected << its block
  Note over S: holds no lock
  L->>L: when_connected { resubscribe }:<br/>@when_connected << resubscribe, retry
  L->>R: connects, SUBSCRIBE _action_cable_internal
  L->>R: the block of the shutdown: UNSUBSCRIBE,<br/>@subscribed_client = nil
  rect rgb(255, 225, 225)
    L->>L: resubscribe: @subscribed_client.call
    Note over L,R: ✗ NoCrash: NoMethodError,<br/>raised in the main thread too
  end
```

`before_60422_shutdown_then_subscribe`, a shutdown while an `add_subscriber` is queued:

```mermaid
sequenceDiagram
  autonumber
  participant S as restart thread<br/>Listener#35;shutdown
  participant T as streamer task<br/>add_subscriber
  participant L as listener thread
  participant N as the thread<br/>that replaces it
  S->>L: @stopping = true, UNSUBSCRIBE
  L->>L: next_event: the unsubscribe with 0,<br/>the thread ends
  Note over T: holds @sync and @subscription_lock
  T->>N: ensure_listener_running replaces the dead thread:<br/>@thread = Thread.new, @stopping = false
  rect rgb(255, 225, 225)
    S->>N: Thread.pass while @thread.alive?
    Note over S,N: ✗ ShutdownEnds: it reads @thread each time,<br/>and the new thread never ends
  end
```

**Fix.** [#60422](https://github.com/rails/rails/pull/60422) is the three designs this model checked, reusing the flag of #59043:

| Design | Constant | Ruby | Closes |
|---|---|---|---|
| the connect under the locks | `ConnectsLocked = "sync"` | `Listener#listen` takes `@sync` and then `@subscription_lock`, returns if `@stopping` is set, subscribes to `INTERNAL_CHANNEL`, writes `@subscribed_client` and empties `@when_connected`, and leaves both. `resubscribe`, which runs there, takes no lock | `before_60422_when_connected`, `_when_connected_unsubscribe`, `_sentinel`, `_shutdown_while_connecting` |
| the callbacks under the lock | `LocksCallbacks` | the listener shifts, tests and deletes under `@subscription_lock`, and posts the callbacks once it has left it | `before_60422_callbacks` |
| shutdown by the flag | `Stops = "flag"` | `Listener#shutdown`, under `@subscription_lock`, sets #59043's `@stopping`, broadcasts `@stopped`, sends `UNSUBSCRIBE` only if there is a client, rescuing `ConnectionError`, and joins the thread it read there. The listener reads `@stopping` before each `next_event`, which returns after 60 seconds without an event | `before_60422_shutdown_during_reconnect`, `_shutdown_then_subscribe` |

**Since #60422.** The connect under the locks, which closes the first two above. The task and the listener each wait for `@sync`, so either the SUBSCRIBE is queued before the listener empties `@when_connected`, or `add_channel` finds a client:

```mermaid
sequenceDiagram
  autonumber
  participant T as streamer task<br/>add_subscriber
  participant L as listener thread<br/>Listener#35;listen
  participant R as Redis
  Note over T: holds @sync and @subscription_lock
  T->>L: ensure_listener_running: Thread.new
  L->>L: @sync.synchronize: waits
  T->>T: when_connected: @subscribed_client is nil,<br/>@when_connected << the SUBSCRIBE
  Note over T: holds no lock
  Note over L: holds @sync and @subscription_lock
  L->>L: return if @stopping
  L->>R: SUBSCRIBE _action_cable_internal
  L->>L: @subscribed_client = pubsub_client
  L->>R: @when_connected.shift.call: SUBSCRIBE channel
  Note over L: holds no lock
  L->>R: until @stopping: next_event(60)
```

The callbacks under the lock, `before_60422_callbacks`. Subscription 1 has left, the acknowledgement of its SUBSCRIBE is still to be read, and subscription 2 comes:

```mermaid
sequenceDiagram
  autonumber
  participant T as streamer task<br/>add_subscriber for 2
  participant L as listener thread
  participant R as Redis
  R-->>L: next_event: the acknowledgement for 1
  alt before #35;60422
    L->>L: callbacks.shift, and posts it
    L->>L: callbacks.empty? is true
    Note over T: holds @sync and @subscription_lock
    T->>T: @subscribe_callbacks[channel] << the callback of 2
    T->>R: SUBSCRIBE channel
    Note over T: holds no lock
    L->>L: @subscribe_callbacks.delete(chan)
    rect rgb(255, 225, 225)
      R-->>L: the acknowledgement for 2: no callback
      Note over T,L: ✗ Confirmed: 2 is never confirmed
    end
  else since #35;60422
    Note over L: holds @subscription_lock
    L->>L: pending.shift, and<br/>@subscribe_callbacks.delete(chan) if pending.empty?
    Note over L: holds no lock
    L->>T: @executor.post(&callback)
    Note over T: holds @sync and @subscription_lock
    T->>T: @subscribe_callbacks[channel] << the callback of 2
    T->>R: SUBSCRIBE channel
    R-->>L: the acknowledgement for 2: its callback is posted
  end
```

The shutdown by the flag, with the listener where `before_60422_shutdown_during_reconnect` has it:

```mermaid
sequenceDiagram
  autonumber
  participant S as restart thread<br/>Listener#35;shutdown
  participant L as listener thread
  participant R as Redis
  L->>L: retry_connecting? returns true:<br/>@stopping is not set yet
  Note over S: holds @subscription_lock
  S->>S: @stopping = true, @stopped.broadcast
  S->>S: no @subscribed_client: no UNSUBSCRIBE,<br/>and nothing added to @when_connected
  Note over S: holds no lock
  S->>L: thread.join
  L->>L: when_connected { resubscribe }, retry
  L->>R: connects
  Note over L: holds @sync and @subscription_lock
  L->>L: listen: return if @stopping
  L-->>S: the thread ends, and shutdown returns
```

**The lock order** is `@sync` and then `@subscription_lock`, in `add_subscriber` and `remove_subscriber`, and in `listen`. The listener takes `@subscription_lock` alone for a callback and in `wait_to_reconnect`, and `shutdown` takes it alone and joins outside it. Nothing takes `@sync` while it holds `@subscription_lock`.

`@subscription_lock` is a `Mutex`, which raises when the thread that holds it takes it again: `resubscribe` takes no lock, and runs only from `@when_connected`, which `listen` empties with both held. The `when_connected { resubscribe }` of `ensure_listener_running` and of the retry always queues it, since `@subscribed_client` is `nil` there and only `listen` sets it.

The model has the merged code at each new step: each lock `listen` takes, each read of `@stopping`, each command and each post. The configurations of current main hold with it, `Settles` too: no lock is waited for forever.

**What it left.** `shutdown_then_subscribe` held with #60422 because `shutdown` joins the thread it read under the lock, and returns. The new thread that the `add_subscriber` started stayed, with its connection, and so did one that a subscribe started after a shutdown that found no thread. That was the finding #60441 closes.

**Ruby.** `listener_races_test.rb` and `listener_shutdown_test.rb` replay them on the real `Listener`, with stand-ins for Redis, each holding a thread where the finding needs it: `add_channel` between its read of `@subscribed_client` and its append, the internal `SUBSCRIBE`, the delete of the callbacks, the listener just after `retry_connecting?` has returned, the listener at the internal `SUBSCRIBE` while it connects, and the first look of `shutdown` at the thread. The shutdown test also has an `UNSUBSCRIBE` that raises in `shutdown`, and one that Redis never answers, where `shutdown` returns once `next_event` does.

They pass on `00014aad7de`, and fail on `0393f0a41c1`, its parent, where the stand-ins reproduce each finding: the three tests of the races fail, and of the six of the shutdown, five fail or end with `NoMethodError` or `ConnectionError`. The sixth is the shutdown after a drop of #59043, which passes there.

#### The designs #60422 was chosen from

The model checked these before #60422 was written. Each is the code before #60422 with one change.

| Configuration | Meaning | Result |
|---|---|---|
| `fix_order`, `fix_order_sentinel` | only the internal subscription before the write of `@subscribed_client`, without a lock | `Listening` violated in 11 states; `StaysListening` holds, 19,859 states |
| `fix_lock_settle` | `@subscription_lock` alone around the connect, and `resubscribe` takes `@sync` inside it | `Settles` violated |
| `fix_guard` | `resubscribe` sends nothing when `@subscribed_client` is `nil`: `NoCrash`, `ShutdownEnds`, `ShutdownWakes` | holds, 778 states |
| `fix_flag_while_connecting` | the shutdown by the flag without the connect under the locks, a shutdown while the listener connects | `NoCrash` violated in 15 states |

- **`fix_order`:** moving the internal subscription before the write of `@subscribed_client`, without a lock, closes `before_60422_sentinel` and nothing else.
- **`fix_lock_settle`:** with `@subscription_lock` alone, `resubscribe` waits for `@sync` while a `remove_subscriber` that holds it waits for `@subscription_lock`, and neither ends. That is why `listen` takes `@sync` first.
- **`fix_flag_while_connecting`:** the shutdown by the flag needs the connect under the locks. Without it, a shutdown between the listener's write of `@subscribed_client` and the end of its loop over `@when_connected` still ends the thread with `NoMethodError`.
- **`fix_guard`:** a guard in `resubscribe` closed the `NoMethodError` and left the shutdown that never returned, before #59043. With #59043's reads of `@stopping` it closes both shutdowns after a drop, but not the one while the listener connects.

`fix_lock_settle`, why `listen` takes `@sync` first:

```mermaid
sequenceDiagram
  autonumber
  participant T as streamer task<br/>remove_subscriber
  participant L as listener thread<br/>Listener#35;listen
  Note over L: holds @subscription_lock
  L->>L: @subscribed_client = pubsub_client
  Note over T: holds @sync
  T->>T: @subscribers.delete channel
  L->>L: @when_connected.shift.call: resubscribe
  rect rgb(255, 225, 225)
    L->>T: @sync.synchronize: waits for the task
    T->>L: remove_channel: @subscription_lock.synchronize<br/>waits for the listener
    Note over T,L: ✗ Settles: neither ends
  end
```

### #60441: a subscribe that reached the adapter once it was shut down started a listener that nothing ended

`before_60441`: `Listener#shutdown` has returned, and an `add_subscriber` of a channel without subscribers runs. `add_channel` calls `ensure_listener_running`, which started a thread if there never was one, or replaced the dead one and cleared `@stopping`. The new thread connected to Redis and subscribed (`before_60441_subscription`, `before_60441_subscribe`). `Server#restart` had dropped the adapter by then, so nothing shut that listener down again.

The shortest trace is a shutdown that found no thread, five states; the same holds after a shutdown that ended a thread. Without a task that is queued or a subscribe that comes late, the three properties held (`shutdown`, `shutdown_drop`, `shutdown_outage`).

Two paths reached it on `00014aad7de`, where the model found it, both through `Server#restart`, which every code reload in development calls:

- **A task that was queued.** `stream_from` reads `server.pubsub` in the worker and posts the `add_subscriber` to the adapter's executor. `Server#restart` shut that executor down, which still ran what it had queued, and then the adapter. Since #60442 it is the adapter and then the executor, which still runs what it has queued. A task that ran after that restarted the listener of the adapter the server dropped.
- **A subscribe that comes late.** A channel that is still in `subscribe_to_channel` when the server restarts has the old adapter. Its executor rejects the post, and `Concurrent::SerializedExecution` then runs the `add_subscriber` in the caller.

**Fix.** [#60441](https://github.com/rails/rails/pull/60441) is the design the model had checked as `StaysStopped = "channel"`, and its change to `actioncable/lib` is that design:

- `Listener#shutdown` sets `@stopping` and broadcasts `@stopped` before it looks for a thread;
- `Redis#shutdown` calls it on a listener it creates if it has none;
- `add_channel` and `remove_channel` return once `@stopping` is set, under `@subscription_lock`;
- `ensure_listener_running` no longer clears it.

`before_60441`, a shutdown that finds no thread while an `add_subscriber` is queued:

```mermaid
sequenceDiagram
  autonumber
  participant S as restart thread<br/>Listener#35;shutdown
  participant T as streamer task<br/>add_subscriber
  participant L as listener thread
  participant R as Redis
  Note over T: holds @sync
  T->>T: @subscribers[channel] << subscriber
  alt before #35;60441
    Note over S: holds @subscription_lock
    S->>S: return if @thread.nil?
    Note over T: holds @sync and @subscription_lock
    rect rgb(255, 225, 225)
      T->>L: add_channel: ensure_listener_running, Thread.new
      Note over T,L: ✗ StaysShutDown
      L->>R: SUBSCRIBE _action_cable_internal, SUBSCRIBE channel
      Note over L,R: ✗ NoSubscribeAfterShutdown, NoSubscriptionLeft
    end
  else since #35;60441
    Note over S: holds @subscription_lock
    S->>S: @stopping = true, @stopped.broadcast
    S->>S: return if @thread.nil?
    Note over T: holds @sync and @subscription_lock
    T->>T: add_channel: return if @stopping
    Note over T,L: no thread, no callback, no SUBSCRIBE
  end
```

A subscribe after the shutdown starts nothing: the subscriber is added to `@subscribers` of an adapter the server has dropped, and the confirmation of a channel without subscribers is never sent. Raising instead would change nothing a client sees: the task runs in the executor, or in `SerializedExecution` when the executor rejects it, and both rescue and log at debug level.

With it the three properties hold with a shutdown at any moment and subscribes after it (`shutdown_anytime`, `shutdown_then_subscribe`, `leaves_shutdown`), and `ShutdownReturns` and `Settles` (`shutdown_anytime_returns`, `settles_shutdown_anytime`).

Two changes to it each break `StaysShutDown`, checked once before it was written: a `shutdown` that returns before it sets `@stopping` when there is no thread, and `add_channel` reading `@stopping` before it takes `@subscription_lock`.

**The stable branches.** 8-1-stable and 8-0-stable do not replace a dead thread (`@thread ||=`), so a shutdown that ended a listener stays that way; a subscribe after a shutdown that found no thread starts one there too, checked once on `d1451f65fd3` and `6ce96bc4105`. There `stream_from` reads `pubsub` inside the task it posts to the event loop, which `Server#restart` does not shut down, so a queued task gets the new adapter: it takes a first subscribe of the process that has read `pubsub` and not yet called `subscribe` when the server restarts.

**Ruby.** `listener_after_shutdown_test.rb` replays it on the real `Listener` with stand-ins for Redis, after a shutdown that ended a thread and after one that found none. The first two tests of `server_restart_redis_test.rb` replay both paths through `Server#restart` against a Redis server, with the server's own executor: the listener of the adapter that was shut down ran, and `PUBSUB NUMSUB` counted its subscription. They pass on `2f43647cb57`, the merge of #60441, and fail on `c3e5b4626f0`, its first parent, three runs each.

#### The design #60441 was not

`"listener"`: `ensure_listener_running` starts no thread once `@stopping` is set, and `add_channel` still adds the callback and queues its block, which nothing runs. It holds the same properties, with #60442 and without it:

| Configuration | Meaning | Result |
|---|---|---|
| `fix_stopped_listener` | two streams, a shutdown at any moment and subscribes after it, no drop: `NoCrash`, `ShutdownEnds`, `ShutdownWakes`, `StaysShutDown`, `NoSubscriptionLeft`, `NoSubscribeAfterShutdown` | holds, 41,192 states |
| `fix_stopped_listener_drop` | one subscription and a drop: the same | holds, 3,230 states |
| `fix_stopped_listener_leaves`, `fix_stopped_listener_settles` | unsubscribes, a drop, an outage and a shutdown at any moment: every property of `main` and those; and `Settles` | holds, 939,230 states |
| `fix_stopped_listener_quiet` | a drop, an outage, and a shutdown once no task is left: the same | holds, 58,326 states |
| `fix_stopped_listener_returns` | a shutdown at any moment, Redis may stay unreachable: `ShutdownReturns` | holds, 300,746 states |
| `fix_stopped_listener_restart`, `fix_stopped_listener_restart_leaves` | with the order of #60442: the properties of `fix_stopped_listener`, and of `fix_stopped_listener_leaves` | holds, 49,869 and 1,076,225 states |

### #60442: `Server#restart` shut the executor down before the adapter, and the listener's next post raised

`before_60442`: `Server#restart` called `@executor.shutdown` and then `@pubsub.shutdown`. In between the listener still ran. When it read an acknowledgement or a message there, it posted the confirmation or the `invoke_callback` to an executor that rejected it: `RejectedExecutionError`, which the thread does not rescue, raised in the main thread by `abort_on_exception`. The window was two statements wide, and `Concurrent::ThreadPoolExecutor#shutdown` does not wait.

**Before #60442:**

```mermaid
sequenceDiagram
  autonumber
  participant S as restart thread<br/>Server#35;restart
  participant X as streamer executor
  participant L as listener thread
  participant R as Redis
  S->>X: @executor.shutdown
  R-->>L: next_event: an acknowledgement, or a message
  rect rgb(255, 225, 225)
    L-xX: @executor.post
    Note over X,L: ✗ NoCrash: RejectedExecutionError,<br/>raised in the main thread too
  end
  S->>L: @pubsub.shutdown
```

Measured once on `00014aad7de` with the server's own executor, for a listener that a late subscribe had started: the main thread got `Concurrent::RejectedExecutionError`, and Redis still had the connection subscribed to the channel and to `_action_cable_internal`.

**Fix.** [#60442](https://github.com/rails/rails/pull/60442) is the design the model had checked as `Restart = "adapter"`, merged as it was: `Server#restart` shuts the adapter down, which joins the listener, and then the executor.

**Since #60442:**

```mermaid
sequenceDiagram
  autonumber
  participant S as restart thread<br/>Server#35;restart
  participant X as streamer executor
  participant L as listener thread
  participant R as Redis
  S->>L: @pubsub.shutdown: @stopping = true, UNSUBSCRIBE
  R-->>L: next_event: an acknowledgement, or a message
  L->>X: @executor.post
  L-->>S: the thread ends, and thread.join returns
  S->>X: @executor.shutdown
```

Neither pull request closes the other's finding. The order alone still had the listener that a late subscribe started, and that listener posted to the executor `Server#restart` shut down after the adapter (`before_60441_restart`). A listener that stays stopped still posted between the two shutdowns (`before_60442`, `before_60442_shutdown_anytime`). With both, `NoCrash` holds in every configuration of current main that has a shutdown.

**Ruby.** The third test of `server_restart_redis_test.rb` holds `Server#restart` once the executor is shut down and publishes. It passes on `bd3f8d6842d`, the merge of #60442, and ends with that error on `2f43647cb57`, its first parent, three runs each.

### #60450: a subscriber added once the Redis listener was shut down was confirmed when its channel still had one

`before_60450`: since #60441 `add_channel` returns once `@stopping` is set, so a subscriber of a channel without subscribers is never confirmed after a shutdown. But `SubscriberMap#add_subscriber` calls `add_channel` only for a channel that is not in `@subscribers`, and calls the success callback itself for one that is. Nothing takes a channel out of `@subscribers` at a shutdown, so a subscriber added later to a channel that still had one was confirmed, with no listener and no subscription in Redis.

The shortest trace is twelve states:

1. Two subscriptions post their `add_subscriber` for one stream, and the first runs up to `add_channel`.
2. A shutdown that finds no thread sets `@stopping` and returns.
3. `add_channel` returns without a callback, leaving the first subscriber in `@subscribers`.
4. The second `add_subscriber` finds the channel and calls its success callback. With the decrement of its worker the counter is at zero, and `confirm_subscription` is sent.

The same holds for a channel whose subscriber was confirmed before a shutdown that ended the thread. Nothing started and nothing leaked: `StaysShutDown`, `NoSubscriptionLeft`, `NoSubscribeAfterShutdown` and `NoCrash` held.

The paths to it are the two of #60441: an `add_subscriber` still queued in the executor when the server restarts, and one that reaches the old adapter after it. `Server#restart` closes every connection first, and `Socket#transmit` returns when the WebSocket is not alive, so the confirmation of a connection it closed is not sent. A connection that is added while `Server#restart` runs, after `each_connection` and before `connections_map.clear`, is not closed: one of its channels that read `pubsub` before the restart and subscribes after it would be confirmed for a stream that never gets a broadcast. That is read from the code, and not reproduced.

**Fix.** [#60450](https://github.com/rails/rails/pull/60450) is the design the model had checked as `"guard"` of `Forgets`, and its change to `actioncable/lib` is that design: `Listener#add_subscriber` wraps the success callback in `-> { on_success.call unless @stopping }`, with no lock, and leaves `@subscribers` as it is. Every configuration of current main with the Redis adapter has it. With it `NoConfirmationAfterShutdown` is among the properties of the configurations with a shutdown at any moment (`shutdown_anytime`, `shutdown_then_subscribe`, `no_confirmation_after_shutdown`, `leaves_shutdown`).

`before_60450`, the twelve states above, with subscriptions 1 and 2 of one channel:

```mermaid
sequenceDiagram
  autonumber
  participant S as restart thread<br/>Listener#35;shutdown
  participant T as streamer tasks<br/>add_subscriber for 1, then for 2
  participant W as worker thread of 2
  participant C as client of 2
  Note over T: for 1, holds @sync
  T->>T: @subscribers[channel] << subscriber 1
  S->>S: @stopping = true, and return: no thread
  T->>T: add_channel: return if @stopping
  Note over T: for 2, holds @sync
  T->>T: @subscribers[channel] << subscriber 2:<br/>the channel is there, no add_channel
  alt before #35;60450
    T->>T: on_success.call: the counter goes to 0
    rect rgb(255, 225, 225)
      W->>C: ensure_confirmation_sent: confirm_subscription
      Note over W,C: ✗ NoConfirmationAfterShutdown
    end
  else since #35;60450
    T->>T: on_success.call unless @stopping:<br/>the counter stays at 1
    W->>W: ensure_confirmation_sent:<br/>defer_subscription_confirmation? is true
  end
```

**What it promises** is about the subscribers added after the shutdown, and no more. A subscription whose `add_subscriber` ran before `Listener#shutdown` returned can still be sent its confirmation after it, on current main and with the other design (`sent_after_shutdown`, `sent_after_shutdown_one_stream`, `fix_forgets_sent_late`):

- a callback the listener posted is still queued in the executor, which `shutdown` does not wait for;
- a callback has read `@stopping` before the shutdown set it;
- or the callback has run, and the worker sends the confirmation at the end of `subscribe_to_channel`.

Those subscribed while the listener ran. Closing that too would take the executor's tasks into the shutdown, which is not a design here.

**Ruby.** `confirmation_after_shutdown_test.rb` replays it on the real `Listener` with stand-ins for Redis, after a shutdown that ended a thread and after one that found none. Both tests pass on `68048325dc1`, the merge of #60450, and fail on `1bb275c5ef0`, its first parent, three runs each.

#### The design #60450 was not

The two designs it was chosen from are the values of `Forgets`:

| Design | Constant | Ruby |
|---|---|---|
| the callback reads `@stopping`: #60450 | `"guard"` | `Listener#add_subscriber` wraps the success callback in one that returns when `@stopping` is set, read without a lock as the listener's loop reads it. `@subscribers` is left as it is |
| a listener that was shut down forgets its subscribers | `"drop"` and `"clear"` | `add_channel`, when it returns because `@stopping` is set, deletes the channel from `@subscribers`, under the `@sync` of its caller; and `Listener#shutdown`, once it has joined the thread, takes `@sync` and clears `@subscribers`. A shutdown that found no thread returns before that |

| Configuration | Meaning | Result |
|---|---|---|
| `fix_forgets`, `fix_forgets_two_streams` | `"drop"` and `"clear"`, one stream and two, a shutdown at any moment, no drop: the properties of `no_confirmation_after_shutdown` | holds, 36,321 and 47,697 states |
| `fix_forgets_drop` | the same, one subscription and a drop | holds, 3,816 states |
| `fix_forgets_leaves`, `fix_forgets_settles` | the same, unsubscribes, a drop, an outage and a shutdown at any moment: every property of `main` and those; and `Settles` | holds, 898,710 states |
| `fix_forgets_quiet` | the same, a drop, an outage, and a shutdown once no task is left, so without the race | holds, 58,895 states |
| `fix_forgets_returns` | the same, a shutdown at any moment, Redis may stay unreachable: `ShutdownReturns` | holds, 309,189 states |
| `fix_forgets_drop_alone` | `"drop"` without `"clear"`: `NoConfirmationAfterShutdown` | violated in 19 states |
| `fix_forgets_clear_alone` | `"clear"` without `"drop"`: the same | violated in 12 states |
| `fix_forgets_sent_late` | `"drop"` and `"clear"`, one stream, a shutdown at any moment, no drop: `NothingSentAfterShutdown` | violated in 21 states |

Both designs hold `NoConfirmationAfterShutdown` and every other property but `NothingSentAfterShutdown`, with the race and without it.

- **The one that forgets needs both of its halves.** Without the clear, a subscriber that was confirmed before the shutdown keeps its channel in `@subscribers`, and the next one is confirmed (`fix_forgets_drop_alone`). Without the delete, a shutdown that found no thread clears nothing, and neither does one that returned before the first `add_channel` ran (`fix_forgets_clear_alone`, the trace above).
- **Its locks.** The clear takes `@sync` with no other lock, after the join, so the order of `@sync` and then `@subscription_lock` stands and `Settles` holds. A `remove_subscriber` that is queued when its channel is forgotten finds no channel and returns, and `NoLeak` holds. `Tracked` does not hold after a shutdown with this design, which is what it is for, and the property is checked up to the shutdown there.
- **The guard is the smaller change:** no lock, and `@subscribers` as it is. The callbacks the listener posts go through it too. One change to it breaks the property, checked once: a guard on the callbacks the listener posts only, which is the twelve states above. A guard on the callback of `add_subscriber` only, which is not what merged, holds, in 44,007 and 1,018,537 states: once a shutdown has returned the listener has ended, and posts nothing.

Each was applied to `bd3f8d6842d`, before #60450, and run in Ruby. With either, `confirmation_after_shutdown_test.rb` passes, three runs, and so do the other tests of this directory. With the guard the tests of rails/rails pass: `subscription_adapter/redis_test.rb`, `subscriber_map_test.rb`, `async_test.rb`, `test/channel/base_test.rb`, `stream_test.rb`, `rejection_test.rb` and `test/server/base_test.rb`. With the design that forgets, two tests fail that wait for a channel in `@subscribers` after a restart to know that an `add_subscriber` has run: the two tests #60441 added to `redis_test.rb`, and the first two of `server_restart_redis_test.rb` here.

### #60472: the PostgreSQL listener had no stopped state

Before #60472 neither the PostgreSQL adapter nor its `Listener` knew that it was shut down. `PostgreSQL#shutdown` was `@listener.shutdown if @listener`, and `Listener#shutdown` pushed `:shutdown` to the queue and waited for the thread to end. The thread started in `Listener.new`, and nothing started another.

What a subscribe did once `shutdown` had returned depended on whether the adapter had a listener by then, and both paths of #60441 reached it through `Server#restart`: an `add_subscriber` still queued in the executor, and a channel that read `pubsub` before the restart and calls `subscribe` after it.

- **`before_60472`, `before_60472_subscribe`: the shutdown found no listener.** [#57702](https://github.com/rails/rails/pull/57702) has `shutdown` make none, so it did nothing, and nothing remembered it. The next `subscribe` called `PostgreSQL#listener`, which made a `Listener`: a thread and a connection to PostgreSQL of an adapter the server has dropped, which nothing ended. In eleven states the thread has sent its `LISTEN`, and `NoSubscriptionLeft` fails with it.

  The shortest trace is a race of its own, four states: `PostgreSQL#listener` has read `@listener` as `nil` and started the thread of a `Listener` under `@mutex`, and `shutdown`, which takes no lock, reads `@listener` before it is written, and returns. A first subscribe of the process that races a restart has that one. Before #57702 the shutdown made a listener and ended it, and a later subscribe found that one, dead: that is the last case.
- **`before_60472_restart`: that listener then ended with an error in the main thread.** Its thread posts the confirmation of the `LISTEN` to the executor, which `Server#restart` shut down after the adapter: `RejectedExecutionError`, in a thread with `abort_on_exception`. Thirteen states. This is the finding of #60442 again, which the order of #60442 does not close for a listener that starts after the shutdown, as it did not for Redis before #60441 (`before_60441_restart`).
- **`before_60472_confirmation`: the shutdown ended a listener.** The thread is dead, and `add_channel` and `remove_channel` pushed to a queue nothing reads: a subscriber of a channel without subscribers was never confirmed, and nothing started. But `SubscriberMap#add_subscriber` calls the success callback itself for a channel that is still in `@subscribers`, so a subscriber added to a channel that still had one was confirmed, although nothing listened. This is the finding #60450 closed for Redis. The shortest trace is seventeen states and goes through the first case, with two subscribers of one stream; the Ruby test has the other, a subscriber that was confirmed before a shutdown that ended the thread.

**Before #60472,** `before_60472` and `before_60472_subscribe`, a first subscribe that races the shutdown:

```mermaid
sequenceDiagram
  autonumber
  participant W as worker thread<br/>PostgreSQL#35;subscribe
  participant S as restart thread<br/>PostgreSQL#35;shutdown
  participant L as listener thread
  participant P as PostgreSQL
  W->>W: PostgreSQL#35;listener: @listener is nil
  Note over W: holds @mutex
  W->>L: Listener.new: Thread.new
  S->>S: @listener.shutdown if @listener:<br/>it is nil, return
  rect rgb(255, 225, 225)
    Note over S,L: ✗ StaysShutDown
    W->>W: @listener is written
    Note over W: holds no lock
    W->>L: add_subscriber, add_channel:<br/>@queue.push([:listen, channel, on_success])
    L->>P: LISTEN channel
    Note over L,P: ✗ NoSubscribeAfterShutdown, NoSubscriptionLeft
  end
```

Without a subscribe after the shutdown every property held, and `ShutdownEnds`, `Settles` and `ShutdownReturns` held with one: `wait_for_notify(1)` returns after a second without a notification and the thread reads the queue again, and nothing replaces it, so `Thread.pass while @thread.alive?` ends.

**Fix.** The model had checked two designs, each a stopped state with the guard of #60450, which differ in where the state is. They are the values of `PgStops`:

| Design | Constant | Ruby |
|---|---|---|
| the adapter stays stopped | `"adapter"` and `"guard"` | `PostgreSQL#shutdown` sets `@stopped` under the adapter's `@mutex` and shuts down the listener it reads there, if any. `PostgreSQL#listener`, under that `@mutex`, makes no `Listener` once `@stopped` is set, and `subscribe` and `unsubscribe` do nothing without one. `subscribe` wraps the success callback in one that returns when `@stopped` is set, read without a lock. The `Listener` is as it is |
| the listener stays stopped, as in Redis: #60472 | `"listener"` and `"guard"` | the `Listener` starts its thread in `add_channel`, under a lock of its own, and `add_channel` and `remove_channel` return there once `@stopping` is set. `Listener#shutdown` sets it under that lock, and returns if there is no thread. `PostgreSQL#shutdown` calls it on a listener it makes if it has none, under `@mutex` as `PostgreSQL#listener` does, which undoes #57702 without its cost: that listener has no thread and no connection. `Listener#add_subscriber` wraps the success callback as #60450 does |

[#60472](https://github.com/rails/rails/pull/60472) is the second, and its change to `actioncable/lib` is the diff the model had checked, line for line:

- `Listener#initialize` sets `@lock`, `@thread = nil` and `@stopping = false`;
- `add_channel` and `remove_channel` return under `@lock` once `@stopping` is set, and `add_channel` starts the thread there with `@thread ||=`;
- `Listener#shutdown` sets `@stopping` and reads `@thread` under `@lock`, returns without a thread, and waits for the one it read;
- `add_subscriber` wraps the callback in `-> { on_success.call unless @stopping }`;
- `PostgreSQL#shutdown` is `listener.shutdown`.

**Since #60472,** the same race:

```mermaid
sequenceDiagram
  autonumber
  participant W as worker thread<br/>PostgreSQL#35;subscribe
  participant S as restart thread<br/>PostgreSQL#35;shutdown
  participant T as streamer task<br/>add_subscriber
  W->>W: PostgreSQL#35;listener: @listener is nil
  Note over W: holds @mutex
  W->>W: Listener.new, which starts no thread
  S->>S: listener.shutdown: waits for @mutex,<br/>and gets that listener
  Note over S: holds @lock
  S->>S: @stopping = true, @thread is nil: return
  W->>T: posts add_subscriber
  Note over T: holds @sync and @lock
  T->>T: add_channel: return if @stopping
  Note over S,T: no thread, no connection, no LISTEN
```

Nothing else in `actioncable/lib` changed since `68048325dc1`. Every configuration of current main with the PostgreSQL adapter has it.

As for Redis, what both designs promise is about the subscribers added after the shutdown: one added before it returned can still be sent its confirmation after it.

**Ruby.** `postgresql_shutdown_test.rb` replays the three findings against a PostgreSQL server (18.7), with the server's own executor, and waits until the `add_subscriber` each is about has run before it asserts. Its three tests pass on `c7c03a3c608`, the merge of #60472, and fail on `86f940161bd`, its first parent, three runs each. There a subscriber of a channel that had one is confirmed after the shutdown; a subscribe after a shutdown that found no listener starts a thread; and a subscribe to the adapter of a server that restarted raises `Concurrent::RejectedExecutionError` in the main thread.

#### The design #60472 was not

The first design stays checked, and each half of both alone:

| Configuration | Meaning | Result |
|---|---|---|
| `fix_pg_stopped`, `fix_pg_stopped_one_stream` | the first, two streams and one, a shutdown at any moment and subscribes after it, no drop: the properties of `pg_shutdown` | holds, 47,578 and 28,282 states |
| `fix_pg_stopped_leaves` | the same with rejections and unsubscribes, one stream | holds, 223,189 states |
| `fix_pg_stopped_quiet` | the same with unsubscribes and a broadcast, and a shutdown once no task is left, so without the race | holds, 117,790 states |
| `fix_pg_stopped_settles` | two streams, unsubscribes and a shutdown at any moment: `Settles` and `ShutdownReturns` | holds, 202,839 states |
| `fix_pg_stopped_alone`, `pg_listener_alone` | each stopped state without the guard, one stream: `NoConfirmationAfterShutdown` | violated in 21 and 15 states |
| `pg_guard_alone` | the guard without a stopped state: `StaysShutDown` | violated in 4 states |

- **Both hold every property,** with the race and without it, and each needs its guard: the stopped state alone leaves the confirmation of a channel that still has a subscriber, and the guard alone leaves the listener that a late subscribe starts.
- **What differs.** With the first, a subscriber that comes after the shutdown is not added to `@subscribers`, since there may be no listener to add it to, and `Tracked` is checked up to the shutdown there. With the second it is added, as with Redis.
- **Locks.** Neither takes a lock inside another that some path takes in the other order: the first has `@mutex` alone, and the second takes the listener's lock under `@sync`, as Redis takes `@subscription_lock`, and `shutdown` takes it alone and waits for the thread outside it, so `Settles` holds.

Changes to each that break a property, checked once:

- a `shutdown` that sets the flag only when it finds a listener, or a thread, breaks `StaysShutDown` with either;
- so does a `shutdown` of the first that sets `@stopped` and reads `@listener` without `@mutex`, which is the race above, and an `add_channel` of the second that does not read `@stopping`;
- a guard on the callbacks the listener posts only breaks `NoConfirmationAfterShutdown` with either. A guard on the callback of `add_subscriber` only holds with both, since a listener that has ended posts nothing.

The lock of the second is not something the model can take away: `add_channel`'s read of `@stopping` and its start of the thread are one step under it, and so are `shutdown`'s write of `@stopping` and its read of `@thread`. Without it, in Ruby, `add_channel` could read the flag, `shutdown` set it and find no thread, and `add_channel` then start one.

Each was applied to `68048325dc1` and run in Ruby before #60472 was merged. With either, `postgresql_shutdown_test.rb` passed, three runs, and so did the tests of rails/rails: `subscription_adapter/postgresql_test.rb` against that server, `subscriber_map_test.rb`, `async_test.rb`, `test/channel/base_test.rb`, `stream_test.rb`, `rejection_test.rb` and `test/server/base_test.rb`, 78 runs.

### #60480: an `add_channel` that raised left its subscriber

`SubscriberMap#add_subscriber` appends the subscriber to `@subscribers[channel]` and then calls `add_channel` for a channel that was not there. Before #60480, when `add_channel` raised, the entry stayed. The executor drops the exception. The next subscriber of the channel found it in `@subscribers`, skipped `add_channel` and called its success callback: it was confirmed, and nothing had subscribed to the channel, so it was sent no broadcast, until every subscriber of the channel in the process was gone.

- **`before_60480`** is that in 16 states, with the one failure that reaches no connection: a `Thread.new` that raises `ThreadError` when `ensure_listener_running` starts the first thread.
- **`before_60480_pg`** is the same with the PostgreSQL listener, which since #60472 starts its thread in `add_channel` too.
- **`before_60480_timeout`** is a second way to it for the Redis listener, 41 states: a SUBSCRIBE whose write times out. `RedisClient::WriteTimeoutError` is a `ConnectionError`, but the socket is still open after it: `RedisClient::PubSub#call` closes nothing, and the listener's `next_event` goes on waiting. Nothing reconnects, so nothing sends the channel, and the next subscriber is confirmed at once.

A `ConnectionError` from a connection that really dropped was not a finding, and every configuration with drops always had it: the subscriber stays in `@subscribers` and its callback in `@subscribe_callbacks`, the listener's read raises too, and its `resubscribe` sends the channel and confirms both.

In the model an `add_channel` that raises is two more steps of its task: it leaves `@subscription_lock` (`Raises`), and then `add_subscriber` and `@sync` (`Unwind`), where a design's rescue runs.

**Fix.** [#60480](https://github.com/rails/rails/pull/60480), merged as `6b44454ea38`, is `OnRaise = {"forget", "rescue", "reraise", "pop"}`, in two commits.

The first, `68f77d78568`, is `{"forget", "rescue"}`:

- `"forget"`: `add_subscriber` rescues `Exception` around `add_channel`, deletes the channel from `@subscribers` under `@sync`, and raises again.
- `"rescue"`: the Redis `Listener#add_channel` rescues `RedisClient::ConnectionError` from the SUBSCRIBE it writes when there is a client, and returns. A SUBSCRIBE queued in `@when_connected` raises in the listener's thread as before, which reconnects.

The second, `682527797cf`, is the design the model had checked for the timeout that the first left:

- `"reraise"`: `add_channel` rescues `RedisClient::TimeoutError` before that, and raises it again, so the map half forgets the subscriber.
- `"pop"`: it first takes its callback back out of `@subscribe_callbacks`, under `@subscription_lock`, and deletes the entry if it is empty. Any other exception leaves the callback.

The backports to 8-1-stable and 8-0-stable have the `SubscriberMap` part alone, `"forget"`. The model is of main, whose Redis listener they do not have, and checks neither.

`before_60480`, a `Thread.new` that raises for subscription 1, and subscription 2 of the same channel:

```mermaid
sequenceDiagram
  autonumber
  participant T as streamer tasks<br/>add_subscriber for 1, then for 2
  participant R as Redis
  participant C as client of 2
  Note over T: for 1, holds @sync
  T->>T: @subscribers[channel] << subscriber 1
  T->>T: add_channel: Thread.new raises ThreadError
  alt before #35;60480
    Note over T: for 2, holds @sync
    T->>T: @subscribers[channel] << subscriber 2:<br/>the channel is there, no add_channel
    rect rgb(255, 225, 225)
      T->>C: on_success.call: confirm_subscription
      Note over T,C: ✗ ConfirmedListens: nothing has<br/>subscribed to the channel
    end
  else since #35;60480
    T->>T: rescue Exception:<br/>@subscribers.delete channel, raise
    Note over T: for 2, holds @sync
    T->>T: @subscribers[channel] << subscriber 2:<br/>a new channel
    T->>R: add_channel: Thread.new, and the SUBSCRIBE
    T->>C: confirm_subscription, once Redis<br/>has acknowledged the SUBSCRIBE
  end
```

`before_60480_timeout`, a SUBSCRIBE whose write times out for subscription 1, with a listener that is connected:

```mermaid
sequenceDiagram
  autonumber
  participant T as streamer tasks<br/>add_subscriber for 1, then for 2
  participant R as Redis
  participant C as client of 2
  Note over T: for 1, holds @sync and @subscription_lock
  T->>T: @subscribe_callbacks[channel] << on_success
  T--xR: SUBSCRIBE: WriteTimeoutError,<br/>and the connection stays open
  alt before #35;60480
    Note over T: for 2, holds @sync
    T->>T: @subscribers[channel] << subscriber 2:<br/>the channel is there, no add_channel
    rect rgb(255, 225, 225)
      T->>C: on_success.call: confirm_subscription
      Note over T,C: ✗ ConfirmedListens: Redis was<br/>never sent the SUBSCRIBE
    end
  else since #35;60480
    T->>T: rescue TimeoutError:<br/>@subscribe_callbacks[channel].pop, raise
    T->>T: rescue Exception:<br/>@subscribers.delete channel, raise
    Note over T: for 2, holds @sync and @subscription_lock
    T->>R: a new channel: add_channel, SUBSCRIBE
    T->>C: confirm_subscription, once Redis<br/>has acknowledged the SUBSCRIBE
  end
```

Every configuration of current main has the fix, and those of `Thread.new` and of a timeout hold: with drops, an outage, rejections, unsubscribes, a shutdown at any moment and `Settles`. So #60480 closes the finding and composes with the stopped state of #60441, the guard of #60450, the locks and the flag of #60422 and the order of #59969.

The subscriber whose write timed out is lost, as with any `add_channel` that raises: it is not confirmed and not subscribed, and the next subscriber of the channel adds it. The map half alone is enough for the PostgreSQL adapter, whose `add_channel` only starts the thread and pushes to a queue: `Thread.new` is all that can raise there, before the push.

**Ruby.** The first test of `add_channel_raises_test.rb` replays `before_60480` on `SubscriberMap` itself, and the second the timeout. They fail on `b4eacc76e43`.

#### #60480 needs each of its parts

| Configuration | Meaning | Result |
|---|---|---|
| `forget_alone` | `"forget"` without `"rescue"`, two streams and a drop: `AllConfirmed` | violated in 44 states |
| `forget_alone_stale` | the same with three subscriptions: `ConfirmedListens` | violated in 66 states |
| `rescue_alone` | `"rescue"` without `"forget"`, `Thread.new` may raise: `ConfirmedListens` | violated in 16 states |
| `timeout_rescued` | the first commit, `{"forget", "rescue"}`, the configuration `subscribe_timeout`: `ConfirmedListens` | violated in 40 states |
| `timeout_rescued_unconfirmed` | the same with two subscriptions: `AllConfirmed` | violated in 31 states |
| `reraise_no_pop` | `"reraise"` without `"pop"`, the same as `timeout_rescued`: `ConfirmedListens` | violated in 48 states |

- **Without the rescue,** the delete would make the harmless `ConnectionError` of a dropped connection a loss: the subscriber is gone from `@subscribers`, `resubscribe` does not send its channel, and it is never confirmed (`forget_alone`). Its callback is still in `@subscribe_callbacks`, where the next subscriber's acknowledgement runs it, so it is confirmed although it is not in `@subscribers` (`forget_alone_stale`).
- **With the first commit alone,** the rescue treats a timeout as a dropped connection: the subscriber stays in `@subscribers` and is never confirmed (`timeout_rescued_unconfirmed`), and the next subscriber of the channel is confirmed at once, with no subscription in Redis (`timeout_rescued`), as before #60480.
- **Without the pop,** the callback stays and the next subscriber's acknowledgement confirms the one the map forgot (`reraise_no_pop`).

**The design it was not.** `"close"`: the rescue also closes the client and forgets it, `@subscribed_client.close; @subscribed_client = nil`, under `@subscription_lock`. The listener's read then raises `ConnectionError` ("stream closed in another thread", measured with redis-client 0.31.0 against a Redis server), it resets, reconnects and subscribes again to every channel of `@subscribers`, and the subscriber is confirmed: no subscriber is lost (`AllConfirmed`).

But it is not safe with redis-client as it is. `RedisClient::PubSub#next_event` tests `raw_connection` and then calls `raw_connection.read`, two reads without a lock, and `close` writes `nil` to it. A listener between the two calls `read` on `nil`, and `NoMethodError` is not rescued, so the thread ends with it, in the main thread too (`fix_close_crash`, 19 states; the exception was measured by closing the client between the two reads). `"reads_once"` is a `next_event` that reads its connection once, which redis-client does not have, and the design holds only with it.

`fix_close_crash`:

```mermaid
sequenceDiagram
  autonumber
  participant T as streamer task<br/>add_subscriber
  participant L as listener thread<br/>RedisClient::PubSub#35;next_event
  participant R as Redis
  L->>L: raw_connection is not nil
  Note over T: holds @sync and @subscription_lock
  T--xR: SUBSCRIBE: WriteTimeoutError
  T->>T: the rescue of "close": @subscribed_client.close,<br/>@subscribed_client = nil
  rect rgb(255, 225, 225)
    L->>L: raw_connection.read: raw_connection is nil
    Note over T,L: ✗ NoCrash: NoMethodError,<br/>which the listener does not rescue
  end
```

| Configuration | Meaning | Result |
|---|---|---|
| `fix_close_crash` | `"close"`, the configuration `subscribe_timeout`: `NoCrash` | violated in 19 states |
| `fix_close` | `"close"` and `"reads_once"`, the same: the properties of `thread_raises`, and `AllConfirmed` | holds, 697,849 states |
| `fix_close_drop` | the same with two subscriptions to two streams, a timeout and a drop | holds, 112,234 states |
| `fix_close_leaves`, `fix_close_shutdown`, `fix_close_settles` | `"close"` and `"reads_once"` in `raises_leaves`, `raises_shutdown` and `raises_settles` | holds, 761,144, 683,754 and 826,860 states |

Both designs were applied to the pull request at `916be9b77f5` in a clone before it was merged: the second test of `add_channel_raises_test.rb` passed with each, three runs. With `"close"`, `subscription_adapter/redis_test.rb` of the pull request passed but for its own test of the rescue, whose stand-in for the client has no `close`.

**Not modelled here:**

- an UNSUBSCRIBE whose write raises in `remove_channel`, which leaves `remove_subscriber` after its delete and is one step with the write that is lost, as before;
- a write that times out after part of the command was written;
- a `Thread.new` that raises when a dead thread is replaced, the same code path once `when_connected { resubscribe }` was queued;
- the plain `SubscriberMap` of the async adapter, whose `add_channel` calls the callback and nothing else;
- what the caller of `add_subscriber` does with the exception, which is a task of the executor here and is dropped.

A third subscription is only in the configurations that name three.

## What the code does

### The PostgreSQL listener does not reconnect

`pg_drop`: the PostgreSQL listener rescues nothing. When its connection drops, `wait_for_notify`, or the next `LISTEN`, raises `PG::ConnectionBad` in a thread with `abort_on_exception`, so it is raised in the main thread, and the thread ends. Nothing starts another: the adapter keeps the dead listener, no broadcast arrives, a subscriber of a new channel is never confirmed, and one of a channel that still has a subscriber is confirmed at once. A connection that cannot be made when the listener starts ends it the same way.

Measured once on `68048325dc1` with `pg_terminate_backend`: the main thread got `PG::ConnectionBad`, the thread was dead, a new channel was not confirmed and the old one was.

This is not an interleaving, and the Redis adapter's answer to it was three pull requests (#59043, #60422, and #59023 for the confirmations). A reconnect for PostgreSQL is a feature, and the configuration stays as what the model says about the code as it is. #60472 changes nothing here: `listen` is as it was, and a thread that ends is not replaced, since `add_channel` starts one only when `@thread` is `nil`.

### An `add_channel` that raises once the backend has the channel

With `AddFails = {"after"}` the SUBSCRIBE reached Redis, or the `LISTEN` the queue, and `add_channel` raises all the same. No code path does that: after the write, `add_channel` only leaves its lock, and the PostgreSQL one pushes last. It takes an exception raised in the thread from outside, as `Thread#raise` or `Timeout`.

Before #60480 it broke nothing: the entry and the callback stayed, and the acknowledgement confirmed a subscriber that was subscribed (it held at `c7c03a3c608`, in 552,931 states). Since #60480 the map forgets the subscriber and the callback stays, as only a `TimeoutError` takes it back:

- the acknowledgement confirms a subscriber that is not in `@subscribers` and is sent no broadcast (`raises_after`, `pg_raises_after`);
- Redis stays subscribed to a channel without subscribers until the next reconnect (`raises_after_idle`). That costs a broadcast that `SubscriberMap#broadcast` drops, and the next subscriber of the channel sends a second SUBSCRIBE, which Redis acknowledges.

Taking the callback back on any exception closes the first, which the model checked before the merge and #60480 leaves out, as the code does not have that failure.

The third test of `add_channel_raises_test.rb` asserts it for Redis, once it was sent the SUBSCRIBE: the subscriber is confirmed and sent no broadcast. It passes on `6b44454ea38` and fails on `b4eacc76e43`, where the subscriber stayed and was sent it.

### Broadcasts to one subscriber may arrive out of order

Action Cable makes no promise about the order of the broadcasts to one stream, and rails/rails is documenting that they can arrive out of order. This is not a finding: `broadcast_order` and `async_broadcast_order` stay as what the model says about it.

`SubscriberMap::Async#invoke_callback` posts one task for each subscriber and message to the executor, so two broadcasts to one stream may be transmitted to one client in either order, with both adapters. The serial executor of a connection orders only what goes through `perform_work`, which a stream with a callback of its own does and the default one does not. 8-1-stable posts `invoke_callback` to a pool of ten threads too. #59969 serializes `add_subscriber` and `remove_subscriber` and leaves `invoke_callback` as it is.

`broadcast_order`:

```mermaid
sequenceDiagram
  autonumber
  participant R as Redis
  participant L as listener thread
  participant X as streamer executor<br/>any of its threads
  participant C as client
  R-->>L: next_event: message 1
  L->>X: invoke_callback: @executor.post
  R-->>L: next_event: message 2
  L->>X: invoke_callback: @executor.post
  X->>C: message 2
  rect rgb(255, 225, 225)
    X->>C: message 1
    Note over X,C: ✗ InOrder, which Action Cable does not promise
  end
```

`broadcast_order_test.rb` asserts the documented behaviour and passes. It shows it with an executor that runs the newest task first, and counts it on the server's own executor: one of 20,000 broadcasts arrived before an earlier one in each of three runs, on Ruby 3.4.13.

## The Ruby tests

The tests run against `6b44454ea38`, with Ruby 3.4.13, through `ruby -Itest`, not `bin/test`, after copying them into `actioncable/test` of a rails/rails checkout. The table of findings at the top says which test replays which pull request, and where it fails.

What each needs:

| Tests | Need |
|---|---|
| `postgresql_shutdown_test.rb` | a PostgreSQL server |
| `listener_gives_up_test.rb`, `listener_redis_test.rb`, `server_restart_redis_test.rb` | a Redis server |
| the others | nothing: they use stand-ins for Redis (`listener_fakes.rb`), after the ones of `ListenerReconnection` in rails/rails |

`listener_redis_test.rb` runs five scenarios of #60422 against a Redis server (8.10) with the server's own executor:

- a shutdown while the listener waits to reconnect;
- shutdowns at moments after the first subscribe;
- shutdowns as the connection is killed;
- channels added and removed while the listener reconnects;
- subscribes and unsubscribes from six threads while the connection is killed every 50 ms, after which every subscription that stays is confirmed and gets a broadcast.

It passes on `6b44454ea38`, 397 assertions, and on `0393f0a41c1` too: it does not reach the windows #60422 closes, which the stand-ins do, and #59043 already ends a shutdown that comes while the listener waits.

On `6b44454ea38` the tests of rails/rails pass too: `subscription_adapter/redis_test.rb` against the Redis server, `subscriber_map_test.rb`, `async_test.rb`, and `test/channel/base_test.rb`, `stream_test.rb`, `rejection_test.rb` and `test/server/base_test.rb`. `subscription_adapter/postgresql_test.rb` passed against a PostgreSQL server (18.7) on `c7c03a3c608`, and #60480 does not change the PostgreSQL adapter.

## Not modelled

The PostgreSQL adapter:

- `broadcast` and its connection from the pool, `NOTIFY` itself and its payload limit, and `channel_identifier`;
- an `unsubscribe` that makes the listener, which takes a stream that was never subscribed through this adapter;
- a subscribe without a success callback, as the internal channel's, after whose `LISTEN` nothing is posted;
- the `@lock` of #60472 beyond its critical sections being single steps;
- a `LISTEN` that raises for another reason than a dropped connection;
- the second that a shutdown or a subscribe waits while the thread is in `wait_for_notify`.

The server:

- NIO, the WebSocket driver and the heartbeat;
- `Server#restart` beyond `Listener#shutdown` and, with `Restart`, the shutdown of the executor: the worker pool is never halted, no connection is closed or added while it runs, the server gets no new adapter, and a shutdown starts only once no task is left, except in the configurations with `ShutdownAnytime`;
- a stream handler that posts to the worker pool `Server#restart` halted;
- the async adapter with an executor that was shut down, where a broadcast raises in its caller;
- `Redis#listener` creating the listener under the adapter's mutex.

Channels and connections:

- a channel that streams more than once, or that calls `stream_from` or `stop_stream_from` in an action, where the confirmation and the streams of one subscription race in more ways;
- a subscription that subscribes again after it left, and more than two subscriptions;
- a connection that closes while `subscribe_to_channel` runs, which the serial executor of the socket orders;
- `transmit` on a closed socket, and the order of a confirmation among the other frames of a client;
- the internal channel of a connection (`subscribe_to_internal_channel`), which goes through the same map;
- exceptions in callbacks.

Redis and the listener:

- a `SUBSCRIBE` or `UNSUBSCRIBE` that raises in a task of the executor, beyond its being lost;
- Redis itself beyond one connection that drops: a command it rejects, a slow acknowledgement, sentinels;
- the delays of the reconnect, its jitter and its logging;
- `@reconnect_attempt` written by `listen` and by `ensure_listener_running` at once;
- a listener thread that is killed, or that ends with an error other than `ConnectionError`;
- the window in which a thread that ended is still `alive?`;
- `Thread#join` raising in `shutdown` what ended the thread, or `ThreadError` when the listener's own thread calls `shutdown`, as a callback of an executor that runs its tasks inline could;
- two shutdowns at once, and a broadcast from two threads at once;
- memory visibility on Rubies without a GVL, where the unlocked reads of the listener may see older values than the model allows.
