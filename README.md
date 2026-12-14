# rails-formal

Formal models of concurrent designs in [Ruby on Rails](https://github.com/rails/rails), checked with the [TLA+](https://lamport.azurewebsites.net/tla/tla.html) model checker TLC.

This is an experiment. A model describes a design, not the Ruby code: a passing model says nothing about Rails unless the model matches the code, so every model here lists the Ruby methods its actions stand for, and findings are confirmed with a Ruby test before they count.

## Running

`tlc` is expected to be on `PATH`. With Nix:

```sh
nix shell nixpkgs#tlaplus -c bin/check
```

To use another TLC-compatible command or provide a path to your custom `tlc` build, set `TLC_BIN`. For example, to use [manyan](https://github.com/soasme/manyan):

```sh
TLC_BIN=manyan bin/check
```

`bin/check` runs every configuration and compares the outcome (pass, or the property that is violated) with the expected one. It takes about twenty-two minutes on 12 cores, most of them the temporal properties of the `*_checkout_ends` configurations. `bin/trace <dir> <module> <config>` prints the trace of one configuration, each state as its difference from the one before.

With manyan, `bin/check` takes about three and a half minutes. TLC stays the reference: confirm a finding with it before it counts.

## Running the Ruby tests

The Ruby tests next to each model run against the real Rails code, at the commit the model is pinned to, or at the parent of a fix to see its replay fail. Each test's header says how to run it in a rails/rails checkout with Rails' bundle: copy it into the framework's test directory and use `bin/test`.

They also run in place, from this repository, with Ruby 3.4 and a few gems instead of Rails' bundle. Stand-ins for Rails' test helpers do what Rails' own setup does that these tests rely on, and nothing more:

- `active_record/cases/helper.rb` stands in for `activerecord/test/cases/helper.rb`: a SQLite database in a temporary directory, the global async executor on the pools as `ARTest.connect` sets it, `Thread.abort_on_exception`, and `ActiveRecord::TestCase` with transactional tests.
- `active_support/parallelization/abstract_unit.rb` stands in for `activesupport/test/abstract_unit.rb`, which the tests there `require_relative`.
- The Action Cable tests use Rails' own `actioncable/test/test_helper.rb`, which needs no bundle.

Install the gems once:

```sh
gem install minitest minitest-mock sqlite3 i18n tzinfo concurrent-ruby connection_pool base64 drb bigdecimal \
  json psych logger securerandom uri ractor-dispatch timeout nio4r websocket-driver zeitwerk puma rack \
  redis redis-client rake
```

Then, with rails/rails checked out at the commit to test in `$RAILS`, run a test from its framework's directory there, with these directories on the load path:

```sh
RF=$PWD # this repository
cd $RAILS/activerecord && ruby -I $RF/active_record -I lib -I ../activemodel/lib -I ../activesupport/lib -I ../railties/lib $RF/active_record/pool/stranded_waiter_test.rb
cd $RAILS/activesupport && ruby -I lib -I ../railties/lib $RF/active_support/parallelization/early_stop_test.rb
cd $RAILS/actioncable && ruby -I test -I lib -I ../actionpack/lib -I ../activemodel/lib -I ../activesupport/lib -I ../railties/lib $RF/action_cable/pubsub/listener_races_test.rb
```

`railties/lib` holds the Minitest plugin that `active_support/testing/autorun` loads. A test that reads `REDIS_URL`, such as `listener_redis_test.rb`, needs a Redis server that nothing else uses, for example `REDIS_URL=redis://127.0.0.1:6379/1`. A test that reads `PGDATABASE`, `postgresql_shutdown_test.rb` or those of `active_record/interrupt`, needs a PostgreSQL server, the `pg` gem and `-I ../activerecord/lib`: it connects to that database with libpq's environment (`PGHOST`, `PGUSER`), for example `PGDATABASE=activerecord_unittest`. `live_system_test.rb` and `streaming_across_teardown_test.rb` of `active_record/pinned_lease` need a Rails application, Capybara and a browser, and Rails' test models: run them as their headers say.

## Models

### `active_record/pinned_lease`

The lease and pin protocol of `ActiveRecord::ConnectionAdapters::ConnectionPool` as transactional system tests use it: a test thread pins one connection, and server threads borrow it for the length of a request.

| Model action | Ruby |
|---|---|
| `Pin`, `Unpin` | `ConnectionPool#pin_connection!`, `#unpin_connection!` (with `AbstractAdapter#steal!` and `#checkin`) |
| `BeginTx`, `EndTx` | a joinable transaction opened by the test on the pinned connection |
| `Start`, `Complete` | `ConnectionPool::ExecutorHooks.run` and `.complete` around a unit of work |
| `Lease` | `ConnectionPool#lease_connection` and `#checkout` |
| `owner` | `AbstractAdapter#owner`, set by `#lease`, cleared by `#expire` |
| `err` | `Cannot expire connection, it is not currently leased` |

Invariant `LeaseOwned`: a thread never holds a lease on a connection that is neither its own nor the pinned one.

| Configuration | Meaning | Result |
|---|---|---|
| `before_60182` | the code before [rails/rails#60182](https://github.com/rails/rails/pull/60182) | violated in 8 states, the scenario that pull request describes |
| `after_60182` | with that fix, and no unit of work in flight at unpin | holds |
| `unpin_in_flight` | with that fix, unpin allowed while a unit of work is in flight | violated in 5 states |

`unpin_in_flight_test.rb` reproduces the last trace on the real pool (rails/rails `442cd549ef8`): the borrowing thread keeps its lease after the unpin, another thread checks the same connection out, and the unit of work ends with `Cannot expire connection, it is not currently leased`.

`streaming_across_teardown_test.rb` reaches it through a real request. Capybara counts a request as pending only until the app returns its response, so `Capybara.reset_sessions!` does not wait for a body that is still streaming, while `ActionDispatch::Executor` completes only when the body is closed. A body that touches the database after the test ended then either writes on the unpinned connection, outside any transaction, so the row stays in the database and the unit of work ends with `Cannot expire connection`, or writes into the next test's transaction.

`live_system_test.rb` shows the same window with code applications write: an `ActionController::Live` action, fetched by a page in headless Firefox, in an `ActionDispatch::SystemTestCase`. The stream writes a record one second after the test that opened the page has passed. The next test sees that record in its own transaction. When no test follows, the record is committed and stays in the database. In that run the stream thread checked out its own connection after the unpin, so it shows the leak without the lease violation. Observed on SQLite only.

Not modelled yet: nested pins, non-joinable transactions, sticky versus non-sticky leases, the per-connection lock. The checkout queue, the pool size and the reaper are in `active_record/pool`, which pins one connection without the units of work.

### `active_record/pool`

Checkout, checkin, the reaper and the group operations of `ConnectionPool`, as of rails/rails `49ed62d584f`. "Current main" below means that commit. It has the fixes for ten findings of this model, the first eight found when it described `5a40ffd1034`: [#60249](https://github.com/rails/rails/pull/60249), [#60256](https://github.com/rails/rails/pull/60256), [#60257](https://github.com/rails/rails/pull/60257), [#60258](https://github.com/rails/rails/pull/60258), [#60259](https://github.com/rails/rails/pull/60259), [#60262](https://github.com/rails/rails/pull/60262), [#60263](https://github.com/rails/rails/pull/60263) and [#60268](https://github.com/rails/rails/pull/60268), and the fix of a deadlock a user reported, [#58490](https://github.com/rails/rails/pull/58490). Each fix is a constant of the model: `TRUE` is the code as it is, and `FALSE` in a `before_*` configuration replays the bug.

One step of the model is one critical section of the pool's monitor (`synchronize`); other threads run between two steps, as they can in Ruby between two critical sections. Three client threads and the reaper thread share a pool of two connections, and one client may die holding its connection.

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
| `owner`, `lease`, `stale` | `AbstractAdapter#owner`, `Lease#connection`, `Lease#terminated?` |
| `nowConnecting`, `blocking`, `reaperLock` | `@now_connecting`, `@threads_blocking_new_connections`, `@reaper_lock` |
| `maintaining`, `pinned`, `collected` | `@maintaining`, `@pinned_connection`, `collected_conns.size` |
| `plock`, `depth`, `discarded`, `pdisc` | who is inside `@pinned_connection.lock`, `@pinned_connections_depth`, `discarded?`, and the local `pinned_connection` a group operation still has to disconnect |
| `rlock` | with `Repin`, whether the lock a checkout read is that of the current pin, or of one that ended since |
| `bgw` | the threads that wait in `#try_to_queue_for_background_connection` |

| Invariant | Meaning |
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
| `CollectedBounded` | it never counts more connections than the pool can have. A safety check, not termination: once the count is past the pool's size it only grows, and the loop cannot end |

#### Current main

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
| `pinned` | a thread may pin its connection, and each pin has a lock of its own. Two assumptions: no other thread borrows it at unpin, except a checkout that has not yet taken the lock it read, and no `disconnect` or `clear_reloadable_connections` runs while it is pinned | holds, 466,321 states |
| `pinned_group` | `pinned` with group operations while a connection is pinned. It keeps the first assumption and adds two: only the thread that pinned runs a group operation, and nobody pins or unpins during one. The code provides none of the three | holds for every invariant but `NoStrandedWaiter`, 591,537 states |
| `pinned_tx` | `pinned_group` where a thread may hold the pinned connection's lock, as inside a transaction on it, and call a group operation from there | holds for the same invariants, 700,713 states |
| `pinned_tx_any` | the same where any thread runs a group operation, `NoReaperLockCycle`, `NoLockCycle` and `LockExcludes` only | holds, 6,008,743 states |
| `fibers` | under fiber isolation, with `GroupSignalledFirst` | holds, 81,347 states |
| `group_signalled_first` | under thread isolation, with `GroupSignalledFirst` | holds |
| `dead_reclaimed` | two clients under `ReaperSpec`, `DeadReclaimed` only | holds |
| `discard` | with `discard!` at any time, `DiscardedIsEmpty` and `Capacity` | holds |

#### Open on current main

| Configuration | Meaning | Result |
|---|---|---|
| `pinned_unpin_in_flight` | `pinned` with an unpin while another thread borrows the connection | `HolderOwns` violated in 12 states: the trace of `pinned_lease/unpin_in_flight`, here with the queue |
| `fibers_abandoned` | `dead_reclaimed` under fiber isolation | violated, see below |
| `discard_during_connect` | `discard`, `CheckoutReturnsLeased` only | violated in 6 states, see below |
| `faults_maintenance` | connects that raise with an executor thread doing maintenance, `NoStrandedWaiter` only | violated in 26 states, see below |

#### Fixed bugs, replayed

| Configuration | The code before | Result |
|---|---|---|
| `before_4992df6` | [4992df6324f](https://github.com/rails/rails/commit/4992df6324f) | `LeaseRecorded` violated in 11 states: a disconnect clears the lease registry during a checkout, and the connection is stored on a lease the pool no longer holds |
| `before_fb13445` | [fb134455f47](https://github.com/rails/rails/commit/fb134455f47), with a `reset!` that raises | `NoLeak` violated in 10 states: the reaping thread is left owning the dead thread's connection |
| `before_9dbbff9` | [9dbbff98885](https://github.com/rails/rails/commit/9dbbff98885): a nested pin installs a new lock | `LockExcludes` violated in 12 states: a thread is inside the old lock when another enters the new one |
| `before_60249` | [#60249](https://github.com/rails/rails/pull/60249) | `NoStrandedWaiter` violated in 15 states |
| `before_60249_flush` | the second half of #60249, with `flush(0)` at any time | `NoStrandedWaiter` violated in 22 states |
| `before_60256` | [#60256](https://github.com/rails/rails/pull/60256), with `disconnect!` during maintenance | `MaintainingCounts` violated in 17 states |
| `before_60257` | [#60257](https://github.com/rails/rails/pull/60257), with group operations while a connection is pinned | `GroupWaits` violated in 12 states |
| `before_60257_spins` | the same, `CollectedBounded` only | violated in 14 states |
| `before_60258` | [#60258](https://github.com/rails/rails/pull/60258) | `AvailIsIdle` violated in 15 states |
| `before_60259` | [#60259](https://github.com/rails/rails/pull/60259), under fiber isolation | `GroupSignalledFirst` violated in 18 states |
| `before_60262` | [#60262](https://github.com/rails/rails/pull/60262) | `NoLockCycle` violated in 13 states |
| `before_60263` | [#60263](https://github.com/rails/rails/pull/60263), where a thread may hold the pinned connection's lock and call a group operation from there | `NoReaperLockCycle` violated in 13 states |
| `before_60268` | [#60268](https://github.com/rails/rails/pull/60268), with connects that raise, `NoStrandedWaiter` only | violated in 16 states |
| `before_58490` | [#58490](https://github.com/rails/rails/pull/58490), `pinned` | `NoLockCycle` violated in 18 states |

The replays but `before_58490` have one lock for every pin (`Repin` off), as the model had when they were written, and keep the traces they had. The Ruby test of a fixed bug asserts the fixed behaviour, and fails on the parent commit of its fix. The Ruby test of an open finding asserts the hazard, so it passes while the hazard exists.

#### Open: an abandoned fiber keeps its connection

`fibers_abandoned`: `reap` takes back the connections whose owner is not `alive?`. A thread that ended is not. A fiber that was abandoned while suspended still is, so its connection is never reaped. `fiber_isolation_test.rb` shows it next to the same scenario under thread isolation. It may be a known limit and not a bug. Not seen in the wild.

#### Open: a checkout that was connecting when the pool is discarded gets a connection nobody owns

`discard_during_connect`: `try_to_checkout_new_connection` finds the pool discarded in its second critical section, calls `conn.discard!`, does not lease the connection, and still returns it. `discard_during_connect_test.rb` reproduces it. `discard!` is meant for the child of a fork, where no other thread survives, so it takes a `discard!` called by hand while another thread connects.

#### Open: a checkout waiting for a connection under maintenance is not woken by a failed connect

`faults_maintenance`: a thread that waits for a connection under maintenance (`try_to_queue_for_background_connection`) is not woken by a connect that fails, since that method waits while the pool has room by design. When the connection it waited for is removed and the one `remove` makes for it fails to establish, it waits for its timeout on an empty pool. #60268 leaves this case and says so. No Ruby test here confirms it.

#### Replayed: a checkout can wait for its timeout on a pool that has room

`before_60249`:

1. A thread checks out. Nothing is available, and `try_to_checkout_new_connection` returns nil because a `disconnect` (or `clear_reloadable_connections`) in another thread has new connections blocked.
2. The disconnect finishes. The ensure of `with_new_connections_blocked` counts the waiting threads to make connections for them, and counts none: the first thread has not reached `@available.poll(checkout_timeout)` yet.
3. The first thread starts to wait. The pool is empty and nothing will be checked in, so it raises `ConnectionTimeoutError`, "all pooled connections were in use", after `checkout_timeout`.

`before_60249_flush`: a checkin signals a waiting thread, and `flush` takes that connection before the thread has the monitor again. `#remove` makes a connection for a waiting thread when it takes one away, `#flush` did not. Since [#60268](https://github.com/rails/rails/pull/60268) the woken thread that finds room establishes its own connection, which closes this one by itself: `before_60249_flush` has `WakeOnFailedConnect` off too.

[#60249](https://github.com/rails/rails/pull/60249) fixed both: `try_to_checkout_new_connection(checkout_timeout)` starts the wait in the critical section that finds it cannot connect, and `flush` calls `bulk_make_new_connections` for the waiting threads. `stranded_waiter_test.rb` replays both on the real pool.

#### Replayed: `disconnect!` during maintenance leaves `@maintaining` too high

`before_60256`:

1. Maintenance checks a connection out (`checkout_for_maintenance`, `@maintaining` is 1) and works on it outside the monitor: a keepalive ping, a connect.
2. `disconnect!` cannot get that connection within twice `checkout_timeout`, gives up waiting, steals it, checks it in and drops it.
3. The maintenance work returns. `return_from_maintenance` raises in `conn.expire`, one line before `@maintaining -= 1`.

`@maintaining` stayed at 1 for the life of the pool, and a checkout that found the queue empty waited for a connection that never came. [#60256](https://github.com/rails/rails/pull/60256) counts `@maintaining` down in an `ensure`. `maintenance_leak_test.rb` replays it.

#### Replayed: with a pinned connection, `disconnect` does not wait for the other connections, and deadlocks with a checkout

`attempt_to_checkout_all_existing_connections` has every connection once `collected_conns.size == @connections.size`, and added what `checkout` returned to `collected_conns` without looking at it. With a pinned connection every `checkout` returns that one.

- `before_60257`: the pool has the pinned connection and one another thread uses. The second `checkout` returns the pinned connection again, the sizes are equal, and `disconnect` steals and disconnects the connection the other thread is using.
- `before_60257_spins`: another thread is establishing a connection, so the loop goes on, and counts past the number of connections. The sizes are never equal again, and the pinned `checkout` never waits, so there is no timeout: `disconnect` spins on the monitor.
- `before_60262`: `checkout` takes the pinned connection's lock, then the pool's monitor. `disconnect` called `disconnect!` on the pinned connection with the monitor held, so it took them in the other order. A `disconnect` and a checkout in another thread could each hold one and wait for the other.

[#60257](https://github.com/rails/rails/pull/60257) counts the pinned connection up front and takes the others from the queue. [#60262](https://github.com/rails/rails/pull/60262) disconnects the pinned connection outside the monitor and leaves it out of `reap`. `pinned_disconnect_test.rb` replays all three.

#### Replayed: a group operation inside the pinned connection's lock deadlocks with a `disconnect` in another thread

`before_60263`:

1. A thread pins its connection. Another thread calls `disconnect`, takes the reaper lock, and has every connection.
2. The first thread takes the pinned connection's lock, as a transaction on it does around its block, and calls `clear_reloadable_connections` (or `disconnect`) from there. It waits for the reaper lock.
3. The `disconnect` leaves the monitor and calls `disconnect!` on the pinned connection, inside the connection's lock. It waited for that lock with the reaper lock.

Neither wait had a timeout. #60262 left this one and said so. [#60263](https://github.com/rails/rails/pull/60263) disconnects the pinned connection after the reaper lock is released; the model checked that design before the fix was written. `reaper_lock_test.rb` replays it.

Two things the model shows about group operations on a pinned pool, that no Ruby test here confirms:

- A group operation by a thread other than the one that pinned steals the pinned connection and keeps owning it, since `checkin` does nothing for the pinned connection.
- A pin or an unpin during a group operation changes what it has to collect under its feet.

#### Replayed: `clear_reloadable_connections` and then unpin leave a connection in the queue that the pool does not have

`before_60258`: `clear_reloadable_connections` deleted the connections that require reloading from `@connections`, the pinned one included. Every SQLite connection requires reloading. When no checkout put it back before the unpin, `unpin_connection!` checked the connection in: it was in the queue and not in `@connections`, so a pool of one gave out two connections. [#60258](https://github.com/rails/rails/pull/60258) keeps the pinned connection in `@connections`. `pinned_clear_orphan_test.rb` replays it.

#### Replayed: under fiber isolation, a waiting `disconnect` is not served first

`before_60259`: `BiasableQueue` lets a group operation that waits for a connection go ahead of the threads already waiting. `BiasedConditionVariable#wait` found the preferred one with `Thread.current == @preferred_thread`, and `with_a_bias_for` is given `IsolatedExecutionState.context`, which is a `Fiber` under fiber isolation. They were never equal, so nobody was preferred. [#60259](https://github.com/rails/rails/pull/60259) compares contexts. `fiber_isolation_test.rb` replays it.

#### Replayed: a checkout waits for its timeout after other threads' connects fail

`before_60268`: two threads are each establishing a connection, so a third finds the pool full (`@connections.size + @now_connecting`) and starts to wait. Both connects raise. Nothing was added to the pool and nothing signalled the third thread: it waited `checkout_timeout` on an empty pool and raised `ConnectionTimeoutError`. It takes a database that refuses connections while the pool is filling up. Not seen in the wild.

[#60268](https://github.com/rails/rails/pull/60268) has a connect that fails wake the waiting threads when that leaves room, and a woken thread that finds room establish its own connection. The model checked that design before the fix was merged. `failed_connect_test.rb` replays it. The case it leaves is `faults_maintenance`, above.

#### Replayed: a checkout across an unpin and a new pin deadlocked

[#58478](https://github.com/rails/rails/issues/58478), reported by a user whose transactional system tests hung about once a day with an Action Cable worker in-process. `checkout` read `@pinned_connection.lock`, took that lock, then the monitor, and read `@pinned_connection` again: when a connection was still pinned it verified it. Between the two reads, one test's teardown can unpin and the next test's setup pin a new connection, or the same one again. Each pin installs a lock of its own, so the thread held the old pin's lock and verified a connection whose lock it did not have.

`before_58490`:

1. A thread checks out a connection and pins it.
2. Another thread starts a checkout and reads the pinned connection's lock.
3. The pin ends. The next pin is on the same connection, by another thread, with a new lock.
4. A third thread checks out. It takes the new pin's lock and is about to take the monitor.
5. The second thread takes the old pin's lock, which nobody holds now, then the monitor. A connection is pinned, and `verify` waits for the new pin's lock with the monitor. The third thread waits for the monitor.

Neither wait has a timeout. Pinning another connection gives the same deadlock: what matters is the lock, not the connection. `verify` returns at once when the connection was verified since its checkout, was used within `verify_timeout`, or, since 4a9b399da5c, is in a transaction that already sent queries. Otherwise it calls `verify!`, which takes the lock to reconnect a connection that is not active, and on PostgreSQL its `active?` takes the lock as well. The report is on 8.1.3.1, where `checkout` called `verify!` every time.

The model did not see this until #58478. It had one lock for every pin, so the second thread entered the lock of the new pin. And `Quiesce` let no thread be in a checkout of the pinned connection at an unpin. `Repin` gives each pin its own lock, and lets a thread be in `checkout`, before it holds the lock it read, at an unpin. The configurations of current main have it on.

[#58490](https://github.com/rails/rails/pull/58490) keeps the connection and the lock it read, and uses the connection only when both are still pinned once it has the two locks. Otherwise it releases them and reads `@pinned_connection` again (`RecheckPin`). The model checked that change before it was merged: `pinned`, `pinned_group`, `pinned_tx` and `pinned_tx_any` hold with it, and without it each violates `NoLockCycle`. The fix the issue suggests compares only the connection: it still deadlocks when the same connection is pinned again, which is the shortest trace TLC finds.

`repin_deadlock_test.rb` replays both cases on the real pool. It pauses the checkout once, right after it read the lock, and lets the other thread check out once the first one verifies. It fails on `5a046ace6cf`, the parent of #58490, after a two second timeout, with the backtraces of the report.

#### Link to the code

`pool_invariants_stress_test.rb` checks the invariants on the real pool while six threads run the model's actions in a random order (`with_connection`, `lease_connection`, `checkout`, a thread that dies, `disconnect`, `clear_reloadable_connections`, `reap`, `flush(0)`). The pool has no reaper thread in this test, so the final state is at rest. It passes on main, and fails with `LeaseRecorded` when the fix of 4992df6324f is taken out, the same invariant TLC reports for `before_4992df6`.

Not modelled yet: what the forced variants do to the threads they take connections from (only `MaintainingCounts` is checked with them), what tells the three kinds of maintenance apart (which idle connection each picks, and what it does to it), more than one executor thread, `checkout_and_verify` failing, statements that take the pinned connection's lock (only `checkout`, `unpin_connection!`, a transaction block and the group operations take it here), a lock for each pin in the replays but `before_58490` (they have one lock for every pin), two checkouts waiting for the lock of the same pin that ended (they are not kept apart), the `reset!` that `reap` did on a pinned connection whose owner ended before #60262, units of work on the pinned connection (see `pinned_lease`), anything a discarded pool does besides finishing a connect, `discard!` after a fork or while a thread holds a connection's lock, fibers that share a thread (a fiber is modelled as a thread whose owner stays alive), and more than one group operation queued on the reaper lock with a dead holder. Timeouts have no clock: a wait can time out at any moment.

### `active_record/adapter`

Queries, `verify!` and `reconnect!` of `ActiveRecord::ConnectionAdapters::AbstractAdapter`, with the `TransactionManager`, as of rails/rails `0ee00c2d630e`. "Current main" below means that commit. It has the fixes for all eight findings of this model, [#60298](https://github.com/rails/rails/pull/60298), [#60301](https://github.com/rails/rails/pull/60301), [#60312](https://github.com/rails/rails/pull/60312), [#60315](https://github.com/rails/rails/pull/60315), [#60319](https://github.com/rails/rails/pull/60319), [#60330](https://github.com/rails/rails/pull/60330), [#60349](https://github.com/rails/rails/pull/60349) and [#60351](https://github.com/rails/rails/pull/60351): nothing is open in it. Those fixes and the one of [#59567](https://github.com/rails/rails/pull/59567) are constants of the model: `TRUE` (`"kept"` for `RestoreGuard`, the fix of #60330, `"dirties"` for `UserSavepoint`, the fix of #60349, and `"raises"` for `DirtyVerify`, the fix of #60351) is the code as it is, and `FALSE` (`"none"`, `"clean"`, `"drops"`) in a `before_*` configuration replays the bug. Three more constants, and three more values of `UserSavepoint`, are other fixes for the bugs of #60330 and #60349, checked as designs on the code before them. `UserSavepoint` and `DirtyVerify` add calls of the application that only some configurations have: `"none"` leaves out a savepoint the application makes itself, and `verify!` in a dirty transaction, which the replays of the fixes before #60351 leave out. This one has no concurrency: one thread runs one call at a time, and what TLC explores is which round trip to the server fails. One step of the model is one round trip (a query, a ping, a connect) with the Ruby around it.

The call stack is explicit, and nothing in the model says which method sends which query. The application's query, the one `configure_connection` sends and the `BEGIN` of a transaction are the same frame and go the same way: `ensure_connection_ready`, the retry budget and, when the query fails, `verify!` and `reconnect!`. That a query of `configure_connection` reconnects inside the `reconnect!` that is configuring ([#59567](https://github.com/rails/rails/pull/59567)), and that the `BEGIN` of a restore is a query that can be dropped too, follow from that.

| Model action | Ruby |
|---|---|
| `QStart`, `QReady`, `QReady2` | `QueryIntent#execute!` and `#execute_intent`: `materialize_transactions`, then `#ensure_connection_ready` with `#reconnect_can_restore_state?` and `#skip_verification?`. `#with_raw_connection` does the same, but does not materialize again before a retry |
| `QSend` | `build_retry_budget`, `perform_query`, and the outcome: `deliver_result`, or `deliver_failure` with `#downgrade_connection_after_error`, `#attempt_retry` and `RetryBudget`, and `dirty_current_transaction`. On a retry whose budget has expired, `abandon_retry` instead |
| `MStart`, `MLoop`, `MDone`, `MRescue` | `TransactionManager#materialize_transactions` and `Transaction#materialize!`, whose `BEGIN` or `SAVEPOINT` is a query. `begin_savepoint_transaction` calls `materialize_transactions` before its `SAVEPOINT` |
| `VStart`, `VEnd` | `#verify!` (and `#connect!`): `active?`, then `reconnect!(restore_transactions: true)` |
| `RStart`, `RConnect` | `#reconnect!`: its retry budget, the `ConnectionFailed` it raises with `restore_transactions: true` when the transactions are not `restorable?`, `#attempt_configure_connection`, `reconnect`, and the start of `#reset_transaction(restore:)` |
| `RConfigure` | `#configure_connection`: no query, or one |
| `RRestore`, `RLoop`, `RDone` | the end of `#reset_transaction`, `TransactionManager#restore_transactions` and `Transaction#restore!` |
| `RFinish`, `RRescue` | the end of `#reconnect!`, and its `rescue`: `backoff` and `retry`, or `disconnect!` and raise |
| `AppBeginEager`, `EStart`, `EPush` | `begin_transaction(_lazy: false)`, as the fixtures call it: `materialize!` at once. Only in the configurations that say so |
| `AppSavepoint`, `UStart`, `UDone` | `create_savepoint("first")` called by the application inside a transaction block, then `rollback_to_savepoint("first")` or `release_savepoint("first")` in that block. Only in the configurations that say so |
| `RSavepoint` | a variant not in rails/rails: `restore!` sends the application's `SAVEPOINT` again |
| `AppQuery`, `AppVerify`, `AppBegin`, `AppClose` | what the application calls: a query with or without `allow_retry`, `verify!` (or a checkout of a pinned connection, whose `#verify` calls it unless the transactions are not `restorable?`), `begin_transaction` (a real transaction, one that restarts its parent, or a savepoint), and `commit_transaction` or `rollback_transaction` at the end of a block, of which only the commit dirties the parent, with what the block did or with its `RELEASE SAVEPOINT` |
| `Rest` | between two calls: time passes, a checkout clears `@verified`, the server may close the connection, and an exception ends the application's transaction blocks |
| `ad` | `@raw_connection` (nil, live, or an object whose server is gone), `@verified`, `@needs_reconnect`, `@last_activity` within `verify_timeout`, `@configuring_connection` |
| `tms`, `cur` | every `TransactionManager` made so far, and which one is `@transaction_manager` |
| `srvTx`, `appTx` | the transactions and savepoints the server has open, and the `transaction do` blocks the application is in |
| `srvSp`, `appSp` | the savepoint of the application: where the server has it, and where the application believes it holds one |

| Invariant | Meaning |
|---|---|
| `BoundedDepth`, `AttemptsBounded` | one call nests no deeper than six frames, seven with three nested transactions, and connects no more often than `connection_retries` allows, however many round trips fail |
| `SentBound` | the application's query reaches the server once, or twice when it allowed a retry and no transaction was dirty |
| `RaiseLeavesClean` | after a call that raised, the adapter does not count a dead connection as verified |
| `Returns` | a temporal property: every call ends |
| `NoInternalError` | a call returns or raises a connection error, never an error of the adapter's own bookkeeping |
| `TxKept` | after a call that returned, the adapter still has the transactions the application is in |
| `Materializes` | each of them has its `BEGIN`, or gets it before the next query |
| `TxAgreement` | the server has as many transactions open as the adapter thinks |
| `DeadlineRespected` | no query is sent again later than a given number of ticks after it was first sent |
| `NoAutocommit` | no query the application sends from inside a transaction block reaches the server outside any transaction, where it is committed at once |
| `SavepointKept` | between two calls, the server has the savepoint the application holds |

The server may drop up to six round trips of one call, `connection_retries` is 1, and the application nests two transactions.

| Configuration | Meaning | Result |
|---|---|---|
| `main` | current main, the first four invariants, `NoInternalError`, `TxKept`, `Materializes`, `TxAgreement` and `NoAutocommit` | holds, 31,295 states |
| `returns` | the same under `FairSpec` with three nested transactions and `_lazy: false`, `Returns` only | holds |
| `retries_two` | `connection_retries: 2`, up to nine dropped round trips | holds, 70,432 states |
| `deadline` | `retry_deadline` of one tick, where a failed round trip and a backoff may each take one, and up to twelve dropped round trips: the invariants of `main`, and `DeadlineRespected`, no query is sent again later than the deadline after it was first sent | holds, 268,311 states |
| `three_levels` | current main with three nested transactions, the invariants of `main` | holds, 98,529 states |
| `eager` | `three_levels` where the application also begins transactions with `_lazy: false`, and the server rejects a `SAVEPOINT` outside any transaction | holds, 118,843 states |
| `user_savepoint` | `eager` where the application also makes a savepoint of its own: the invariants of `main`, and `SavepointKept` | holds, 188,604 states |
| `savepoint_resent` | another fix for `before_60349`, a variant not in rails/rails: a restore sends the application's `SAVEPOINT` again | `SavepointKept` violated in 28 states |
| `savepoint_resent_no_restart` | another fix, a variant: the same, and a transaction with a savepoint is not restarted | holds, 346,968 states |
| `savepoint_no_restore` | another fix, a variant: a transaction with a savepoint is neither restored nor restarted, and stays clean | holds, 212,542 states |
| `restore_guard_cleared` | a variant of #60330 checked as a design: the guard set to false afterwards, on `three_levels` | `NoInternalError` violated in 38 states |
| `clears_unmat` | another fix for `before_60330`, checked as a design: the flag worked out again when a transaction is popped | `NoInternalError` violated in 79 states |
| `skips_restoring` | another fix, checked as a design: `materialize_transactions` skips a transaction being restored | `TxAgreement` violated in 83 states |
| `bare_savepoint` | another fix, checked as a design: `begin_savepoint_transaction` does not materialize, with `_lazy: false` | `NoInternalError` violated in 17 states |
| `before_59567` | the code before [#59567](https://github.com/rails/rails/pull/59567), `BoundedDepth` only | violated in 19 states, see below |
| `before_60298` | the code before [#60298](https://github.com/rails/rails/pull/60298), `Materializes` only | violated in 47 states, see below |
| `before_60301` | the code before [#60301](https://github.com/rails/rails/pull/60301), `TxKept` only | violated in 18 states, see below |
| `before_60312` | the code before [#60312](https://github.com/rails/rails/pull/60312), `NoInternalError` only | violated in 43 states, see below |
| `before_60315` | the code before [#60315](https://github.com/rails/rails/pull/60315), `deadline` with `DeadlineRespected` only | violated in 30 states, see below |
| `before_60319` | the code before [#60319](https://github.com/rails/rails/pull/60319), `three_levels` with `TxKept` only | violated in 61 states, see below |
| `before_60330` | the code before [#60330](https://github.com/rails/rails/pull/60330), `three_levels` with `NoInternalError` only | violated in 73 states, see below |
| `before_60349` | the code before [#60349](https://github.com/rails/rails/pull/60349), `user_savepoint` with `SavepointKept` only | violated in 28 states, see below |
| `before_60349_raises` | the same, `NoInternalError` only | violated in 35 states, see below |
| `before_60351` | the code before [#60351](https://github.com/rails/rails/pull/60351), `eager` with `NoAutocommit` only | violated in 39 states, see below |

`nested_reconnect_test.rb` replays #59567: it fails on `a2aca560779`, the parent of the fix, with `SystemStackError`. `restore_begin_test.rb` replays #60298: it fails on `5257831119c`, the parent of the fix. `configure_retry_test.rb` replays #60301: it fails on `0da8c48938a`, the parent of the fix. `restart_restore_test.rb` replays #60312: it fails on `4d8ce311c9f`, the parent of the fix, with `InstrumentationNotStartedError`. `retry_deadline_test.rb` replays #60315, through `with_raw_connection` and through a `QueryIntent`: it fails on `d05a6d4f15d`, the parent of the fix. `savepoint_restore_test.rb` replays #60319, with explicit `begin_transaction` and `materialize_transactions` calls, and through the application's blocks: it fails on `b2cc96163e5`, the parent of the fix. `restore_twice_test.rb` replays #60330: it fails on `da433622f540`, the parent of the fix, with `InstrumentationAlreadyStartedError`. `user_savepoint_test.rb` replays #60349, with a nested block and with a query that loses the connection: it fails on `99ed86382e65`, the parent of the fix. `dirty_verify_test.rb` replays #60351, with `verify!`, with `reconnect!(restore_transactions: true)` and with `verify!` in a nested block: it fails on `ccf0964f6cda`, the parent of the fix. They were run on SQLite only, with a stand-in for `cases/helper`, not through `bin/test`. All nine pass on `0ee00c2d630e`, and each replay fails on the parent of its fix.

#### Replayed: a restore whose `BEGIN` is dropped leaves a transaction the server does not have

`before_60298`:

1. A transaction is materialized and clean. A query with `allow_retry` fails, and `verify!` calls `reconnect!(restore_transactions: true)`.
2. `Transaction#restore!` sets `@materialized = false` and calls `materialize!`, which sends `BEGIN`. The server drops it.
3. Inside `attempt_configure_connection` the `BEGIN` may not reconnect, so it raises, and `reconnect!` retries.
4. `restore!` now finds a transaction that is not materialized and does nothing. `@has_unmaterialized_transactions` is false, so `materialize_transactions` does nothing either.
5. `reconnect!` returns, and the query is sent again, outside any transaction.

Every write of the block was committed at once, and a rollback at the end of the block sent nothing. It was a regression of #59567: before it, the dropped `BEGIN` reconnected by itself and was sent again. [#60298](https://github.com/rails/rails/pull/60298) has `restore!` remember, in `@restoring`, that the transaction still needs its `BEGIN`, so the restore of the retry sends it again (`RestoreResumes`). With it `main` and `retries_two` also check `Materializes`.

#### Replayed: a reconnect that is retried forgets the open transactions

`before_60301`:

1. The application is in a transaction that is still clean. `verify!` finds the connection dead and calls `reconnect!(restore_transactions: true)`.
2. `reset_transaction(restore: true)` sets the `TransactionManager` aside, installs an empty one and yields to `configure_connection`, which raises a connection error.
3. `reset_transaction` had no `ensure`, so the empty manager stayed. The `rescue` of `reconnect!` retried, and this time `reset_transaction` set the empty manager aside and restored that.
4. `reconnect!` returned. `transaction_open?` was false inside the application's `transaction do` block.

What the application wrote next was committed at once, and the block ended without a word, whether it committed or rolled back. A `configure_connection` that raised by itself did this before #59567 too. Since #59567 a dropped query of `configure_connection` did too: before, that query reconnected by itself and never reached the retry of `reconnect!`. [#60301](https://github.com/rails/rails/pull/60301) has `reset_transaction` put the transactions it set aside back when its block raises, so the retry sets them aside again and restores them (`KeepTxOnRetry`). With it `main` and `retries_two` also check `TxKept` and `TxAgreement`.

#### Replayed: a reconnect inside a nested transaction raises an instrumentation error

`before_60312`: a nested transaction on a clean, joinable parent is a `RestartParentTransaction`, which has no `BEGIN` of its own and delegates `materialized?` to its parent. `restore!` asked `materialized?`, got the parent's answer, and called `incomplete!` on an instrumenter that never started: `InstrumentationNotStartedError`, "Called finish on a transaction that hasn't started". `attempt_configure_connection` then disconnected. A query with `allow_retry` that lost the connection as the first query of a `transaction(requires_new: true)` block raised that error where it would have reconnected and run. It was there since 7.1.0. [#60312](https://github.com/rails/rails/pull/60312) makes `restore!` of a `RestartParentTransaction` do nothing, since its parent restores the `BEGIN` (`RestartSkipsRestore`). With it `main` and `retries_two` also check `NoInternalError`.

#### Replayed: a query is sent again after `retry_deadline`

`before_60315`: the deadline was checked when a query failed, against the budget of that query. The reconnect that follows has a budget and a deadline of its own, and nobody looked at the query's deadline again before the query was sent the second time. A query that failed within the deadline, and a connect that failed once and backed off, added up to more than the deadline, and the query was sent after it. The guide says a query is not retried once `retry_deadline` has passed since it was first tried. Before the fix the overrun was bounded: with a limit of three ticks, `DeadlineRespected` held. [#60315](https://github.com/rails/rails/pull/60315) checks the query's budget again after the reconnect, in `with_raw_connection` and in `execute_intent`, and raises the error that led to the retry without sending the query (`RecheckDeadline`). In the model every retry follows a connection error and a reconnect, so its one frame for a query covers both paths: each checks the deadline after the reconnect, with nothing between that and the send. Retries without a reconnect, for deadlocks and lock timeouts, are not modelled, and the fix leaves them alone. With it `deadline` checks `DeadlineRespected` with the deadline itself as the limit, and the invariants of `main` on the path that gives up a retry, which only a timed configuration reaches.

#### Replayed: a `SAVEPOINT` dropped during a restore leaves the block outside any transaction

`before_60319`, a hazard the model found in the design of #60298, #60301 and #60312:

1. The application is in three nested transactions, and the innermost block rolls back. That leaves a savepoint that is materialized and clean: committing the block would have dirtied it.
2. The connection is lost, and `reconnect!(restore_transactions: true)` restores.
3. `create_savepoint` sent the `SAVEPOINT` of the restore with the defaults of `query_command`, so it marked the current transaction, the savepoint's own, dirty. The server drops it.
4. The retry of `reconnect!` finds a dirty transaction, restores nothing, and returns with no transaction open.

What the application wrote next was committed at once, and a rollback of the blocks did not undo it. [#60319](https://github.com/rails/rails/pull/60319) has `create_savepoint` call `materialize_transactions` and then send `SAVEPOINT` with `materialize_transactions: false`, so it no longer dirties the transaction (`SavepointKeepsClean`). The model had checked a simpler change as a design, `SAVEPOINT` with `materialize_transactions: false` and nothing else, and it held. It is unsafe: a direct `create_savepoint`, or an eager savepoint on a lazy parent, then sends `SAVEPOINT` with no `BEGIN` before it, which PostgreSQL rejects. The model could not see that, as it had neither: every `SAVEPOINT` it sent followed its parent's `BEGIN`. It has the eager savepoint since, and `bare_savepoint` fails. With the fix `three_levels` checks three nested transactions, where a call nests seven frames deep, since the `SAVEPOINT` of a restore materializes first. It replaces `proposed`, and `returns` now has three nested transactions in place of `proposed_returns`.

#### Replayed: a restore sends a savepoint's `SAVEPOINT` twice

`before_60330`:

1. The application is in a transaction and a savepoint, both materialized and clean. A block nested in them begins a transaction and rolls back before any query. That transaction was never materialized, and nothing clears `@has_unmaterialized_transactions` when it is popped.
2. `reconnect!(restore_transactions: true)`, from `verify!` or called by hand, restores. `restore!` of the savepoint clears `@materialized` and calls `materialize!`, whose `create_savepoint` calls `materialize_transactions` first.
3. `materialize_transactions` found the flag and materialized every transaction that was not materialized, which is the savepoint being restored: its `SAVEPOINT` was sent and its instrumenter started.
4. Back in `restore!`, `create_savepoint` sent `SAVEPOINT` again, and `Transaction#materialize!` started the instrumenter a second time: `InstrumentationAlreadyStartedError`. `attempt_configure_connection` disconnected, and `reconnect!` raised with no transaction open.

The call raised where it would have reconnected and restored. It was there before #60319 too, since `query_command` called `materialize_transactions` by default. The model did not show it until #60319: `savepoint_dirties`, now `before_60319`, checked three nested transactions for `TxKept` only, and `proposed` checked a `create_savepoint` that did not call `materialize_transactions`. The flag does not have to be stale. A nested transaction that is open and has not sent its `SAVEPOINT` yet sets it too, and a restore under it raised the same way. A `verify!` before the first query of the block got there, as a checkout of a pinned connection calls it.

[#60330](https://github.com/rails/rails/pull/60330) has `restore_transactions` set `@materializing_transactions` around its loop, the guard `materialize_transactions` sets against re-entering, and put back in an `ensure` the value it found (`RestoreGuard = "kept"`). The `create_savepoint` of a restore sends its `SAVEPOINT` and nothing else. A restore needs no materializing: `restore!` runs over the stack from the outside in and sends the `BEGIN` or `SAVEPOINT` of each transaction that had one, and a transaction that had none stays for the next query. The model had checked this change as a design before it was written, as `restore_guard` and `restore_guard_returns`, and the fix is that design. With it `three_levels` checks `NoInternalError` too, and `eager` and `returns` are what those two configurations were. It also held with `connection_retries: 2` and with `retry_deadline`, run once by hand with three nested transactions. #60330 adds three tests to `adapter_test.rb`.

Four other changes were checked as designs on the code before #60330, with three nested transactions and every invariant. All four fail, and are kept for what they show:

| Design | Change | Result |
|---|---|---|
| `restore_guard_cleared` | the guard of #60330, but set to false afterwards | fails |
| `clears_unmat` | `commit_transaction` and `rollback_transaction` work out `@has_unmaterialized_transactions` again after the pop | fails |
| `skips_restoring` | `materialize_transactions` skips a transaction that is `@restoring` | fails |
| `bare_savepoint` | `begin_savepoint_transaction` sends `SAVEPOINT` without `materialize_transactions`, and `create_savepoint` keeps it for direct calls, with `_lazy: false` | fails |

- `restore_guard_cleared`, why the guard has to put back the value it found: the first query of two nested transactions finds no connection. `materialize_transactions` sends `BEGIN`, which connects, and that `reconnect!` restores, though no transaction is materialized. The restore clears the guard that `materialize_transactions` had set, so the `create_savepoint` of the savepoint it materializes next materializes that savepoint itself: `SAVEPOINT` twice, and the same error.
- `clears_unmat`: it closes the trace above, and leaves the one where the flag is not stale.
- `skips_restoring`: with a third transaction open and not materialized, the `create_savepoint` that restores the second one materializes the third, before the `SAVEPOINT` of the second is sent. `restore!` then finds the third materialized and restores it: its `SAVEPOINT` is sent twice, the first time out of order, and the server has one more savepoint than the adapter.
- `bare_savepoint`: `begin_transaction(_lazy: false)` on a transaction that has no `BEGIN` yet sends `SAVEPOINT` outside any transaction. This is the design the model had passed before #60319. With `_lazy: false` in the model it fails.

The first three, and the guard of #60330, were written as patches and run on SQLite against `2a50fce994f`. The three fail in Ruby where the model says. With the guard the restore sent `SAVEPOINT active_record_1` once and kept both transactions, the six replay tests passed, and `transactions_test.rb`, `adapter_test.rb` and eleven more test files of Active Record gave the same counts as without it.

Callers the model does not have, read in rails/rails `6c42c93d13ca`. A direct `create_savepoint` is never inside a restore, so it materializes as before. `materialize_transactions` returns before taking the lock when the guard is set, as it does when it re-enters. The proxy adapter of the Ractor connection handler overrides `begin_savepoint_transaction` and does not call `create_savepoint`. The stale flag stays, and costs the next `materialize_transactions` one pass over the stack.

One case raises on current main, and with every design but `bare_savepoint`: `begin_transaction(_lazy: false)` that restarts a savepoint which is not materialized. Its `materialize!` is the savepoint's, whose `create_savepoint` materializes that same savepoint first. Nothing in rails/rails begins one, and the model leaves it out.

#### Replayed: a savepoint of the application is lost

`create_savepoint`, `rollback_to_savepoint` and `release_savepoint` are public, and an application can call them with a name of its own inside a transaction block. From #60319 to #60349 that `SAVEPOINT` left the transaction clean. Before #60319 it dirtied the transaction, as any query does. A clean transaction is restored by a reconnect, and restarted by a nested block. Neither knew about the application's savepoint.

`before_60349`, with no connection lost:

1. The application is in a transaction and calls `create_savepoint("first")`. The transaction stays clean.
2. A `transaction(requires_new: true)` block inside it finds a clean, joinable parent, so it is a `RestartParentTransaction` and sends no `SAVEPOINT`. It rolls back, which restarts the parent: `ROLLBACK` and `BEGIN`, or `ROLLBACK AND CHAIN`.
3. The server has no savepoint `first` any more, and `rollback_to_savepoint("first")` raises `StatementInvalid`.

With a connection lost, the restore sent `BEGIN` and nothing for the savepoint, so the next `rollback_to_savepoint("first")` raised the same way (`before_60349_raises`). In both cases the transaction itself was kept, and nothing was committed outside it: the application got an error, not a silent loss. The window was narrow: any query after the `SAVEPOINT` dirties the transaction, as any before it does, so the savepoint had to be the first statement of the transaction, and the nested block or the lost connection had to come right after it.

[#60349](https://github.com/rails/rails/pull/60349) has `create_savepoint` be `query_command` with its defaults again, so it dirties the transaction, and `begin_savepoint_transaction` send the `SAVEPOINT` of a transaction block itself, as `create_savepoint` did since #60319: `materialize_transactions`, then `materialize_transactions: false` (`UserSavepoint = "dirties"`). A dirty transaction is never restarted, so the nested block of the trace above nests a savepoint, and never restored, so a query that loses the connection raises and the application leaves its blocks. That is what every write does to a transaction. The savepoints of transaction blocks keep the fix of #60319: `before_60319` still fails only without it. The model had checked this change as a design before it was written, as `savepoint_dirties`, and the fix is that design, in the same two methods. With it `user_savepoint` checks every invariant of `main` and `SavepointKept`, which is what `savepoint_dirties` checked, so `savepoint_dirties` is gone. #60349 adds a test to `adapter_test.rb` and one to `transactions_test.rb`.

Run on SQLite, with `create_savepoint("first")` in a transaction:

| | `99ed86382e65`, before #60349 | `1bd07d80f327` |
|---|---|---|
| a nested block rolls back, then `rollback_to_savepoint` | `StatementInvalid` | works |
| a query with `allow_retry` loses the connection | is retried in a restored transaction, then `rollback_to_savepoint` raises `StatementInvalid` | raises `ConnectionFailed`, nothing committed |

Three other fixes were checked as designs, each a value of `UserSavepoint` on the code before #60349, with three nested transactions, `_lazy: false` and every invariant. None is in rails/rails:

| Design | Change | Result | What the application sees after a reconnect |
|---|---|---|---|
| `"resent"` | `restore!` sends the application's `SAVEPOINT` again after the `BEGIN` or `SAVEPOINT` it followed | `SavepointKept` fails | the transaction and the savepoint are restored |
| `"resent_no_restart"` | the same, and a transaction with a savepoint is not `restartable?` | holds | the same |
| `"no_restore"` | a transaction with a savepoint is neither `restorable?` nor `restartable?`, and stays clean | holds | as with #60349 |

- `"resent"` fails with the trace above, which has no reconnect in it: it keeps a restore from losing the savepoint, and not a restart. `"resent_no_restart"` holds, and is the only design where the call that lost the connection returns. It buys little: a transaction is restored only while it is clean, so the restore it adds covers a connection lost between the `SAVEPOINT` and the next query. For that the adapter has to remember the application's savepoints by name, in order with those of the transaction blocks, and forget them on a release, where the model has one.
- `"no_restore"` is #60349 with a flag of its own, which `release_savepoint` could clear. It needs `restartable?` too, which is easy to miss: the first version of it in the model had `restorable?` only and failed with the trace above.

Callers the model does not have, read in rails/rails `1bd07d80f327`. Nothing in `activerecord/lib` calls `create_savepoint` now: `SavepointTransaction#materialize!` calls `begin_savepoint_transaction`. The proxy adapter of the Ractor connection handler overrides `begin_savepoint_transaction` and does not send `SAVEPOINT` itself. SQLite overrides `exec_rollback_to_savepoint` to do nothing outside a transaction. An adapter outside rails/rails that overrides `create_savepoint` with `query_command` and its defaults, as the SQL Server adapter does, had the bug #60319 fixed until now, and gets that fix: the clean `SAVEPOINT` moved to `begin_savepoint_transaction`, which that adapter does not override.

The model has one savepoint of the application at a time, used in the block that made it. `ROLLBACK TO SAVEPOINT` keeps it, and the end of the block gives it up.

#### Replayed: `verify!` in a dirty transaction dropped the transactions

`before_60351`: `verify!` called in a dirty transaction, by the application or by a checkout of a pinned connection, and `reconnect!(restore_transactions: true)` called by hand, reconnected without the transactions and returned (`NoAutocommit` and `TxKept` fail). What the application wrote next was committed at once. That was so for every dirty transaction, with or without a savepoint of the application, and the model had left it out as by design. A query does not get there: in a dirty transaction `reconnect_can_restore_state?` is false, the query is not retried, and it raises. Run on SQLite, on a dead connection, after an `INSERT` or after `create_savepoint("first")`, `verify!` returned with no transaction open on `1bd07d80f327`, and the next write was committed.

[#60351](https://github.com/rails/rails/pull/60351) has `reconnect!(restore_transactions: true)`, and so `verify!`, raise `ConnectionFailed` when the transactions are not `restorable?`. It leaves the connection and the transactions as it found them, with `@verified` false, and the block's rollback deals with them, as after a failed query (`DirtyVerify = "raises"`). `#verify`, which a checkout of a pinned connection calls, returns there without calling `verify!`: in the model that is a step that changes nothing. Plain `reconnect!` and `reset!` drop the transactions as before. The model had checked this change as a design, `dirty_verify_raises`, and the fix is that design, with the raise in `reconnect!`, which `verify!` calls. With it every configuration of current main has `verify!` in a dirty transaction, and `main`, `retries_two`, `deadline`, `three_levels`, `eager` and `user_savepoint` check `NoAutocommit` with it. `user_savepoint` checks what `dirty_verify_raises` checked, so `dirty_verify_raises` is gone. The replays of the fixes before #60351 keep `DirtyVerify = "none"`: each still fails as before.

Run on SQLite, after an `INSERT` in a transaction block and a dead connection, `verify!` raises `ConnectionFailed` on `0ee00c2d630e` and the block's rollback leaves no row. On `ccf0964f6cda`, before #60351, the next `INSERT` was committed. The rails/rails project also checked the `COMMIT` on PostgreSQL and MySQL: a connection error the application rescues and that reaches the block's `COMMIT` sends it to a new connection, where it does nothing, and no row is left; before #60351 one row was committed.

#### Replayed: a query of `configure_connection` reconnects inside `reconnect!`

`before_59567`: the server accepts every connect and drops the first query on the new connection, as a pooler can. That query is sent by `configure_connection`, inside `reconnect!`. It found `reconnect_can_restore_state?` true, so it called `verify!` and `reconnect!` itself, with a retry budget of its own, and the query of that `configure_connection` did the same. No budget ran out, and the call ended in `SystemStackError`. [#59567](https://github.com/rails/rails/pull/59567) makes `reconnect_can_restore_state?` false while `attempt_configure_connection` runs.

Not modelled yet: other threads on the connection's lock and the pool, `@unconfigured_connection`, `raw_connection` handed out (`@raw_connection_dirty`), `reset!`, `COMMIT` and `ROLLBACK` as queries that can fail, the savepoint a `ROLLBACK TO SAVEPOINT` leaves on the server and the restart of the parent when a nested transaction rolls back, the errors a query can be retried for without reconnecting (deadlocks, lock timeouts), exceptions that are not `StandardError` such as a timeout, the statement cache, more than one savepoint of the application or one used from a nested block, an eager transaction that restarts a lazy savepoint, and what the concrete adapters do differently (`reconnect` on PostgreSQL resets the connection in place). Time is ticks: a failed round trip and a backoff take none or one, and a round trip that succeeds takes none.

### `active_record/interrupt`

A query that an exception which is not a `StandardError` abandons (`Timeout.timeout`, `Thread#raise`, a fiber scheduler's cancel, `Thread#kill`), in `AbstractAdapter`, `PostgreSQLAdapter` and `ConnectionPool` as of rails/rails `640e7706a24`, together with the server's side of each connection. [rails/rails#60066](https://github.com/rails/rails/issues/60066) is the bug, and [#60105](https://github.com/rails/rails/pull/60105) the fix this model checks, as it is now (`873ed8c533f6`, open: its fix and the changes A, B and D below), with [#60545](https://github.com/rails/rails/pull/60545) (`43a7a6a8d835`, open: change C), and with the cancel before `reset` and `close` that #60105 had at `6ad658931228` and holds back. Two designs for what those leave are checked too; they are in no pull request.

It is a module of its own. `Pool.tla` has no adapter and `Adapter.tla` has one thread and no server, so neither can say "the server still runs it", and adding backends to either would touch every action of theirs. This one has a little of each: a pool that is a set of connections with an owner each, the adapter's flags and transactions, and the server's backends. A backend goes on running a statement, in its transaction and with its lock, until the statement ends or is cancelled; closing or resetting the socket ends only a backend that is between statements. The pool and adapter models keep their pins: nothing they model changed up to `640e7706a24`.

One step is one half of a round trip (a statement sent, its result read), a cancel request, a connect, or the Ruby between two of them that sets a flag another step reads. An interrupt may arrive before any step of a client that holds a connection: in `with_raw_connection`, in `verify!`, in `reconnect!`, in a rollback, in `disconnect!`, in `throw_away!`, and inside a `rescue` clause that has more than one step: the one of `perform_sync_attempt` before it dirties the transaction, and the `disconnect!` that `attempt_configure_connection` calls from its own. `Unwind` does for each frame what its `rescue` and `ensure` clauses do; a kill runs the `ensure` clauses only.

| Model action | Ruby |
|---|---|
| `QStart`, `QReady`, `QReady2` | `#with_raw_connection` and `#execute_intent`: `materialize_transactions`, `#ensure_connection_ready`, `#reconnect_can_restore_state?` and `#skip_verification?`, with the override of #60105 |
| `QSend`, `QWait`, `QRescued` | `perform_query`: `discard_results`, which waits for a command in progress, and `send_query`; then `get_result`, `verified!`, `downgrade_connection_after_error` and `dirty_current_transaction`, which the `rescue Exception` of `perform_sync_attempt` reaches in a step of its own. No retry: `connection_retries` is left to `Adapter.tla` |
| `MLoop`, `MSet` | `materialize_transactions`: `BEGIN` or `SAVEPOINT`, and after it `@materialized = true`, a step of its own |
| `Active`, `Pong` | `PostgreSQLAdapter#active?`: `query ";"`, or false at once with #60105 while `PQTRANS_ACTIVE` |
| `VStart`, `VCheck`, `VEnd` | `#verify!` and `#connect!` |
| `RStart`, `CancelStep`, `RReset`, `RConfigure`, `RConfigured`, `RRestore`, `RLoop`, `RSet`, `RFinish` | `#reconnect!`: the `ConnectionFailed` of #60351, `cancel_query`, `PG::Connection#reset`, `configure_connection` with one query, and `restore_transactions` |
| `RRescued`, `REnsure` | the `rescue Exception` of `attempt_configure_connection` once its `disconnect!` returned, and the rescue of the design that keeps the transactions |
| `CancelStep`, `DFlags`, `DClose` | `#disconnect!`: `cancel_query`, the flags and `reset_transaction`, `PG::Connection#close` |
| `TaStart`, `TaRemove`, `TaMark`, `TaEnd` | `#throw_away!`: `pool.remove`, the mark of the design, `disconnect!` |
| `RbInStart`, `RbInDrain`, `RbInCheck`, `RbInPop` | `rollback_transaction` of a savepoint: with change A `cancel_any_running_query` and `discard_results`, then `rollback_to_savepoint(name) if active?` |
| `RbOutStart`, `RbOutPop` | `RealTransaction#rollback`: `cancel_any_running_query` and `ROLLBACK`, if `materialized?` |
| `Body`, `Tx1` to `Tx5`, `In1` to `In3` | a request: one statement, or a transaction block with a statement, maybe a block with `requires_new: true` and a statement, maybe another statement, and `commit_transaction` |
| `AppRaise`, `AfterRollback` | `within_new_transaction`: its `rescue Exception`, its `ensure` for a thread being killed, `throw_away!`, and an application that rescues the exception inside the block and goes on |
| `Checkout`, `BgWait`, `Release` | `#checkout` (`clean!`, `try_to_queue_for_background_connection`) and `#checkin` |
| `Preconnect`, `KeepAlive`, `Return`, `Reap`, `Reap2`, `Flush`, `Dropped` | the reaper: `#preconnect`, `#keep_alive`, `#reap` with `reset!`, `#flush` |
| `ServerLock`, `ServerFinish`, `ServerKill`, `Stall` | the server: a write takes the row's lock, a statement ends, a backend is terminated, and the server stops answering new connections and cancel requests |

| Invariant | Meaning |
|---|---|
| `NoWaitOutsideTx`, `NoWaitInTx` | nothing waits for an abandoned statement to end, outside a transaction block and inside one |
| `NoCheckoutBehindAbandoned`, `NoCheckoutBehindStall` | no checkout waits, in a pool that has room, for a connection whose maintenance waits for an abandoned statement, or for a server that does not answer |
| `DisconnectNeverWaits` | `disconnect!` never waits for the server without a bound: a cancel with a deadline waits that long at most, and is not counted |
| `NoOrphan`, `BackendsBounded` | the server runs no statement of the application for a client that is gone, and has no more backends than the pool has connections |
| `OrphanNeverBlocks` | no statement waits for a lock such a backend holds |
| `CommitReachesTransaction` | the `COMMIT` of a transaction that sent statements goes to the connection that has it, never to a new one |
| `CommitMeansCommitted` | when a transaction block returns, what it wrote is committed, unless the application rescued a `StandardError` inside it |
| `RolledBackStaysOut` | what a block that raised wrote is never committed |
| `NoStrayTransaction`, `NoAutocommit` | a statement outside any transaction block runs outside any transaction, and one inside a block runs in one |
| `NoLeakedSocket` | no connection is dropped with its socket open to a backend that has not ended |
| `ThrownAwayIsRemoved` | the pool has no connection that refuses to connect (the second design) |
| `HolderOwns` | only the thread that owns a connection runs anything on it |

One client, one connection, one interrupt or kill, the four kinds of maintenance, unless the row says otherwise. The application may rescue the interrupt inside a transaction block, but not, unless the row says so, the one that left a reconnect which then called `disconnect!`. The `pool_` and `stalled_` configurations have two clients and two connections, one client that only checks out and in, a request that is one read, an interrupt and no kill, and `preconnect`, `keep_alive` and `flush` without `reap`.

| Configuration | Meaning | Result |
|---|---|---|
| `main` | `640e7706a24`: `CommitReachesTransaction`, `CommitMeansCommitted`, `RolledBackStaysOut`, `NoLeakedSocket`, `NoAutocommit`, `HolderOwns` | holds, 46,050 states |
| `main_waits`, `main_waits_in_tx`, `pool_main_starved` | the same, #60066 | `NoWaitOutsideTx`, `NoWaitInTx` and `NoCheckoutBehindAbandoned` violated in 28, 37 and 31 states |
| `main_orphan`, `main_backends`, `main_orphan_lock` | the same: `flush` closes an idle connection whose statement runs | `NoOrphan`, `BackendsBounded` and `OrphanNeverBlocks` violated in 32, 44 and 58 states |
| `main_begin` | the same | `NoStrayTransaction` violated in 45 states, see below |
| `main_lost_transactions`, `fixed_lost_transactions` | the application may also rescue the interrupt of a reconnect that failed, on main and with A to D | `NoAutocommit` violated in 46 states, see below |
| `main_lost_connection` | no interrupt: the server ends one backend, and the application may rescue a `StandardError` | `CommitReachesTransaction` violated in 63 states, see below |
| `stalled_main` | the server may stop answering | `NoCheckoutBehindStall` violated in 12 states: [rails/rails#58990](https://github.com/rails/rails/issues/58990) |
| `with_60105`, `pool_with_60105` | #60105 as it began (`9df8cafbd96e`, its first commit): `NoWaitOutsideTx`, `NoCheckoutBehindAbandoned`, `HolderOwns`, and with one client `NoAutocommit` | hold, 64,526 and 2,670,633 states |
| `with_60105_orphan`, `_backends`, `_orphan_lock`, `pool_with_60105_backends` | the same: each reconnect leaves the statement running | violated in 30, 36, 53 and 47 states |
| `with_60105_savepoint`, `_commit_elsewhere`, `_commit_lost`, `_begin`, `_leak`, `_waits_in_tx` | the same | `RolledBackStaysOut`, `CommitReachesTransaction`, `CommitMeansCommitted`, `NoStrayTransaction`, `NoLeakedSocket` and `NoWaitInTx` violated in 77, 66, 75, 45, 25 and 45 states, see below |
| `with_cancel`, `pool_with_cancel` | `9df8cafbd96e` with a cancel that always reaches the server: those of `with_60105`, and `BackendsBounded` and `OrphanNeverBlocks`; with two clients `NoOrphan` too, since they have no `reap` | hold, 30,786 and 939,605 states |
| `with_cancel_orphan`, `_leak`, `_savepoint`, `_commit_elsewhere`, `_commit_lost`, `_begin`, `_waits_in_tx` | the same | still violated, in 30, 25, 77, 66, 75, 45 and 45 states |
| `stalled_with_cancel`, `stalled_with_cancel_disconnect` | the same, and the server may stop answering | `NoCheckoutBehindStall` and `DisconnectNeverWaits` violated in 12 and 21 states |
| `trimmed`, `trimmed_two_interrupts`, `trimmed_lost_connection`, `pool_trimmed` | #60105 at `873ed8c533f6`, its fix with A, B and D and no cancel: the invariants of `main` and `NoWaitOutsideTx`; with two interrupts, or a backend the server ends and a rescued `StandardError`, those but `NoLeakedSocket` (and `CommitReachesTransaction` with two interrupts) | hold, 50,853, 732,563, 214,228 and 2,670,633 states |
| `trimmed_orphan`, `_backends`, `_orphan_lock`, `pool_trimmed_backends`, `trimmed_no_flush_orphan`, `_backends`, `_orphan_lock`, `main_no_flush` | the same: each reconnect leaves the statement running, with `flush` and without it; main without `flush` has no orphan | violated; `main_no_flush` holds, 25,708 states. See below |
| `trimmed_begin`, `trimmed_waits_in_tx`, `trimmed_without_d_leak` | the same: change C is not in it, the wait inside a transaction stays, and D is needed | `NoStrayTransaction`, `NoWaitInTx` and `NoLeakedSocket` violated |
| `trimmed_two_interrupts_commit`, `main_two_interrupts_commit` | a second interrupt inside the rescue that dirties the transaction | `CommitReachesTransaction` violated with #60105, and holds on main (653,823 states), see below |
| `with_60545`, `with_60545_two_interrupts`, `trimmed_with_60545`, `_two_interrupts`, `_lost_connection` | #60545 (change C) on main and on #60105: those invariants and `NoStrayTransaction` | hold, 40,047, 514,862, 46,112, 629,301 and 202,851 states |
| `fixed`, `fixed_blocking_cancel`, `pool_fixed` | #60105 at `6ad658931228`: A to D and the cancel in `reconnect` and `disconnect!`, bounded or blocking, on a server that answers: every invariant but `NoWaitInTx` | hold, 24,501, 24,501 and 939,605 states |
| `fixed_lost_connection`, `fixed_two_interrupts` | the same where the server ends a backend and the application may rescue a `StandardError`, and with two interrupts: every invariant but `NoWaitInTx` and `NoLeakedSocket` (and `CommitReachesTransaction` with two interrupts) | hold, 99,731 and 126,369 states |
| `stalled_fixed`, `pool_stalled_fixed`, `stalled_fixed_orphan`, `stalled_fixed_blocking_cancel`, `pool_stalled_fixed_checkout` | the same and the server may stop answering: the bounded cancel gives up | `DisconnectNeverWaits`, `BackendsBounded` and `OrphanNeverBlocks` hold (51,091 and 2,047,230 states); `NoOrphan` is violated; the blocking cancel violates `DisconnectNeverWaits`; `NoCheckoutBehindStall` stays violated |
| `fixed_late_cancel`, `fixed_skipped_cancel`, and each with `_orphan`, `_backends`, `_orphan_lock` | a bounded cancel that may give up on a server that answers too late, and no cancel at all (libpq ≥ 18 with pg < 1.6) | the other invariants hold (59,048 and 58,016 states); the three of the orphan are violated, as without the cancel |
| `fixed_waits_in_tx`, `fixed_lost_connection_leak`, `fixed_two_interrupts_leak`, `fixed_three_interrupts_begin` | what the changes leave | `NoWaitInTx`, `NoLeakedSocket` and, with three interrupts, `NoStrayTransaction` violated, see below |
| `main_failed_connect`, `fixed_thrown` | no interrupt: the server ends the connection being configured and the application rescues the error; and a block that rescues around an inner block whose rollback raised | `NoAutocommit` violated in 53 and 82 states, see below |
| `keep_transactions`, `_two_interrupts`, `_lost_connection`, `_failed_connect`, `_four_interrupts` | the first design, on `fixed`, where the application may rescue the interrupt of a failed reconnect: every invariant (but `NoLeakedSocket` and `CommitReachesTransaction` beyond one interrupt) | hold, 24,730, 128,236, 100,653, 12,770 and 201,267 states |
| `keep_transactions_unmasked`, `keep_transactions_thrown` | the same without the mask, and where the application also rescues around a block that threw the connection away | `NoAutocommit` violated in 29 and 82 states |
| `thrown_away`, `_two_interrupts`, `_lost_connection`, `_three_faults`, `_three_interrupts` | the second design, on `fixed`: every invariant, `NoLeakedSocket` and `ThrownAwayIsRemoved` with up to three interrupts | hold, 24,501, 122,713, 96,121, 428,362 and 438,173 states |
| `thrown_away_remove_first`, `_mark_last`, `_invalidate_only` | three shapes of it that do not hold | `NoLeakedSocket` violated in 52, 88 and 52 states |
| `fixed_all`, `fixed_all_two_interrupts`, `trimmed_all` | both designs, on `fixed` and on #60105 with #60545, where the application may rescue everything | hold, 97,045, 124,684 and 635,863 states |
| `without_a`, `without_b`, `without_c`, `without_d` | `fixed` without one of the four | `RolledBackStaysOut`, `CommitReachesTransaction`, `NoStrayTransaction` and `NoLeakedSocket` violated in 71, 66, 45 and 25 states |
| `cancel_on_reconnect_orphan`, `stalled_cancel_on_reconnect` | the cancel in `reconnect` only | `NoOrphan` violated in 32 states; `DisconnectNeverWaits` holds, 5,200,850 states |
| `mysql` | `Mysql2Adapter` and `TrilogyAdapter` as the request describes them: `NoWaitOutsideTx`, `NoWaitInTx`, `RolledBackStaysOut` and the checkouts | hold, 93,214 states |
| `mysql_orphan`, `_backends`, `_orphan_lock`, `_commit_elsewhere`, `_commit_lost`, `_begin`, `_leak` | the same | violated, as `with_60105` |

Every configuration was checked with TLC and with manyan, with the same result and, where it holds, the same number of states.

#### What #60105 fixes

On main the next use of the connection waits in `active?` or in `discard_results` for the abandoned statement (`main_waits`), and a checkout queues behind the `preconnect` that waits there (`pool_main_starved`). With #60105 neither happens, in every interleaving of `trimmed` and `pool_trimmed`. Not in the model: with a pinned connection `checkout` calls `verify` inside the pool's monitor, so on main every user of the pool waits, `pool.stat` included; #60105 fixes that too (`abandoned_query_test.rb`).

Because `active?` is now false on a live connection, the first commit of #60105 alone (`with_60105`) had three regressions, each fixed by a change the pull request has since taken:

- **A**, `with_60105_savepoint`: a block with `requires_new: true` that timed out was committed. `SavepointTransaction#rollback` is `rollback_to_savepoint(name) if active?`, so no `ROLLBACK TO SAVEPOINT` was sent while the statement ran. `PostgreSQLAdapter#rollback_savepoint_transaction` now calls `cancel_any_running_query` and `discard_results` first, as `exec_rollback_db_transaction` cancels.
- **B**, `with_60105_commit_elsewhere`, `with_60105_commit_lost`: the application rescues the timeout of a statement inside a transaction block, and the block returns. `commit_transaction` pops the transaction before it sends `COMMIT`, so `reconnect_can_restore_state?` saw an empty stack, `verify!` reconnected, and `COMMIT` succeeded on a connection that has no transaction. `main_lost_connection` is the same on main without an interrupt: the server ends the connection, the application rescues `ConnectionFailed` from its next statement, and `COMMIT` reconnects (`@needs_reconnect`) and returns; #60351's check is missed by one `@stack.pop`. `TransactionManager#restorable?` is now false while `commit_transaction` commits a transaction that is dirty, so the `COMMIT` goes to the old connection and raises.
- **D**, `with_60105_leak`: `reap` removes a connection when `active?` is false, on the assumption that it is dead, and nothing closed the socket of a live one. `reap` now calls `disconnect!` on a connection it removes.

`without_a`, `without_b` and `without_d` show each is needed. The shapes in the pull request are those of the model's switches: they differ from the diff this repository proposed in their comments only.

#### Open: #60105 leaves the abandoned statement running

#60105 reconnects with `PG::Connection#reset`, which closes the socket and leaves the statement running: one orphaned backend for each timeout (`trimmed_backends`, `pool_trimmed_backends`), whose lock the next statement waits for (`trimmed_orphan_lock`), and whose write lands after a later one. Main has orphans only where `flush` closes an idle connection whose statement still runs: without `flush` it has none (`main_no_flush` holds), and #60105 has them all the same (`trimmed_no_flush_orphan`, `_backends`, `_orphan_lock`). This is where #60105 is worse than main. On main the next request waits for the abandoned statement on its own connection; with #60105 it gets a new connection at once, and the old backend goes on, with its locks, until the statement ends. `statement_timeout` on the server bounds that; nothing in Rails does. Change D adds no orphan: before it `reap` dropped the adapter and the garbage collector closed the socket later, which leaves the same backend running.

#### The cancel that is held back

At `6ad658931228` #60105 had `cancel_query if query_in_progress?` before `reset` in `reconnect` and first thing in `disconnect!` (commit `a7181fafe072`); the pull request as it is now leaves it out. With pg 1.6 or later and libpq 17 or later it is a `PG::CancelConnection` with a deadline of one second; otherwise the blocking `PG::Connection#cancel`; and with libpq 18 or later and pg before 1.6, nothing.

- A cancel that reaches the server bounds the backends and keeps the lock from outliving the connection: `fixed`, `pool_fixed`, and `fixed_blocking_cancel` for the blocking one, hold `NoOrphan`, `BackendsBounded` and `OrphanNeverBlocks`.
- A bounded cancel that gives up leaves the orphan, as without it. On a server that stopped answering (`stalled_fixed`, `pool_stalled_fixed`) `NoOrphan` is violated and `BackendsBounded` still holds, since no new connection is made either. On a server that answers too late (`fixed_late_cancel`) all three are violated. Everything else holds in both.
- The bounded cancel never waits without a bound in `disconnect!`, which `ConnectionPool#disconnect` calls inside the pool's monitor: `DisconnectNeverWaits` holds in `stalled_fixed` and `pool_stalled_fixed`. It does wait up to its deadline there, which the model does not count. `stalled_server_test.rb` allows less than a second and fails on `6ad658931228`, where the `disconnect!` took 1.0 s and left the statement running.
- The blocking fallback waits for `connect_timeout`, which libpq does not bound by default, inside the monitor (`stalled_fixed_blocking_cancel`, `stalled_with_cancel_disconnect`).
- Skipped (`fixed_skipped_cancel`), it is the pull request without the cancel again: unbounded orphans. The rollbacks cancel nothing then either, and wait for the statement to end.
- An interrupt inside `cancel_query` either sent the request or did not (`Interrupted`): every configuration with two interrupts has it, and nothing more comes of it than of a cancel that gave up. Its `ensure` closes the cancel's own socket; an interrupt there leaves that socket to the garbage collector, which the model does not have.

#### Open, with #60105 only: a second interrupt keeps the transaction clean, and its `COMMIT` reconnects

`trimmed_two_interrupts_commit`: the first interrupt abandons a statement of a transaction that sent nothing else. The `rescue Exception` of `perform_sync_attempt` clears `@verified` and then calls `dirty_current_transaction`; a second interrupt between the two leaves the transaction clean. The application rescues it and the block returns. Change B looks at `dirty?`, so the `COMMIT` reconnects, succeeds on a connection that has no transaction, and the block returns with nothing committed. On main the `COMMIT` waits for the statement instead (`main_two_interrupts_commit` holds). It takes two interrupts, the second inside three lines of Ruby: `test_a_transaction_that_returns_after_two_interrupts_is_committed` puts it there by hand. No change was designed for it. Dirtying the transaction before the query is sent, instead of after, would close it, and changes which queries may be retried.

#### #60545: an interrupt between `BEGIN` and `@materialized = true`

`main_begin`, `trimmed_begin`, on main and with #60105: `RealTransaction#materialize!` sends `BEGIN` and then sets `@materialized`. An interrupt between the two, or while the reply is on its way on main, leaves a transaction on the server that `rollback` skips, since it is not `materialized?`. The connection goes back to the pool inside a transaction: the next request's statements run in it and are never committed, and its locks stay until something resets the connection. Change C, which is #60545: `materialize!` records that its `BEGIN` was sent, clears that when `BEGIN` raises a `StandardError` (`Unwind` of `mat`), and `rollback` and `commit` send their statement when either flag is set. It holds on main (`with_60545`) and on #60105 (`trimmed_with_60545`), with one interrupt and with two. With three it does not (`fixed_three_interrupts_begin`): one after `BEGIN`, one in the rollback, and one in `throw_away!` before it closes anything.

#### What the changes leave

`fixed_waits_in_tx`, `trimmed_waits_in_tx`: inside a transaction, after a rescued timeout, the next statement waits for the abandoned one, as on main. It cannot reconnect, and a cancel would abort the transaction. With change B the block then commits what it wrote, the abandoned statement included, if that statement succeeds. If it fails, PostgreSQL has aborted the transaction and answers the `COMMIT` with a rollback: the block returns and nothing is committed, as after any `StandardError` rescued inside a block. `CommitMeansCommitted` does not cover that: in the model an abandoned write fails only in a transaction that was aborted already.

#### Open: a block that rescues a failed connect goes on outside any transaction

`main_lost_transactions`, `main_failed_connect`, on main and with every change above: `reconnect!` fails while it connects for the first `BEGIN` of a block. Either an interrupt arrives, or, with no interrupt, the server ends the new connection while `configure_connection` runs and the retries are used up. The `rescue Exception` of `attempt_configure_connection` calls `disconnect!`, whose `reset_transaction` replaces the `TransactionManager`. An application that rescues the exception inside the block goes on with an adapter that has no transaction: its next statement is committed at once, and a rollback of the block undoes nothing (`test_a_block_that_rescues_an_interrupted_connect_stays_in_its_transaction`, `test_a_block_that_rescues_a_failed_connect_stays_in_its_transaction`). #60301 keeps the transactions across a retry of `reconnect!`, and the `disconnect!` after it drops them.

The design (`keep_transactions`, `designs.diff`): `reconnect!(restore_transactions: true)` remembers the `TransactionManager` it found, and a `rescue Exception` around `attempt_configure_connection` puts it back, sets `@needs_reconnect` and raises again. The next query of the block reconnects and restores the transactions, or raises if they cannot be restored. `@needs_reconnect` is there because the transactions may say `materialized?` of a socket that got no `BEGIN`: an interrupt can leave the `disconnect!` of the inner rescue before it closes anything. `NoAutocommit` holds with up to four interrupts (`keep_transactions_four_interrupts`), with a backend the server ends, and with no interrupt at all.

An interrupt can land inside the fix. The new rescue is two assignments, and an interrupt before the first loses the transactions again (`keep_transactions_unmasked`, 29 states). So the design defers interrupts around it, as `ThreadMonitor#synchronize` does around its `ensure`: `Thread.handle_interrupt(Object => :never)` outside, `:immediate` around `attempt_configure_connection`. An interrupt that arrives while the rescue runs is raised when the mask ends, in place of the exception on its way (`REnsure`), with the transactions back. `Object`, because `Exception` does not defer `Thread#kill`.

#### Open: a connection that was thrown away is connected again

`fixed_two_interrupts_leak`, `fixed_lost_connection_leak`, on main too: the rollback of an inner block raises, so `throw_away!` removes the connection from the pool and closes it. The exception goes on to the outer block, whose `ROLLBACK` connects the connection again, since the new `TransactionManager` is empty and so restorable. The pool does not have the connection any more, and nothing closes that socket (`test_a_connection_thrown_away_by_an_inner_block_is_not_connected_again`). An interrupt inside `throw_away!`, between `pool.remove` and `close`, does the same. And an application that rescues around the inner block goes on, on that connection, outside any transaction (`fixed_thrown`, `keep_transactions_thrown`).

The design (`thrown_away`, `designs.diff`): `throw_away!` marks the adapter, and `reconnect!` raises `ConnectionNotEstablished` for one that is marked. `rollback_db_transaction` already takes that for a rollback, so the outer block ends as before; a statement of an application that rescued raises it. The pinned connection is not marked: the pool keeps it after `remove`, and it has to connect again.

An interrupt can land inside this fix too, and no order of the three steps survives it. With `pool.remove`, the mark, `disconnect!`, an interrupt after the first leaves a connected connection that no pool has (`thrown_away_remove_first`). With `disconnect!`, `pool.remove`, the mark, one before the mark lets the outer rollback connect it again (`thrown_away_mark_last`). Invalidating the outer transactions instead of marking, so that their rollback sends nothing, does not cover the interrupt inside `throw_away!` either (`thrown_away_invalidate_only`). So `throw_away!` runs with interrupts deferred, all of it or none: `NoLeakedSocket` and `ThrownAwayIsRemoved` hold with up to three interrupts or kills (`thrown_away_three_interrupts`, `thrown_away_three_faults`). The cost is that `disconnect!` cannot be interrupted there: with the cancel back it waits up to that cancel's deadline.

`fixed_all`, `fixed_all_two_interrupts` and `trimmed_all` have both designs, and an application that rescues everything.

#### `Mysql2Adapter` and `TrilogyAdapter`

`mysql` takes the request's description as given: `active?` is false at once on a connection with a statement in flight, and nothing waits. Everything that follows from "`active?` is false on a live connection" carries over: the orphans, the `COMMIT` on a new connection, the open socket after `reap`. `mysql_begin` too. `RolledBackStaysOut` holds only because the model has a statement on such a connection raise. None of it was run against a MySQL server.

#### The Ruby tests

`abandoned_query_test.rb`, `interrupted_transaction_test.rb` and `stalled_server_test.rb` run against a real PostgreSQL server, named by libpq's environment, with `postgresql_helper.rb`. Give them a server nothing else uses: they drop and create a table, terminate their own backends, and `stalled_server_test.rb` stops the whole server with `SIGSTOP` for a moment. They assert what should hold, so they fail where the finding exists:

| Test | `640e7706a24` | #60545 | #60105 | both | `6ad658931228` | both and `designs.diff` |
|---|---|---|---|---|---|---|
| the next query, the preconnect, the pinned checkout | fail | fail | pass | pass | pass | pass |
| `flush` leaves the query running | fails | fails | fails | fails | passes | fails |
| backends after three timeouts, the abandoned `UPDATE` that lands last | pass | pass | fail | fail | pass | fail |
| `reap` and the open socket | fails (it waits) | fails | passes | passes | passes | passes |
| the savepoint block committed, the block that returns uncommitted | pass | pass | pass | pass | pass | pass |
| the block that returns uncommitted after two interrupts | passes | passes | fails | fails | fails | fails |
| the connection lost inside a transaction | fails | fails | passes | passes | passes | passes |
| the interrupt after `BEGIN` | fails | passes | fails | passes | passes | passes |
| the interrupt during `BEGIN` | fails | passes | passes | passes | passes | passes |
| the rescued interrupt of a connect, the rescued failure of one, the connection thrown away and connected again | fail | fail | fail | fail | fail | pass |
| a checkout behind a preconnect the server does not answer | fails | fails | fails | fails | fails | fails |
| `disconnect!` and the cancel the server does not answer | passes | passes | passes | passes | fails (it waits 1 s) | passes |

Each column was run three times, with the same result. The columns are `640e7706a24`, #60545 at `43a7a6a8d835`, #60105 at `873ed8c533f6`, the two together (#60545 picked onto #60105), #60105 at `6ad658931228` (A to D and the bounded cancel), and the two together with `designs.diff`, which is in no pull request.

Rails' own tests were run on PostgreSQL, with Rails' own test helper and the gems of this repository's runner, on #60105, on #60545, on the two together and on those with `designs.diff`: `transactions_test.rb`, `adapter_test.rb`, `connection_pool_test.rb`, `reaper_test.rb`, `connection_management_test.rb`, `disconnected_test.rb`, `transaction_callbacks_test.rb`, `transaction_isolation_test.rb`, `standalone_connection_test.rb` and the PostgreSQL adapter's `connection_test.rb`, `transaction_test.rb`, `transaction_nested_test.rb`, `interrupted_query_test.rb` and `interrupted_transaction_test.rb`. They pass (578 runs with both), with one exception: with `designs.diff` the two tests #60545 adds to `transaction_test.rb` raise `ConnectionNotEstablished`. Their interrupt fires again inside the rollback, so the connection is thrown away, and the test then uses that connection, which on the other trees connects again. They pass once the interrupt fires only once. `ractor_connection_handling_test.rb` runs nothing on Ruby 3.4, so the proxy adapter of the Ractor handler was not run, and `designs.diff` does not cover it: its `throw_away!` marks the proxy and not the connection behind it.

Not modelled: how long a cancel with a deadline waits (it gives up or it does not), an abandoned statement that fails by itself (a duplicate key), a checkout that connects a replacement while `flush` or `reap` still holds the connection it removed (the model keeps that slot until the socket is closed, so `BackendsBounded` does not count the overlap), which connections `preconnect` and `keep_alive` may pick (`allow_preconnect`, the age of `@last_activity`: here any idle one), `begin_transaction(_lazy: false)`, `with_raw_connection` where it differs from a `QueryIntent` (its `ensure` dirties the transaction on a kill too), `connection_retries` and `retry_deadline` (in `Adapter.tla`; an interrupt does not go through `attempt_retry`), a transaction that restarts its parent, more than two levels, a cancel request that arrives once the statement has ended, an interrupt of the reaper, or of a client inside `checkout` (`checkout_and_verify` removes a connection before it disconnects it, as `throw_away!` does, and `reap` and `flush` do the same from the reaper's thread), the lease that `remove` and `checkin` clear as steps of their own, an interrupt that arrives while another exception unwinds outside the three rescue clauses that are steps, the pinned connection (which `throw_away!` leaves in the pool) and `lock_thread`, the proxy adapter of the Ractor handler, the group operations, a fiber scheduler, `raw_connection` used directly, the pipeline of async queries, `reset!` as more than its effect, and a server that stops answering and comes back. Timeouts have no clock.

### `active_support/parallelization`

The shutdown of `ActiveSupport::Testing::Parallelization`, the process executor of parallel tests, as of rails/rails `e98e4d81f5f6`. "Current main" below means that commit. It has [#59730](https://github.com/rails/rails/pull/59730), and [#60320](https://github.com/rails/rails/pull/60320), [#60323](https://github.com/rails/rails/pull/60323), [#60331](https://github.com/rails/rails/pull/60331) and [#60363](https://github.com/rails/rails/pull/60363), the fixes for five findings of this model. The parent process runs a DRb server, two forked workers take three tests from it and record their results on it, and `Parallelization#shutdown` waits for them. A worker process may die between any two of its steps, as with a kill, a segfault or `exit!`.

One step of a worker is one DRb call with the Ruby before it. One step of the parent is one pass of a loop of the shutdown, or one write of a registration. A `report_worker_error` is two steps: the worker sends it, and a thread of the DRb server runs it. The worker waits for the answer before its next step, unless the call raised in the worker (`ReportFails`): then the server may still run it at any later time. A `start_worker` or `stop_worker` is two steps or three: the worker sends it, and a thread of the DRb server runs it in the parent, one step for each map it writes. `remove_dead_workers` is one step for each map too. The fixes of [#57052](https://github.com/rails/rails/pull/57052), #59730 and #60320 are constants of the model: `TRUE` is the code as it is, and `FALSE` in a `before_*` configuration replays the bug. The fix of #60323 is `ExitStatus`: `"all"` is the code as it is, and `"none"` replays the bug. The fix of #60331 is `Registers`: `"fork"` is the code as it is, and `"worker"` replays the bug. The fix of #60363 is `StopEnds`: `"reports_swallows"` is the code as it is, `"no"` replays the bug, and its other values are the designs the fix was chosen from. `SetupRescues` is a design that is not in rails/rails: `"std"` is the code as it is.

| Model action | Ruby |
|---|---|
| `Fork`, `Register`, `Register2` | `Parallelization#start`: `Worker#start` forks a worker, and with #60331 `@queue_server.start_worker` registers it with the pid `fork` returned, before the next fork. `Register2` is the second write of the two-map variant |
| `Remove2` | before #60331, the second delete of `Server#remove_dead_workers`, from `@worker_pids`, after the one from `@active_workers` |
| `Start`, `Stop`, `Exit` | `Worker#start`: the worker sends `@queue.start_worker`, sends `@queue.stop_worker` in its `ensure`, and the process ends. With #60363 a worker that stopped early sends no `stop_worker` |
| `Serve` | `Server#start_worker` and `Server#stop_worker`, run by a thread of the DRb server: with #60331 one write to `@worker_pids`, before it a write to `@active_workers` and then one to `@worker_pids` |
| `Interrupt` | with `EarlyStop`: an `Interrupt` in the worker, `Server#interrupt`, which clears and closes the queues, and the worker goes to its `ensure` |
| `Leave` | with `EarlyStop`: any other exception that leaves `work_from_queue`, between two tests or in a test, and sends the worker to its `ensure` while the queues are open. `"run"` is an exception, which ended the process with a non-zero status before #60363, and `"run_exit"` is an `exit` in a test. With #60363 the worker rescues both |
| `ServeFlag` | with the designs of `StopEnds` that are not in rails/rails: the write of `@worker_died` in `Server#stop_worker`, a step of its own before or after the delete |
| `Take`, `TakeNil` | `Server#pop` with `RoundRobinDistributor#take`, or `RoundRobinWorkStealingDistributor` with `Stealing` |
| `Record` | `Worker#perform_job` and `Server#record` |
| `Teardown`, `TeardownRaises`, `Report` | `Worker#run_cleanup`, the `parallelize_teardown` hooks, and with #59730 `Worker#report_cleanup_error`, which sends `@queue.report_worker_error`. With #60363 a worker that stopped early sends a second one in the `ensure`, for the exception it rescued |
| `ReportRaises`, `ServeLate` | with `ReportFails`: `Worker#report_cleanup_error` raises, since the error could not cross DRb as it was or as a `RuntimeError`, or the connection was lost. The `ensure` around it still runs, and the process ends with a non-zero status. The server may have got the call all the same, and then runs it at any later time, also after `record_worker_errors` |
| `ServeReport` | `Server#report_worker_error`, run by a thread of the DRb server: it writes `@worker_errors` even when the worker has died or been reaped since it sent the call |
| `Crash` | the worker process dies |
| `Sweep` | the start of `Parallelization#shutdown`: `waitpid(pid, WNOHANG)` for every worker, with #60323 through `Server#reap_worker`, which keeps its exit status, and `Server#remove_dead_workers`, which with #60320 sets `@worker_died` |
| `Drain` | `Server#shutdown`: `while @distributor.pending? && !@worker_died`, then `@distributor.close` |
| `Reap`, `FailInFlight` | `Server#reap_dead_workers` in `#wait_for_active_workers`, and with #60320 in the first loop of `Server#shutdown` too, with #60323 through `Server#reap_worker`; then the tests still in flight are failed with "result not reported" |
| `Join` | the end of `Parallelization#shutdown`: `waitpid(pid)` for every worker, with #60323 through `Server#reap_worker` and then `report_failed_exit` for each, which reports a non-zero exit status as a teardown error; and with #59730 `Server#record_worker_errors` |
| `queue`, `closed` | the queues of the distributor, and whether it is closed |
| `pids`, `active` | `@worker_pids`, and `@active_workers`, which #60331 removed: a worker is active while `@worker_pids` has a pid for it |
| `call`, `late`, `preg`, `rm` | the `start_worker`, `stop_worker` or `report_worker_error` a worker sent, until the server has run it; the workers with a `report_worker_error` that raised in the worker and that the server may still run; how far `Parallelization#start` is with registering each worker; the dead workers `remove_dead_workers` has still to delete from `@worker_pids` |
| `inflight`, `werr`, `died` | `@in_flight`, `@worker_errors`, `@worker_died` |
| `sx`, `early` | the workers that keep an exception of `parallelize_setup` in `@setup_exception`; and those that went to their `ensure` before `pop` returned `nil`, not by an `Interrupt`, which Ruby has as the exception in flight |
| `res`, `recorded` | what the reporter was given: a result for each test, and the teardown errors |
| `reaped`, `seen` | the workers a `waitpid` already returned, and those whose non-zero exit status the parent kept. Before #60323 it kept none |

| Property | Meaning |
|---|---|
| `Accounted` | a worker that did not exit cleanly, or whose teardown raised, fails the run |
| `AllReported` | every test has a result at the end |
| `NoLateResult` | once the server has failed the tests in flight, no worker is running a test |
| `NoSilentSkip` | a run in which a test has no result fails. Not for a run with an `Interrupt`, which clears the queues |
| `EarlyFails` | a worker that left its tests early fails the run, whatever its exit status |
| `EarlyReported` | a worker that left its tests early and exited with a status of zero has its report recorded: nothing else says that it left |
| `ReportedOnce` | a worker that left its tests early fails the run once, by its report or by its exit status, not by both. It is for runs in which nothing else goes wrong |
| `SetupReported` | a worker whose `parallelize_setup` raised an exception it kept fails the run |
| `StopsEarlyOrClosed` | a worker is in its `ensure` before the queues are closed only when it left early or after an `Interrupt`, which closes them: the designs with a `stop_worker` rely on it |
| `NeverActiveAfterStop` | the server does not have a worker as active once it has run its `stop_worker`. It does not hold, and is here to show that the model reaches that state |
| `DrainEnds`, `WaitEnds`, `ShutdownEnds` | temporal properties: the first loop of `Server#shutdown` ends, the second ends, and the shutdown ends. They assume that a process that can take a step takes it; a process is not bound to die, to be interrupted or to leave its tests |

#### Current main

| Configuration | Meaning | Result |
|---|---|---|
| `main`, `stealing` | no fault, without and with work stealing, every property | holds, 232 and 548 states |
| `teardown_raises`, `teardown_raises_stealing` | a teardown may raise a `StandardError` or any other exception, every property | holds, 522 and 908 states |
| `crash`, `crash_stealing` | a worker may die at any step, also before `start_worker`, and a teardown may raise any exception: `Accounted`, `NoLateResult` and `ShutdownEnds` | holds, 3,462 and 5,433 states |
| `interrupt`, `interrupt_stealing` | the same, and a worker may get an `Interrupt` before `start_worker`, between two tests or in a test | holds, 143,327 and 281,988 states |
| `early_stop`, `early_stop_stealing` | a worker may die at any step, also once its report has returned, and may stop early: a `parallelize_setup` hook raises an exception that is not a `StandardError` or calls `exit`, an exception leaves `work_from_queue` between two tests or in a test, or a test calls `exit`. A hook may raise a `StandardError` and a teardown anything. `Accounted`, `NoLateResult`, `StopsEarlyOrClosed`, `EarlyFails`, `NoSilentSkip`, `EarlyReported` and `ShutdownEnds` | holds, 347,772 and 1,087,204 states |
| `early_stop_interrupt`, `early_stop_interrupt_stealing` | every early stop and an `Interrupt` in a worker, a report may raise, and a worker may die before its teardown: the same without `NoSilentSkip` | holds, 73,117 and 147,014 states |
| `early_stop_once`, `early_stop_once_stealing` | every early stop, no worker dies, a hook or a teardown may raise a `StandardError`: `ReportedOnce`, `EarlyReported` and `ShutdownEnds` | holds, 49,581 and 160,143 states |
| `early_stop_report_fails`, `early_stop_report_fails_stealing` | `early_stop` with `ReportFails`: a `report_worker_error` may raise in the worker, whether or not the server runs it, and then or later. With work stealing a worker may die only while it reports or once it has, and no teardown or hook raises a `StandardError`. The properties of `early_stop` | holds, 830,008 and 84,370 states |
| `report_fails`, `report_fails_stealing` | no early stop: a teardown may raise anything, its report may raise, and a worker may die at any step: `Accounted`, `NoLateResult` and `ShutdownEnds` | holds, 23,196 and 86,212 states |
| `crash_skips` | a worker may die at any step and a teardown may raise: `NoSilentSkip` only | holds, 3,462 states |
| `setup_unreported` | a `parallelize_setup` hook may raise a `StandardError`, no work stealing: `SetupReported` only | holds, 796 states |

With work stealing and every fault of `early_stop_report_fails` at once the properties hold too, in 2,590,974 states, checked once with manyan and not in `bin/check` for its size.

#### Open on current main

| Configuration | Meaning | Result |
|---|---|---|
| `setup_unreported_stealing` | a `parallelize_setup` hook may raise a `StandardError`, with work stealing: `SetupReported` only | violated in 29 states, see below |
| `crash_unreported` | a worker may die at any step, `AllReported` only | violated in 11 states, see below |

#### What the code allows by design, and variants of it

| Configuration | Meaning | Result |
|---|---|---|
| `registers_after_stop` | a worker may get an `Interrupt`, `NeverActiveAfterStop` only | violated in 7 states: the model reaches a worker registered after it stopped |
| `two_maps`, `two_maps_stealing` | #60331 with `@active_workers` kept beside `@worker_pids` (`Registers = "fork_two_maps"`), a worker may get an `Interrupt`, no worker dies: `Accounted`, `NoLateResult` and `ShutdownEnds` | `ShutdownEnds` violated |
| `two_maps_crash`, `two_maps_crash_stealing` | the same variant, a worker may die at any step, none stops early | `ShutdownEnds` violated |
| `early_stop_no_exit_status` | #60363 without the exit status of #60323 (`ExitStatus = "none"`): a worker may leave `work_from_queue` with an exception, and its report may raise. `EarlyFails` only | violated: see below |
| `exit_status_at_join` | #60323 with the exit status kept only at the blocking `waitpid` at the end of the shutdown (`ExitStatus = "join"`), a worker may die at any step: `Accounted` only | violated in 11 states |
| `records_early` | #59730 with the teardown errors recorded at the end of `Server#shutdown`, on the code before #60331, `Accounted` only | violated in 33 states |

`registers_after_stop` and `two_maps` are about the one thing #60331 added that the design this model had checked did not have. The model used to register a worker in the same step as its fork. In Ruby `Parallelization#start` registers it after `fork` has returned, while the worker runs: the worker may have called `start_worker` or `stop_worker`, or died, before the parent's write. The model now has that write as its own step, `Register`, which may come after any step of the worker.

With two maps that order hangs the shutdown, as the review of #60331 found. In the trace of `two_maps` the parent has forked `w2` and not registered it yet when an `Interrupt` sends both workers to their `ensure`. The server runs the `stop_worker` of `w2` and has deleted it from `@active_workers`, not yet from `@worker_pids`. The parent then registers `w2` in both maps, and the server finishes `stop_worker`: `w2` is active and has no pid. `reap_dead_workers` looks at the pids of `@worker_pids`, so nothing ever removes it, and `wait_for_active_workers` waits forever. The two maps hang without an early stop too (`two_maps_crash`): `w2` sends `start_worker` and dies, and the server runs that call between the two deletes of `remove_dead_workers` for it. The call writes both maps, the second delete takes the pid away, and `w2` is again active with no pid. Before #60331 that order did no harm, since a worker the reap could find had been through `start_worker` already.

With the single map of #60331 every order of the two writes leaves the worker either without a pid, or with the pid of a process that has exited or is about to. `registers_after_stop` shows that the second case is reached: the parent registers `w1` after the server ran its `stop_worker`, and the server has an active worker that will never call `stop_worker` again. `interrupt` and `interrupt_stealing` check that it does no harm: the worker's process ends, `reap_dead_workers` finds its pid in the first loop or the second, and the shutdown ends with every dead worker accounted for. That is the case `server_test.rb` of #60331 tests on the server alone. A worker that stopped but whose process never ends would be waited for forever; before #60331 it was only at the blocking `waitpid` at the end. The model leaves out a worker that hangs.

`exit_status_at_join` shows why #60323 keeps the status wherever it reaps a worker: looking at it only at the blocking `waitpid` at the end of the shutdown misses the workers the sweep at its start and `reap_dead_workers` had already reaped. Their `waitpid` raises `ECHILD` there, and the status is gone.

`records_early` shows what the order in #59730 was for. Before #60331 a worker that had not called `start_worker` yet was not active, so the server could find no active worker while that worker had still to run its teardown. Errors recorded at that point missed the one it reported later. #59730 records them after the blocking `waitpid`. With #60331 the worker is active from its fork, and the model no longer finds a trace for the early order.

`early_stop_no_exit_status` shows what #60363 leans on. A worker that stopped early and reported it exits with a status of zero, so its report is the only thing that fails the run. The worker waits for the answer of that call, so a status of zero means the server has written the error, and `record_worker_errors` runs after the blocking `waitpid` of every worker (`EarlyReported`). A report that raises in the worker ends the process with a non-zero status, and the exit status kept by #60323 fails the run. Without #60323 nothing would: in the trace both workers leave `work_from_queue`, the report of each raises, they exit with that exception, and the shutdown ends with no result and no error.

#### Open: with work stealing, a worker whose `parallelize_setup` raised may record no result

`setup_unreported_stealing`: a `StandardError` of a `parallelize_setup` hook is kept in `@setup_exception` and added to every result that worker records. With work stealing the other workers may take all of its tests while its hook runs, and it records none: the run passes with a broken setup. `setup_unreported_test.rb` shows it with a hook that raises once the other worker has run every test. Without work stealing the worker has tests of its own when there are at least as many tests as workers, and the model, where each worker has one, finds no trace (`setup_unreported`).

#### The designs #60363 was chosen from

Five designs for the two hangs replayed below as `before_60363`, checked before the fix was written. [#60363](https://github.com/rails/rails/pull/60363) took `reports_no_stop` and rescues the exception where the design raised it again, which is `reports_swallows`, the code as it is. The others are not in rails/rails. Each new Ruby step is its own action: the DRb call a worker sends, each write of the server thread that runs it, and each reap. The report of an early stop is a call of its own after the one for a teardown error, and the server may run it after the worker has died. Each has a configuration without and with work stealing.

| Configuration | Meaning | Result |
|---|---|---|
| `rescues_setup`, `rescues_setup_stealing` | `SetupRescues = "all"`: `Worker#start` rescues every exception of `after_fork` but an `Interrupt`, keeps it and goes on to its tests. A worker may die at any step or get an `Interrupt`, a hook may raise anything or `exit`, and without work stealing a teardown may raise too: `Accounted`, `NoLateResult`, `StopsEarlyOrClosed`, `EarlyFails`, `ShutdownEnds` | holds, 562,604 and 245,916 states |
| `rescues_setup_silent`, `rescues_setup_silent_stealing` | the same design, no fault but such a hook: `SetupReported` only | holds without work stealing; violated with it, as `setup_unreported_stealing` is |
| `rescues_setup_early`, `rescues_setup_early_stealing` | the same design, a worker may leave `work_from_queue`: `DrainEnds` only | violated: it does nothing for the early stops of `before_60363_early_stop` |
| `stop_inactive`, `stop_inactive_stealing` | `StopEnds = "inactive"`: the first loop also ends when the server has no active worker. A hook may raise, `ShutdownEnds` only | violated without work stealing: the other worker is alive, idle, and active |
| `stop_any`, `stop_any_stealing`, `stop_any_interrupt`, `stop_any_interrupt_stealing` | `StopEnds = "any"`: `Server#stop_worker` sets `@worker_died` after its delete, for every worker. Every early stop, and a worker may die at any step (`stop_any`) or die before its teardown or get an `Interrupt` (`_interrupt`): `Accounted`, `NoLateResult`, `StopsEarlyOrClosed`, `ShutdownEnds` | holds |
| `stop_any_silent`, `stop_any_silent_stealing` | the same design, a hook may `exit`: `NoSilentSkip` only | violated in 23 states: the shutdown ends, and the run passes without the tests |
| `stop_reports*` | `StopEnds = "reports"`: a worker that leaves early reports the exception with `report_worker_error`, and then says so in `stop_worker`, which only then sets `@worker_died`, and deletes in a second step | holds |
| `stop_reports_late*` | the same with the delete before the write of `@worker_died` | holds |
| `stop_reports_no_stop*` | `StopEnds = "reports_no_stop"`: such a worker reports the exception, raises it again and does not call `stop_worker`. The server changes nothing: it reaps the worker as one that died | holds |
| `stop_reports_no_stop_twice` | the same design, every early stop and no other fault: `ReportedOnce` only | violated: the exception fails the run as the report and as the exit status of the worker. #60363 rescues it for that (`early_stop_once`) |

Each of the three `stop_reports` designs has six configurations. `_main` and `_main_stealing` have no fault and check every property, with the same 232 and 548 states as `main` and `stealing`: the design changes nothing there. The plain one and `_stealing` have every early stop but an `Interrupt`, and a worker that may die at any step; without work stealing a hook may also raise a `StandardError` and a teardown anything. `_interrupt` and `_interrupt_stealing` add an `Interrupt` in a worker, and a worker may die before its teardown only. They check `Accounted`, `NoLateResult`, `StopsEarlyOrClosed`, `EarlyFails` and `ShutdownEnds`, and the first two `NoSilentSkip` too. The configurations with every fault at once, without and with work stealing, hold as well, and are not in `bin/check` for their size: 2.2 and 7.0 million states for `reports`, 2.4 and 7.7 for `reports_late`, 1.5 and 4.8 for `reports_no_stop`, checked once with manyan.

What the model says about each:

- **`rescues_setup` fixes the hook and nothing else.** The exception becomes a failure of every result of that worker, as a `StandardError` is today, which is the best report of the three for a hook. The hang of `before_60363_early_stop` stays, and with work stealing the worker may record nothing (`rescues_setup_silent_stealing`). Rescuing `SystemExit` also turns an `exit` in a hook into failed tests.
- **`stop_inactive` does not fix it** without work stealing: one living worker keeps the loop waiting.
- **`stop_any` ends the shutdown and loses the report.** It needs no change in the worker: a `stop_worker` the first loop sees is always an early one (`StopsEarlyOrClosed`), and one after the loop sets a flag nobody reads any more. But an early stop with a status of zero then passes the run without its tests.
- **The three `reports` designs hold in every order of their steps**, so the order of the two writes in `stop_worker` does not matter. What they need is the report *before* the worker is gone from `@worker_pids`, which `record_worker_errors` after the blocking `waitpid` of #59730 gives for free.
- **`reports_no_stop` is the smallest**, and the one recommended to the rails project, as it was then, with `raise` in the `rescue`: it changes `Worker#start` alone and adds no state to the server. It leans on what #60320, #60323 and #60331 built: a worker registered from its fork that exits without `stop_worker` is reaped as a dead one, in the first loop or the second.

```ruby
          rescue Interrupt
            @queue.interrupt
          rescue Exception => stopped_early
            raise
          ensure
            set_process_title("(stopping)")

            begin
              run_cleanup
            rescue => error
              report_cleanup_error(error)
            ensure
              if stopped_early
                # The server would wait forever for the tests left in the
                # queue of a worker that stopped. Report why, and let the
                # server find this worker as one that died.
                report_cleanup_error(stopped_early)
              else
                @queue.stop_worker(@id)
              end
            end
          end
```

In Ruby, on `922c7b9d65e5` with each design applied: `after_fork_raises_test.rb` and the three hangs of `early_stop_test.rb`, as they were then, no longer time out with `stop_any`, `reports` and `reports_no_stop`; with `rescues_setup` the first no longer does and the second still does. The other three Ruby tests here and `parallelization_test.rb`, `server_test.rb`, `test_distributor_test.rb` and `thread_pool_executor_test.rb` of rails/rails pass with all four. With `reports_no_stop` a `LoadError` in a hook is reported twice, as the exception and as the exit status of the worker; an `exit` once, as `SystemExit`.

One test of rails/rails fails about once in 60 runs with and without the designs: "shutdown runs the tests of living workers when another worker dies with work stealing" expects worker 0 to die, and worker 1 dies when it steals `test_dies` first. A hook that delays worker 0 makes it fail every time.

What these checks leave out, beyond the list at the end of this section: an exception between the `fork` and `start_worker`, or raised by `start_worker` itself, which the model has in one step with the hook; an exception in the `rescue Interrupt` clause, when `@queue.interrupt` fails, which no design here sees as an early stop; a second exception or a signal while the worker is in its `ensure`; a `report_worker_error` that fails twice, which the model has as a worker that dies there; a `report_worker_error` the server runs after `record_worker_errors`, for a worker that died once it had sent it, which the model has and where the exit status of that worker fails the run, not the report; `at_exit` handlers of the worker, which run after its `ensure`; `@worker_errors` as a list, where the model has a set, so a worker that reports two errors is one entry; and the reporter, where the model only says that the run fails.

#### Open: the tests left in a dead worker's queue get no result

`crash_unreported`: #60320 closes the distributor and leaves the tests in a dead worker's queue there. Without work stealing no living worker takes them, and nothing fails them. The tests of #60320 assert that, so it is a choice: the test the worker died in is failed as not reported, and the run fails by it. A worker that dies between two tests has none in flight; since #60323 its exit status fails the run, still without results for the tests it never ran.

#### Replayed: a worker that stops early left the shutdown waiting forever

`before_60363`: `Worker#start` rescues a `StandardError` of the `parallelize_setup` hooks and adds it to every result of that worker. An exception that is neither a `StandardError` nor an `Interrupt` goes past it: a `LoadError`, a `NotImplementedError` or a failed assertion (`Minitest::Assertion`). Before #60363 the worker ran its `ensure`, called `stop_worker` and exited with that exception. To the server it stopped; it did not die. `@worker_died` stayed false, and the first loop of `Server#shutdown` waited forever for the tests in that worker's queue. In the trace both workers raise in their hooks, stop and exit, and every test waits in its queue; one such worker is enough, as the Ruby test shows. With work stealing it took every worker raising that way (`before_60363_stealing`). It was not new in #60331: before it the server forgot the worker the same way. With #60331 the shutdown ended when the parent happened to register the worker after its `stop_worker`, since the reap then found the pid; the usual order is the other one. An `exit` in the hook hung the shutdown the same way. The model found it when it got a worker that stops before the queues are closed, which it needed to check #60331.

`before_60363_early_stop`: the hook is one case of something wider, which the model found once it asked what else reaches the `ensure` of `Worker#start` while the queues are open. `Worker#start` rescued an `Interrupt` around `work_from_queue`, and nothing else. Any other exception that left it did what the `LoadError` of the hook did: the worker ran its teardown, called `stop_worker` and exited, the server knew of no worker that died, and the first loop of `Server#shutdown` waited forever for the tests left in the queue of that worker. Minitest passes `NoMemoryError`, `SignalException` and `SystemExit` through, so an `exit` in a test, a `SIGTERM` sent to a worker and a `NoMemoryError` in a test all do it, and so does an exception of `Server#record` or `Server#pop`, such as a reporter that raises. With work stealing it took every worker leaving that way (`before_60363_early_stop_stealing`).

`before_60363_silent`: when the shutdown did end after an `exit` in a hook, because the parent registered the worker after its `stop_worker` and reaped it as a dead one, the run passed without the tests of that worker: the status was zero, and nothing was in flight. The model reaches it in 21 states, and 23 with work stealing (`before_60363_silent_stealing`). It is the `exit(0)` that #60323 accepted for a teardown hook, but here tests were skipped. A fix for the hang makes this the usual outcome unless it also reports the early stop, which is why `stop_any` above is not enough.

[#60363](https://github.com/rails/rails/pull/60363) rescues every exception but an `Interrupt` around the loop of `Worker#start`. In the `ensure`, after the teardown, a worker that stopped early reports the exception with `report_cleanup_error` and does not call `stop_worker`: the server still has its pid, reaps it as a worker that died, which ends the first loop (#60320, #60331), and `record_worker_errors` records the report as a failed result (#59730). That is `StopEnds = "reports_swallows"`. It is `reports_no_stop`, the smallest of the designs above, with one change: the exception is rescued, not raised again, so the process ends with a status of zero and the exception fails the run once (`early_stop_once`), where the design had it a second time as "worker exited unexpectedly" (`stop_reports_no_stop_twice`).

The model checked that change before the merge, since with a status of zero the report is the only thing that says the worker left:

- **The report is recorded** (`EarlyReported`). `report_worker_error` is a DRb call the worker waits for, so the process ends with a status of zero only once the server has written the error, and `record_worker_errors` runs after the blocking `waitpid` of every worker. A report the server runs after `record_worker_errors` is lost, and the model has it: it is one whose worker died after sending it, or one that raised in the worker, and both end the process with a non-zero status, which #60323 keeps.
- **A report that raises fails the run by the exit status** (`early_stop_report_fails`). `report_cleanup_error` tries twice, the second time with a `RuntimeError`. When both raise, the exception leaves the `ensure` and ends the process with a non-zero status. It leans on #60323 there (`early_stop_no_exit_status`).
- **With work stealing** a worker that stopped early may have recorded no result, and no other worker either. `record_worker_errors` then has no reporter and raises, which the model has as a failed run like any other. A living worker may take the tests of the one that stopped, and the run fails all the same (`EarlyFails`), so no run passes with a test that has no result (`NoSilentSkip`).
- **An `Interrupt` keeps its own path**: its `rescue` comes first, `stopped_early` stays `nil`, and the worker calls `stop_worker` (`early_stop_interrupt`).
- **Nothing else changes**: with no early stop the model has the states it had (`main`, `crash`, `interrupt`).

`after_fork_raises_test.rb` and `early_stop_test.rb` replay it: a `LoadError` in a hook without and with work stealing, an `exit` and a `SIGTERM` in a test, a reporter that raises in `record`, every worker leaving with work stealing, and a report that raises. In each the shutdown ends, the exception is reported once as a failed result of that worker, or raised when there is no reporter, and the workers exit with a status of zero, or of one when the report raised. They pass on `e98e4d81f5f6` and fail on `a157e4977455`, its first parent, where the shutdown waits forever.

What this check leaves out, beyond the list at the end of this section: an exception in the `rescue Interrupt` clause, when `@queue.interrupt` fails, which is not an early stop to #60363 either, so the worker calls `stop_worker` with the queues open; a second exception or a signal while the worker is in its `ensure`, between the teardown and the report or between the report and the end of the process, other than a death of the process; a `report_worker_error` that raises the first time and returns the second, which the model has as one that returns; one that hangs; the server writing the error and the answer never reaching a worker that then exits with a status of zero, which DRb does not do, since a lost answer raises; `at_exit` handlers of the worker, which run after its `ensure` and may change its exit status; `@worker_errors` as a list, where the model has a set, so a worker that reports two errors is one entry; and the reporter, where the model only says that the run fails, be it by a failed result or by the `RuntimeError` of `record_worker_errors` without a reporter.

#### Replayed: a worker that dies before `start_worker` left the shutdown waiting forever

`before_60331`: #60320 ends the first loop of `Server#shutdown` once `remove_dead_workers` has removed a dead worker. It removed only workers that had called `start_worker`, the first DRb call a worker makes after the fork. A worker that died before that was reaped by the sweep at the start of `Parallelization#shutdown` and forgotten: `@worker_died` stayed false, and the loop waited forever for the tests in its queue, as it did for every dead worker before #60320. In the trace `w1` dies before `start_worker`, `w2` starts and runs its own test, and `t1` and `t3` wait in the queue of `w1`. With work stealing it took every worker dying that way (`before_60331_stealing`). [#60331](https://github.com/rails/rails/pull/60331) has `Parallelization#start` register each worker with the pid `fork` returns, so the server knows the worker from its fork, and it drops `@active_workers` (`Registers = "fork"`). This model had checked registering at fork as a design, in one step with the fork; the single map came from the review, see `two_maps` above.

`before_60331_late`: since #60320 the first loop could end while a queue still had tests for a worker that had not called `start_worker` yet. In the trace `w1` starts and dies, the sweep finds it, and the loop ends. With no active worker left, the server fails the tests in flight, and `Parallelization#shutdown` goes on to its blocking `waitpid`. Only then does `w2` start and take its test from the closed queue. A result it recorded still reached the reporter, but if `w2` died in the test, nothing failed that test; since #60323 its exit status failed the run. With #60331 `w2` is active from its fork, so the server waits for it and fails its test as not reported.

`unregistered_worker_test.rb` replays the three: a kill before `start_worker` without and with work stealing, and a worker that waits before `start_worker` and dies in its test. It passes on `922c7b9d65e5` and fails on `170f00632f82`, the first parent of the merge: there the first two wait forever, and the test of the late worker has no result.

#### Replayed: a worker that fails in its teardown without a `StandardError` left the run passing

`before_60323`: #59730 reports what `parallelize_teardown` raises with `rescue => error`, which is a `StandardError`. A failed assertion in the hook (`Minitest::Assertion`), a `NotImplementedError` or any other exception goes past it: the worker calls `stop_worker` and exits with that exception. A worker process can also die while it is idle or in its teardown, by `exit!` or a kill. Nothing looked at the exit status of a worker, so the run was reported as passed. A worker that died while it ran a test was accounted for, since that test is failed as not reported. One that died between two tests was not, and since #60320 the shutdown ends there instead of waiting forever, so the run passed without the tests left in its queue. In the trace `w1` starts and dies while idle, the sweep reaps it and the first loop ends, and `w2` dies before `start_worker`: the shutdown ends with no result and no error. [#60323](https://github.com/rails/rails/pull/60323) reaps every worker through `Server#reap_worker`, which keeps its exit status: in the sweep at the start of `Parallelization#shutdown`, in `reap_dead_workers` and in the blocking `waitpid` at the end. After that last one it reports each non-zero status as a teardown error, which `record_worker_errors` of #59730 records as a failed `parallelize_teardown` result. That is `ExitStatus = "all"`, which the model checked as a design before: there a kept status fails the run as it is kept, which comes to the same at the end of the shutdown, where `Accounted` is checked. An `exit(0)` in a teardown hook still passes, as accepted in rails/rails: it ends the worker as one that succeeded, and the model leaves it out. `teardown_silent_test.rb` replays three cases, a failed assertion, a `NotImplementedError` and an `exit!` in the hook: each fails the run on `da433622f540`, and passed on `a086b0e5cda8`, the parent of the fix.

#### Replayed: shutdown waits forever for the tests of a worker that died

`before_60320`: the first loop of `Server#shutdown` waited until the queues were empty, and did not look for dead workers; #57052 added that to the second loop only. A worker that died while its own queue still had a test left the shutdown waiting forever. With work stealing another worker takes those tests, and the wait was forever only once every worker was dead (`before_60320_stealing`). [#60320](https://github.com/rails/rails/pull/60320) reaps in the first loop too, and ends it once a worker has died (`DrainReaps`): the distributor is closed, and the living workers still take what is left in their own queues, or in every queue with work stealing. Both configurations leave out a worker that dies before `start_worker`, which #60320 did not cover (`before_60331`). `dead_worker_pending_test.rb` replays it: it fails on `2a50fce994f9`, the parent of the fix, where the shutdown waits forever.

#### Replayed: a worker that dies during the shutdown leaves it waiting forever

`before_57052`: the queues are empty and closed, and `wait_for_active_workers` waits until every worker has called `stop_worker`. A worker that died never does. Only the sweep at the start of `Parallelization#shutdown` looked for dead workers, so one that died after it was waited for forever. [#57052](https://github.com/rails/rails/pull/57052) reaps in the loop.

#### Replayed: a teardown that raises leaves the run passing

`before_59730`: `parallelize_teardown` raises in a worker. `run_cleanup` and `stop_worker` were two lines of one `ensure`, so the worker ended before `stop_worker` and reported nothing. The server reaped it, and the run was reported as passed. The model finds this only because `TeardownRaises` says so: there is no interleaving in it, and the configuration is here to guard the fix, not as something the model found.

The Ruby tests were run against `e98e4d81f5f6` and `a157e4977455`, with a stand-in for `abstract_unit`, not through `bin/test`. All six pass on `e98e4d81f5f6`. Five assert the fixes: `teardown_silent_test.rb` fails on `a086b0e5cda8`, `dead_worker_pending_test.rb` on `2a50fce994f9`, where the shutdown waits forever, `unregistered_worker_test.rb` on `170f00632f82`, and `after_fork_raises_test.rb` and `early_stop_test.rb` on `a157e4977455`. `setup_unreported_test.rb` asserts a hazard, so it passes while that exists. The replays of #57052, #59730, #60320, #60331 and #60363 also have tests in rails/rails, in `activesupport/test/parallelization_test.rb`.

Not modelled yet: an `Interrupt` in the parent, in `Parallelization#start` between a fork and its registration or in `Server#shutdown` (its `rescue Interrupt` path), one in a worker's teardown, and one while a worker waits for the answer of a DRb call (a worker takes its next step only once the server has run its `start_worker` or `stop_worker`); a DRb call other than `report_worker_error` that fails (a result that cannot be marshalled, a connection that is lost, a `start_worker` or `stop_worker` that never reaches the server), beyond the exception it raises in the worker, which is an early stop; a `fork` that raises; tests that arrive while workers run (every test is queued before the first step here, and the shutdown starts once `Parallelization#start` has returned); what `record_worker_errors` does in a run in which no result was recorded, where it has no reporter and raises: the model has such a run as one that fails; the parent's own teardown hooks and `DRb.stop_service`; the thread executor, which has no server and no registration; and a worker that hangs without dying.

### `action_cable/pubsub`

The pub/sub of Action Cable with the Redis, the PostgreSQL and the async subscription adapters, as of rails/rails `6b44454ea38`: `SubscriberMap::Async`, the `Listener` of the Redis adapter and of the PostgreSQL one, and the confirmation of a channel that streams. "Current main" below means that commit. It has the four pull requests the model was written with: [#59751](https://github.com/rails/rails/pull/59751), which sends a subscription's confirmation once, [#59969](https://github.com/rails/rails/pull/59969), which runs the changes of the async subscriber map in order, [#59023](https://github.com/rails/rails/pull/59023), which keeps the confirmations of the Redis listener right across a reconnect, and [#59043](https://github.com/rails/rails/pull/59043), which restarts a dead listener with its subscriptions and has the listener never give up. It also has [#60422](https://github.com/rails/rails/pull/60422), which closes the windows of the listener that the model found, and the two fixes around `Server#restart`: [#60441](https://github.com/rails/rails/pull/60441), after which a listener that was shut down stays that way, and [#60442](https://github.com/rails/rails/pull/60442), which shuts the adapter down before the executor. Then came [#60450](https://github.com/rails/rails/pull/60450), after which a subscriber added once the Redis listener was shut down is not confirmed, then [#60472](https://github.com/rails/rails/pull/60472), which gives the PostgreSQL listener the stopped state and the guard of the Redis one, and the last is [#60480](https://github.com/rails/rails/pull/60480), after which a subscriber whose `add_channel` raised is forgotten, so that the next subscriber of the channel adds it again. Every finding of the model is fixed and replayed, and nothing is open. The order of broadcasts is documented behaviour, and that the PostgreSQL listener does not reconnect is what the code does, and so is what an `add_channel` that raises once the backend has the channel leaves. Two subscriptions, each on a connection of its own, subscribe to a channel that calls `stream_from` once; they may be rejected or unsubscribe. The listener's connection to Redis may drop, Redis may be unreachable for a while, and the adapter may be shut down.

One step of the model is one critical section, or one read or write that the Ruby does outside any lock. Every `add_subscriber`, `remove_subscriber` and confirmation callback is a task of the "streamer" executor, a pool of up to ten threads that keeps no order between its tasks: posting a task is one step, and each critical section of the task is another. A task that waits for `@subscription_lock` keeps `@sync`, as in Ruby. `ensure_confirmation_sent` is four steps: the decrement, the read of the counter, the test of the flag, and the transmit with the write of the flag. Redis is the set of channels the listener's connection is subscribed to and the queue of what it has still to read from it, with one acknowledgement for each `SUBSCRIBE`, and one for an `UNSUBSCRIBE` that leaves no subscription.

The merged pull requests are constants of the model, `TRUE` for the code as it is, and `FALSE` in the configurations that replay the bug each fixed: `ClaimsConfirmation` is #59751, `OrdersMap` is #59969, `MergesCallbacks` is #59023, and #59043 is two, one for each of its commits: `RestartResubscribes` and `KeepsReconnecting`. #60422 is three, `ConnectsLocked = "sync"`, `LocksCallbacks` and `Stops = "flag"`, whose other values are the code before it and the designs it was chosen from. `Races` is the set of unlocked windows of the listener's thread that other threads may enter before #60422; the configurations that replay it name the ones they allow, so that each finding has a configuration with nothing else in it. `ShutdownAnytime` lets a shutdown start while tasks are queued or running, and lets clients subscribe and leave after it. #60441 is `StaysStopped = "channel"`; `"no"` is the code before it, and `"listener"` the design it was chosen from. #60442 is `Restart = "adapter"`: `Restart` says that the shutdown is the one of `Server#restart`, which shuts the executor down too, after the adapter with `"adapter"`, before it with `"executor"`, the code before #60442, and `"no"` is `Listener#shutdown` alone. Every configuration of current main with the Redis adapter and a shutdown has `Restart = "adapter"`. #60450 is `Forgets = {"guard"}`, for the Redis adapter: `{}` is the code before it, and `"drop"` and `"clear"` the design it was not. #60472 is `PgStops = {"listener", "guard"}`, for the PostgreSQL adapter: `{}` is the code before it, and `"adapter"` with `"guard"` the design it was not. Every configuration of current main with the PostgreSQL adapter has it. #60480 is `OnRaise = {"forget", "rescue", "reraise", "pop"}`, and `AddFails` is how `add_channel` may raise: `{}` is the code before it, `{"forget", "rescue"}` its first commit, and `"close"` with `"reads_once"` the design it was not. Every configuration of current main has it.

The PostgreSQL adapter is a third value of `Adapter` in the same module. It shares the channel, the executor's tasks, `SubscriberMap` and its `@sync`, the shutdown of the executor and every property with the Redis adapter, and its connection is the same variables: the channels it listens to, and the notifications it has still to read. Its own part is four variables, `@listener` of the adapter and who holds its `@mutex`, the listener's `@queue` and what its thread popped, and fourteen actions. The Redis adapter's configurations have the states they had.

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
| `Listen`, `ListenNew`, `ListenPublish` | `PostgreSQL#listener`, which `subscribe` calls in the worker: the read of `@listener` without a lock; when it is `nil`, `@listener ||= Listener.new` under the adapter's `@mutex`, where before #60472 `Listener.new` started the thread; and the write of `@listener`, which the thread may run before |
| `PLock`, `PushChannel`, `PushDone` | the PostgreSQL `Listener#add_channel` and `#remove_channel`, under the `@sync` of their caller: since #60472, under the listener's `@lock`, they return if `@stopping` is set, and `add_channel` starts the thread if there is none (`PLock`); a push to `@queue`, under that lock since #60472, and the task leaving `@sync`, which the thread may pop before |
| `PConnect`, `PPop`, `PExec`, `PPost` | the thread of the PostgreSQL `Listener`: `with_subscriptions_connection`, which makes a connection of its own with `connection_pool.new_connection`, not one the pool counts; `until @queue.empty?` with `@queue.pop(true)`; `LISTEN` or `UNLISTEN`; and `@executor.post(&callback)` after a `LISTEN`. `:shutdown` throws, and the `ensure` disconnects |
| `PTimeout`, `PNotify`, `PBroadcast`, `PMsgPost`, `PFail` | `wait_for_notify(1)`: it returns after a second, and the thread looks at the queue again; it yields a notification, which the thread then has whatever becomes of the connection, and `SubscriberMap#broadcast` copies the subscribers under `@sync` and posts as with Redis; or it raises on a connection that dropped, which nothing rescues |
| `PShutdown`, `PStop`, `PPush`, and `SWait` | `PostgreSQL#shutdown`: since #60472 `listener.shutdown`, which makes a listener under `@mutex` if there is none, one without a thread; before it `@listener.shutdown if @listener`, read without a lock, since [#57702](https://github.com/rails/rails/pull/57702) without making one. `Listener#shutdown`: since #60472, under `@lock`, `@stopping = true` and the read of `@thread`, returning without one (`PStop`); `@queue.push([:shutdown])` and `Thread.pass while thread.alive?` |
| `XShutdown` | `Server#restart` shuts the "streamer" executor down, since #60442 once the adapter's shutdown has returned. It still runs the tasks it has, and rejects a post: `SerializedExecution` then runs an `add_subscriber` or a `remove_subscriber` in the caller, which is a task of the model all the same, and a post of the listener raises `RejectedExecutionError` |
| `Drop`, `Restore`, `Publish` | the listener's connection drops, with or without Redis becoming unreachable; Redis is back; `Server#broadcast` |
| `map`, `sync` | `SubscriberMap` `@subscribers`, and who holds `@sync` |
| `cbs`, `wc`, `client`, `slock`, `attempt`, `stopping`, `woken` | `Listener` `@subscribe_callbacks`, `@when_connected`, whether `@subscribed_client` is set, who holds `@subscription_lock`, `@reconnect_attempt`, `@stopping`, and whether a broadcast of `@stopped` woke the listener |
| `spc`, `sgen`, `lost`, `xdown` | where `Listener#shutdown` is, the thread it joins, whether Redis never answered its `UNSUBSCRIBE`, and whether the executor was shut down |
| `cnt`, `sflag`, `claimed`, `rej` | `Channel::Base` `@defer_subscription_confirmation_counter`, `@subscription_confirmation_sent`, `@subscription_confirmation_claimed` (since #59751), `@reject_subscription` |
| `rsub`, `acks`, `connok`, `up` | Redis: the channels the listener's connection is subscribed to, what it has still to read, whether it is open, whether Redis can be reached |
| `pgl`, `pmx`, `pq`, `pcur` | `PostgreSQL` `@listener` is set, who holds its `@mutex`, the listener's `@queue`, and what its thread popped from it or was notified of |
| `conf`, `recv` | what each client was sent: the number of `confirm_subscription`, and the broadcasts in order |

The wait on `@stopped` is three steps, at the granularity of Ruby's `ConditionVariable`: the read of `@stopping` and the start of the wait, which leaves `@subscription_lock`, are one step under the lock; the wake-up may come at any step after it, for a broadcast, at the end of the delay or for no reason; and the thread takes the lock back before it leaves it. A broadcast wakes only a thread that is waiting, so one that comes before the wait starts is lost, and only the read under the lock covers it. The model has no time: the delay is not modelled, and a delay of 0, which the first attempt of the default schedule has, skips the wait.

What must happen in the end is checked as an invariant of the states in which nothing is left to run (`Quiet`), and `Settles` says that such a state is reached.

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

#### Current main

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
| `pg_main`, `pg_two_streams` | the PostgreSQL adapter, two subscriptions to one stream, and to two: `ConfirmedOnce`, `NoLeak`, `Tracked`, `Confirmed`, `Listening`, `NoIdleChannel`, `NoCrash` | holds, 5,575 and 9,985 states |
| `pg_leaves` | the same with rejections, unsubscribes and a broadcast | holds, 301,624 states |
| `pg_shutdown` | the PostgreSQL adapter may be shut down once no task is left, and nothing subscribes after it: those, and `ShutdownEnds`, `StaysShutDown`, `NoSubscriptionLeft`, `NoSubscribeAfterShutdown`, `NoConfirmationAfterShutdown` | holds, 5,882 states |
| `pg_shutdown_then_subscribe`, `pg_no_confirmation_after_shutdown` | two streams and one, a shutdown at any moment and subscribes after it, no drop: the properties of `pg_shutdown` | holds, 38,470 and 29,650 states |
| `pg_leaves_shutdown` | the same with rejections and unsubscribes, one stream | holds, 212,704 states |
| `pg_quiet_shutdown` | one stream, unsubscribes and a broadcast, and a shutdown once no task is left: the same | holds, 136,970 states |
| `pg_shutdown_anytime`, `pg_settles` | two streams, unsubscribes, and a shutdown at any moment with subscribes after it: `ConfirmedOnce`, `NoLeak`, `Tracked`, `ShutdownEnds`; and `Settles` and `ShutdownReturns` | holds, 180,877 states |
| `thread_raises`, `thread_raises_two_streams` | `Thread.new` may raise in `add_channel`, a drop, one stream and two: every property of `main`, `ConfirmedListens` and `FailedForgotten` | holds, 44,254 and 79,108 states |
| `thread_raises_drops` | two streams, two drops and an outage: the same | holds, 392,857 states |
| `thread_raises_shutdown` | one stream, a shutdown of `Server#restart` at any moment, subscribes after it, a drop: the properties of `no_confirmation_after_shutdown`, and `ConfirmedOnce`, `ConfirmedListens`, `FailedForgotten` | holds, 296,580 states |
| `subscribe_drop_rescued` | two streams and a drop, nothing else raises: the properties of `thread_raises`, and `AllConfirmed` | holds, 74,317 states |
| `subscribe_timeout` | three subscriptions to two streams, the write of a SUBSCRIBE may time out on a connection that stays open, no drop: the properties of `thread_raises` | holds, 309,013 states |
| `subscribe_timeout_drop` | the same with two subscriptions to two streams and a drop | holds, 81,985 states |
| `raises_leaves`, `raises_shutdown`, `raises_settles` | a timeout and a `Thread.new` that raises, with rejections, unsubscribes, a drop and an outage; with two streams and a shutdown at any moment, as `thread_raises_shutdown`; and in `settles`: their properties | holds, 649,663, 520,863 and 700,353 states |
| `pg_thread_raises`, `pg_thread_raises_leaves`, `pg_thread_raises_shutdown` | the PostgreSQL adapter, `Thread.new` may raise: the properties of `pg_main`, `pg_leaves` and `pg_no_confirmation_after_shutdown`, and `ConfirmedListens` and `FailedForgotten` | holds, 6,574, 345,618 and 33,430 states |
| `broadcast_order`, `async_broadcast_order` | one subscription and two broadcasts, Redis and async: `InOrder` | violated in 26 and 11 states, documented behaviour, see below |

What the code does, which no fix here changes:

| Configuration | Meaning | Result |
|---|---|---|
| `pg_drop` | the PostgreSQL adapter, no shutdown, the listener's connection may drop: `NoCrash` | violated in 11 states |
| `raises_after` | three subscriptions to two streams, `add_channel` may raise once Redis was sent the SUBSCRIBE, which no code path does: `ConfirmedListens` | violated in 41 states |
| `pg_raises_after` | the same with the PostgreSQL adapter, once the listener's queue has the `LISTEN`, and two subscriptions to one stream | violated in 21 states |
| `raises_after_idle` | the same as `raises_after`: `NoIdleChannel` | violated in 41 states |

What the code allows, and the design #60450 was not too:

| Configuration | Meaning | Result |
|---|---|---|
| `sent_after_shutdown` | two streams, a shutdown at any moment, no drop: `NothingSentAfterShutdown` | violated in 27 states |
| `sent_after_shutdown_one_stream` | the same with one stream, where `add_subscriber` calls the callback itself | violated in 21 states |
| `fix_forgets_sent_late` | the same with that design | violated in 21 states |

Each replay below has its configuration, with the switch of its pull request off, and the configurations above hold with it on.

| Configuration | Meaning | Result |
|---|---|---|
| `before_59751` | the code before [#59751](https://github.com/rails/rails/pull/59751), one subscription, nothing else: `ConfirmedOnce` | violated in 20 states |
| `before_59969`, `before_59969_async` | the code before [#59969](https://github.com/rails/rails/pull/59969), one subscription that rejects and then streams, Redis and async: `NoLeak` | violated in 15 and 6 states |
| `before_59969_unsubscribe` | the same, one subscription that unsubscribes | violated in 20 states |
| `before_59023` | the code before [#59023](https://github.com/rails/rails/pull/59023), unsubscribes and a drop, none while the listener waits to reconnect: `Confirmed` | violated in 37 states |
| `before_59023_in_backoff` | the same, an unsubscribe may run while the listener waits to reconnect | violated in 37 states |
| `before_59043` | the code before [#59043](https://github.com/rails/rails/pull/59043), two streams, Redis may be unreachable: `Listening` | violated in 33 states |
| `before_59043_gives_up` | the same, one stream: `StaysListening` | violated in 16 states |
| `before_59043_shutdown_after_drop` | the same, one subscription, a drop and a shutdown: `ShutdownEnds` | violated in 29 states |
| `before_60422_when_connected` | the code before [#60422](https://github.com/rails/rails/pull/60422), one subscription, `Races = {"when_connected"}`: `Listening` | violated in 11 states |
| `before_60422_when_connected_unsubscribe` | the same with an unsubscribe: `NoIdleChannel` | violated in 23 states |
| `before_60422_sentinel` | two streams, an unsubscribe, `Races = {"when_connected"}`: `StaysListening` | violated in 18 states |
| `before_60422_callbacks` | `Races = {"callbacks"}`, unsubscribes: `Confirmed` | violated in 35 states |
| `before_60422_shutdown_during_reconnect` | one subscription, a drop and a shutdown: `NoCrash` | violated in 25 states |
| `before_60422_shutdown_while_connecting` | one subscription, `Races = {"when_connected"}` and a shutdown, no drop: `NoCrash` | violated in 14 states |
| `before_60422_shutdown_then_subscribe` | two streams, a shutdown at any moment, no drop: `ShutdownEnds` | violated in 45 states |
| `before_60441` | the code before [#60441](https://github.com/rails/rails/pull/60441), two streams, a shutdown at any moment, no drop: `StaysShutDown` | violated in 5 states |
| `before_60441_subscription`, `before_60441_subscribe` | the same: `NoSubscriptionLeft`, and `NoSubscribeAfterShutdown` | violated in 11 states each |
| `before_60441_restart` | the same with the order of #60442: `NoCrash` | violated in 18 states |
| `before_60442` | the code before [#60442](https://github.com/rails/rails/pull/60442), `Restart = "executor"`, a shutdown once no task is left, no drop: `NoCrash` | violated in 17 states |
| `before_60442_shutdown_anytime` | the same with two streams and a shutdown at any moment | violated in 17 states |
| `before_60450` | the code before [#60450](https://github.com/rails/rails/pull/60450), one stream, a shutdown at any moment and subscribes after it, no drop: `NoConfirmationAfterShutdown` | violated in 12 states |
| `before_60472` | the code before [#60472](https://github.com/rails/rails/pull/60472), the PostgreSQL adapter, two streams, a shutdown at any moment and subscribes after it, no drop: `StaysShutDown` | violated in 4 states |
| `before_60472_subscribe` | the same: `NoSubscribeAfterShutdown` | violated in 11 states |
| `before_60472_confirmation` | the same with one stream: `NoConfirmationAfterShutdown` | violated in 17 states |
| `before_60472_restart` | the same with two streams: `NoCrash` | violated in 13 states |
| `before_60480` | the code before [#60480](https://github.com/rails/rails/pull/60480), two subscriptions to one stream, `Thread.new` may raise in `add_channel`: `ConfirmedListens` | violated in 16 states |
| `before_60480_pg` | the same with the PostgreSQL adapter | violated in 20 states |
| `before_60480_timeout` | three subscriptions to two streams, the write of a SUBSCRIBE may time out on a connection that stays open: `ConfirmedListens` | violated in 41 states |

#### What the code does: the PostgreSQL listener does not reconnect

`pg_drop`: the PostgreSQL listener rescues nothing. When its connection drops, `wait_for_notify`, or the next `LISTEN`, raises `PG::ConnectionBad` in a thread with `abort_on_exception`, so it is raised in the main thread, and the thread ends. Nothing starts another: the adapter keeps the dead listener, no broadcast arrives, a subscriber of a new channel is never confirmed, and one of a channel that still has a subscriber is confirmed at once. Eleven states, and no shutdown; seven before #60472, whose thread starts in the first `add_channel`, a few steps later than in `Listener.new`. Measured once on `68048325dc1` with `pg_terminate_backend`: the main thread got `PG::ConnectionBad`, the thread was dead, a new channel was not confirmed and the old one was. A connection that cannot be made when the listener starts ends it the same way. This is not an interleaving, and the Redis adapter's answer to it was three pull requests (#59043, #60422, and #59023 for the confirmations): a reconnect for PostgreSQL is a feature, and the configuration stays as what the model says about the code as it is. #60472 changes nothing here: `listen` is as it was, and a thread that ends is not replaced, since `add_channel` starts one only when `@thread` is `nil`.

#### Replayed: an add_channel that raised left its subscriber

`SubscriberMap#add_subscriber` appends the subscriber to `@subscribers[channel]` and then calls `add_channel` for a channel that was not there. Before #60480, when `add_channel` raised, the entry stayed. The executor drops the exception. The next subscriber of the channel found it in `@subscribers`, skipped `add_channel` and called its success callback: it was confirmed, and nothing had subscribed to the channel, so it was sent no broadcast, until every subscriber of the channel in the process was gone. `before_60480` is that in 16 states, with the one failure that reaches no connection, a `Thread.new` that raises `ThreadError` when `ensure_listener_running` starts the first thread; `before_60480_pg` is the same with the PostgreSQL listener, which since #60472 starts its thread in `add_channel` too. The first test of `add_channel_raises_test.rb` replays it on `SubscriberMap` itself.

The Redis listener had a second way to it: a SUBSCRIBE whose write times out (`before_60480_timeout`, 41 states). `RedisClient::WriteTimeoutError` is a `ConnectionError`, but the socket is still open after it: `RedisClient::PubSub#call` closes nothing, and the listener's `next_event` goes on waiting. Nothing reconnects, so nothing sends the channel, and the next subscriber is confirmed at once. The second test of `add_channel_raises_test.rb` replays it.

Two constants model it. `AddFails` is how `add_channel` may raise, besides the `ConnectionError` of a write to a connection that dropped, which the model always had: `"thread"`, before anything is done; `"timeout"`, the write of the SUBSCRIBE raises `WriteTimeoutError`, which is a `ConnectionError`, on a connection that stays open, so Redis is sent nothing and the listener's read does not raise; and `"after"`, it raises once Redis was sent the SUBSCRIBE, or the PostgreSQL listener's queue has the `LISTEN`. `OnRaise` is #60480 and the designs it was chosen from, and `{}` is the code before it. An `add_channel` that raises is two more steps of its task: it leaves `@subscription_lock` (`Raises`), and then `add_subscriber` and `@sync` (`Unwind`), where a design's rescue runs.

A `ConnectionError` from a connection that really dropped was not a finding, and every configuration with drops always had it: the subscriber stays in `@subscribers` and its callback in `@subscribe_callbacks`, the listener's read raises too, and its `resubscribe` sends the channel and confirms both.

[#60480](https://github.com/rails/rails/pull/60480), merged as `6b44454ea38`, is `OnRaise = {"forget", "rescue", "reraise", "pop"}`, in two commits. The first, `68f77d78568`, is `{"forget", "rescue"}`. `"forget"`: `add_subscriber` rescues `Exception` around `add_channel`, deletes the channel from `@subscribers` under `@sync`, and raises again. `"rescue"`: the Redis `Listener#add_channel` rescues `RedisClient::ConnectionError` from the SUBSCRIBE it writes when there is a client, and returns; a SUBSCRIBE queued in `@when_connected` raises in the listener's thread as before, which reconnects. The second, `682527797cf`, is the design the model had checked for the timeout that the first left: `"reraise"`, `add_channel` rescues `RedisClient::TimeoutError` before that, and raises it again, so the map half forgets the subscriber; and `"pop"`, it first takes its callback back out of `@subscribe_callbacks`, under `@subscription_lock`, and deletes the entry if it is empty. Any other exception leaves the callback. The backports to 8-1-stable and 8-0-stable have the `SubscriberMap` part alone, `"forget"`; the model is of main, whose Redis listener they do not have, and checks neither.

Every configuration of current main has it, and those of `Thread.new` and of a timeout above hold: with drops, an outage, rejections, unsubscribes, a shutdown at any moment and `Settles`. So #60480 closes the finding and composes with the stopped state of #60441, the guard of #60450, the locks and the flag of #60422 and the order of #59969. The subscriber whose write timed out is lost, as with any `add_channel` that raises: it is not confirmed and not subscribed, and the next subscriber of the channel adds it. The map half alone is enough for the PostgreSQL adapter, whose `add_channel` only starts the thread and pushes to a queue: `Thread.new` is all that can raise there, before the push.

#60480 needs each of its parts:

| Configuration | Meaning | Result |
|---|---|---|
| `forget_alone` | `"forget"` without `"rescue"`, two streams and a drop: `AllConfirmed` | violated in 44 states |
| `forget_alone_stale` | the same with three subscriptions: `ConfirmedListens` | violated in 66 states |
| `rescue_alone` | `"rescue"` without `"forget"`, `Thread.new` may raise: `ConfirmedListens` | violated in 16 states |
| `timeout_rescued` | the first commit, `{"forget", "rescue"}`, the configuration `subscribe_timeout`: `ConfirmedListens` | violated in 40 states |
| `timeout_rescued_unconfirmed` | the same with two subscriptions: `AllConfirmed` | violated in 31 states |
| `reraise_no_pop` | `"reraise"` without `"pop"`, the same as `timeout_rescued`: `ConfirmedListens` | violated in 48 states |

Without the rescue, the delete would make the harmless `ConnectionError` of a dropped connection a loss: the subscriber is gone from `@subscribers`, `resubscribe` does not send its channel, and it is never confirmed (`forget_alone`); and its callback is still in `@subscribe_callbacks`, where the next subscriber's acknowledgement runs it, so it is confirmed although it is not in `@subscribers` (`forget_alone_stale`). With the first commit alone, the rescue treats a timeout as a dropped connection: the subscriber stays in `@subscribers` and is never confirmed (`timeout_rescued_unconfirmed`), and the next subscriber of the channel is confirmed at once, with no subscription in Redis (`timeout_rescued`), as before #60480. Without the pop, the callback stays and the next subscriber's acknowledgement confirms the one the map forgot (`reraise_no_pop`).

**The design it was not.** `"close"`: the rescue also closes the client and forgets it, `@subscribed_client.close; @subscribed_client = nil`, under `@subscription_lock`. The listener's read then raises `ConnectionError` ("stream closed in another thread", measured with redis-client 0.31.0 against a Redis server), it resets, reconnects and subscribes again to every channel of `@subscribers`, and the subscriber is confirmed: no subscriber is lost (`AllConfirmed`). But it is not safe with redis-client as it is. `RedisClient::PubSub#next_event` tests `raw_connection` and then calls `raw_connection.read`, two reads without a lock, and `close` writes `nil` to it: a listener between the two calls `read` on `nil`, and `NoMethodError` is not rescued, so the thread ends with it, in the main thread too (`fix_close_crash`, 19 states; the exception was measured by closing the client between the two reads). `"reads_once"` is a `next_event` that reads its connection once, which redis-client does not have, and the design holds only with it.

| Configuration | Meaning | Result |
|---|---|---|
| `fix_close_crash` | `"close"`, the configuration `subscribe_timeout`: `NoCrash` | violated in 19 states |
| `fix_close` | `"close"` and `"reads_once"`, the same: the properties of `thread_raises`, and `AllConfirmed` | holds, 697,849 states |
| `fix_close_drop` | the same with two subscriptions to two streams, a timeout and a drop | holds, 112,234 states |
| `fix_close_leaves`, `fix_close_shutdown`, `fix_close_settles` | `"close"` and `"reads_once"` in `raises_leaves`, `raises_shutdown` and `raises_settles` | holds, 761,144, 683,754 and 826,860 states |

Both designs were applied to the pull request at `916be9b77f5` in a clone before it was merged: the second test of `add_channel_raises_test.rb` passed with each, three runs. With `"close"`, `subscription_adapter/redis_test.rb` of the pull request passed but for its own test of the rescue, whose stand-in for the client has no `close`.

**What it leaves: an `add_channel` that raises once the backend has the channel.** With `"after"` the SUBSCRIBE reached Redis, or the `LISTEN` the queue, and `add_channel` raises all the same. No code path does that: after the write, `add_channel` only leaves its lock, and the PostgreSQL one pushes last. It takes an exception raised in the thread from outside, as `Thread#raise` or `Timeout`. Before #60480 it broke nothing (`add_channel_raises_after` held at `c7c03a3c608`, 552,931 states): the entry and the callback stayed, and the acknowledgement confirmed a subscriber that was subscribed. Since #60480 the map forgets the subscriber and the callback stays, as only a `TimeoutError` takes it back, so the acknowledgement confirms a subscriber that is not in `@subscribers` and is sent no broadcast (`raises_after`, 41 states, and `pg_raises_after`, 21), the third test of `add_channel_raises_test.rb`; and Redis stays subscribed to a channel without subscribers until the next reconnect (`raises_after_idle`, `NoIdleChannel`, 41 states), which costs a broadcast that `SubscriberMap#broadcast` drops, and the next subscriber of the channel sends a second SUBSCRIBE, which Redis acknowledges. Taking the callback back on any exception closes the first, which the model checked before the merge and #60480 leaves out, as the code does not have that failure. It is stated as what the code does.

Not modelled here: an UNSUBSCRIBE whose write raises in `remove_channel`, which leaves `remove_subscriber` after its delete and is one step with the write that is lost, as before; a write that times out after part of the command was written; a `Thread.new` that raises when a dead thread is replaced, the same code path once `when_connected { resubscribe }` was queued; the plain `SubscriberMap` of the async adapter, whose `add_channel` calls the callback and nothing else; and what the caller of `add_subscriber` does with the exception, which is a task of the executor here and is dropped. A third subscription is only in the configurations that name three.

#### Replayed: the PostgreSQL listener had no stopped state

Before #60472 neither the PostgreSQL adapter nor its `Listener` knew that it was shut down. `PostgreSQL#shutdown` was `@listener.shutdown if @listener`, and `Listener#shutdown` pushed `:shutdown` to the queue and waited for the thread to end. The thread started in `Listener.new`, and nothing started another. What a subscribe did once `shutdown` had returned depended on whether the adapter had a listener by then, and both paths of #60441 reached it through `Server#restart`: an `add_subscriber` still queued in the executor, and a channel that read `pubsub` before the restart and calls `subscribe` after it.

- **`before_60472`, `before_60472_subscribe`: the shutdown found no listener.** [#57702](https://github.com/rails/rails/pull/57702) has `shutdown` make none, so it did nothing, and nothing remembered it. The next `subscribe` called `PostgreSQL#listener`, which made a `Listener`: a thread and a connection to PostgreSQL of an adapter the server has dropped, which nothing ended. In eleven states the thread has sent its `LISTEN`, and `NoSubscriptionLeft` fails with it. The shortest trace is a race of its own, four states: `PostgreSQL#listener` has read `@listener` as `nil` and started the thread of a `Listener` under `@mutex`, and `shutdown`, which takes no lock, reads `@listener` before it is written, and returns. A first subscribe of the process that races a restart has that one. Before #57702 the shutdown made a listener and ended it, and a later subscribe found that one, dead: that is the last case.
- **`before_60472_restart`: that listener then ended with an error in the main thread.** Its thread posts the confirmation of the `LISTEN` to the executor, which `Server#restart` shut down after the adapter: `RejectedExecutionError`, in a thread with `abort_on_exception`. Thirteen states. This is the finding of #60442 again, which the order of #60442 does not close for a listener that starts after the shutdown, as it did not for Redis before #60441 (`before_60441_restart`).
- **`before_60472_confirmation`: the shutdown ended a listener.** The thread is dead, and `add_channel` and `remove_channel` pushed to a queue nothing reads: a subscriber of a channel without subscribers was never confirmed, and nothing started. But `SubscriberMap#add_subscriber` calls the success callback itself for a channel that is still in `@subscribers`, so a subscriber added to a channel that still had one was confirmed, although nothing listened. This is the finding #60450 closed for Redis. The shortest trace is seventeen states and goes through the first case, with two subscribers of one stream; the Ruby test has the other, a subscriber that was confirmed before a shutdown that ended the thread.

Without a subscribe after the shutdown every property held, and `ShutdownEnds`, `Settles` and `ShutdownReturns` held with one: `wait_for_notify(1)` returns after a second without a notification and the thread reads the queue again, and nothing replaces it, so `Thread.pass while @thread.alive?` ends.

The model had checked two designs, each a stopped state with the guard of #60450, which differ in where the state is. They are the values of `PgStops`:

| Design | Constant | Ruby |
|---|---|---|
| the adapter stays stopped | `"adapter"` and `"guard"` | `PostgreSQL#shutdown` sets `@stopped` under the adapter's `@mutex` and shuts down the listener it reads there, if any. `PostgreSQL#listener`, under that `@mutex`, makes no `Listener` once `@stopped` is set, and `subscribe` and `unsubscribe` do nothing without one. `subscribe` wraps the success callback in one that returns when `@stopped` is set, read without a lock. The `Listener` is as it is |
| the listener stays stopped, as in Redis: #60472 | `"listener"` and `"guard"` | the `Listener` starts its thread in `add_channel`, under a lock of its own, and `add_channel` and `remove_channel` return there once `@stopping` is set. `Listener#shutdown` sets it under that lock, and returns if there is no thread. `PostgreSQL#shutdown` calls it on a listener it makes if it has none, under `@mutex` as `PostgreSQL#listener` does, which undoes #57702 without its cost: that listener has no thread and no connection. `Listener#add_subscriber` wraps the success callback as #60450 does |

[#60472](https://github.com/rails/rails/pull/60472) is the second, and its change to `actioncable/lib` is the diff the model had checked, line for line: `Listener#initialize` sets `@lock`, `@thread = nil` and `@stopping = false`; `add_channel` and `remove_channel` return under `@lock` once `@stopping` is set, and `add_channel` starts the thread there with `@thread ||=`; `Listener#shutdown` sets `@stopping` and reads `@thread` under `@lock`, returns without a thread, and waits for the one it read; `add_subscriber` wraps the callback in `-> { on_success.call unless @stopping }`; and `PostgreSQL#shutdown` is `listener.shutdown`. Nothing else in `actioncable/lib` changed since `68048325dc1`. `PgStops = {"listener", "guard"}` is on in every configuration of current main with the PostgreSQL adapter, and each holds what it held; the four findings are the `before_60472*` configurations. The configurations that checked the design are now current main: `fix_pg_listener` is `pg_shutdown_then_subscribe`, `fix_pg_listener_one_stream` is `pg_no_confirmation_after_shutdown`, `fix_pg_listener_leaves` is `pg_leaves_shutdown`, `fix_pg_listener_quiet` is `pg_quiet_shutdown`, and `fix_pg_listener_settles`, which was `pg_settles` with the design, is gone.

The first design stays checked, and each half of both alone:

| Configuration | Meaning | Result |
|---|---|---|
| `fix_pg_stopped`, `fix_pg_stopped_one_stream` | the first, two streams and one, a shutdown at any moment and subscribes after it, no drop: the properties of `pg_shutdown` | holds, 47,578 and 28,282 states |
| `fix_pg_stopped_leaves` | the same with rejections and unsubscribes, one stream | holds, 223,189 states |
| `fix_pg_stopped_quiet` | the same with unsubscribes and a broadcast, and a shutdown once no task is left, so without the race | holds, 117,790 states |
| `fix_pg_stopped_settles` | two streams, unsubscribes and a shutdown at any moment: `Settles` and `ShutdownReturns` | holds, 202,839 states |
| `fix_pg_stopped_alone`, `pg_listener_alone` | each stopped state without the guard, one stream: `NoConfirmationAfterShutdown` | violated in 21 and 15 states |
| `pg_guard_alone` | the guard without a stopped state: `StaysShutDown` | violated in 4 states |

Both hold every property, with the race and without it, and each needs its guard: the stopped state alone leaves the confirmation of a channel that still has a subscriber, and the guard alone leaves the listener that a late subscribe starts. With the first, a subscriber that comes after the shutdown is not added to `@subscribers`, since there may be no listener to add it to, and `Tracked` is checked up to the shutdown there; with the second it is added, as with Redis. Neither takes a lock inside another that some path takes in the other order: the first has `@mutex` alone, and the second takes the listener's lock under `@sync`, as Redis takes `@subscription_lock`, and `shutdown` takes it alone and waits for the thread outside it, so `Settles` holds.

Changes to each that break a property, checked once: a `shutdown` that sets the flag only when it finds a listener, or a thread, breaks `StaysShutDown` with either; so does a `shutdown` of the first that sets `@stopped` and reads `@listener` without `@mutex`, which is the race above, and an `add_channel` of the second that does not read `@stopping`; and a guard on the callbacks the listener posts only breaks `NoConfirmationAfterShutdown` with either. The lock of the second is not something the model can take away: `add_channel`'s read of `@stopping` and its start of the thread are one step under it, and so are `shutdown`'s write of `@stopping` and its read of `@thread`. Without it, in Ruby, `add_channel` could read the flag, `shutdown` set it and find no thread, and `add_channel` then start one. A guard on the callback of `add_subscriber` only holds with both, since a listener that has ended posts nothing.

As for Redis, what they promise is about the subscribers added after the shutdown: one added before it returned can still be sent its confirmation after it.

Each was applied to `68048325dc1` and run in Ruby before #60472 was merged: with either, `postgresql_shutdown_test.rb` passed, three runs, and so did the tests of rails/rails: `subscription_adapter/postgresql_test.rb` against that server, `subscriber_map_test.rb`, `async_test.rb`, `test/channel/base_test.rb`, `stream_test.rb`, `rejection_test.rb` and `test/server/base_test.rb`, 78 runs. `postgresql_shutdown_test.rb` replays the three findings against a PostgreSQL server (18.7), with the server's own executor, and waits until the `add_subscriber` each is about has run before it asserts. Its three tests pass on `c7c03a3c608`, the merge of #60472, and fail on `86f940161bd`, its first parent, three runs each: there a subscriber of a channel that had one is confirmed after the shutdown; a subscribe after a shutdown that found no listener starts a thread; and a subscribe to the adapter of a server that restarted raises `Concurrent::RejectedExecutionError` in the main thread.

#### Replayed: a subscriber added once the Redis listener was shut down was confirmed when its channel still had one

`before_60450`: since #60441 `add_channel` returns once `@stopping` is set, so a subscriber of a channel without subscribers is never confirmed after a shutdown. But `SubscriberMap#add_subscriber` calls `add_channel` only for a channel that is not in `@subscribers`, and calls the success callback itself for one that is. Nothing takes a channel out of `@subscribers` at a shutdown, so a subscriber added later to a channel that still had one was confirmed, with no listener and no subscription in Redis. The shortest trace is twelve states: two subscriptions post their `add_subscriber` for one stream; the first runs up to `add_channel`; a shutdown that finds no thread sets `@stopping` and returns; `add_channel` returns without a callback, leaving the first subscriber in `@subscribers`; the second `add_subscriber` finds the channel and calls its success callback, and with the decrement of its worker the counter is at zero and `confirm_subscription` is sent. The same holds for a channel whose subscriber was confirmed before a shutdown that ended the thread. Nothing started and nothing leaked: `StaysShutDown`, `NoSubscriptionLeft`, `NoSubscribeAfterShutdown` and `NoCrash` held.

The paths to it are the two of #60441, below: an `add_subscriber` still queued in the executor when the server restarts, and one that reaches the old adapter after it. `Server#restart` closes every connection first, and `Socket#transmit` returns when the WebSocket is not alive, so the confirmation of a connection it closed is not sent. A connection that is added while `Server#restart` runs, after `each_connection` and before `connections_map.clear`, is not closed: one of its channels that read `pubsub` before the restart and subscribes after it would be confirmed for a stream that never gets a broadcast. That is read from the code, and not reproduced.

[#60450](https://github.com/rails/rails/pull/60450) is the design the model had checked as `"guard"` of `Forgets`, and its change to `actioncable/lib` is that design: `Listener#add_subscriber` wraps the success callback in `-> { on_success.call unless @stopping }`, with no lock, and leaves `@subscribers` as it is. `Forgets = {"guard"}` is on in every configuration of current main with the Redis adapter, and each holds what it held, with `NoConfirmationAfterShutdown` now among the properties of those with a shutdown at any moment (`shutdown_anytime`, `shutdown_then_subscribe`, `no_confirmation_after_shutdown`, `leaves_shutdown`). The configurations `fix_guards*` that checked the design were the same as these and are gone: `fix_guards` is `no_confirmation_after_shutdown`, and `fix_guards_sent_late` is `sent_after_shutdown_one_stream`.

`confirmation_after_shutdown_test.rb` replays it on the real `Listener` with stand-ins for Redis, after a shutdown that ended a thread and after one that found none. Both tests pass on `68048325dc1`, the merge of #60450, and fail on `1bb275c5ef0`, its first parent, three runs each.

The two designs it was chosen from are the values of `Forgets`:

| Design | Constant | Ruby |
|---|---|---|
| the callback reads `@stopping` | `"guard"` | `Listener#add_subscriber` wraps the success callback in one that returns when `@stopping` is set, read without a lock as the listener's loop reads it. `@subscribers` is left as it is |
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

Both designs hold the property and every other one, with the race and without it. The one that forgets needs both of its halves. Without the clear, a subscriber that was confirmed before the shutdown keeps its channel in `@subscribers`, and the next one is confirmed (`fix_forgets_drop_alone`). Without the delete, a shutdown that found no thread clears nothing, and neither does one that returned before the first `add_channel` ran (`fix_forgets_clear_alone`, the trace above). The clear takes `@sync` with no other lock, after the join, so the order of `@sync` and then `@subscription_lock` stands and `Settles` holds. A `remove_subscriber` that is queued when its channel is forgotten finds no channel and returns, and `NoLeak` holds; `Tracked` does not hold after a shutdown with this design, which is what it is for, and the property is checked up to the shutdown there.

The guard is the smaller change: no lock, and `@subscribers` as it is. The callbacks the listener posts go through it too. One change to it breaks the property, checked once: a guard on the callbacks the listener posts only, which is the twelve states above. A guard on the callback of `add_subscriber` only, which is not what merged, holds, in 44,007 and 1,018,537 states: once a shutdown has returned the listener has ended, and posts nothing.

What both designs promise is about the subscribers added after the shutdown, and no more. A subscription whose `add_subscriber` ran before `Listener#shutdown` returned can still be sent its confirmation after it, on current main and with the other design (`sent_after_shutdown`, `sent_after_shutdown_one_stream`, `fix_forgets_sent_late`): a callback the listener posted is still queued in the executor, which `shutdown` does not wait for; a callback has read `@stopping` before the shutdown set it; or the callback has run, and the worker sends the confirmation at the end of `subscribe_to_channel`. Those subscribed while the listener ran. Closing that too would take the executor's tasks into the shutdown, which is not a design here.

Each was applied to `bd3f8d6842d`, before #60450, and run in Ruby. With either, `confirmation_after_shutdown_test.rb` passes, three runs, and so do the other tests of this directory. With the guard the tests of rails/rails pass: `subscription_adapter/redis_test.rb`, `subscriber_map_test.rb`, `async_test.rb`, `test/channel/base_test.rb`, `stream_test.rb`, `rejection_test.rb` and `test/server/base_test.rb`. With the design that forgets, two tests fail that wait for a channel in `@subscribers` after a restart to know that an `add_subscriber` has run: the two tests #60441 added to `redis_test.rb`, and the first two of `server_restart_redis_test.rb` here.

#### Replayed: a subscribe that reached the adapter once it was shut down started a listener that nothing ended

`before_60441`: `Listener#shutdown` has returned, and an `add_subscriber` of a channel without subscribers runs. `add_channel` calls `ensure_listener_running`, which started a thread if there never was one, or replaced the dead one and cleared `@stopping`. The new thread connected to Redis and subscribed (`before_60441_subscription`, `before_60441_subscribe`). `Server#restart` had dropped the adapter by then, so nothing shut that listener down again. The shortest trace is a shutdown that found no thread, five states; the same holds after a shutdown that ended a thread. Without a task that is queued or a subscribe that comes late, the three properties held (`shutdown`, `shutdown_drop`, `shutdown_outage`).

Two paths reached it on `00014aad7de`, where the model found it, both through `Server#restart`, which every code reload in development calls:

- **A task that was queued.** `stream_from` reads `server.pubsub` in the worker and posts the `add_subscriber` to the adapter's executor. `Server#restart` shut that executor down, which still ran what it had queued, and then the adapter. Since #60442 it is the adapter and then the executor, which still runs what it has queued. A task that ran after that restarted the listener of the adapter the server dropped.
- **A subscribe that comes late.** A channel that is still in `subscribe_to_channel` when the server restarts has the old adapter. Its executor rejects the post, and `Concurrent::SerializedExecution` then runs the `add_subscriber` in the caller.

[#60441](https://github.com/rails/rails/pull/60441) is the design the model had checked as `StaysStopped = "channel"`, and its change to `actioncable/lib` is that design: `Listener#shutdown` sets `@stopping` and broadcasts `@stopped` before it looks for a thread, `Redis#shutdown` calls it on a listener it creates if it has none, `add_channel` and `remove_channel` return once `@stopping` is set, under `@subscription_lock`, and `ensure_listener_running` no longer clears it. A subscribe after the shutdown starts nothing: the subscriber is added to `@subscribers` of an adapter the server has dropped, and the confirmation of a channel without subscribers is never sent. Raising instead would change nothing a client sees: the task runs in the executor, or in `SerializedExecution` when the executor rejects it, and both rescue and log at debug level. With it the three properties hold with a shutdown at any moment and subscribes after it (`shutdown_anytime`, `shutdown_then_subscribe`, `leaves_shutdown`), and `ShutdownReturns` and `Settles` (`shutdown_anytime_returns`, `settles_shutdown_anytime`).

Two changes to it each break `StaysShutDown`, checked once before it was written: a `shutdown` that returns before it sets `@stopping` when there is no thread, and `add_channel` reading `@stopping` before it takes `@subscription_lock`.

`"listener"` is the design #60441 was not: `ensure_listener_running` starts no thread once `@stopping` is set, and `add_channel` still adds the callback and queues its block, which nothing runs. It holds the same properties, with #60442 and without it:

| Configuration | Meaning | Result |
|---|---|---|
| `fix_stopped_listener` | two streams, a shutdown at any moment and subscribes after it, no drop: `NoCrash`, `ShutdownEnds`, `ShutdownWakes`, `StaysShutDown`, `NoSubscriptionLeft`, `NoSubscribeAfterShutdown` | holds, 41,192 states |
| `fix_stopped_listener_drop` | one subscription and a drop: the same | holds, 3,230 states |
| `fix_stopped_listener_leaves`, `fix_stopped_listener_settles` | unsubscribes, a drop, an outage and a shutdown at any moment: every property of `main` and those; and `Settles` | holds, 939,230 states |
| `fix_stopped_listener_quiet` | a drop, an outage, and a shutdown once no task is left: the same | holds, 58,326 states |
| `fix_stopped_listener_returns` | a shutdown at any moment, Redis may stay unreachable: `ShutdownReturns` | holds, 300,746 states |
| `fix_stopped_listener_restart`, `fix_stopped_listener_restart_leaves` | with the order of #60442: the properties of `fix_stopped_listener`, and of `fix_stopped_listener_leaves` | holds, 49,869 and 1,076,225 states |

8-1-stable and 8-0-stable do not replace a dead thread (`@thread ||=`), so a shutdown that ended a listener stays that way; a subscribe after a shutdown that found no thread starts one there too, checked once on `d1451f65fd3` and `6ce96bc4105`. There `stream_from` reads `pubsub` inside the task it posts to the event loop, which `Server#restart` does not shut down, so a queued task gets the new adapter: it takes a first subscribe of the process that has read `pubsub` and not yet called `subscribe` when the server restarts.

`listener_after_shutdown_test.rb` replays it on the real `Listener` with stand-ins for Redis, after a shutdown that ended a thread and after one that found none. The first two tests of `server_restart_redis_test.rb` replay both paths through `Server#restart` against a Redis server, with the server's own executor: the listener of the adapter that was shut down ran, and `PUBSUB NUMSUB` counted its subscription. They pass on `2f43647cb57`, the merge of #60441, and fail on `c3e5b4626f0`, its first parent, three runs each.

#### Replayed: `Server#restart` shut the executor down before the adapter, and the listener's next post raised

`before_60442`: `Server#restart` called `@executor.shutdown` and then `@pubsub.shutdown`. In between the listener still ran. When it read an acknowledgement or a message there, it posted the confirmation or the `invoke_callback` to an executor that rejected it: `RejectedExecutionError`, which the thread does not rescue, raised in the main thread by `abort_on_exception`. The window was two statements wide, and `Concurrent::ThreadPoolExecutor#shutdown` does not wait. Measured once on `00014aad7de` with the server's own executor, for a listener that a late subscribe had started: the main thread got `Concurrent::RejectedExecutionError`, and Redis still had the connection subscribed to the channel and to `_action_cable_internal`.

[#60442](https://github.com/rails/rails/pull/60442) is the design the model had checked as `Restart = "adapter"`, merged as it was: `Server#restart` shuts the adapter down, which joins the listener, and then the executor. Neither pull request closes the other's finding. The order alone still had the listener that a late subscribe started, and that listener posted to the executor `Server#restart` shut down after the adapter (`before_60441_restart`). A listener that stays stopped still posted between the two shutdowns (`before_60442`, `before_60442_shutdown_anytime`). With both, `NoCrash` holds in every configuration of current main that has a shutdown.

The third test of `server_restart_redis_test.rb` holds `Server#restart` once the executor is shut down and publishes. It passes on `bd3f8d6842d`, the merge of #60442, and ends with that error on `2f43647cb57`, its first parent, three runs each.

#### Replayed: the worker and the callback of `stream_from` both sent the confirmation

`before_59751`: a channel that streams has two callers of `ensure_confirmation_sent`, the end of `subscribe_to_channel` on the worker, and the success callback of `stream_from`, which the subscription adapter runs on another thread once the stream is subscribed. Each decrements the counter, reads it, and calls `transmit_subscription_confirmation`, which tested `subscription_confirmation_sent?` and set it only once the confirmation was transmitted. Both read the counter at zero and both passed the test before either set the flag, so the client was sent `confirm_subscription` twice. It takes one subscription and no fault.

[#59751](https://github.com/rails/rails/pull/59751) has `transmit_subscription_confirmation` claim the confirmation with `Concurrent::AtomicBoolean#make_true` before it sends it, and return when another caller has claimed it (`ClaimsConfirmation`). The model had checked the pull request before it was merged, and its change to `actioncable/lib` was merged as it was. With it `ConfirmedOnce` holds with rejections, unsubscribes and a drop (`confirmed_once` and `async_confirmed_once`), and `main` and the configurations of current main check it too.

`double_confirmation_test.rb` replays it on the real `Channel::Base`, through `subscribe_to_channel` and the success callback of `stream_from`: it holds the worker between its decrement and its read of the counter, and the callback inside the transmit of its confirmation. It passes on `5a046ace6cf`, `81294c50497` and `00014aad7de`, and fails on `2f95bdff2db1`, the parent of #59751, with two confirmations.

#### Replayed: a subscriber that was rejected or unsubscribed stayed in `@subscribers`

`before_59969`, `before_59969_unsubscribe`, `before_59969_async`: a subscription that rejects after `stream_from`, or that unsubscribes, posts a `remove_subscriber` task after the `add_subscriber` task of its stream. `SubscriberMap::Async` posted each to the "streamer" executor, a pool that keeps no order between its tasks: the `remove_subscriber` ran first and found nothing, and the subscriber was added afterwards and stayed. The broadcasts of its stream went on to a subscription that was gone. The description of #59969 says the Redis adapter adds subscribers in the calling thread and was not run; on `5a046ace6cf` its `Listener` is a `SubscriberMap::Async`, so it had the same leak.

[#59969](https://github.com/rails/rails/pull/59969) posts both through one `Concurrent::SerializedExecution` (`OrdersMap`), so they run one at a time in the order they were posted. That fixes the Redis adapter's listener too, and #59969 has a test for it. The change to `actioncable/lib` was merged as the model had checked it. With it `NoLeak` holds with rejections and unsubscribes (`no_leak` and `async_no_leak`). It also changes `SubscriberMap::Async` of the PostgreSQL adapter, which the model leaves out.

No test here is for the leak: #59969 has its own, with an executor that runs the newest task first. They were run on `1a2f7b3483a`, the merge of #59969, and on `49ed62d584f`, its parent: `test/channel/rejection_test.rb`, `subscriber_map_test.rb` and `subscription_adapter/redis_test.rb` pass on the first, and on the second two tests of the rejection test fail and one test of each of the other two, each with the subscriber left in the map.

#### Replayed: a confirmation kept across a reconnect was taken by the next subscriber

`before_59023` is the second case of [#58940](https://github.com/rails/rails/issues/58940): a channel that had a `SUBSCRIBE` in flight when the connection dropped kept its callback in `@subscribe_callbacks`. When its last subscriber left before the listener resubscribed, `resubscribe` skipped the channel, and the callback stayed: the next subscriber of that channel queued its own behind it, so the acknowledgement of its `SUBSCRIBE` ran the callback of the subscriber that left, and the one that stays was never confirmed. A channel with several callbacks pending across a reconnect got one acknowledgement for all of them, and ran only the first.

[#59023](https://github.com/rails/rails/pull/59023) has `Listener#resubscribe` drop the callbacks of the channels that have no subscriber, and merge the callbacks of each other channel into one entry, which the one acknowledgement runs (`MergesCallbacks`). The listener posts each callback of that entry. It did that under `@sync` and then `@subscription_lock`; since #60422 `resubscribe` runs with both held by `listen`.

The model was written with the first version of #59023, which did that in `Listener#reset`. There, a subscriber that leaves while the listener sleeps in `retry_connecting?` removes its channel after the callbacks were dropped, and its callback stayed: the same bug, in the window where a client is most likely to leave, since its stream is silent. That was a finding of this model, with a Ruby test, and the merged version does it in `resubscribe`, once the listener is connected again, so it sees every subscriber that left while it was away. With it `Confirmed` holds with unsubscribes at any time and two drops (`confirmed_after_drops`). `before_59023_in_backoff` replays the code before #59023, where the shortest trace needs no unsubscribe in the backoff.

`stale_confirmation_test.rb` replays the case of the backoff on the real `Listener`, with stand-ins for Redis: it drops the connection before Redis acknowledges a `SUBSCRIBE`, removes the subscriber while the listener sleeps, and subscribes another. It passes on `81294c50497`, the merge of #59023, and on `00014aad7de`, and fails on `3e89f77a1f0`, its parent, where the callback of the subscriber that left takes the acknowledgement.

#### Replayed: a listener that gave up stayed dead, and a new one forgot the channels

`before_59043` is [#58939](https://github.com/rails/rails/issues/58939): the listener gave up once its `reconnect_attempts` ran out, a new channel started another thread, and the channels the first one had were never sent to Redis. `before_59043_gives_up` is what the review of #59043 found: a listener that gave up stays dead until a channel that has no subscriber yet is subscribed. Until then no broadcast arrives, and a subscriber of a channel the listener tracks is confirmed all the same.

[#59043](https://github.com/rails/rails/pull/59043) is two commits. The first has `ensure_listener_running`, when it replaces a dead thread, forget the client and queue a `resubscribe` (`RestartResubscribes`). The second has the listener never give up (`KeepsReconnecting`): once the schedule of `reconnect_attempts` is used up it keeps retrying, waiting 1, 2, 4, 8, 16 and then 30 seconds, with 20% of jitter. So that a shutdown can still end it, `shutdown` sets `@stopping` under `@subscription_lock` and broadcasts `@stopped`, and `retry_connecting?` reads `@stopping` before it waits, under the lock before the wait on `@stopped`, and after it. `ensure_listener_running` clears it with a dead thread. With both, `StaysListening` holds with drops and an outage (`drop`, `never_gives_up`), and `Listening` too.

`before_59043_shutdown_after_drop` was the open finding `shutdown_after_drop`, which #59043 closes too: the `UNSUBSCRIBE` of a shutdown is written to a connection that drops before Redis answers it. The listener connected again and resubscribed, and nothing told it to stop: `Thread.pass while @thread.alive?` spun forever. Since #59043 the listener reads `@stopping` in `retry_connecting?` and ends. The model also has that write raising in `shutdown`, which then does not wait.

The model checks the never-giving-up listener with a shutdown at its granularity in Ruby (`shutdown_drop`, `shutdown_outage`, `shutdown_anytime`, `leaves_shutdown`): `ShutdownEnds` holds, and `ShutdownReturns` holds with Redis that never comes back (`shutdown_returns`), as the listener reads `@stopping` before it connects again. `ShutdownWakes` holds: a listener that waits on `@stopped` once `@stopping` is set was woken. Two changes to the code each break it, checked once: reading `@stopping` outside the lock before the wait, where a broadcast that comes between the read and the wait is lost and the listener sleeps for its delay, and a `shutdown` without the broadcast. Neither would make the shutdown wait forever, since the wait has a timeout of at most 36 seconds.

`listener_gives_up_test.rb` replays the two against a real Redis server (8.10), after the script of #59043's review: it kills the listener's connection with `reconnect_attempts: 0`. Once the schedule is used up the listener reconnects all the same, the channel it had gets broadcasts again, a second subscriber of it too, and a new channel works alongside it. Both tests pass on `66c520b0966` and `00014aad7de`, and fail on `81294c50497`, where the listener stays dead and the new one forgets the channel. `listener_shutdown_test.rb` replays the shutdown after a drop with a stand-in for Redis that takes the `UNSUBSCRIBE` and then drops: the test passes on `66c520b0966` and `00014aad7de`, and fails on `81294c50497`, where the shutdown never returns.

#### Replayed: the windows of the listener

#60422 closes six findings of this model, and one that this work found on the way:

- **`before_60422_when_connected`**: `Listener#listen` wrote `@subscribed_client` and emptied `@when_connected` without `@subscription_lock`. `add_channel`, under that lock, read `@subscribed_client` as `nil`; the listener set it, found `@when_connected` empty and went on to wait for events; `add_channel` then added its `SUBSCRIBE` to `@when_connected`, where nothing looked until the connection dropped. No broadcast arrived, the first subscriber was never confirmed, and later ones were confirmed at once. It took one subscription and no fault, at the first subscribe of a process or after any reconnect. With an `UNSUBSCRIBE` in that place the listener stayed subscribed to a channel nobody had (`before_60422_when_connected_unsubscribe`).
- **`before_60422_sentinel`**: `listen` wrote `@subscribed_client` before it subscribed to `INTERNAL_CHANNEL`, the subscription that keeps Redis's count above zero ([#57690](https://github.com/rails/rails/pull/57690)). In between, a `remove_channel` found a client and sent its `UNSUBSCRIBE` at once, before the `SUBSCRIBE` of that channel, which still waited in `@when_connected`. Redis answered it with a count of zero, and the listener's loop ended on it, without any outage.
- **`before_60422_callbacks`**: the listener shifted a callback, tested `callbacks.empty?` and deleted the channel from `@subscribe_callbacks`, in three steps without `@subscription_lock`. Between the test and the delete, the last subscriber left and another came: `add_channel` added its callback to the array the listener then deleted, and that subscription was never confirmed, though it got broadcasts.
- **`before_60422_shutdown_during_reconnect`**: `Listener#shutdown` found no client and added its block to `@when_connected`, the listener added `resubscribe` behind it and connected, and the block of the shutdown sent `UNSUBSCRIBE` and set `@subscribed_client` to `nil`, which `resubscribe` then called: `NoMethodError`, in a thread with `abort_on_exception`, so it is raised in the main thread. `Server#restart` calls `shutdown` on every code reload in development. On `81294c50497` the shutdown could come at any time while the listener slept; since #59043 the listener reads `@stopping` after its wait, and the shutdown has to come between that read and `when_connected { resubscribe }`, a few method returns.
- **`before_60422_shutdown_while_connecting`**: the same error without any drop. The listener had written `@subscribed_client` and not yet emptied `@when_connected`, where the `SUBSCRIBE` of the first channel waited. `shutdown` found a client, sent `UNSUBSCRIBE` and set `@subscribed_client` to `nil`, and the block of that channel then called it.
- **`before_60422_shutdown_then_subscribe`**, which this work found: a shutdown at any moment, while a task of the executor is still queued. The shutdown's `UNSUBSCRIBE` ends the listener, and an `add_subscriber` of a channel without subscribers then runs `ensure_listener_running`, which replaces the dead thread with a new one, and since #59043 clears `@stopping`. `Thread.pass while @thread.alive?` reads `@thread` each time, and spins on the new thread, which never ends. It is on `81294c50497` too, which replaced a dead thread already.

[#60422](https://github.com/rails/rails/pull/60422) is the three designs this model checked, reusing the flag of #59043:

| Design | Constant | Ruby | Closes |
|---|---|---|---|
| the connect under the locks | `ConnectsLocked = "sync"` | `Listener#listen` takes `@sync` and then `@subscription_lock`, returns if `@stopping` is set, subscribes to `INTERNAL_CHANNEL`, writes `@subscribed_client` and empties `@when_connected`, and leaves both. `resubscribe`, which runs there, takes no lock | `before_60422_when_connected`, `_when_connected_unsubscribe`, `_sentinel`, `_shutdown_while_connecting` |
| the callbacks under the lock | `LocksCallbacks` | the listener shifts, tests and deletes under `@subscription_lock`, and posts the callbacks once it has left it | `before_60422_callbacks` |
| shutdown by the flag | `Stops = "flag"` | `Listener#shutdown`, under `@subscription_lock`, sets #59043's `@stopping`, broadcasts `@stopped`, sends `UNSUBSCRIBE` only if there is a client, rescuing `ConnectionError`, and joins the thread it read there. The listener reads `@stopping` before each `next_event`, which returns after 60 seconds without an event | `before_60422_shutdown_during_reconnect`, `_shutdown_then_subscribe` |

The lock order is `@sync` and then `@subscription_lock`, in `add_subscriber` and `remove_subscriber`, and in `listen`. The listener takes `@subscription_lock` alone for a callback and in `wait_to_reconnect`, and `shutdown` takes it alone and joins outside it. Nothing takes `@sync` while it holds `@subscription_lock`. `@subscription_lock` is a `Mutex`, which raises when the thread that holds it takes it again: `resubscribe` takes no lock, and runs only from `@when_connected`, which `listen` empties with both held. The `when_connected { resubscribe }` of `ensure_listener_running` and of the retry always queues it, since `@subscribed_client` is `nil` there and only `listen` sets it. The model has the merged code at each new step: each lock `listen` takes, each read of `@stopping`, each command and each post. The configurations of current main hold with it, `Settles` too: no lock is waited for forever.

`shutdown_then_subscribe` held with #60422 because `shutdown` joins the thread it read under the lock, and returns. The new thread that the `add_subscriber` started stayed, with its connection, and so did one that a subscribe started after a shutdown that found no thread: `Server#restart` drops the adapter, and nothing ended that thread. That was the finding #60441 closes, above.

`listener_races_test.rb` and `listener_shutdown_test.rb` replay them on the real `Listener`, with stand-ins for Redis, each holding a thread where the finding needs it: `add_channel` between its read of `@subscribed_client` and its append, the internal `SUBSCRIBE`, the delete of the callbacks, the listener just after `retry_connecting?` has returned, the listener at the internal `SUBSCRIBE` while it connects, and the first look of `shutdown` at the thread. The shutdown test also has an `UNSUBSCRIBE` that raises in `shutdown`, and one that Redis never answers, where `shutdown` returns once `next_event` does. They pass on `00014aad7de`, and fail on `0393f0a41c1`, its parent, where the stand-ins reproduce each finding: the three tests of the races fail, and of the six of the shutdown, five fail or end with `NoMethodError` or `ConnectionError`; the sixth is the shutdown after a drop of #59043, which passes there.

#### Documented behaviour: broadcasts to one subscriber may arrive out of order

Action Cable makes no promise about the order of the broadcasts to one stream, and rails/rails is documenting that they can arrive out of order. This is not a finding: the configurations `broadcast_order` and `async_broadcast_order` stay as what the model says about it. `SubscriberMap::Async#invoke_callback` posts one task for each subscriber and message to the executor, so two broadcasts to one stream may be transmitted to one client in either order, with both adapters. `broadcast_order_test.rb` shows it with an executor that runs the newest task first, and counts it on the server's own executor: one of 20,000 broadcasts arrived before an earlier one in each of three runs, on Ruby 3.4.13. The serial executor of a connection orders only what goes through `perform_work`, which a stream with a callback of its own does and the default one does not. 8-1-stable posts `invoke_callback` to a pool of ten threads too. #59969 serializes `add_subscriber` and `remove_subscriber` and leaves `invoke_callback` as it is.

#### The designs #60422 was chosen from

The model checked these before #60422 was written; they are constants of the model, as the code before #60422 with one change.

| Configuration | Meaning | Result |
|---|---|---|
| `fix_order`, `fix_order_sentinel` | only the internal subscription before the write of `@subscribed_client`, without a lock | `Listening` violated in 11 states; `StaysListening` holds, 19,859 states |
| `fix_lock_settle` | `@subscription_lock` alone around the connect, and `resubscribe` takes `@sync` inside it | `Settles` violated |
| `fix_guard` | `resubscribe` sends nothing when `@subscribed_client` is `nil`: `NoCrash`, `ShutdownEnds`, `ShutdownWakes` | holds, 778 states |
| `fix_flag_while_connecting` | the shutdown by the flag without the connect under the locks, a shutdown while the listener connects | `NoCrash` violated in 15 states |

Moving the internal subscription before the write of `@subscribed_client`, without a lock, closes `before_60422_sentinel` and nothing else (`fix_order`). With `@subscription_lock` alone, `resubscribe` waits for `@sync` while a `remove_subscriber` that holds it waits for `@subscription_lock`, and neither ends (`fix_lock_settle`): that is why `listen` takes `@sync` first. The shutdown by the flag needs the connect under the locks: without it, a shutdown between the listener's write of `@subscribed_client` and the end of its loop over `@when_connected` still ends the thread with `NoMethodError` (`fix_flag_while_connecting`). A guard in `resubscribe` closed the `NoMethodError` and left the shutdown that never returned, before #59043; with #59043's reads of `@stopping` it closes both shutdowns after a drop, but not the one while the listener connects.

#### The Ruby tests

The tests run against `6b44454ea38`, with Ruby 3.4.13, through `ruby -Itest`, not `bin/test`, after copying them into `actioncable/test` of a rails/rails checkout. Each replay asserts the fixed behaviour, passes on the merge of its pull request and on `6b44454ea38`, and fails on the merge's parent:

| Test | Replays | Fails on |
|---|---|---|
| `double_confirmation_test.rb` | #59751 | `2f95bdff2db1` |
| `stale_confirmation_test.rb` | #59023 | `3e89f77a1f0` |
| `listener_gives_up_test.rb`, and the lost `UNSUBSCRIBE` of `listener_shutdown_test.rb` | #59043 | `81294c50497` |
| `listener_races_test.rb`, `listener_shutdown_test.rb` | #60422 | `0393f0a41c1` |
| `listener_after_shutdown_test.rb`, and the first two tests of `server_restart_redis_test.rb` | #60441 | `c3e5b4626f0` |
| the third test of `server_restart_redis_test.rb` | #60442 | `2f43647cb57` |
| `confirmation_after_shutdown_test.rb` | #60450 | `1bb275c5ef0` |
| `postgresql_shutdown_test.rb` | #60472 | `86f940161bd` |
| the first two tests of `add_channel_raises_test.rb` | #60480 | `b4eacc76e43` |

The third test of `add_channel_raises_test.rb` asserts what the code does with an `add_channel` that raises once Redis was sent the SUBSCRIBE: the subscriber is confirmed and sent no broadcast. It passes on `6b44454ea38` and fails on `b4eacc76e43`, where the subscriber stayed and was sent it.

`listener_redis_test.rb` runs five scenarios of #60422 against a Redis server (8.10) with the server's own executor: a shutdown while the listener waits to reconnect, shutdowns at moments after the first subscribe, shutdowns as the connection is killed, channels added and removed while the listener reconnects, and subscribes and unsubscribes from six threads while the connection is killed every 50 ms, after which every subscription that stays is confirmed and gets a broadcast. It passes on `6b44454ea38`, 397 assertions, and on `0393f0a41c1` too: it does not reach the windows #60422 closes, which the stand-ins do, and #59043 already ends a shutdown that comes while the listener waits. `broadcast_order_test.rb` asserts the documented behaviour and passes. On `6b44454ea38` the tests of rails/rails pass too: `subscription_adapter/redis_test.rb` against the Redis server, `subscriber_map_test.rb`, `async_test.rb`, and `test/channel/base_test.rb`, `stream_test.rb`, `rejection_test.rb` and `test/server/base_test.rb`; `subscription_adapter/postgresql_test.rb` passed against a PostgreSQL server (18.7) on `c7c03a3c608`, and #60480 does not change the PostgreSQL adapter. `postgresql_shutdown_test.rb` needs a PostgreSQL server; `listener_gives_up_test.rb`, `listener_redis_test.rb` and `server_restart_redis_test.rb` need a Redis server; the others use stand-ins for it (`listener_fakes.rb`), after the ones of `ListenerReconnection` in rails/rails. No test here is for the leak of #59969, which has tests of its own.

Not modelled: of the PostgreSQL adapter, `broadcast` and its connection from the pool, `NOTIFY` itself and its payload limit, `channel_identifier`, an `unsubscribe` that makes the listener, which takes a stream that was never subscribed through this adapter, a subscribe without a success callback, as the internal channel's, after whose `LISTEN` nothing is posted, the `@lock` of #60472 beyond its critical sections being single steps, a `LISTEN` that raises for another reason than a dropped connection, and the second that a shutdown or a subscribe waits while the thread is in `wait_for_notify`; NIO, the WebSocket driver, the heartbeat, and `Server#restart` beyond `Listener#shutdown` and, with `Restart`, the shutdown of the executor: the worker pool is never halted, no connection is closed or added while it runs, the server gets no new adapter, and a shutdown starts only once no task is left, except in the configurations with `ShutdownAnytime`; a stream handler that posts to the worker pool `Server#restart` halted; the async adapter with an executor that was shut down, where a broadcast raises in its caller; `Redis#listener` creating the listener under the adapter's mutex; a channel that streams more than once, or that calls `stream_from` or `stop_stream_from` in an action, where the confirmation and the streams of one subscription race in more ways; a subscription that subscribes again after it left, and more than two subscriptions; a connection that closes while `subscribe_to_channel` runs, which the serial executor of the socket orders; `transmit` on a closed socket, and the order of a confirmation among the other frames of a client; the internal channel of a connection (`subscribe_to_internal_channel`), which goes through the same map; a `SUBSCRIBE` or `UNSUBSCRIBE` that raises in a task of the executor, beyond its being lost; exceptions in callbacks; Redis itself beyond one connection that drops: a command it rejects, a slow acknowledgement, sentinels; the delays of the reconnect, its jitter and its logging; `@reconnect_attempt` written by `listen` and by `ensure_listener_running` at once; a listener thread that is killed, or that ends with an error other than `ConnectionError`; the window in which a thread that ended is still `alive?`; `Thread#join` raising in `shutdown` what ended the thread, or `ThreadError` when the listener's own thread calls `shutdown`, as a callback of an executor that runs its tasks inline could; two shutdowns at once; a broadcast from two threads at once; and memory visibility on Rubies without a GVL, where the unlocked reads of the listener may see older values than the model allows.
