# `active_record/load_async`

A query scheduled with `load_async`: `ActiveRecord::ConnectionAdapters::QueryIntent` as of rails/rails `f45ac39814e`, with the parts of `AbstractAdapter`, `ConnectionPool`, `AsynchronousQueriesTracker::Session` and `FutureResult` it calls. One thread schedules the query and reads it, a thread of the pool's executor runs it on a connection of its own, and a third thread may check that connection out once the executor is done with it. In a transactional test the third thread is another thread of the test, which checks the pinned connection out and sends a query on it.

The checkout queue and the reaper are in [`active_record/pool`](../pool/README.md), and what a query does to a transaction and to its retries in [`active_record/adapter`](../adapter/README.md).

## Findings

| Finding | Configuration | Status | Ruby test |
|---|---|---|---|
| The reader cast the result on the executor's connection after its checkin, while another thread could hold it | `before_60600` | fixed by [#60600](https://github.com/rails/rails/pull/60600) | `cast_before_release_test.rb` |
| A reader that arrived during the executor's checkin lost the `sql.active_record` event of a failed query | `before_60652_lost_event` | fixed by [#60652](https://github.com/rails/rails/pull/60652), formerly design 4 | `failed_query_event_test.rb` |
| A reader and the executor's checkin that finished the log of a failed query together published its event twice | `before_60652_double_event` | fixed by [#60652](https://github.com/rails/rails/pull/60652), formerly design 4 | `failed_query_event_test.rb` |
| The reader's fallback failed before it sent the query, the executor ran the intent before the reader settled the failure, and the reader got `FinalizedError` | `before_60652_reader_fails_first` | fixed by [#60652](https://github.com/rails/rails/pull/60652), formerly design 1 | `failed_before_send_test.rb` |
| The reader's fallback raised before the `begin` of `execute_intent`, the executor ran the intent, and the reader cast the result on the executor's connection | `before_60652_reader_raises_early` | fixed by [#60652](https://github.com/rails/rails/pull/60652), formerly design 1 | `failed_before_send_test.rb` |
| In a transactional test, a scheduled query read inside a transaction block deadlocked with the executor | `before_60650`, `before_60650_reader_hangs` | fixed by [#60650](https://github.com/rails/rails/pull/60650), formerly design 3 | `pinned_deadlock_test.rb` |
| A session that another thread ended before anybody ran the query left the reader with an intent that had no adapter: `NoMethodError` | `before_60672` | fixed by [#60672](https://github.com/rails/rails/pull/60672), formerly design 5 | `session_ends_test.rb` |
| The reader still handles the warnings of a query on the executor's connection, which another thread may hold | `reader_touches` | open, and harmless on the SQLite, MySQL and PostgreSQL adapters: the call reads nothing of the connection. On the proxy adapters of a worker Ractor it would raise, but no warning reaches them today. [What it does](#what-the-call-does-in-ruby) and [a design](#a-design-the-thread-that-ran-the-query-drops-the-ignored-warnings), `WarningsOnIntent`, which is not in Rails. The owner check of [#60621](https://github.com/rails/rails/pull/60621) does not see the call: it does not take the connection's lock | `reader_touches_test.rb` |

Two more were bugs that need no interleaving. The model has a configuration for each, which says what the code did, and they are not counted as its findings:

| Bug | Configuration | Status | Ruby test |
|---|---|---|---|
| The executor's connection was not ready: the reader sent the query itself and got `FinalizedError`, not the connection's error | none: `before_60652_reader_fails_first` is the same state, reached from the reader's side | fixed by [#60652](https://github.com/rails/rails/pull/60652) | `failed_before_send_test.rb` |
| `FutureResult#cancel` cancelled nothing: the executor still sent the query, and the reader got its rows | `before_60648` | fixed by [#60648](https://github.com/rails/rails/pull/60648), formerly design 2 | `cancel_test.rb` |

The fixes above merged as checked. The `lazy_fixture` configuration checks the first `BEGIN` of a transactional test on main, since [#60684](https://github.com/rails/rails/pull/60684).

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
  E->>C: connection.lock.synchronize
  E->>I: @mutex.try_lock, pending? a third time
  Note over E: holds the read lock, the connection's @lock and the intent's mutex
  E->>C: execute_intent: start_intent_log, @lock.synchronize again
  E->>C: ensure_connection_ready, perform_query
  E->>I: deliver_result: @raw_result_available = true,<br/>finish_log
  E->>I: pump_retries, cast_before_release
  E->>I: @mutex.unlock
  E->>C: the end of the lock's block
  Note over E: holds the read lock and the pool's monitor
  E->>C: checkin: expire, finalize_remaining_intents,<br/>@owner = nil
  Note over E: holds no lock
  R->>I: result: @raw_result_available && !@mutex.locked?
  R->>I: ensure_result: flush, pump_retries, flush,<br/>handle_warnings, flush
  R->>I: cast_result: already cast
```

A failed query differs in one place: `deliver_failure` does not finish the log, so the executor finishes it after `cast_before_release`, with the mutex (#60652). The reader's `ensure_result` calls `finish_log` too, and finds it finished.

**The first query of a transactional test,** since [#60684](https://github.com/rails/rails/pull/60684). `TestFixtures` begins a non-joinable transaction without sending its `BEGIN` on a locked pin of a physical pool. The reader has the lease. After posting it sends a query of its own, not the scheduled one. Either query may run first.

```mermaid
sequenceDiagram
  participant R as reader
  participant E as executor thread
  participant C as pinned connection
  participant S as server
  R->>E: schedule_query
  R->>C: materialize_transactions reads the lazy flag
  E->>C: checkout under connection lock, then pool monitor
  E->>C: execute_or_skip takes connection lock, then try_lock
  Note over E: holds session read lock, connection lock and intent mutex
  E->>C: materialize_transactions reenters lock
  C->>S: BEGIN without notifications
  C->>C: mark materialized, clear lazy flag
  E->>C: start_intent_log, reenter lock, materialize again
  E->>S: scheduled SELECT
  E->>C: release mutex and connection lock
  R->>C: take connection lock with earlier lazy flag
  alt re-check materialized? under the lock
    R->>C: see materialized, skip BEGIN
  else missing re-check mutation
    rect rgb(255,220,220)
      R->>S: second BEGIN ✗ TestBeginOnce
    end
  end
  R->>C: start_intent_log, take lock, materialize again
  R->>S: foreground query
```

`LazySpec` starts before the first fixture `BEGIN`. The other pinned configurations start after materialization and check the remaining lock paths. `Materialize` reads `@has_unmaterialized_transactions`, takes the monitor and checks `@materializing_transactions` and then `materialized?` there. `RqMaterialize` repeats the check in `ensure_connection_ready`. `RForeground` shares those steps but not the scheduled intent's mutex or result. The fixture moves from lazy through silenced `BEGIN` to materialized, as in the [adapter model](../adapter/README.md). This check needs neither reconnect nor an exception in `BEGIN`. The adapter check has both.

**The intent,** which is what most properties talk about. `pending?` is `!@raw_result_available && @session.active?`.

```mermaid
stateDiagram-v2
  direction LR
  [*] --> pending: async_schedule!
  pending --> available: deliver_result,<br/>deliver_failure that is final,<br/>settle_failure, the rescue of an attempt
  pending --> pending: deliver_failure that can be retried,<br/>reset_for_retry
  available --> available_finalized: finish_log
  pending --> pending_finalized: finish_log in the rescue<br/>of execute_intent
  pending_finalized --> available_finalized: the rescue of execute_or_skip<br/>or of execute_or_wait
  pending --> available_finalized: cancel, with the mutex
  pending --> skipped: Session#finalize
  skipped --> available_finalized: execute_or_wait raises Canceled
```

`pending_finalized` lasts from the `rescue Exception` of `execute_intent` to the `rescue` of whoever ran it, inside the mutex. Before #60652 nothing ended it: whoever ran the intent next sent the query, and could not deliver it.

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
| `SettleEscaped`, `FinishFailedLog` | #60652: both rescues of an attempt make the result available, and the executor finishes the log of a failure before it unlocks the mutex. `FALSE` is the code before it |
| `LockBeforeMutex` | #60650: `execute_or_skip` takes the connection's lock before the intent's mutex. `FALSE` is the code before it |
| `EndedCancels` | #60672: a scheduled query always gets a `FutureResult`, and `execute_or_wait` raises `Canceled` for an intent whose session ended before anybody ran it. `FALSE` is the code before it |
| `WarningsOnIntent` | a design for `reader_touches`, not in Rails: `perform_sync_attempt` drops the warnings the connection ignores, on the thread that ran the query, and `ensure_result` runs the action without the adapter. `FALSE` is the code of the pin |

The five fixes are `TRUE` in every configuration of main, and each replay turns its own fix off. `WarningsOnIntent` is `FALSE` everywhere but in the six `warnings_on_intent*` configurations.

### Actions

One step is one critical section or one unlocked access. `execute_intent`, `pump_retries`, `finish_log` and `checkin` are called from several places, so their steps take the thread as a parameter.

| Model action | Ruby (`query_intent.rb` unless said) |
|---|---|
| `RSchedule`, `RFuture` | `async_schedule!` (448) and `ConnectionPool#schedule_query`; with `QueueFull`, `caller_runs`. Then `future_result` (261), which returns a `FutureResult` for every scheduled query; before #60672 it called `adapter.async_enabled?` when the query was no longer pending |
| `ExP1`, `ExRd`, `ExP2` | `execute_or_skip` (153): `pending?`, `@session.synchronize`, `pending?` |
| `ExCheckout`, `RCheckout` | `ConnectionPool#with_connection`, `#checkout`, `AbstractAdapter#lease` |
| `CoLock`, `CoMon`, `CoRet` | `#checkout` of a pinned connection (`connection_pool.rb` 723): `connection.lock.synchronize`, the pool's `synchronize` inside it, and the return out of both. The executor, the reader's fallback and the third thread all go through them |
| `ExLock`, `ExTry`, `ExP3`, `ExSet` | `connection.lock.synchronize` (#60650); `@mutex.try_lock`; the third `pending?`; then `@event_buffer` and `@adapter = connection` |
| `RqLog` | `AbstractAdapter#start_intent_log` (`database_statements.rb` 847), before the connection's lock |
| `RqLock`, `RqReady`, `RqSend`, `RqDeliver`, `RqRel` | `execute_intent` (745): `@lock.synchronize`, `ensure_connection_ready`, `perform_query`, `deliver_result` or `deliver_failure`, and its `rescue Exception` (776) |
| `FlCheck`, `FlSet`, `FlFinal`, `FlRead`, `FlFin`, `FlAdd` | `finish_log` (396): `return if @finalized`; `settle_failure`, which sets `@raw_result_available` under the connection's lock; `@finalized = true`, outside it; then `finish_intent_log` (871), which reads the handle, clears it and takes the intent off `@unfinalized_intents`, and last calls `handle.finish`, which adds the event |
| `PrCheck`, `PrReset`, `PrSettle` | `pump_retries` (408): `adapter.attempt_retry` for any error of an intent that is not finalized, `reset_for_retry` and `run_query!`, `settle_failure` |
| `ExCast`, `RFallbackCast` | `cast_before_release` (431) |
| `ExFinishLog`, `ExRescue`, `ExRescueSettle`, `ExUnlock`, `ExLockRel`, `ExRdRel` | `finish_log(exception: @error) if @error` (#60652); `rescue => error` (182), with `@raw_result_available = true` and its `finish_log` (#60652); `@mutex.unlock`; the end of the connection's lock (#60650); the end of `@session.synchronize` |
| `CiTake`, `CiExpire` | `ConnectionPool#release_connection` and `#checkin`: the lease is released, then, in the pool's monitor, `AbstractAdapter#expire` runs `finalize_remaining_intents` (887) and `@owner = nil`. No checkout or checkin of another thread runs in between |
| `CancelCheck`, `CancelTry`, `CancelPending`, `CancelSet`, `CancelFinal`, `CancelAvail`, `CancelUnlock` | `cancel` (207): `pending?`, `@mutex.try_lock`, `pending?` again, the three writes `@error = Canceled`, `@finalized = true` and `@raw_result_available = true`, and `@mutex.unlock`. Before #60648, `pending?` and `@error = Canceled` only |
| `RResult` | `FutureResult#result`: `raise Canceled if canceled?`, a step of its own when another thread may end the session |
| `RRescue`, `RRescueSettle`, `RRescueFinal` | the three writes of the `rescue` of `execute_or_wait` (528) |
| `RFast`, `RMutex`, `RPending`, `REnded`, `RUnlock` | `execute_or_wait` (507): the unlocked fast path, `@mutex.synchronize`, `pending?`, the `raise FutureResult::Canceled` of #60672, and the end of the block |
| `RFlush1`, `RFlush2`, `RWarn`, `RFlush3`, `RCast` | `ensure_result` (337), outside every lock: `flush` and `pump_retries`; the second `flush`; `handle_warnings` and `finish_log(exception: @error)`; the last `flush`; `cast_result` |
| `RChoose` | the reader's next call; `transaction do` is `TransactionManager#within_new_transaction`, which holds the connection's `@lock` to the end of the block |
| `RFinalize`, `RWriteLock` | `Session#finalize`: `@active.make_false`, and with `wait` the write lock |
| `OCheckout`, `OCheckin` | another thread's `checkout` and `checkin` of the connection the query ran on |
| `OPinned`, `OQuery`, `OQueryRel` | in a transactional test, another thread's `with_connection`, through `CoLock`, `CoMon` and `CoRet`, and a query of its own under the connection's `@lock` |
| `SessionEnds` | `Session#finalize` on a thread that is not the reader |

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
| `CanceledNeverSent` | a query that `cancel` cancelled was not sent, and nobody sends it later. Since #60672 the same of a query that `execute_or_wait` cancels under the mutex, not every read that raises `Canceled` |
| `NoLockCycle` | the executor does not wait for the connection's lock with the mutex, in `execute_intent` or in a `settle_failure` that has something to settle, while the reader waits for the mutex with that lock |
| `NotInTransaction` | the executor sends nothing on the reader's connection inside the reader's transaction block |
| `SessionQuiet` | once `finalize(true)` has returned, the executor is not running the query |
| `NothingLeased` | when every thread is done, no lock or monitor is held, the executor leases nothing, and a query that was read has its log finished |
| `ReaderReturns` (liveness) | the reader gets to the end of its request |
| `AllReturn` (liveness) | so does every thread: none waits for a lock for ever |

On a pinned connection every thread borrows the connection of the test's thread, so the two owner properties say nothing there.

## Configurations

Except for `lazy_fixture` and its mutation, every configuration has the reader, the executor, the third thread and two connections, or one when it is pinned. "Holds, 1,340 states" is the number of distinct states TLC visits, and "violated in 39 states" the length of the trace it reports.

### Current main

Each checks every main property but `TouchedByOwner`, with both liveness properties, unless the table says otherwise: `UsedByOwner`, `SettledByOwner`, `RetriedByOwner`, `NoFinalizedError`, `DeliveredOnce`, `AdapterNotNil`, `RetriesSpent`, `OneEvent`, `EventReachesSubscribers`, `CanceledNeverSent`, `NoLockCycle`, `NotInTransaction`, `NothingLeased`, `SessionQuiet`, `ReaderReturns` and `AllReturn`. They are the 21 shapes in which the fixes were checked as designs, and six more in which another thread may end the session at any point.

| Configuration | What it allows | Result |
|---|---|---|
| `main` | a query that succeeds or fails; the reader has a lease, reads at any point or not at all | holds, 1,340 states |
| `main_fallback` | the reader has no lease, so its fallback checks a connection out, which may fail | holds, 5,307 states |
| `main_caller_runs` | the queue is full: the reader runs `execute_or_skip` on its lease | holds, 77 states |
| `main_caller_runs_fallback` | the same without a lease | holds, 281 states |
| `main_retries` | failures that can be retried, a budget of two | holds, 3,939 states |
| `main_retries_fallback` | the same with a budget of one and no lease | holds, 10,281 states |
| `main_cancel` | `cancel` at any point before the read, a retry | holds, 4,230 states |
| `main_session_waits` | `finalize(true)`, a retry | holds, 2,702 states |
| `main_in_transaction` | the reader reads inside a transaction block on its own connection | holds, 2,401 states |
| `pinned` | a transactional test, a retry, `finalize(true)`, and another thread of the test that checks the connection out and queries | holds, 13,433 states |
| `pinned_in_transaction` | the same, and the reader may read inside a transaction block | holds, 17,129 states |
| `lazy_fixture` | the two threads of `pinned_in_transaction`, without a third; the reader sends an independent foreground query before it may read the future | holds, 4,263 states |
| `pinned_caller_runs` | pinned, `caller_runs`, a transaction block | holds, 530 states |
| `pinned_cancel` | pinned, `cancel`, a transaction block, a connection that may not be ready on either thread | holds, 18,546 states |
| `pinned_fallback` | pinned, no lease, a transaction block, not ready on either thread, a retry | holds, 19,053 states |
| `not_ready` | the connection may not be ready on either thread, a retry | holds, 3,728 states |
| `not_ready_fallback` | the same, no lease | holds, 7,767 states |
| `not_ready_caller_runs` | the same, `caller_runs` | holds, 107 states |
| `not_ready_cancel` | the same, `cancel`, `finalize(true)` | holds, 3,176 states |
| `raises_early` | a first attempt may raise before its `begin` on either thread, a retry | holds, 3,132 states |
| `raises_early_fallback` | the same, no lease; without `RetriedByOwner` (`retry_asked_after_checkin`) | holds, 7,927 states |
| `raises_early_caller_runs` | the same, `caller_runs` | holds, 103 states |
| `session_ends` | another thread may end the session, not ready on the executor, a retry | holds, 7,082 states |
| `session_ends_fallback` | the same, not ready on either thread, no lease | holds, 16,229 states |
| `session_ends_cancel` | the same, `cancel` | holds, 7,499 states |
| `session_ends_caller_runs` | the same, `caller_runs` | holds, 234 states |
| `session_ends_pinned` | the same, pinned, a transaction block, a retry, `finalize(true)` | holds, 38,204 states |
| `session_ends_raises_early` | the same, a first attempt that raises early, a retry | holds, 6,980 states |
| `retry_raises_early` | the what-if below on the executor, a session that may end, a budget of two; without `RetriesSpent` | holds, 9,780 states |
| `retry_raises_early_reader` | the what-if on either thread, no lease, a budget of two; without `RetriesSpent` | holds, 19,697 states |

`lazy_fixture` also checks `TestBeginOnce`: at most one `BEGIN`, exactly one before either query and at completion. `lazy_fixture_without_recheck` is a mutation, not the old eager code. Without the `materialized?` check inside the lock, `TestBeginOnce` fails: the reader saw the lazy flag before the executor began the transaction.

### Open at the pin, and what #60652 leaves

| Configuration | What it is | Result |
|---|---|---|
| `reader_touches` | `main`, with the property | `TouchedByOwner` violated in 36 states |
| `retry_asked_after_checkin` | a fallback without a lease that raises early | `RetriedByOwner` violated in 18 states |
| `retry_given_up` | the what-if on the executor, a budget of two | `RetriesSpent` violated in 26 states |
| `retry_raises_early_settled` | the what-if on the executor, with `SettleEscaped` and without `FinishFailedLog`: half of #60652 | `UsedByOwner` violated in 33 states |

`reader_touches` is open. The other three are what #60652 leaves and why it is one change, under [its replay](#replay-60652-a-failed-attempt-is-settled-and-its-log-finished-with-the-mutex).

### A design for `reader_touches`

`WarningsOnIntent = TRUE`, and `TouchedByOwner` next to every property of the configuration it is made from. [The design](#a-design-the-thread-that-ran-the-query-drops-the-ignored-warnings) says what else was checked once.

| Configuration | Made from | Result |
|---|---|---|
| `warnings_on_intent` | `main` | holds, 1,340 states |
| `warnings_on_intent_fallback` | `main_fallback` | holds, 5,307 states |
| `warnings_on_intent_retries` | `main_retries` | holds, 3,939 states |
| `warnings_on_intent_caller_runs` | `main_caller_runs_fallback` | holds, 281 states |
| `warnings_on_intent_session_ends` | `session_ends_cancel` | holds, 7,499 states |
| `warnings_on_intent_pinned` | `pinned_in_transaction` | holds, 17,129 states |

### Replays

| Configuration | Differs from `main` in | Result |
|---|---|---|
| `before_60600` | `CastBeforeRelease = FALSE`, and every later fix off, as the code was then | `UsedByOwner` violated in 24 states |
| `before_60648` | `CancelSettles = FALSE` and the later fixes off, and the reader may cancel | `CanceledNeverSent` violated in 15 states |
| `before_60652_lost_event` | `SettleEscaped`, `FinishFailedLog`, `LockBeforeMutex` and `EndedCancels` `FALSE` | `EventReachesSubscribers` violated in 39 states |
| `before_60652_double_event` | the same | `OneEvent` violated in 41 states |
| `before_60652_reader_fails_first` | the same, no lease, and the reader's connection may not be ready | `NoFinalizedError` violated in 37 states |
| `before_60652_reader_raises_early` | the same, and the reader's first attempt may raise before its `begin` | `UsedByOwner` violated in 34 states |
| `before_60652_reader_settles` | the same, no lease, and the reader's connection may not be ready | `SettledByOwner` violated in 28 states |
| `before_60650` | `LockBeforeMutex` and `EndedCancels` `FALSE`, pinned, and the reader may read inside a transaction block | `NoLockCycle` violated in 17 states |
| `before_60650_reader_hangs` | the same | `ReaderReturns` violated: the two threads wait for each other for ever |
| `before_60672` | `EndedCancels = FALSE`, and another thread may end the session | `AdapterNotNil` violated in 4 states |

Each `before_*` has its own fix off, and the fixes that merged after it too, as the code was at the first parent of its merge. The configurations that checked the fixes as designs, alone and together, are gone now that they are the configurations of main: designs 1, 3 and 4 held alone in every shape they were checked in, and design 5 alone and on top of each of the others, and no design alone made a property fail that held without it.

## Open at the pin

### The reader still uses the executor's connection

`reader_touches`. #60600 moved the cast, and #60652 the log of a failure. `ensure_result` still calls `adapter.handle_warnings`. `@adapter` is the executor's connection, which is back in the pool by then, or in another thread's hands.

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

What the call does to that connection is [below](#what-the-call-does-in-ruby): nothing, on the adapters that own a socket. What the property is for is the owner check of [#60621](https://github.com/rails/rails/pull/60621) (`0d690b5060c6`), which the pin has and the model does not. As merged, the check is the lock of a connection that is not pinned, `ConcurrentUseCheck#synchronize` (`abstract_adapter.rb` 324): it sees a use that takes the connection's `@lock`, and raises when the owner is inside that lock. Of the kinds below, `query` and `dirty` take the lock, and so does a `cast` that sends a query. `log`, `warnings`, `retry` and `config` do not, so the check does not see the reader's calls of those four: `reader_touches_test.rb` passed on `3b1392186d0` as it did before the check. The model marks each use of a connection with its kind, so that the check can be added as a switch over the same steps. With the fixes of #60652 and #60672, `warnings` is the one kind a thread that does not own the connection still does, in every configuration of main but one:

| Kind | Ruby | By a thread that does not own the connection |
|---|---|---|
| `query`, `cast` | `perform_query`, `cast_result` | never on main: `UsedByOwner`. Before #60652, the reader after a fallback that raised before it sent (`before_60652_reader_raises_early`) |
| `dirty` | `settle_failure`, which marks the transaction dirty | never on main: `SettledByOwner`. Before #60652, the reader, when its fallback checked a connection out, failed on it and checked it in (`before_60652_reader_settles`) |
| `log` | `start_intent_log`, `finish_intent_log` | never on main. Before #60652, the reader, on a failed query |
| `warnings` | `handle_warnings` | the reader, on every scheduled query the executor ran |
| `retry` | `attempt_retry`, from the reader's `pump_retries` | on main only after a fallback without a lease that raised before its `begin` (`retry_asked_after_checkin`). Before #60652, the reader, on a failure it found before the executor's checkin finalized it |
| `config` | `async_enabled?`, from `future_result` | never on main. Before #60672, the reader, when the executor was done before `select_all` returned |

The trace TLC reports for `reader_touches`, in 36 states, and `reader_touches_test.rb` are the diagram above. Checked with `W.bad \subseteq {"warnings"}` as an invariant, every configuration of main holds but `raises_early_fallback`, which is `retry_asked_after_checkin`.

### What the call does in Ruby

`handle_warnings` (`abstract/database_statements.rb` 925) returns when `ActiveRecord.db_warnings_action` is `nil`, which is the default, `:ignore`. Otherwise, for each warning, it calls the adapter's private `warning_ignored?`, sets `warning.sql` and calls the action. `warning_ignored?` is the only thing in it that belongs to the connection.

**SQLite, MySQL and PostgreSQL: no harm.** The three `warning_ignored?` read the warning and `ActiveRecord.db_warnings_ignore`, and nothing of the connection: `abstract_adapter.rb` 1791, `abstract_mysql_adapter.rb` 1034 (`warning.level == "Note" || super`) and `postgresql/database_statements.rb` 273 (the level, or `super`). The action gets the warning alone. A `SQLWarning` has the pool (`errors.rb` 344) and nothing that says which connection the query ran on. A user's proc can reach every connection of that pool through `ConnectionPool#connections` (`abstract/connection_pool.rb` 571), owned or not, as any code can; the call of the reader gives it nothing more. Run on PostgreSQL, three times each on the pin and on `047b63696c6`: the reader calls `warning_ignored?` on a connection whose `@owner` is `nil`, the action runs once on the reader with the SQL of the query, and `:raise` reaches the caller of `result`. The second test of `reader_touches_test.rb` is the same on SQLite with a third thread holding the connection.

**The proxy adapters of a worker Ractor: the call would raise, and today it is never made with a warning.** `MysqlProxyAdapter` (376) and `PostgreSQLProxyAdapter` (407) have `warning_ignored?` as `remote_dispatch`, which materializes the transaction and calls the main Ractor with `@connection_token` (`abstract_proxy_adapter.rb` 343), and raises `ConnectionNotEstablished`, "The Ractor-pinned connection has been released", without one (383). `ProxyConnectionPool#checkin` clears the token (`proxy_connection_pool.rb` 135, `abstract_proxy_adapter.rb` 89), and it has its own executor and `schedule_query` (294-322). So the reader of a scheduled query would get that error for a query that succeeded, whenever the executor is done first: no interleaving needed. It does not happen, because two things stop a warning earlier, both without any thread involved and neither a finding of this model:

| On a worker Ractor, Ruby 4.0.10, PostgreSQL, three runs each on `f45ac39814e` and `047b63696c6` | Result |
|---|---|
| `db_warnings_action = :log`, `:raise` or `:report`, then `SELECT 1` | `Ractor::IsolationError`, from every query that succeeds, warning or not: the three lambdas of `active_record.rb` 280-300 are not shareable, and the worker's `handle_warnings` reads the action (926). A query that fails keeps its own error, since that call is inside a `rescue` |
| a shareable proc as the action, a query that warns, synchronous or scheduled | the rows, and the action never runs: `QueryResponse` (`query_response.rb` 18-25) rescues the `TypeError` of `Marshal.dump`, since each `SQLWarning` holds the main Ractor's pool, and keeps `nil` |
| what if the warnings crossed (a `QueryResponse` that drops the pool first), scheduled | `ConnectionNotEstablished: The Ractor-pinned connection has been released`, from `result`. The intent's adapter has no token |
| the same, synchronous | `FrozenError`: `call_main_connection` makes the arguments shareable, which freezes the warning, and `handle_warnings` then sets `warning.sql` |

The scheduled query does run on the proxy pool's executor (`@ran_async` is true, and `async_enabled?`), and its intent's adapter is not the reader's. `ProxyConnectionPool#checkout` makes a new proxy object each time (121-133), so no other thread ever holds the object the reader calls: there is no second thread whose lazy transaction it could materialize. A pinned proxy is the one object that is shared, and it keeps its token. A failed query hides all of this: its `handle_warnings` is inside a `rescue` (`query_intent.rb` 357-362).

### A design: the thread that ran the query drops the ignored warnings

`WarningsOnIntent`. `perform_sync_attempt` already collects the warnings on the thread that holds the connection, inside its lock. It can ask `warning_ignored?` there too, and the intent then keeps only warnings somebody wants. `ensure_result` runs the action on them itself and no longer calls the adapter, so `AbstractAdapter#handle_warnings` goes away. The action still runs on the reader, when it reads: `:raise` reaches the caller, and a log or a report has the reader's context.

```ruby
# abstract/database_statements.rb, perform_sync_attempt, in both places
warnings = reject_ignored_warnings(collect_warnings(result))

def reject_ignored_warnings(warnings)
  return warnings if warnings.nil? || warnings.empty?

  warnings.reject { |warning| warning_ignored?(warning) }
end

# query_intent.rb, private, called from both branches of ensure_result
def handle_warnings
  return unless action = ActiveRecord.db_warnings_action

  @warnings&.each do |warning|
    warning.sql = processed_sql
    action.call(warning)
  end
end
```

Before, on the pin:

```mermaid
sequenceDiagram
  autonumber
  participant R as reader
  participant I as QueryIntent
  participant E as executor thread
  participant C as executor's connection
  participant O as third thread
  Note over E: holds the connection's @lock and the intent's mutex
  E->>C: perform_sync_attempt: perform_query, collect_warnings
  E->>I: deliver_result(result, warnings: every warning)
  E->>I: @mutex.unlock
  E->>C: checkin: @owner = nil
  O->>C: checkout: @owner is the third thread
  R->>I: result: ensure_result
  rect rgb(255, 225, 225)
    R->>C: handle_warnings: warning_ignored?(warning)
    Note over R,O: ✗ TouchedByOwner: the reader is not the connection's owner
  end
  R->>R: warning.sql = processed_sql, action.call(warning)
```

After, with the design:

```mermaid
sequenceDiagram
  autonumber
  participant R as reader
  participant I as QueryIntent
  participant E as executor thread
  participant C as executor's connection
  participant O as third thread
  Note over E: holds the connection's @lock and the intent's mutex
  E->>C: perform_sync_attempt: perform_query, collect_warnings
  E->>C: reject_ignored_warnings: warning_ignored?(warning)
  E->>I: deliver_result(result, warnings: those not ignored)
  E->>I: @mutex.unlock
  E->>C: checkin: @owner = nil
  O->>C: checkout: @owner is the third thread
  R->>I: result: ensure_result
  R->>I: handle_warnings: @warnings, processed_sql
  R->>R: action.call(warning)
  Note over R,C: the reader calls nothing on the connection
```

**In the model.** `RqSend` marks a `warnings` use by the thread that sends, and `RWarn` marks none and no longer needs `@adapter`. With the switch on, `TouchedByOwner` holds in the six `warnings_on_intent*` configurations, with every other property of the configuration each is made from. Checked once with TLC, and not kept: the other 24 configurations of main with the switch on and `TouchedByOwner` added. All hold, with the state counts of the table of main, but `raises_early_fallback`, where the one kind left is the `retry` of `retry_asked_after_checkin`: it holds there with `W.bad \subseteq {"retry"}`, in 7,927 states. A mutation that asks `warning_ignored?` after the checkin, at the end of `execute_or_skip`, breaks `TouchedByOwner` in 17 states.

**The other two shapes,** read and not modelled as switches:

| Shape | What it gives up |
|---|---|
| handle the warnings entirely before the release, action included | the action would run on the executor's thread: `:raise` has to be carried to the reader as one more stored error, a log or report loses the reader's context, and the warnings of a query nobody reads get an action they do not get today |
| a `warning_ignored?` of their own for the two proxies, without `remote_dispatch` | it removes the `ConnectionNotEstablished` and nothing else: the reader still calls the executor's connection, `TouchedByOwner` stays violated, and each proxy repeats its adapter's rule |

**What changes for a caller,** run on PostgreSQL without a Ractor, three runs each: fifteen cases of one script on the pin, on `047b63696c6` and on the design, and a second script for the last three rows on the pin and on the design. The pin and `047b63696c6` print the same. In every scheduled case `warning_ignored?` moves from the reader, on a connection with no owner, to the executor that owns it. The results, errors and calls of the action differ in the four rows marked:

| Case | Pin | Design |
|---|---|---|
| **a warning ignored when the query ran, not when it is read** | the action runs | no action |
| **a warning not ignored when it ran, ignored when it is read** | no action | the action runs |
| a proc as the action when it ran, another proc or `:raise` when it is read | the action of the read | the same |
| an action of `:ignore` when it ran, a proc when it is read | no action: the adapter collects nothing then | the same |
| `:raise`, read once or twice | `SQLWarning` each time | the same |
| a statement that warns and then fails | its error, after the action ran once on the reader; an action that raises does not hide it | the same |
| a synchronous query, in a transaction or not | the action, on the caller | the same |
| **two warnings of one statement, and an action that adds their message to `db_warnings_ignore`** | the action runs once: each warning is tested just before its action | the action runs twice: both are tested before either action. Synchronous queries too |
| **a matcher that raises (an `Integer` in `db_warnings_ignore`)** | `TypeError` from the read. The `sql.active_record` event is that of a query that succeeded, and the connection stays verified | `TypeError` from the read. It comes out of `perform_sync_attempt`, so the query is delivered as a failure, as an error of `collect_warnings` already is: the event has the exception, and `downgrade_connection_after_error` (`abstract_adapter.rb` 1410) clears `@verified` and `@last_activity`, so the next query verifies the connection first. Synchronous queries too |
| the same inside a transaction | the transaction is dirty and not invalidated | the same |

Every later user of `@warnings`, the state that changes: `deliver_result` and `deliver_failure` store it (run, and `RqSend` in the model); `reset_for_retry` clears it, so the warnings of an attempt that is retried are dropped as today, after one more `warning_ignored?` each (`warnings_on_intent_retries`). PostgreSQL can give both, a warning and then a serialization failure that is retried; no run here has it, so that is only read; `ensure_result` reads it in both branches (run, and `RWarn`). An intent with no adapter has no warnings, and the `if adapter` of the failure branch is not needed any more (`warnings_on_intent_session_ends`, with `AdapterNotNil`). `processed_sql` is memoized before the query is scheduled (`async_schedule!`), so the reader computes nothing. `execute_raw_intent`, the main side of a proxy query, returns the warnings unfiltered as today, and the worker's own `perform_sync_attempt` filters them while its proxy still has its token: with the what-if above and the design, the scheduled query gets the `FrozenError` of the synchronous one in place of `ConnectionNotEstablished`, in three runs: the design removes the reader's call there, and the warnings still do not work on a worker.

**In Ruby.** The diff, 32 lines added and 23 removed with its two tests of `query_intent_test.rb`, applies to the pin and to `047b63696c6`. Applied to the pin:

| Run | Pin | Design |
|---|---|---|
| `reader_touches_test.rb`, three runs | passes | both tests fail: no `handle_warnings` on the adapter, and the executor asks, as owner |
| the other six tests of this directory, three runs | pass | five pass. `failed_query_event_test.rb` has one error: its second test wraps the adapter's `handle_warnings` to hold the reader. With that hook on the intent's `handle_warnings` it passes, three runs |
| Rails' `query_intent_test.rb`, `relation/load_async_test.rb`, `asynchronous_queries_test.rb`, on SQLite and on PostgreSQL | 18, 43 and 32 runs pass | the same pass |
| Rails' `postgresql_adapter_test.rb -n /warning/` | 13 runs pass | 13 runs pass |

MySQL and Trilogy did not run: there is no server for them here, so `abstract_mysql_adapter/warnings_test.rb` and Trilogy's `collect_warnings`, which has a deadline of its own, are only read.

**What the check leaves out.** The model has a warning as a use of the connection and nothing more, so the table of differences is from Ruby alone. It has no proxy pool. An adapter outside Rails that calls or overrides `handle_warnings` loses it. The two Ractor results above, the action that is not shareable and the warnings that do not cross, are untouched by the design.

## Replay: #60652, a failed attempt is settled and its log finished, with the mutex

[#60652](https://github.com/rails/rails/pull/60652) merged as `2aec7ea9288`. Its change to `query_intent.rb` is designs 1 and 4 of this page, line for line: three lines in the `rescue` of `execute_or_skip`, one after its `cast_before_release`, and the `rescue` of `execute_or_wait`. It fixes five findings, each with its `before_60652_*` configuration, in three groups below. The model has it as two switches, `SettleEscaped` and `FinishFailedLog`, `TRUE` on main and `FALSE` in the five.

```ruby
# execute_or_skip
    run_query!
    pump_retries
    cast_before_release
    finish_log(exception: @error) if @error
  end
rescue => error
  @error = error
  @raw_result_available = true
  finish_log(exception: error) if @adapter

# execute_or_wait
rescue => error
  @error = error
  @raw_result_available = true
  @finalized = true unless @adapter
```

### A failed query's event was lost, or published twice

`before_60652_lost_event` and `before_60652_double_event`. The executor left the log of a failed query open: `deliver_failure` does not call `finish_log`. Its checkin finished it, in `finalize_remaining_intents`, after `@mutex.unlock`. The reader's `ensure_result` finished the same log, on the executor's connection, under no lock. `finish_log` is a test of `@finalized`, then the write, then `finish_intent_log`, which reads the handle from the intent, clears it and finishes it.

The reader that tested `@finalized` after the executor wrote it skipped the log, published an empty buffer and raised. The event the executor then added was never published: reading the result again raises at once, since `@outcome_handled` is set.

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

When both tested `@finalized` before either wrote it, both went on, and both read the handle before either cleared it:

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

The fix, design 4 of this page: the executor finishes the log of a failure before it unlocks the mutex.

```mermaid
sequenceDiagram
  autonumber
  participant R as reader
  participant I as QueryIntent
  participant E as executor thread
  participant B as EventBuffer
  Note over E: holds the intent's mutex
  E->>I: deliver_failure, pump_retries, cast_before_release
  alt before #60652
    E->>I: @mutex.unlock
    R->>I: execute_or_wait: available, and the mutex is free
    E->>I: checkin, finalize_remaining_intents:<br/>finish_log sets @finalized = true
    R->>I: finish_log(exception: @error): @finalized, so it returns
    R->>B: flush: nothing, then raise @error
    rect rgb(255, 225, 225)
      E->>B: handle.finish adds the event
      Note over R,B: ✗ EventReachesSubscribers
    end
  else #60652
    E->>I: finish_log(exception: @error): @finalized = true
    E->>B: handle.finish adds the event
    E->>I: @mutex.unlock
    R->>I: execute_or_wait: available, and the mutex is free
    R->>B: flush: the one event
    R->>I: finish_log: @finalized, so it returns
    R->>R: raise @error
  end
```

The reader's fast path already waits for the mutex, since #60600, so it sees a log that is finished or one nobody else will touch. The reader then finds the intent finalized, and its `pump_retries` no longer calls `attempt_retry` on the executor's connection: `RetriedByOwner` held, as a design, in ten of the twelve shapes where the code before it violated it. The other two are those of a first attempt that raises early, where nothing has finalized the intent: the line in the `rescue` is for them, below.

The line in the `rescue` is for an error that did not go through the `rescue Exception` of `execute_intent`, which is what finalizes the others.

`finish_log` itself does not raise in the model. In Ruby `finish_intent_log` clears the handle before it reads `exception.message` and calls `handle.finish`; an error there, in the new call inside the `begin`, goes to the `rescue`, whose own `finish_log` finds the intent finalized, and the event is lost, as it was before #60652 when the same error was raised in the executor's checkin.

`failed_query_event_test.rb` has the two traces and a control with one event when the reader arrives after the checkin. The two traces fail on `710e3a4dec2`, the first parent of the merge, and all three pass on `2aec7ea9288`, the merge, in three runs on each.

### A connection that was not ready left the intent pending and finalized

`before_60652_reader_fails_first`. When `ensure_connection_ready` raises, the `rescue Exception` of `execute_intent` calls `finish_log(exception: error)`. `settle_failure` does nothing there, since `@error` is not set yet, and `@finalized` becomes true. The rescue of `execute_or_skip` then set `@error` and nothing else. The intent was still `pending?`.

On the executor that needed no interleaving. The reader found the intent pending, fell back, sent the query, and `deliver_result` raised `FinalizedError`. The reader saw that, not `ConnectionFailed`.

The reader's fallback has the same rescue, and its `ensure_result` settled the failure in `pump_retries`, after it had unlocked the mutex. An executor that got to the intent in between found it pending, sent the query and raised `FinalizedError`, which became `@error`:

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

The log the executor started for that query was never finished either. The same rescue on the reader, without a lease, settled the failure in `pump_retries` on the connection it had checked in: `before_60652_reader_settles`, `SettledByOwner` in 28 states.

The fix, design 1 of this page: both rescues set `@raw_result_available = true`, so an intent whose attempt raised is no longer `pending?` and nobody runs it again.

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
  alt before #60652
    E->>I: rescue: @error = error
    E->>I: @mutex.unlock
    R->>I: execute_or_wait: pending?, so the fallback
    R->>R: perform_query on its own connection
    rect rgb(255, 225, 225)
      R->>I: deliver_result raises FinalizedError
      Note over R,C: ✗ NoFinalizedError
    end
  else #60652
    E->>I: rescue: @error = error,<br/>@raw_result_available = true
    E->>I: @mutex.unlock
    R->>I: execute_or_wait: not pending?
    R->>R: ensure_result: raise @error, the ConnectionFailed
  end
```

The reader's side is the same line. Its fallback that failed is settled inside the mutex, so the `settle_failure` of its `pump_retries` has nothing left to do on a connection it has checked in (`before_60652_reader_settles`), and an executor that comes next skips the intent (`before_60652_reader_fails_first`, `before_60652_reader_raises_early`).

What it leaves: a fallback without a lease that raised before its `begin` still calls `attempt_retry` on the connection it checked in, from the `pump_retries` of `ensure_result` (`retry_asked_after_checkin`, 18 states). The intent is not finalized there, since nothing started its log. `attempt_retry` returns false for a query with no retry budget, so nothing follows from it; it is one more call for the owner check of #60621.

### A fallback that raised before it sent let the reader cast on the executor's connection

`before_60652_reader_raises_early`. `execute_intent` calls `type_casted_binds` and `materialize_transactions` before its `begin`, so an error of theirs does not go through the `rescue Exception` that finalizes the intent. On the reader's fallback the `rescue` of `execute_or_wait` set `@error` and nothing else, since `@adapter` is set. The intent was still `pending?`, and the reader went on into `ensure_result`, past the mutex. An executor that ran the intent then delivered a result, which cleared `@error`, and the reader cast it.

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

The reader got rows, and never the error its own attempt raised. With #60652 the `rescue` of `execute_or_wait` sets `@raw_result_available`, the executor finds the intent not pending, and the reader raises its own error.

`failed_before_send_test.rb` has three tests: the executor's connection not ready, which needs no interleaving, and the traces of `before_60652_reader_fails_first` and `before_60652_reader_raises_early`, with `materialize_transactions` made to raise on the reader's thread. Each asserts the error of the attempt and that nobody sends the query again. All three fail on `710e3a4dec2` and pass on `2aec7ea9288`, in three runs on each.

### Why the two halves are one change

They change the same `rescue` of `execute_or_skip`, and design 1 without design 4 leaves an intent that is available and not finalized, which is what the reader's `pump_retries` acts on. The model checked them as two designs; #60652 merged them as one.

The model has that as a what-if: an executor whose retry raises before the `begin` of `execute_intent`, so that nothing finalizes the intent, with an error the adapter would retry. The reader is then granted the retry and runs the query on the executor's connection. The code before #60652 had the route, between two writes of the executor's checkin: `finish_log` set `@raw_result_available` in `settle_failure`, and `@finalized` after it (34 states). Design 1 alone does not close it. It sets `@raw_result_available` in the `rescue`, so the route is open from the `@mutex.unlock` to the end of the checkin (`retry_raises_early_settled`, 33 states). Design 4's line in the same `rescue` closes it, alone or with design 1:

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
  alt before #60652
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
  else #60652
    E->>I: rescue: @error = error, @raw_result_available = true
    E->>I: finish_log(exception: error): @finalized = true
    E->>I: @mutex.unlock
    R->>I: pump_retries: @finalized, so no retry
    R->>R: raise @error
  end
```

`retry_raises_early` and `retry_raises_early_reader` hold, with a budget of two. What #60652 gives up is the retry: the executor finalizes a failure that could have been retried with the budget that is left (`retry_given_up`, `RetriesSpent` in 26 states), where the code before it let the reader retry it, on a connection it did not hold. Those two configurations leave out `RetriesSpent`.

It is a what-if because nothing found in the Ruby raises there on a retry. What `execute_intent` runs before its `begin` is `processed_sql`, which is memoized, `type_casted_binds` and `materialize_transactions`, and none was found to raise an error that `retryable_failure?` accepts on a retry of a scheduled query. Outside a transactional test the executor's connection has no transaction to materialize. On a first attempt the same three can raise, which is `before_60652_reader_raises_early`, and there design 4's line is what keeps the reader from asking the executor's connection for a retry: without it `RetriedByOwner` fails (mutation 4c below).

## Replay: #60650, the connection's lock before the intent's mutex

[#60650](https://github.com/rails/rails/pull/60650) merged as `5f68f62bd6e`, on top of #60652. Without whitespace its change to `query_intent.rb` is `connection.lock.synchronize do`, its comment and its `end`, around the section the mutex guards: design 3 of this page. The model has it as `LockBeforeMutex`.

### In a transactional test, reading inside a transaction block deadlocked

`before_60650` and `before_60650_reader_hangs`. The executor took the intent's mutex, then the pinned connection's lock, in `execute_intent`. `within_new_transaction` holds that lock for the whole block, and the reader takes the mutex inside it.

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

Outside a transaction block the same test was safe: the reader holds the lock only for the length of a query. So was the application, where the executor has a connection of its own and its lock never waits: a `ConcurrentUseCheck` since #60621, which the model has as the `NullLock` it was (`main_in_transaction`).

A test suite waited for ever.

### The fix

`execute_or_skip` takes the connection's lock around the `try_lock` and everything the mutex guards. Outside a transactional test that lock was `NullLock`, as it is in the model, and nothing changes. Since #60621 it is a `ConcurrentUseCheck`, which has its paragraph below.

```ruby
@pool.with_connection do |connection|
  connection.lock.synchronize do
    return unless @mutex.try_lock
    begin
      # as before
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
  alt before #60650
    E->>I: @mutex.try_lock
    R->>C: transaction do: @lock.synchronize
    R->>I: future.result: @mutex.synchronize waits
    rect rgb(255, 225, 225)
      E->>C: execute_intent: @lock.synchronize waits
      Note over R,C: ✗ NoLockCycle
    end
  else #60650, the executor first
    E->>C: connection.lock.synchronize
    E->>I: @mutex.try_lock
    R->>C: transaction do: @lock.synchronize waits
    E->>C: execute_intent, deliver_result, cast_before_release
    E->>I: @mutex.unlock
    E->>C: the end of the lock's block
    R->>I: future.result: the result is there
  else #60650, the reader first
    R->>C: transaction do: @lock.synchronize
    E->>C: connection.lock.synchronize waits
    R->>I: future.result: pending?, so the fallback runs the query
    R->>C: the end of the transaction block
    E->>I: @mutex.try_lock, not pending?, @mutex.unlock
  end
```

**The order of the locks, with `checkout`.** The model has the pinned `checkout` as its three steps: the connection's lock, the pool's monitor inside it, and the return out of both. With #60650 the order is the same on every thread, and the pool's monitor is always the innermost:

| Thread | Takes, in order |
|---|---|
| executor | the session's read lock; in `checkout` the connection's lock then the pool's monitor, both released; the connection's lock; the mutex, by `try_lock` only; the connection's lock again in `execute_intent`, which is reentrant |
| reader inside `transaction do` | the connection's lock; the mutex, which it waits for |
| reader's fallback without a lease | the mutex; in `checkout` the connection's lock then the pool's monitor |
| another thread of the test | in `checkout` the connection's lock then the pool's monitor; the connection's lock for its query |

The one place where a thread takes the connection's lock while it holds the mutex is the reader's fallback. The executor that holds the lock then does not wait for the mutex: its `try_lock` fails and it lets the lock go. `pinned_fallback` and `pinned_in_transaction` hold `NoLockCycle`, `ReaderReturns` and `AllReturn` with the third thread checking out and querying at any point. `unpin_connection!` takes the two in the same order; it is not in the model.

**With the owner check of #60621.** The model does not have it, so this is from reading the pin and from the Ruby runs on it. Outside a transactional test the connection's lock is a `ConcurrentUseCheck` (`abstract_adapter.rb` 315). Its `synchronize` (324) never waits. For the connection's `@owner` it marks the owner as inside for the length of the block, and yields at once when the owner is inside already. For any other thread it raises when the owner is inside. The executor takes the lock of #60650 inside `with_connection`, which has leased the connection to it (`lease`, 435). It is the owner, so the check cannot raise for it, and the locks it takes inside that block, in `execute_intent` (`database_statements.rb` 755), `deliver_result` and `settle_failure`, are the reentrant case. A connection pinned with a lock keeps its `ThreadMonitor` (`connection_pool.rb` 437, `abstract_adapter.rb` 297), so the deadlock and its fix are as above.

What #60650 changes there is how long the executor counts as inside: the whole of its section, where before it was each query and the checkin (`connection_pool.rb` 760). The mutex keeps the reader out of that section, but for the moment between `@mutex.unlock` and the end of the lock's block. The one call of the reader that takes the lock of the executor's connection is `settle_failure` (`query_intent.rb` 421), for a failure nobody settled. Since #60652 the executor leaves none: `SettledByOwner` holds in every configuration of main.

**It changed one test of Rails.** `test_load_async_instrumentation_is_thread_safe` in `load_async_test.rb` held the executor inside `start_intent_log` until the test's thread had run `Post.count`. With the lock first the executor is inside the pinned connection's lock there, `Post.count` waits for that lock, and the test hung, as the design's runs had found. #60650 lets the executor go once the test's thread has started its log. It is also the cost of the fix: in a transactional test, a query of the test's thread now waits for the executor's `start_intent_log` as well as for its query.

`pinned_deadlock_test.rb` is the trace of `before_60650`, read inside a transaction block with a `Timeout` of three seconds, and a control: another thread of the test checks the connection out and queries while the executor runs, and waits for the connection's lock. The first fails on `93391b1b344`, the first parent of the merge, with `Timeout::Error`, and both pass on `5f68f62bd6e`, the merge, in three runs on each.

## Replay: #60672, reading a query whose session ended raises `Canceled`

[#60672](https://github.com/rails/rails/pull/60672) merged as `3b1392186d0`. Its change to `query_intent.rb` is design 5 of this page, line for line. The model has it as `EndedCancels`.

### A session that another thread ended left the reader without an adapter

`before_60672`. From `async_schedule!` until somebody runs the query, `@adapter` is `nil`. A session that ends in that time makes the intent not `pending?`, and two places then called the adapter anyway.

The first was `future_result`, which `select_all` calls right after it has posted the query: the intent was not pending, so it asked `can_run_async?`, which is `adapter.async_enabled?`. That is the trace TLC reports, in 4 states.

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

The second was one call later. `FutureResult#result` tests `canceled?`, and `execute_or_wait` tests `pending?` with the mutex. A session that ended between the two made the intent neither, nobody ran the query, and `ensure_result` called `adapter.handle_warnings`: `NoMethodError` again.

A session belongs to the thread that scheduled the query, and that thread ends it. So the reader here is another thread that was handed the future, or the request's thread when something else ends its session. #60672 fixes both.

### The fix

Rails already said what a query is whose session ended: `canceled?`, and `FutureResult#result` raises `FutureResult::Canceled` for it. That is what the request's own thread gets after an exception ended its request (`connection_management_test.rb`, "cancel asynchronous queries if an exception is raised"), and what the reader of the finding got when it read a second time. In the two races the intent is no longer pending, but no thread has picked up a connection. #60672 makes both give the same answer as everywhere else:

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
  # the fallback, as before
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
  alt before #60672, the session ends before select_all returns
    O->>S: finalize: @active.make_false
    R->>I: future_result: pending? is false
    rect rgb(255, 225, 225)
      R->>I: can_run_async?: adapter.async_enabled?
      Note over R,O: ✗ AdapterNotNil: NoMethodError out of select_all
    end
  else #60672, the same
    O->>S: finalize: @active.make_false
    R->>I: future_result: @session is set, so a FutureResult
    R->>I: result: canceled?, so raise Canceled
  else before #60672, the session ends inside FutureResult#result
    R->>I: result: canceled? is false
    O->>S: finalize: @active.make_false
    Note over R: holds the intent's mutex
    R->>I: execute_or_wait: pending? is false, so nothing to do
    Note over R: holds no lock
    rect rgb(255, 225, 225)
      R->>I: ensure_result: adapter.handle_warnings
      Note over R,O: ✗ AdapterNotNil: NoMethodError out of result
    end
  else #60672, the same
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

**Why check under the mutex.** A reader already past `canceled?` can find a result, or an adapter with a failure that nobody has settled yet. It still handles either as before. Only if neither is there and `pending?` is false has the session ended before anybody ran the query. The existing `rescue` of `execute_or_wait` settles it: it sets `@raw_result_available` and `@finalized` for an error without an adapter, before #60652 and since, and `ensure_result` asks an adapter nothing for an intent like that.

Skipping warnings with `adapter&.` would still leave `cast_result` with nothing to cast. Running the fallback on the reader's connection instead would start a query for a session that is over.

`session_ends_test.rb` has the two traces, which assert `Canceled` and that nobody sends the query, and a control: a reader that was past `canceled?` when the session ended, and whose query the executor had run, gets its rows. The two traces fail on `7e7389cdaaa`, the first parent of the merge, with `NoMethodError`, and all three pass on `3b1392186d0`, the merge, in three runs on each.

## The checks have teeth

The lines of #60652 (1 and 4 below), #60650 (3) and #60672 (5) were mutated while they were designs, and what merged is those lines. The mutations of 1, 3 and 4 were checked before #60648 merged, with its switch on. Those of 5 were checked after it, with another thread that can end the session. The mutations of #60648 are under its replay. "Holds" is said where a mutation changes nothing the model can see.

| | Mutation | Shape | Breaks |
|---|---|---|---|
| 1a | the executor's rescue does not set `@raw_result_available` | not ready | `NoFinalizedError`, `NothingLeased` |
| 1b | the reader's rescue sets it only `unless @adapter`, as before #60652 | not ready, no lease | `SettledByOwner`, `NoFinalizedError`, `NothingLeased` |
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
| 5a | `future_result` as before #60672 | another thread may end the session: main, a retry, not ready, no lease, `caller_runs` | `AdapterNotNil` in all five |
| 5b | no raise in `execute_or_wait` | the same five | `AdapterNotNil` in four; holds with `caller_runs`, where the reader that finds the session active runs the query itself |
| 5c | the raise `unless @raw_result_available`, whatever `@adapter` is | the same five | holds with the other fixes. With design 5 alone and a connection that is not ready, `CanceledNeverSent`: the executor sent the query and failed before sending its retry. The reader would replace that error with `Canceled` |
| 5d | the raise `unless @adapter`, whatever `@raw_result_available` is | the same five | holds: the reader skips this branch after a failed fallback checkout, and `cancel` has already set `Canceled` |
| 5e | the raise whenever the intent is not pending | the same five | `CanceledNeverSent` in four: a reader gets `Canceled` for a query that was sent |

The Rails diffs of the designs, the configurations that checked them alone and together, and `designs/fixed_test.rb` went once all four had merged. As designs, each was applied to a Rails clone with the hazard tests of this directory, which failed where they should, and Rails' own `asynchronous_queries_test.rb`, `relation/load_async_test.rb`, `connection_pool_test.rb` and `connection_management_test.rb` passed, on SQLite and, for 1, 3 and 4, on PostgreSQL. Design 5 was also run on `734da2e653b`, with #60652 and #60650 merged.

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

The model has the merged `cancel` as seven steps, and `CancelSettles = TRUE` in every configuration but `before_60600` and `before_60648`. Its lines were mutated while it was a design, with the other designs on:

| Mutation | Shape | Breaks |
|---|---|---|
| `cancel` does not set `@raw_result_available` | `cancel` | `CanceledNeverSent`, `NoFinalizedError`, `EventReachesSubscribers`, `NothingLeased` |
| `cancel` does not set `@finalized` | `cancel` | `AdapterNotNil` |
| `cancel` without the mutex | `cancel` | `CanceledNeverSent`, `NoFinalizedError`, `RetriesSpent`, `EventReachesSubscribers`, `NothingLeased` |
| no second `pending?`, with the mutex | `cancel` | `CanceledNeverSent` |
| no `@mutex.unlock` | `cancel` | `NothingLeased`, the liveness |
| `@raw_result_available` before `@error` and `@finalized` | `cancel` | holds: the three writes are inside the mutex |
| `@mutex.synchronize` in place of `try_lock`, without #60650 | pinned, `cancel` | `NoLockCycle`, the liveness: a `cancel` inside a transaction block is the deadlock again |
| the same, with #60650 | pinned, `cancel` | holds |

`cancel_test.rb` asserts the fix, that a cancelled query is not sent and that reading it raises `Canceled`, with a control: `cancel` on a query the executor is running returns while the executor still holds the mutex, and the reader gets the rows. The first fails on `c1d14b9800a`, the first parent of the merge, and both pass on `fa97e1c4ddc`, the merge, in three runs on each.

## Since `fa97e1c4ddc`

Between the pin before, `fa97e1c4ddc`, and `3b1392186d0`, `query_intent.rb` changed only by #60652, #60650 and #60672: `git diff` from each merge's first parent to the next is empty for it. `future_result.rb`, the tracker and `connection_pool.rb` did not change. Two other changes touch the files the model reads, and neither is in it:

- `ConcurrentUseCheck#synchronize` (`abstract_adapter.rb` 324) masks interrupts only around its own `ensure` since [#60644](https://github.com/rails/rails/pull/60644) (`05c91b1d7f8`). The model has no interrupts and no check;
- [#60658](https://github.com/rails/rails/pull/60658) (`0f7a4a12049`) adds `transaction_manager.raise_if_aborted` after `ensure_connection_ready` in `execute_intent` (`database_statements.rb` 762) and in `with_raw_connection`, and keeps the transactions of a reconnect whose restore a subscriber wrote in. Inside the connection's lock and before the query, it is one more way for an attempt to raise there, which the model has as `NotReadyOn`, and the rest is the adapter model's.

From `3b1392186d0` to `e677d4263aa`, the intent, tracker, future and `execute_intent` are unchanged. Since then, [#59822](https://github.com/rails/rails/pull/59822) captures the executor deadline in `QueryIntent`, uses it during `execute_or_skip` and uses the reader's deadline in the foreground fallback. It also bounds ordinary checkout waits and adds deadline checks to the adapter. The order of the locks when no deadline expires is unchanged. [#60738](https://github.com/rails/rails/pull/60738) changes the invalidation order when the adapter abandons a connection, outside these steps. #60684 adds lazy fixture setup, materialization and silencing, including the second materialization inside `execute_intent`. It does not change `QueryIntent` or checkout; its rebase changes no fixture step here.

## The Ruby tests

They run on SQLite with the stand-in for `cases/helper` and `load_async_helper.rb`, which wraps a method of the adapter for the length of a test and holds a query back from the executor. Each was run three times on each commit.

| Test | Asserts | Fails on | Passes on |
|---|---|---|---|
| `cast_before_release_test.rb` | the fix of #60600 | `bf7957a6acc` | `fa4220e52bb9`, and `3b1392186d0` |
| `cancel_test.rb` | the fix of #60648, and a control | `c1d14b9800a`, its first test | `fa97e1c4ddc`, and `3b1392186d0` |
| `failed_before_send_test.rb` | the fix of #60652: the error of the attempt, from the executor's side and from the reader's, and no query sent again | `710e3a4dec2`, all three | `2aec7ea9288`, and `3b1392186d0` |
| `failed_query_event_test.rb` | the fix of #60652: one event, and a control | `710e3a4dec2`, two of three | `2aec7ea9288`, and `3b1392186d0` |
| `pinned_deadlock_test.rb` | the fix of #60650: the read returns, and a control | `93391b1b344`, the first | `5f68f62bd6e`, and `3b1392186d0` |
| `session_ends_test.rb` | the fix of #60672: `Canceled`, and a control | `7e7389cdaaa`, two of three | `3b1392186d0` |
| `reader_touches_test.rb` | the hazard: `handle_warnings` on a connection another thread holds, and with a warning and an action, its `warning_ignored?` | | passes on `3b1392186d0`, `f45ac39814e` and `047b63696c6` while it exists; both tests fail with the design applied |

Each replay fails on the first parent of its merge and passes on the merge: `fa4220e52bb9` for #60600, `fa97e1c4ddc` for #60648, `2aec7ea9288` for #60652, `5f68f62bd6e` for #60650 and `3b1392186d0` for #60672. On `f45ac39814e` all seven files pass, three runs each; `reader_touches_test.rb` still asserts the open behaviour. `failed_before_send_test.rb` and `failed_query_event_test.rb` are both #60652's: the first is its design 1, the second its design 4.

## Not modelled

- a `Timeout` or a kill of the executor or of the reader, in any step: `@mutex.unlock` and the checkin are in `ensure` blocks, and nothing here says what an interrupt between them leaves;
- more than one scheduled query, and so the order of the executor's queue, its threads, and two intents in one connection's `@unfinalized_intents`;
- more than one reader of the same `FutureResult`, and a `Promise` on it;
- a session that ends before `async_schedule!` has stored it: `current_session` raises without a session, and one that ended in between is the same to the intent as one that ends right after;
- except for the first fixture `BEGIN` in `lazy_fixture`, what a query does to a transaction (`mark_transaction_dirty`, `materialize_transactions`, `invalidate_transaction`) beyond who calls it, and the retry budget's deadline and reconnect, which are in [`Adapter.tla`](../adapter/README.md);
- #59822's executor deadline, including which deadline the executor and the reader's fallback use and what expiration does to a query, checkout or retry;
- `RangeError` in `run_query!`, and an error of `cast_before_release`, which is kept in `@cast_error`;
- warnings as more than a call on the connection: what they are, which are ignored, the action and an error of either. The Ruby runs under [the design](#a-design-the-thread-that-ran-the-query-drops-the-ignored-warnings) cover those;
- an error of `finish_log` or `finish_intent_log` themselves;
- the checkout as more than taking a connection nobody owns: the queue, the timeout, the reaper and `verify` on checkout are in [`Pool.tla`](../pool/README.md). The executor's checkout always finds a connection here;
- beyond the first fixture `BEGIN`, the pinned connection as more than its lock and the pool's monitor around its checkout: `unpin_connection!`, a pin without `lock_thread`, `verify` on checkout, and a server thread of a system test as the reader;
- the owner check of #60621, which the pin has: the uses of a connection are marked for it, and it is not a switch yet. A connection that is not pinned has `NullLock` in the model. What this page says of the check is from reading the pin and from the Ruby runs on it;
- the session's read-write lock as more than readers and one writer that waits for them: `Concurrent::ReadWriteLock` lets a writer in before readers that arrive later;
- a failing `BEGIN`, the isolation hint, nested transaction SQL, and subscriber calls in `lazy_fixture`;
- fibers as the isolation level, and the proxy pool of the Ractor handler, which has its own executor and makes a new adapter object for every checkout. What `reader_touches` is there was run in Ruby, not modelled;
- `Relation#load_async` above `select_all(async: true)`: `Relation#reset`, `exec_queries` and the query cache.
