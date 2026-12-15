# `active_record/pool`

Checkout, checkin, the reaper and the group operations of `ActiveRecord::ConnectionAdapters::ConnectionPool`, as of rails/rails `49ed62d584f`. "Current main" below means that commit.

Three client threads and the reaper thread share a pool of two connections, and one client may die holding its connection.

## Findings

Ten findings of this model are fixed, the first eight found when it described `5a40ffd1034`. The model also replays a deadlock a user reported, and three earlier fixes.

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

### Actions

| Model action | Ruby |
|---|---|
| `StartLease`, `Store` | `#lease_connection` and `#with_connection`: `connection_lease`, then `checkout_lease` |
| `Poll` | `Queue#poll` without a timeout (`no_wait_poll`), and `ConnectionLeasingQueue`, which leases what it returns |
| `TryNew`, `Connect` | `#try_to_checkout_new_connection`, its two critical sections around `new_connection` |
| `Poll` at `wait`, `Expire`, `Wake` | `Queue#wait_poll`: `@cond.wait`, the timeout, and what the thread does once it has the monitor again |
| `SignalOne` | `@cond.signal` in `Queue#add`, with `BiasableQueue` preferring the thread of a group operation |
| `Release`, `Checkin` | `#release_connection`, `#checkin` with `AbstractAdapter#expire` |
| `Die` | a thread that ends without returning its connection |
| `Reap`, `Reaping` | `#reap`: `steal!` under the monitor, then `reset!` and `checkin`, or `#remove`, for each connection |
| `MkReserve`, `MkConnect`, `MkCheckin` | `#bulk_make_new_connections`, called by `#remove` and `#with_new_connections_blocked` |
| `RStart`, `Flush`, `Prepopulate`, `RUnlock` | the reaper thread: `pool.reaper_lock { pool.reap; pool.flush; pool.prepopulate; ... }` |
| `WStart`, `MPick`, `MReturn` | `#sequential_maintenance` behind `#retire_old_connections`, `#keep_alive` and `#preconnect`: `#checkout_for_maintenance`, the work outside the monitor, `#return_from_maintenance`. An executor thread runs it (`Workers`), or the reaper thread itself (`SyncMaint`) |
| `Bg` | `#try_to_queue_for_background_connection` |
| `Pin`, `NestedPin`, `UnpinA`, `Unpinned` | `#pin_connection!` (which puts the connection back into `@connections` when it is not there) and `#unpin_connection!` with `@pinned_connections_depth`, and the `checkin` of the last unpin |
| `PinLock`, `PinEnter` | the loop of `#checkout` while a connection is pinned: `lock.synchronize` on the lock it read, then `synchronize`, the check that the connection and that lock are still the pinned ones, and `connection.verify`, which may take the pinned connection's lock. Before #58490, `@pinned_connection.verify` without that check |
| `GPinnedDisc` | `#disconnect_pinned_connection` at the end of `#disconnect` and `#clear_reloadable_connections`, outside the monitor and the reaper lock |
| `TxBegin`, `TxEnd`, `GCall` | a thread that holds the pinned connection's lock for a while, as `TransactionManager#within_new_transaction` does around its block, and calls a group operation from there |
| `GBlock`, `GResume` | only in the replayed bugs: a group operation that takes the pinned connection's lock while it has the monitor, as `#checkout_for_exclusive_access` and `conn.disconnect!` did |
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
| `plock`, `depth`, `discarded`, `pdisc` | who is inside `@pinned_connection.lock`, `@pinned_connections_depth`, `discarded?`, and the local `pinned_connection` a group operation still has to disconnect |
| `rlock` | with `Repin`, whether the lock a checkout read is that of the current pin, or of one that ended since |
| `bgw` | the threads that wait in `#try_to_queue_for_background_connection` |

### Properties

| Property | Meaning |
|---|---|
| `ExclusiveLease` | no connection is leased to two threads, except the pinned one, which is shared |
| `HolderOwns` | the connection a thread holds is in the pool and owned by it: the reaper and the group operations never take a connection in use. The pinned connection is exempt: its borrowers do not own it |
| `LeaseRecorded`, `NoLeak`, `IdleIsAvailable`, `AvailIsIdle`, `Capacity` | no lost connections: the pool knows what each thread holds, a thread that is done owns nothing, an unused connection can be checked out, and the pool never exceeds its maximum. The first two exempt the pinned connection |
| `CheckoutEnds` | a temporal property: every checkout ends, with a connection or with `ConnectionTimeoutError`. It assumes fairness (`FairSpec`): a thread that can take a step of its checkout takes it, and a thread that keeps going back to wait reaches its timeout |
| `NoStrandedWaiter` | a thread waits for its timeout only when the pool could not serve it: in every state where all other threads are at rest, a waiting thread sees a full pool with nothing available |
| `NoPoolError` | `lease`, `expire` and `steal!` never raise |
| `MaintainingCounts` | `@maintaining` is the number of connections under maintenance |
| `PinnedHeld` | the pinned connection is in use and never in the queue |
| `GroupWaits` | a `disconnect` or `clear_reloadable_connections` goes on only once it has every connection of the pool |
| `LockExcludes` | one thread at a time is inside the pinned connection's lock, the lock of the current pin |
| `NoLockCycle` | no thread waits for the pinned connection's lock while it has the pool's monitor. In the model whoever holds that lock needs the monitor next, so such a wait never ends |
| `NoReaperLockCycle` | no two threads wait for each other on the reaper lock and the pinned connection's lock |
| `GroupSignalledFirst` | a property of steps: a signal goes to a waiting group operation before any other waiting thread |
| `DeadReclaimed` | a temporal property: the connection of a thread that ended is taken back. It assumes the reaper thread keeps running (`ReaperSpec`) |
| `DiscardedIsEmpty` | `discard!` leaves the pool empty |
| `CheckoutReturnsLeased` | the connection a checkout returns is leased to the calling thread, or is the pinned one |
| `CollectedBounded` | a group operation never counts more connections than the pool can have. A safety check, not termination: once the count is past the pool's size it only grows, and the loop cannot end |

## Configurations

### Current main

| Configuration | Meaning | Result |
|---|---|---|
| `main` | current main, every invariant | holds, 93,100 states |
| `checkout_ends` | current main under `FairSpec`, `CheckoutEnds` only, without symmetry | holds |
| `faults` | with connects that raise and `flush(0)` at any time, every invariant and `GroupSignalledFirst` | holds, 153,919 states |
| `faults_checkout_ends` | with connects that raise, under `FairSpec`, `CheckoutEnds` only | holds |
| `wide` | four clients, two of which may die | holds, 1,134,148 states |
| `flush_zero` | with `flush(0)` at any time | holds, 118,323 states |
| `flush_zero_checkout_ends` | the same under `FairSpec`, `CheckoutEnds` only | holds |
| `maintenance` | one executor thread doing maintenance, `min_connections: 1` and `prepopulate` | holds, 1,638,363 states |
| `maintenance_sync` | the same with the reaper thread doing the maintenance, under the reaper lock | holds |
| `maintenance_flush_zero` | an executor thread doing maintenance and `flush(0)` at any time | holds |
| `maintenance_checkout_ends` | two clients and an executor thread under `FairSpec`, `CheckoutEnds` only | holds |
| `forced_maintenance` | `maintenance` with `disconnect!` and `clear_reloadable_connections!`, `MaintainingCounts` only | holds |
| `pinned` | a thread may pin its connection, and each pin has a lock of its own, under the assumptions below | holds, 466,321 states |
| `pinned_group` | `pinned` with group operations while a connection is pinned, under the assumptions below | holds for every invariant but `NoStrandedWaiter`, 591,537 states |
| `pinned_tx` | `pinned_group` where a thread may hold the pinned connection's lock, as inside a transaction on it, and call a group operation from there | holds for the same invariants, 700,713 states |
| `pinned_tx_any` | the same where any thread runs a group operation, `NoReaperLockCycle`, `NoLockCycle` and `LockExcludes` only | holds, 6,008,743 states |
| `fibers` | under fiber isolation, with `GroupSignalledFirst` | holds, 81,347 states |
| `group_signalled_first` | under thread isolation, with `GroupSignalledFirst` | holds |
| `dead_reclaimed` | two clients under `ReaperSpec`, `DeadReclaimed` only | holds |
| `discard` | with `discard!` at any time, `DiscardedIsEmpty` and `Capacity` | holds |

The pinned configurations hold only under assumptions:

- **`pinned`:** no other thread borrows the pinned connection at unpin, except a checkout that has not yet taken the lock it read; and no `disconnect` or `clear_reloadable_connections` runs while a connection is pinned.
- **`pinned_group`** keeps the first and adds two: only the thread that pinned runs a group operation, and nobody pins or unpins during one. The code provides none of the three.

Two things the model shows about group operations on a pinned pool, which no Ruby test here confirms:

- A group operation by a thread other than the one that pinned steals the pinned connection and keeps owning it, since `checkin` does nothing for the pinned connection.
- A pin or an unpin during a group operation changes what it has to collect under its feet. Without that assumption `pinned_group` violates `GroupWaits` in 11 states: a thread pins the connection it holds once a `disconnect` has started, the `disconnect` counts it as the pinned one, and the thread unpins it, taking it back, while the `disconnect` works.

### Open on current main

| Configuration | Meaning | Result |
|---|---|---|
| `pinned_unpin_in_flight` | `pinned` with an unpin while another thread borrows the connection | `HolderOwns` violated in 12 states: the trace of `pinned_lease/unpin_in_flight`, here with the queue |
| `fibers_abandoned` | `dead_reclaimed` under fiber isolation | `DeadReclaimed` violated |
| `discard_during_connect` | `discard`, `CheckoutReturnsLeased` only | violated in 6 states |
| `faults_maintenance` | connects that raise with an executor thread doing maintenance, `NoStrandedWaiter` only | violated in 26 states |

### Replays

| Configuration | The code before | Result |
|---|---|---|
| `before_4992df6` | 4992df6324f | `LeaseRecorded` violated in 11 states: a disconnect clears the lease registry during a checkout, and the connection is stored on a lease the pool no longer holds |
| `before_fb13445` | fb134455f47, with a `reset!` that raises | `NoLeak` violated in 10 states: the reaping thread is left owning the dead thread's connection |
| `before_9dbbff9` | 9dbbff98885: a nested pin installs a new lock | `LockExcludes` violated in 12 states: a thread is inside the old lock when another enters the new one |
| `before_60249` | #60249 | `NoStrandedWaiter` violated in 15 states |
| `before_60249_flush` | the second half of #60249, with `flush(0)` at any time | `NoStrandedWaiter` violated in 22 states |
| `before_60256` | #60256, with `disconnect!` during maintenance | `MaintainingCounts` violated in 17 states |
| `before_60257` | #60257, with group operations while a connection is pinned, under the assumptions of `pinned_group` | `GroupWaits` violated in 15 states |
| `before_60257_spins` | the same, `CollectedBounded` only | violated in 14 states |
| `before_60258` | #60258 | `AvailIsIdle` violated in 15 states |
| `before_60259` | #60259, under fiber isolation | `GroupSignalledFirst` violated in 18 states |
| `before_60262` | #60262 | `NoLockCycle` violated in 13 states |
| `before_60263` | #60263, where a thread may hold the pinned connection's lock and call a group operation from there | `NoReaperLockCycle` violated in 13 states |
| `before_60268` | #60268, with connects that raise, `NoStrandedWaiter` only | violated in 16 states |
| `before_58490` | #58490, `pinned` | `NoLockCycle` violated in 18 states |

The replays but `before_58490` have one lock for every pin (`Repin` off), as the model had when they were written, and keep the traces they had.

`before_60257` and `before_60257_spins` have the assumptions of `pinned_group` and the fix of #60258, so that #60257 alone decides them: with its fix both hold, 500,514 states. Without them both violate with the fix as well, through the orphan of #60258, a group operation by another thread keeping the pinned connection, or a pin and an unpin during the `disconnect`.

## Open findings

### An abandoned fiber keeps its connection

`fibers_abandoned`: `reap` takes back the connections whose owner is not `alive?`. A thread that ended is not. A fiber that was abandoned while suspended still is, so its connection is never reaped.

`fiber_isolation_test.rb` shows it next to the same scenario under thread isolation. It may be a known limit and not a bug. Not seen in the wild.

### A checkout that was connecting when the pool is discarded gets a connection nobody owns

`discard_during_connect`: `try_to_checkout_new_connection` finds the pool discarded in its second critical section, calls `conn.discard!`, does not lease the connection, and still returns it. `discard_during_connect_test.rb` reproduces it.

`discard!` is meant for the child of a fork, where no other thread survives, so it takes a `discard!` called by hand while another thread connects.

### A checkout waiting for a connection under maintenance is not woken by a failed connect

`faults_maintenance`: a thread that waits for a connection under maintenance (`try_to_queue_for_background_connection`) is not woken by a connect that fails, since that method waits while the pool has room by design. When the connection it waited for is removed and the one `remove` makes for it fails to establish, it waits for its timeout on an empty pool.

#60268 leaves this case and says so. No Ruby test here confirms it.

## Replays

### A checkout can wait for its timeout on a pool that has room

`before_60249`:

1. A thread checks out. Nothing is available, and `try_to_checkout_new_connection` returns nil because a `disconnect` (or `clear_reloadable_connections`) in another thread has new connections blocked.
2. The disconnect finishes. The ensure of `with_new_connections_blocked` counts the waiting threads to make connections for them, and counts none: the first thread has not reached `@available.poll(checkout_timeout)` yet.
3. The first thread starts to wait. The pool is empty and nothing will be checked in, so it raises `ConnectionTimeoutError`, "all pooled connections were in use", after `checkout_timeout`.

`before_60249_flush`: a checkin signals a waiting thread, and `flush` takes that connection before the thread has the monitor again. `#remove` makes a connection for a waiting thread when it takes one away, `#flush` did not.

**Fix.** [#60249](https://github.com/rails/rails/pull/60249) fixed both: `try_to_checkout_new_connection(checkout_timeout)` starts the wait in the critical section that finds it cannot connect, and `flush` calls `bulk_make_new_connections` for the waiting threads. `stranded_waiter_test.rb` replays both on the real pool.

Since #60268 the woken thread that finds room establishes its own connection, which closes the second case by itself: `before_60249_flush` has `WakeOnFailedConnect` off too.

### `disconnect!` during maintenance leaves `@maintaining` too high

`before_60256`:

1. Maintenance checks a connection out (`checkout_for_maintenance`, `@maintaining` is 1) and works on it outside the monitor: a keepalive ping, a connect.
2. `disconnect!` cannot get that connection within twice `checkout_timeout`, gives up waiting, steals it, checks it in and drops it.
3. The maintenance work returns. `return_from_maintenance` raises in `conn.expire`, one line before `@maintaining -= 1`.

`@maintaining` stayed at 1 for the life of the pool, and a checkout that found the queue empty waited for a connection that never came.

**Fix.** [#60256](https://github.com/rails/rails/pull/60256) counts `@maintaining` down in an `ensure`. `maintenance_leak_test.rb` replays it.

### With a pinned connection, `disconnect` does not wait for the other connections, and deadlocks with a checkout

`attempt_to_checkout_all_existing_connections` has every connection once `collected_conns.size == @connections.size`, and added what `checkout` returned to `collected_conns` without looking at it. With a pinned connection every `checkout` returns that one.

- **`before_60257`:** the pool has the pinned connection and one another thread uses. The second `checkout` returns the pinned connection again, the sizes are equal, and `disconnect` steals and disconnects the connection the other thread is using.
- **`before_60257_spins`:** another thread is establishing a connection, so the loop goes on, and counts past the number of connections. The sizes are never equal again, and the pinned `checkout` never waits, so there is no timeout: `disconnect` spins on the monitor.
- **`before_60262`:** `checkout` takes the pinned connection's lock, then the pool's monitor. `disconnect` called `disconnect!` on the pinned connection with the monitor held, so it took them in the other order. A `disconnect` and a checkout in another thread could each hold one and wait for the other.

**Fix.** [#60257](https://github.com/rails/rails/pull/60257) counts the pinned connection up front and takes the others from the queue. [#60262](https://github.com/rails/rails/pull/60262) disconnects the pinned connection outside the monitor and leaves it out of `reap`. `pinned_disconnect_test.rb` replays all three.

### A group operation inside the pinned connection's lock deadlocks with a `disconnect` in another thread

`before_60263`:

1. A thread pins its connection. Another thread calls `disconnect`, takes the reaper lock, and has every connection.
2. The first thread takes the pinned connection's lock, as a transaction on it does around its block, and calls `clear_reloadable_connections` (or `disconnect`) from there. It waits for the reaper lock.
3. The `disconnect` leaves the monitor and calls `disconnect!` on the pinned connection, inside the connection's lock. It waited for that lock with the reaper lock.

Neither wait had a timeout. #60262 left this one and said so.

**Fix.** [#60263](https://github.com/rails/rails/pull/60263) disconnects the pinned connection after the reaper lock is released. The model checked that design before the fix was written: with it there is no cycle between the reaper lock and the pinned connection's lock (`pinned_tx_any`). `reaper_lock_test.rb` replays it.

### `clear_reloadable_connections` and then unpin leave a connection in the queue that the pool does not have

`before_60258`: `clear_reloadable_connections` deleted the connections that require reloading from `@connections`, the pinned one included. Every SQLite connection requires reloading. When no checkout put it back before the unpin, `unpin_connection!` checked the connection in: it was in the queue and not in `@connections`, so a pool of one gave out two connections.

**Fix.** [#60258](https://github.com/rails/rails/pull/60258) keeps the pinned connection in `@connections`. `pinned_clear_orphan_test.rb` replays it.

### Under fiber isolation, a waiting `disconnect` is not served first

`before_60259`: `BiasableQueue` lets a group operation that waits for a connection go ahead of the threads already waiting. `BiasedConditionVariable#wait` found the preferred one with `Thread.current == @preferred_thread`, and `with_a_bias_for` is given `IsolatedExecutionState.context`, which is a `Fiber` under fiber isolation. They were never equal, so nobody was preferred.

**Fix.** [#60259](https://github.com/rails/rails/pull/60259) compares contexts. `fiber_isolation_test.rb` replays it.

### A checkout waits for its timeout after other threads' connects fail

`before_60268`: two threads are each establishing a connection, so a third finds the pool full (`@connections.size + @now_connecting`) and starts to wait. Both connects raise. Nothing was added to the pool and nothing signalled the third thread: it waited `checkout_timeout` on an empty pool and raised `ConnectionTimeoutError`.

It takes a database that refuses connections while the pool is filling up. Not seen in the wild.

**Fix.** [#60268](https://github.com/rails/rails/pull/60268) has a connect that fails wake the waiting threads when that leaves room, and a woken thread that finds room establish its own connection. The model checked that design before the fix was merged. `failed_connect_test.rb` replays it. The case it leaves is `faults_maintenance`, above.

### A checkout across an unpin and a new pin deadlocked

[#58478](https://github.com/rails/rails/issues/58478) was reported by a user whose transactional system tests hung about once a day with an Action Cable worker in-process.

`checkout` read `@pinned_connection.lock`, took that lock, then the monitor, and read `@pinned_connection` again: when a connection was still pinned it verified it. Between the two reads, one test's teardown can unpin and the next test's setup pin a new connection, or the same one again. Each pin installs a lock of its own, so the thread held the old pin's lock and verified a connection whose lock it did not have.

`before_58490`:

1. A thread checks out a connection and pins it.
2. Another thread starts a checkout and reads the pinned connection's lock.
3. The pin ends. The next pin is on the same connection, by another thread, with a new lock.
4. A third thread checks out. It takes the new pin's lock and is about to take the monitor.
5. The second thread takes the old pin's lock, which nobody holds now, then the monitor. A connection is pinned, and `verify` waits for the new pin's lock with the monitor. The third thread waits for the monitor.

Neither wait has a timeout. Pinning another connection gives the same deadlock: what matters is the lock, not the connection.

`verify` returns at once when the connection was verified since its checkout, was used within `verify_timeout`, or, since 4a9b399da5c, is in a transaction that already sent queries. Otherwise it calls `verify!`, which takes the lock to reconnect a connection that is not active, and on PostgreSQL its `active?` takes the lock as well. The report is on 8.1.3.1, where `checkout` called `verify!` every time.

**What the model needed.** It did not see this until #58478, for two reasons. It had one lock for every pin, so the second thread entered the lock of the new pin. And `Quiesce` let no thread be in a checkout of the pinned connection at an unpin. `Repin` gives each pin its own lock, and lets a thread be in `checkout`, before it holds the lock it read, at an unpin. The configurations of current main have it on.

**Fix.** [#58490](https://github.com/rails/rails/pull/58490) keeps the connection and the lock it read, and uses the connection only when both are still pinned once it has the two locks. Otherwise it releases them and reads `@pinned_connection` again (`RecheckPin`). The model checked that change before it was merged: `pinned`, `pinned_group`, `pinned_tx` and `pinned_tx_any` hold with it, and without it each violates `NoLockCycle`.

The fix the issue suggests compares only the connection. It still deadlocks when the same connection is pinned again, which is the shortest trace TLC finds.

`repin_deadlock_test.rb` replays both cases on the real pool. It pauses the checkout once, right after it read the lock, and lets the other thread check out once the first one verifies. It fails on `5a046ace6cf`, the parent of #58490, after a two second timeout, with the backtraces of the report.

## The stress test

`pool_invariants_stress_test.rb` checks the invariants on the real pool while six threads run the model's actions in a random order: `with_connection`, `lease_connection`, `checkout`, a thread that dies, `disconnect`, `clear_reloadable_connections`, `reap` and `flush(0)`. The pool has no reaper thread in this test, so the final state is at rest.

It passes on main, and fails with `LeaseRecorded` when the fix of 4992df6324f is taken out, the same invariant TLC reports for `before_4992df6`.

## Not modelled

- what the forced variants do to the threads they take connections from (only `MaintainingCounts` is checked with them);
- what tells the three kinds of maintenance apart: which idle connection each picks, and what it does to it;
- more than one executor thread;
- `checkout_and_verify` failing;
- statements that take the pinned connection's lock: only `checkout`, `unpin_connection!`, a transaction block and the group operations take it here;
- a lock for each pin in the replays but `before_58490`;
- two checkouts waiting for the lock of the same pin that ended, which are not kept apart;
- the `reset!` that `reap` did on a pinned connection whose owner ended, before #60262;
- units of work on the pinned connection (see [`pinned_lease`](../pinned_lease/README.md));
- anything a discarded pool does besides finishing a connect;
- `discard!` after a fork, or while a thread holds a connection's lock;
- fibers that share a thread: a fiber is modelled as a thread whose owner stays alive. That every checkout ends was not checked under fiber isolation;
- more than one group operation queued on the reaper lock with a dead holder.
