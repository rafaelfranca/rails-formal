# `active_record/adapter`

Queries, `verify!` and `reconnect!` of `ActiveRecord::ConnectionAdapters::AbstractAdapter`, with the `TransactionManager`, as of rails/rails `0ee00c2d630e`. "Current main" below means that commit.

This model has no concurrency. One thread runs one call at a time, and what TLC explores is which round trip to the server fails.

## Findings

All eight findings of this model are fixed, and nothing is open in it. It also replays #59567, which a user reported.

| Finding | Configuration | Fix | Ruby test | Fails on |
|---|---|---|---|---|
| A query of `configure_connection` reconnects inside `reconnect!`, without end | `before_59567` | [#59567](https://github.com/rails/rails/pull/59567) | `nested_reconnect_test.rb` | `a2aca560779` |
| A restore whose `BEGIN` is dropped leaves a transaction the server does not have | `before_60298` | [#60298](https://github.com/rails/rails/pull/60298) | `restore_begin_test.rb` | `5257831119c` |
| A reconnect that is retried forgets the open transactions | `before_60301` | [#60301](https://github.com/rails/rails/pull/60301) | `configure_retry_test.rb` | `0da8c48938a` |
| A reconnect inside a nested transaction raises an instrumentation error | `before_60312` | [#60312](https://github.com/rails/rails/pull/60312) | `restart_restore_test.rb` | `4d8ce311c9f` |
| A query is sent again after `retry_deadline` | `before_60315` | [#60315](https://github.com/rails/rails/pull/60315) | `retry_deadline_test.rb` | `d05a6d4f15d` |
| A `SAVEPOINT` dropped during a restore leaves the block outside any transaction | `before_60319` | [#60319](https://github.com/rails/rails/pull/60319) | `savepoint_restore_test.rb` | `b2cc96163e5` |
| A restore sends a savepoint's `SAVEPOINT` twice | `before_60330` | [#60330](https://github.com/rails/rails/pull/60330) | `restore_twice_test.rb` | `da433622f540` |
| A savepoint of the application is lost | `before_60349`, `before_60349_raises` | [#60349](https://github.com/rails/rails/pull/60349) | `user_savepoint_test.rb` | `99ed86382e65` |
| `verify!` in a dirty transaction drops the transactions | `before_60351` | [#60351](https://github.com/rails/rails/pull/60351) | `dirty_verify_test.rb` | `ccf0964f6cda` |

Each test asserts the fixed behaviour. All nine pass on `0ee00c2d630e`, and each fails on the parent of its fix, the commit in the last column. They were run on SQLite only, with a stand-in for `cases/helper`, not through `bin/test`.

What the tests cover, and how they fail on the parent:

- `nested_reconnect_test.rb` fails with `SystemStackError`, `restart_restore_test.rb` with `InstrumentationNotStartedError`, and `restore_twice_test.rb` with `InstrumentationAlreadyStartedError`.
- `retry_deadline_test.rb` goes through `with_raw_connection` and through a `QueryIntent`.
- `savepoint_restore_test.rb` has explicit `begin_transaction` and `materialize_transactions` calls, and the application's blocks.
- `user_savepoint_test.rb` has a nested block, and a query that loses the connection.
- `dirty_verify_test.rb` has `verify!`, `reconnect!(restore_transactions: true)`, and `verify!` in a nested block.

## The model

One step of the model is one round trip (a query, a ping, a connect) with the Ruby around it. The server may drop up to six round trips of one call, `connection_retries` is 1, and the application nests two transactions, unless the configuration says otherwise.

The call stack is explicit, and nothing in the model says which method sends which query. The application's query, the one `configure_connection` sends and the `BEGIN` of a transaction are the same frame and go the same way: `ensure_connection_ready`, the retry budget and, when the query fails, `verify!` and `reconnect!`. Two findings follow from that alone: that a query of `configure_connection` reconnects inside the `reconnect!` that is configuring (#59567), and that the `BEGIN` of a restore is a query that can be dropped too.

Time is ticks: a failed round trip and a backoff take none or one, and a round trip that succeeds takes none.

### The code

The diagrams of this page are of the Ruby, with its names. A participant is a thread or what it talks to, a note says which locks the thread holds from there on, and the step that breaks a property is in red, with the name of the property.

**The thread and the lock.** One thread uses the connection, and every method below takes `@lock`, a monitor the thread re-enters (a `NullLock` unless the pool pinned the connection with `lock_thread`). The arrows are calls, and those that come back to a query are what `BoundedDepth` counts.

```mermaid
flowchart LR
  A["application thread<br/>transaction do, a query, verify!"]
  Q["a query<br/>execute_intent,<br/>with_raw_connection"]
  M["materialize_transactions,<br/>materialize!"]
  E["ensure_connection_ready,<br/>verify!"]
  R["reconnect!,<br/>attempt_configure_connection"]
  C["configure_connection"]
  T["reset_transaction,<br/>restore_transactions, restore!"]
  S[("database server")]
  lock[["@lock<br/>guards @raw_connection, @verified,<br/>@needs_reconnect, @transaction_manager"]]
  A -- "takes, and re-enters<br/>in every method" --> lock
  A --> Q
  A -- "verify!" --> E
  Q -- "first" --> M
  Q -- "second" --> E
  E -- "reconnect!(restore_transactions: true)" --> R
  R -- "first: reconnect" --> S
  R -- "second" --> C
  R -- "third" --> T
  M -- "BEGIN, SAVEPOINT" --> Q
  C -- "its queries" --> Q
  T -- "BEGIN, SAVEPOINT" --> Q
  Q -- "perform_query" --> S
```

**A query in a transaction block,** on current main, on a connection that is verified. No round trip fails.

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread<br/>transaction do, execute_intent
  participant M as TransactionManager<br/>and its transactions
  participant S as database server
  Note over A: within_new_transaction: holds @lock
  A->>M: begin_transaction: RealTransaction.new,<br/>@has_unmaterialized_transactions = true
  A->>M: execute_intent: materialize_transactions
  M->>S: RealTransaction#35;materialize!:<br/>begin_db_transaction, BEGIN
  M->>M: @materialized = true,<br/>@has_unmaterialized_transactions = false
  A->>A: ensure_connection_ready: reconnect_can_restore_state?,<br/>skip_verification? is true
  A->>A: intent.retry_budget ||= build_retry_budget
  A->>S: perform_query
  S-->>A: the result
  A->>M: deliver_result: dirty_current_transaction
  A->>M: the block ends: commit_transaction
  M->>S: commit_db_transaction, COMMIT
  Note over A: holds no lock
```

**A query that loses the connection,** on current main: a query with `allow_retry`, the first of a transaction that has its `BEGIN`. Every replay below is this flow with one round trip more that fails, or with a transaction in another state.

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread<br/>transaction do, execute_intent
  participant M as TransactionManager<br/>and its transactions
  participant S as database server
  Note over A: within_new_transaction: holds @lock
  A--xS: perform_query: the connection is lost
  A->>A: deliver_failure: downgrade_connection_after_error,<br/>@verified = false, @needs_reconnect = true
  A->>A: pump_retries: attempt_retry, budget.consume,<br/>run_query!
  A->>A: ensure_connection_ready: verify!,<br/>reconnect!(restore_transactions: true)
  A->>S: attempt_configure_connection: reconnect
  A->>A: reset_transaction(restore: true): a new<br/>@transaction_manager, configure_connection
  A->>M: @transaction_manager = old_state,<br/>restore_transactions
  M->>S: restore!: materialize!, BEGIN
  A->>A: intent.retry_budget.expired? is false
  A->>S: perform_query, in the restored transaction
  S-->>A: the result
  A->>M: deliver_result: dirty_current_transaction
```

**A transaction.** `TxKept`, `Materializes`, `TxAgreement` and `NoAutocommit` are about where each transaction of `@stack` is.

```mermaid
stateDiagram-v2
  direction LR
  [*] --> lazy: begin_transaction,<br/>@has_unmaterialized_transactions = true
  [*] --> materialized: begin_transaction(_lazy: false),<br/>materialize!
  lazy --> materialized: materialize_transactions,<br/>BEGIN or SAVEPOINT
  materialized --> dirty: a query,<br/>dirty_current_transaction
  materialized --> restoring: restore!,<br/>@materialized = false
  restoring --> materialized: materialize!,<br/>@restoring = false
  restoring --> restoring: the BEGIN is dropped,<br/>reconnect! retries
  lazy --> [*]: commit_transaction,<br/>rollback_transaction
  materialized --> [*]
  dirty --> [*]
```

A reconnect restores the transactions only while none is `dirty`: that is `restorable?`. A `lazy` transaction is restored as it is, and gets its `BEGIN` with the next query. A `RestartParentTransaction` has no state of its own: `materialized?` is its parent's.

**The connection.** `RaiseLeavesClean` and `AttemptsBounded` are about it.

```mermaid
stateDiagram-v2
  direction LR
  [*] --> disconnected
  disconnected --> verified: reconnect!,<br/>@verified = true
  verified --> unverified: a checkout,<br/>clean!
  unverified --> verified: verify!, or a query<br/>that succeeds
  verified --> needs_reconnect: a query fails,<br/>downgrade_connection_after_error
  unverified --> needs_reconnect: a query fails
  needs_reconnect --> verified: verify!,<br/>reconnect!
  needs_reconnect --> disconnected: reconnect! gives up,<br/>disconnect!
```

In `unverified`, `verify!` calls `active?`, and `reconnect!(restore_transactions: true)` when the server is gone. `disconnect!` also installs an empty `TransactionManager`.

### Switches

Each fix is a constant of the model. Its default is the code as it is, and a `before_*` configuration sets it to the code before the fix.

| Fix | Constant | The code as it is | The code before |
|---|---|---|---|
| #59567 | `Fix59567` | `TRUE` | `FALSE` |
| #60298 | `RestoreResumes` | `TRUE` | `FALSE` |
| #60301 | `KeepTxOnRetry` | `TRUE` | `FALSE` |
| #60312 | `RestartSkipsRestore` | `TRUE` | `FALSE` |
| #60315 | `RecheckDeadline` | `TRUE` | `FALSE` |
| #60319 | `SavepointKeepsClean` | `TRUE` | `FALSE` |
| #60330 | `RestoreGuard` | `"kept"` | `"none"` |
| #60349 | `UserSavepoint` | `"dirties"` | `"clean"` |
| #60351 | `DirtyVerify` | `"raises"` | `"drops"` |

Three more constants, and three more values of `UserSavepoint`, are other fixes for the bugs of #60330 and #60349, checked as designs on the code before them.

`UserSavepoint` and `DirtyVerify` also add calls of the application that only some configurations have. `"none"` leaves out a savepoint the application makes itself, and `verify!` in a dirty transaction. The replays of the fixes before #60351 keep `DirtyVerify = "none"`, and each still fails as before.

### Actions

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

### Variables

| Model variable | Ruby |
|---|---|
| `ad` | `@raw_connection` (nil, live, or an object whose server is gone), `@verified`, `@needs_reconnect`, `@last_activity` within `verify_timeout`, `@configuring_connection` |
| `tms`, `cur` | every `TransactionManager` made so far, and which one is `@transaction_manager` |
| `srvTx`, `appTx` | the transactions and savepoints the server has open, and the `transaction do` blocks the application is in |
| `srvSp`, `appSp` | the savepoint of the application: where the server has it, and where the application believes it holds one |

### Properties

| Property | Meaning |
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

## Configurations

### Current main

| Configuration | Meaning | Result |
|---|---|---|
| `main` | current main: the first four properties, `NoInternalError`, `TxKept`, `Materializes`, `TxAgreement` and `NoAutocommit` | holds, 31,295 states |
| `returns` | the same under `FairSpec` with three nested transactions and `_lazy: false`, `Returns` only | holds |
| `retries_two` | `connection_retries: 2`, up to nine dropped round trips | holds, 70,432 states |
| `deadline` | `retry_deadline` of one tick, where a failed round trip and a backoff may each take one, and up to twelve dropped round trips: the properties of `main`, and `DeadlineRespected` with the deadline itself as the limit | holds, 268,311 states |
| `three_levels` | three nested transactions, the properties of `main` | holds, 98,529 states |
| `eager` | `three_levels` where the application also begins transactions with `_lazy: false`, and the server rejects a `SAVEPOINT` outside any transaction | holds, 118,843 states |
| `user_savepoint` | `eager` where the application also makes a savepoint of its own: the properties of `main`, and `SavepointKept` | holds, 188,604 states |

Every configuration of current main has `verify!` in a dirty transaction.

### Replays

| Configuration | The code before | Result |
|---|---|---|
| `before_59567` | #59567, `BoundedDepth` only | violated in 19 states |
| `before_60298` | #60298, `Materializes` only | violated in 47 states |
| `before_60301` | #60301, `TxKept` only | violated in 18 states |
| `before_60312` | #60312, `NoInternalError` only | violated in 43 states |
| `before_60315` | #60315, `deadline` with `DeadlineRespected` only | violated in 30 states |
| `before_60319` | #60319, `three_levels` with `TxKept` only | violated in 61 states |
| `before_60330` | #60330, `three_levels` with `NoInternalError` only | violated in 73 states |
| `before_60349` | #60349, `user_savepoint` with `SavepointKept` only | violated in 28 states |
| `before_60349_raises` | the same, `NoInternalError` only | violated in 35 states |
| `before_60351` | #60351, `eager` with `NoAutocommit` only | violated in 39 states |

### Designs that are not in rails/rails

| Configuration | Meaning | Result |
|---|---|---|
| `restore_guard_cleared` | a variant of #60330: the guard set to false afterwards, on `three_levels` | `NoInternalError` violated in 38 states |
| `clears_unmat` | another fix for `before_60330`: the flag worked out again when a transaction is popped | `NoInternalError` violated in 79 states |
| `skips_restoring` | another: `materialize_transactions` skips a transaction being restored | `TxAgreement` violated in 83 states |
| `bare_savepoint` | another: `begin_savepoint_transaction` does not materialize, with `_lazy: false` | `NoInternalError` violated in 17 states |
| `savepoint_resent` | another fix for `before_60349`: a restore sends the application's `SAVEPOINT` again | `SavepointKept` violated in 28 states |
| `savepoint_resent_no_restart` | the same, and a transaction with a savepoint is not restarted | holds, 346,968 states |
| `savepoint_no_restore` | another: a transaction with a savepoint is neither restored nor restarted, and stays clean | holds, 212,542 states |

## Replays

### A query of `configure_connection` reconnects inside `reconnect!`

`before_59567`: the server accepts every connect and drops the first query on the new connection, as a pooler can. That query is sent by `configure_connection`, inside `reconnect!`. On `a2aca560779` the PostgreSQL adapter sends one with `allow_retry`: `configure_connection` ends with `schema_search_path`, which sends `SHOW search_path` through `query_value` when the server did not report `search_path` at the login, and `query_rows` there has `allow_retry: true`. The `SET` commands before it have `allow_retry: false`, and so has the one `SET` of the MySQL adapters. The SQLite adapter sends no query: it sets its pragmas on the raw connection. A query without `allow_retry` that is dropped there raises to the `reconnect!` that is configuring, which retries within its own budget, so it takes the query with `allow_retry` to nest. It found `reconnect_can_restore_state?` true, so it called `verify!` and `reconnect!` itself, with a retry budget of its own, and the query of that `configure_connection` did the same. No budget ran out, and the call ended in `SystemStackError`.

**Fix.** [#59567](https://github.com/rails/rails/pull/59567) makes `reconnect_can_restore_state?` false while `attempt_configure_connection` runs.

`before_59567`, the `BEGIN` of the first query on an adapter that has no connection yet, and the same calls since #59567:

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread<br/>execute_intent, reconnect!
  participant S as database server
  Note over A: holds @lock
  A->>A: materialize_transactions: the BEGIN calls<br/>ensure_connection_ready, connect!, verify!
  A->>S: reconnect!(restore_transactions: true):<br/>build_retry_budget, reconnect
  S-->>A: connected
  A--xS: configure_connection: SHOW search_path,<br/>a query with allow_retry, dropped
  alt before #35;59567
    A->>A: attempt_retry, ensure_connection_ready:<br/>reconnect_can_restore_state? is true
    rect rgb(255, 225, 225)
      A->>S: verify!, reconnect!: build_retry_budget<br/>again, reconnect
      A--xS: configure_connection: its query is dropped,<br/>and it reconnects in turn
      Note over A,S: ✗ BoundedDepth: no budget runs out, SystemStackError
    end
  else since #35;59567
    A->>A: @configuring_connection is true:<br/>reconnect_can_restore_state? is false, the query raises
    A->>S: the rescue of reconnect!: budget.consume,<br/>backoff, retry, reconnect
    A--xS: configure_connection: dropped again
    A->>A: budget.consume is false: disconnect!,<br/>raise ConnectionFailed
  end
```

### A restore whose `BEGIN` is dropped leaves a transaction the server does not have

`before_60298`:

1. A transaction is materialized and clean. A query with `allow_retry` fails, and `verify!` calls `reconnect!(restore_transactions: true)`.
2. `Transaction#restore!` sets `@materialized = false` and calls `materialize!`, which sends `BEGIN`. The server drops it.
3. Inside `attempt_configure_connection` the `BEGIN` may not reconnect, so it raises, and `reconnect!` retries.
4. `restore!` now finds a transaction that is not materialized and does nothing. `@has_unmaterialized_transactions` is false, so `materialize_transactions` does nothing either.
5. `reconnect!` returns, and the query is sent again, outside any transaction.

Every write of the block was committed at once, and a rollback at the end of the block sent nothing. It was a regression of #59567: before it, the dropped `BEGIN` reconnected by itself and was sent again.

**Fix.** [#60298](https://github.com/rails/rails/pull/60298) has `restore!` remember, in `@restoring`, that the transaction still needs its `BEGIN`, so the restore of the retry sends it again.

`before_60298` from step 1, and the same calls since #60298:

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread<br/>transaction do, execute_intent
  participant M as TransactionManager<br/>and its transactions
  participant S as database server
  Note over A: within_new_transaction: holds @lock
  A--xS: perform_query with allow_retry:<br/>the connection is lost
  A->>S: ensure_connection_ready: verify!,<br/>reconnect!(restore_transactions: true), reconnect
  A->>M: reset_transaction: restore_transactions
  M--xS: restore!: @materialized = false,<br/>materialize!, the BEGIN is dropped
  A->>S: the BEGIN may not reconnect and raises:<br/>reconnect! retries, reconnect
  A->>M: reset_transaction: restore_transactions
  alt before #35;60298
    M->>M: restore!: materialized? is false,<br/>nothing to do
    rect rgb(255, 225, 225)
      A->>S: reconnect! returns: perform_query again,<br/>outside any transaction
      Note over A,S: ✗ Materializes: no BEGIN, and<br/>@has_unmaterialized_transactions is false
    end
  else since #35;60298
    M->>S: restore!: @restoring is true,<br/>materialize!, BEGIN
    M->>M: @restoring = false
    A->>S: reconnect! returns: perform_query again,<br/>in the transaction
  end
```

### A reconnect that is retried forgets the open transactions

`before_60301`:

1. The application is in a transaction that is still clean. `verify!` finds the connection dead and calls `reconnect!(restore_transactions: true)`.
2. `reset_transaction(restore: true)` sets the `TransactionManager` aside, installs an empty one and yields to `configure_connection`, which raises a connection error.
3. `reset_transaction` had no `ensure`, so the empty manager stayed. The `rescue` of `reconnect!` retried, and this time `reset_transaction` set the empty manager aside and restored that.
4. `reconnect!` returned. `transaction_open?` was false inside the application's `transaction do` block.

What the application wrote next was committed at once, and the block ended without a word, whether it committed or rolled back.

A `configure_connection` that raised by itself did this before #59567 too. Since #59567 a dropped query of `configure_connection` did too: before, that query reconnected by itself and never reached the retry of `reconnect!`.

**Fix.** [#60301](https://github.com/rails/rails/pull/60301) has `reset_transaction` put the transactions it set aside back when its block raises, so the retry sets them aside again and restores them.

`before_60301`, and the same calls since #60301:

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread<br/>transaction do, verify!
  participant S as database server
  Note over A: within_new_transaction: holds @lock
  A->>S: verify!: active? is false,<br/>reconnect!(restore_transactions: true), reconnect
  A->>A: reset_transaction(restore: true): old_state = @transaction_manager,<br/>@transaction_manager = TransactionManager.new
  A--xS: yield: configure_connection,<br/>its query is dropped
  alt before #35;60301
    A->>A: reset_transaction has no rescue:<br/>the empty @transaction_manager stays
    A->>S: the rescue of reconnect!: retry, reconnect
    A->>A: reset_transaction: old_state is the empty one,<br/>restore_transactions restores nothing
    rect rgb(255, 225, 225)
      A-->>A: verify! returns
      Note over A,S: ✗ TxKept: transaction_open? is false<br/>inside the transaction do block
    end
  else since #35;60301
    A->>A: rescue Exception:<br/>@transaction_manager = old_state, raise
    A->>S: the rescue of reconnect!: retry, reconnect
    A->>A: reset_transaction: old_state has the transaction,<br/>configure_connection, restore_transactions
    A-->>A: verify! returns, the transaction is open
  end
```

### A reconnect inside a nested transaction raises an instrumentation error

`before_60312`: a nested transaction on a clean, joinable parent is a `RestartParentTransaction`, which has no `BEGIN` of its own and delegates `materialized?` to its parent. `restore!` asked `materialized?`, got the parent's answer, and called `incomplete!` on an instrumenter that never started: `InstrumentationNotStartedError`, "Called finish on a transaction that hasn't started". `attempt_configure_connection` then disconnected.

A query with `allow_retry` that lost the connection as the first query of a `transaction(requires_new: true)` block raised that error where it would have reconnected and run. It was there since 7.1.0.

**Fix.** [#60312](https://github.com/rails/rails/pull/60312) makes `restore!` of a `RestartParentTransaction` do nothing, since its parent restores the `BEGIN`.

`before_60312`, a `verify!` in the nested block, and the same calls since #60312:

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread<br/>transaction do, verify!
  participant M as TransactionManager<br/>and its transactions
  participant S as database server
  Note over A: within_new_transaction: holds @lock
  A->>M: transaction(requires_new: true): begin_transaction,<br/>RestartParentTransaction.new
  A->>S: verify!: active? is false,<br/>reconnect!(restore_transactions: true), reconnect
  A->>M: reset_transaction: restore_transactions,<br/>@stack.each(&:restore!)
  M->>S: RealTransaction#35;restore!: materialize!, BEGIN
  alt before #35;60312
    M->>M: RestartParentTransaction: restore!,<br/>materialized? is the parent's, true
    rect rgb(255, 225, 225)
      M->>M: incomplete!: @instrumenter.finish(:incomplete)
      Note over A,M: ✗ NoInternalError: InstrumentationNotStartedError
    end
    A->>A: attempt_configure_connection: disconnect!, raise
  else since #35;60312
    M->>M: RestartParentTransaction#35;restore! does nothing
    A-->>A: verify! returns, with both transactions
  end
```

### A query is sent again after `retry_deadline`

`before_60315`: the deadline was checked when a query failed, against the budget of that query. The reconnect that follows has a budget and a deadline of its own, and nobody looked at the query's deadline again before the query was sent the second time. A query that failed within the deadline, and a connect that failed once and backed off, added up to more than the deadline, and the query was sent after it.

The guide says a query is not retried once `retry_deadline` has passed since it was first tried. Before the fix the overrun was bounded: with a limit of three ticks, `DeadlineRespected` held.

**Fix.** [#60315](https://github.com/rails/rails/pull/60315) checks the query's budget again after the reconnect, in `with_raw_connection` and in `execute_intent`, and raises the error that led to the retry without sending the query.

`before_60315`, with a `retry_deadline` of one tick, and the same calls since #60315. The query is in no transaction:

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread<br/>execute_intent, pump_retries
  participant S as database server
  Note over A: execute_intent: holds @lock
  A->>A: intent.retry_budget ||= build_retry_budget:<br/>the deadline is now + retry_deadline
  A--xS: perform_query: the connection is lost
  Note over A: holds no lock
  A->>A: pump_retries: attempt_retry, budget.consume:<br/>the deadline has not passed
  Note over A: execute_intent: holds @lock
  A->>A: ensure_connection_ready: verify!, reconnect!<br/>with a budget and a deadline of its own
  A--xS: reconnect fails, one tick
  A->>A: the rescue of reconnect!: backoff, one tick, retry
  A->>S: reconnect
  alt before #35;60315
    rect rgb(255, 225, 225)
      A->>S: perform_query again, two ticks after the first
      Note over A,S: ✗ DeadlineRespected: sent after retry_deadline
    end
  else since #35;60315
    A->>A: intent.retry_budget.expired? is true:<br/>intent.abandon_retry
    A-->>A: raises the error that led to the retry,<br/>the query is not sent
  end
```

In the model every retry follows a connection error and a reconnect, so its one frame for a query covers both paths: each checks the deadline after the reconnect, with nothing between that and the send. Retries without a reconnect, for deadlocks and lock timeouts, are not modelled, and the fix leaves them alone. `deadline` also checks the properties of `main` on the path that gives up a retry, which only a timed configuration reaches.

### A `SAVEPOINT` dropped during a restore leaves the block outside any transaction

`before_60319`, a hazard the model found in the design of #60298, #60301 and #60312:

1. The application is in three nested transactions, and the innermost block rolls back. That leaves a savepoint that is materialized and clean: committing the block would have dirtied it.
2. The connection is lost, and `reconnect!(restore_transactions: true)` restores.
3. `create_savepoint` sent the `SAVEPOINT` of the restore with the defaults of `query_command`, so it marked the current transaction, the savepoint's own, dirty. The server drops it.
4. The retry of `reconnect!` finds a dirty transaction, restores nothing, and returns with no transaction open.

What the application wrote next was committed at once, and a rollback of the blocks did not undo it.

**Before #60319,** `before_60319` from step 2, with a `verify!` that finds the connection lost:

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread<br/>transaction do, verify!
  participant M as TransactionManager<br/>and its transactions
  participant S as database server
  Note over A: within_new_transaction: holds @lock
  A->>S: verify!: active? is false,<br/>reconnect!(restore_transactions: true), reconnect
  A->>M: reset_transaction: restore_transactions
  M->>S: RealTransaction#35;restore!: materialize!, BEGIN
  M--xS: SavepointTransaction#35;restore!: materialize!, create_savepoint,<br/>query_command("SAVEPOINT active_record_1"), dropped
  M->>M: deliver_failure: dirty_current_transaction,<br/>the savepoint is dirty
  A->>S: the rescue of reconnect!: retry, reconnect
  A->>A: reset_transaction(restore: true): restorable? is false,<br/>@transaction_manager = TransactionManager.new
  rect rgb(255, 225, 225)
    A-->>A: verify! returns
    Note over A,S: ✗ TxKept: no transaction is open,<br/>inside two transaction do blocks
  end
```

**Fix.** [#60319](https://github.com/rails/rails/pull/60319) has `create_savepoint` call `materialize_transactions` and then send `SAVEPOINT` with `materialize_transactions: false`, so it no longer dirties the transaction. With three nested transactions a call nests seven frames deep, since the `SAVEPOINT` of a restore materializes first.

**Since #60319,** the same drop. The method is `begin_savepoint_transaction` since #60349:

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread<br/>transaction do, verify!
  participant M as TransactionManager<br/>and its transactions
  participant S as database server
  Note over A: within_new_transaction: holds @lock
  A->>S: verify!: active? is false,<br/>reconnect!(restore_transactions: true), reconnect
  A->>M: reset_transaction: restore_transactions
  M->>S: RealTransaction#35;restore!: materialize!, BEGIN
  M--xS: SavepointTransaction#35;restore!: begin_savepoint_transaction,<br/>SAVEPOINT with materialize_transactions: false, dropped
  M->>M: mark_transaction_dirty does nothing:<br/>the savepoint is clean, and @restoring
  A->>S: the rescue of reconnect!: retry, reconnect
  A->>M: reset_transaction: restorable? is true,<br/>restore_transactions
  M->>S: restore! of each: BEGIN,<br/>SAVEPOINT active_record_1
  A-->>A: verify! returns, with both transactions
```

**Where the model was wrong.** It had checked a simpler change as a design, `SAVEPOINT` with `materialize_transactions: false` and nothing else, and it held. That change is unsafe: a direct `create_savepoint`, or an eager savepoint on a lazy parent, then sends `SAVEPOINT` with no `BEGIN` before it, which PostgreSQL rejects. The model could not see that, as it had neither: every `SAVEPOINT` it sent followed its parent's `BEGIN`. It has the eager savepoint since, and `bare_savepoint` fails.

### A restore sends a savepoint's `SAVEPOINT` twice

`before_60330`:

1. The application is in a transaction and a savepoint, both materialized and clean. A block nested in them begins a transaction and rolls back before any query. That transaction was never materialized, and nothing clears `@has_unmaterialized_transactions` when it is popped.
2. `reconnect!(restore_transactions: true)`, from `verify!` or called by hand, restores. `restore!` of the savepoint clears `@materialized` and calls `materialize!`, whose `create_savepoint` calls `materialize_transactions` first.
3. `materialize_transactions` found the flag and materialized every transaction that was not materialized, which is the savepoint being restored: its `SAVEPOINT` was sent and its instrumenter started.
4. Back in `restore!`, `create_savepoint` sent `SAVEPOINT` again, and `Transaction#materialize!` started the instrumenter a second time: `InstrumentationAlreadyStartedError`. `attempt_configure_connection` disconnected, and `reconnect!` raised with no transaction open.

The call raised where it would have reconnected and restored. It was there before #60319 too, since `query_command` called `materialize_transactions` by default. The model showed it once it checked #60319 with three nested transactions and `NoInternalError`.

The flag does not have to be stale. A nested transaction that is open and has not sent its `SAVEPOINT` yet sets it too, and a restore under it raised the same way. A `verify!` before the first query of the block got there, as a checkout of a pinned connection calls it.

**Fix.** [#60330](https://github.com/rails/rails/pull/60330) has `restore_transactions` set `@materializing_transactions` around its loop, the guard `materialize_transactions` sets against re-entering, and put back in an `ensure` the value it found. The `create_savepoint` of a restore sends its `SAVEPOINT` and nothing else.

`before_60330`, with a `verify!` that finds the connection lost, and the same calls since #60330. The method is `begin_savepoint_transaction` since #60349:

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread<br/>transaction do, verify!
  participant M as TransactionManager<br/>and its transactions
  participant S as database server
  Note over A: within_new_transaction: holds @lock
  A->>M: begin_transaction, then rollback_transaction before any<br/>query: @has_unmaterialized_transactions stays true
  A->>S: verify!: active? is false,<br/>reconnect!(restore_transactions: true), reconnect
  A->>M: reset_transaction: restore_transactions
  M->>S: RealTransaction#35;restore!: materialize!, BEGIN
  M->>M: SavepointTransaction#35;restore!: @materialized = false,<br/>materialize!, create_savepoint, materialize_transactions
  alt before #35;60330
    M->>M: @has_unmaterialized_transactions is true:<br/>materialize! of the savepoint being restored
    M->>S: SAVEPOINT active_record_1,<br/>@instrumenter.start
    rect rgb(255, 225, 225)
      M->>S: back in create_savepoint:<br/>SAVEPOINT active_record_1 again
      M->>M: Transaction#35;materialize!: @instrumenter.start
      Note over A,S: ✗ NoInternalError: InstrumentationAlreadyStartedError,<br/>attempt_configure_connection disconnects
    end
  else since #35;60330
    M->>M: restore_transactions has set @materializing_transactions:<br/>materialize_transactions returns
    M->>S: SAVEPOINT active_record_1, once,<br/>@instrumenter.start
    A-->>A: verify! returns, with both transactions
  end
```

A restore needs no materializing: `restore!` runs over the stack from the outside in and sends the `BEGIN` or `SAVEPOINT` of each transaction that had one, and a transaction that had none stays for the next query. The model had checked this change as a design before it was written, and the fix is that design. It also held with `connection_retries: 2` and with `retry_deadline`, run once by hand with three nested transactions. #60330 adds three tests to `adapter_test.rb`.

**The designs it was chosen from.** Four other changes were checked on the code before #60330, with three nested transactions and every invariant. All four fail, and are kept for what they show:

| Design | Change | What it shows |
|---|---|---|
| `restore_guard_cleared` | the guard of #60330, but set to false afterwards | Why the guard has to put back the value it found. The first query of two nested transactions finds no connection. `materialize_transactions` sends `BEGIN`, which connects, and that `reconnect!` restores, though no transaction is materialized. The restore clears the guard that `materialize_transactions` had set, so the `create_savepoint` of the savepoint it materializes next materializes that savepoint itself: `SAVEPOINT` twice, and the same error |
| `clears_unmat` | `commit_transaction` and `rollback_transaction` work out `@has_unmaterialized_transactions` again after the pop | It closes the trace above, and leaves the one where the flag is not stale |
| `skips_restoring` | `materialize_transactions` skips a transaction that is `@restoring` | With a third transaction open and not materialized, the `create_savepoint` that restores the second one materializes the third, before the `SAVEPOINT` of the second is sent. `restore!` then finds the third materialized and restores it: its `SAVEPOINT` is sent twice, the first time out of order, and the server has one more savepoint than the adapter |
| `bare_savepoint` | `begin_savepoint_transaction` sends `SAVEPOINT` without `materialize_transactions`, and `create_savepoint` keeps it for direct calls, with `_lazy: false` | `begin_transaction(_lazy: false)` on a transaction that has no `BEGIN` yet sends `SAVEPOINT` outside any transaction. This is the design the model had passed before #60319 |

`restore_guard_cleared`, the first query of two nested transactions on an adapter that has no connection yet:

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread<br/>transaction do, execute_intent
  participant M as TransactionManager<br/>and its transactions
  participant S as database server
  Note over A: within_new_transaction: holds @lock
  A->>M: execute_intent: materialize_transactions,<br/>@materializing_transactions = true
  M->>A: RealTransaction#35;materialize!: the BEGIN finds no connection,<br/>connect!, reconnect!(restore_transactions: true)
  A->>M: reset_transaction: restore_transactions,<br/>no transaction is materialized
  M->>M: the design: @materializing_transactions = false
  M->>S: reconnect! returns: BEGIN
  M->>M: SavepointTransaction#35;materialize!: create_savepoint,<br/>materialize_transactions does not return
  M->>S: materialize! of that same savepoint:<br/>SAVEPOINT active_record_1, @instrumenter.start
  rect rgb(255, 225, 225)
    M->>S: back in create_savepoint:<br/>SAVEPOINT active_record_1 again
    M->>M: Transaction#35;materialize!: @instrumenter.start
    Note over A,S: ✗ NoInternalError: InstrumentationAlreadyStartedError
  end
```

The first three, and the guard of #60330, were written as patches and run on SQLite against `2a50fce994f`. The three fail in Ruby where the model says. With the guard the restore sent `SAVEPOINT active_record_1` once and kept both transactions, the six replay tests passed, and `transactions_test.rb`, `adapter_test.rb` and eleven more test files of Active Record gave the same counts as without it.

**Callers the model does not have,** read in rails/rails `6c42c93d13ca`:

- A direct `create_savepoint` is never inside a restore, so it materializes as before.
- `materialize_transactions` returns before taking the lock when the guard is set, as it does when it re-enters.
- The proxy adapter of the Ractor connection handler overrides `begin_savepoint_transaction` and does not call `create_savepoint`.
- The stale flag stays, and costs the next `materialize_transactions` one pass over the stack.

One case raises on current main, and with every design but `bare_savepoint`: `begin_transaction(_lazy: false)` that restarts a savepoint which is not materialized. Its `materialize!` is the savepoint's, whose `create_savepoint` materializes that same savepoint first. Nothing in rails/rails begins one, and the model leaves it out.

### A savepoint of the application is lost

`create_savepoint`, `rollback_to_savepoint` and `release_savepoint` are public, and an application can call them with a name of its own inside a transaction block. From #60319 to #60349 that `SAVEPOINT` left the transaction clean. Before #60319 it dirtied the transaction, as any query does. A clean transaction is restored by a reconnect, and restarted by a nested block. Neither knew about the application's savepoint.

`before_60349`, with no connection lost:

1. The application is in a transaction and calls `create_savepoint("first")`. The transaction stays clean.
2. A `transaction(requires_new: true)` block inside it finds a clean, joinable parent, so it is a `RestartParentTransaction` and sends no `SAVEPOINT`. It rolls back, which restarts the parent: `ROLLBACK` and `BEGIN`, or `ROLLBACK AND CHAIN`.
3. The server has no savepoint `first` any more, and `rollback_to_savepoint("first")` raises `StatementInvalid`.

`before_60349_raises` checks `NoInternalError` alone. Its shortest trace, 35 states, loses no connection: it is the trace above, and the `StatementInvalid` of step 3 is the error.

A lost connection reaches the same error. The restore sent `BEGIN` and nothing for the savepoint, so the next `rollback_to_savepoint("first")` raised the same way. The model has that trace only when the nested block is left out, with one transaction (`MaxTx = 1`), run once.

In both cases the transaction itself was kept, and nothing was committed outside it: the application got an error, not a silent loss. The window was narrow. Any query after the `SAVEPOINT` dirties the transaction, as any before it does, so the savepoint had to be the first statement of the transaction, and the nested block or the lost connection had to come right after it.

**Fix.** [#60349](https://github.com/rails/rails/pull/60349) has `create_savepoint` be `query_command` with its defaults again, so it dirties the transaction. `begin_savepoint_transaction` sends the `SAVEPOINT` of a transaction block itself, as `create_savepoint` did since #60319: `materialize_transactions`, then `materialize_transactions: false`.

`before_60349` and `before_60349_raises`, and the same calls since #60349:

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread<br/>transaction do
  participant M as TransactionManager<br/>and its transactions
  participant S as database server
  Note over A: within_new_transaction: holds @lock
  A->>S: create_savepoint("first"): SAVEPOINT first
  alt before #35;60349
    A->>A: it was sent with materialize_transactions: false:<br/>the transaction stays clean
    A->>M: transaction(requires_new: true): restartable? is true,<br/>RestartParentTransaction.new
    A->>M: the block rolls back: rollback_transaction,<br/>@parent.restart
    rect rgb(255, 225, 225)
      M->>S: restart_db_transaction: ROLLBACK AND CHAIN
      Note over A,S: ✗ SavepointKept: the server has no savepoint first
      A--xS: rollback_to_savepoint("first"): StatementInvalid
      Note over A,S: ✗ NoInternalError
    end
  else since #35;60349
    A->>A: query_command with its defaults:<br/>dirty_current_transaction
    A->>M: transaction(requires_new: true): restartable? is false,<br/>SavepointTransaction.new
    A->>M: the block rolls back: rollback_transaction,<br/>materialized? is false, nothing is sent
    A->>S: rollback_to_savepoint("first")
  end
```

A dirty transaction is never restarted, so the nested block of the trace above nests a savepoint. It is never restored either, so a query that loses the connection raises and the application leaves its blocks. That is what every write does to a transaction. The savepoints of transaction blocks keep the fix of #60319: `before_60319` still fails only without it.

With a connection lost, the trace of `before_60349_raises` with one transaction (`MaxTx = 1`, run once):

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread<br/>transaction do
  participant M as TransactionManager<br/>and its transactions
  participant S as database server
  Note over A: within_new_transaction: holds @lock
  A->>S: create_savepoint("first"): SAVEPOINT first
  S--xA: the server closes the connection
  A->>A: rollback_to_savepoint("first"):<br/>ensure_connection_ready
  alt before #35;60349
    A->>S: the transaction is clean: verify!, active? is false,<br/>reconnect!(restore_transactions: true), reconnect
    A->>M: reset_transaction: restore_transactions
    M->>S: restore!: BEGIN, and nothing for first
    rect rgb(255, 225, 225)
      A--xS: ROLLBACK TO SAVEPOINT first: StatementInvalid
      Note over A,S: ✗ NoInternalError: the server has no savepoint first
    end
  else since #35;60349
    A->>A: the transaction is dirty: reconnect_can_restore_state?<br/>is false, skip_verification? is true
    A--xS: ROLLBACK TO SAVEPOINT first: ConnectionFailed
    A->>M: the application leaves its blocks:<br/>rollback_transaction
  end
```

The model had checked this change as a design before it was written, and the fix is that design, in the same two methods. #60349 adds a test to `adapter_test.rb` and one to `transactions_test.rb`.

Run on SQLite, with `create_savepoint("first")` in a transaction:

| | `99ed86382e65`, before #60349 | `1bd07d80f327` |
|---|---|---|
| a nested block rolls back, then `rollback_to_savepoint` | `StatementInvalid` | works |
| a query with `allow_retry` loses the connection | is retried in a restored transaction, then `rollback_to_savepoint` raises `StatementInvalid` | raises `ConnectionFailed`, nothing committed |

**The designs it was chosen from.** Three other fixes were checked, each a value of `UserSavepoint` on the code before #60349, with three nested transactions, `_lazy: false` and every invariant. None is in rails/rails:

| Design | Configuration | Change | Result | What the application sees after a reconnect |
|---|---|---|---|---|
| `"resent"` | `savepoint_resent` | `restore!` sends the application's `SAVEPOINT` again after the `BEGIN` or `SAVEPOINT` it followed | `SavepointKept` fails | the transaction and the savepoint are restored |
| `"resent_no_restart"` | `savepoint_resent_no_restart` | the same, and a transaction with a savepoint is not `restartable?` | holds | the same |
| `"no_restore"` | `savepoint_no_restore` | a transaction with a savepoint is neither `restorable?` nor `restartable?`, and stays clean | holds | as with #60349 |

- `"resent"` fails with the trace above, which has no reconnect in it: it keeps a restore from losing the savepoint, and not a restart.
- `"resent_no_restart"` holds, and is the only design where the call that lost the connection returns. It buys little: a transaction is restored only while it is clean, so the restore it adds covers a connection lost between the `SAVEPOINT` and the next query. For that the adapter has to remember the application's savepoints by name, in order with those of the transaction blocks, and forget them on a release, where the model has one.
- `"no_restore"` is #60349 with a flag of its own, which `release_savepoint` could clear. It needs `restartable?` too, which is easy to miss: the first version of it in the model had `restorable?` only and failed with the trace above.

**Callers the model does not have,** read in rails/rails `1bd07d80f327`:

- Nothing in `activerecord/lib` calls `create_savepoint` now: `SavepointTransaction#materialize!` calls `begin_savepoint_transaction`.
- The proxy adapter of the Ractor connection handler overrides `begin_savepoint_transaction` and does not send `SAVEPOINT` itself.
- SQLite overrides `exec_rollback_to_savepoint` to do nothing outside a transaction.
- An adapter outside rails/rails that overrides `create_savepoint` with `query_command` and its defaults, as the SQL Server adapter does, had the bug #60319 fixed until now, and gets that fix: the clean `SAVEPOINT` moved to `begin_savepoint_transaction`, which that adapter does not override.

The model has one savepoint of the application at a time, used in the block that made it. `ROLLBACK TO SAVEPOINT` keeps it, and the end of the block gives it up.

### `verify!` in a dirty transaction dropped the transactions

`before_60351`: `verify!` called in a dirty transaction, by the application or by a checkout of a pinned connection, and `reconnect!(restore_transactions: true)` called by hand, reconnected without the transactions and returned (`NoAutocommit` and `TxKept` fail). What the application wrote next was committed at once.

That was so for every dirty transaction, with or without a savepoint of the application, and the model had left it out as by design. A query does not get there: in a dirty transaction `reconnect_can_restore_state?` is false, the query is not retried, and it raises.

**Fix.** [#60351](https://github.com/rails/rails/pull/60351) has `reconnect!(restore_transactions: true)`, and so `verify!`, raise `ConnectionFailed` when the transactions are not `restorable?`. It leaves the connection and the transactions as it found them, with `@verified` false, and the block's rollback deals with them, as after a failed query.

`before_60351`, and the same calls since #60351:

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread<br/>transaction do, verify!
  participant M as TransactionManager<br/>and its transactions
  participant S as database server
  Note over A: within_new_transaction: holds @lock
  A->>S: begin_db_transaction, BEGIN,<br/>and perform_query
  A->>M: deliver_result: dirty_current_transaction
  S--xA: the server closes the connection
  A->>A: verify!: active? is false,<br/>reconnect!(restore_transactions: true)
  alt before #35;60351
    A->>S: reconnect
    A->>A: reset_transaction(restore: true): restorable? is false,<br/>@transaction_manager = TransactionManager.new
    A-->>A: verify! returns, with no transaction
    rect rgb(255, 225, 225)
      A->>S: the next query of the block
      Note over A,S: ✗ NoAutocommit: it is committed at once
    end
  else since #35;60351
    A->>A: transaction_manager.restorable? is false:<br/>@verified = false, raise ConnectionFailed
    A->>M: the block's rollback: rollback_transaction
    M--xS: rollback_db_transaction: the connection is gone,<br/>which counts as a rollback
  end
```

`#verify`, which a checkout of a pinned connection calls, returns there without calling `verify!`: in the model that is a step that changes nothing. Plain `reconnect!` and `reset!` drop the transactions as before. The model had checked this change as a design, and the fix is that design, with the raise in `reconnect!`, which `verify!` calls.

Run on SQLite, on a dead connection:

- Before the fix, on `1bd07d80f327`, after an `INSERT` or after `create_savepoint("first")`: `verify!` returned with no transaction open, and the next write was committed. On `ccf0964f6cda`, the parent of the fix, the next `INSERT` was committed.
- On `0ee00c2d630e`, after an `INSERT` in a transaction block: `verify!` raises `ConnectionFailed`, and the block's rollback leaves no row.

The rails/rails project also checked the `COMMIT` on PostgreSQL and MySQL. A connection error the application rescues and that reaches the block's `COMMIT` sends it to a new connection, where it does nothing, and no row is left; before #60351 one row was committed.

## Not modelled

- other threads on the connection's lock and the pool;
- `@unconfigured_connection`;
- `raw_connection` handed out (`@raw_connection_dirty`);
- `reset!`;
- `COMMIT` and `ROLLBACK` as queries that can fail;
- the savepoint a `ROLLBACK TO SAVEPOINT` leaves on the server, and the restart of the parent when a nested transaction rolls back;
- the errors a query can be retried for without reconnecting: deadlocks, lock timeouts;
- exceptions that are not `StandardError`, such as a timeout (see [`active_record/interrupt`](../interrupt/README.md));
- the statement cache;
- more than one savepoint of the application, or one used from a nested block;
- an eager transaction that restarts a lazy savepoint;
- what the concrete adapters do differently: `reconnect` on PostgreSQL resets the connection in place.
