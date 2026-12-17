# `active_record/load_async`

A query scheduled with `load_async`: `ActiveRecord::ConnectionAdapters::QueryIntent` as of rails/rails `fa97e1c4ddc`, with the parts of `AbstractAdapter`, `ConnectionPool`, `AsynchronousQueriesTracker::Session` and `FutureResult` it calls. One thread schedules the query and reads it, a thread of the pool's executor runs it on a connection of its own, and a third thread may check that connection out once the executor is done with it. In a transactional test the third thread is another thread of the test, which checks the pinned connection out and sends a query on it.

The checkout queue and the reaper are in [`active_record/pool`](../pool/README.md), and what a query does to a transaction and to its retries in [`active_record/adapter`](../adapter/README.md).

## Findings

| Finding | Configuration | Status | Ruby test |
|---|---|---|---|
| The reader cast the result on the executor's connection after its checkin, while another thread could hold it | `before_60600` | fixed by [#60600](https://github.com/rails/rails/pull/60600) | `cast_before_release_test.rb` |
| A reader that arrives during the executor's checkin loses the `sql.active_record` event of a failed query | `lost_event` | [#60652](https://github.com/rails/rails/pull/60652) merged as `2aec7ea9288`, replay pending | `failed_query_event_test.rb` |
| A reader and the executor's checkin that finish the log of a failed query together publish its event twice | `double_event` | [#60652](https://github.com/rails/rails/pull/60652) merged as `2aec7ea9288`, replay pending | `failed_query_event_test.rb` |
| The reader still handles the warnings and finishes the log of a query on the executor's connection, which another thread may hold | `reader_touches` | open. The owner check of [#60621](https://github.com/rails/rails/pull/60621), which the pin has, does not see these calls: they do not take the connection's lock | `reader_touches_test.rb` |
| In a transactional test, a scheduled query read inside a transaction block deadlocks with the executor | `pinned_deadlock`, `pinned_reader_hangs` | [#60650](https://github.com/rails/rails/pull/60650) merged as `5f68f62bd6e`, replay pending | `pinned_deadlock_test.rb` |
| The reader's fallback fails before it sends the query, the executor runs the intent before the reader settles the failure, and the reader gets `FinalizedError` | `reader_fails_first` | [#60652](https://github.com/rails/rails/pull/60652) merged as `2aec7ea9288`, replay pending | `failed_before_send_test.rb` |
| The reader's fallback raises before the `begin` of `execute_intent`, the executor runs the intent, and the reader casts the result on the executor's connection | `reader_raises_early` | [#60652](https://github.com/rails/rails/pull/60652) merged as `2aec7ea9288`, replay pending | `failed_before_send_test.rb` |
| A session that another thread ends while the reader is inside `FutureResult#result` leaves it with an intent that has no adapter: `NoMethodError` | `session_ends_elsewhere` | open, with a checked design | `session_ends_test.rb` |

[Fix designs](#fix-designs) has a checked design for each of four of them: the `FinalizedError`, the deadlock, the event and the session that ends.

Two more are bugs that need no interleaving. The model has a configuration for each, which says what the code does, and they are not counted as its findings:

| Bug | Configuration | Status | Ruby test |
|---|---|---|---|
| The executor's connection is not ready: the reader sends the query itself and gets `FinalizedError`, not the connection's error | `executor_fails_first` | [#60652](https://github.com/rails/rails/pull/60652) merged as `2aec7ea9288`, replay pending | `failed_before_send_test.rb` |
| `FutureResult#cancel` cancelled nothing: the executor still sent the query, and the reader got its rows | `before_60648` | fixed by [#60648](https://github.com/rails/rails/pull/60648), formerly design 2 | `cancel_test.rb` |

## The model

### The code

The diagrams of this page are of the Ruby, with its names. A participant is a thread or what it talks to, a note says which locks the thread holds from there on, and the step that breaks a property is in red, with the name of the property.

**The threads and the locks.** The intent's `@mutex` is the only lock the reader and the executor share outside a transactional test. There, the pinned connection's `@lock` is a monitor, and both take it too.

```mermaid
flowchart LR
  R["reader<br/>select_all(async: true), FutureResult#cancel,<br/>FutureResult#result, Session#finalize"]
  E["executor thread<br/>QueryIntent#execute_or_skip"]
  O["third thread<br/>checkout, checkin"]
  mutex[["QueryIntent @mutex<br/>try_lock by the executor and cancel,<br/>synchronize by the reader"]]
  session[["Session @lock<br/>a read-write lock"]]
  clock[["connection @lock<br/>ConcurrentUseCheck, or a monitor<br/>when the connection is pinned"]]
  pool[["ConnectionPool<br/>each connection's @owner"]]
  E -- "first: read lock,<br/>for all of execute_or_skip" --> session
  E -- "second: with_connection" --> pool
  E -- "third" --> mutex
  E -- "last: execute_intent" --> clock
  R -- "transaction do, to the<br/>end of the block" --> clock
  R -- "execute_or_wait, or try_lock in cancel" --> mutex
  R -- "the fallback: with_connection,<br/>holding the mutex" --> pool
  R -- "finalize(true): write lock" --> session
  O -- "the executor's connection,<br/>after its checkin" --> pool
  O -- "pinned: checkout, then a query" --> clock
  E -- "pinned: checkout takes it,<br/>then the pool's monitor inside it" --> clock
```

**A scheduled query that the executor runs and the reader then reads,** on current main:

```mermaid
sequenceDiagram
  autonumber
  participant R as reader
  participant I as QueryIntent
  participant E as executor thread
  participant C as executor's connection
  R->>I: async_schedule!: @mutex = Mutex.new,<br/>@session, @adapter = nil
  R->>E: pool.schedule_query: post
  E->>I: execute_or_skip: pending?
  Note over E: holds the session's read lock
  E->>I: pending? again
  E->>C: with_connection: checkout
  E->>I: @mutex.try_lock, pending? a third time
  Note over E: holds the read lock and the intent's mutex
  E->>C: execute_intent: start_intent_log
  Note over E: holds the connection's @lock too
  E->>C: ensure_connection_ready, perform_query
  E->>I: deliver_result: @raw_result_available = true,<br/>finish_log
  Note over E: holds the read lock and the mutex
  E->>I: pump_retries, cast_before_release
  E->>I: @mutex.unlock
  Note over E: holds the read lock and the pool's monitor
  E->>C: checkin: expire, finalize_remaining_intents,<br/>@owner = nil
  Note over E: holds no lock
  R->>I: result: @raw_result_available && !@mutex.locked?
  R->>I: ensure_result: flush, pump_retries, flush,<br/>handle_warnings, flush
  R->>I: cast_result: already cast
```

A failed query differs in two places. `deliver_failure` does not finish the log, so the executor's checkin does, in `finalize_remaining_intents`, after the mutex is unlocked. And the reader's `ensure_result` calls `finish_log` too.

**The intent,** which is what most properties talk about. `pending?` is `!@raw_result_available && @session.active?`.

```mermaid
stateDiagram-v2
  direction LR
  [*] --> pending: async_schedule!
  pending --> available: deliver_result,<br/>deliver_failure that is final,<br/>settle_failure
  pending --> pending: deliver_failure that can be retried,<br/>reset_for_retry
  available --> available_finalized: finish_log
  pending --> pending_finalized: finish_log in the rescue<br/>of execute_intent
  pending_finalized --> available_finalized: settle_failure
  pending_finalized --> pending_finalized: run_query! raises<br/>FinalizedError
  pending --> available_finalized: cancel, with the mutex
  pending --> skipped: Session#finalize
```

`pending_finalized` is the state of `executor_fails_first` and `reader_fails_first`: whoever runs the intent next sends the query, and cannot deliver it.

### Switches

| Constant | What it is |
|---|---|
| `Pinned` | a transactional test: one connection, pinned by the reader with `lock_thread`. Its `@lock` is a monitor, every checkout returns it and takes that monitor, and checkin does nothing |
| `CastBeforeRelease` | #60600: the thread that holds the connection casts the result before it lets the connection go, and the reader's fast path also tests `@mutex.locked?`. `FALSE` is the code before it |
| `Outcomes`, `MaxRetries` | what the server may answer (`"ok"`, `"retry"` for a failure that can be retried, `"fail"`), and the retries of the query's budget |
| `NotReadyOn` | the threads on which `ensure_connection_ready` may raise |
| `QueueFull` | the executor's queue is full, so `caller_runs` runs `execute_or_skip` on the reader |
| `Cancels` | the reader may call `FutureResult#cancel` before it reads |
| `ReaderLeases`, `CheckoutFails` | the reader has a leased connection; without one, the checkout of its fallback may raise |
| `ReadsInTx` | the reader may open a transaction block and read inside it |
| `SessionWaits` | the session ends with `finalize(true)`, as the teardown of a test does, and not `finalize` as the executor hook does |
| `Third` | the third thread exists |
| `EndsEarly` | a thread that is not the reader may end the session, at any point |
| `RaisesEarlyOn` | the threads on which a first attempt may raise before the `begin` of `execute_intent`, in `type_casted_binds` or `materialize_transactions`: nothing finalizes the intent then |
| `RetryRaisesEarlyOn` | a what-if: the threads on which a retry may raise there too, with an error that can be retried. Nothing found in the Ruby does |
| `CancelSettles` | #60648: `cancel` settles the intent, with the mutex. `FALSE` is the code before it, where `cancel` only set `@error` |
| `SettleEscaped`, `LockBeforeMutex`, `FinishFailedLog`, `EndedCancels` | the four fix designs, 1, 3, 4 and 5, `FALSE` on main: see [Fix designs](#fix-designs) |

### Actions

One step is one critical section or one unlocked access. `execute_intent`, `pump_retries`, `finish_log` and `checkin` are called from several places, so their steps take the thread as a parameter.

| Model action | Ruby (`query_intent.rb` unless said) |
|---|---|
| `RSchedule`, `RFuture` | `async_schedule!` (434) and `ConnectionPool#schedule_query`; with `QueueFull`, `caller_runs`. Then `future_result` (249), which calls `adapter.async_enabled?` when the query is no longer pending |
| `ExP1`, `ExRd`, `ExP2` | `execute_or_skip` (153): `pending?`, `@session.synchronize`, `pending?` |
| `ExCheckout`, `RCheckout` | `ConnectionPool#with_connection`, `#checkout`, `AbstractAdapter#lease` |
| `CoLock`, `CoMon`, `CoRet` | `#checkout` of a pinned connection (`connection_pool.rb` 723): `connection.lock.synchronize`, the pool's `synchronize` inside it, and the return out of both. The executor, the reader's fallback and the third thread all go through them |
| `ExTry`, `ExP3`, `ExSet` | `@mutex.try_lock`; the third `pending?`; then `@event_buffer` and `@adapter = connection` |
| `RqLog` | `AbstractAdapter#start_intent_log` (`database_statements.rb` 844), before the connection's lock |
| `RqLock`, `RqReady`, `RqSend`, `RqDeliver`, `RqRel` | `execute_intent` (745): `@lock.synchronize`, `ensure_connection_ready`, `perform_query`, `deliver_result` or `deliver_failure`, and its `rescue Exception` (773) |
| `FlCheck`, `FlSet`, `FlFinal`, `FlRead`, `FlFin`, `FlAdd` | `finish_log` (382): `return if @finalized`; `settle_failure`, which sets `@raw_result_available` under the connection's lock; `@finalized = true`, outside it; then `finish_intent_log` (868), which reads the handle, clears it and takes the intent off `@unfinalized_intents`, and last calls `handle.finish`, which adds the event |
| `PrCheck`, `PrReset`, `PrSettle` | `pump_retries` (394): `adapter.attempt_retry` for any error of an intent that is not finalized, `reset_for_retry` and `run_query!`, `settle_failure` |
| `ExCast`, `RFallbackCast` | `cast_before_release` (417) |
| `ExRescue`, `ExUnlock`, `ExRdRel` | `rescue => error` (175), `@mutex.unlock`, the end of `@session.synchronize` |
| `CiTake`, `CiExpire` | `ConnectionPool#release_connection` and `#checkin`: the lease is released, then, in the pool's monitor, `AbstractAdapter#expire` runs `finalize_remaining_intents` (884) and `@owner = nil`. No checkout or checkin of another thread runs in between |
| `CancelCheck`, `CancelTry`, `CancelPending`, `CancelSet`, `CancelFinal`, `CancelAvail`, `CancelUnlock` | `cancel` (195): `pending?`, `@mutex.try_lock`, `pending?` again, the three writes `@error = Canceled`, `@finalized = true` and `@raw_result_available = true`, and `@mutex.unlock`. Before #60648, `pending?` and `@error = Canceled` only |
| `RResult` | `FutureResult#result`: `raise Canceled if canceled?`, a step of its own when another thread may end the session |
| `RRescue`, `RRescueSettle`, `RRescueFinal` | the three writes of the `rescue` of `execute_or_wait` (511) |
| `RFast`, `RMutex`, `RPending`, `RUnlock` | `execute_or_wait` (493): the unlocked fast path, `@mutex.synchronize`, `pending?`, and the end of the block |
| `RFlush1`, `RFlush2`, `RWarn`, `RFlush3`, `RCast` | `ensure_result` (323), outside every lock: `flush` and `pump_retries`; the second `flush`; `handle_warnings` and `finish_log(exception: @error)`; the last `flush`; `cast_result` |
| `RChoose` | the reader's next call; `transaction do` is `TransactionManager#within_new_transaction`, which holds the connection's `@lock` to the end of the block |
| `RFinalize`, `RWriteLock` | `Session#finalize`: `@active.make_false`, and with `wait` the write lock |
| `OCheckout`, `OCheckin` | another thread's `checkout` and `checkin` of the connection the query ran on |
| `OPinned`, `OQuery`, `OQueryRel` | in a transactional test, another thread's `with_connection`, through `CoLock`, `CoMon` and `CoRet`, and a query of its own under the connection's `@lock` |
| `SessionEnds` | `Session#finalize` on a thread that is not the reader |
| `ExLock`, `ExLockRel`, `ExRescueSettle`, `ExFinishLog`, `REnded` | the lines the fix designs add, one step each |

### Properties

| Property | Meaning |
|---|---|
| `UsedByOwner` | a query is sent and a result is cast on a connection only by the thread that is its `@owner` |
| `TouchedByOwner` | the same of everything else the intent does with its connection: the log of the query, the transaction it marks dirty, its warnings, `attempt_retry` and `async_enabled?` |
| `NoFinalizedError` | nothing delivers to or resets a finalized intent |
| `DeliveredOnce` | the query is sent at most once, and once more for each retry it was granted |
| `OneEvent` | the query has at most one `sql.active_record` event |
| `EventReachesSubscribers` | once the reader has its answer and the executor is done, the event is published, and none is left in the buffer |
| `SettledByOwner`, `RetriedByOwner` | two of those kinds on their own: `settle_failure`, which marks the connection's transaction dirty under its lock, and `attempt_retry` |
| `AdapterNotNil` | nothing calls the intent's adapter while `@adapter` is `nil`, as it is from `async_schedule!` until somebody runs the query |
| `RetriesSpent` | a failure that can be retried, with budget left, is not given up |
| `CanceledNeverSent` | a query that `cancel` cancelled was not sent, and nobody sends it later. With design 5 the same of a query that `execute_or_wait` cancels under the mutex, not every read that raises `Canceled` |
| `NoLockCycle` | the executor does not wait for the connection's lock with the mutex, in `execute_intent` or in a `settle_failure` that has something to settle, while the reader waits for the mutex with that lock |
| `NotInTransaction` | the executor sends nothing on the reader's connection inside the reader's transaction block |
| `SessionQuiet` | once `finalize(true)` has returned, the executor is not running the query |
| `NothingLeased` | when every thread is done, no lock or monitor is held, the executor leases nothing, and a query that was read has its log finished |
| `ReaderReturns` (liveness) | the reader gets to the end of its request |
| `AllReturn` (liveness) | so does every thread: none waits for a lock for ever |

On a pinned connection every thread borrows the connection of the test's thread, so the two owner properties say nothing there.

## Configurations

Every configuration has the reader, the executor, the third thread and two connections, or one when it is pinned. "Holds, 2,493 states" is the number of distinct states TLC visits, and "violated in 39 states" the length of the trace it reports.

### Current main

Each checks `UsedByOwner`, `NoFinalizedError`, `DeliveredOnce`, `AdapterNotNil`, `RetriesSpent`, `NoLockCycle`, `NotInTransaction`, `NothingLeased`, `SessionQuiet`, `ReaderReturns` and `AllReturn`.

| Configuration | What it allows | Result |
|---|---|---|
| `main` | a query that succeeds or fails; the reader has a lease, reads at any point or not at all | holds, 2,493 states |
| `main_fallback` | the reader has no lease, so its fallback checks a connection out, which may fail | holds, 7,193 states |
| `main_caller_runs` | the queue is full: the reader runs `execute_or_skip` on its lease | holds, 71 states |
| `main_caller_runs_fallback` | the same without a lease | holds, 271 states |
| `main_retries` | failures that can be retried, a budget of two | holds, 7,390 states |
| `main_retries_fallback` | the same with a budget of one and no lease | holds, 14,099 states |
| `main_cancel` | `cancel` at any point before the read, a retry | holds, 9,098 states |
| `main_session_waits` | `finalize(true)`, a retry | holds, 5,111 states |
| `main_in_transaction` | the reader reads inside a transaction block on its own connection | holds, 4,379 states |
| `pinned` | a transactional test, a retry, `finalize(true)`, and another thread of the test that checks the connection out and queries | holds, 12,952 states |
| `pinned_in_transaction` | a transactional test that reads inside a transaction block: the safety properties but `NoLockCycle`, without the liveness | holds, 5,244 states |

`main_cancel` checks `CanceledNeverSent` too, since #60648.

### Open at the pin

| Configuration | Differs from `main` in | Result |
|---|---|---|
| `lost_event` | the property | `EventReachesSubscribers` violated in 39 states |
| `double_event` | the property | `OneEvent` violated in 41 states |
| `reader_touches` | the property | `TouchedByOwner` violated in 15 states |
| `reader_settles` | no lease, the reader's connection may not be ready, and the property | `SettledByOwner` violated in 28 states |
| `pinned_deadlock` | pinned, and the reader may read inside a transaction block | `NoLockCycle` violated in 17 states |
| `pinned_reader_hangs` | the same | `ReaderReturns` violated: the two threads wait for each other for ever |
| `reader_fails_first` | no lease, and the reader's connection may not be ready | `NoFinalizedError` violated in 37 states |
| `reader_raises_early` | the reader's first attempt may raise before the `begin` of `execute_intent` | `UsedByOwner` violated in 34 states |
| `session_ends_elsewhere` | another thread may end the session | `AdapterNotNil` violated in 4 states |
| `executor_fails_first` | the executor's connection may not be ready | `NoFinalizedError` violated in 32 states |

### Fix designs

Each checks every property above but `TouchedByOwner`, with both liveness properties, unless the table says otherwise. The shapes are the eleven of main, and ten more: a connection that is not ready on either thread, a first attempt that raises before its `begin` on either thread, and a pinned connection with `caller_runs`, with `cancel`, or with a reader that has no lease.

| Configuration | Design | Shape | Result |
|---|---|---|---|
| `settle_escaped` | 1 | not ready on either thread, a retry; without the two event properties and `RetriedByOwner`, which are design 4's | holds, 6,141 states |
| `settle_escaped_fallback` | 1 | not ready, no lease; without the same three | holds, 9,537 states |
| `settle_escaped_raises_early` | 1 | a first attempt that raises early, a retry; without the same three | holds, 5,527 states |
| `settle_escaped_caller_runs` | 1 | not ready, `caller_runs` | holds, 98 states |
| `settle_escaped_pinned` | 1 | pinned, no lease, not ready, a retry | holds, 18,378 states |
| `lock_before_mutex` | 3 | pinned, a read inside a transaction block, a retry, `finalize(true)` | holds, 17,015 states |
| `lock_before_mutex_caller_runs` | 3 | pinned, `caller_runs`, a transaction block | holds, 553 states |
| `finish_failed_log` | 4 | a retry budget of two | holds, 4,624 states |
| `finish_failed_log_fallback` | 4 | a retry, no lease | holds, 10,411 states |
| `finish_failed_log_session_waits` | 4 | a retry, `finalize(true)` | holds, 3,183 states |
| `ended_cancels` | 5 | another thread may end the session, a retry; without the two event properties, `SettledByOwner` and `RetriedByOwner`, as in the seven below | holds, 7,030 states |
| `ended_cancels_fallback` | 5 | the same, no lease | holds, 11,439 states |
| `ended_cancels_caller_runs` | 5 | the same, `caller_runs` | holds, 158 states |
| `ended_cancels_cancel` | 5 | the same, `cancel`, a retry | holds, 12,395 states |
| `ended_cancels_session_waits` | 5 | the same, and the reader ends it with `finalize(true)`, a retry | holds, 7,150 states |
| `ended_cancels_in_transaction` | 5 | the same, a read inside a transaction block | holds, 6,592 states |
| `ended_cancels_pinned` | 5 | the same, pinned, a retry, `finalize(true)` | holds, 29,102 states |
| `ended_cancels_session_stays` | 5 | as `ended_cancels`, but only the reader ends the session | holds, 3,275 states |

The four together with #60648, one configuration for each shape. In these the session ends only when the reader ends it:

| Configuration | Result | Configuration | Result |
|---|---|---|---|
| `fixed_main` | holds, 1,340 states | `fixed_pinned_in_transaction` | holds, 17,129 states |
| `fixed_fallback` | holds, 5,307 states | `fixed_pinned_caller_runs` | holds, 530 states |
| `fixed_caller_runs` | holds, 77 states | `fixed_pinned_cancel` | holds, 18,546 states |
| `fixed_caller_runs_fallback` | holds, 281 states | `fixed_pinned_fallback` | holds, 19,053 states |
| `fixed_retries` | holds, 3,939 states | `fixed_not_ready` | holds, 3,728 states |
| `fixed_retries_fallback` | holds, 10,281 states | `fixed_not_ready_fallback` | holds, 7,767 states |
| `fixed_cancel` | holds, 4,230 states | `fixed_not_ready_caller_runs` | holds, 107 states |
| `fixed_session_waits` | holds, 2,702 states | `fixed_not_ready_cancel` | holds, 3,176 states |
| `fixed_in_transaction` | holds, 2,401 states | `fixed_raises_early` | holds, 3,132 states |
| `fixed_pinned` | holds, 13,433 states | `fixed_raises_early_caller_runs` | holds, 103 states |
| | | `fixed_raises_early_fallback` | without `RetriedByOwner`: holds, 7,927 states |

The four together when another thread may end the session at any point, with `AdapterNotNil`:

| Configuration | Shape | Result |
|---|---|---|
| `fixed_session_ends` | not ready on the executor, a retry | holds, 7,082 states |
| `fixed_session_ends_fallback` | not ready on either thread, no lease | holds, 16,229 states |
| `fixed_session_ends_cancel` | not ready, `cancel` | holds, 7,499 states |
| `fixed_session_ends_caller_runs` | not ready, `caller_runs` | holds, 234 states |
| `fixed_session_ends_pinned` | pinned, a read inside a transaction block, a retry, `finalize(true)` | holds, 38,204 states |
| `fixed_session_ends_raises_early` | a first attempt that raises early, a retry | holds, 6,980 states |

What the four leave, and the what-if of a retry that raises early:

| Configuration | What it is | Result |
|---|---|---|
| `fixed_retry_asked_after_checkin` | the four designs, a fallback without a lease that raises early | `RetriedByOwner` violated in 18 states |
| `retry_raises_early_session_stays` | main, the what-if on the executor | `UsedByOwner` violated in 34 states |
| `retry_raises_early` | main, the what-if on the executor, another thread may end the session | `UsedByOwner` violated in 35 states |
| `retry_raises_early_settled` | design 1 alone, the what-if on the executor | `UsedByOwner` violated in 32 states |
| `fixed_retry_given_up` | the four designs, the what-if on the executor, a budget of two | `RetriesSpent` violated in 26 states |
| `fixed_retry_raises_early` | the four designs, the same what-if with a session that may end, a budget of two; without `RetriesSpent` | holds, 9,780 states |
| `fixed_retry_raises_early_reader` | the four designs, the what-if on either thread, no lease, a budget of two; without `RetriesSpent` | holds, 19,697 states |

### Replay

| Configuration | Differs from `main` in | Result |
|---|---|---|
| `before_60600` | `CastBeforeRelease = FALSE`, and `CancelSettles = FALSE` as the code was then | `UsedByOwner` violated in 24 states |
| `before_60648` | `CancelSettles = FALSE`, and the reader may cancel | `CanceledNeverSent` violated in 15 states |

## Findings at the pin

### A failed query's event is lost, or published twice

`lost_event` and `double_event`. The executor leaves the log of a failed query open: `deliver_failure` does not call `finish_log`. Its checkin finishes it, in `finalize_remaining_intents`, after `@mutex.unlock`. The reader's `ensure_result` finishes the same log, on the executor's connection, under no lock. `finish_log` is a test of `@finalized`, then the write, then `finish_intent_log`, which reads the handle from the intent, clears it and finishes it.

The reader that tests `@finalized` after the executor wrote it skips the log, publishes an empty buffer and raises. The event the executor then adds is never published: reading the result again raises at once, since `@outcome_handled` is set.

```mermaid
sequenceDiagram
  autonumber
  participant R as reader
  participant I as QueryIntent
  participant E as executor thread
  participant B as EventBuffer
  Note over E: holds the intent's mutex
  E->>I: deliver_failure: @error, @raw_result_available = true
  E->>I: @mutex.unlock
  Note over E: holds the session's read lock, and from its checkin<br/>the pool's monitor. The reader holds no lock
  R->>I: execute_or_wait: available, and the mutex is free
  R->>B: flush: nothing
  E->>I: checkin, finalize_remaining_intents:<br/>finish_log sets @finalized = true
  R->>I: finish_log(exception: @error): @finalized, so it returns
  R->>B: flush: nothing
  R->>R: raise @error
  rect rgb(255, 225, 225)
    E->>B: finish_intent_log: handle.finish adds the event
    Note over R,B: ✗ EventReachesSubscribers: nobody flushes the buffer again
  end
```

When both test `@finalized` before either writes it, both go on, and both read the handle before either clears it:

```mermaid
sequenceDiagram
  autonumber
  participant R as reader
  participant I as QueryIntent
  participant E as executor thread
  participant B as EventBuffer
  E->>I: deliver_failure, @mutex.unlock
  Note over E: holds the session's read lock, and from its checkin<br/>the pool's monitor. The reader holds no lock
  R->>I: finish_log: @finalized is false
  E->>I: checkin, finalize_remaining_intents:<br/>finish_log: @finalized is false
  R->>I: @finalized = true
  R->>I: finish_intent_log: handle = intent.log_handle
  E->>I: @finalized = true
  E->>I: finish_intent_log: handle = intent.log_handle
  R->>I: intent.log_handle = nil
  R->>B: handle.finish: the event
  E->>I: intent.log_handle = nil
  rect rgb(255, 225, 225)
    E->>B: handle.finish: the same event again
    Note over R,B: ✗ OneEvent: the reader's flush publishes it twice
  end
```

`failed_query_event_test.rb` has a test for each, and a control with one event when the reader arrives after the checkin.

### The reader still uses the executor's connection

`reader_touches`. #60600 moved the cast. `ensure_result` still calls `adapter.handle_warnings`, and on a failure `finish_log`, which calls `adapter.finish_intent_log` and changes the connection's `@unfinalized_intents`. `@adapter` is the executor's connection, which is back in the pool by then, or in another thread's hands.

```mermaid
sequenceDiagram
  autonumber
  participant R as reader
  participant I as QueryIntent
  participant E as executor thread
  participant C as executor's connection
  participant O as third thread
  E->>C: perform_query, deliver_result, cast_before_release
  E->>I: @mutex.unlock
  E->>C: checkin: @owner = nil
  O->>C: checkout: @owner is the third thread
  R->>I: execute_or_wait: available
  rect rgb(255, 225, 225)
    R->>C: ensure_result: adapter.handle_warnings(self, @warnings)
    Note over R,O: ✗ TouchedByOwner: the reader is not the connection's owner
  end
```

`handle_warnings` reads `ActiveRecord.db_warnings_action` and calls it for each warning; it sends nothing itself. What the property is for is the owner check of [#60621](https://github.com/rails/rails/pull/60621) (`0d690b5060c6`), which this pin has and the model does not. As merged, the check is the lock of a connection that is not pinned, `ConcurrentUseCheck#synchronize` (`abstract_adapter.rb` 325): it sees a use that takes the connection's `@lock`, and raises when the owner is inside that lock. Of the kinds below, `query` and `dirty` take the lock, and so does a `cast` that sends a query. `log`, `warnings`, `retry` and `config` do not, so the check does not see the reader's calls of those four: `reader_touches_test.rb` passes on the pin as it did before the check. The model marks each use of a connection with its kind, so that the check can be added as a switch over the same steps:

| Kind | Ruby | By a thread that does not own the connection, on main |
|---|---|---|
| `query`, `cast` | `perform_query`, `cast_result` | never in the eleven configurations of main: `UsedByOwner`. A fallback that raises before it sends is the exception: `reader_raises_early` |
| `dirty` | `settle_failure`, which marks the transaction dirty | the reader, when its fallback checked a connection out, failed on it and checked it in: `reader_settles`, 28 states |
| `log` | `start_intent_log`, `finish_intent_log` | the reader, on a failed query |
| `warnings` | `handle_warnings` | the reader, on every scheduled query the executor ran |
| `retry` | `attempt_retry`, from the reader's `pump_retries` | the reader, on a failure it finds before the executor's checkin finalizes it |
| `config` | `async_enabled?`, from `future_result` | the reader, when the executor is done before `select_all` returns |

The trace TLC reports for `reader_touches` is the last of these, which is the shortest: 15 states. The diagram above and `reader_touches_test.rb` are `handle_warnings`.

### In a transactional test, reading inside a transaction block deadlocks

`pinned_deadlock` and `pinned_reader_hangs`. The executor takes the intent's mutex, then the pinned connection's lock, in `execute_intent`. `within_new_transaction` holds that lock for the whole block, and the reader takes the mutex inside it.

```mermaid
sequenceDiagram
  autonumber
  participant R as test thread, the reader
  participant I as QueryIntent
  participant E as executor thread
  participant C as pinned connection
  R->>E: select_all(async: true): post
  E->>C: with_connection: checkout returns the pinned connection
  E->>I: @mutex.try_lock
  Note over E: holds the intent's mutex
  E->>C: execute_intent: start_intent_log
  R->>C: transaction do: within_new_transaction,<br/>@connection.lock.synchronize
  Note over R: holds the connection's @lock
  R->>I: future.result: execute_or_wait, @mutex.synchronize
  rect rgb(255, 225, 225)
    E->>C: @lock.synchronize
    Note over R,C: ✗ NoLockCycle: the executor waits for the lock with the mutex,<br/>the reader for the mutex with the lock
  end
```

Outside a transaction block the same test is safe: the reader holds the lock only for the length of a query. So is the application, where the executor has a connection of its own and its lock never waits: a `ConcurrentUseCheck` since #60621, which the model has as the `NullLock` it was (`main_in_transaction`).

`pinned_deadlock_test.rb` gets out of it with a `Timeout` of one second around the read; a test suite waits for ever.

### A connection that is not ready leaves the intent pending and finalized

`executor_fails_first` and `reader_fails_first`. When `ensure_connection_ready` raises, the `rescue Exception` of `execute_intent` calls `finish_log(exception: error)`. `settle_failure` does nothing there, since `@error` is not set yet, and `@finalized` becomes true. The rescue of `execute_or_skip` then sets `@error` and nothing else. The intent is still `pending?`.

On the executor that needs no interleaving. The reader finds the intent pending, falls back, sends the query, and `deliver_result` raises `FinalizedError`. The reader sees that, not `ConnectionFailed`.

The reader's fallback has the same rescue, and its `ensure_result` settles the failure in `pump_retries`, after it has unlocked the mutex. An executor that gets to the intent in between finds it pending, sends the query and raises `FinalizedError`, which becomes `@error`:

```mermaid
sequenceDiagram
  autonumber
  participant R as reader
  participant I as QueryIntent
  participant E as executor thread
  participant S as server
  Note over R: holds the intent's mutex
  R->>I: execute_or_wait: pending?, the fallback
  R->>R: execute_intent: ensure_connection_ready raises
  R->>I: finish_log(exception: error): @finalized = true
  R->>I: rescue: @error = error
  Note over R: holds no lock
  E->>I: execute_or_skip: pending? three times, @mutex.try_lock
  E->>S: perform_query
  rect rgb(255, 225, 225)
    E->>I: deliver_result raises FinalizedError
    Note over R,S: ✗ NoFinalizedError: the query ran and nobody gets its result
  end
  E->>I: rescue: @error = FinalizedError
  R->>I: pump_retries: settle_failure
  R->>R: raise @error: FinalizedError
```

The log the executor started for that query is never finished either: `log_handle` stays set. In `failed_before_send_test.rb` the reader gives its lease back first, as in the configuration, so that its fallback checks a connection out and in.

### A fallback that raises before it sends lets the reader cast on the executor's connection

`reader_raises_early`. `execute_intent` calls `type_casted_binds` and `materialize_transactions` before its `begin`, so an error of theirs does not go through the `rescue Exception` that finalizes the intent. On the reader's fallback the `rescue` of `execute_or_wait` sets `@error` and nothing else, since `@adapter` is set. The intent is still `pending?`, and the reader goes on into `ensure_result`, past the mutex. An executor that runs the intent now delivers a result, which clears `@error`, and the reader casts it.

```mermaid
sequenceDiagram
  autonumber
  participant R as reader
  participant I as QueryIntent
  participant E as executor thread
  participant C as executor's connection
  Note over R: holds the intent's mutex
  R->>I: execute_or_wait: pending?, the fallback
  R->>R: execute_intent: materialize_transactions raises
  R->>I: rescue: @error = error, and the intent stays pending
  Note over R: holds no lock
  E->>I: execute_or_skip: pending? three times, @mutex.try_lock
  R->>I: ensure_result, pump_retries: settle_failure
  E->>C: perform_query
  E->>I: deliver_result: @error = nil
  R->>I: ensure_result: no @error, so cast_result
  rect rgb(255, 225, 225)
    R->>C: adapter.send(:cast_result, @raw_result)
    Note over R,C: ✗ UsedByOwner: the executor holds the connection
  end
```

The reader gets rows, and never the error its own attempt raised. The third test of `failed_before_send_test.rb` is this trace, with `materialize_transactions` made to raise on the reader's thread.

### A session that another thread ends leaves the reader without an adapter

`session_ends_elsewhere`. From `async_schedule!` until somebody runs the query, `@adapter` is `nil`. A session that ends in that time makes the intent not `pending?`, and two places then call the adapter anyway.

The first is `future_result`, which `select_all` calls right after it has posted the query: the intent is not pending, so it asks `can_run_async?`, which is `adapter.async_enabled?`. That is the trace TLC reports, in 4 states.

```mermaid
sequenceDiagram
  autonumber
  participant R as reader
  participant I as QueryIntent
  participant S as Session
  participant O as another thread
  R->>I: select_all(async: true): async_schedule!, @adapter = nil
  O->>S: finalize: @active.make_false
  R->>I: future_result: pending? is false
  rect rgb(255, 225, 225)
    R->>I: can_run_async?: adapter.async_enabled?
    Note over R,O: ✗ AdapterNotNil: NoMethodError, undefined method async_enabled? for nil
  end
```

The second is one call later. `FutureResult#result` tests `canceled?`, and `execute_or_wait` tests `pending?` with the mutex. A session that ends between the two makes the intent neither, nobody runs the query, and `ensure_result` calls `adapter.handle_warnings`: `NoMethodError` again.

A session belongs to the thread that scheduled the query, and that thread ends it. So the reader here is another thread that was handed the future, or the request's thread when something else ends its session. `session_ends_test.rb` has a test for each of the two, with the session ended from another thread at that point; in the second, reading the future again raises `Canceled`. Design 5 is for both.

## Fix designs

Four designs, numbered 1, 3, 4 and 5, each a switch that is `FALSE` on main. Design 2, for `cancel`, merged as [#60648](https://github.com/rails/rails/pull/60648) and is under [the replays](#replay-60648-cancel-settles-the-intent). Each design was checked alone and with the others, on a main that has #60648, in 21 shapes: the eleven of main, and ten more with a connection that is not ready, a first attempt that raises early, and a pinned connection with `caller_runs`, `cancel` or a reader without a lease. Design 5 was checked in the same 21 shapes with another thread that may end the session at any point, alone and on top of design 1, of 3, of 4, of 1 with 4, and of the three. The Rails diff of each is in `designs/`, against `fa97e1c4ddc`; all apply to `6fa15bd5620` too, where none of the files the model covers has changed.

| Design | Switch | Diff | Fixes, alone | In how many of the 21 shapes |
|---|---|---|---|---|
| 1 | `SettleEscaped` | `designs/1_settle_escaped.diff` | `NoFinalizedError`, and with it `NothingLeased`; `SettledByOwner`; `UsedByOwner` after an early raise | 8, 5 and 2 |
| 3 | `LockBeforeMutex` | `designs/3_lock_before_mutex.diff` | `NoLockCycle`, and the two liveness properties | 2 |
| 4 | `FinishFailedLog` | `designs/4_finish_failed_log.diff` | `OneEvent`, `EventReachesSubscribers`, `RetriedByOwner` | 10 |
| 5 | `EndedCancels` | `designs/5_ended_cancels.diff` | `AdapterNotNil` | 21, when another thread may end the session |

No design alone makes a property fail that holds on main, in any shape. With the four, every property but `TouchedByOwner` holds in every shape, with one exception: `RetriedByOwner` in `fixed_raises_early_fallback`, which is described under design 1. `TouchedByOwner` stays violated by `handle_warnings` (`reader_touches`). Design 5 removes the call of `async_enabled?` on the executor's connection. Designs 1 and 4 have since merged together as [#60652](https://github.com/rails/rails/pull/60652) (`2aec7ea9288`), after this pin: their replay is pending, and they are designs here until it is done. `designs/1_and_4.diff` and `designs/all.diff` are the combinations; `all.diff` is the four. Design 5 touches different lines of `query_intent.rb` from the others and applies independently.

### 1. An exception out of `run_query!` makes the result available

For `executor_fails_first`, `reader_fails_first`, `reader_settles` and `reader_raises_early`. Both rescues set `@raw_result_available = true`, so an intent whose attempt raised is no longer `pending?` and nobody runs it again.

```ruby
# execute_or_skip
rescue => error
  @error = error
  @raw_result_available = true

# execute_or_wait
rescue => error
  @error = error
  @raw_result_available = true
  @finalized = true unless @adapter
```

```mermaid
sequenceDiagram
  autonumber
  participant R as reader
  participant I as QueryIntent
  participant E as executor thread
  participant C as executor's connection
  Note over E: holds the intent's mutex
  E->>C: execute_intent: ensure_connection_ready raises
  E->>I: finish_log(exception: error): @finalized = true
  alt on main
    E->>I: rescue: @error = error
    E->>I: @mutex.unlock
    R->>I: execute_or_wait: pending?, so the fallback
    R->>R: perform_query on its own connection
    rect rgb(255, 225, 225)
      R->>I: deliver_result raises FinalizedError
      Note over R,C: ✗ NoFinalizedError
    end
  else design 1
    E->>I: rescue: @error = error,<br/>@raw_result_available = true
    E->>I: @mutex.unlock
    R->>I: execute_or_wait: not pending?
    R->>R: ensure_result: raise @error, the ConnectionFailed
  end
```

The reader's side is the same line. Its fallback that failed is settled inside the mutex, so the `settle_failure` of its `pump_retries` has nothing left to do on a connection it has checked in (`reader_settles`), and an executor that comes next skips the intent (`reader_fails_first`, `reader_raises_early`).

What it leaves: a fallback without a lease that raised before its `begin` still calls `attempt_retry` on the connection it checked in, from the `pump_retries` of `ensure_result` (`fixed_retry_asked_after_checkin`, 18 states). The intent is not finalized there, since nothing started its log. `attempt_retry` returns false for a query with no retry budget, so nothing follows from it; it is one more call for the owner check of #60621.

### 3. The connection's lock before the intent's mutex

For `pinned_deadlock` and `pinned_reader_hangs`. `execute_or_skip` takes the connection's lock around the `try_lock` and everything the mutex guards. Outside a transactional test that lock was `NullLock`, as it is in the model, and nothing changes. Since #60621 it is a `ConcurrentUseCheck`, which has its paragraph below.

```ruby
@pool.with_connection do |connection|
  connection.lock.synchronize do
    return unless @mutex.try_lock
    begin
      # as today
    ensure
      @mutex.unlock
    end
  end
end
```

```mermaid
sequenceDiagram
  autonumber
  participant R as test thread, the reader
  participant I as QueryIntent
  participant E as executor thread
  participant C as pinned connection
  participant P as ConnectionPool
  E->>P: with_connection: checkout
  Note over E: holds the connection's @lock, then the pool's monitor inside it,<br/>and neither once checkout has returned
  alt on main
    E->>I: @mutex.try_lock
    R->>C: transaction do: @lock.synchronize
    R->>I: future.result: @mutex.synchronize waits
    rect rgb(255, 225, 225)
      E->>C: execute_intent: @lock.synchronize waits
      Note over R,C: ✗ NoLockCycle
    end
  else design 3, the executor first
    E->>C: connection.lock.synchronize
    E->>I: @mutex.try_lock
    R->>C: transaction do: @lock.synchronize waits
    E->>C: execute_intent, deliver_result, cast_before_release
    E->>I: @mutex.unlock
    E->>C: the end of the lock's block
    R->>I: future.result: the result is there
  else design 3, the reader first
    R->>C: transaction do: @lock.synchronize
    E->>C: connection.lock.synchronize waits
    R->>I: future.result: pending?, so the fallback runs the query
    R->>C: the end of the transaction block
    E->>I: @mutex.try_lock, not pending?, @mutex.unlock
  end
```

**The order of the locks, with `checkout`.** The model has the pinned `checkout` as its three steps: the connection's lock, the pool's monitor inside it, and the return out of both. With design 3 the order is the same on every thread, and the pool's monitor is always the innermost:

| Thread | Takes, in order |
|---|---|
| executor | the session's read lock; in `checkout` the connection's lock then the pool's monitor, both released; the connection's lock; the mutex, by `try_lock` only; the connection's lock again in `execute_intent`, which is reentrant |
| reader inside `transaction do` | the connection's lock; the mutex, which it waits for |
| reader's fallback without a lease | the mutex; in `checkout` the connection's lock then the pool's monitor |
| another thread of the test | in `checkout` the connection's lock then the pool's monitor; the connection's lock for its query |

The one place where a thread takes the connection's lock while it holds the mutex is the reader's fallback. The executor that holds the lock then does not wait for the mutex: its `try_lock` fails and it lets the lock go. `fixed_pinned_fallback` and `lock_before_mutex` hold `NoLockCycle`, `ReaderReturns` and `AllReturn` with the third thread checking out and querying at any point. `unpin_connection!` takes the two in the same order; it is not in the model.

**With the owner check of #60621.** The model does not have it, so this is from reading the pin and from the Ruby runs on it. Outside a transactional test the connection's lock is now a `ConcurrentUseCheck` (`abstract_adapter.rb` 315). Its `synchronize` (325) never waits. For the connection's `@owner` it marks the owner as inside for the length of the block, and yields at once when the owner is inside already. For any other thread it raises when the owner is inside. The executor takes the lock of design 3 inside `with_connection`, which has leased the connection to it (`lease`, 431). It is the owner, so the check cannot raise for it, and the locks it takes inside that block, in `execute_intent` (`database_statements.rb` 755), `deliver_result` and `settle_failure`, are the reentrant case. A connection pinned with a lock keeps its `ThreadMonitor` (`connection_pool.rb` 437, `abstract_adapter.rb` 297), so the deadlock and its fix are as above.

What the design changes there is how long the executor counts as inside: the whole of its section, where today it is each query and the checkin (`connection_pool.rb` 760). The mutex keeps the reader out of that section, but for the moment between `@mutex.unlock` and the end of the lock's block. The one call of the reader that takes the lock of the executor's connection is `settle_failure` (`query_intent.rb` 407), for a failure nobody settled. With design 1 the executor leaves none: `SettledByOwner` holds in every shape. Without it, by reading, the same call can already raise on the pin when it lands inside the executor's checkin; no test here reaches that.

**It changes one test of Rails.** `test_load_async_instrumentation_is_thread_safe` in `load_async_test.rb` holds the executor inside `start_intent_log` until the test's thread has run `Post.count`. With design 3 the executor is inside the pinned connection's lock there, `Post.count` waits for that lock, and the test hangs: on SQLite and on PostgreSQL, with design 3 alone and with the designs together. Nothing outside a test parks the executor on the test's thread. The same test with the executor let go after half a second passes with design 3 and with the designs together (run on `fee38901ff7`), so a PR for design 3 has to change how that test holds the executor. It is also the cost of the design: in a transactional test, a query of the test's thread now waits for the executor's `start_intent_log` as well as for its query.

### 4. The executor finishes the log of a failure before it unlocks the mutex

For `lost_event` and `double_event`.

```ruby
    run_query!
    pump_retries
    cast_before_release
    finish_log(exception: @error) if @error
  end
rescue => error
  @error = error
  finish_log(exception: error) if @adapter
ensure
```

```mermaid
sequenceDiagram
  autonumber
  participant R as reader
  participant I as QueryIntent
  participant E as executor thread
  participant B as EventBuffer
  Note over E: holds the intent's mutex
  E->>I: deliver_failure, pump_retries, cast_before_release
  alt on main
    E->>I: @mutex.unlock
    R->>I: execute_or_wait: available, and the mutex is free
    E->>I: checkin, finalize_remaining_intents:<br/>finish_log sets @finalized = true
    R->>I: finish_log(exception: @error): @finalized, so it returns
    R->>B: flush: nothing, then raise @error
    rect rgb(255, 225, 225)
      E->>B: handle.finish adds the event
      Note over R,B: ✗ EventReachesSubscribers
    end
  else design 4
    E->>I: finish_log(exception: @error): @finalized = true
    E->>B: handle.finish adds the event
    E->>I: @mutex.unlock
    R->>I: execute_or_wait: available, and the mutex is free
    R->>B: flush: the one event
    R->>I: finish_log: @finalized, so it returns
    R->>R: raise @error
  end
```

The reader's fast path already waits for the mutex, since #60600, so it sees a log that is finished or one nobody else will touch. The reader then finds the intent finalized, and its `pump_retries` no longer calls `attempt_retry` on the executor's connection: `RetriedByOwner` holds in ten of the twelve shapes where main violates it. The other two are those of a first attempt that raises early, where nothing has finalized the intent.

The line in the `rescue` is for an error that did not go through the `rescue Exception` of `execute_intent`, which is what finalizes the others.

`finish_log` itself does not raise in the model. In Ruby `finish_intent_log` clears the handle before it reads `exception.message` and calls `handle.finish`; an error there, in the new call inside the `begin`, would go to the `rescue`, whose own `finish_log` finds the intent finalized, and the event would be lost as it is today when the same error is raised in the executor's checkin.

### 5. Reading a skipped query raises `Canceled`

For `session_ends_elsewhere`. Rails already says what a query is whose session ended: `canceled?`, and `FutureResult#result` raises `FutureResult::Canceled` for it. That is what the request's own thread gets after an exception ended its request (`connection_management_test.rb`, "cancel asynchronous queries if an exception is raised"), and what the reader of the finding gets today when it reads a second time. In the two races the intent is no longer pending, but no thread has picked up a connection. The design makes both give the same answer as everywhere else:

```ruby
def future_result
  # A scheduled intent can still be waiting for an adapter when its
  # session ends. Let the future report the cancellation.
  if @session
    FutureResult.new(self)
  else
    FutureResult.wrap(cast_result)
  end
end

# execute_or_wait, with the mutex
if pending?
  # the fallback, as today
elsif @raw_result_available || @adapter
  # Result was computed by background thread while we waited for mutex
  @lock_wait = Process.clock_gettime(Process::CLOCK_MONOTONIC, :float_millisecond) - start
else
  # The session ended before anybody ran the query, and nobody will.
  raise FutureResult::Canceled
end
```

```mermaid
sequenceDiagram
  autonumber
  participant R as reader
  participant I as QueryIntent
  participant S as Session
  participant O as another thread
  R->>I: select_all(async: true): async_schedule!, @adapter = nil
  alt on main, the session ends before select_all returns
    O->>S: finalize: @active.make_false
    R->>I: future_result: pending? is false
    rect rgb(255, 225, 225)
      R->>I: can_run_async?: adapter.async_enabled?
      Note over R,O: ✗ AdapterNotNil: NoMethodError out of select_all
    end
  else design 5, the same
    O->>S: finalize: @active.make_false
    R->>I: future_result: @session is set, so a FutureResult
    R->>I: result: canceled?, so raise Canceled
  else on main, the session ends inside FutureResult#result
    R->>I: result: canceled? is false
    O->>S: finalize: @active.make_false
    Note over R: holds the intent's mutex
    R->>I: execute_or_wait: pending? is false, so nothing to do
    Note over R: holds no lock
    rect rgb(255, 225, 225)
      R->>I: ensure_result: adapter.handle_warnings
      Note over R,O: ✗ AdapterNotNil: NoMethodError out of result
    end
  else design 5, the same
    R->>I: result: canceled? is false
    O->>S: finalize: @active.make_false
    Note over R: holds the intent's mutex
    R->>I: execute_or_wait: not pending?, no result and no @adapter:<br/>raise Canceled
    R->>I: rescue: @error = Canceled,<br/>@raw_result_available = true, @finalized = true
    Note over R: holds no lock
    R->>I: ensure_result: no adapter is asked, raise @error
  end
```

**What the caller sees.** Before: `NoMethodError`, undefined method `async_enabled?` for nil, out of `select_all(async: true)` and so out of `Relation#load_async`; or undefined method `handle_warnings` for nil out of the first read, and `Canceled` out of the second. After: `select_all` and `load_async` return, the future is `canceled?`, and every read raises `FutureResult::Canceled`. In both tests the executor has not started the query and never sends it.

A cancelled read does not stop a running executor. It can pass its last `pending?` with the mutex, then another thread can end the session before `@adapter = connection`. The reader can already get `Canceled` from `FutureResult#result` when the executor sends the query. Only the second branch of the fix, inside `execute_or_wait`, holds the mutex and knows nobody will send it.

**Why `@session`.** `select_all` calls `execute!` before `future_result`. Only `async_schedule!` sets `@session`, so it records the decision `execute!` already made. An unscheduled query still returns `FutureResult.wrap(cast_result)`. A scheduled one returns a future even if the executor has finished or the session has ended. There is no second check of `async_enabled?` on a possibly different connection.

**Why check under the mutex.** A reader already past `canceled?` can find a result, or an adapter with a failure that nobody has settled yet. It still handles either as before. Only if neither is there and `pending?` is false has the session ended before anybody ran the query. The existing `rescue` of `execute_or_wait` settles it: it sets `@raw_result_available` and `@finalized` for an error without an adapter, on main and with design 1, and `ensure_result` asks an adapter nothing for an intent like that.

Skipping warnings with `adapter&.` would still leave `cast_result` with nothing to cast. Running the fallback on the reader's connection instead would start a query for a session that is over.

### 1 and 4 belong in one pull request

They change the same `rescue` of `execute_or_skip`, and design 1 without design 4 leaves an intent that is available and not finalized, which is what the reader's `pump_retries` acts on.

The model has that as a what-if: an executor whose retry raises before the `begin` of `execute_intent`, so that nothing finalizes the intent, with an error the adapter would retry. The reader is then granted the retry and runs the query on the executor's connection. Main has the route already, between two writes of the executor's checkin: `finish_log` sets `@raw_result_available` in `settle_failure`, and `@finalized` after it (`retry_raises_early_session_stays`, 34 states). Design 1 alone does not close it. It sets `@raw_result_available` in the `rescue`, so the route is open from the `@mutex.unlock` to the end of the checkin (`retry_raises_early_settled`, 32 states). Design 4's line in the same `rescue` closes it, alone or with design 1:

```mermaid
sequenceDiagram
  autonumber
  participant R as reader
  participant I as QueryIntent
  participant E as executor thread
  participant C as executor's connection
  Note over E: holds the intent's mutex
  E->>I: pump_retries: reset_for_retry, run_query!
  E->>E: execute_intent raises before its begin
  alt on main
    E->>I: rescue: @error = error
    E->>I: @mutex.unlock
    E->>I: checkin, finish_log: settle_failure,<br/>@raw_result_available = true
    R->>I: execute_or_wait: available, and the mutex is free
    R->>C: pump_retries: not @finalized, attempt_retry is granted
    E->>I: @finalized = true
    rect rgb(255, 225, 225)
      R->>C: run_query!: perform_query
      Note over R,C: ✗ UsedByOwner: the executor is inside its checkin
    end
  else design 1 alone
    E->>I: rescue: @error = error, @raw_result_available = true
    E->>I: @mutex.unlock
    R->>I: execute_or_wait: available, and the mutex is free
    R->>C: pump_retries: attempt_retry is granted
    rect rgb(255, 225, 225)
      R->>C: run_query!: perform_query
      Note over R,C: ✗ UsedByOwner, in every schedule in which the reader arrives before the checkin
    end
  else designs 1 and 4
    E->>I: rescue: @error = error, @raw_result_available = true
    E->>I: finish_log(exception: error): @finalized = true
    E->>I: @mutex.unlock
    R->>I: pump_retries: @finalized, so no retry
    R->>R: raise @error
  end
```

`fixed_retry_raises_early` and `fixed_retry_raises_early_reader` hold, with a budget of two. What the two designs give up is the retry: the executor finalizes a failure that could have been retried with the budget that is left (`fixed_retry_given_up`, `RetriesSpent` in 26 states), where main lets the reader retry it, on a connection it does not hold. Those two configurations leave out `RetriesSpent`, but check `AdapterNotNil` with design 5.

It is a what-if because nothing found in the Ruby raises there on a retry. What `execute_intent` runs before its `begin` is `processed_sql`, which is memoized, `type_casted_binds` and `materialize_transactions`, and none was found to raise an error that `retryable_failure?` accepts on a retry of a scheduled query. Outside a transactional test the executor's connection has no transaction to materialize. On a first attempt the same three can raise, which is `reader_raises_early`, and there design 4's line is what keeps the reader from asking the executor's connection for a retry: without it `RetriedByOwner` fails (mutation 4c below).

### The checks have teeth

The mutations of 1, 3 and 4 were checked before #60648 merged, with its switch on. Those of 5 were checked after it, with another thread that can end the session. The mutations of what #60648 merged are under its replay. "Holds" is said where a mutation changes nothing the model can see.

| | Mutation | Shape | Breaks |
|---|---|---|---|
| 1a | the executor's rescue does not set `@raw_result_available` | not ready | `NoFinalizedError`, `NothingLeased` |
| 1b | the reader's rescue sets it only `unless @adapter`, as on main | not ready, no lease | `SettledByOwner`, `NoFinalizedError`, `NothingLeased` |
| 1b | the same | a first attempt that raises early | also `UsedByOwner`, `RetriesSpent`, the two event properties |
| 3a | the connection's lock after the `try_lock` | pinned, in a transaction | `NoLockCycle`, the liveness |
| 3b | the lock released before `@mutex.unlock` | pinned, in a transaction | holds: by then the executor waits for nothing |
| 3c | `@mutex.lock` in place of `try_lock`, with the connection's lock | pinned, in a transaction | the liveness |
| 3d | the lock not released when the `try_lock` fails | pinned, in a transaction | `NothingLeased`, the liveness |
| 4a | no `finish_log` after a failure that was delivered | main | `OneEvent`, `EventReachesSubscribers`, `RetriedByOwner` |
| 4b | `finish_log` after `@mutex.unlock` | main | the same three |
| 4c | no `finish_log` in the `rescue` | not ready | holds: `execute_intent` has finalized the intent |
| 4c | the same | a first attempt that raises early | `RetriedByOwner` |
| 4c | the same | the what-if, a retry that raises early | `UsedByOwner`, `NoFinalizedError`, `RetriesSpent` and four more |
| 4d | `finish_log` before `cast_before_release` | a retry budget of two | holds: nothing is cast after a failure |
| 4e | `finish_log` before `pump_retries` | a retry budget of two | `RetriesSpent` |
| 5a | `future_result` as on main | another thread may end the session: main, a retry, not ready, no lease, `caller_runs` | `AdapterNotNil` in all five |
| 5b | no raise in `execute_or_wait` | the same five | `AdapterNotNil` in four; holds with `caller_runs`, where the reader that finds the session active runs the query itself |
| 5c | the raise `unless @raw_result_available`, whatever `@adapter` is | the same five | holds with the other designs. With design 5 alone and a connection that is not ready, `CanceledNeverSent`: the executor sent the query and failed before sending its retry. The reader would replace that error with `Canceled` |
| 5d | the raise `unless @adapter`, whatever `@raw_result_available` is | the same five | holds: the reader skips this branch after a failed fallback checkout, and `cancel` has already set `Canceled` |
| 5e | the raise whenever the intent is not pending | the same five | `CanceledNeverSent` in four: a reader gets `Canceled` for a query that was sent |

### The designs in Ruby

`designs/fixed_test.rb` has a test for what each design is for, and two controls: another thread of a transactional test whose checkout waits for the connection's lock while the executor runs, and which then queries, and a reader that was past `canceled?` when the session ended and whose query the executor had run, which gets its rows. On `fa97e1c4ddc` its nine tests give five failures and two errors; with a design's diff its own tests pass and the others do not; with the four all nine pass. Three runs of each, with the same result.

The tests of the hazards fail where they should: `failed_before_send_test.rb` with design 1, `pinned_deadlock_test.rb` with 3, two of the three tests of `failed_query_event_test.rb` with 4, whose third is a control, and `session_ends_test.rb` with 5. Each design leaves the other files as they are. `reader_touches_test.rb`, `cast_before_release_test.rb` and `cancel_test.rb` pass with the four.

Design 5 was applied on top of each of the others: on 1, on 3, on 4, on 1 with 4 and on the three. It applies with no change, and `git merge` of a branch with design 5 and a branch with any of the others has no conflict.

Rails' own `asynchronous_queries_test.rb`, `relation/load_async_test.rb`, `connection_pool_test.rb` and `connection_management_test.rb`, with Rails' test helper and the gems of this repository's runner, on rails main `6fa15bd5620`, on SQLite:

| | `asynchronous_queries_test.rb` | `load_async_test.rb` | `connection_pool_test.rb` | `connection_management_test.rb` |
|---|---|---|---|---|
| `6fa15bd5620` | 26 runs pass | 42 runs pass | 205 runs, 2 skips | 16 runs pass |
| design 5 | pass | pass | pass | pass |
| designs 1, 4 and 5 | pass | pass | pass | pass |
| all four | pass | hangs in the test above; the other 41 pass | pass | pass |

On `734da2e653b`, with #60652 and #60650 merged, design 5 applies unchanged. All nine tests of `designs/fixed_test.rb` pass. The four Rails files above pass too (30, 43, 208 and 16 runs; two skips in `connection_pool_test.rb`). #60650 changes the test that hung.

Designs 1, 3 and 4 were run before #60648 too, on `fee38901ff7` on SQLite and on PostgreSQL, and on `14f787fbfe3` on SQLite, with the same result. Design 5 was not run on PostgreSQL.

## Replay: #60600, a result cast on a connection that was released

`before_60600`. `cast_result` ran `adapter.send(:cast_result, @raw_result)` on the reader's thread. For a scheduled query `@adapter` is the executor's connection, and a cast can send a query: on PostgreSQL an unknown type OID loads its type.

```mermaid
sequenceDiagram
  autonumber
  participant R as reader
  participant I as QueryIntent
  participant E as executor thread
  participant C as executor's connection
  E->>C: perform_query
  E->>I: deliver_result: @raw_result_available = true
  alt before #60600
    R->>I: execute_or_wait: available, so it returns
    rect rgb(255, 225, 225)
      R->>C: cast_result: adapter.send(:cast_result, @raw_result)
      Note over R,C: ✗ UsedByOwner: the executor still owns the connection,<br/>or the next thread to check it out does
    end
  else #60600
    R->>I: execute_or_wait: available, and @mutex.locked?,<br/>so @mutex.synchronize
    E->>C: cast_before_release: @cast_result
    E->>I: @mutex.unlock
    R->>I: cast_result: @cast_result is set
  end
```

The trace TLC reports is the shorter of the two: the reader casts while the executor is still inside `execute_intent`. `cast_before_release_test.rb` is the other, with a third thread that holds the connection during the cast. It fails on `bf7957a6acc`, the first parent of the merge, and passes on `fa4220e52bb9`, the merge, in five runs on each.

The fast path's `!@mutex.locked?` is part of the fix: without it `main` violates `UsedByOwner`, since the reader would not wait for the cast.

## Replay: #60648, `cancel` settles the intent

`before_60648`. `QueryIntent#cancel` set `@error` to a `Canceled` and nothing else. `pending?` does not look at `@error`, so the executor sent the query, `deliver_result` cleared `@error`, and `FutureResult#result` returned the rows. A reader that got there before the executor sent it itself, which is the trace TLC reports. It needed no interleaving. `Relation#reset` calls `cancel` for a relation that was scheduled and not read.

What merged is design 2 of this page, line for line:

```ruby
def cancel
  return unless pending?
  # Whoever holds the mutex is running the query: too late to cancel it.
  return unless @mutex.try_lock

  begin
    if pending?
      @error = FutureResult::Canceled.new
      @finalized = true
      @raw_result_available = true
    end
  ensure
    @mutex.unlock
  end
end
```

```mermaid
sequenceDiagram
  autonumber
  participant R as reader
  participant I as QueryIntent
  participant E as executor thread
  participant S as server
  alt before #60648
    R->>I: cancel: pending?, @error = Canceled
    E->>I: execute_or_skip: pending? is still true, @mutex.try_lock
    rect rgb(255, 225, 225)
      E->>S: perform_query
      Note over R,S: ✗ CanceledNeverSent
    end
    E->>I: deliver_result: @error = nil
    R->>I: result: the rows
  else #60648
    R->>I: cancel: pending?, @mutex.try_lock
    Note over R: holds the intent's mutex
    R->>I: pending? again: @error = Canceled,<br/>@finalized = true, @raw_result_available = true
    R->>I: @mutex.unlock
    E->>I: execute_or_skip: not pending?, so it returns
    R->>I: result: raise Canceled
  end
```

`cancel` does not wait: when the executor holds the mutex the query is running, and `cancel` returns, as it does for a query that is no longer pending. `@finalized` keeps `ensure_result` from calling an adapter the intent does not have. `FutureResult#result` then raises `Canceled`, since `ensure_result` raises `@error`. Before #60648 it did so once the session was over, and in one race: `cancel` tested `pending?`, the executor delivered the rows, and the unlocked `@error = Canceled` landed after `deliver_result` had cleared it. The second `pending?` takes that race away.

The model has the merged `cancel` as seven steps, and `CancelSettles = TRUE` in every configuration of main and of the designs. Its lines were mutated while it was a design, with the other designs on:

| Mutation | Shape | Breaks |
|---|---|---|
| `cancel` does not set `@raw_result_available` | `cancel` | `CanceledNeverSent`, `NoFinalizedError`, `EventReachesSubscribers`, `NothingLeased` |
| `cancel` does not set `@finalized` | `cancel` | `AdapterNotNil` |
| `cancel` without the mutex | `cancel` | `CanceledNeverSent`, `NoFinalizedError`, `RetriesSpent`, `EventReachesSubscribers`, `NothingLeased` |
| no second `pending?`, with the mutex | `cancel` | `CanceledNeverSent` |
| no `@mutex.unlock` | `cancel` | `NothingLeased`, the liveness |
| `@raw_result_available` before `@error` and `@finalized` | `cancel` | holds: the three writes are inside the mutex |
| `@mutex.synchronize` in place of `try_lock`, without design 3 | pinned, `cancel` | `NoLockCycle`, the liveness: a `cancel` inside a transaction block is the deadlock again |
| the same, with design 3 | pinned, `cancel` | holds |

`cancel_test.rb` asserts the fix, that a cancelled query is not sent and that reading it raises `Canceled`, with a control: `cancel` on a query the executor is running returns while the executor still holds the mutex, and the reader gets the rows. The first fails on `c1d14b9800a`, the first parent of the merge, and both pass on `fa97e1c4ddc`, the merge, in three runs on each.

Besides #60648, the changes relevant to this model between `fee38901ff7` and this pin are in the connection lock. The owner check of #60621 is in `abstract_adapter.rb` and `connection_pool.rb`; it is not in the model, as [The reader still uses the executor's connection](#the-reader-still-uses-the-executors-connection) says. `connection_pool.rb` no longer enters the lock of a connection it saw pinned when that lock has become the check (`479ac2da8fe`), which is a pin taken away during a checkout and is not modelled. `future_result.rb` gained only two type annotations; the tracker and `database_statements.rb` did not change. The adapter's changes to command lookup and transaction invalidation are outside the model.

## The Ruby tests

They run on SQLite with the stand-in for `cases/helper` and `load_async_helper.rb`, which wraps a method of the adapter for the length of a test and holds a query back from the executor.

| Test | Asserts | On `fa97e1c4ddc` |
|---|---|---|
| `cast_before_release_test.rb` | the fix of #60600 | passes; fails on `bf7957a6acc` |
| `failed_query_event_test.rb` | the hazard: no event, and two | passes |
| `reader_touches_test.rb` | the hazard: `handle_warnings` on a connection another thread holds | passes |
| `pinned_deadlock_test.rb` | the hazard: the read does not return in a second, with the lock and the mutex held as in the trace | passes |
| `failed_before_send_test.rb` | the hazard: `FinalizedError`, from the executor's side and from the reader's, and a result cast on the executor's connection | passes |
| `session_ends_test.rb` | the hazard: `NoMethodError` for `async_enabled?` on `nil`, and for `handle_warnings` | passes |
| `cancel_test.rb` | the fix of #60648 | passes; its first test fails on `c1d14b9800a` |

Each was run three times on `fa97e1c4ddc`. `designs/fixed_test.rb` asserts what the four designs are for, and is described with them.

## Not modelled

- a `Timeout` or a kill of the executor or of the reader, in any step: `@mutex.unlock` and the checkin are in `ensure` blocks, and nothing here says what an interrupt between them leaves;
- more than one scheduled query, and so the order of the executor's queue, its threads, and two intents in one connection's `@unfinalized_intents`;
- more than one reader of the same `FutureResult`, and a `Promise` on it;
- a session that ends before `async_schedule!` has stored it: `current_session` raises without a session, and one that ended in between is the same to the intent as one that ends right after;
- what a query does to a transaction (`mark_transaction_dirty`, `materialize_transactions`, `invalidate_transaction`) beyond who calls it, and the retry budget's deadline and reconnect, which are in [`Adapter.tla`](../adapter/README.md);
- `RangeError` in `run_query!`, and an error of `cast_before_release`, which is kept in `@cast_error`;
- an error of `handle_warnings`, and warnings as more than a call on the connection;
- an error of `finish_log` or `finish_intent_log` themselves, on main and in design 4;
- the checkout as more than taking a connection nobody owns: the queue, the timeout, the reaper and `verify` on checkout are in [`Pool.tla`](../pool/README.md). The executor's checkout always finds a connection here;
- the pinned connection as more than its lock and the pool's monitor around its checkout: `unpin_connection!`, a pin without `lock_thread`, `verify` on checkout, and a server thread of a system test as the reader;
- the owner check of #60621, which the pin has: the uses of a connection are marked for it, and it is not a switch yet. A connection that is not pinned has `NullLock` in the model. What this page says of the check is from reading the pin and from the Ruby runs on it;
- the session's read-write lock as more than readers and one writer that waits for them: `Concurrent::ReadWriteLock` lets a writer in before readers that arrive later;
- fibers as the isolation level, and the proxy pool of the Ractor handler, which has its own executor;
- `Relation#load_async` above `select_all(async: true)`: `Relation#reset`, `exec_queries` and the query cache.
