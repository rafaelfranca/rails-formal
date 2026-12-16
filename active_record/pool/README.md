# `active_record/pool`

Checkout, checkin, the reaper and the group operations of `ActiveRecord::ConnectionAdapters::ConnectionPool`, as of rails/rails `0d690b5060c6`. "Current main" below means that commit.

Three client threads and the reaper thread share a pool of two connections, and one client may die holding its connection.

## Findings

Thirteen findings of this model are fixed on main, and one in a pull request before it merged, the first eight found when it described `5a40ffd1034`. The model also replays a deadlock and a timeout that users reported, and three earlier fixes.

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
| An unpin during a `disconnect` in another thread: the two deadlock, the unpin raises, or the `disconnect` closes a connection in use. Without a lock on the pin (`lock_threads = false`), the last two | `before_60612`, `before_60612_deadlock`, `before_60612_raises`, `before_60612_disconnect`, and `before_60612_lockless`, `before_60612_raises_lockless`, `before_60612_disconnect_lockless` | [#60612](https://github.com/rails/rails/pull/60612) | `late_unpin_test.rb` |
| The check for concurrent use raises in a `checkout`, or in a group operation, that used no connection (in the pull request only) | `before_60621`, `before_60621_disconnect` | [#60621](https://github.com/rails/rails/pull/60621) | `owner_check_test.rb` |
| A disconnect clears the lease registry during a checkout | `before_4992df6` | [4992df6324f](https://github.com/rails/rails/commit/4992df6324f) | `pool_invariants_stress_test.rb` |
| A `reset!` that raises leaves the reaping thread owning the dead thread's connection | `before_fb13445` | [fb134455f47](https://github.com/rails/rails/commit/fb134455f47) | |
| A nested pin installs a new lock while a thread is inside the old one | `before_9dbbff9` | [9dbbff98885](https://github.com/rails/rails/commit/9dbbff98885) | |

Four are open:

| Finding | Configuration | Ruby test |
|---|---|---|
| An unpin while another thread borrows the pinned connection | `pinned_unpin_in_flight` | see [`pinned_lease`](../pinned_lease/README.md) |
| An abandoned fiber keeps its connection | `fibers_abandoned` | `fiber_isolation_test.rb` |
| A checkout that was connecting when the pool is discarded gets a connection nobody owns | `discard_during_connect` | `discard_during_connect_test.rb` |
| A checkout waiting for a connection under maintenance is not woken by a failed connect | `faults_maintenance` | none |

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
  Note over G: holds @reaper_lock and the monitor
  G->>G: with_new_connections_blocked:<br/>@threads_blocking_new_connections += 1
  G->>G: attempt_to_checkout_all_existing_connections: reap,<br/>@available.with_a_bias_for(context)
  G->>G: a connection is neither its own nor the pinned one:<br/>checkout_for_exclusive_access
  Note over G: holds @reaper_lock
  G->>G: @cond.wait gives the monitor up
  T->>G: checkin: @available.add conn, @cond.signal
  Note over G: holds @reaper_lock and the monitor,<br/>to the end of the block
  G->>G: conn.lease, and every connection is its own<br/>or the pinned one: return
  G->>D: the block: conn.disconnect! but for the pinned one
  G->>G: @connections = pinned_connection ? [pinned_connection] : [],<br/>@leases.clear, @available.clear
  Note over G: holds @reaper_lock, and the monitor<br/>in each step
  G->>G: ensure: @threads_blocking_new_connections -= 1,<br/>num_new_conns_required = num_waiting_in_queue
  G->>D: bulk_make_new_connections for the threads that wait:<br/>new_connection, checkin(new_conn)
  Note over G: holds the pinned connection's lock<br/>and the monitor
  G->>D: disconnect_pinned_connection(pinned_connection):<br/>disconnect! if it is still the pinned one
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

**A pinned connection.** Each pin installs a lock of its own, and a checkout uses the connection only when that connection and that lock are still the pinned ones once it has the lock and the monitor. `pin_connection!(false)`, which a test with `lock_threads = false` calls (`parallelize(with: :threads)` sets it), installs none: the connection keeps its `NullLock`, every `lock.synchronize` below takes nothing, and `connection.lock.equal?(lock)` always holds. `LockThreads` is that argument.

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
  Note over P: holds the pinned connection's lock<br/>and the monitor
  P->>P: unpin_connection!: @pinned_connections_depth -= 1,<br/>@pinned_connection = nil
  P->>P: connection.steal!, connection.lock_thread = nil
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
| `GPinnedDisc` | `#disconnect_pinned_connection` at the end of `#disconnect` and `#clear_reloadable_connections`, outside the monitor and the reaper lock, on the connection the block saw pinned. With `RecheckPinnedDisc` its check and its `disconnect!` are one step when the connection's lock or, with `UnpinAtomic`, the monitor keeps an unpin out, and two steps when the lock is a `NullLock` and nothing does |
| `UnpinLock` | `#unpin_connection!` inside the connection's lock, before it takes the monitor (since #60612) |
| `UnpinSteal` | before #60612 and without `LockThreads`: the `steal!` of `#unpin_connection!`, a step of its own after `@pinned_connection = nil`, since no lock keeps a group operation or a checkout from coming between the two |
| `UnpinNow` | the rest of `#unpin_connection!`, in one critical section (since #60612; before it, `UnpinA` and `Unpinned`) |
| `GMidBlock` | only with `GroupHoldsMonitor` and without `UnpinAtomic`, which is no code Rails had: an unpin outside the monitor while the block of a group operation runs |
| `TxBegin`, `TxEnd`, `GCall` | a thread that holds the pinned connection's lock for a while, as `TransactionManager#within_new_transaction` does around its block, and calls a group operation from there |
| `GBlock`, `GResume` | a group operation that takes the pinned connection's lock while it has the monitor. In the replayed bugs, as `#checkout_for_exclusive_access` and `conn.disconnect!` did. Before #60612, also the `checkin` of its block on a connection whose unpin is under way |
| `UseBegin`, `UseEnd` | since #60621 (`OwnerCheck`): a query of a thread that holds a connection, `@lock.synchronize` on its check, which marks the owner as inside until the query is over |
| `PinReadLock` | since #60621: `lock = connection.lock` in `#checkout`, an unlocked read after `connection = @pinned_connection` |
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
| `inside`, `seen` | since #60621, `@inside` of each connection's `ConcurrentUseCheck`, and the connection a checkout or a group operation read as pinned and whose lock it reads next |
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
| `CheckNeverRaises` | the check for concurrent use of #60621 never raises: no thread is about to call `synchronize` on the check of a connection that another live thread owns and is inside |
| `PinnedDisconnectIsPinned` | a group operation calls `disconnect!` on the connection it saw pinned only while it is still pinned |
| `MaintainingCounts` | `@maintaining` is the number of connections under maintenance |
| `PinnedHeld` | the pinned connection is in use and never in the queue |
| `GroupWaits` | a `disconnect` or `clear_reloadable_connections` goes on only once it has every connection of the pool |
| `LockExcludes` | one thread at a time is inside the pinned connection's lock, the lock of the current pin. It says nothing about a pin without a lock |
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
| `main` | current main, every invariant | holds, 107,929 states |
| `checkout_ends` | current main under `FairSpec`, `CheckoutEnds` only, without symmetry | holds |
| `faults` | with connects that raise and `flush(0)` at any time, every invariant and `GroupSignalledFirst` | holds, 169,055 states |
| `faults_checkout_ends` | with connects that raise, under `FairSpec`, `CheckoutEnds` only | holds |
| `wide` | four clients, two of which may die | holds |
| `flush_zero` | with `flush(0)` at any time | holds, 135,396 states |
| `flush_zero_checkout_ends` | the same under `FairSpec`, `CheckoutEnds` only | holds |
| `maintenance` | one executor thread doing maintenance, `min_connections: 1` and `prepopulate` | holds, 2,767,365 states |
| `maintenance_sync` | the same with the reaper thread doing the maintenance, under the reaper lock | holds |
| `maintenance_flush_zero` | an executor thread doing maintenance and `flush(0)` at any time | holds |
| `maintenance_checkout_ends` | two clients and an executor thread under `FairSpec`, `CheckoutEnds` only | holds |
| `forced_maintenance` | `maintenance` with `disconnect!` and `clear_reloadable_connections!`, `MaintainingCounts` only | holds |
| `pinned` | a thread may pin its connection, and each pin has a lock of its own, under the assumptions below | holds, 596,303 states |
| `pinned_group` | `pinned` with group operations while a connection is pinned, under the assumptions below | holds for every invariant but `NoStrandedWaiter`, 763,455 states |
| `pinned_tx` | `pinned_group` where a thread may hold the pinned connection's lock, as inside a transaction on it, and call a group operation from there | holds for the same invariants, 910,239 states |
| `pinned_tx_any` | the same where any thread runs a group operation, `NoReaperLockCycle`, `NoLockCycle` and `LockExcludes` only | holds |
| `pinned_lockless`, `pinned_group_lockless` | `pinned` and `pinned_group` where the pin has no lock (`pin_connection!(false)`) | hold, 585,581 and 730,413 states |
| `unpin_anytime` | `pinned_group` with a pin or an unpin at any time | holds, 1,367,105 states |
| `unpin_anytime_any` | the same where any thread runs the group operation | holds |
| `unpin_anytime_tx`, `unpin_anytime_tx_any` | `pinned_tx` and `pinned_tx_any` with a pin or an unpin at any time, the second with `PinnedDisconnectIsPinned` | hold |
| `unpin_anytime_lockless`, `unpin_anytime_any_lockless` | `unpin_anytime` and `unpin_anytime_any` where the pin has no lock | hold, 1,324,825 states for the first |
| `fibers` | under fiber isolation, with `GroupSignalledFirst` | holds, 94,866 states |
| `group_signalled_first` | under thread isolation, with `GroupSignalledFirst` | holds |
| `dead_reclaimed` | two clients under `ReaperSpec`, `DeadReclaimed` only | holds |
| `discard` | with `discard!` at any time, `DiscardedIsEmpty` and `Capacity` | holds |
| `stalled`, `stalled_flush_zero` | `maintenance` where the maintenance may stall, and the same with `flush(0)` at any time: every invariant of `maintenance`, `NoWaiterBehindStalled`, `BiasCounted` and `NoSignalToNobody`, and `NoTimeoutWithRoom` | hold, 5,387,131 and 5,766,101 states |
| `stalled_checkout_ends` | two clients and an executor thread under `FairSpec`, where a maintenance may never return: `CheckoutEnds` | holds, 691,364 states |
| `stalled_faults` | `stalled` with connects that raise: `NoWaiterBehindStalled`, `Capacity`, `NoLostSignal`, `BiasCounted`, `NoSignalToNobody` and `NoTimeoutWithRoom` | holds, 6,506,328 states |
| `spurious` | `main` where a `@cond.wait` may return early: every invariant of `main`, `BiasCounted` and `NoSignalToNobody` | holds, 113,682 states |

The pinned configurations hold only under assumptions:

- **`pinned`:** no other thread borrows the pinned connection at unpin, except a checkout that has not yet taken the lock it read, or without a lock one that has not yet taken the monitor; and no `disconnect` or `clear_reloadable_connections` runs while a connection is pinned.
- **`pinned_group`** keeps the first and adds two: only the thread that pinned runs a group operation, and nobody pins or unpins during one. The code provides none of the three.
- **`PinnedDisconnectIsPinned`** holds in `pinned_group` and `pinned_tx` because the thread that pinned is the one that disconnects. Since #60612 it does not depend on that: `unpin_anytime_tx_any` checks it with any thread disconnecting.

One thing the model shows about group operations on a pinned pool, which no Ruby test here confirms: a group operation by a thread other than the one that pinned steals the pinned connection and keeps owning it, since `checkin` does nothing for the pinned connection.

`unpin_anytime` and its variants drop the last assumption of `pinned_group`: a pin or an unpin at any time, also during a group operation. Before #60612 that was the finding `before_60612`.

### Open on current main

| Configuration | Meaning | Result |
|---|---|---|
| `pinned_unpin_in_flight` | `pinned` with an unpin while another thread borrows the connection | `HolderOwns` violated in 14 states: the trace of `pinned_lease/unpin_in_flight`, here with the queue |
| `fibers_abandoned` | `dead_reclaimed` under fiber isolation | `DeadReclaimed` violated |
| `discard_during_connect` | `discard`, `CheckoutReturnsLeased` only | violated in 6 states |
| `faults_maintenance` | connects that raise with an executor thread doing maintenance, `NoStrandedWaiter` only | violated in 26 states |
| `owner_check_unpin_in_flight` | `pinned_unpin_in_flight`, `CheckNeverRaises` only | violated in 18 states: the check of #60621 raises for it, as it should |
| `owner_check_forced` | `main` with `disconnect!` and `clear_reloadable_connections!`, `CheckNeverRaises` only | violated in 19 states, as it should be |

## Replays

| Configuration | The code before | Result |
|---|---|---|
| `before_4992df6` | 4992df6324f | `LeaseRecorded` violated in 11 states: a disconnect clears the lease registry during a checkout, and the connection is stored on a lease the pool no longer holds |
| `before_fb13445` | fb134455f47, with a `reset!` that raises | `NoLeak` violated in 10 states: the reaping thread is left owning the dead thread's connection |
| `before_9dbbff9` | 9dbbff98885: a nested pin installs a new lock | `LockExcludes` violated in 14 states: a thread is inside the old lock when another enters the new one |
| `before_60249` | #60249 | `NoStrandedWaiter` violated in 15 states |
| `before_60249_flush` | the second half of #60249, with `flush(0)` at any time | `NoStrandedWaiter` violated in 22 states |
| `before_60256` | #60256, with `disconnect!` during maintenance | `MaintainingCounts` violated in 20 states |
| `before_60257` | #60257, with group operations while a connection is pinned, under the assumptions of `pinned_group` | `GroupWaits` violated in 17 states |
| `before_60257_spins` | the same, `CollectedBounded` only | violated in 15 states |
| `before_60258` | #60258 | `AvailIsIdle` violated in 15 states |
| `before_60259` | #60259, under fiber isolation | `GroupSignalledFirst` violated in 19 states |
| `before_60262` | #60262 | `NoLockCycle` violated in 16 states |
| `before_60263` | #60263, where a thread may hold the pinned connection's lock and call a group operation from there | `NoReaperLockCycle` violated in 12 states |
| `before_60268` | #60268, with connects that raise, `NoStrandedWaiter` only | violated in 16 states |
| `before_58490` | #58490, `pinned` | `NoLockCycle` violated in 18 states |
| `before_59172`, `before_59172_raises` | #59172, with maintenance that stalls: `NoWaiterBehindStalled`, and `NoTimeoutWithRoom` | violated in 15 and 15 states |
| `before_59172_lost_signal` | #59172 without its change to `BiasedConditionVariable`, which is its first commit alone: `NoLostSignal` | violated in 31 states |
| `before_59172_spurious` | #59172, where a `@cond.wait` may return early: `NoLostSignal` | violated in 29 states |
| `before_59172_signal_to_nobody` | #59172: `NoSignalToNobody` | violated in 21 states |
| `before_60610` | #60610, with #59172 and maintenance that stalls: `NoWaiterBehindStalled` | violated in 35 states |
| `before_60612`, `before_60612_deadlock`, `before_60612_raises`, `before_60612_disconnect` | #60612, `pinned_group` with a pin or an unpin at any time: `GroupWaits`, `NoLockCycle`, `NoPoolError`, `PinnedDisconnectIsPinned` | violated in 13, 14, 15 and 18 states |
| `before_60612_lockless`, `before_60612_raises_lockless`, `before_60612_disconnect_lockless` | the same where the pin has no lock: `GroupWaits`, `NoPoolError`, `PinnedDisconnectIsPinned` | violated in 13, 15 and 17 states |
| `before_60621`, `before_60621_disconnect` | the first commit of #60621 alone, the check without what `checkout` and `disconnect_pinned_connection` do about it, with a pin or an unpin at any time: `CheckNeverRaises` | violated in 14 and 19 states |

The replays up to `before_60268` have one lock for every pin (`Repin` off), as the model had when they were written, and keep the traces they had.

`before_60257` and `before_60257_spins` have the assumptions of `pinned_group` and the fix of #60258, so that #60257 alone decides them: with its fix both hold, 652,285 states. Without them both violate with the fix as well, through the orphan of #60258, a group operation by another thread keeping the pinned connection, or a pin and an unpin during the `disconnect`.


### Checked once, not in `bin/check`

These have more than a million states, so they are not in `bin/check`. Each was checked with manyan on `0d690b5060c6`, through `bin/tlc` and under its cap. The tables above say what each checks.

| Configuration | Result |
|---|---|
| `checkout_ends` | holds, 1,157,125 states |
| `faults_checkout_ends` | holds, 1,404,283 states |
| `flush_zero_checkout_ends` | holds, 1,435,970 states |
| `forced_maintenance` | holds, 23,323,265 states |
| `maintenance` | holds, 2,767,365 states |
| `maintenance_flush_zero` | holds, 2,990,521 states |
| `pinned_tx_any` | holds, 8,118,273 states |
| `unpin_anytime_any`, `unpin_anytime_tx`, `unpin_anytime_tx_any` | hold, 6,676,063, 1,772,683 and 9,613,025 states |
| `unpin_anytime_any_lockless` | holds, 6,305,157 states |
| `stalled`, `stalled_flush_zero`, `stalled_faults` | hold, 5,387,131, 5,766,101 and 6,506,328 states |
| `wide` | holds, 1,313,842 states |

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

**Rails' own test** for the lost signal, `test_checkin_wakes_a_waiting_checkout_after_a_biased_wait_timed_out`, has no `disconnect`, no maintenance and no sleep: inside `with_a_bias_for` it lets a `poll(0.01)` time out, starts a checkout that waits on the full pool, and checks a connection in. That is the state the trace above goes through at its sixth step, a count left by a wait that timed out and a checkin while another thread waits. Without the fix the model reaches it, in 36 states, and with the fix it does not, in the 5,373,090 states `stalled` had then (two properties written for this question, run once). The test passes 20 times of 20 on `bf7957a6acc4`, and fails 3 of 3 with the `lib` of its first parent. `group_bias_test.rb` goes the long way, through a stalled maintenance and the reap of the `disconnect`, and depends on sleeps: it passed 20 times of 20 on the merge on a machine under load, and nothing bounds the scheduling it needs.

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

The guard costs nothing. A thread it leaves asleep is not stranded: the `ensure` of `with_new_connections_blocked` runs when the group operation ends, adds every idle connection with a signal for each, and makes a connection for each thread still waiting. `stalled`, `stalled_flush_zero` and `stalled_faults` hold `NoWaiterBehindStalled` and `NoStrandedWaiter` with `disconnect` and `clear_reloadable_connections` at any time, with the guard. With three clients the guard never decides anything: in the 5,373,090 states `stalled` had then no `remove` that leaves a thread to maintenance runs while new connections are blocked (a property written for this question, run once). A group operation has `@reaper_lock`, which keeps the reaper out, and that leaves the `reap` of a checkout, which needs a thread to reap for, a thread to wait and a thread for the group operation besides its own. With four clients the model does reach it, in 27 states. `stalled` with four clients was not checked: it is too large for this machine.

`stalled_maintenance_test.rb` replays it: the checkout takes 1.0 s of its timeout of 1 s on `c7847f9b50dc`, and passes on `02cb5d9de786`. The check has teeth: with the wake and with `remove` counting every maintenance again, as before #59172, `stalled` violates `NoWaiterBehindStalled`.

### An unpin during a `disconnect` in another thread deadlocked, raised, or had a connection closed in use

Found by this model on `fe38b17a171`, with a Ruby test for each outcome; not seen in the wild.

`unpin_connection!` wrote `@pinned_connection` inside the connection's lock, and outside both of the pool's. A group operation held `@reaper_lock` from its first look at the pool to the end of its block, and read `@pinned_connection` three times on the way: when it counted the connections it had, in the `checkin` of each connection in its block, and for the connection it disconnected last, after it released both locks. An unpin in another thread between two of those reads gave three outcomes.

All three start as `before_60612`: the `disconnect` counts a connection as the pinned one, so it does not wait for it, and the thread that pinned it takes it back before the block runs.

`before_60612_deadlock`: the block finds a connection in use that is not pinned any more, and checks it in. `checkin` takes the connection's lock, which is still the lock of the pin, with the monitor. `unpin_connection!` is inside that lock and needs the monitor for its own `checkin`.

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

Both threads waited for ever, and every other thread that needed the pool waited behind them for the monitor.

`before_60612_raises`: the unpin is one step further, past `connection.lock_thread = nil`, so the connection has no lock and the block does not wait. It checks the connection in, disconnects it and empties the pool. The `checkin` of `unpin_connection!` then finds a connection nobody has.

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

In a transactional test that was the teardown raising `ActiveRecord::ActiveRecordError`.

`before_60612_disconnect`: the `disconnect` is over but for the pinned connection, which it disconnects once it has released `@reaper_lock` (#60263). The connection is unpinned there: it is back in the queue with no lock, another thread checks it out, and `disconnect_pinned_connection` closes it under that thread.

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

The trace TLC reports ends with the connection in the queue, before any thread checks it out. The Ruby test goes one step on: the other thread runs a query.

`disconnect!`, `clear_reloadable_connections` and `clear_reloadable_connections!` went through the same three reads. It took a group operation in one thread while another thread unpinned: a transactional test whose teardown runs while a server thread, or a thread the test started, disconnects or reloads the pool. A loop of pins and unpins against a loop of `disconnect` did not hit it in four runs of ten seconds: the windows were a few lines of Ruby wide.

**A pin without a lock.** `pin_connection!(false)`, as a test with `lock_threads = false` calls it, leaves the connection its `NullLock`. The three outcomes were two then. Nobody waits for a `NullLock`, so the two threads did not deadlock: `before_60612_lockless` with `NoLockCycle`, `NoReaperLockCycle`, `LockExcludes`, `NoLeak` and `MaintainingCounts` held at 48,427,044 states, checked once before #59172 was in the model, and too large to check again. Where they would have, the `disconnect` went through: its `checkin` took nothing, the connection went back to the queue and was disconnected, and the `steal!` of `unpin_connection!` found a connection nobody had. `before_60612_raises_lockless`:

```mermaid
sequenceDiagram
  autonumber
  participant P as pinning thread<br/>pin_connection!, unpin_connection!
  participant G as disconnect thread<br/>ConnectionPool#35;disconnect
  Note over P: holds no lock
  P->>P: lease_connection, pin_connection!(false):<br/>@pinned_connection = connection, its lock stays a NullLock
  Note over G: holds @reaper_lock and the monitor
  G->>G: attempt_to_checkout_all_existing_connections:<br/>collected_conns = [the pinned connection], return
  Note over G: holds @reaper_lock
  Note over P: holds no lock
  P->>P: unpin_connection!: @pinned_connections_depth -= 1,<br/>@pinned_connection = nil
  Note over G: holds @reaper_lock and the monitor
  G->>G: the block: conn.steal!, checkin conn (conn.expire, @available.add conn),<br/>conn.disconnect!, @connections = [], @available.clear
  Note over P: holds no lock
  rect rgb(255, 225, 225)
    P->>P: connection.steal! raises<br/>"Cannot steal connection, it is not currently leased."
    Note over P,G: ✗ NoPoolError
  end
```

`before_60612_disconnect_lockless` is the third outcome, with one more way in: the unpin can also come inside `disconnect_pinned_connection`, since `lock.synchronize` on a `NullLock` keeps nobody out.

**Fix.** [#60612](https://github.com/rails/rails/pull/60612), merged as `9b773e6a5f6a`, the second of two designs checked here. `unpin_connection!` never waits for more than a critical section, and the pin cannot end between a group operation's last look at the pool and the end of its block.

- `UnpinAtomic`: `unpin_connection!` does what it does in one critical section of the monitor, inside the connection's lock, so `@pinned_connection` is written under the monitor. The order is the one its `checkin` already had.
- `GroupHoldsMonitor`: a group operation keeps no count. In each round it has every connection when each is its own or the pinned one, and it keeps the monitor from the round that finds so to the end of its block. In Ruby it has the monitor from `reap` on, and gives it up only in `@cond.wait`, while it waits for a connection. The model checks the weaker version: `reap`, each round and each checkin after a timeout are steps other threads may come between.
- `RecheckPinnedDisc`: `disconnect_pinned_connection` calls `disconnect!` only when the connection it was given is still the pinned one with the lock it took, as `checkout` does since #58490, and both the check and the `disconnect!` are inside the monitor: an unpin cannot come between the two, also when the pin has no lock.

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
  context           = ActiveSupport::IsolatedExecutionState.context

  @available.with_a_bias_for(context) do
    loop do
      synchronize do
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

Before, an unpin went ahead while a `disconnect` was between its count and its block, as in the first diagram above. After:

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

A `disconnect` that waits for a connection whose thread pins and unpins it still gets it:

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

And without a lock on the pin, where the unpin came between the check and the `disconnect!`:

```mermaid
sequenceDiagram
  autonumber
  participant P as pinning thread<br/>unpin_connection!
  participant G as disconnect thread<br/>ConnectionPool#35;disconnect
  participant D as database
  Note over G: holds no lock
  G->>G: disconnect_pinned_connection(pinned_connection):<br/>lock.synchronize on a NullLock takes nothing
  Note over G: holds the monitor
  G->>G: @pinned_connection.equal?(connection) and<br/>connection.lock.equal?(lock): both hold
  P->>G: unpin_connection!: synchronize waits for the monitor
  G->>D: connection.disconnect!
  Note over G: holds no lock
  Note over P: holds the monitor
  P->>P: @pinned_connections_depth -= 1, @pinned_connection = nil,<br/>connection.steal!, connection.lock_thread = nil,<br/>checkin(connection): conn.expire, @available.add conn
```

The fix is on in every configuration but `before_60612*`, `before_60257`, `before_60257_spins` and `before_60262`. `unpin_anytime` and its `_any`, `_tx` and `_tx_any` variants hold with a pin or an unpin at any time, and `unpin_anytime_lockless` and `unpin_anytime_any_lockless` with a pin that has no lock. Each change is needed. On `before_60612` with every invariant of `pinned_group`: without `GroupHoldsMonitor`, `GroupWaits` is violated in 14 states; without `UnpinAtomic`, `NoLockCycle` in 11; without `RecheckPinnedDisc`, `PinnedDisconnectIsPinned` in 16. Without a lock, and with the check and the `disconnect!` of `disconnect_pinned_connection` as two steps, `unpin_anytime_lockless` violates `PinnedDisconnectIsPinned`. These were run once and are not in `bin/check`. The one without `UnpinAtomic` is not an interleaving the model found: the block is one step with `GroupHoldsMonitor`, so the unpin that writes `@pinned_connection` in the middle of it is an action of its own (`GMidBlock`), written with the wait of `before_60612_deadlock` in it.

`before_60257`, `before_60257_spins` and `before_60262` keep the fix off: with no count there is nothing to count twice, and with the fix on `before_60257` and `before_60262` hold.

What the model needed for a pin without a lock: taking the connection's lock is no step, `steal!` in `unpin_connection!` is a step of its own before the fix (`UnpinSteal`), the check and the `disconnect!` of `disconnect_pinned_connection` are two steps unless the monitor joins them, and a checkout may be anywhere before its critical section when the connection is unpinned.

`late_unpin_test.rb` replays the five traces, two of them with `pin_connection!(false)`, by pausing the two threads where the trace has them: 5 runs and 28 assertions pass on `9b773e6a5f6a`, and all five tests fail on its first parent `dc0ab3c4fb87`, three runs each.

What the fix costs:

- `disconnect_pinned_connection` calls `disconnect!` on the pinned connection with the monitor, as the block does for every other connection. It takes the connection's lock first, so the order of #60262 is kept. `unpin_connection!` on a pin without a lock waits for the monitor meanwhile; with a lock it already waited, for the connection's lock.
- A group operation holds the monitor from `reap` to the end of its block, but for its waits. Before, another thread could get the monitor between two of its critical sections, and found new connections blocked.
- The count is gone, and with it what `CountPinnedOnce` (#60257) decided. `CollectedBounded` says nothing since.

The other design had `unpin_connection!` take `@reaper_lock` inside the connection's lock, with the same check in `disconnect_pinned_connection` outside the monitor. With a lock on every pin it held (`unpin_locked_any`, 4,839,154 states on `fe38b17a171`), at the cost of a `disconnect` that could time out waiting for a connection whose thread pins and unpins it. Without a lock on the pin it still closed a connection in use (`PinnedDisconnectIsPinned` violated in 17 states). Its configurations are not kept.

Rails 8.1 keeps the race. It lacks #60257, #60262 and #60263, and `unpin_connection!` in one critical section with the monitor held across a group operation still deadlocks there in `disconnect`, which takes the pinned connection's lock with the monitor (`NoLockCycle`, 11 states, on a configuration with those three fixes off that is not kept). A fix needs the whole chain from #60257 to #60612.

### The check for concurrent use raised in a checkout and in a group operation that used no connection

Found by this model in [#60621](https://github.com/rails/rails/pull/60621) before it merged, and fixed there: the bug never was on main.

#60621, merged as `0d690b5060c6`, gives a connection that is not pinned a `ConcurrentUseCheck` for a lock. Its `synchronize` raises `ActiveRecordError` when the caller is not the connection's owner while the owner is inside it and alive. `pin_connection!(true)` installs the lock of the pin as before, `pin_connection!(false)` a `NullLock`, and `unpin_connection!` puts the check back. The question was whether any path of the pool itself raises.

Two did, with the first commit alone (`654f756d5a9`). `checkout` and `disconnect_pinned_connection` read `connection.lock` of a connection they saw pinned, and synchronize on it later. When the connection is unpinned in between, the lock they read is the check, and when another thread has checked the connection out and is inside it, the check raises in a thread that never used the connection. Before the pull request the lock was a `NullLock`: `checkout` found the pin gone and went on, and `disconnect_pinned_connection` did nothing. `before_60621`:

```mermaid
sequenceDiagram
  autonumber
  participant R as thread R<br/>ConnectionPool#35;checkout
  participant P as pinning thread<br/>unpin_connection!
  participant U as thread U<br/>checkout, then a query
  Note over R: holds no lock
  R->>R: connection = @pinned_connection
  Note over P: holds the pinned connection's lock<br/>and the monitor
  P->>P: unpin_connection!: @pinned_connection = nil, connection.steal!,<br/>connection.lock_thread = nil (the check is back), checkin(connection)
  Note over U: holds the monitor
  U->>U: checkout: @available.poll, conn.lease
  Note over U: holds no lock
  U->>U: a query: conn.lock.synchronize, @inside = U
  rect rgb(255, 225, 225)
    R->>R: lock = connection.lock, lock.synchronize:<br/>owner is U, U is inside and alive: raise ActiveRecordError
    Note over R,U: ✗ CheckNeverRaises: R never used the connection
  end
```

`before_60621_disconnect`, where `clear_reloadable_connections` lets the error out and `disconnect` hands it to the error reporter:

```mermaid
sequenceDiagram
  autonumber
  participant G as thread G<br/>clear_reloadable_connections
  participant P as pinning thread<br/>unpin_connection!
  participant U as thread U<br/>checkout, then a query
  Note over G: holds @reaper_lock and the monitor
  G->>G: the block: pinned_connection = @pinned_connection
  Note over G: holds no lock
  Note over P: holds the pinned connection's lock<br/>and the monitor
  P->>P: unpin_connection!: @pinned_connection = nil,<br/>connection.lock_thread = nil, checkin(connection)
  U->>U: checkout, a query: conn.lock.synchronize, @inside = U
  rect rgb(255, 225, 225)
    G->>G: disconnect_pinned_connection: lock = connection.lock,<br/>lock.synchronize raises ActiveRecordError
    Note over G,U: ✗ CheckNeverRaises: before @pinned_connection.equal?(connection) is looked at
  end
```

The second commit has both skip a lock that is a check: `next if lock.is_a?(ConcurrentUseCheck)` in the loop of `checkout`, which reads `@pinned_connection` again, and `return` in `disconnect_pinned_connection`. A pinned connection never has the check, so the loop cannot spin: `pin_connection!` installs the lock before it sets `@pinned_connection`, and since #60612 `unpin_connection!` clears `@pinned_connection` before it puts the check back, both under the monitor.

```mermaid
sequenceDiagram
  autonumber
  participant R as thread R<br/>ConnectionPool#35;checkout
  participant P as pinning thread<br/>unpin_connection!
  participant U as thread U<br/>checkout, then a query
  Note over R: holds no lock
  R->>R: connection = @pinned_connection
  Note over P: holds the pinned connection's lock<br/>and the monitor
  P->>P: unpin_connection!: @pinned_connection = nil,<br/>connection.lock_thread = nil, checkin(connection)
  U->>U: checkout, a query: conn.lock.synchronize, @inside = U
  R->>R: lock = connection.lock: a ConcurrentUseCheck, next
  R->>R: @pinned_connection is nil:<br/>checkout_and_verify(acquire_connection)
```

**Fix.** That second commit (`CheckoutSkipsCheck`, `DisconnectSkipsCheck`), on with the check (`OwnerCheck`) in every configuration but `before_60621*`. `CheckNeverRaises` is an invariant of every configuration of current main that has all of them: `main`, `faults`, `flush_zero`, `maintenance`, `pinned` and `unpin_anytime` with their variants, `fibers`, `spurious`, `stalled`. The property covers a query, every `checkin` (a client's, that of `bulk_make_new_connections`, of `reap`, and of a group operation that timed out), `reset!` in `reap`, the work of maintenance, and the two paths above.

The check raises where it should. `owner_check_unpin_in_flight`: a thread that borrowed the pinned connection still has it after the unpin, and uses it while the next owner is inside. That is the open finding `pinned_unpin_in_flight`, which the check now reports as an error. `owner_check_forced`: `clear_reloadable_connections!` took a connection from a thread that still uses it, and the next owner is inside.

`owner_check_test.rb` has the two traces above on the real pool. It asserts the second commit: 2 runs and 13 assertions pass on `0d690b5060c6`, and both tests fail on the first commit alone, `654f756d5a9`, three runs each. They pass on the first parent of the merge too, `bdc5ca54357d`, where there is no check to raise.

Left out: the check where fibers share a thread (in `fibers` a fiber is a thread), the Ractor proxy pool, `discard!` with the check, and the interrupt masking inside `synchronize`. `flush`, `remove` and the block of a group operation each lease or steal a connection and work on it in one step of the model: there the caller owns the connection, by reading, and no interleaving was checked.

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
- which connection a group operation saw pinned: a pin of another connection before `disconnect_pinned_connection` is not told apart from the same pin, nor, without a lock on the pin, between its check and its `disconnect!`, or by a checkout between its read of `@pinned_connection` and its critical section;
- the `disconnect!` of a connection `reap` removed, since fdb3d8af9e9 (see [`interrupt`](../interrupt/README.md));
- a lock for each pin in the replays but `before_58490`;
- two checkouts waiting for the lock of the same pin that ended, which are not kept apart;
- the `reset!` that `reap` did on a pinned connection whose owner ended, before #60262;
- a pin without a lock together with a transaction block that calls a group operation (`TxLocks`): there is no lock for it to hold, so the `_tx` configurations have no `_lockless` twin;
- a nested pin that asks for a lock on a connection pinned without one, or the reverse;
- a `pin_connection!` in another thread in the middle of an `unpin_connection!`, between its `@pinned_connection = nil` and its `if @pinned_connection.nil?`: `pin_connection!` takes no lock, since #60612 too, and the unpin then skips its `checkin`. Here the two lines are one step. Two threads that pin or unpin at once, as tests run by `parallelize(with: :threads)` on one pool do, are not modelled either: one thread pins and unpins;
- without a lock on the pin, an unpin's `steal!` between the `steal!` and the `checkin` of a group operation's block, which are one step: that `checkin` then raised, in `clear_reloadable_connections` out of the block. Since #60612 the unpin is kept out of the block;
- before #60612 and without a lock on the pin, `reap` removing (not checking in) a connection whose unpin is under way: the model clears its owner, so the unpin's `steal!` raises there, where Ruby would steal a connection the pool no longer has;
- whether a group operation gets every connection before its timeout: it may time out at any moment;
- units of work on the pinned connection (see [`pinned_lease`](../pinned_lease/README.md));
- anything a discarded pool does besides finishing a connect;
- `discard!` after a fork, or while a thread holds a connection's lock;
- fibers that share a thread: a fiber is modelled as a thread whose owner stays alive. That every checkout ends was not checked under fiber isolation;
- more than one group operation queued on the reaper lock with a dead holder.
