# `active_record/pool`

Checkout, checkin, the reaper and the group operations of `ActiveRecord::ConnectionAdapters::ConnectionPool`, as of rails/rails `02cb5d9de786`. "Current main" below means that commit.

Three client threads and the reaper thread share a pool of two connections, and one client may die holding its connection.

## Findings

Twelve findings of this model are fixed, the first eight found when it described `5a40ffd1034`. The model also replays a deadlock and a timeout that users reported, and three earlier fixes.

| Finding | Configuration | Fix | Ruby test |
|---|---|---|---|
| A checkout waits for its timeout on a pool that has room, when it races a `disconnect` | `before_60249` | [#60249](https://github.com/rails/rails/pull/60249) | `stranded_waiter_test.rb` |
| The same when `flush` takes the connection the checkout was signalled for | `before_60249_flush` | #60249 | `stranded_waiter_test.rb` |
| `disconnect!` during maintenance leaves `@maintaining` too high | `before_60256` | [#60256](https://github.com/rails/rails/pull/60256) | `maintenance_leak_test.rb` |
| With a pinned connection, `disconnect` takes a connection another thread is using | `before_60257` | [#60257](https://github.com/rails/rails/pull/60257) | `pinned_disconnect_test.rb` |
| With a pinned connection, `disconnect` never returns | `before_60257_spins` | #60257 | `pinned_disconnect_test.rb` |
| `clear_reloadable_connections` and then unpin make a pool of one give out two connections | `before_60258` | [#60258](https://github.com/rails/rails/pull/60258) | `pinned_clear_orphan_test.rb` |
| Under fiber isolation, a waiting `disconnect` is not served first | `before_60259` | [#60259](https://github.com/rails/rails/pull/60259) | `fiber_isolation_test.rb` |
| With a pinned connection, `disconnect` deadlocks with a checkout in another thread | `before_60262` | [#60262](https://github.com/rails/rails/pull/60262) | `pinned_disconnect_test.rb` |
| A group operation inside the pinned connection's lock deadlocks with a `disconnect` in another thread | `before_60263` | [#60263](https://github.com/rails/rails/pull/60263) | `reaper_lock_test.rb` |
| A checkout waits for its timeout after other threads' connects fail | `before_60268` | [#60268](https://github.com/rails/rails/pull/60268) | `failed_connect_test.rb` |
| A checkout across an unpin and a new pin deadlocks ([#58478](https://github.com/rails/rails/issues/58478), reported by a user) | `before_58490` | [#58490](https://github.com/rails/rails/pull/58490) | `repin_deadlock_test.rb` |
| A checkout waits behind maintenance that stalls, in a pool with room, and raises ([#58990](https://github.com/rails/rails/issues/58990), reported by a user) | `before_59172`, `before_59172_raises` | [#59172](https://github.com/rails/rails/pull/59172) | `stalled_server_test.rb` of [`interrupt`](../interrupt/README.md) |
| A `disconnect` whose wait returned early is counted twice, and a later signal goes to nobody | `before_59172_spurious` | #59172 | `spurious_wakeup_bias_test.rb` |
| A checkout waiting for a full pool is not woken when `remove` makes room during maintenance that then stalls | `before_60610` | [#60610](https://github.com/rails/rails/pull/60610) | `stalled_maintenance_test.rb` |
| A disconnect clears the lease registry during a checkout | `before_4992df6` | [4992df6324f](https://github.com/rails/rails/commit/4992df6324f) | `pool_invariants_stress_test.rb` |
| A `reset!` that raises leaves the reaping thread owning the dead thread's connection | `before_fb13445` | [fb134455f47](https://github.com/rails/rails/commit/fb134455f47) | |
| A nested pin installs a new lock while a thread is inside the old one | `before_9dbbff9` | [9dbbff98885](https://github.com/rails/rails/commit/9dbbff98885) | |

Five are open:

| Finding | Configuration | Ruby test |
|---|---|---|
| An unpin while another thread borrows the pinned connection | `pinned_unpin_in_flight` | see [`pinned_lease`](../pinned_lease/README.md) |
| An abandoned fiber keeps its connection | `fibers_abandoned` | `fiber_isolation_test.rb` |
| A checkout that was connecting when the pool is discarded gets a connection nobody owns | `discard_during_connect` | `discard_during_connect_test.rb` |
| A checkout waiting for a connection under maintenance is not woken by a failed connect | `faults_maintenance` | none |
| An unpin during a `disconnect` in another thread: the two deadlock, the unpin raises, or the `disconnect` closes a connection in use | `late_unpin`, `late_unpin_deadlock`, `late_unpin_raises`, `late_unpin_disconnect` | `late_unpin_test.rb` |

## The model

One step of the model is one critical section of the pool's monitor (`synchronize`). Other threads run between two steps, as they can in Ruby between two critical sections. Timeouts have no clock: a wait can time out at any moment.

Each fix is a constant of the model: `TRUE` is the code as it is, and `FALSE` in a `before_*` configuration replays the bug.

### The code

The diagrams of this page are of the Ruby, with its names. A participant is a thread or what it talks to, a note says which locks the thread holds from there on, and the step that breaks a property is in red, with the name of the property.

**The threads and the locks.** The pool is a `MonitorMixin`: "the monitor" below is what `synchronize` takes, and `@available` waits on a condition of the same monitor. The order is the pinned connection's lock, then `@reaper_lock`, then the monitor. A thread inside a transaction on the pinned connection that calls a group operation takes them in that order too.

```mermaid
flowchart LR
  C["client thread<br/>lease_connection, with_connection,<br/>checkout, checkin"]
  G["thread of a group operation<br/>disconnect, clear_reloadable_connections"]
  R["reaper thread<br/>reap, flush, prepopulate"]
  X["executor thread<br/>sequential_maintenance"]
  plock[["@pinned_connection.lock<br/>one thread at a time uses<br/>the pinned connection"]]
  rlock[["@reaper_lock<br/>one pass of the reaper<br/>or one group operation at a time"]]
  mon[["the monitor, synchronize<br/>guards @connections, @available,<br/>@now_connecting, @maintaining,<br/>@threads_blocking_new_connections,<br/>and the owner of each connection"]]
  C -- "first, when a<br/>connection is pinned" --> plock
  C -- "second, or alone" --> mon
  G -- "first" --> rlock
  G -- "second" --> mon
  G -- "last, holding no other:<br/>disconnect_pinned_connection" --> plock
  R -- "first" --> rlock
  R -- "second" --> mon
  X -- "alone" --> mon
```

**A `with_connection` on an empty pool,** on current main. The connection is established outside the monitor, between two critical sections.

```mermaid
sequenceDiagram
  autonumber
  participant T as client thread<br/>with_connection
  participant D as database
  T->>T: lease = connection_lease
  Note over T: checkout: holds the monitor,<br/>a synchronize for each step
  T->>T: @available.poll is nil
  T->>T: try_to_checkout_new_connection:<br/>can_establish_new_connection?, @now_connecting += 1
  Note over T: holds no lock
  T->>D: new_connection
  Note over T: holds the monitor
  T->>T: @now_connecting -= 1,<br/>adopt_connection(conn), conn.lease
  Note over T: holds no lock
  T->>T: checkout_and_verify: conn.clean!
  T->>T: checkout_lease: lease.connection = connection
  T->>D: yield lease.connection
  T->>T: release_connection: connection_lease.release
  Note over T: checkin: holds conn.lock and the monitor
  T->>T: connection_lease.clear(conn), conn.expire
  T->>T: @available.add conn: @cond.signal
```

**A checkout that waits,** on a pool that is full. The wait starts in the critical section that finds no room, and `@cond.wait` gives the monitor up.

```mermaid
sequenceDiagram
  autonumber
  participant A as checkout thread<br/>acquire_connection
  participant B as another thread<br/>checkin
  Note over A: holds the monitor,<br/>a synchronize for each step
  A->>A: @available.poll is nil
  A->>A: try_to_checkout_new_connection is nil:<br/>can_establish_new_connection? is false
  A->>A: reap, then both again
  Note over A: holds the monitor
  A->>A: try_to_checkout_new_connection(checkout_timeout):<br/>@available.poll(checkout_timeout), @num_waiting += 1
  Note over A: holds no lock
  A->>A: @cond.wait(timeout - elapsed)
  Note over B: holds conn.lock and the monitor
  B->>B: connection_lease.clear(conn), conn.expire
  B->>A: @available.add conn: @cond.signal
  Note over B: holds no lock
  Note over A: holds the monitor
  A->>A: return remove if any?, conn.lease
  Note over A: holds no lock
  A->>A: checkout_and_verify: conn.clean!
```

**A connection.** `ExclusiveLease`, `HolderOwns`, `IdleIsAvailable`, `AvailIsIdle`, `PinnedHeld` and `MaintainingCounts` are about where it is.

```mermaid
stateDiagram-v2
  direction LR
  [*] --> connecting: try_to_checkout_new_connection,<br/>@now_connecting += 1
  connecting --> in_use: adopt_connection,<br/>conn.lease
  in_use --> available: checkin, conn.expire,<br/>@available.add
  available --> in_use: @available.poll,<br/>conn.lease
  available --> maintained: checkout_for_maintenance,<br/>@maintaining += 1
  maintained --> available: return_from_maintenance,<br/>@maintaining -= 1
  in_use --> pinned: pin_connection!
  pinned --> available: the last unpin_connection!,<br/>steal!, checkin
  available --> [*]: flush, disconnect,<br/>clear_reloadable_connections
  in_use --> [*]: remove
```

In `in_use` the connection has an owner, and `steal!` gives it to the thread of `reap` or of a group operation without leaving that state. `pinned` is `in_use` too, and every checkout returns that connection.

**A checkout.** `CheckoutEnds`, `NoStrandedWaiter` and `CheckoutReturnsLeased` are about where it is.

```mermaid
stateDiagram-v2
  direction LR
  [*] --> polling: checkout
  polling --> holding: @available.poll,<br/>conn.lease
  polling --> connecting: can_establish_new_connection?
  connecting --> holding: adopt_connection,<br/>conn.lease
  polling --> waiting: @available.poll(checkout_timeout),<br/>@cond.wait
  waiting --> woken: @cond.signal,<br/>@available.wake_all
  woken --> holding: remove, conn.lease
  woken --> waiting: the queue is empty
  woken --> connecting: can_establish_new_connection?
  waiting --> timed_out: checkout_timeout
  timed_out --> [*]: ConnectionTimeoutError
  holding --> [*]: checkin
```

A thread in `woken` has been signalled and does not have the monitor yet: another thread may take the connection it was signalled for. A connect that raises ends the checkout with that exception.

**A group operation,** here `disconnect` while another thread holds a connection. `clear_reloadable_connections` is the same around another block.

```mermaid
sequenceDiagram
  autonumber
  participant G as disconnect thread<br/>ConnectionPool#35;disconnect
  participant T as client thread<br/>checkin
  participant D as database
  Note over G: holds @reaper_lock, and the monitor<br/>in each step
  G->>G: with_new_connections_blocked:<br/>@threads_blocking_new_connections += 1
  G->>G: attempt_to_checkout_all_existing_connections: reap,<br/>collected_conns = its own and the pinned one
  G->>G: @available.with_a_bias_for(context)
  G->>G: checkout_for_exclusive_access: @cond.wait
  T->>G: checkin: @available.add conn, @cond.signal
  G->>G: collected_conns << conn, and<br/>collected_conns.size == @connections.size: return
  G->>D: the block: conn.disconnect! but for the pinned one
  G->>G: @connections = pinned_connection ? [pinned_connection] : [],<br/>@leases.clear, @available.clear
  G->>G: ensure: @threads_blocking_new_connections -= 1,<br/>num_new_conns_required = num_waiting_in_queue
  G->>D: bulk_make_new_connections for the threads that wait:<br/>new_connection, checkin(new_conn)
  Note over G: holds the pinned connection's lock
  G->>D: disconnect_pinned_connection(pinned_connection),<br/>if a connection is pinned
```

**The bias of a group operation.** Inside `with_a_bias_for`, `@cond` of `@available` is a `BiasedConditionVariable`: the thread of the group operation waits on `@real_cond`, every other thread on the condition the queue had, and `@num_waiting_on_real_cond` decides where a signal goes. `NoLostSignal` and `GroupSignalledFirst` are about it.

```mermaid
sequenceDiagram
  autonumber
  participant G as disconnect thread<br/>attempt_to_checkout_all_existing_connections
  participant Q as @available, @cond<br/>BiasedConditionVariable
  participant A as checkout thread<br/>Queue#35;wait_poll
  participant B as another thread<br/>checkin
  Note over G: holds @reaper_lock, and the monitor<br/>except in a wait
  G->>Q: with_a_bias_for(context): @cond =<br/>BiasedConditionVariable.new(@lock, @cond, context)
  A->>Q: @cond.wait(timeout): not the preferred context,<br/>@other_cond.wait
  G->>Q: checkout_for_exclusive_access, wait_poll: @cond.wait,<br/>@num_waiting_on_real_cond += 1, @real_cond.wait
  Note over B: holds the monitor
  B->>Q: @available.add conn: @cond.signal
  Q->>G: @num_waiting_on_real_cond > 0:<br/>@num_waiting_on_real_cond -= 1, @real_cond.signal
  G->>G: return remove if any?
  B->>Q: @available.add conn: @cond.signal
  Q->>A: @num_waiting_on_real_cond is 0:<br/>@other_cond.signal
  G->>Q: ensure of with_a_bias_for: @cond = previous_cond,<br/>new_cond.broadcast_on_biased
```

**The reaper thread and maintenance.** With an `@async_executor` the three kinds of maintenance run on its threads, outside `@reaper_lock`. Without one the reaper thread runs them itself.

```mermaid
sequenceDiagram
  autonumber
  participant R as reaper thread<br/>pool.reaper_lock
  participant X as executor thread<br/>sequential_maintenance
  participant D as database
  Note over R: holds @reaper_lock, and the monitor<br/>in the first part of each step
  R->>R: reap: conn.steal! for each connection in use<br/>whose owner is not alive?
  R->>D: then conn.reset! and checkin conn, or remove conn
  R->>D: flush: @available.delete conn, @connections.delete conn,<br/>then conn.disconnect!
  R->>D: prepopulate: try_to_checkout_new_connection,<br/>checkin(new_conn)
  R->>X: retire_old_connections, keep_alive, preconnect:<br/>@async_executor.post(&perform_work)
  Note over R: holds no lock
  Note over X: holds the monitor
  X->>X: checkout_for_maintenance: @maintaining += 1,<br/>@available.delete(conn), conn.lease
  Note over X: holds no lock
  X->>D: maintenance_work.call conn
  Note over X: holds the monitor
  X->>X: return_from_maintenance: conn.expire(false),<br/>@available.add_back(conn), ensure @maintaining -= 1
```

**A pinned connection.** Each pin installs a lock of its own, and a checkout uses the connection only when that connection and that lock are still the pinned ones once it has the lock and the monitor.

```mermaid
sequenceDiagram
  autonumber
  participant P as pinning thread<br/>pin_connection!, unpin_connection!
  participant T as another thread<br/>ConnectionPool#35;checkout
  Note over P: holds no lock
  P->>P: pin_connection!(true):<br/>connection.lock_thread = context
  P->>P: @pinned_connection = connection,<br/>@pinned_connections_depth += 1
  T->>T: connection = @pinned_connection,<br/>lock = connection.lock
  Note over T: holds the pinned connection's lock<br/>and the monitor
  T->>T: @pinned_connection.equal?(connection)<br/>and connection.lock.equal?(lock)
  T->>T: connection.verify, return connection
  Note over T: holds no lock
  Note over P: holds the pinned connection's lock
  P->>P: unpin_connection!: @pinned_connections_depth -= 1,<br/>@pinned_connection = nil
  P->>P: connection.steal!, connection.lock_thread = nil
  Note over P: holds the pinned connection's lock<br/>and the monitor
  P->>P: checkin(connection): conn.expire, @available.add conn
```

### Actions

| Model action | Ruby |
|---|---|
| `StartLease`, `Store` | `#lease_connection` and `#with_connection`: `connection_lease`, then `checkout_lease` |
| `Poll` | `Queue#poll` without a timeout (`no_wait_poll`), and `ConnectionLeasingQueue`, which leases what it returns |
| `TryNew`, `Connect` | `#try_to_checkout_new_connection`, its two critical sections around `new_connection` |
| `Poll` at `wait`, `Expire`, `Wake` | `Queue#wait_poll`: `@cond.wait`, the timeout, and what the thread does once it has the monitor again |
| `Signals`, `SignalSet` | `@cond.signal` in `Queue#add` and `#add_back`: without a bias one waiting thread, and inside `with_a_bias_for` `BiasedConditionVariable#signal`, which goes to `@real_cond` while `@num_waiting_on_real_cond` is positive |
| `GBias`, `GUnbias` | `BiasableQueue#with_a_bias_for` around the loop of `#attempt_to_checkout_all_existing_connections`: its critical section, and the one of its `ensure` |
| `SpuriousWake` | a `@cond.wait` that returns with no signal and before its timeout (`Spurious`) |
| `Release`, `Checkin` | `#release_connection`, `#checkin` with `AbstractAdapter#expire` |
| `Die` | a thread that ends without returning its connection |
| `Reap`, `Reaping` | `#reap`: `steal!` under the monitor, then `reset!` and `checkin`, or `#remove`, for each connection |
| `MkReserve`, `MkConnect`, `MkCheckin` | `#bulk_make_new_connections`, called by `#remove` and `#with_new_connections_blocked` |
| `RStart`, `Flush`, `Prepopulate`, `RUnlock` | the reaper thread: `pool.reaper_lock { pool.reap; pool.flush; pool.prepopulate; ... }` |
| `WStart`, `MPick`, `MReturn` | `#sequential_maintenance` behind `#retire_old_connections`, `#keep_alive` and `#preconnect`: `#checkout_for_maintenance`, the work outside the monitor, `#return_from_maintenance`. An executor thread runs it (`Workers`), or the reaper thread itself (`SyncMaint`) |
| `MStall`, `MStallG` | time passes: a maintenance has run for `checkout_timeout`, or for what a group operation has left of its own (`Stalls`) |
| `Bg` | `#try_to_queue_for_background_connection` |
| `Pin`, `NestedPin`, `UnpinA`, `Unpinned` | `#pin_connection!` (which puts the connection back into `@connections` when it is not there) and `#unpin_connection!` with `@pinned_connections_depth`, and the `checkin` of the last unpin |
| `PinLock`, `PinEnter` | the loop of `#checkout` while a connection is pinned: `lock.synchronize` on the lock it read, then `synchronize`, the check that the connection and that lock are still the pinned ones, and `connection.verify`, which may take the pinned connection's lock. Before #58490, `@pinned_connection.verify` without that check |
| `GPinnedDisc` | `#disconnect_pinned_connection` at the end of `#disconnect` and `#clear_reloadable_connections`, outside the monitor and the reaper lock, on the connection the block saw pinned |
| `UnpinLock` | only with the designs: `#unpin_connection!` inside the connection's lock, before it takes `@reaper_lock` (`UnpinLocksReaper`) or the monitor (`UnpinAtomic`) |
| `UnpinNow` | only with `UnpinAtomic`: the rest of `#unpin_connection!`, in one critical section |
| `GMidBlock` | only with `GroupHoldsMonitor` and without `UnpinAtomic`: an unpin outside the monitor while the block of a group operation runs |
| `TxBegin`, `TxEnd`, `GCall` | a thread that holds the pinned connection's lock for a while, as `TransactionManager#within_new_transaction` does around its block, and calls a group operation from there |
| `GBlock`, `GResume` | a group operation that takes the pinned connection's lock while it has the monitor. In the replayed bugs, as `#checkout_for_exclusive_access` and `conn.disconnect!` did. On current main, the `checkin` of its block on a connection whose unpin is under way |
| `Discard`, `ConnectDiscarded` | `#discard!`, and the second critical section of `#try_to_checkout_new_connection` on a discarded pool |
| `FiberIsolation` | `isolation_level = :fiber`: `Die` leaves the owner `alive?` |
| `GStart`, `GEnsure`, `GUnlock` | `#with_exclusively_acquired_all_connections` and `#with_new_connections_blocked` |
| `GReap`, `GLoop`, `GFail` | `#attempt_to_checkout_all_existing_connections` and `#checkout_for_exclusive_access` |
| `GWork` | the block of `#disconnect` (with `LeaseRegistry#clear`) or of `#clear_reloadable_connections`; with `Forced`, of `#disconnect!` and `#clear_reloadable_connections!`, which go on after `ExclusiveConnectionTimeoutError` |

### Variables

| Model variable | Ruby |
|---|---|
| `owner`, `lease`, `stale` | `AbstractAdapter#owner`, `Lease#connection`, `Lease#terminated?` |
| `nowConnecting`, `blocking`, `reaperLock` | `@now_connecting`, `@threads_blocking_new_connections`, `@reaper_lock` |
| `maintaining`, `pinned`, `collected` | `@maintaining`, `@pinned_connection`, `collected_conns.size` |
| `stl`, `gstl`, `snap`, `bgp` | with `SkipStalled`: the maintenance that has run for `checkout_timeout`, and for the limit a group operation passes; `upcoming` of a thread that waits behind maintenance; and where its checkout goes on when that wait runs out |
| `plock`, `depth`, `discarded`, `pdisc` | who is inside `@pinned_connection.lock`, `@pinned_connections_depth`, `discarded?`, and the local `pinned_connection` a group operation still has to disconnect |
| `rlock` | with `Repin`, whether the lock a checkout read is that of the current pin, or of one that ended since |
| `bgw` | the threads that wait in `#try_to_queue_for_background_connection` |
| `bias`, `nreal`, `sigs` | whether `@cond` is a `BiasedConditionVariable`, its `@num_waiting_on_real_cond`, and its `@signals` |
| `gdead` | `timeout_time` of the group operation has passed: `remaining_timeout` is 0, and each of its waits returns at once |

### Properties

| Property | Meaning |
|---|---|
| `ExclusiveLease` | no connection is leased to two threads, except the pinned one, which is shared |
| `HolderOwns` | the connection a thread holds is in the pool and owned by it: the reaper and the group operations never take a connection in use. The pinned connection is exempt: its borrowers do not own it |
| `LeaseRecorded`, `NoLeak`, `IdleIsAvailable`, `AvailIsIdle`, `Capacity` | no lost connections: the pool knows what each thread holds, a thread that is done owns nothing, an unused connection can be checked out, and the pool never exceeds its maximum. The first two exempt the pinned connection |
| `CheckoutEnds` | a temporal property: every checkout ends, with a connection or with `ConnectionTimeoutError`. It assumes fairness (`FairSpec`): a thread that can take a step of its checkout takes it, and a thread that keeps going back to wait reaches its timeout |
| `NoStrandedWaiter` | a thread waits for its timeout only when the pool could not serve it: in every state where all other threads are at rest, a waiting thread sees a full pool with nothing available |
| `NoWaiterBehindStalled` | the same when the only maintenance left has run for `checkout_timeout` (#58990): the waiting thread sees a full pool with nothing available. With `SkipStalled` a thread that waits behind maintenance is not counted: that wait runs out by itself, into `try_to_checkout_new_connection` |
| `NoTimeoutWithRoom` | a property of steps: no checkout raises `ConnectionTimeoutError` while the pool has room for a connection it could establish |
| `NoPoolError` | `lease`, `expire` and `steal!` never raise |
| `PinnedDisconnectIsPinned` | a group operation calls `disconnect!` on the connection it saw pinned only while it is still pinned |
| `MaintainingCounts` | `@maintaining` is the number of connections under maintenance |
| `PinnedHeld` | the pinned connection is in use and never in the queue |
| `GroupWaits` | a `disconnect` or `clear_reloadable_connections` goes on only once it has every connection of the pool |
| `LockExcludes` | one thread at a time is inside the pinned connection's lock, the lock of the current pin |
| `NoLockCycle` | no thread waits for the pinned connection's lock while it has the pool's monitor. In the model whoever holds that lock needs the monitor next, so such a wait never ends |
| `NoReaperLockCycle` | no two threads wait for each other on the reaper lock and the pinned connection's lock |
| `GroupSignalledFirst` | a property of steps: a signal goes to a waiting group operation before any other waiting thread |
| `NoLostSignal` | no waiting thread is left behind a signal that went to nobody: while a connection is in the queue and a thread waits for one, a waiting thread has been signalled or has timed out, and takes it once it has the monitor. A running group operation is exempt until it ends, since the `ensure` of `with_new_connections_blocked` adds every idle connection again, with a signal for each. So it is about a wait that lasts, not about every signal |
| `NoSignalToNobody` | the same where only a group operation that has the monitor and is about to look at the queue is exempt: no signal goes to a condition nobody waits on |
| `BiasCounted` | with a fix for the counter of `BiasedConditionVariable`: `@num_waiting_on_real_cond` counts the thread that waits on `@real_cond`, and with `@signals` the two together count the thread inside `wait` |
| `DeadReclaimed` | a temporal property: the connection of a thread that ended is taken back. It assumes the reaper thread keeps running (`ReaperSpec`) |
| `DiscardedIsEmpty` | `discard!` leaves the pool empty |
| `CheckoutReturnsLeased` | the connection a checkout returns is leased to the calling thread, or is the pinned one |
| `CollectedBounded` | a group operation never counts more connections than the pool can have. A safety check, not termination: once the count is past the pool's size it only grows, and the loop cannot end |

## Configurations

### Current main

| Configuration | Meaning | Result |
|---|---|---|
| `main` | current main, every invariant | holds, 108,574 states |
| `checkout_ends` | current main under `FairSpec`, `CheckoutEnds` only, without symmetry | holds |
| `faults` | with connects that raise and `flush(0)` at any time, every invariant and `GroupSignalledFirst` | holds, 171,325 states |
| `faults_checkout_ends` | with connects that raise, under `FairSpec`, `CheckoutEnds` only | holds |
| `wide` | four clients, two of which may die | holds |
| `flush_zero` | with `flush(0)` at any time | holds, 133,813 states |
| `flush_zero_checkout_ends` | the same under `FairSpec`, `CheckoutEnds` only | holds |
| `maintenance` | one executor thread doing maintenance, `min_connections: 1` and `prepopulate` | holds, 2,769,324 states |
| `maintenance_sync` | the same with the reaper thread doing the maintenance, under the reaper lock | holds |
| `maintenance_flush_zero` | an executor thread doing maintenance and `flush(0)` at any time | holds |
| `maintenance_checkout_ends` | two clients and an executor thread under `FairSpec`, `CheckoutEnds` only | holds |
| `forced_maintenance` | `maintenance` with `disconnect!` and `clear_reloadable_connections!`, `MaintainingCounts` only | holds |
| `pinned` | a thread may pin its connection, and each pin has a lock of its own, under the assumptions below | holds, 535,141 states |
| `pinned_group` | `pinned` with group operations while a connection is pinned, under the assumptions below | holds for every invariant but `NoStrandedWaiter`, 689,605 states |
| `pinned_tx` | `pinned_group` where a thread may hold the pinned connection's lock, as inside a transaction on it, and call a group operation from there | holds for the same invariants, 817,773 states |
| `pinned_tx_any` | the same where any thread runs a group operation, `NoReaperLockCycle`, `NoLockCycle` and `LockExcludes` only | holds |
| `fibers` | under fiber isolation, with `GroupSignalledFirst` | holds, 95,051 states |
| `group_signalled_first` | under thread isolation, with `GroupSignalledFirst` | holds |
| `dead_reclaimed` | two clients under `ReaperSpec`, `DeadReclaimed` only | holds |
| `discard` | with `discard!` at any time, `DiscardedIsEmpty` and `Capacity` | holds |
| `stalled`, `stalled_flush_zero` | `maintenance` where the maintenance may stall, and the same with `flush(0)` at any time: every invariant of `maintenance`, `NoWaiterBehindStalled`, `BiasCounted` and `NoSignalToNobody`, and `NoTimeoutWithRoom` | hold, 5,373,090 and 5,753,971 states |
| `stalled_checkout_ends` | two clients and an executor thread under `FairSpec`, where a maintenance may never return: `CheckoutEnds` | holds, 694,860 states |
| `stalled_faults` | `stalled` with connects that raise: `NoWaiterBehindStalled`, `Capacity`, `NoLostSignal`, `BiasCounted`, `NoSignalToNobody` and `NoTimeoutWithRoom` | holds, 6,763,990 states |
| `spurious` | `main` where a `@cond.wait` may return early: every invariant of `main`, `BiasCounted` and `NoSignalToNobody` | holds, 114,754 states |

The pinned configurations hold only under assumptions:

- **`pinned`:** no other thread borrows the pinned connection at unpin, except a checkout that has not yet taken the lock it read; and no `disconnect` or `clear_reloadable_connections` runs while a connection is pinned.
- **`pinned_group`** keeps the first and adds two: only the thread that pinned runs a group operation, and nobody pins or unpins during one. The code provides none of the three.
- **`PinnedDisconnectIsPinned`** holds in `pinned_group` and `pinned_tx` because the thread that pinned is the one that disconnects. It is not checked in `pinned_tx_any`, where it does not hold.

One thing the model shows about group operations on a pinned pool, which no Ruby test here confirms: a group operation by a thread other than the one that pinned steals the pinned connection and keeps owning it, since `checkin` does nothing for the pinned connection.

Without the last assumption of `pinned_group`, an unpin during a group operation is the open finding `late_unpin`, below.

### Open on current main

| Configuration | Meaning | Result |
|---|---|---|
| `pinned_unpin_in_flight` | `pinned` with an unpin while another thread borrows the connection | `HolderOwns` violated in 12 states: the trace of `pinned_lease/unpin_in_flight`, here with the queue |
| `fibers_abandoned` | `dead_reclaimed` under fiber isolation | `DeadReclaimed` violated |
| `discard_during_connect` | `discard`, `CheckoutReturnsLeased` only | violated in 6 states |
| `faults_maintenance` | connects that raise with an executor thread doing maintenance, `NoStrandedWaiter` only | violated in 28 states |
| `late_unpin` | `pinned_group` with a pin or an unpin at any time, `GroupWaits` only | violated in 13 states |
| `late_unpin_deadlock` | the same, `NoLockCycle` only | violated in 14 states |
| `late_unpin_raises` | the same, `NoPoolError` only | violated in 15 states |
| `late_unpin_disconnect` | the same, `PinnedDisconnectIsPinned` only | violated in 18 states |

### Two designs for the late unpin

| Configuration | Meaning | Result |
|---|---|---|
| `unpin_locked` | `pinned_group` with a pin or an unpin at any time, and both changes of the first design | holds |
| `unpin_locked_any` | the same where any thread runs the group operation | holds |
| `unpin_locked_tx` | `pinned_tx` with a pin or an unpin at any time, and both changes | holds |
| `unpin_locked_tx_any` | `pinned_tx_any` the same way, with `PinnedDisconnectIsPinned` | holds |
| `unpin_atomic` | as `unpin_locked`, with the three changes of the second design | holds |
| `unpin_atomic_any`, `unpin_atomic_tx`, `unpin_atomic_tx_any` | as the three of the first design | hold |

## Replays

| Configuration | The code before | Result |
|---|---|---|
| `before_4992df6` | 4992df6324f | `LeaseRecorded` violated in 13 states: a disconnect clears the lease registry during a checkout, and the connection is stored on a lease the pool no longer holds |
| `before_fb13445` | fb134455f47, with a `reset!` that raises | `NoLeak` violated in 10 states: the reaping thread is left owning the dead thread's connection |
| `before_9dbbff9` | 9dbbff98885: a nested pin installs a new lock | `LockExcludes` violated in 12 states: a thread is inside the old lock when another enters the new one |
| `before_60249` | #60249 | `NoStrandedWaiter` violated in 17 states |
| `before_60249_flush` | the second half of #60249, with `flush(0)` at any time | `NoStrandedWaiter` violated in 24 states |
| `before_60256` | #60256, with `disconnect!` during maintenance | `MaintainingCounts` violated in 20 states |
| `before_60257` | #60257, with group operations while a connection is pinned, under the assumptions of `pinned_group` | `GroupWaits` violated in 17 states |
| `before_60257_spins` | the same, `CollectedBounded` only | violated in 15 states |
| `before_60258` | #60258 | `AvailIsIdle` violated in 17 states |
| `before_60259` | #60259, under fiber isolation | `GroupSignalledFirst` violated in 19 states |
| `before_60262` | #60262 | `NoLockCycle` violated in 15 states |
| `before_60263` | #60263, where a thread may hold the pinned connection's lock and call a group operation from there | `NoReaperLockCycle` violated in 15 states |
| `before_60268` | #60268, with connects that raise, `NoStrandedWaiter` only | violated in 16 states |
| `before_58490` | #58490, `pinned` | `NoLockCycle` violated in 18 states |
| `before_59172`, `before_59172_raises` | #59172, with maintenance that stalls: `NoWaiterBehindStalled`, and `NoTimeoutWithRoom` | violated in 15 and 15 states |
| `before_59172_lost_signal` | #59172 without its change to `BiasedConditionVariable`, which is its first commit alone: `NoLostSignal` | violated in 31 states |
| `before_59172_spurious` | #59172, where a `@cond.wait` may return early: `NoLostSignal` | violated in 29 states |
| `before_59172_signal_to_nobody` | #59172: `NoSignalToNobody` | violated in 21 states |
| `before_60610` | #60610, with #59172 and maintenance that stalls: `NoWaiterBehindStalled` | violated in 35 states |

The replays up to `before_60268` have one lock for every pin (`Repin` off), as the model had when they were written, and keep the traces they had.

`before_60257` and `before_60257_spins` have the assumptions of `pinned_group` and the fix of #60258, so that #60257 alone decides them: with its fix both hold, 585,874 states. Without them both violate with the fix as well, through the orphan of #60258, a group operation by another thread keeping the pinned connection, or a pin and an unpin during the `disconnect`.


### Checked once, not in `bin/check`

These have more than a million states, so they are not in `bin/check`. Each was checked with manyan when it was moved out, and again on `02cb5d9de786`, with the counter of `BiasedConditionVariable` in the model, but those the table says were not: the machine ran out of memory under checks of this size, and they wait for a runner with a cap. The pinned ones have no maintenance, so #59172 and #60610 change in them only what the bias counter adds. The tables above say what each checks.

| Configuration | Result |
|---|---|
| `faults_checkout_ends` | holds, 1,430,317 states |
| `flush_zero_checkout_ends` | holds, 1,393,598 states |
| `forced_maintenance` | holds, 23,905,023 states |
| `maintenance` | holds, 2,769,324 states |
| `maintenance_flush_zero` | holds, 2,988,633 states |
| `pinned_tx_any` | not checked again: 11,924,386 states before #59172 and #60610 |
| `unpin_locked_any`, `unpin_locked_tx`, `unpin_locked_tx_any` | not checked again: 4,839,154, 1,251,709 and 7,099,037 states before #59172 and #60610 |
| `unpin_atomic_any`, `unpin_atomic_tx`, `unpin_atomic_tx_any` | not checked again: 4,517,139, 1,224,201 and 6,549,848 states before #59172 and #60610 |
| `stalled`, `stalled_flush_zero`, `stalled_faults` | hold, 5,373,090, 5,753,971 and 6,763,990 states |
| `checkout_ends` | holds, 1,140,481 states |
| `wide` | not checked again: 1,134,148 states before #59172 and #60610 |

## Open findings

`pinned_unpin_in_flight`, an unpin while another thread has the pinned connection from `lease_connection`:

```mermaid
sequenceDiagram
  autonumber
  participant P as pinning thread<br/>unpin_connection!
  participant T as another thread<br/>lease_connection
  Note over P: holds no lock
  P->>P: pin_connection!: @pinned_connection = connection,<br/>which it owns
  T->>T: checkout: connection = @pinned_connection,<br/>lock = connection.lock
  Note over T: holds the pinned connection's lock<br/>and the monitor
  T->>T: connection.verify, return connection
  Note over T: holds no lock
  T->>T: checkout_lease: lease.connection = connection
  Note over P: holds the pinned connection's lock
  rect rgb(255, 225, 225)
    P->>P: unpin_connection!: @pinned_connections_depth -= 1,<br/>@pinned_connection = nil
    Note over P,T: ✗ HolderOwns: the other thread holds<br/>a connection the pinning thread owns
  end
  Note over P: holds the pinned connection's lock<br/>and the monitor
  P->>P: connection.steal!, checkin(connection):<br/>@available.add conn
```

The trace ends at the unpin, and the last step is the rest of `unpin_connection!`: the connection is in the queue while the other thread's lease still has it.

### An abandoned fiber keeps its connection

`fibers_abandoned`: `reap` takes back the connections whose owner is not `alive?`. A thread that ended is not. A fiber that was abandoned while suspended still is, so its connection is never reaped.

```mermaid
sequenceDiagram
  autonumber
  participant F as fiber<br/>lease_connection
  participant R as reaper thread<br/>ConnectionPool#35;reap
  F->>F: checkout: conn.lease,<br/>@owner = IsolatedExecutionState.context, the fiber
  F->>F: Fiber.yield, and nothing resumes it
  loop every pass of the reaper
    Note over R: holds @reaper_lock and the monitor
    rect rgb(255, 225, 225)
      R->>R: reap: conn.in_use? is true,<br/>!conn.owner.alive? is false
      Note over F,R: ✗ DeadReclaimed: the connection is never stolen
    end
  end
```

`fiber_isolation_test.rb` shows it next to the same scenario under thread isolation. It may be a known limit and not a bug. Not seen in the wild.

### A checkout that was connecting when the pool is discarded gets a connection nobody owns

`discard_during_connect`: `try_to_checkout_new_connection` finds the pool discarded in its second critical section, calls `conn.discard!`, does not lease the connection, and still returns it. `discard_during_connect_test.rb` reproduces it.

```mermaid
sequenceDiagram
  autonumber
  participant T as checkout thread<br/>try_to_checkout_new_connection
  participant S as another thread<br/>ConnectionPool#35;discard!
  participant D as database
  Note over T: holds the monitor
  T->>T: can_establish_new_connection?,<br/>@now_connecting += 1
  Note over T: holds no lock
  T->>D: new_connection
  Note over S: holds @reaper_lock and the monitor
  S->>S: @connections = @available = @leases = nil
  Note over S: holds no lock
  D-->>T: conn
  Note over T: holds the monitor
  T->>T: @now_connecting -= 1,<br/>self.discarded?: conn.discard!
  rect rgb(255, 225, 225)
    T->>T: returns conn, without conn.lease
    Note over T,S: ✗ CheckoutReturnsLeased
  end
```

`discard!` is meant for the child of a fork, where no other thread survives, so it takes a `discard!` called by hand while another thread connects.

### A checkout waiting for a connection under maintenance is not woken by a failed connect

`faults_maintenance`: a thread that waits for a connection under maintenance (`try_to_queue_for_background_connection`) is not woken by a connect that fails, since that method waits while the pool has room by design. When the connection it waited for is taken away and the one made for the waiting thread fails to establish, it waits for its timeout on an empty pool. In the trace a `disconnect` takes the connection, and the connect that fails is the one of `bulk_make_new_connections`, at the end of `with_new_connections_blocked`.

`faults_maintenance`, in the trace TLC finds, where a `disconnect` takes the connection and the one it makes for the waiting thread fails to establish:

```mermaid
sequenceDiagram
  autonumber
  participant A as checkout thread<br/>try_to_queue_for_background_connection
  participant X as executor thread<br/>sequential_maintenance
  participant G as disconnect thread<br/>ConnectionPool#35;disconnect
  participant D as database
  Note over X: holds the monitor
  X->>X: checkout_for_maintenance: @maintaining += 1,<br/>conn.lease
  Note over X: holds no lock
  Note over A: holds the monitor
  A->>A: @maintaining > @available.num_waiting:<br/>@available.poll(checkout_timeout)
  Note over A: holds no lock
  A->>A: @cond.wait
  Note over G: holds @reaper_lock, and the monitor<br/>except in @cond.wait
  G->>G: checkout_for_exclusive_access: @cond.wait
  X->>G: return_from_maintenance: @available.add_back(conn),<br/>@cond.signal, @maintaining -= 1
  G->>A: the block: checkin conn signals, conn.disconnect!,<br/>@connections = [], @available.clear
  G->>G: ensure of with_new_connections_blocked:<br/>num_new_conns_required = num_waiting_in_queue, 1
  G->>D: bulk_make_new_connections: new_connection raises
  G->>A: @available.wake_all
  Note over A: holds the monitor
  rect rgb(255, 225, 225)
    A->>A: wait_poll: any? is false, and it gave<br/>no block to poll: @cond.wait again
    Note over A,G: ✗ NoStrandedWaiter: the pool is empty and has room
  end
```

#60268 leaves this case and says so. No Ruby test here confirms it.

### An unpin during a `disconnect` in another thread

`unpin_connection!` writes `@pinned_connection` inside the connection's lock, and outside both of the pool's. A group operation holds `@reaper_lock` from its first look at the pool to the end of its block, and reads `@pinned_connection` three times on the way: when it counts the connections it has, in the `checkin` of each connection in its block, and for the connection it disconnects last, after it released both locks. An unpin in another thread between two of those reads gives three outcomes. `late_unpin_test.rb` reproduces each on the real pool, by pausing the two threads where the trace has them.

All three start as `late_unpin`: the `disconnect` counts a connection as the pinned one, so it does not wait for it, and the thread that pinned it takes it back before the block runs.

`late_unpin_deadlock`: the block finds a connection in use that is not pinned any more, and checks it in. `checkin` takes the connection's lock, which is still the lock of the pin, with the monitor. `unpin_connection!` is inside that lock and needs the monitor for its own `checkin`.

```mermaid
sequenceDiagram
  autonumber
  participant P as pinning thread<br/>pin_connection!, unpin_connection!
  participant G as disconnect thread<br/>ConnectionPool#35;disconnect
  Note over P: holds no lock
  P->>P: lease_connection, pin_connection!(true):<br/>@pinned_connection = connection
  Note over G: holds @reaper_lock and the monitor
  G->>G: attempt_to_checkout_all_existing_connections:<br/>collected_conns = [the pinned connection]
  G->>G: collected_conns.size == @connections.size: return
  Note over G: holds @reaper_lock
  Note over P: holds the pinned connection's lock
  P->>P: unpin_connection!: @pinned_connections_depth -= 1,<br/>@pinned_connection = nil
  rect rgb(255, 225, 225)
    Note over P,G: ✗ GroupWaits: the disconnect goes on, and a connection<br/>of the pool is neither its own nor the pinned one
  end
  Note over G: holds @reaper_lock and the monitor
  G->>G: the block: conn.in_use?, conn.steal!
  rect rgb(255, 225, 225)
    G->>P: checkin conn: @pinned_connection.equal?(conn) is false,<br/>conn.lock.synchronize waits for the lock of the pin
    P->>G: connection.steal!, connection.lock_thread = nil,<br/>checkin(connection): synchronize waits for the monitor
    Note over P,G: ✗ NoLockCycle: neither wait has a timeout
  end
```

Both threads wait for ever, and every other thread that needs the pool waits behind them for the monitor.

`late_unpin_raises`: the unpin is one step further, past `connection.lock_thread = nil`, so the connection has no lock and the block does not wait. It checks the connection in, disconnects it and empties the pool. The `checkin` of `unpin_connection!` then finds a connection nobody has.

```mermaid
sequenceDiagram
  autonumber
  participant P as pinning thread<br/>unpin_connection!
  participant G as disconnect thread<br/>ConnectionPool#35;disconnect
  Note over G: holds @reaper_lock
  G->>G: collected_conns = [the pinned connection]: return
  Note over P: holds the pinned connection's lock
  P->>P: @pinned_connection = nil, connection.steal!,<br/>connection.lock_thread = nil
  Note over G: holds @reaper_lock and the monitor
  G->>G: the block: conn.steal!, checkin conn, conn.disconnect!,<br/>@connections = [], @available.clear
  Note over G: holds @reaper_lock
  Note over P: holds the pinned connection's lock<br/>and the monitor
  rect rgb(255, 225, 225)
    P->>P: checkin(connection): conn.expire raises<br/>"Cannot expire connection, it is not currently leased."
    Note over P,G: ✗ NoPoolError
  end
```

In a transactional test that is the teardown raising `ActiveRecord::ActiveRecordError`.

`late_unpin_disconnect`: the `disconnect` is over but for the pinned connection, which it disconnects once it has released `@reaper_lock` (#60263). The connection is unpinned there: it is back in the queue with no lock, another thread checks it out, and `disconnect_pinned_connection` closes it under that thread.

```mermaid
sequenceDiagram
  autonumber
  participant P as pinning thread<br/>unpin_connection!
  participant G as disconnect thread<br/>ConnectionPool#35;disconnect
  participant T as another thread<br/>ConnectionPool#35;checkout
  participant D as database
  Note over G: holds @reaper_lock and the monitor
  G->>G: the block: pinned_connection = @pinned_connection,<br/>conn.steal!, @connections = [pinned_connection]
  Note over G: holds no lock
  Note over P: holds the pinned connection's lock
  P->>P: unpin_connection!: @pinned_connection = nil,<br/>connection.steal!, connection.lock_thread = nil
  Note over P: holds the pinned connection's lock<br/>and the monitor
  P->>P: checkin(connection): @available.add conn
  Note over P: holds no lock
  Note over T: holds the monitor
  T->>T: checkout: @available.poll, conn.lease
  Note over T: holds no lock
  T->>D: a query on the connection
  rect rgb(255, 225, 225)
    G->>D: disconnect_pinned_connection(pinned_connection):<br/>connection.lock is a NullLock, connection.disconnect!
    Note over G,T: ✗ PinnedDisconnectIsPinned: the connection is closed<br/>while another thread uses it
  end
```

The trace TLC reports ends with the connection in the queue, before any thread checks it out. The Ruby test goes one step on: the other thread runs a query, and finds its connection closed after the `disconnect` returned.

`disconnect!`, `clear_reloadable_connections` and `clear_reloadable_connections!` go through the same three reads. It takes a group operation in one thread while another thread unpins: a transactional test whose teardown runs while a server thread, or a thread the test started, disconnects or reloads the pool. Not seen in the wild. A loop of pins and unpins against a loop of `disconnect` did not hit it in four runs of ten seconds, 400,000 to 650,000 unpins and about 5,000 disconnects each: the windows are a few lines of Ruby wide.

**A first design.** Two changes, each a switch of the model that is off for current main:

- `UnpinLocksReaper`: `unpin_connection!` takes `@reaper_lock` around what it does, inside the connection's lock. A group operation and an unpin then exclude each other: the unpin waits for the block to end, or the group operation finds the connection unpinned and in use, and waits for it as for any other. The order is the one a transaction block that calls a group operation has, the connection's lock and then `@reaper_lock`, which #60263 made safe.
- `RecheckPinnedDisc`: `disconnect_pinned_connection` runs after `@reaper_lock` is released, so the first change does not reach it. It calls `disconnect!` only when the connection it was given is still the pinned one, with the lock it took, as `checkout` does since #58490.

```ruby
def unpin_connection! # :nodoc:
  raise "There isn't a pinned connection #{object_id}" unless @pinned_connection

  @pinned_connection.lock.synchronize do
    @reaper_lock.synchronize do
      @pinned_connections_depth -= 1
      connection = @pinned_connection
      @pinned_connection = nil if @pinned_connections_depth.zero?

      if @pinned_connection.nil?
        connection.pinned = false
        connection.steal!
        connection.lock_thread = nil
        checkin(connection)
      end
    end
  end
end

def disconnect_pinned_connection(connection)
  lock = connection.lock
  lock.synchronize do
    connection.disconnect! if @pinned_connection.equal?(connection) && connection.lock.equal?(lock)
  end
end
```

Before, an unpin goes ahead while a `disconnect` is between its count and its block, as in the first diagram above. After:

```mermaid
sequenceDiagram
  autonumber
  participant P as pinning thread<br/>unpin_connection!
  participant G as disconnect thread<br/>ConnectionPool#35;disconnect
  participant D as database
  Note over G: holds @reaper_lock and the monitor
  G->>G: attempt_to_checkout_all_existing_connections:<br/>collected_conns = [the pinned connection]: return
  Note over G: holds @reaper_lock
  Note over P: holds the pinned connection's lock
  P->>G: unpin_connection!: @reaper_lock.synchronize waits
  Note over G: holds @reaper_lock and the monitor
  G->>G: the block: pinned_connection = @pinned_connection,<br/>checkin conn does nothing for it,<br/>@connections = [pinned_connection]
  Note over G: holds no lock
  Note over P: holds the pinned connection's lock<br/>and @reaper_lock
  P->>P: @pinned_connections_depth -= 1, @pinned_connection = nil,<br/>connection.steal!, connection.lock_thread = nil
  Note over P: and the monitor
  P->>P: checkin(connection): conn.expire, @available.add conn
  Note over P: holds no lock
  Note over G: holds the lock it read, a NullLock by now
  G->>G: disconnect_pinned_connection(pinned_connection):<br/>@pinned_connection.equal?(connection) is false, nothing to do
```

When the `disconnect` gets the connection's lock first, it disconnects a connection that is still pinned, and the unpin waits for that lock:

```mermaid
sequenceDiagram
  autonumber
  participant P as pinning thread<br/>unpin_connection!
  participant G as disconnect thread<br/>ConnectionPool#35;disconnect
  participant D as database
  Note over G: holds no lock
  G->>G: disconnect_pinned_connection(pinned_connection):<br/>lock = connection.lock
  Note over G: holds the pinned connection's lock
  P->>G: unpin_connection!: @pinned_connection.lock.synchronize waits
  G->>D: @pinned_connection.equal?(connection) and<br/>connection.lock.equal?(lock): connection.disconnect!
  Note over G: holds no lock
  Note over P: holds the pinned connection's lock<br/>and @reaper_lock
  P->>P: @pinned_connection = nil, connection.steal!,<br/>connection.lock_thread = nil, checkin(connection)
```

`unpin_locked`, `unpin_locked_any`, `unpin_locked_tx` and `unpin_locked_tx_any` hold with both changes, with a pin or an unpin at any time.

Each change is needed. On `late_unpin` with every invariant of `pinned_group`, `UnpinLocksReaper` alone violates `PinnedDisconnectIsPinned` in 19 states, and `RecheckPinnedDisc` alone `GroupWaits` in 13. The order of the two locks in `unpin_connection!` rests on #60263: with both changes and that fix off, it violates `NoReaperLockCycle`, an unpin that waits for `@reaper_lock` inside the connection's lock, against a `disconnect` that waits for the connection's lock inside `@reaper_lock`. These three were run once and are not in `bin/check`.

In Ruby, on a clone of `fe38b17a171` with the two changes: the three tests of `late_unpin_test.rb` no longer reach their hazard (two time out waiting for an unpin that now waits for the `disconnect`, and the third finds its connection still connected), the other tests of this directory pass, and so do `connection_pool_test.rb`, `test_fixtures_test.rb`, `fixtures_test.rb`, `connection_handler_test.rb`, `transactions_test.rb` and `connection_management_test.rb` of Rails, on SQLite. A test written for the design, run and not kept, has the unpin wait for the `disconnect` and leaves the connection in the queue, usable.

What it costs:

- `unpin_connection!` waits for a pass of the reaper thread, or for a group operation, to end. Without an async executor the reaper thread does the maintenance under `@reaper_lock`, pings and connects included.
- A `disconnect` that succeeds today can time out. It waits for a connection a thread holds, the thread pins that connection and unpins it, and the unpin waits for `@reaper_lock` while the `disconnect` waits for the connection. Today the unpin checks the connection in and the `disconnect` goes on. With the design it raises `ExclusiveConnectionTimeoutError` after twice the checkout timeout, as it does for a thread that keeps its connection, and the unpin goes on then. The model reaches that state in 13 states, and no property is about it: a group operation may time out at any moment in the model.
- With `lock_threads = false`, as `parallelize(with: :threads)` sets it, the pin has a `NullLock`. The check of `disconnect_pinned_connection` and its `disconnect!` are then not one critical section, and an unpin and a checkout between the two leave the third outcome open. The model gives every pin a real lock.
- `discard!` takes `@reaper_lock` and then, in the MySQL adapters, the connection's lock. An unpin now takes them in the other order. The two already wait for each other through the monitor today, and `discard!` is for the child of a fork.

`pin_connection!` is left alone: the model holds with a pin at any time.

**A second design, without that wait.** The first design has `unpin_connection!` wait for the group operation. This one has it never wait for more than a critical section. The first two outcomes come from a group operation that counts the pinned connection once and trusts that count until its block is over: here it keeps no count, and the pin cannot end between its last look and the end of its block.

- `UnpinAtomic`: `unpin_connection!` does what it does in one critical section of the monitor, inside the connection's lock, so `@pinned_connection` is written under the monitor. The order is the one its `checkin` already has.
- `GroupHoldsMonitor`: a group operation keeps no count. In each round it has every connection when each is its own or the pinned one, and it keeps the monitor from the round that finds so to the end of its block. In the Ruby below it has the monitor from `reap` on, and gives it up only in `@cond.wait`, while it waits for a connection. The model checks the weaker version: `reap`, each round and each checkin after a timeout are steps other threads may come between.
- `RecheckPinnedDisc`, as in the first design, with the check and the `disconnect!` inside the monitor: an unpin cannot come between the two, also when the pin has no lock.

```ruby
def unpin_connection! # :nodoc:
  raise "There isn't a pinned connection #{object_id}" unless @pinned_connection

  @pinned_connection.lock.synchronize do
    synchronize do
      @pinned_connections_depth -= 1
      connection = @pinned_connection
      @pinned_connection = nil if @pinned_connections_depth.zero?

      if @pinned_connection.nil?
        connection.pinned = false
        connection.steal!
        connection.lock_thread = nil
        checkin(connection)
      end
    end
  end
end

def disconnect_pinned_connection(connection)
  lock = connection.lock
  lock.synchronize do
    synchronize do
      connection.disconnect! if @pinned_connection.equal?(connection) && connection.lock.equal?(lock)
    end
  end
end

def with_exclusively_acquired_all_connections(raise_on_acquisition_timeout = true)
  @reaper_lock.synchronize do
    with_new_connections_blocked do
      synchronize do
        attempt_to_checkout_all_existing_connections(raise_on_acquisition_timeout)
        yield
      end
    end
  end
end

def attempt_to_checkout_all_existing_connections(raise_on_acquisition_timeout = true)
  synchronize do
    reap # No need to wait for dead owners
  end

  newly_checked_out = []
  timeout_time      = Process.clock_gettime(Process::CLOCK_MONOTONIC) + (@checkout_timeout * 2)

  @available.with_a_bias_for(ActiveSupport::IsolatedExecutionState.context) do
    loop do
      synchronize do
        context = ActiveSupport::IsolatedExecutionState.context
        return if @now_connecting == 0 && @connections.all? { |conn| conn.owner == context || conn.equal?(@pinned_connection) }

        remaining_timeout = timeout_time - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        remaining_timeout = 0 if remaining_timeout < 0
        newly_checked_out << checkout_for_exclusive_access(remaining_timeout)
      end
    end
  end
  # the rescues and the ensure as they are
end
```

After, where the first diagram above has the unpin between the count and the block:

```mermaid
sequenceDiagram
  autonumber
  participant P as pinning thread<br/>unpin_connection!
  participant G as disconnect thread<br/>ConnectionPool#35;disconnect
  Note over G: holds @reaper_lock and the monitor
  G->>G: attempt_to_checkout_all_existing_connections:<br/>every connection is its own or the pinned one, return
  Note over P: holds the pinned connection's lock
  P->>G: unpin_connection!: synchronize waits for the monitor
  G->>G: the block: pinned_connection = @pinned_connection,<br/>checkin conn does nothing for it,<br/>@connections = [pinned_connection]
  Note over G: holds no lock
  Note over P: holds the pinned connection's lock<br/>and the monitor
  P->>P: @pinned_connections_depth -= 1, @pinned_connection = nil,<br/>connection.steal!, connection.lock_thread = nil,<br/>checkin(connection): conn.expire, @available.add conn
  Note over P: holds no lock
  Note over G: holds the lock it read, a NullLock by now,<br/>and the monitor
  G->>G: disconnect_pinned_connection(pinned_connection):<br/>@pinned_connection.equal?(connection) is false, nothing to do
```

And where the first design costs the `disconnect` its timeout: it waits for a connection, and the thread that holds it pins it and unpins it.

```mermaid
sequenceDiagram
  autonumber
  participant P as pinning thread<br/>pin_connection!, unpin_connection!
  participant G as disconnect thread<br/>ConnectionPool#35;disconnect
  Note over G: holds @reaper_lock and the monitor
  G->>G: a connection is another thread's and not pinned:<br/>checkout_for_exclusive_access
  Note over G: holds @reaper_lock
  G->>G: @cond.wait
  Note over P: holds no lock
  P->>P: pin_connection!(true): @pinned_connection = connection
  Note over P: holds the pinned connection's lock<br/>and the monitor
  P->>G: unpin_connection!: @pinned_connection = nil, connection.steal!,<br/>checkin(connection): @available.add conn, @cond.signal
  Note over P: holds no lock
  Note over G: holds @reaper_lock and the monitor
  G->>G: conn.lease, and every connection is its own:<br/>return, and the block
```

`unpin_atomic`, `unpin_atomic_any`, `unpin_atomic_tx` and `unpin_atomic_tx_any` hold with the three changes, with a pin or an unpin at any time. Each change is needed. On `late_unpin` with every invariant of `pinned_group`: without `GroupHoldsMonitor`, `GroupWaits` is violated in 14 states; without `UnpinAtomic`, `NoLockCycle` in 11; without `RecheckPinnedDisc`, `PinnedDisconnectIsPinned` in 16. These three were run once and are not in `bin/check`. The one without `UnpinAtomic` is not an interleaving the model found: the block is one step with `GroupHoldsMonitor`, so the unpin that writes `@pinned_connection` in the middle of it is an action of its own (`GMidBlock`), written with the wait of `late_unpin_deadlock` in it. The unpin that is one step further, and raises, is not modelled there.

In Ruby, on a clone of `fe38b17a171` with the changes, the same tests as for the first design give the same results. Two more were written, run on main and on both designs, and not kept:

| | main | first design | second design |
|---|---|---|---|
| a `disconnect` waits for a connection whose thread pins and unpins it | disconnects | `ExclusiveConnectionTimeoutError` | disconnects |
| a pin without a lock is unpinned between the check of `disconnect_pinned_connection` and its `disconnect!` | the connection is closed under the thread that checked it out | the same | the unpin waits |

What it costs:

- `disconnect_pinned_connection` calls `disconnect!` on the pinned connection with the monitor, as the block does for every other connection. It takes the connection's lock first, so the order of #60262 is kept.
- A group operation holds the monitor from `reap` to the end of its block, but for its waits. Today another thread may get the monitor between two of its critical sections, and finds new connections blocked.
- The count is gone, and with it what `CountPinnedOnce` (#60257) decided: there is nothing to count twice. `CollectedBounded` says nothing with this design.
- The model has every pin with a real lock, so the second row of the table rests on the Ruby run alone.

## Replays

`before_4992df6`, a `disconnect` between the `connection_lease` and the `checkout` of a `lease_connection`:

```mermaid
sequenceDiagram
  autonumber
  participant T as client thread<br/>lease_connection
  participant G as disconnect thread<br/>ConnectionPool#35;disconnect
  participant D as database
  T->>T: lease = connection_lease
  Note over T: checkout: holds the monitor
  T->>T: @available.poll is nil
  Note over T: holds no lock
  Note over G: holds @reaper_lock and the monitor
  G->>G: the block of disconnect: @leases.clear
  Note over G: holds no lock
  T->>D: try_to_checkout_new_connection: new_connection
  Note over T: holds the monitor
  T->>T: adopt_connection(conn), conn.lease
  Note over T: holds no lock
  alt before 4992df6324f
    rect rgb(255, 225, 225)
      T->>T: lease.connection ||= checkout,<br/>on the Lease that @leases no longer holds
      Note over T,G: ✗ LeaseRecorded
    end
  else since 4992df6324f
    T->>T: checkout_lease: lease.terminated? is true,<br/>lease = connection_lease
    T->>T: lease.connection = connection
  end
```

`before_fb13445`, a `reset!` that raises in `reap`:

```mermaid
sequenceDiagram
  autonumber
  participant R as reaper thread<br/>ConnectionPool#35;reap
  participant D as database
  Note over R: holds @reaper_lock and the monitor
  R->>R: conn.in_use? and !conn.owner.alive?:<br/>conn.steal!, @owner is the reaper thread
  Note over R: holds @reaper_lock
  R->>D: conn.active? is true, conn.reset!
  D-->>R: raises
  alt before fb134455f47
    rect rgb(255, 225, 225)
      R->>R: reap ends with the exception,<br/>checkin conn is not reached
      Note over R,D: ✗ NoLeak: the reaper thread owns the connection
    end
  else since fb134455f47
    R->>R: error_reporter.handle returns false:<br/>remove conn
    R->>D: conn.disconnect!
  end
```

`before_9dbbff9`, a nested pin while a checkout is inside the pinned connection's lock:

```mermaid
sequenceDiagram
  autonumber
  participant P as pinning thread<br/>pin_connection!
  participant A as checkout thread<br/>ConnectionPool#35;checkout
  participant B as another checkout thread<br/>ConnectionPool#35;checkout
  P->>P: pin_connection!(true):<br/>@pinned_connection.lock_thread = context
  Note over A: holds the pinned connection's lock
  A->>A: @pinned_connection.lock.synchronize
  alt before 9dbbff98885
    P->>P: a nested pin_connection!(true): lock_thread = context<br/>again, @lock is a new ThreadMonitor
    Note over B: holds the new lock
    rect rgb(255, 225, 225)
      B->>B: @pinned_connection.lock.synchronize
      Note over A,B: ✗ LockExcludes: two threads, each inside<br/>a lock of the pinned connection
    end
  else since 9dbbff98885
    P->>P: a nested pin_connection!(true):<br/>lock.equal?(NullLock) is false, the lock stays
    B->>A: @pinned_connection.lock.synchronize<br/>waits for the first checkout
  end
```

### A checkout can wait for its timeout on a pool that has room

`before_60249`:

1. A thread checks out. Nothing is available, and `try_to_checkout_new_connection` returns nil because a `disconnect` (or `clear_reloadable_connections`) in another thread has new connections blocked.
2. The disconnect finishes. The ensure of `with_new_connections_blocked` counts the waiting threads to make connections for them, and counts none: the first thread has not reached `@available.poll(checkout_timeout)` yet.
3. The first thread starts to wait. The pool is empty and nothing will be checked in, so it raises `ConnectionTimeoutError`, "all pooled connections were in use", after `checkout_timeout`.

`before_60249_flush`: a checkin signals a waiting thread, and `flush` takes that connection before the thread has the monitor again. `#remove` makes a connection for a waiting thread when it takes one away, `#flush` did not.

**Fix.** [#60249](https://github.com/rails/rails/pull/60249) fixed both: `try_to_checkout_new_connection(checkout_timeout)` starts the wait in the critical section that finds it cannot connect, and `flush` calls `bulk_make_new_connections` for the waiting threads. `stranded_waiter_test.rb` replays both on the real pool.

`before_60249`, a checkout that races the end of a `disconnect` on an empty pool:

```mermaid
sequenceDiagram
  autonumber
  participant A as checkout thread<br/>acquire_connection
  participant G as disconnect thread<br/>with_new_connections_blocked
  participant D as database
  Note over G: holds @reaper_lock, and the monitor in each step
  G->>G: @threads_blocking_new_connections += 1
  Note over A: holds the monitor
  A->>A: @available.poll is nil, and<br/>@threads_blocking_new_connections.zero? is false
  alt before #35;60249
    Note over A: holds no lock
    G->>G: ensure: @threads_blocking_new_connections -= 1,<br/>num_new_conns_required = num_waiting_in_queue, 0
    Note over A: holds the monitor
    rect rgb(255, 225, 225)
      A->>A: @available.poll(checkout_timeout):<br/>@num_waiting += 1, @cond.wait
      Note over A,G: ✗ NoStrandedWaiter: the pool is empty and has room
    end
  else since #35;60249
    A->>A: in the same synchronize, @available.poll(checkout_timeout):<br/>@num_waiting += 1, @cond.wait
    Note over A: holds no lock
    G->>G: ensure: @threads_blocking_new_connections -= 1,<br/>num_new_conns_required = num_waiting_in_queue, 1
    G->>D: bulk_make_new_connections: new_connection
    G->>A: checkin(new_conn): @available.add conn, @cond.signal
    Note over A: holds the monitor
    A->>A: return remove if any?, conn.lease
  end
```

`before_60249_flush`, where the checkin is the one of a `bulk_make_new_connections` and the reaper thread flushes with an `idle_timeout` of 0:

```mermaid
sequenceDiagram
  autonumber
  participant A as checkout thread<br/>Queue#35;wait_poll
  participant B as another thread<br/>ConnectionPool#35;checkin
  participant R as reaper thread<br/>ConnectionPool#35;flush
  participant D as database
  Note over A: holds no lock
  A->>A: @cond.wait(timeout - elapsed)
  Note over B: holds conn.lock and the monitor
  B->>A: @available.add conn: @cond.signal
  Note over R: holds @reaper_lock and the monitor
  R->>R: conn.lease, @available.delete conn,<br/>@connections.delete conn
  alt before #35;60249
    Note over R: holds @reaper_lock
    R->>D: conn.disconnect!
    Note over A: holds the monitor
    rect rgb(255, 225, 225)
      A->>A: any? is false: @cond.wait again
      Note over A,R: ✗ NoStrandedWaiter: the pool is empty and has room
    end
  else since #35;60249
    R->>R: new_connections_needed =<br/>[idle_connections.size, @available.num_waiting - @maintaining].min, 1
    Note over R: holds @reaper_lock
    R->>D: conn.disconnect!
    R->>D: bulk_make_new_connections: new_connection
    R->>A: checkin(new_conn): @available.add conn, @cond.signal
    Note over A: holds the monitor
    A->>A: return remove if any?, conn.lease
  end
```

Since #60268 the woken thread that finds room establishes its own connection, which closes the second case by itself: `before_60249_flush` has `WakeOnFailedConnect` off too.

### `disconnect!` during maintenance leaves `@maintaining` too high

`before_60256`:

1. Maintenance checks a connection out (`checkout_for_maintenance`, `@maintaining` is 1) and works on it outside the monitor: a keepalive ping, a connect.
2. `disconnect!` cannot get that connection within twice `checkout_timeout`, gives up waiting, steals it, checks it in and drops it.
3. The maintenance work returns. `return_from_maintenance` raises in `conn.expire`, one line before `@maintaining -= 1`.

`@maintaining` stayed at 1 for the life of the pool, and a checkout that found the queue empty waited for a connection that never came.

**Fix.** [#60256](https://github.com/rails/rails/pull/60256) counts `@maintaining` down in an `ensure`. `maintenance_leak_test.rb` replays it.

`before_60256`:

```mermaid
sequenceDiagram
  autonumber
  participant X as executor thread<br/>sequential_maintenance
  participant G as disconnect! thread<br/>ConnectionPool#35;disconnect
  participant D as database
  Note over X: holds the monitor
  X->>X: checkout_for_maintenance: @maintaining += 1,<br/>@available.delete(conn), conn.lease
  Note over X: holds no lock
  X->>D: maintenance_work.call conn
  Note over G: holds @reaper_lock, and the monitor<br/>except in @cond.wait
  G->>G: checkout_for_exclusive_access raises<br/>ExclusiveConnectionTimeoutError, which is rescued
  G->>D: the block: conn.steal!, checkin conn, conn.disconnect!
  G->>G: @connections = [], @available.clear
  Note over X: holds the monitor
  X->>X: return_from_maintenance: conn.expire(false) raises,<br/>the connection is not leased
  alt before #35;60256
    rect rgb(255, 225, 225)
      X->>X: @maintaining -= 1 is not reached
      Note over X,G: ✗ MaintainingCounts: @maintaining stays at 1
    end
  else since #35;60256
    X->>X: ensure: @maintaining -= 1
  end
```

### With a pinned connection, `disconnect` does not wait for the other connections, and deadlocks with a checkout

`attempt_to_checkout_all_existing_connections` has every connection once `collected_conns.size == @connections.size`, and added what `checkout` returned to `collected_conns` without looking at it. With a pinned connection every `checkout` returns that one.

- **`before_60257`:** the pool has the pinned connection and one another thread uses. The second `checkout` returns the pinned connection again, the sizes are equal, and `disconnect` steals and disconnects the connection the other thread is using.
- **`before_60257_spins`:** another thread is establishing a connection, so the loop goes on, and counts past the number of connections. The sizes are never equal again, and the pinned `checkout` never waits, so there is no timeout: `disconnect` spins on the monitor.
- **`before_60262`:** `checkout` takes the pinned connection's lock, then the pool's monitor. `disconnect` called `disconnect!` on the pinned connection with the monitor held, so it took them in the other order. A `disconnect` and a checkout in another thread could each hold one and wait for the other.

**Fix.** [#60257](https://github.com/rails/rails/pull/60257) counts the pinned connection up front and takes the others from the queue. [#60262](https://github.com/rails/rails/pull/60262) disconnects the pinned connection outside the monitor and leaves it out of `reap`. `pinned_disconnect_test.rb` replays all three.

`before_60257`, in the case above: the thread that pinned calls `disconnect` while another thread uses a second connection. The shortest trace TLC finds for the configuration is another one, 14 states: another thread pins and unpins while the `disconnect` collects. That trace does not need the code before #60257. The configuration allows a pin during a group operation (`PinStable = FALSE`), and with the switch of #60257 on (`CountPinnedOnce = TRUE`) it still violates `GroupWaits`, in 13 states. The case above is the trace with `PinStable = TRUE`, 17 states, run once. So `before_60257` and `before_60257_spins` fail as expected, but not only because of what #60257 fixed.

```mermaid
sequenceDiagram
  autonumber
  participant P as pinning thread<br/>ConnectionPool#35;disconnect
  participant T as another thread<br/>owns a second connection
  P->>P: pin_connection!: @pinned_connection = connection
  Note over P: holds @reaper_lock and the monitor
  P->>P: attempt_to_checkout_all_existing_connections:<br/>collected_conns.size is 1, @connections.size is 2
  alt before #35;60257
    P->>P: checkout_for_exclusive_access: checkout(checkout_timeout)<br/>returns @pinned_connection
    P->>P: collected_conns << conn, and<br/>collected_conns.size == @connections.size: return
    rect rgb(255, 225, 225)
      P->>T: the block of disconnect: conn.steal!, checkin conn,<br/>conn.disconnect! on the second connection
      Note over P,T: ✗ GroupWaits
    end
  else since #35;60257
    P->>P: checkout_for_exclusive_access:<br/>checkout_and_verify(acquire_connection(checkout_timeout))
    Note over P: holds @reaper_lock
    P->>P: @cond.wait
    T->>P: checkin: @available.add conn, @cond.signal
    Note over P: holds @reaper_lock and the monitor
    P->>P: collected_conns << conn, and<br/>collected_conns.size == @connections.size: return
  end
```

`before_60257_spins`, where the other thread is establishing its connection:

```mermaid
sequenceDiagram
  autonumber
  participant P as pinning thread<br/>ConnectionPool#35;disconnect
  participant T as another thread<br/>try_to_checkout_new_connection
  participant D as database
  P->>P: pin_connection!: @pinned_connection = connection
  Note over T: holds the monitor
  T->>T: @now_connecting += 1
  Note over T: holds no lock
  T->>D: new_connection
  Note over P: holds @reaper_lock and the monitor
  P->>P: collected_conns.size == @connections.size,<br/>1 and 1, and @now_connecting == 0 is false
  P->>P: checkout_for_exclusive_access returns @pinned_connection:<br/>collected_conns.size is 2
  rect rgb(255, 225, 225)
    P->>P: the loop again: collected_conns.size is 3
    Note over P,T: ✗ CollectedBounded: the sizes are never equal again
  end
```

`before_60262`, the two locks taken in the two orders:

```mermaid
sequenceDiagram
  autonumber
  participant P as pinning thread<br/>ConnectionPool#35;disconnect
  participant T as another thread<br/>ConnectionPool#35;checkout
  P->>P: pin_connection!: @pinned_connection = connection
  Note over P: holds @reaper_lock, and the monitor in each step
  P->>P: attempt_to_checkout_all_existing_connections:<br/>it has every connection
  Note over T: holds the pinned connection's lock
  T->>T: @pinned_connection.lock.synchronize
  alt before #35;60262
    Note over P: holds @reaper_lock and the monitor
    rect rgb(255, 225, 225)
      P->>T: the block of disconnect: conn.disconnect! on the pinned<br/>connection, @lock.synchronize waits
      T->>P: synchronize waits
      Note over P,T: ✗ NoLockCycle
    end
  else since #35;60262
    Note over P: holds @reaper_lock and the monitor
    P->>P: the block of disconnect:<br/>next if conn.equal?(pinned_connection)
    Note over P: holds @reaper_lock
    Note over T: holds the pinned connection's lock<br/>and the monitor
    T->>T: synchronize: @pinned_connection.verify,<br/>returns the pinned connection
    Note over T: holds no lock
    Note over P: holds @reaper_lock and<br/>the pinned connection's lock
    P->>P: pinned_connection.lock.synchronize<br/>{ pinned_connection.disconnect! }
  end
```

### A group operation inside the pinned connection's lock deadlocks with a `disconnect` in another thread

`before_60263`:

1. A thread pins its connection. Another thread calls `disconnect`, takes the reaper lock, and has every connection.
2. The first thread takes the pinned connection's lock, as a transaction on it does around its block, and calls `clear_reloadable_connections` (or `disconnect`) from there. It waits for the reaper lock.
3. The `disconnect` leaves the monitor and calls `disconnect!` on the pinned connection, inside the connection's lock. It waited for that lock with the reaper lock.

Neither wait had a timeout. #60262 left this one and said so.

**Fix.** [#60263](https://github.com/rails/rails/pull/60263) disconnects the pinned connection after the reaper lock is released. The model checked that design before the fix was written: with it there is no cycle between the reaper lock and the pinned connection's lock (`pinned_tx_any`). `reaper_lock_test.rb` replays it.

`before_60263`:

```mermaid
sequenceDiagram
  autonumber
  participant P as pinning thread<br/>a transaction, clear_reloadable_connections
  participant G as disconnect thread<br/>ConnectionPool#35;disconnect
  P->>P: pin_connection!: @pinned_connection = connection
  Note over G: holds @reaper_lock, and the monitor in each step
  G->>G: with_exclusively_acquired_all_connections:<br/>it has every connection
  Note over P: holds the pinned connection's lock
  P->>P: within_new_transaction:<br/>@connection.lock.synchronize
  P->>G: clear_reloadable_connections:<br/>@reaper_lock.synchronize waits
  G->>G: the block of disconnect:<br/>next if conn.equal?(pinned_connection)
  alt before #35;60263
    Note over G: holds @reaper_lock
    rect rgb(255, 225, 225)
      G->>P: pinned_connection.lock.synchronize<br/>{ pinned_connection.disconnect! } waits
      Note over P,G: ✗ NoReaperLockCycle
    end
  else since #35;60263
    Note over G: holds no lock
    G->>P: disconnect_pinned_connection(pinned_connection):<br/>connection.lock.synchronize waits
    Note over P: holds the pinned connection's lock<br/>and @reaper_lock
    P->>P: clear_reloadable_connections runs,<br/>then the transaction ends
    Note over P: holds no lock
    Note over G: holds the pinned connection's lock
    G->>G: connection.disconnect!
  end
```

### `clear_reloadable_connections` and then unpin leave a connection in the queue that the pool does not have

`before_60258`: `clear_reloadable_connections` deleted the connections that require reloading from `@connections`, the pinned one included. Every SQLite connection requires reloading. When no checkout put it back before the unpin, `unpin_connection!` checked the connection in: it was in the queue and not in `@connections`, so a pool of one gave out two connections.

**Fix.** [#60258](https://github.com/rails/rails/pull/60258) keeps the pinned connection in `@connections`. `pinned_clear_orphan_test.rb` replays it.

`before_60258`, one thread and no race:

```mermaid
sequenceDiagram
  autonumber
  participant P as pinning thread<br/>clear_reloadable_connections, unpin_connection!
  participant Q as the pool<br/>@connections, @available
  P->>Q: pin_connection!: @pinned_connection = connection,<br/>which is in @connections
  Note over P: holds @reaper_lock and the monitor
  alt before #35;60258
    P->>Q: @connections.delete_if(&:requires_reloading?)<br/>deletes the pinned connection too
    Note over P: holds the pinned connection's lock<br/>and the monitor
    rect rgb(255, 225, 225)
      P->>Q: unpin_connection!: connection.steal!,<br/>checkin(connection): @available.add conn
      Note over P,Q: ✗ AvailIsIdle: in @available and not in @connections
    end
  else since #35;60258
    P->>Q: @connections.delete_if skips the connection<br/>that is the pinned_connection
    Note over P: holds the pinned connection's lock<br/>and the monitor
    P->>Q: unpin_connection!: connection.steal!,<br/>checkin(connection): @available.add conn
  end
```

### Under fiber isolation, a waiting `disconnect` is not served first

`before_60259`: `BiasableQueue` lets a group operation that waits for a connection go ahead of the threads already waiting. `BiasedConditionVariable#wait` found the preferred one with `Thread.current == @preferred_thread`, and `with_a_bias_for` is given `IsolatedExecutionState.context`, which is a `Fiber` under fiber isolation. They were never equal, so nobody was preferred.

**Fix.** [#60259](https://github.com/rails/rails/pull/60259) compares contexts. `fiber_isolation_test.rb` replays it.

`before_60259`, under fiber isolation, where a checkout waits before the `disconnect` does:

```mermaid
sequenceDiagram
  autonumber
  participant A as checkout fiber<br/>Queue#35;wait_poll
  participant G as disconnect fiber<br/>attempt_to_checkout_all_existing_connections
  participant B as another fiber<br/>ConnectionPool#35;checkin
  Note over A: holds no lock
  A->>A: @cond.wait(timeout - elapsed)
  Note over G: holds @reaper_lock and the monitor
  G->>G: @available.with_a_bias_for(IsolatedExecutionState.context):<br/>@preferred_thread is a Fiber, the old @cond is @other_cond
  alt before #35;60259
    Note over G: holds @reaper_lock
    G->>G: checkout_for_exclusive_access:<br/>Thread.current == @preferred_thread is false,<br/>@other_cond.wait(timeout)
    Note over B: holds conn.lock and the monitor
    rect rgb(255, 225, 225)
      B->>A: @available.add conn, @cond.signal:<br/>@num_waiting_on_real_cond is 0, @other_cond.signal
      Note over A,B: ✗ GroupSignalledFirst
    end
  else since #35;60259
    Note over G: holds @reaper_lock
    G->>G: checkout_for_exclusive_access:<br/>IsolatedExecutionState.context == @preferred_thread,<br/>@num_waiting_on_real_cond += 1, @real_cond.wait(timeout)
    Note over B: holds conn.lock and the monitor
    B->>G: @available.add conn, @cond.signal:<br/>@real_cond.signal
  end
```

### A checkout waits for its timeout after other threads' connects fail

`before_60268`: two threads are each establishing a connection, so a third finds the pool full (`@connections.size + @now_connecting`) and starts to wait. Both connects raise. Nothing was added to the pool and nothing signalled the third thread: it waited `checkout_timeout` on an empty pool and raised `ConnectionTimeoutError`.

It takes a database that refuses connections while the pool is filling up. Not seen in the wild.

**Fix.** [#60268](https://github.com/rails/rails/pull/60268) has a connect that fails wake the waiting threads when that leaves room, and a woken thread that finds room establish its own connection. The model checked that design before the fix was merged. `failed_connect_test.rb` replays it. The case it leaves is `faults_maintenance`, above.

`before_60268`, a pool of two:

```mermaid
sequenceDiagram
  autonumber
  participant B as two threads<br/>try_to_checkout_new_connection
  participant C as a third thread<br/>acquire_connection
  participant D as database
  Note over B: each holds the monitor
  B->>B: @now_connecting += 1, twice
  Note over B: holds no lock
  B->>D: new_connection, twice
  Note over C: holds the monitor
  C->>C: (@connections.size + @now_connecting) < @max_connections<br/>is false: @available.poll(checkout_timeout)
  Note over C: holds no lock
  C->>C: @cond.wait(timeout - elapsed)
  D-->>B: both raise
  Note over B: each holds the monitor
  alt before #35;60268
    B->>B: ensure: @now_connecting -= 1
    rect rgb(255, 225, 225)
      C->>C: still in @cond.wait, then ConnectionTimeoutError
      Note over B,C: ✗ NoStrandedWaiter: the pool is empty and has room
    end
  else since #35;60268
    B->>C: ensure: @now_connecting -= 1,<br/>can_establish_new_connection?: @available.wake_all
    Note over C: holds the monitor
    C->>C: wait_poll: return if block_given? && yield,<br/>then @now_connecting += 1
    Note over C: holds no lock
    C->>D: new_connection
  end
```

### A checkout across an unpin and a new pin deadlocked

[#58478](https://github.com/rails/rails/issues/58478) was reported by a user whose transactional system tests hung about once a day with an Action Cable worker in-process.

`checkout` read `@pinned_connection.lock`, took that lock, then the monitor, and read `@pinned_connection` again: when a connection was still pinned it verified it. Between the two reads, one test's teardown can unpin and the next test's setup pin a new connection, or the same one again. Each pin installs a lock of its own, so the thread held the old pin's lock and verified a connection whose lock it did not have.

`before_58490`:

1. A thread checks out a connection and pins it.
2. Another thread starts a checkout and reads the pinned connection's lock.
3. The pin ends. The next pin is on the same connection, by another thread, with a new lock.
4. A third checkout starts, in the trace by the thread that made the first pin. It takes the new pin's lock and is about to take the monitor.
5. The second thread takes the old pin's lock, which nobody holds now, then the monitor. A connection is pinned, and `verify` waits for the new pin's lock with the monitor. The thread of step 4 waits for the monitor.

Neither wait has a timeout. Pinning another connection gives the same deadlock: what matters is the lock, not the connection.

**Before #58490,** `before_58490`:

```mermaid
sequenceDiagram
  autonumber
  participant S as test threads<br/>pin_connection!, unpin_connection!
  participant A as checkout thread<br/>ConnectionPool#35;checkout
  participant B as another checkout thread<br/>ConnectionPool#35;checkout
  S->>S: pin_connection!(true): connection.lock_thread = context,<br/>the lock of the first pin
  A->>A: reads @pinned_connection.lock
  S->>S: unpin_connection!: @pinned_connection = nil,<br/>connection.lock_thread = nil, checkin(connection)
  S->>S: another thread checks it out, pin_connection!(true):<br/>connection.lock_thread = context, a new lock
  Note over B: holds the new pin's lock
  B->>B: @pinned_connection.lock.synchronize
  Note over A: holds the old pin's lock and the monitor
  A->>A: synchronize on the lock it read, then synchronize:<br/>if @pinned_connection is true
  rect rgb(255, 225, 225)
    A->>B: @pinned_connection.verify waits for the new pin's lock
    B->>A: synchronize waits for the monitor
    Note over A,B: ✗ NoLockCycle
  end
```

`verify` returns at once when the connection was verified since its checkout, was used within `verify_timeout`, or, since 4a9b399da5c, is in a transaction that already sent queries. Otherwise it calls `verify!`, which takes the lock to reconnect a connection that is not active, and on PostgreSQL its `active?` takes the lock as well. The report is on 8.1.3.1, where `checkout` called `verify!` every time.

**What the model needed.** It did not see this until #58478, for two reasons. It had one lock for every pin, so the second thread entered the lock of the new pin. And `Quiesce` let no thread be in a checkout of the pinned connection at an unpin. `Repin` gives each pin its own lock, and lets a thread be in `checkout`, before it holds the lock it read, at an unpin. The configurations of current main have it on.

**Fix.** [#58490](https://github.com/rails/rails/pull/58490) keeps the connection and the lock it read, and uses the connection only when both are still pinned once it has the two locks. Otherwise it releases them and reads `@pinned_connection` again (`RecheckPin`). The model checked that change before it was merged: `pinned`, `pinned_group`, `pinned_tx` and `pinned_tx_any` hold with it, and without it each violates `NoLockCycle`.

**Since #58490:**

```mermaid
sequenceDiagram
  autonumber
  participant S as test threads<br/>pin_connection!, unpin_connection!
  participant A as checkout thread<br/>ConnectionPool#35;checkout
  participant B as another checkout thread<br/>ConnectionPool#35;checkout
  S->>S: pin_connection!(true): connection.lock_thread = context,<br/>the lock of the first pin
  A->>A: connection = @pinned_connection,<br/>lock = connection.lock
  S->>S: unpin_connection!, then another thread's pin_connection!(true):<br/>a new lock
  Note over B: holds the new pin's lock
  B->>B: lock.synchronize
  Note over A: holds the old pin's lock and the monitor
  A->>A: lock.synchronize, synchronize:<br/>connection.lock.equal?(lock) is false
  Note over A: holds no lock
  A->>B: while (connection = @pinned_connection):<br/>lock.synchronize waits for the new pin's lock
  Note over B: holds the new pin's lock and the monitor
  B->>B: both are still the pinned ones:<br/>connection.verify, return connection
  Note over B: holds no lock
  Note over A: holds the new pin's lock and the monitor
  A->>A: connection.verify, return connection
```

The fix the issue suggests compares only the connection. It still deadlocks when the same connection is pinned again, which is the shortest trace TLC finds.

`repin_deadlock_test.rb` replays both cases on the real pool. It pauses the checkout once, right after it read the lock, and lets the other thread check out once the first one verifies. It fails on `5a046ace6cf`, the parent of #58490, after a two second timeout, with the backtraces of the report.

### A checkout behind maintenance that stalled raised, on a pool with room

`before_59172`, `before_59172_raises`, on `aad9b0aff4c7`: [#58990](https://github.com/rails/rails/issues/58990), which a user reported. A thread waits behind a maintenance that does not return, a `preconnect` to a server that does not answer, in a pool with room, and raises `ConnectionTimeoutError`.

```mermaid
sequenceDiagram
  autonumber
  participant A as checkout thread<br/>acquire_connection
  participant X as executor thread<br/>sequential_maintenance
  participant S as server
  Note over X: holds the monitor
  X->>X: checkout_for_maintenance: @maintaining += 1
  Note over X: holds no lock
  X->>S: conn.connect!, which the server<br/>does not answer
  Note over A: holds the monitor
  A->>A: @available.poll is nil
  A->>A: try_to_queue_for_background_connection:<br/>@maintaining > @available.num_waiting
  A->>A: @available.poll(checkout_timeout): @cond.wait
  rect rgb(255, 225, 225)
    A->>A: checkout_timeout later: wait_poll raises<br/>ConnectionTimeoutError, out of acquire_connection
    Note over A,X: the pool has room: try_to_checkout_new_connection<br/>is never reached
  end
```

**Fix.** [#59172](https://github.com/rails/rails/pull/59172), merged as `bf7957a6acc4`. It has three parts, each a constant of the model:

- **`SkipStalled`:** `@maintaining` maps each connection under maintenance to the time it started, and one that has run for `checkout_timeout` counts as stalled. `try_to_queue_for_background_connection`, `remove` and `flush` leave it out, the wait behind maintenance lasts until the newest maintenance it counted is stalled, and then the checkout goes on to `try_to_checkout_new_connection` instead of raising. `Stalls` lets maintenance run that long.
- **`OneDeadline`:** `acquire_connection` has one deadline. The wait behind maintenance ends at it when it comes first, and the last wait gets what is left.
- **`BiasFix = "signals"`:** a wait of `BiasedConditionVariable` on `@real_cond` that was not signalled counts itself out of `@num_waiting_on_real_cond`, in an `ensure`.

```mermaid
sequenceDiagram
  autonumber
  participant A as checkout thread<br/>acquire_connection
  participant X as executor thread<br/>sequential_maintenance
  participant S as server
  Note over X: holds the monitor
  X->>X: checkout_for_maintenance:<br/>@maintaining[conn] = clock_gettime
  Note over X: holds no lock
  X->>S: conn.connect!, which the server<br/>does not answer
  A->>A: return if @maintaining.empty?,<br/>read without the monitor
  Note over A: holds the monitor
  A->>A: acquire_connection: deadline = clock_gettime + checkout_timeout
  A->>A: now = clock_gettime
  A->>A: upcoming = upcoming_maintenance(checkout_timeout, now):<br/>the start times with now - started_at < checkout_timeout
  A->>A: return unless upcoming.size > @available.num_waiting
  A->>A: timeout = [upcoming.max + checkout_timeout, deadline].min - now,<br/>@available.poll(timeout) if timeout > 0: @cond.wait
  A->>A: the newest of upcoming is stalled now, or the deadline has passed:<br/>wait_poll raises, rescue ConnectionTimeoutError, nil
  Note over A: holds no lock
  A->>A: try_to_checkout_new_connection:<br/>the pool has room, @now_connecting += 1, new_connection
  Note over X: holds the monitor, whenever connect! returns
  X->>X: return_from_maintenance: @available.add_back(conn),<br/>ensure @maintaining.delete(conn)
```

The model has no clock. `stl` holds the maintenance that has run for `checkout_timeout`, which `MStall` adds to at any moment while the work is outside the monitor, and `return_from_maintenance` takes out. A thread that starts to wait behind maintenance keeps the set it counted (`snap`), and its wait runs out only once all of it is stalled or returned. A group operation passes what is left of its own timeout as the limit, so it has a set of its own (`gstl`). Once the last wait of a group operation has timed out, `timeout_time` has passed (`gdead`): it counts no maintenance as upcoming, and every wait it still makes returns at once. With `OneDeadline` the deadline of a checkout may pass at any moment of its wait behind maintenance. That of a group operation is `timeout_time` itself, which every maintenance it counted is stalled before.

What it changed and what it left:

- **The checkout of #58990 ends with a connection.** The wait runs out into `try_to_checkout_new_connection`, and no checkout raises while the pool has room for a connection it could establish (`NoTimeoutWithRoom`). The wait still lasts up to `checkout_timeout`: `NoWaiterBehindStalled` does not count a thread that waits behind maintenance, since that wait runs out by itself.
- **The pool keeps its size** (`Capacity`), also when the stalled maintenance returns: its connection never left `@connections`, so the checkout that went past it counted it.
- **A maintenance that counts as stalled and then returns** puts its connection in the queue and signals, as before. Whoever stopped counting it loses nothing: `remove` and `flush` made a connection for the waiting thread instead, within `max_connections`.
- **The whole checkout stays within `checkout_timeout`.** A checkout whose deadline is spent behind a first stall still goes on to `try_to_checkout_new_connection`, which takes no time when the pool has room. The last wait, with nothing left, evaluates its block before it looks at the time, and establishes a connection when there is room. Without the deadline, as the pull request was at first, a checkout on a full pool could wait behind maintenance at both calls of `try_to_queue_for_background_connection` and then in `try_to_checkout_new_connection`, three times `checkout_timeout`. That is read from the code: the model has no clock.
- **What it left** was the wait of `before_60610`, below, which #60610 ended.
- **`faults_maintenance` is unchanged by it:** with connects that raise, `NoStrandedWaiter` is still violated.

**A signal lost to the bias of a group operation,** which the pull request would have added without its third part. `before_59172_lost_signal` is the pull request without it, and `group_bias_test.rb` replays its trace: it fails on the first commit of the pull request alone and passes on the merge.

`BiasedConditionVariable#wait` counts the group operation's thread in `@num_waiting_on_real_cond`, and before #59172 only a signal counted it out. There a wait that timed out raised out of `with_a_bias_for`, which drops the condition, so the count did not matter any more. With `SkipStalled` the wait behind maintenance times out, is rescued, and the thread stays inside the bias and counted. It waits again and is counted twice. One signal wakes it, and the next goes to `@real_cond` too, where nobody waits.

```mermaid
sequenceDiagram
  autonumber
  participant G as disconnect thread<br/>ConnectionPool#35;disconnect
  participant A as checkout thread<br/>ConnectionPool#35;checkout
  participant Q as @available, @cond<br/>BiasedConditionVariable
  participant X as executor thread<br/>sequential_maintenance
  Note over X: holds no lock
  X->>X: maintenance of c2, which does not return yet
  Note over G: holds @reaper_lock, and the monitor<br/>except in a wait
  G->>Q: try_to_queue_for_background_connection: @cond.wait,<br/>@num_waiting_on_real_cond is 1
  G->>G: the maintenance counts as stalled: wait_poll raises,<br/>rescue ConnectionTimeoutError, nil
  G->>Q: acquire_connection goes on: reap, the queue is empty,<br/>@cond.wait again. @num_waiting_on_real_cond is 2
  Note over A: holds the monitor
  A->>Q: checkin(c1): @cond.signal, to @real_cond.<br/>@num_waiting_on_real_cond is 1
  G->>G: return remove if any?: it has c1
  Note over A: holds the monitor, except in a wait
  A->>Q: checkout: try_to_queue_for_background_connection,<br/>@other_cond.wait
  Note over X: holds the monitor
  rect rgb(255, 225, 225)
    X->>Q: return_from_maintenance: @available.add_back(c2),<br/>@cond.signal goes to @real_cond, where nobody waits
    G->>Q: @available.poll: one connection, one thread waiting, nil.<br/>@cond.wait again
    Note over G,A: ✗ NoLostSignal: c2 is in the queue,<br/>and both threads wait for a connection
  end
```

The checkout sleeps until the `disconnect` gives up, and in `group_bias_test.rb`, where the connection comes from the reap of the `disconnect` itself, for as long.

**What merged** (`BiasFix = "signals"`): `signal` counts in `@signals` each signal it sends to `@real_cond`, and an `ensure` around `@real_cond.wait` takes one of those, or else counts the thread out.

```mermaid
sequenceDiagram
  autonumber
  participant G as disconnect thread<br/>ConnectionPool#35;disconnect
  participant A as checkout thread<br/>ConnectionPool#35;checkout
  participant Q as @available, @cond<br/>BiasedConditionVariable
  participant X as executor thread<br/>sequential_maintenance
  Note over G: holds @reaper_lock, and the monitor<br/>except in a wait
  G->>Q: try_to_queue_for_background_connection: @cond.wait,<br/>@num_waiting_on_real_cond is 1
  G->>Q: the wait times out. ensure: @signals is 0,<br/>@num_waiting_on_real_cond -= 1, 0
  G->>G: wait_poll raises, rescue ConnectionTimeoutError, nil
  G->>Q: acquire_connection goes on: reap, the queue is empty,<br/>@cond.wait again. @num_waiting_on_real_cond is 1
  Note over A: holds the monitor
  A->>Q: checkin(c1): @cond.signal, to @real_cond:<br/>@num_waiting_on_real_cond is 0, @signals is 1
  G->>Q: the wait returns. ensure: @signals -= 1, 0
  G->>G: return remove if any?: it has c1
  Note over A: holds the monitor, except in a wait
  A->>Q: checkout: try_to_queue_for_background_connection,<br/>@other_cond.wait
  Note over X: holds the monitor
  X->>Q: return_from_maintenance: @available.add_back(c2),<br/>@cond.signal: @num_waiting_on_real_cond is 0, @other_cond.signal
  Note over A: holds the monitor
  A->>A: return remove if any?: it has c2
```

With it `stalled` and the others hold, and `BiasCounted` says why: at every moment `@num_waiting_on_real_cond + @signals` is the number of threads inside `wait` on `@real_cond`, one or none.

**Why `@signals` is there.** Without it the `ensure` would be `@num_waiting_on_real_cond -= 1 if @num_waiting_on_real_cond > 0`. With one thread at a time waiting on `@real_cond` that is the same: the model, which has one waiter there, held with it in exactly as many states, and has no configuration of it any more. Ruby can have two: under thread isolation the preferred context is the thread, and with a fiber scheduler two fibers of that thread, the `disconnect` and a checkout, may both wait on `@real_cond`. Then a signal leaves the count at 1 for the fiber that still waits, the simpler `ensure` of the one that was woken takes it to 0, and the next signal goes to `@other_cond`. `@signals` is what tells the two apart. Read from the code, and not run.

**Rails' own test** for the lost signal, `test_checkin_wakes_a_waiting_checkout_after_a_biased_wait_timed_out`, has no `disconnect`, no maintenance and no sleep: inside `with_a_bias_for` it lets a `poll(0.01)` time out, starts a checkout that waits on the full pool, and checks a connection in. That is the state the trace above goes through at its sixth step, a count left by a wait that timed out and a checkin while another thread waits. Without the fix the model reaches it, in 36 states, and with the fix it does not, in the 5,373,090 states of `stalled` (two properties written for this question, run once). The test passes 20 times of 20 on `bf7957a6acc4`, and fails 3 of 3 with the `lib` of its first parent. `group_bias_test.rb` goes the long way, through a stalled maintenance and the reap of the `disconnect`, and depends on sleeps: it passed 20 times of 20 on the merge on a machine under load, and nothing bounds the scheduling it needs.

### A `disconnect` whose wait returned early was counted twice, and a later signal went to nobody

`before_59172_spurious`, on `aad9b0aff4c7`. `ConditionVariable#wait` may return with no signal and before its timeout, and `Queue#wait_poll` allows for it: it looks at the queue and at the time, and waits again. `BiasedConditionVariable#wait` counted the thread of a group operation in `@num_waiting_on_real_cond` each time, and only a signal counted it out, so after one such return the count was 2 for one thread. The next signal woke it, and the one after went to `@real_cond` too, where nobody waited: a connection in the queue, a checkout waiting for it, and the `disconnect` unable to take it either, since a thread waits.

It ended when the `disconnect` did, with what it collected or with `ExclusiveConnectionTimeoutError`: its `ensure` adds every idle connection again. Or when the wait of the checkout timed out, since `wait_poll` looks at the queue before it looks at the time, and takes the connection. So the checkout got its connection, late. How often a wait returns early in CRuby without `Thread#wakeup` is not measured here. Not seen in the wild.

**Fix.** The `ensure` of #59172, which counts the thread out whenever its wait was not signalled, a timeout or an early return alike: `spurious` holds. `spurious_wakeup_bias_test.rb` replays it with `Thread#wakeup` as the wait that returns early: it fails on `aad9b0aff4c7` and passes on `bf7957a6acc4`.

```mermaid
sequenceDiagram
  autonumber
  participant G as disconnect thread<br/>ConnectionPool#35;disconnect
  participant A as checkout thread<br/>ConnectionPool#35;checkout
  participant Q as @available, @cond<br/>BiasedConditionVariable
  participant B as another thread<br/>checkin
  Note over A: holds the monitor, except in a wait
  A->>Q: try_to_checkout_new_connection(checkout_timeout):<br/>the pool is full, @other_cond.wait
  Note over G: holds @reaper_lock, and the monitor<br/>except in a wait
  G->>Q: checkout_for_exclusive_access: @cond.wait,<br/>@num_waiting_on_real_cond is 1
  G->>G: @real_cond.wait returns with no signal:<br/>any? is false, and the time is not up
  G->>Q: wait_poll: @cond.wait again,<br/>@num_waiting_on_real_cond is 2
  Note over B: holds the monitor
  B->>Q: checkin(c1): @cond.signal, to @real_cond.<br/>@num_waiting_on_real_cond is 1
  G->>G: return remove if any?: it has c1
  rect rgb(255, 225, 225)
    G->>Q: reap: the owner of c2 ended. checkin(c2):<br/>@cond.signal goes to @real_cond, where nobody waits
    G->>Q: @available.poll: one connection, one thread waiting, nil.<br/>@cond.wait again
    Note over G,A: ✗ NoLostSignal: c2 is in the queue,<br/>and both threads wait for a connection
  end
```

Without a wait that returned early, the code before #59172 left no thread waiting behind a lost signal: a wait that timed out raised out of `with_a_bias_for`.

One signal did go to nobody there, for a moment (`before_59172_signal_to_nobody`). The last wait of a `disconnect` timed out, still counted, and `with_a_bias_for` put the old condition back in a critical section of its own. A checkin between the two signalled `@real_cond`, where nobody waited, while a checkout waited on the other condition. The `disconnect` was on its way out by then, and the `ensure` of `with_new_connections_blocked` signalled for that connection again, so the checkout waited for no timeout. No Ruby test here shows it. Since #59172 the wait that timed out is counted out, and the signal reaches the checkout: every configuration of current main with maintenance holds `NoSignalToNobody`.

### A checkout waited for its timeout when `remove` made room during maintenance that stalled

`before_60610`, on `c7847f9b50dc`, with #59172 and before it. A thread finds the pool full and is about to wait, in `try_to_checkout_new_connection`. A connection is checked in and goes to maintenance before that thread waits, and the other one is removed, as `throw_away!` and `reap` do. `remove` counted the maintenance as about to serve the waiting thread, so it made no connection, and nothing woke that thread though the pool had room. When the maintenance never returned, a `preconnect` to a server that does not answer, the thread waited for its whole `checkout_timeout`, and established a connection only then.

```mermaid
sequenceDiagram
  autonumber
  participant A as checkout thread<br/>ConnectionPool#35;checkout
  participant B as another thread<br/>checkin, then remove
  participant X as executor thread<br/>sequential_maintenance
  participant S as server
  Note over A: holds the monitor
  A->>A: try_to_queue_for_background_connection:<br/>@maintaining is empty, nil
  A->>A: try_to_checkout_new_connection: the pool is full, nil
  Note over A: holds no lock
  Note over B: holds the monitor
  B->>B: checkin(c1): @available.add, @cond.signal<br/>to nobody
  Note over X: holds the monitor
  X->>X: checkout_for_maintenance(c1):<br/>@maintaining[c1] = now, conn.lease
  Note over X: holds no lock
  X->>S: conn.connect!, which the server<br/>does not answer
  Note over A: holds the monitor
  A->>A: try_to_checkout_new_connection(checkout_timeout):<br/>the pool is full, @available.poll(checkout_timeout)<br/>with a block: @cond.wait
  Note over B: holds the monitor
  B->>B: remove(c2): @connections.delete,<br/>upcoming_maintenance(@checkout_timeout, now).size is 1
  rect rgb(255, 225, 225)
    B->>B: needs_new_connection =<br/>@available.num_waiting > 1, false:<br/>no connection is made, nobody is woken
    Note over A,X: ✗ NoWaiterBehindStalled: the pool has room,<br/>and its only maintenance does not return
  end
  A->>A: checkout_timeout later: the block finds room,<br/>and the thread establishes a connection
```

In the trace of `before_60610` the thread that holds c2 dies and the reaper removes its connection. Before #59172, `before_59172` finds the wait of #58990 first, the thread that waits behind the maintenance itself.

**Fix.** [#60610](https://github.com/rails/rails/pull/60610), merged as `02cb5d9de786` (`WakeOnRemove`): `remove` wakes the waiting threads when it leaves them to maintenance. One that waits in `try_to_checkout_new_connection` finds room and establishes its own connection, as it does since #60268 after a connect that failed; one that waits behind maintenance goes back to wait, for what is left of its time. `flush` needs no such change: it takes idle connections, which no thread waits with.

```ruby
# ConnectionPool#remove
upcoming = upcoming_maintenance(@checkout_timeout, Process.clock_gettime(Process::CLOCK_MONOTONIC))
needs_new_connection = @available.num_waiting > upcoming.size
@available.wake_all if upcoming.any? && can_establish_new_connection?
```

```mermaid
sequenceDiagram
  autonumber
  participant A as checkout thread<br/>ConnectionPool#35;checkout
  participant B as another thread<br/>checkin, then remove
  participant X as executor thread<br/>sequential_maintenance
  Note over B: holds the monitor
  B->>B: checkin(c1)
  Note over X: holds the monitor
  X->>X: checkout_for_maintenance(c1):<br/>@maintaining[c1] = now
  Note over A: holds the monitor
  A->>A: try_to_checkout_new_connection(checkout_timeout):<br/>the pool is full, @cond.wait
  Note over B: holds the monitor
  B->>B: remove(c2): upcoming.size is 1,<br/>needs_new_connection is false
  B->>A: @available.wake_all if upcoming.any?<br/>&& can_establish_new_connection?
  Note over A: holds the monitor
  A->>A: wait_poll: any? is false, the block:<br/>can_establish_new_connection? is true
  A->>A: @now_connecting += 1, then new_connection<br/>outside the monitor
```

**The guard,** `can_establish_new_connection?`, is the one #60268 has: no wake while a group operation blocks new connections. Nobody could use the room then, and `wake_all` is a broadcast, which would clear the bias that hands the next connection to the group operation first. In the model no `wake_all` reaches a `BiasedConditionVariable` (`BiasCounted`: the bias is only there while new connections are blocked).

The guard costs nothing. A thread it leaves asleep is not stranded: the `ensure` of `with_new_connections_blocked` runs when the group operation ends, adds every idle connection with a signal for each, and makes a connection for each thread still waiting. `stalled`, `stalled_flush_zero` and `stalled_faults` hold `NoWaiterBehindStalled` and `NoStrandedWaiter` with `disconnect` and `clear_reloadable_connections` at any time, with the guard. With three clients the guard never decides anything: in the 5,373,090 states of `stalled` no `remove` that leaves a thread to maintenance runs while new connections are blocked (a property written for this question, run once). A group operation has `@reaper_lock`, which keeps the reaper out, and that leaves the `reap` of a checkout, which needs a thread to reap for, a thread to wait and a thread for the group operation besides its own. With four clients the model does reach it, in 27 states. `stalled` with four clients was not checked: it is too large for this machine.

`stalled_maintenance_test.rb` replays it: the checkout takes 1.0 s of its timeout of 1 s on `c7847f9b50dc`, and passes on `02cb5d9de786`. The check has teeth: with the wake and with `remove` counting every maintenance again, as before #59172, `stalled` violates `NoWaiterBehindStalled`.

## The stress test

`pool_invariants_stress_test.rb` checks the invariants on the real pool while six threads run the model's actions in a random order: `with_connection`, `lease_connection`, `checkout`, a thread that dies, `disconnect`, `clear_reloadable_connections`, `reap` and `flush(0)`. The pool has no reaper thread in this test, so the final state is at rest.

It passes on main, and fails with `LeaseRecorded` when the fix of 4992df6324f is taken out, the same invariant TLC reports for `before_4992df6`.

## Not modelled

- what the forced variants do to the threads they take connections from (only `MaintainingCounts` is checked with them);
- what tells the three kinds of maintenance apart: which idle connection each picks, and what it does to it;
- more than one executor thread, so more than one maintenance at a time: several that stall can fill the pool, which #59172 leaves to a connect timeout on `preconnect`;
- time: how long a wait lasts, the order in which two maintenances come to count as stalled, and a clock read that differs between two threads. A maintenance counts as stalled from some moment on, for every thread, until it returns;
- the read of `@maintaining.empty?` that `try_to_queue_for_background_connection` makes without the monitor: it is one step with the critical section that follows;
- maintenance, and so maintenance that stalls, under fiber isolation, with a pinned connection, and with `discard!`;
- an interrupt or a timeout raised inside `BiasedConditionVariable#wait` or its `ensure` (`Timeout.timeout`, `Thread#raise`, `Thread#kill`): the model has neither. `wait_poll` and the `ensure` of #59172 run under the monitor, and `MonitorMixin::ConditionVariable#wait` takes the monitor back before it returns or raises;
- `BiasedConditionVariable#broadcast`: `wake_all` is not called while a group operation blocks new connections, and `with_a_bias_for` is inside that. Since #60610 that holds for `remove` too, by its guard;
- a `@cond.wait` that returns early, but in `spurious` and `before_59172_spurious`: every other configuration has `Spurious` off;
- two fibers of one thread waiting on `@real_cond`, with a fiber scheduler under thread isolation: one thread at a time waits there;
- a `remove` by a thread other than the reaper or a checkout's `reap`, such as `throw_away!`, while a group operation blocks new connections;
- that a thread which was woken and goes back to wait keeps its first deadline: in the model the wait behind maintenance lasts until what it counted is stalled or returned, or with `OneDeadline` any time. So is the deadline of a group operation: once its last wait timed out it has no time left, and before that its waits behind maintenance last until what it counted is stalled;
- `checkout_and_verify` failing;
- statements that take the pinned connection's lock: only `checkout`, `unpin_connection!`, a transaction block and the group operations take it here;
- `connection.lock_thread = nil` in `unpin_connection!` as a step of its own: a group operation that checks in a connection whose unpin is under way may find either lock;
- which connection a group operation saw pinned: a pin of another connection before `disconnect_pinned_connection` is not told apart from the same pin;
- the `disconnect!` of a connection `reap` removed, since fdb3d8af9e9 (see [`interrupt`](../interrupt/README.md));
- a lock for each pin in the replays but `before_58490`;
- two checkouts waiting for the lock of the same pin that ended, which are not kept apart;
- the `reset!` that `reap` did on a pinned connection whose owner ended, before #60262;
- a pin without a lock (`lock_threads = false`): every pin has a real lock here;
- whether a group operation gets every connection before its timeout: it may time out at any moment;
- units of work on the pinned connection (see [`pinned_lease`](../pinned_lease/README.md));
- anything a discarded pool does besides finishing a connect;
- `discard!` after a fork, or while a thread holds a connection's lock;
- fibers that share a thread: a fiber is modelled as a thread whose owner stays alive. That every checkout ends was not checked under fiber isolation;
- more than one group operation queued on the reaper lock with a dead holder.
