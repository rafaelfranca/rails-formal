# `active_record/load_async`

A query scheduled with `load_async`: `ActiveRecord::ConnectionAdapters::QueryIntent` as of rails/rails `fee38901ff7`, with the parts of `AbstractAdapter`, `ConnectionPool`, `AsynchronousQueriesTracker::Session` and `FutureResult` it calls. One thread schedules the query and reads it, a thread of the pool's executor runs it on a connection of its own, and a third thread may check that connection out once the executor is done with it.

The checkout queue and the reaper are in [`active_record/pool`](../pool/README.md), and what a query does to a transaction and to its retries in [`active_record/adapter`](../adapter/README.md).

## Findings

| Finding | Configuration | Status | Ruby test |
|---|---|---|---|
| The reader cast the result on the executor's connection after its checkin, while another thread could hold it | `before_60600` | fixed by [#60600](https://github.com/rails/rails/pull/60600) | `cast_before_release_test.rb` |
| A reader that arrives during the executor's checkin loses the `sql.active_record` event of a failed query | `lost_event` | open | `failed_query_event_test.rb` |
| A reader and the executor's checkin that finish the log of a failed query together publish its event twice | `double_event` | open | `failed_query_event_test.rb` |
| The reader still handles the warnings and finishes the log of a query on the executor's connection, which another thread may hold | `reader_touches` | open; for [#60621](https://github.com/rails/rails/pull/60621), the owner check | `reader_touches_test.rb` |
| In a transactional test, a scheduled query read inside a transaction block deadlocks with the executor | `pinned_deadlock`, `pinned_reader_hangs` | open | `pinned_deadlock_test.rb` |
| The reader's fallback fails before it sends the query, the executor runs the intent before the reader settles the failure, and the reader gets `FinalizedError` | `reader_fails_first` | open | `failed_before_send_test.rb` |

Two more are bugs of main that need no interleaving. The model has a configuration for each, which says what the code does, and they are not counted as its findings:

| Bug | Configuration | Ruby test |
|---|---|---|
| The executor's connection is not ready: the reader sends the query itself and gets `FinalizedError`, not the connection's error | `executor_fails_first` | `failed_before_send_test.rb` |
| `FutureResult#cancel` cancels nothing: the executor still sends the query, and the reader gets its rows | `cancel_still_sent` | `cancel_test.rb` |

## The model

### The code

The diagrams of this page are of the Ruby, with its names. A participant is a thread or what it talks to, a note says which locks the thread holds from there on, and the step that breaks a property is in red, with the name of the property.

**The threads and the locks.** The intent's `@mutex` is the only lock the reader and the executor share outside a transactional test. There, the pinned connection's `@lock` is a monitor, and both take it too.

```mermaid
flowchart LR
  R["reader<br/>select_all(async: true), FutureResult#cancel,<br/>FutureResult#result, Session#finalize"]
  E["executor thread<br/>QueryIntent#execute_or_skip"]
  O["third thread<br/>checkout, checkin"]
  mutex[["QueryIntent @mutex<br/>try_lock by the executor,<br/>synchronize by the reader"]]
  session[["Session @lock<br/>a read-write lock"]]
  clock[["connection @lock<br/>NullLock, or a monitor<br/>when the connection is pinned"]]
  pool[["ConnectionPool<br/>each connection's @owner"]]
  E -- "first: read lock,<br/>for all of execute_or_skip" --> session
  E -- "second: with_connection" --> pool
  E -- "third" --> mutex
  E -- "last: execute_intent" --> clock
  R -- "transaction do, to the<br/>end of the block" --> clock
  R -- "execute_or_wait" --> mutex
  R -- "the fallback: with_connection,<br/>holding the mutex" --> pool
  R -- "finalize(true): write lock" --> session
  O -- "the executor's connection,<br/>after its checkin" --> pool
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

### Actions

One step is one critical section or one unlocked access. `execute_intent`, `pump_retries`, `finish_log` and `checkin` are called from several places, so their steps take the thread as a parameter.

| Model action | Ruby (`query_intent.rb` unless said) |
|---|---|
| `RSchedule`, `RFuture` | `async_schedule!` (423) and `ConnectionPool#schedule_query`; with `QueueFull`, `caller_runs`. Then `future_result` (237), which calls `adapter.async_enabled?` when the query is no longer pending |
| `ExP1`, `ExRd`, `ExP2` | `execute_or_skip` (153): `pending?`, `@session.synchronize`, `pending?` |
| `ExCheckout`, `RCheckout` | `ConnectionPool#with_connection`, `#checkout`, `AbstractAdapter#lease` |
| `ExTry`, `ExP3`, `ExSet` | `@mutex.try_lock`; the third `pending?`; then `@event_buffer` and `@adapter = connection` |
| `RqLog` | `AbstractAdapter#start_intent_log` (`database_statements.rb` 844), before the connection's lock |
| `RqLock`, `RqReady`, `RqSend`, `RqDeliver`, `RqRel` | `execute_intent` (745): `@lock.synchronize`, `ensure_connection_ready`, `perform_query`, `deliver_result` or `deliver_failure`, and its `rescue Exception` (773) |
| `FlCheck`, `FlSet`, `FlRead`, `FlFin`, `FlAdd` | `finish_log` (371): `return if @finalized`; `settle_failure` and `@finalized = true`; then `finish_intent_log` (868), which reads the handle, clears it and takes the intent off `@unfinalized_intents`, and last calls `handle.finish`, which adds the event |
| `PrCheck`, `PrReset`, `PrSettle` | `pump_retries` (383): `adapter.attempt_retry` for any error of an intent that is not finalized, `reset_for_retry` and `run_query!`, `settle_failure` |
| `ExCast`, `RFallbackCast` | `cast_before_release` (406) |
| `ExRescue`, `ExUnlock`, `ExRdRel` | `rescue => error` (175), `@mutex.unlock`, the end of `@session.synchronize` |
| `CiTake`, `CiExpire` | `ConnectionPool#release_connection` and `#checkin`: the lease is released, then, in the pool's monitor, `AbstractAdapter#expire` runs `finalize_remaining_intents` (884) and `@owner = nil`. No checkout or checkin of another thread runs in between |
| `CancelCheck`, `CancelSet` | `cancel` (195): `pending?`, then `@error = Canceled` |
| `RFast`, `RMutex`, `RPending`, `RRescue`, `RUnlock` | `execute_or_wait` (482): the unlocked fast path, `@mutex.synchronize`, `pending?`, and its `rescue` (500) |
| `RFlush1`, `RFlush2`, `RWarn`, `RFlush3`, `RCast` | `ensure_result` (312), outside every lock: `flush` and `pump_retries`; the second `flush`; `handle_warnings` and `finish_log(exception: @error)`; the last `flush`; `cast_result` |
| `RChoose` | the reader's next call; `transaction do` is `TransactionManager#within_new_transaction`, which holds the connection's `@lock` to the end of the block |
| `RFinalize`, `RWriteLock` | `Session#finalize`: `@active.make_false`, and with `wait` the write lock |
| `OCheckout`, `OCheckin` | another thread's `checkout` and `checkin` of the connection the query ran on |

### Properties

| Property | Meaning |
|---|---|
| `UsedByOwner` | a query is sent and a result is cast on a connection only by the thread that is its `@owner` |
| `TouchedByOwner` | the same of everything else the intent does with its connection: the log of the query, the transaction it marks dirty, its warnings, `attempt_retry` and `async_enabled?` |
| `NoFinalizedError` | nothing delivers to or resets a finalized intent |
| `DeliveredOnce` | the query is sent at most once, and once more for each retry it was granted |
| `OneEvent` | the query has at most one `sql.active_record` event |
| `EventReachesSubscribers` | once the reader has its answer and the executor is done, the event is published, and none is left in the buffer |
| `CanceledNeverSent` | the executor does not send a query the reader cancelled |
| `NoLockCycle` | the executor does not wait for the connection's lock with the mutex, in `execute_intent` or in a `settle_failure` that has something to settle, while the reader waits for the mutex with that lock |
| `NotInTransaction` | the executor sends nothing on the reader's connection inside the reader's transaction block |
| `SessionQuiet` | once `finalize(true)` has returned, the executor is not running the query |
| `NothingLeased` | when every thread is done, no lock or monitor is held, the executor leases nothing, and a query that was read has its log finished |
| `ReaderReturns` (liveness) | the reader gets to the end of its request |

On a pinned connection every thread borrows the connection of the test's thread, so the two owner properties say nothing there.

## Configurations

Every configuration has the reader, the executor and two connections, or one when it is pinned. "Holds, 2,387 states" is the number of distinct states TLC visits, and "violated in 38 states" the length of the trace it reports.

### Current main

Each checks `UsedByOwner`, `NoFinalizedError`, `DeliveredOnce`, `NoLockCycle`, `NotInTransaction`, `NothingLeased`, `SessionQuiet` and `ReaderReturns`.

| Configuration | What it allows | Result |
|---|---|---|
| `main` | a query that succeeds or fails; the reader has a lease, reads at any point or not at all; the third thread | holds, 2,387 states |
| `main_fallback` | the reader has no lease, so its fallback checks a connection out, which may fail | holds, 6,949 states |
| `main_caller_runs` | the queue is full: the reader runs `execute_or_skip` on its lease | holds, 69 states |
| `main_caller_runs_fallback` | the same without a lease | holds, 267 states |
| `main_retries` | failures that can be retried, a budget of two | holds, 7,072 states |
| `main_retries_fallback` | the same with a budget of one and no lease | holds, 13,641 states |
| `main_cancel` | `cancel` at any point before the read, a retry | holds, 15,574 states |
| `main_session_waits` | `finalize(true)`, a retry | holds, 4,899 states |
| `main_in_transaction` | the reader reads inside a transaction block on its own connection | holds, 4,181 states |
| `pinned` | a transactional test, a retry, `finalize(true)` | holds, 1,749 states |
| `pinned_in_transaction` | a transactional test that reads inside a transaction block: the safety properties but `NoLockCycle`, without the liveness | holds, 868 states |

`main_cancel` holds because `cancel` changes nothing those properties see: see `cancel_still_sent`.

### Open on main

| Configuration | Differs from `main` in | Result |
|---|---|---|
| `lost_event` | the property | `EventReachesSubscribers` violated in 38 states |
| `double_event` | the property | `OneEvent` violated in 39 states |
| `reader_touches` | the property | `TouchedByOwner` violated in 15 states |
| `pinned_deadlock` | pinned, and the reader may read inside a transaction block | `NoLockCycle` violated in 14 states |
| `pinned_reader_hangs` | the same | `ReaderReturns` violated: the two threads wait for each other for ever |
| `reader_fails_first` | no lease, and the reader's connection may not be ready | `NoFinalizedError` violated in 34 states |
| `executor_fails_first` | the executor's connection may not be ready | `NoFinalizedError` violated in 31 states |
| `cancel_still_sent` | the reader may cancel | `CanceledNeverSent` violated in 17 states |

### Replay

| Configuration | Differs from `main` in | Result |
|---|---|---|
| `before_60600` | `CastBeforeRelease = FALSE` | `UsedByOwner` violated in 24 states |

## Open findings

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

`handle_warnings` reads `ActiveRecord.db_warnings_action` and calls it for each warning; it sends nothing itself. What the property is for is the owner check of [#60621](https://github.com/rails/rails/pull/60621): a check on every use of a connection raises here unless these calls are left out of it or moved to the thread that holds the connection. The model marks each use of a connection with its kind, so that the check can be added as a switch over the same steps:

| Kind | Ruby | By a thread that does not own the connection, on main |
|---|---|---|
| `query`, `cast` | `perform_query`, `cast_result` | never: `UsedByOwner` |
| `dirty` | `settle_failure`, which marks the transaction dirty | never, in the nine unpinned configurations of main |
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

Outside a transaction block the same test is safe: the reader holds the lock only for the length of a query. So is the application, where the executor has a connection of its own and its lock is `NullLock` (`main_in_transaction`).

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

### `cancel` cancels nothing

`cancel_still_sent`. `QueryIntent#cancel` sets `@error` to a `Canceled` and nothing else. `pending?` does not look at `@error`, so the executor sends the query, `deliver_result` clears `@error`, and `FutureResult#result` returns the rows. `canceled?` is true only once the session is over. It needs no interleaving, and `cancel_test.rb` shows it. `Relation#reset` calls it for a relation that was scheduled and not read.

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

## The Ruby tests

They run on SQLite with the stand-in for `cases/helper` and `load_async_helper.rb`, which wraps a method of the adapter for the length of a test and holds a query back from the executor.

| Test | Asserts | On `fee38901ff7` |
|---|---|---|
| `cast_before_release_test.rb` | the fix of #60600 | passes; fails on `bf7957a6acc` |
| `failed_query_event_test.rb` | the hazard: no event, and two | passes |
| `reader_touches_test.rb` | the hazard: `handle_warnings` on a connection another thread holds | passes |
| `pinned_deadlock_test.rb` | the hazard: the read does not return in a second, with the lock and the mutex held as in the trace | passes |
| `failed_before_send_test.rb` | the hazard: `FinalizedError`, from the executor's side and from the reader's | passes |
| `cancel_test.rb` | the hazard: the cancelled query is sent and read | passes |

Each was run ten times on `fee38901ff7`.

## Not modelled

- a `Timeout` or a kill of the executor or of the reader, in any step: `@mutex.unlock` and the checkin are in `ensure` blocks, and nothing here says what an interrupt between them leaves;
- more than one scheduled query, and so the order of the executor's queue, its threads, and two intents in one connection's `@unfinalized_intents`;
- more than one reader of the same `FutureResult`, and a `Promise` on it;
- what a query does to a transaction (`mark_transaction_dirty`, `materialize_transactions`, `invalidate_transaction`) beyond who calls it, and the retry budget's deadline and reconnect, which are in [`Adapter.tla`](../adapter/README.md);
- `RangeError` in `run_query!`, and an error of `cast_before_release`, which is kept in `@cast_error`;
- an error of `handle_warnings`, and warnings as more than a call on the connection;
- the checkout as more than taking a connection nobody owns: the queue, the timeout, the reaper and `verify` on checkout are in [`Pool.tla`](../pool/README.md). The executor's checkout always finds a connection here;
- the pinned connection as more than its lock: `unpin_connection!`, a pin without `lock_thread`, and a server thread of a system test as the reader;
- the owner check of #60621, which is open: the uses of a connection are marked for it, and it is not a switch yet;
- the session's read-write lock as more than readers and one writer that waits for them: `Concurrent::ReadWriteLock` lets a writer in before readers that arrive later;
- fibers as the isolation level, and the proxy pool of the Ractor handler, which has its own executor;
- `Relation#load_async` above `select_all(async: true)`: `Relation#reset`, `exec_queries` and the query cache.
