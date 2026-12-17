# `active_record/adapter`

Queries, `verify!` and `reconnect!` of `ActiveRecord::ConnectionAdapters::AbstractAdapter`, with the `TransactionManager`, as of rails/rails `0f7a4a12049b`. "Current main" below means that commit.

This model has no concurrency. One thread runs one call at a time, and what TLC explores is which round trip to the server fails. Interrupts, a second thread and the server's side of a connection are in [`active_record/interrupt`](../interrupt/README.md).

## Findings

Twelve findings of this model are fixed, and seven are open on current main: each needs a subscriber of the transaction notifications that runs a statement or raises, or a restart on an adapter without `ROLLBACK AND CHAIN`. See [Open findings](#open-findings). It also replays #59567, which a user reported, three fixes for findings of the interrupt model, where they show without an interrupt, and [#60608](https://github.com/rails/rails/pull/60608) with [#60625](https://github.com/rails/rails/pull/60625), the fix of a bug a user reported and its follow-up, which were checked here while they were open.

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
| After a reconnect that failed in its restore, the `BEGIN` of the transaction is sent twice | `before_60593` | [#60593](https://github.com/rails/rails/pull/60593) | `rescued_reconnect_test.rb` | `a027a82d39cf` |
| The `RELEASE SAVEPOINT` of a block that rescued a failed reconnect goes to a connection without the savepoint | `before_60597` | [#60597](https://github.com/rails/rails/pull/60597) | `savepoint_release_test.rb` | `1540b32b617f` |
| The `COMMIT` of a block that rescued a lost connection goes to a new connection | `before_60105` | [#60105](https://github.com/rails/rails/pull/60105) | `interrupted_transaction_test.rb` of the interrupt model | `5431776e9964` |
| A block that rescues a failed reconnect goes on outside any transaction | `before_60562` | [#60562](https://github.com/rails/rails/pull/60562) | the same | `2a215b2ee499` |
| A block that rescues around a connection that was thrown away goes on outside any transaction | `before_60564` | [#60564](https://github.com/rails/rails/pull/60564) | the same | `b838d9f53831` |
| A block that rescues a deadlock goes on outside any transaction ([#60607](https://github.com/rails/rails/issues/60607), a user's report) | `before_60608` | [#60608](https://github.com/rails/rails/pull/60608) | none here: the tests of the pull request | `6a7aafa7f346`, the first parent of its merge, where they were not run |
| After a deadlock, a statement of a notification subscriber, or the one that began the transaction, is committed by itself | `before_60625_restart`, `before_60625_start` | [#60625](https://github.com/rails/rails/pull/60625) | none here: the tests of the pull request | `699253efeb4f` |
| A subscriber that rescues a deadlock in the start notification of a restore: the statement that reconnected is committed by itself | `before_60658_autocommits` | [#60658](https://github.com/rails/rails/pull/60658) | `subscriber_restore_test.rb` | `17cfd147d6d` |
| A subscriber that writes in the start notification of a restore, whose `SAVEPOINT` is then dropped: the reconnect returns without the transactions | `before_60658_drops` | [#60658](https://github.com/rails/rails/pull/60658) | `subscriber_restore_test.rb` | `17cfd147d6d` |
| Without lazy transactions, a subscriber that rescues a deadlock in the start notification: the block runs outside any transaction | `subscriber_eager_autocommits` | open | `subscriber_eager_test.rb` | `0f7a4a12049b` |
| A subscriber that rescues a deadlock in the `:restart` notification: the block ends in `InstrumentationNotStartedError` and the connection is thrown away | `subscriber_restart_unstarted` | open | `restart_reconnect_test.rb` | `0f7a4a12049b` |
| Without `ROLLBACK AND CHAIN`, a restart that loses the connection ends in `InstrumentationNotStartedError` | `restart_unstarted` | open | `restart_reconnect_test.rb` | `0f7a4a12049b` |
| A write from a restart notification is erased by a later restart, or by the same restart of a savepoint ([#60655](https://github.com/rails/rails/pull/60655)) | `subscriber_restart_write`, `pr_60655_savepoint` | open | `restart_subscriber_test.rb` | `0f7a4a12049b` |
| The record gets `after_rollback` even when the row commits (#60655) | `subscriber_restart_record` | open | `restart_subscriber_test.rb` | `0f7a4a12049b` |
| A raising `:restart` subscriber leaves the parent without an event, or a record of the nested block `persisted?` without its row and its `after_rollback` (#60655) | `restart_unpaired`, `restart_records_skipped` | open | `restart_raises_test.rb`, `restart_records_test.rb` | `0f7a4a12049b` |
| After a restore subscriber loses the connection, a commit sends RELEASE without its SAVEPOINT | `subscriber_release` | open, [#60673](https://github.com/rails/rails/pull/60673) | `subscriber_release_test.rb` | `0f7a4a12049b` |

Each test asserts the fixed behaviour. The first eleven and `subscriber_restore_test.rb` pass on `0f7a4a12049b`, and each fails on the parent of its fix, the commit in the last column; `rescued_reconnect_test.rb` was run three times on `bc6dccadaa84` and on its parent, and `savepoint_release_test.rb` three times on `a42d5fc731f7` and on its parent. The tests of the three replays from the interrupt model need PostgreSQL and are described in its README. All were run with a stand-in for `cases/helper`, not through `bin/test`, and those of this directory on SQLite, with `savepoint_release_test.rb` also on PostgreSQL.

What the tests cover, and how they fail on the parent:

- `nested_reconnect_test.rb` fails with `SystemStackError`, `restart_restore_test.rb` with `InstrumentationNotStartedError`, and `restore_twice_test.rb` with `InstrumentationAlreadyStartedError`.
- `retry_deadline_test.rb` goes through `with_raw_connection` and through a `QueryIntent`.
- `savepoint_restore_test.rb` has explicit `begin_transaction` and `materialize_transactions` calls, and the application's blocks.
- `user_savepoint_test.rb` has a nested block, and a query that loses the connection.
- `dirty_verify_test.rb` has `verify!`, `reconnect!(restore_transactions: true)`, and `verify!` in a nested block.
- `rescued_reconnect_test.rb` and `savepoint_release_test.rb` start from a query with `allow_retry` that loses the connection, with the faults that follow injected into `perform_query`, `begin_db_transaction` and `reconnect`.
- `rescued_reconnect_test.rb` errors with `StatementInvalid`, "cannot start a transaction within a transaction": SQLite rejects the second `BEGIN`. Before #60562, on `2a215b2ee499`, it fails earlier, with no transaction open after the reconnect.
- `savepoint_release_test.rb` has a savepoint and a transaction by itself. It fails with `StatementInvalid`, "no such savepoint: active_record_1" and "cannot commit - no transaction is active". It also asserts what is sent on the last connection, a `COMMIT` after a `BEGIN` and a `RELEASE SAVEPOINT` after its `SAVEPOINT`: PostgreSQL and MySQL take a `COMMIT` with no `BEGIN` with a warning, and on PostgreSQL the case of a transaction fails on that alone.

## The model

Between the merge of #60625 and this pin, [#60621](https://github.com/rails/rails/pull/60621) changed the connection lock. `ConcurrentUseCheck` checks the owner on these paths but permits reentry on this thread, including the statements of subscribers. The changes to type annotations and client command lookup do not affect the model. #60658 changes what happens on return from a restore.

One step of the model is one round trip (a query, a ping, a connect) with the Ruby around it. The server may drop up to six round trips of one call, `connection_retries` is 1, and the application nests two transactions, unless the configuration says otherwise.

The call stack is explicit, and nothing in the model says which method sends which query. The application's query, the one `configure_connection` sends and the `BEGIN` of a transaction are the same frame and go the same way: `ensure_connection_ready`, the retry budget and, when the query fails, `verify!` and `reconnect!`. Two findings follow from that alone: that a query of `configure_connection` reconnects inside the `reconnect!` that is configuring (#59567), and that the `BEGIN` of a restore is a query that can be dropped too.

Time is ticks: a failed round trip and a backoff take none or one, and a round trip that succeeds takes none.

Two parts of the model are in some configurations only, because each makes the others' state space a different one. With `CommitQueries` the end of a block that commits is `commit_transaction` with its `COMMIT` or `RELEASE SAVEPOINT` as a query that can fail, and what `within_new_transaction` does when it raises. With `Rescues` the application may rescue a connection error inside the transaction blocks it is in and go on there; without it an exception ends every block.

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
  disconnected --> thrown_away: throw_away!,<br/>@thrown_away = true
  thrown_away --> [*]: reconnect! raises
```

In `unverified`, `verify!` calls `active?`, and `reconnect!(restore_transactions: true)` when the server is gone. `disconnect!` also installs an empty `TransactionManager`; when `reconnect!(restore_transactions: true)` gives up, `keep_transactions_on_failure` puts back the one it found and sets `@needs_reconnect` (#60562). `throw_away!`, after a commit or rollback that left the transaction incomplete, marks a connection the pool had, and it never connects again (#60564).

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
| #60105 | `CommitGuard` | `TRUE` | `FALSE` |
| #60562 | `KeepTxOnFailure` | `TRUE` | `FALSE` |
| #60564 | `RefusesThrownAway` | `TRUE` | `FALSE` |
| #60593 | `RestoresFirst` | `TRUE` | `FALSE` |
| #60597 | `VerifiesBeforeCommit` | `TRUE` | `FALSE` |
| #60608 | `AbortsTransaction`, `AbortedNotRestorable` | `TRUE` | `FALSE` |
| #60625 | `FinishesAfterChain`, `RaisesAfterBegins` | `TRUE` | `FALSE` |
| #60658 | `RaisesBeforeSend`, `RetryChecksRestorable`, `RaisesWithoutConnection` | `TRUE` | `FALSE` |

#60105, #60562, #60564, #60593 and #60597 need `Rescues`, and #60105 and #60597 `CommitQueries` too: without them the switch changes nothing, so the replays of the earlier fixes have them off, with the five switches off as well (the code they replay), and each still fails as before. #60608 and #60625 need `Deadlocks`, and #60625 `Subscribers`: the same goes for them, and the replays before them keep their switches on.

These constants are for a deadlock, and for what a subscriber of the transaction notifications does. `Deadlocks` and `Subscribers` choose the environment, and are off in every configuration above the `deadlock*` ones. The earlier replays keep the three switches of #60658 off.

| Constant | Meaning |
|---|---|
| `Deadlocks` | a query of the application, or a `COMMIT`, may raise `Deadlocked`: the server has rolled the whole transaction back, as MySQL does (`savepoint_errors_invalidate_transactions?` is true), and the connection is fine. A block then ends in `rollback_transaction` with its queries, or in `commit_transaction`, and the application may rescue any exception inside the blocks it is in. The server takes a `SAVEPOINT` outside any transaction and does nothing, as MySQL does |
| `AbortsTransaction` | #60608: `invalidate_transaction` calls `TransactionManager#abort!`, `materialize_transactions`, `commit_transaction` and `within_new_transaction` raise `TransactionAborted` while `aborted?`, and the rollback of a `RestartParentTransaction` does not restart a parent that is invalidated |
| `AbortedNotRestorable` | #60608: `restorable?` is false while `aborted?`. It was not at `464fefac0d6`, the first version of the pull request |
| `Subscribers` | the events that have a subscriber, a set. A subscriber runs nothing, or one statement of the application, `query_command` with its defaults, which may deadlock, and rescues whatever it raises. `"start"` is `start_transaction.active_record` from `materialize!` and from a restart, `"restore"` the same event from `restore!`, and `"restart"` is `transaction.active_record` with the outcome `:restart` |
| `RestartSupport` | `supports_restart_db_transaction?`: the restart of a real transaction is `ROLLBACK AND CHAIN`. `FALSE`: `ROLLBACK`, then `materialize!` with its `BEGIN` |
| `FinishesAfterChain` | #60625: `RealTransaction#restart` finishes the `:restart` event after `ROLLBACK AND CHAIN`, not before |
| `RaisesAfterBegins` | #60625: `materialize_transactions` calls `raise_if_aborted` again after its `BEGIN`s |
| `RaisesBeforeSend` | #60658: `raise_if_aborted` once more after `ensure_connection_ready`, and after the `verify` of `commit_transaction` |
| `RetryChecksRestorable` | #60658: the rescue of `reconnect!` does not retry when the transactions it restores are not `restorable?` any more |
| `RaisesWithoutConnection` | #60658: raise `ConnectionNotEstablished` in `ensure_connection_ready` when the raw connection is nil and the transactions cannot be restored |
| `VerifyResult` | `"mark"` on main. `"keep"` leaves a subscriber's downgrade alone when `verify!` returns from a reconnect with `@needs_reconnect`. `"recent"` still sets `@last_activity` |
| `Closed` | after a connection error, `connected?` may already report a closed object. It is not nil: when the transactions cannot be restored, the adapter still tries the statement on that object |
| `RollbackRetries` | SQLite's `ROLLBACK`: retry, do not materialize. Keep the rollback paths of `Deadlocks`, but not MySQL's deadlocks or its acceptance of a savepoint outside a transaction |
| `Records` | a successful statement in either notification of a restart is a write with a fresh record and an `after_rollback` callback |
| `EagerOnStack` | `"none"` on main. `"guard"`: materialize the parents, push, then materialize under the guard unless already materialized. `"double"` leaves off the last test. |
| `RestartEvents` | `"none"` on main. For a real parent (`"real"`, #60655 at `6107535d87e`) or a savepoint too (`"ensure"`, with `3e5d61db762`), restart on the server, pop the child and only then finish and start. With `"ensure"` a finish subscriber may raise, and `finish_restart` starts the next event in an `ensure`; `"no_ensure"` leaves that out. Skip rolled-back children when invalidating a parent, and do not finish the child's instrumenter in `incomplete!` |
| `RestartBegin` | `"none"` on main. Without a chain, clear `@materialized` after ROLLBACK until BEGIN returns (`"pr"`); on failure, invalidate and finish incomplete (`"incomplete"`), and `"resume"` (`3e5d61db762`) also returns before the replacement BEGIN when the ROLLBACK left a restore pending |
| `RecordsEnsure` | `c845dd035ab`: `rollback_records` in an `ensure` after `finish_rollback`, so a raising `:restart` subscriber does not skip it |
| `RestoreRaises` | #60655: raise if aborted at the end of `restore_transactions`. After `TransactionAborted` keep the transaction manager without setting `@needs_reconnect`, not the raw connection: `disconnect!` already ran |

Three more constants, and three more values of `UserSavepoint`, are other fixes for the bugs of #60330 and #60349, checked as designs on the code before them.

`UserSavepoint` and `DirtyVerify` also add calls of the application that only some configurations have. `"none"` leaves out a savepoint the application makes itself, and `verify!` in a dirty transaction. The replays of the fixes before #60351 keep `DirtyVerify = "none"`, and each still fails as before.

### Actions

| Model action | Ruby |
|---|---|
| `QStart`, `QReady`, `QReady2` | `QueryIntent#execute!` and `#execute_intent`: `materialize_transactions`, then `#ensure_connection_ready` with `#reconnect_can_restore_state?` and `#skip_verification?`. `#with_raw_connection` does the same, but does not materialize again before a retry |
| `QSend` | `build_retry_budget`, `perform_query`, and the outcome: `deliver_result`, or `deliver_failure` with `#downgrade_connection_after_error`, `#attempt_retry` and `RetryBudget`, and `dirty_current_transaction`. On a retry whose budget has expired, `abandon_retry` instead |
| `MStart`, `MLoop`, `MDone`, `MRescue` | `TransactionManager#materialize_transactions` and `Transaction#materialize!`, whose `BEGIN` or `SAVEPOINT` is a query. `begin_savepoint_transaction` calls `materialize_transactions` before its `SAVEPOINT` |
| `VStart`, `VEnd` | `#verify!` (and `#connect!`): `active?`, then `reconnect!(restore_transactions: true)` |
| `RStart`, `RConnect` | `#reconnect!`: its retry budget, the `ConnectionNotEstablished` it raises for a connection that was thrown away, the `ConnectionFailed` it raises with `restore_transactions: true` when the transactions are not `restorable?`, `#keep_transactions_on_failure`, which remembers the `TransactionManager`, `#attempt_configure_connection`, `reconnect`, and the start of `#reset_transaction(restore:)` |
| `RConfigure` | `#configure_connection`: no query, or one |
| `RRestore`, `RLoop`, `RDone` | the end of `#reset_transaction`, `TransactionManager#restore_transactions` and `Transaction#restore!` |
| `RFinish`, `RRescue` | the end of `#reconnect!`, and its `rescue`: `backoff` and `retry`, or `disconnect!`, the rescue of `#keep_transactions_on_failure`, which puts the `TransactionManager` back and sets `@needs_reconnect`, and raise |
| `AppCommit`, `CVerify`, `CStart`, `CDone`, `CRescue` | with `CommitQueries`, `TransactionManager#commit_transaction`: the pop, `@committing_dirty`, and `COMMIT` or `RELEASE SAVEPOINT` as a query with `allow_retry: false`; then its `ensure`, and in `#within_new_transaction` the rescue of a commit that raised, with `#throw_away!`. `CVerify` is the `verify` of #60597 |
| `AppRollback`, `XStart`, `XPop`, `XRescue` | with `Deadlocks`, `TransactionManager#rollback_transaction` at the end of a block that raises: `Transaction#rollback` with `ROLLBACK`, `ROLLBACK TO SAVEPOINT` after `active?`, or the restart of the parent (`ROLLBACK AND CHAIN`, `ROLLBACK TO SAVEPOINT`) as queries with `allow_retry: false`, none of them for a transaction that is invalidated; the pop in its `ensure`; and `#throw_away!` when the rollback raised |
| `EOnStack`, `EDone`, `ERescue` | eager begin with the design: push, materialize, undo the push on failure |
| `XRecords` | `rollback_records`, after the pop and any deferred notifications: run the callbacks of the child |
| `XRestart`, `XRollbackRescued` | with a subscriber, or without `RestartSupport`: `RealTransaction#restart` and `SavepointTransaction#restart`, one step for each `@instrumenter.finish(:restart)`, `@instrumenter.start` and statement, in the order of the Ruby, and `rollback_db_transaction`, which rescues a connection error |
| `SubStart`, `SubDone` | a subscriber of `start_transaction.active_record` or `transaction.active_record`: nothing, or one statement of the application, and the rescue around it. `Materialized` calls it from `materialize!` and `restore!`, `XRestart` from a restart, and `ENotify` from `begin_transaction(_lazy: false)`, before the transaction is pushed |
| `AppBeginAborted` | `within_new_transaction` in a transaction that is aborted: `TransactionAborted` |
| `AppLeave` | the end of a block whose transaction the adapter does not have any more |
| `AppBeginEager`, `EStart`, `EPush` | `begin_transaction(_lazy: false)`, as the fixtures call it: `materialize!` at once. Only in the configurations that say so |
| `AppSavepoint`, `UStart`, `UDone` | `create_savepoint("first")` called by the application inside a transaction block, then `rollback_to_savepoint("first")` or `release_savepoint("first")` in that block. Only in the configurations that say so |
| `RSavepoint` | a variant not in rails/rails: `restore!` sends the application's `SAVEPOINT` again |
| `AppQuery`, `AppVerify`, `AppBegin`, `AppClose` | what the application calls: a query with or without `allow_retry`, `verify!` (or a checkout of a pinned connection, whose `#verify` calls it unless the transactions are not `restorable?`), `begin_transaction` (a real transaction, one that restarts its parent, or a savepoint), and `commit_transaction` or `rollback_transaction` at the end of a block, of which only the commit dirties the parent, with what the block did or with its `RELEASE SAVEPOINT` |
| `Rest` | between two calls: time passes, a checkout clears `@verified`, the server may close the connection, and an exception ends the application's transaction blocks, unless, with `Rescues`, the application rescues it inside them. With `CommitQueries` there is no checkout inside a transaction block |

### Variables

| Model variable | Ruby |
|---|---|
| `ad` | `@raw_connection` (nil, live, or an object whose server is gone), `@verified`, `@needs_reconnect`, `@last_activity` within `verify_timeout`, `@configuring_connection`, `@thrown_away` |
| `tms`, `cur` | every `TransactionManager` made so far, with `@committing_dirty`, and which one is `@transaction_manager`. A transaction has `@materialized`, `@dirty`, `@restoring`, `joinable?`, as `inval` whether its `TransactionState` is invalidated, and as `fin` whether a restart finished its instrumenter and has not started it again |
| `write` | `TrackWrite` can choose any successful restart subscriber's write. Its block is the parent, independently of which transaction was dirtied. Its level on the server follows RELEASE, is lost on disconnect or rollback to that level, and must still be present when the outermost block commits. A nested commit passes the obligation to its parent, a rollback drops it |
| `srvTx`, `appTx` | the transactions and savepoints the server has open, and the `transaction do` blocks the application is in |
| `srvSp`, `appSp` | the savepoint of the application: where the server has it, and where the application believes it holds one |

### Properties

| Property | Meaning |
|---|---|
| `BoundedDepth`, `AttemptsBounded` | one call nests no deeper than six frames, seven with three nested transactions, and one more with subscribers, whose statement is a query inside a query, and connects no more often than `connection_retries` allows, however many round trips fail |
| `SentBound` | the application's query reaches the server once, or twice when it allowed a retry and no transaction was dirty |
| `RaiseLeavesClean` | after a call that raised, the adapter does not count a dead connection as verified |
| `Returns` | a temporal property: every call ends |
| `NoInternalError` | a call returns or raises a connection error, never an error of the adapter's own bookkeeping |
| `TxKept` | after a call that returned, the adapter still has the transactions the application is in |
| `Materializes` | each of them has its `BEGIN`, or gets it before the next query: from `materialize_transactions`, or from the reconnect that query has to make when a failed one left the transaction `@restoring` |
| `TxAgreement` | the server has as many transactions open as the adapter thinks |
| `DeadlineRespected` | no query is sent again later than a given number of ticks after it was first sent |
| `NoAutocommit` | no query the application sends from inside a transaction block reaches the server outside any transaction, where it is committed at once |
| `SavepointKept` | between two calls, the server has the savepoint the application holds |
| `CommitReachesTransaction` | the `COMMIT` of a transaction that sent queries goes to the connection that has it, never to a new one, where it commits nothing and returns |
| `ReleaseReachesSavepoint` | the `RELEASE SAVEPOINT` of a transaction goes to a connection that has its savepoint |
| `NoTransactionLeft` | once the outermost block has ended, the server has no transaction open |
| `AbortedIsRolledBack` | while the transactions are `aborted?`, where the next statement, nested transaction or commit raises `TransactionAborted`, the server has no transaction |
| `InstrumenterStarted` | no call raises `InstrumentationNotStartedError` |
| `RestartKeepsWrite` | a write that returned in a restart notification survives if its enclosing blocks commit |
| `RecordOnParent` | `rollback_records` of the restart child never runs that write's `after_rollback`. Enrollment follows `current_transaction`, not the block we expect to own the write |
| `RecordsRolledBack` | once a call ends, the records of a restart's rolled-back child, written in the nested block, have had `after_rollback`: none is left `persisted?` with its row gone |
| `RestartPaired` | after a `:restart` subscriber raised, the parent's instrumenter is started again |
| `MaterializesOrInvalid` | `Materializes`, or the real transaction is invalidated and the server has none: a replacement `BEGIN` that failed leaves it so on purpose |

## Configurations

### Current main

| Configuration | Meaning | Result |
|---|---|---|
| `main` | current main: the first four properties, `NoInternalError`, `TxKept`, `Materializes`, `TxAgreement` and `NoAutocommit` | holds, 31,475 states |
| `returns` | the same under `FairSpec` with three nested transactions and `_lazy: false`, `Returns` only | holds |
| `retries_two` | `connection_retries: 2`, up to nine dropped round trips | holds, 70,640 states |
| `deadline` | `retry_deadline` of one tick, where a failed round trip and a backoff may each take one, and up to twelve dropped round trips: the properties of `main`, and `DeadlineRespected` with the deadline itself as the limit | holds, 268,575 states |
| `eager` | three nested transactions, which the application also begins with `_lazy: false`, and the server rejects a `SAVEPOINT` outside any transaction: the properties of `main` | holds, 119,331 states |
| `user_savepoint` | `eager` where the application also makes a savepoint of its own: the properties of `main`, and `SavepointKept` | holds, 189,260 states |
| `rescues` | `main` with `CommitQueries` and `Rescues`: its properties, `CommitReachesTransaction` and `ReleaseReachesSavepoint` | holds, 38,223 states |
| `rescues_retries_two`, `rescues_deadline`, `rescues_user_savepoint` | the same on `retries_two`, `deadline` and `user_savepoint` | hold, 84,078, 275,759 and 208,871 states |
| `rescues_returns` | the same on `returns`, `Returns` only | holds |

Three are not kept, as a larger one has their constants and properties and only adds behaviour: `three_levels` (98,909 states) is `eager` without the `_lazy: false` begin, and `commit` (26,660) and `commit_user_savepoint` (132,576) are `rescues` and `rescues_user_savepoint` without the rescue inside a block.

Every configuration of current main has `verify!` in a dirty transaction. Those without `Rescues` and `CommitQueries` are what they were at `0ee00c2d630e`, with a few more states: a reconnect that failed now leaves `@needs_reconnect` set. #60593 and #60597 change only those with `Rescues`.

### A deadlock, and the notifications

Each is `rescues` with `Deadlocks`, on current main. Those with subscribers allow one frame more for the subscriber's statement.

| Configuration | Meaning | Result |
|---|---|---|
| `deadlock` | the properties of `rescues`, `NoTransactionLeft`, `AbortedIsRolledBack` and `InstrumenterStarted` | holds, 70,515 states |
| `deadlock_three_levels`, `deadlock_retries_two` | the same with three nested transactions, and with `connection_retries: 2` and up to nine dropped round trips | hold, 230,619 and 145,455 states |
| `deadlock_user_savepoint` | the same with three nested transactions, `_lazy: false` and a savepoint of the application | holds, 405,355 states |
| `subscribers` | `deadlock` with subscribers of `"start"` and `"restart"`, without `InstrumenterStarted` | holds, 77,841 states |
| `subscribers_three_levels` | the same with three nested transactions | holds, 276,134 states |
| `subscribers_no_restart` | `subscribers` without `ROLLBACK AND CHAIN`, with a subscriber of `"start"` only | holds, 79,864 states |

`deadlock_user_savepoint` does not check `SavepointKept`: the deadlock takes the application's savepoint with the transaction, and the application learns that from the error.

With `subscribers_restore` the start event of a restore has a subscriber too, and `Closed` is on. The same properties hold in 144,170 states.

Expected to fail, on current main:

| Configuration | Meaning | Result |
|---|---|---|
| `subscriber_restart_write`, `subscriber_restart_record` | a subscriber of `"restart"` with `Records`, no dropped round trips. `RestartKeepsWrite`, `RecordOnParent` respectively | violated in 73 and 48 states |
| `subscriber_release` | three levels, two drops, `Closed`, a subscriber of `"restore"`, `ReleaseReachesSavepoint` only | violated in 100 states |
| `subscriber_eager_autocommits` | open: `deadlock` with `_lazy: false` and a subscriber of `"start"`, `NoAutocommit` only | violated in 31 states |
| `subscriber_restart_unstarted` | open: `deadlock` with a subscriber of `"restart"`, `InstrumenterStarted` only | violated in 47 states |
| `restart_unstarted` | open: `deadlock` without `ROLLBACK AND CHAIN` and without subscribers, `InstrumenterStarted` only | violated in 48 states |
| `subscriber_restart_no_restart` | as #60625 leaves it: `deadlock` without `ROLLBACK AND CHAIN`, with a subscriber of `"restart"`, `NoAutocommit` only. No adapter of rails/rails has both that and a deadlock that rolls the whole transaction back | violated in 37 states |

### Checked once, not in `bin/check`

With three nested transactions, run with manyan on `0f7a4a12049b`:

| Configuration | Result |
|---|---|
| `retries_two` and `deadline` | hold, 215,222 and 801,693 states |
| `rescues_retries_two` and `rescues_deadline` | hold, 262,398 and 810,001 states |

### Replays

| Configuration | The code before | Result |
|---|---|---|
| `before_59567` | #59567, `BoundedDepth` only | violated in 19 states |
| `before_60298` | #60298, `Materializes` only | violated in 47 states |
| `before_60301` | #60301, `TxKept` only | violated in 18 states |
| `before_60312` | #60312, `NoInternalError` only | violated in 43 states |
| `before_60315` | #60315, `deadline` with `DeadlineRespected` only | violated in 30 states |
| `before_60319` | #60319, three nested transactions, `TxKept` only | violated in 61 states |
| `before_60330` | #60330, three nested transactions, `NoInternalError` only | violated in 73 states |
| `before_60349` | #60349, `user_savepoint` with `SavepointKept` only | violated in 28 states |
| `before_60349_raises` | the same, `NoInternalError` only | violated in 35 states |
| `before_60351` | #60351, `eager` with `NoAutocommit` only | violated in 39 states |
| `before_60105` | #60105, #60562 and #60564, `rescues` with `CommitReachesTransaction` only | violated in 41 states |
| `before_60562` | #60562 and #60564, `rescues` with `NoAutocommit` only | violated in 25 states |
| `before_60564` | #60564, `rescues` with `NoAutocommit` only | violated in 58 states |
| `before_60593` | #60593, `rescues` with `NoInternalError` only | violated in 69 states |
| `before_60597` | #60597, `rescues` with `ReleaseReachesSavepoint` only | violated in 68 states |
| `before_60608` | #60608 and #60625, `deadlock` with `NoAutocommit` only | violated in 31 states |
| `before_60625_restart` | #60625, `deadlock` with a subscriber of `"restart"` and the `:restart` event finished before `ROLLBACK AND CHAIN`, `NoAutocommit` only | violated in 37 states |
| `before_60625_start` | #60625, `deadlock` with a subscriber of `"start"` and `raise_if_aborted` only before the `BEGIN`s, `NoAutocommit` only | violated in 31 states |
| `before_60658_autocommits` | #60658: `deadlock` with one transaction, which keeps `before_60658_drops` out of it, and a subscriber of `"restore"`, `NoAutocommit` only | violated in 50 states |
| `before_60658_drops` | #60658: `rescues`, with no deadlock, and a subscriber of `"restore"`, `TxKept` only | violated in 68 states |
| `subscribers_restore_nil` | #60658 with just the nil guard removed: `subscribers_restore` without `Closed`, `NoInternalError` only | violated in 70 states |
| `deadlock_60608_restores` | the first version of #60608, `464fefac0d6`, where `restorable?` does not look at `aborted?`: `NoTransactionLeft` only | violated in 57 states |
| `deadlock_60608_restores_aborted` | the same, `AbortedIsRolledBack` only | violated in 49 states |

### Designs that are not in rails/rails

| Configuration | Meaning | Result |
|---|---|---|
| `restore_guard_cleared` | a variant of #60330: the guard set to false afterwards, with three nested transactions | `NoInternalError` violated in 38 states |
| `clears_unmat` | another fix for `before_60330`: the flag worked out again when a transaction is popped | `NoInternalError` violated in 79 states |
| `skips_restoring` | another: `materialize_transactions` skips a transaction being restored | `TxAgreement` violated in 83 states |
| `bare_savepoint` | another: `begin_savepoint_transaction` does not materialize, with `_lazy: false` | `NoInternalError` violated in 17 states |
| `rescues_skips_restoring` | another fix for `before_60593`: `materialize_transactions` skips a transaction being restored, on `rescues` | `NoInternalError` violated in 70 states |
| `savepoint_resent` | another fix for `before_60349`: a restore sends the application's `SAVEPOINT` again | `SavepointKept` violated in 28 states |
| `verify_restore` | `subscriber_release` with `VerifyResult = "keep"`, properties of `subscribers` | holds, 294,726 states |
| `verify_recent` | the same with `"recent"`, `ReleaseReachesSavepoint` only | violated in 100 states |
| `pr_60655` | [#60655](https://github.com/rails/rails/pull/60655) at `6107535d87e` without #60658: `TxKept` | violated in 63 states |
| `pr_60655_restore` | the same on #60658: `EagerOnStack = "guard"`, `RestartEvents = "real"`, `RestartBegin = "incomplete"`, `RestoreRaises` | holds, 181,954 states |
| `pr_60655_savepoint` | the same with a third level and no dropped round trips: `RestartKeepsWrite` | violated in 74 states |
| `eager_on_stack` | only the eager change, `subscribers_restore` with `Eager` | holds, 160,131 states |
| `restart_chain`, `restart_split` | #60655 as pushed, `c845dd035ab`: the eager change, `RestartEvents = "ensure"`, `RestartBegin = "resume"`, `RecordsEnsure`, without `RestoreRaises`, with and without a chain | hold, 183,711 and 197,724 states |
| `restart_no_subscribers` | `restart_split` with no subscriber | holds, 120,245 states |
| `restart_sqlite` | `restart_split` with `RollbackRetries` | holds, 178,600 states |
| `restart_chain_three_levels`, `restart_split_three_levels` | the same as `restart_chain` and `restart_split` with three levels and two drops, with `VerifyResult = "keep"` and, without a chain, `MaterializesOrInvalid` for `Materializes` | hold, 744,914 and 748,049 states |
| `eager_double_begin` | `restart_split` with `EagerOnStack = "double"`, `NoInternalError` only | violated in 28 states |
| `restart_failed_begin` | `restart_split` without invalidation on a failed BEGIN (`"pr"`), `NoAutocommit` only | violated in 54 states |
| `restart_double_begin` | `restart_sqlite` without the test of `restoring?` (`"incomplete"`), `TxAgreement` only | violated in 78 states |
| `restart_unpaired` | `restart_chain` without the `ensure` of `finish_restart`, `RestartPaired` only | violated in 36 states |
| `restart_records_skipped` | `restart_chain` without `RecordsEnsure`, as at `3e5d61db762`, `RecordsRolledBack` only | violated in 45 states |
| `restart_unmaterialized` | `restart_split_three_levels` with `Materializes` itself in place of `MaterializesOrInvalid`: a failed replacement `BEGIN` leaves the parent unmaterialized | violated in 43 states |

Unless noted, the restart checks use `subscribers_restore` with `Eager` and `Records`, and check its properties, `InstrumenterStarted`, `RestartKeepsWrite`, `RecordOnParent`, `RestartPaired` and `RecordsRolledBack`. An eager restart of a parent whose restore is still pending is left out. They allow nine frames for the eager begin and nested notifications. With `RollbackRetries` the two statements of a restart can **each** reconnect on entry and on retry, with two attempts per reconnect. `AttemptsBounded` holds with eight, not the usual six: the model reaches seven connects with six dropped round trips.

Two more designs for `before_60349` held and are not kept as configurations, as #60349 is neither: `savepoint_resent_no_restart`, `savepoint_resent` where a transaction with a savepoint is not restarted either, held in 346,968 states, and `savepoint_no_restore`, where such a transaction is neither restored nor restarted and stays clean, in 212,542. Their values of `UserSavepoint` stay in the model.

## Open findings

The tests of this directory assert the fixed behaviour. They use SQLite and the stand-in for `cases/helper`. To reproduce a MySQL deadlock on SQLite, the test makes `savepoint_errors_invalidate_transactions?` true, rolls back on the raw connection and raises `ActiveRecord::Deadlocked`, as in the tests of #60608.

### Without lazy transactions, a deadlock rescued in the start notification

`subscriber_eager_autocommits`, `NoAutocommit`. It is the second case of #60625 where the fix does not reach: `begin_transaction` calls `materialize!` itself when transactions are not lazy, as after `raw_connection`, which calls `disable_lazy_transactions!`, and with `_lazy: false`, as the fixtures do. That `materialize!` runs before `@stack.push`.

1. `begin_transaction` makes the transaction and calls `materialize!`: `BEGIN`, then the event.
2. The subscriber runs a statement that deadlocks, and rescues `Deadlocked`. `abort!` finds an empty `@stack` and invalidates nothing.
3. The transaction is pushed, materialized and not invalidated. Nothing raises `TransactionAborted`: every statement of the block is committed by itself, and the `COMMIT` at its end commits nothing.

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread<br/>transaction do, execute_intent
  participant M as TransactionManager<br/>and its transactions
  participant N as subscriber of<br/>start_transaction.active_record
  participant S as database server
  Note over A: after raw_connection, lazy transactions are disabled<br/>within_new_transaction: holds @lock
  A->>M: begin_transaction: RealTransaction.new
  M->>S: materialize!: BEGIN
  M->>N: @instrumenter.start
  N->>S: a statement
  S--xN: Deadlocked: the server rolled the transaction back
  N->>M: invalidate_transaction: abort!,<br/>@stack is empty, nothing is invalidated
  N->>N: rescues Deadlocked
  A->>M: @stack.push(transaction)
  A->>M: execute_intent: materialize_transactions,<br/>aborted? is false
  rect rgb(255, 225, 225)
    A->>S: perform_query
    Note over A,S: ✗ NoAutocommit: the server has no transaction,<br/>and commits the statement at once
  end
```

A nested transaction that is materialized this way is caught: its parent is on the stack, `abort!` invalidates it, and the first statement raises. See the eager begin below.

### A deadlock rescued in the `:restart` notification

`subscriber_restart_unstarted`, `InstrumenterStarted`. Nothing is committed that should not be.

1. A nested block that restarts its parent ends in an exception. `RestartParentTransaction#rollback` calls `@state.rollback!` and restarts the parent: `ROLLBACK AND CHAIN`, then the `:restart` event.
2. The subscriber runs a statement that deadlocks, and rescues `Deadlocked`. `abort!` invalidates the first dirty transaction, or the last: the `RestartParentTransaction`, whose state was rolled back and is invalidated again.
3. The block ends with a transaction that is not `completed?`. The `ensure` of `within_new_transaction` calls `throw_away!` and `incomplete!`, which finishes the instrumenter of the `RestartParentTransaction`, since `materialized?` is its parent's. That instrumenter never started.
4. The block raises `InstrumentationNotStartedError` in place of its own exception, and the pool has lost a connection.

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread<br/>transaction do, a nested block
  participant M as TransactionManager<br/>and its transactions
  participant N as subscriber of<br/>transaction.active_record
  participant S as database server
  Note over A: within_new_transaction, twice: holds @lock
  A->>M: the nested block raises: rollback_transaction,<br/>RestartParentTransaction#35;rollback, @state.rollback!
  M->>S: RealTransaction#35;restart: ROLLBACK AND CHAIN
  M->>N: @instrumenter.finish(:restart)
  N->>S: a statement
  S--xN: Deadlocked: the server rolled the transaction back
  N->>M: invalidate_transaction: abort!, the state<br/>of the RestartParentTransaction is invalidated again
  N->>N: rescues Deadlocked
  M->>M: @stack.pop
  A->>A: ensure: state.completed? is false, throw_away!
  rect rgb(255, 225, 225)
    A->>M: transaction.incomplete!: materialized? is the parent's,<br/>@instrumenter.finish(:incomplete)
    Note over A,M: ✗ InstrumenterStarted: InstrumentationNotStartedError,<br/>in place of the exception of the block
  end
```

### Without `ROLLBACK AND CHAIN`, a restart that loses the connection

`restart_unstarted`, `InstrumenterStarted`, with no subscriber, on an adapter where `supports_restart_db_transaction?` is false: SQLite, and PostgreSQL before 12. `RealTransaction#restart` there finishes the instrumenter, sends `ROLLBACK` and calls `materialize!`, which sends `BEGIN` and starts the instrumenter again. Between the two the transaction is `materialized?` with an instrumenter that is not started, and both statements are round trips that can fail.

- The `BEGIN` loses the connection and raises. The transaction stays as it is, and the next thing that finishes its instrumenter raises `InstrumentationNotStartedError`: the restore of a reconnect (`incomplete!`), the restart of the next nested block, or the rollback or commit of the transaction itself. This is the trace of the model, with the next nested block.
- Or the `ROLLBACK` loses the connection. Where it is sent with `allow_retry: false`, as on PostgreSQL, `rollback_db_transaction` rescues the error, and the `BEGIN` reconnects: the restore calls `incomplete!`. On SQLite the `ROLLBACK` is sent with `allow_retry: true` and `materialize_transactions: false`, so its own retry reconnects, with the same restore. This is the Ruby test, and the diagram.

`reconnect!` does not retry after that error: it disconnects, and the connection is thrown away at the end of the block.

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread<br/>transaction do, a nested block
  participant M as TransactionManager<br/>and its transactions
  participant S as database server
  Note over A: within_new_transaction, twice: holds @lock
  A->>M: the nested block raises: rollback_transaction,<br/>RestartParentTransaction#35;rollback
  M->>M: RealTransaction#35;restart:<br/>@instrumenter.finish(:restart)
  M--xS: rollback_db_transaction: ROLLBACK TRANSACTION,<br/>allow_retry: true, the connection is lost
  M->>A: pump_retries: ensure_connection_ready, verify!
  A->>S: reconnect!(restore_transactions: true): reconnect
  A->>M: restore_transactions: restore!,<br/>materialized? is still true
  rect rgb(255, 225, 225)
    M->>M: incomplete!: @instrumenter.finish(:incomplete)
    Note over A,M: ✗ InstrumenterStarted: InstrumentationNotStartedError,<br/>and the connection is thrown away
  end
```

### A write and its callbacks in a restart notification

`subscriber_restart_write` and `subscriber_restart_record`, reported in [#60655](https://github.com/rails/rails/pull/60655). On main `QSend` dirties `current_transaction`, `SubDone` returns and `XPop` pops the child, in separate steps. Nothing used to ask whether the row survived or which block ran its callbacks. The tests in `restart_subscriber_test.rb` separate the two: roll back **another** nested block before committing and look for the row, or commit at once and look for `after_commit` instead of `after_rollback`. On SQLite they emulate the chain with two statements. With a savepoint parent the very same rollback erases the write, without a second nested block.

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread
  participant M as TransactionManager
  participant N as restart subscriber
  participant S as database server
  Note over A,M: within_new_transaction holds @lock
  A->>M: roll back a child of a clean parent
  alt real parent
    M->>S: ROLLBACK AND CHAIN
    M->>N: finish(:restart)
    N->>S: INSERT, returns
    N->>M: dirty the child, enroll its record
    M->>M: pop, rollback_records runs after_rollback
    alt commit now
      M->>S: COMMIT, the row survives the wrong callback
    else roll back another nested block first
      M->>S: parent still restartable, ROLLBACK AND CHAIN
      M->>S: COMMIT, the row is gone
    end
  else savepoint parent, also on the pull request
    M->>N: finish(:restart)
    N->>S: INSERT, returns
    M->>S: ROLLBACK TO SAVEPOINT erases the row
    M->>M: pop, rollback_records
  end
```

### A restore subscriber loses the connection before a savepoint commits

`subscriber_release`, `ReleaseReachesSavepoint`. The only dirty transaction is a third, unmaterialized one. Its rollback makes the stack restorable again. The `verify` of #60597 returns on **either** of the marks that `verify!` sets on return from the restore. The commit pops the savepoint and only then reconnects. `subscriber_release_test.rb` gets `SQLite3::SQLException: no such savepoint: active_record_1` on `0f7a4a12049b`.

[#60673](https://github.com/rails/rails/pull/60673), at `dc8053ae599`, makes this change. The design in [`designs/verify.diff`](designs/verify.diff) returns from `verify!` if `@needs_reconnect` is set after `reconnect!`. A successful reconnect has already set both marks, before the restore. Leave the downgrade of a subscriber's error alone. No retry inside restore, and no change to `SavepointTransaction#commit`, where the pop has already happened.

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread
  participant C as AbstractAdapter
  participant M as TransactionManager
  participant N as start subscriber
  participant S as database server
  Note over A,M: within_new_transaction holds @lock
  A->>M: nonjoinable root and savepoint, materialize both<br/>then open a third block, still lazy
  A->>C: verify!, reconnect and restore
  M->>S: BEGIN, SAVEPOINT
  M->>N: start of restored savepoint
  N--xS: statement loses connection, subscriber rescues
  N->>C: needs reconnect, clear verified and last activity
  alt before
    C->>C: mark verified and recent anyway
    A->>M: roll back the only dirty block, commit savepoint
    M->>C: verify skips
    M->>M: pop savepoint
    C->>S: reconnect, BEGIN, RELEASE
    S--xA: no such savepoint
  else after
    C->>C: return if @needs_reconnect
    A->>M: roll back the only dirty block, commit savepoint
    M->>C: verify while still stacked
    C->>S: reconnect, BEGIN, SAVEPOINT
    M->>M: pop savepoint
    C->>S: RELEASE
  end
```

Without the change the three-level restart checks also fail `ReleaseReachesSavepoint`. With that property left out they hold in 531,772 states with a chain and 534,202 without. The verify change alone does not fix the unstarted instrumenter: even a subscriber of a restore can abort the child again when the restart itself reconnects.

### A raising restart subscriber

`restart_unpaired` and `restart_records_skipped`. On main a `:restart` subscriber that raises ends the block in `InstrumentationNotStartedError`. With the restart notifications after the pop, `finish_restart` must start the parent's next event in an `ensure`, or the parent is left with none (`RestartPaired`). And `rollback_transaction` must call `rollback_records` in an `ensure` after `finish_rollback`. At `3e5d61db762` it does not, and the block returns with a record saved in the nested block still `persisted?`, its row erased by the restart and no `after_rollback` (`RecordsRolledBack`). `restart_raises_test.rb` and `restart_records_test.rb` check both, with a real and a savepoint parent: they fail on `0f7a4a12049b` with `InstrumentationNotStartedError`, the second fails on `3e5d61db762`, and both pass on `c845dd035ab`. A subscriber that raises in the next `start` is not modelled.

### Eager begin and restart: the designs checked

**Eager begin.** #60655 puts the transaction on the stack before its start event. First materialize its parents, so that the new transaction's `SAVEPOINT` cannot materialize itself. Check `materialized?` again: a `RestartParentTransaction` delegates to its parent. Without the second test the eager begin of a lazy parent's child sends a second BEGIN (`eager_double_begin`).

```mermaid
sequenceDiagram
  participant A as application thread
  participant M as TransactionManager
  participant N as start subscriber
  Note over A,M: within_new_transaction holds @lock
  alt before
    M->>N: BEGIN, start
    N->>M: rescued deadlock, abort! finds no transaction
    M->>M: push
    A->>M: next statement autocommits
  else after
    M->>M: materialize parents, push, hold materialization guard
    M->>N: BEGIN unless already materialized, start
    N->>M: rescued deadlock, abort! invalidates the transaction
    M--xA: next statement raises TransactionAborted
  end
```

**Restart notifications.** A restart has two parts. Roll back on the server before the pop. Finish `:restart` and start the next event after the pop, before `rollback_records`. Do this for a savepoint too: `rollback_to_savepoint` returns nil, so the savepoint's `restart` must explicitly signal success. Both notifications can now dirty the parent, register a record or abort. `TransactionState#invalidate!` must skip children that have already rolled back. A `RestartParentTransaction` has no instrumenter of its own to finish in `incomplete!`.

```mermaid
sequenceDiagram
  participant M as TransactionManager
  participant N as restart subscriber
  participant S as database server
  Note over M,N: application thread holds @lock
  M->>M: child state.rollback!
  alt before
    M->>N: finish and start while the child is current
    N->>M: abort! invalidates the child again
    M->>M: pop, throw away, incomplete! raises
  else after
    M->>S: restart real transaction or ROLLBACK TO SAVEPOINT
    M->>M: pop the rolled-back child
    M->>N: finish(:restart), start
    N->>M: write dirties the parent, or abort! invalidates it
    M->>M: rollback_records of the child only
  end
```

**Without a chain.** Keep the old event open through both round trips. Clear `@materialized` only for the replacement BEGIN, so that a reconnect does not restore the transaction behind its back. If that BEGIN fails, invalidate the parent, finish its event as `:incomplete` and leave it unmaterialized: a rescued error must not leave the block free to write without a transaction, and nothing may send its BEGIN again. If ROLLBACK itself left a restore pending, do not try a replacement BEGIN at all. `restart_pending_test.rb` makes the ROLLBACK and both attempts to restore the parent's BEGIN fail. Without the guard on `restoring?`, SQLite gets two successful BEGINs and raises `cannot start a transaction within a transaction`.

```mermaid
sequenceDiagram
  participant M as TransactionManager
  participant T as RealTransaction
  participant S as database server
  Note over M,T: application thread holds @lock
  alt before
    T->>T: finish(:restart)
    T--xS: ROLLBACK loses the connection
    M->>T: restore! calls incomplete!, second finish raises
  else after
    T->>S: ROLLBACK with the event still open
    alt restore still pending
      T-->>M: return false, next query resumes restore once
    else replace the transaction
      T->>T: clear materialized
      T->>S: BEGIN
      alt failed
        T->>T: invalidate, finish incomplete, raise
        M->>M: no more statements or commit
      else succeeded
        T->>T: materialized again
        M->>M: pop, finish(:restart), start
      end
    end
  end
```

The two restart changes belong together: finishing after the pop needs a successful restart to report, including on the two-statement path. At `6107535d87e` #60655 covers eager begin and the real parent's pop. It invalidates after a failed BEGIN and finishes incomplete, but does not guard the pending restore or move the savepoint notifications. Its extra check at the end of `restore_transactions` does not replace #60658: it does nothing for a subscriber that **wrote** before the next SAVEPOINT failed.

The SQLite tests of this directory, 33 in 19 files, on each revision:

| Revision | Files with a failing test |
|---|---|
| `0f7a4a12049b`, main with #60658 | `restart_pending`, `restart_raises`, `restart_reconnect`, `restart_records`, `restart_subscriber`, `subscriber_eager`, `subscriber_release` |
| #60655 at `6107535d87e` | `restart_pending`, `restart_raises`, `restart_records`, `restart_subscriber`, `subscriber_release`, `subscriber_restore` |
| the same on `0f7a4a12049b` | `restart_pending`, `restart_raises`, `restart_records`, `restart_subscriber`, `subscriber_release` |
| #60655 at `c845dd035ab` | `subscriber_release`, `subscriber_restore` (the branch does not have #60658) |
| its library diff on `734da2e653b`, with `designs/verify.diff` | none |

On the last row Rails' `transactions_test.rb` (113), `adapter_test.rb` (108, 19 skipped) and `transaction_instrumentation_test.rb` (23) pass too, run with Rails' test helper on SQLite. On MariaDB with trilogy, an eager start (outer and nested) and a restart with a rescued deadlock all leave no row and raise `TransactionAborted` on the next statement. On SQLite with the eager and restart designs, Rails' `transactions_test.rb` (113 tests) and `adapter_test.rb` (108, 19 skipped) pass with Rails' test helper and the local gems, not through `bin/test`.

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
| `"resent_no_restart"` | not kept | the same, and a transaction with a savepoint is not `restartable?` | holds, 346,968 states | the same |
| `"no_restore"` | not kept | a transaction with a savepoint is neither `restorable?` nor `restartable?`, and stays clean | holds, 212,542 states | as with #60349 |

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

### #60105, #60562 and #60564: three fixes from the interrupt model

The interrupt model found these with an interrupt, and each has a trace with none. They are replayed here for what this model adds to them: retries, `retry_deadline`, restarts, three levels and a savepoint of the application. Their Ruby tests and the diagrams of #60562 are in [`active_record/interrupt`](../interrupt/README.md).

**#60105, change B.** `before_60105`: a query in a transaction loses the connection and dirties the transaction. The application rescues the error and the block returns. `commit_transaction` pops the transaction, so `restorable?` sees an empty stack, and `COMMIT` reconnects and succeeds on a connection that has no transaction: the block returns and nothing is committed. `restorable?` is now false while `commit_transaction` commits a transaction that is `dirty?` (`@committing_dirty`), and the `COMMIT` raises.

```mermaid
sequenceDiagram
    participant App as Application thread
    participant TM as TransactionManager
    participant Ad as Adapter
    participant DB1 as Server, old connection
    participant DB2 as Server, new connection
    Note over App,Ad: one thread, it holds the adapter's @lock in every call
    App->>Ad: execute(INSERT) in a transaction
    Ad-xDB1: the connection is lost, the transaction is dirty
    Ad-->>App: raise ConnectionFailed, which the block rescues, and returns
    App->>TM: commit_transaction
    TM->>TM: @stack.pop
    TM->>Ad: commit_db_transaction
    Ad->>Ad: restorable? of an empty stack is true: verify!, reconnect!
    rect rgb(255, 225, 225)
    Ad->>DB2: COMMIT
    Note over Ad,DB2: ✗ CommitReachesTransaction, before #60105: COMMIT succeeds, nothing is committed
    end
    Note over TM,Ad: since #60105 @committing_dirty makes restorable? false, and COMMIT raises
```

**#60562.** `before_60562`: the first query of a block finds no connection, and no connect succeeds. `disconnect!` replaces the `TransactionManager`, the application rescues the error inside the block, and its next query connects and runs with no `BEGIN`. `keep_transactions_on_failure` now puts the `TransactionManager` back and sets `@needs_reconnect`. In the model that is the end of `RRescue`; the mask around it is for interrupts, which this model does not have.

**#60564.** `before_60564`: an inner block wrote, and its `RELEASE SAVEPOINT` loses the connection. That `ConnectionFailed` invalidates the transaction, and `throw_away!` removes the connection from the pool and disconnects it, which drops every transaction. An application that rescues around the inner block goes on in the outer one: its next query reconnects the connection the pool no longer has, and runs outside any transaction. `throw_away!` now marks the adapter, and `reconnect!` raises `ConnectionNotEstablished` for one that is marked.

```mermaid
sequenceDiagram
    participant App as Application thread
    participant TM as TransactionManager
    participant Ad as Adapter
    participant Pool as ConnectionPool
    participant DB as Server
    Note over App,Ad: one thread, it holds the adapter's @lock in every call
    App->>Ad: execute(INSERT) in a transaction and a savepoint
    App->>TM: the inner block ends, commit_transaction
    TM-xDB: RELEASE SAVEPOINT, the connection is lost
    TM->>TM: rescue ConnectionFailed: invalidate!
    TM->>Ad: throw_away!
    Ad->>Pool: remove
    Ad->>Ad: @thrown_away = true (#60564), disconnect! drops every transaction
    TM-->>App: raise, which the outer block rescues
    App->>Ad: execute(INSERT)
    rect rgb(255, 225, 225)
    Note over Ad,DB: ✗ NoAutocommit, before #60564: reconnect!, and the INSERT is committed at once<br/>on a connection no pool has
    end
    Note over Ad,DB: since #60564 reconnect! raises ConnectionNotEstablished
```

The three configurations build on each other: `before_60564` has #60105 and #60562, `before_60562` has #60105, and `before_60105` has none of the three.

**What stays in the interrupt model.** The rest of what merged between `0ee00c2d630e` and `d02ce181e085` changes nothing this model can reach:

- #60105: `active?` and `skip_verification?` of `PostgreSQLAdapter` look at a query in progress, which only an interrupt leaves; change A cancels it before `ROLLBACK TO SAVEPOINT`; change D is in `ConnectionPool#reap`.
- #60545: `@begin_sent` is true only between a `BEGIN` and `@materialized = true`, or after them; a `BEGIN` that raised clears it. With no interrupt it says what `materialized?` says. A restore leaves it set on a transaction that is not materialized, and such a transaction is committed only after the reconnect that restores it.
- #60561: `query_in_progress?` is false without an interrupt.
- the masks of #60562 and #60564, `Thread.handle_interrupt`.

### After a reconnect that failed in its restore, the `BEGIN` of the transaction was sent twice

`before_60593`, found by this model once it had #60562:

1. The application is in a transaction that is materialized and clean. A query with `allow_retry` loses the connection, and `verify!` calls `reconnect!(restore_transactions: true)`.
2. The connect succeeds. `restore!` clears `@materialized`, sets `@restoring` and sends `BEGIN`, which the server drops. The retry of `reconnect!` cannot connect, and the retries are used up.
3. `disconnect!` drops the transactions and `keep_transactions_on_failure` puts them back, with `@needs_reconnect` set. The transaction is neither materialized nor restored.
4. The application rescues the error inside the block, opens a nested block and sends a query. The nested transaction sets `@has_unmaterialized_transactions`.
5. `materialize_transactions` finds the outer transaction not materialized and calls its `materialize!`. Its `BEGIN` finds no connection and connects, and that reconnect restores the transaction: `BEGIN` is sent, `@materialized` is true and the instrumenter is started.
6. Back in `materialize!`, `BEGIN` is sent a second time. SQLite rejects it. Where the server takes it, as PostgreSQL does with a warning, `Transaction#materialize!` starts the instrumenter again: `InstrumentationAlreadyStartedError`.

The nested block is not needed: a nested transaction that rolled back before its first query leaves `@has_unmaterialized_transactions` set, as in `before_60330`, and the next query of the block then does the same.

It came with #60562. Before it the failed reconnect dropped the transactions, and the block went on outside any transaction (`before_60562`).

**Fix.** [#60593](https://github.com/rails/rails/pull/60593) has `materialize_transactions` call `verify!` first, inside its `@lock`, when a transaction of the stack is `restoring?`. Such a transaction is left only by a reconnect that failed, so `@needs_reconnect` is set and `verify!` reconnects: the restore sends the `BEGIN` or `SAVEPOINT` of every transaction that had one, in order, and `materialize_transactions` then finds only those that never had one. When the reconnect fails again, the query raises that connection error.

`before_60593`, and the same calls since #60593:

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread<br/>transaction do, execute_intent
  participant M as TransactionManager<br/>and its transactions
  participant S as database server
  Note over A: within_new_transaction: holds @lock
  A--xS: perform_query with allow_retry:<br/>the connection is lost
  A->>S: verify!, reconnect!(restore_transactions: true), reconnect
  M--xS: restore!: @materialized = false, @restoring = true,<br/>materialize!, the BEGIN is dropped
  A--xS: the retry of reconnect! cannot connect, no retries left
  A->>A: disconnect!, keep_transactions_on_failure:<br/>the transactions are put back, @needs_reconnect = true
  A->>A: the connection error is raised, and the block rescues it
  A->>M: transaction(requires_new: true), restarts its parent:<br/>@has_unmaterialized_transactions = true
  A->>M: execute_intent: materialize_transactions
  alt before #35;60593
    M->>A: RealTransaction#35;materialize!, begin_db_transaction: no connection,<br/>restorable?: connect!, reconnect!(restore_transactions: true)
    M->>S: restore!: @restoring, materialize!, BEGIN,<br/>@materialized = true, @instrumenter.start
    rect rgb(255, 225, 225)
      M->>S: back in materialize!: BEGIN again,<br/>SQLite rejects it, PostgreSQL warns
      M->>M: @instrumenter.start
      Note over A,S: ✗ NoInternalError: InstrumentationAlreadyStartedError
    end
  else since #35;60593
    M->>A: @stack.any?(&:restoring?) is true: verify!,<br/>@needs_reconnect, reconnect!(restore_transactions: true)
    M->>S: restore!: @restoring, materialize!, BEGIN
    M->>M: every transaction is materialized?:<br/>nothing more to send
    A->>S: perform_query, in the restored transaction
  end
```

The model had checked this change as a design before it was written (`RestoresFirst`), and the fix is that design. A mutation of it that looks at the last transaction only fails `NoInternalError`. `SkipsRestoring`, the design #60330 was chosen over, does not do: `materialize_transactions` then skips the transaction, and sends the same `BEGIN` for a transaction that restarts it (`rescues_skips_restoring`). #60593 adds a test to `adapter_test.rb`. Between `d02ce181e085` and `bc6dccadaa84` nothing else changed in `connection_adapters` but `postgresql/quoting.rb`, for binary values inside arrays, which the model does not reach.

### The `RELEASE SAVEPOINT` of a block that rescued a failed reconnect went to a connection without the savepoint

`before_60597`, found by this model with `before_60593`, once it had #60562. It needs an application that rescues a connection error inside a transaction block and goes on, which is what #60562 is for: since it, the block keeps its transactions when a reconnect fails, "so its next query reconnects and restores them, or raises". Here it raised an error that is not a connection error.

1. The application is in a transaction and a savepoint, both materialized and clean. A query with `allow_retry` loses the connection, `verify!` calls `reconnect!(restore_transactions: true)`, and no connect succeeds.
2. `keep_transactions_on_failure` puts the transactions back, with no connection and `@needs_reconnect` set.
3. The inner block rescues the error and returns. `commit_transaction` popped the savepoint, which is clean, so `@committing_dirty` stayed false, and sent `RELEASE SAVEPOINT`.
4. That query found no connection and a stack it could restore, the one transaction left, so it connected, and the restore sent `BEGIN`.
5. `RELEASE SAVEPOINT` went to a connection that never got the `SAVEPOINT`: `StatementInvalid`. The `ROLLBACK TO SAVEPOINT` that `within_new_transaction` sends next failed the same way, and the connection was thrown away.

It lost no write: the block ended with an exception and was rolled back. A real transaction did the same with its `COMMIT`: the stack that is left is empty, so the new connection got no `BEGIN`, and then the `COMMIT`. PostgreSQL answers that with a warning; SQLite raises `StatementInvalid`, "cannot commit - no transaction is active". The transaction was clean, so it had sent nothing, and nothing was lost (`CommitReachesTransaction` holds). The model has the server take that `COMMIT`, and the Ruby test has this case too.

It is narrow. A savepoint whose parent is clean exists only when the parent is not joinable, as the transaction of a transactional test is: on a clean, joinable parent a nested block restarts the parent and sends no `SAVEPOINT`. In the model it came with #60562. In Ruby the test fails the same way on `2a215b2ee499`, before #60562: the block commits through the `TransactionManager` it began in, whichever one the adapter has, and `restorable?` is asked of the empty one the adapter has. The model leaves that path out.

**Fix.** [#60597](https://github.com/rails/rails/pull/60597), merged as `a42d5fc731f7` on main only, has `commit_transaction` call `verify` before it pops a transaction that is `materialized?`, does not restart its parent, and while no query is in progress. `verify` returns at once when the connection is verified, was used within `verify_timeout`, or the transactions are not `restorable?`, so it costs no round trip unless the connection is in doubt. When it is, the reconnect restores the whole stack, the transaction being committed included, and its `RELEASE SAVEPOINT` or `COMMIT` goes to a connection that has it. When the reconnect fails, the commit raises that connection error. 8-1-stable has no `verify`, only `verify!`, which would ping the server, MySQL included, on every commit: #60597 is not backported.

`before_60597`, and the same calls since #60597:

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread<br/>transaction do, execute_intent
  participant M as TransactionManager<br/>and its transactions
  participant S as database server
  Note over A: within_new_transaction: holds @lock
  A--xS: perform_query with allow_retry, in a clean<br/>transaction and savepoint: the connection is lost
  A--xS: verify!, reconnect!(restore_transactions: true):<br/>no connect succeeds
  A->>A: disconnect!, keep_transactions_on_failure:<br/>both transactions are put back, @needs_reconnect = true
  A->>A: the connection error is raised, and the inner block rescues it
  A->>M: the inner block ends: commit_transaction
  alt before #35;60597
    M->>M: @stack.pop, @committing_dirty = false
    M->>A: release_savepoint: no connection,<br/>restorable?: connect!, reconnect!(restore_transactions: true)
    M->>S: restore! of the transaction that is left: BEGIN
    rect rgb(255, 225, 225)
      M->>S: RELEASE SAVEPOINT active_record_1
      Note over A,S: ✗ ReleaseReachesSavepoint: no such savepoint,<br/>StatementInvalid, and the connection is thrown away
    end
  else since #35;60597
    M->>A: materialized?, not a RestartParentTransaction,<br/>no query_in_progress?: verify, @needs_reconnect
    A->>S: reconnect!(restore_transactions: true): reconnect
    M->>S: restore! of both: BEGIN, SAVEPOINT active_record_1
    M->>M: @stack.pop, @committing_dirty = false
    M->>S: RELEASE SAVEPOINT active_record_1
  end
```

The model had checked this change as a design before it was written (`VerifiesBeforeCommit`), and the fix is that design but for the words of its comment. A mutation of it that verifies for a real transaction only fails `ReleaseReachesSavepoint`. The `verify` is inside the `begin` whose `ensure` pops the transaction, so a reconnect that fails there leaves the stack as a failed commit does, and it is skipped for a `RestartParentTransaction`, which sends nothing and whose instrumenter never started. A review found both in the first version of the patch; the model had the first wrong the same way, and `CRescue` pops the transaction when the `verify` raised.

**Where this model was not enough.** The design as first written had no `query_in_progress?` test, and held here. `interrupted_transaction_test.rb` of the interrupt model then failed on it: after two interrupts the `COMMIT` reconnected while the abandoned query was in flight, the finding #60561 fixed. This model has no query in flight to check that with, and `Interrupt.tla`, at `8b2071180a6a`, does not have #60597.

`savepoint_release_test.rb` passes on `a42d5fc731f7` and fails on its first parent `1540b32b617f`, three runs each, on SQLite and on PostgreSQL; on PostgreSQL the case of a transaction fails on the statements sent alone. #60597 adds a test to `adapter_test.rb`. With the design on `d02ce181e085`, `transactions_test.rb`, `adapter_test.rb`, `transaction_callbacks_test.rb`, `transaction_instrumentation_test.rb`, `connection_management_test.rb` and `disconnected_test.rb` of Active Record gave the same counts as without it, and on PostgreSQL `interrupted_transaction_test.rb` and `abandoned_query_test.rb` the same results.

Between `bc6dccadaa84` and `a42d5fc731f7` the rest of `connection_adapters` that changed is the `ensure` of `within_new_transaction`, which the interrupt model replays: [#60594](https://github.com/rails/rails/pull/60594) runs `throw_away!` and `incomplete!` under `Thread.handle_interrupt`, and [#60598](https://github.com/rails/rails/pull/60598) takes off the stack the transaction of a block an interrupt left before it was popped. Without an interrupt, `commit_transaction` and `rollback_transaction` pop it in an `ensure` of their own, so the second does nothing here.

### A deadlock that rolls the whole transaction back: #60608 and #60625

The bug is [rails/rails#60607](https://github.com/rails/rails/issues/60607), which a user reported, and [#60608](https://github.com/rails/rails/pull/60608) fixes it, merged as `50c28776423d`. The model checked the pull request while it was open: the trace against its first version, `464fefac0d6`, was found by the rails/rails project's review, on mysql2 and trilogy, and the model reaches it and says what else can and cannot happen. A review of the model then named two places where a subscriber of the transaction notifications still had a statement committed by itself, which [#60625](https://github.com/rails/rails/pull/60625) fixes, merged as `bdc5ca54357d`. Neither has a Ruby test in this directory: the tests of the two pull requests, in `adapter_test.rb`, cover them.

On MySQL a deadlock rolls back the whole transaction on the server, not the statement, and the connection stays. The model asks three things of every sequence of dropped round trips, deadlocks, rescues and reconnects:

- (a) `NoTransactionLeft`: no transaction is open on the server after the outermost block has ended;
- (b) `NoAutocommit`: no statement of a block is committed by itself while the block runs;
- (c) `AbortedIsRolledBack`: `TransactionAborted` is never raised while the server has a transaction.

| | (a) | (b) | (c) |
|---|---|---|---|
| before #60608, `6a7aafa7f346` | not checked: (b) comes first | violated, `before_60608` | does not apply |
| #60608 at `464fefac0d6` | violated, `deadlock_60608_restores` | holds | violated, `deadlock_60608_restores_aborted` |
| #60608 as merged, `50c28776423d`, without subscribers | holds | holds | holds |
| the same with subscribers | not checked: (b) comes first | violated, `before_60625_restart` and `before_60625_start` | not checked |
| #60625 as merged, `bdc5ca54357d`, with subscribers | holds | holds | holds |

**Before #60608.** `before_60608`: `invalidate_transaction` invalidated the current transaction, which only kept its rollback from sending `ROLLBACK`. An application that rescued `Deadlocked` inside the block went on, and its next statement ran on a connection with no transaction.

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread<br/>transaction do, execute_intent
  participant M as TransactionManager<br/>and its transactions
  participant S as database server
  Note over A: within_new_transaction: holds @lock
  A->>M: execute_intent: materialize_transactions
  M->>S: RealTransaction#35;materialize!: BEGIN
  A->>S: perform_query
  S--xA: Deadlocked: the server rolled the transaction back
  A->>M: invalidate_transaction:<br/>current_transaction.invalidate!
  A->>A: the block rescues Deadlocked and goes on
  A->>M: execute_intent: materialize_transactions,<br/>nothing to materialize
  rect rgb(255, 225, 225)
    A->>S: perform_query
    Note over A,S: ✗ NoAutocommit: the server has no transaction,<br/>and commits the statement at once
  end
```

**#60608.** `TransactionManager#abort!` invalidates the first transaction of the stack, and with it every one above, or, when only transactions that restart their parent are below the first dirty one, that one. While a transaction on the stack is invalidated, `materialize_transactions`, `commit_transaction` and `within_new_transaction` raise `TransactionAborted`, and the rollback of each block sends nothing.

**At `464fefac0d6` a reconnect restored the aborted transaction.** `deadlock_60608_restores`, the trace of the review:

1. An outer transaction with `joinable: false` sends nothing itself, so it stays clean. A nested block gets a savepoint.
2. A statement in the savepoint deadlocks. `abort!` invalidates both; only the savepoint is dirty.
3. The inner block ends: its rollback sends nothing, and it is popped. The stack is one transaction, invalidated and clean, so `restorable?` is true.
4. The connection is lost, or `@needs_reconnect` is set. `verify!`, or a query with `materialize_transactions: false`, reconnects, and the restore sends `BEGIN`.
5. The outer block ends. Its rollback skips `ROLLBACK` because the transaction is invalidated, and the `BEGIN` stays open on a connection that goes back to the pool.

Between 4 and 5 the same state breaks (c): the next statement raises `TransactionAborted` while the server has a transaction (`deadlock_60608_restores_aborted`). At `32b447ee7a7` `restorable?` is false while `aborted?`, so that reconnect raises `ConnectionFailed` and leaves the transactions as they are (#60351), and a query with `materialize_transactions: false` does not reconnect.

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread<br/>transaction do, execute_intent
  participant M as TransactionManager<br/>and its transactions
  participant S as database server
  Note over A: within_new_transaction(joinable: false),<br/>and one nested in it: holds @lock
  A->>M: execute_intent: materialize_transactions
  M->>S: BEGIN, SAVEPOINT active_record_1
  A->>S: perform_query
  S--xA: Deadlocked: the server rolled the transaction back
  A->>M: invalidate_transaction: abort!,<br/>@stack.first.invalidate!, and its child with it
  A->>M: the inner block raises: rollback_transaction,<br/>invalidated?, so nothing is sent, @stack.pop
  A->>A: the outer block rescues Deadlocked
  S--xA: the connection is lost
  A->>A: verify!: active? is false
  alt at 464fefac0d6
    A->>M: reconnect!(restore_transactions: true):<br/>restorable?, no transaction is dirty?
    A->>S: reconnect
    M->>S: restore!: BEGIN
    A->>M: the outer block raises: rollback_transaction,<br/>invalidated?, so no ROLLBACK, @stack.pop
    rect rgb(255, 225, 225)
      Note over A,S: ✗ NoTransactionLeft: the BEGIN of the restore<br/>is still open after the outermost block
    end
  else at 32b447ee7a7
    A->>M: reconnect!(restore_transactions: true):<br/>restorable? is false, aborted?
    A->>A: ConnectionFailed, and nothing is sent
    A->>M: the outer block raises: rollback_transaction,<br/>invalidated?, so no ROLLBACK, @stack.pop
    Note over A,S: the server has no transaction
  end
  Note over A: holds no lock
```

**As merged the three hold,** with the eleven properties `rescues` checks and `InstrumenterStarted`, in the four `deadlock*` configurations. The merge `50c28776423d` has the library code of `32b447ee7a7`. What they explore: a deadlock in any statement of the application, with or without `materialize_transactions`, at any depth of real transactions, savepoints and transactions that restart their parent, joinable or not, lazy or `_lazy: false`; a `COMMIT` that deadlocks; any exception rescued inside any block, or not; up to six round trips dropped per call, a connection lost between calls, `verify!` by hand, reconnects that fail and are retried, `keep_transactions_on_failure`, `@restoring`, the `verify` of `commit_transaction`, and `throw_away!`.

The check has teeth. Each of these mutations of the model, one at a time, breaks `deadlock`: `materialize_transactions` without `raise_if_aborted` (`NoAutocommit`), `commit_transaction` without it, and `abort!` that invalidates the current transaction only (both `TxAgreement`). Two do not, and are worth knowing: with `abort!` as it is, the model cannot tell `RealTransaction#rollback` that skips `ROLLBACK` from one that sends it, nor the rollback of a `RestartParentTransaction` that skips an invalidated parent's restart from one that restarts it. In both the statement goes to a server with no transaction, which MySQL takes: a `ROLLBACK` there does nothing. `ROLLBACK AND CHAIN` is different: sent to a server with no transaction, it opens one. The pull request relies on that when a deadlock invalidates a transaction that restarts its parent, whose rollback then restarts the parent, and the model has it so. MariaDB 11.4.13 does it: `@@in_transaction` is 1 after a `ROLLBACK AND CHAIN` outside any transaction, and a row inserted next is gone after `ROLLBACK`.

**#60625: the notifications.** A step of the model was a call of the application that had returned, so nothing of the application ran in the middle of one. A subscriber of `start_transaction.active_record` or of `transaction.active_record` does, and with `Subscribers` the model has it, one step for each event and statement in the order of the Ruby. On `50c28776423d` two of them break (b).

`before_60625_restart`: after a deadlock in a nested transaction that restarts its parent, `RestartParentTransaction#rollback` calls `@state.rollback!`, so nothing is invalidated any more, and `RealTransaction#restart` finished the `:restart` event before it sent `ROLLBACK AND CHAIN`. A statement of the subscriber reached a server with no transaction. #60625 finishes the event after the statement, when the adapter has `ROLLBACK AND CHAIN`. Without it the order is as it was (`subscriber_restart_no_restart`), on adapters where a deadlock does not roll the whole transaction back.

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread<br/>transaction do, a nested block
  participant M as TransactionManager<br/>and its transactions
  participant N as subscriber of<br/>transaction.active_record
  participant S as database server
  Note over A: within_new_transaction, twice: holds @lock
  A->>S: perform_query, in the nested block
  S--xA: Deadlocked: the server rolled the transaction back
  A->>M: invalidate_transaction: abort!,<br/>the RestartParentTransaction is invalidated
  A->>M: the nested block raises: rollback_transaction,<br/>RestartParentTransaction#35;rollback, @state.rollback!
  alt before #60625
    M->>N: RealTransaction#35;restart:<br/>@instrumenter.finish(:restart)
    rect rgb(255, 225, 225)
      N->>S: INSERT
      Note over N,S: ✗ NoAutocommit: the server has no transaction,<br/>and commits the statement at once
    end
    M->>S: restart_db_transaction: ROLLBACK AND CHAIN
  else #60625
    M->>S: RealTransaction#35;restart:<br/>restart_db_transaction, ROLLBACK AND CHAIN
    M->>N: @instrumenter.finish(:restart)
    N->>S: INSERT, in the new transaction
  end
  A->>A: the outer block rescues Deadlocked and goes on
```

`before_60625_start`: a subscriber of `start_transaction.active_record` whose own statement deadlocks, and which rescues that. `materialize_transactions` had passed its `raise_if_aborted` by then, and `execute_intent` sent the statement that began the transaction. #60625 calls `raise_if_aborted` again after the `BEGIN`s, in `materialize_transactions`, so `with_raw_connection` has it too.

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread<br/>transaction do, execute_intent
  participant M as TransactionManager<br/>and its transactions
  participant N as subscriber of<br/>start_transaction.active_record
  participant S as database server
  Note over A: within_new_transaction: holds @lock
  A->>M: execute_intent: materialize_transactions,<br/>raise_if_aborted, nothing is aborted
  M->>S: RealTransaction#35;materialize!: BEGIN
  M->>N: @instrumenter.start
  N->>S: a statement
  S--xN: Deadlocked: the server rolled the transaction back
  N->>M: invalidate_transaction: abort!
  N->>N: rescues Deadlocked
  alt before #60625
    M-->>A: materialize_transactions returns
    rect rgb(255, 225, 225)
      A->>S: perform_query
      Note over A,S: ✗ NoAutocommit: the server has no transaction,<br/>and commits the statement at once
    end
  else #60625
    M->>M: raise_if_aborted, after the BEGINs
    M--xA: TransactionAborted, and nothing is sent
  end
```

**As merged, with both subscribers, the three hold** and so do the properties of `rescues`: `subscribers` and `subscribers_three_levels`, and `subscribers_no_restart` for the start event on an adapter without `ROLLBACK AND CHAIN`. The two replays are the mutations that show the check has teeth: `raise_if_aborted` only before the `BEGIN`s, and the `:restart` event finished before the chain.

**Can the `raise_if_aborted` after the `BEGIN`s leave a `BEGIN` open?** It raises when statements have been sent on a transaction that is aborted, and the rollback of an invalidated transaction sends nothing, so a `BEGIN` or `SAVEPOINT` that reached the server after the abort would stay: (a). It does not happen, in the model or in the Ruby. The loop of `materialize_transactions` goes on after a subscriber aborted, and what it meets next is a `RestartParentTransaction`, whose `materialize!` is its parent's and is skipped, or a savepoint, whose `begin_savepoint_transaction` calls `materialize_transactions` first, which raises at its first `raise_if_aborted` before the `SAVEPOINT` is sent. A real transaction is only ever the first of the stack. So nothing is sent between the abort and the raise, and the server, which rolled everything back with the deadlock, has no transaction. `NoTransactionLeft` and `AbortedIsRolledBack` hold in the three `subscribers*` configurations.

That argument is about the start event of `materialize!`. The start event of a restore was another matter before #60658: a `SAVEPOINT` of `materialize_transactions` that has to reconnect passes its `raise_if_aborted`, the restore of the transaction below it runs a subscriber that aborts, and the `SAVEPOINT` is then sent, with `materialize_transactions: false` and no test in between. MySQL takes a `SAVEPOINT` outside any transaction and opens nothing, so (a) still holds there, with a subscriber of the restore too. (c) does not: a `ROLLBACK AND CHAIN` that reconnects the same way is sent after the abort and opens a transaction, on a connection that is thrown away when that block ends.

**Ruby.** The eleven older tests of this directory pass on `bdc5ca54357d`. Between `a42d5fc731f7` and it, the rest of `connection_adapters` that changed is the pool, which its own model has, the cast of a `load_async` result before the executor releases its connection ([#60600](https://github.com/rails/rails/pull/60600), in the `load_async` model) and `dbconsole` on PostgreSQL: nothing this model covers. On MariaDB 11.4.13 with trilogy, the two tests of #60625 fail on `699253efeb4f`, the first parent of its merge, and pass on `bdc5ca54357d`, three times each. The subscribers also showed five things that #60625 does not change, two now fixed by #60658.

**What is still left out.** A statement sent with `materialize_transactions: false`, as `query_command` and `with_raw_connection` allow and the adapters do for what is not part of a transaction: nothing looks at `aborted?`, and after a deadlock it is committed by itself. That is by decision: the caller opts out. The model sends such a statement, since it is what reconnects in the trace of the review, and does not count it for `NoAutocommit`.

### A deadlock rescued in the start notification of a restore

`before_60658_autocommits`, `NoAutocommit`. #60625 raises `TransactionAborted` after the `BEGIN`s of `materialize_transactions`. A restore sends a `BEGIN` too, with the same event, and later: inside `ensure_connection_ready`, when the statement has passed `materialize_transactions`.

1. A transaction is materialized and clean, and the connection is lost.
2. The next statement calls `materialize_transactions`: nothing is aborted, and nothing is left to materialize.
3. `ensure_connection_ready` calls `verify!`, which reconnects, and `restore!` sends `BEGIN` and instruments `start_transaction.active_record`.
4. The subscriber runs a statement that deadlocks, and rescues `Deadlocked`. The server has rolled the transaction back, and `abort!` has invalidated it.
5. The restore ends, and the statement is sent: the server has no transaction, and commits it at once. `TransactionAborted` comes with the next statement, or with the commit.

The statement that reconnects may also be one the adapter sends itself. A `SAVEPOINT` does nothing on a server with no transaction. The `ROLLBACK AND CHAIN` of a restart opens a transaction there while the transactions are aborted, which breaks `AbortedIsRolledBack` until the block ends and the connection is thrown away.

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread<br/>transaction do, execute_intent
  participant M as TransactionManager<br/>and its transactions
  participant N as subscriber of<br/>start_transaction.active_record
  participant S as database server
  Note over A: within_new_transaction: holds @lock
  S--xA: the connection is lost, the transaction is clean
  A->>M: execute_intent: materialize_transactions,<br/>raise_if_aborted, nothing to materialize
  A->>A: ensure_connection_ready: verify!,<br/>reconnect!(restore_transactions: true)
  A->>S: reconnect
  M->>S: restore!: materialize!, BEGIN
  M->>N: @instrumenter.start
  N->>S: a statement
  S--xN: Deadlocked: the server rolled the transaction back
  N->>M: invalidate_transaction: abort!
  N->>N: rescues Deadlocked
  alt before #60658
    rect rgb(255, 225, 225)
      A->>S: perform_query
      Note over A,S: ✗ NoAutocommit: the server has no transaction,<br/>and commits the statement at once
    end
  else with raise_if_aborted after ensure_connection_ready
    A->>M: raise_if_aborted
    M--xA: TransactionAborted, and nothing is sent
  end
```

The `verify` of `commit_transaction` (#60597) restores in the same way. There the `COMMIT` goes to a server with no transaction, which commits nothing and returns: the block ends as if it had committed, and what it wrote before the connection was lost is gone, as after any lost connection in a clean transaction.

### A write in the start notification of a restore, whose `SAVEPOINT` is dropped

`before_60658_drops`, `TxKept`, and no deadlock. It is the bug of #60319 again, through a subscriber: #60319 made the `SAVEPOINT` of a restore leave the transaction clean, so that a retry of `reconnect!` can restore it. A statement of a subscriber, sent between the `BEGIN` and the `SAVEPOINT` of that restore, dirties it.

1. A real transaction and a savepoint are materialized and clean, and the connection is lost.
2. The next statement reconnects. `restore!` of the real transaction sends `BEGIN` and instruments `start_transaction.active_record`.
3. The subscriber writes. `dirty_current_transaction` dirties the current transaction, the savepoint, which is not restored yet.
4. `restore!` of the savepoint sends `SAVEPOINT`, and that round trip is dropped.
5. The rescue of `reconnect!` retries. `reset_transaction(restore: true)` finds the transactions not `restorable?`, keeps the new, empty `TransactionManager`, and `reconnect!` returns.
6. The statement is sent with no transaction open, and is committed at once. So is everything else the two blocks write.

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread<br/>transaction do, execute_intent
  participant M as TransactionManager<br/>and its transactions
  participant N as subscriber of<br/>start_transaction.active_record
  participant S as database server
  Note over A: two transaction blocks: holds @lock
  S--xA: the connection is lost, both transactions are clean
  A->>A: execute_intent: ensure_connection_ready, verify!,<br/>reconnect!(restore_transactions: true)
  A->>S: reconnect
  M->>S: RealTransaction#35;restore!: BEGIN
  M->>N: @instrumenter.start
  N->>S: INSERT
  N->>M: dirty_current_transaction:<br/>the savepoint is dirty
  M--xS: SavepointTransaction#35;restore!: SAVEPOINT,<br/>the round trip is dropped
  alt before #60658
    A->>S: the rescue of reconnect!: retry, reconnect
    A->>M: reset_transaction(restore: true): restorable? is false,<br/>a new @transaction_manager stays
    rect rgb(255, 225, 225)
      A->>S: perform_query
      Note over A,S: ✗ TxKept, NoAutocommit: open_transactions is 0<br/>inside two blocks, and the statement is committed at once
    end
  else without a retry when the transactions are not restorable?
    A->>A: the rescue of reconnect!: disconnect!,<br/>keep_transactions_on_failure puts the transactions back
    A--xA: ConnectionFailed, and nothing is sent
  end
```

On MariaDB the same happens with a subscriber that writes and a connection that is killed twice from another connection: `open_transactions` is 0 inside the two blocks, and the row is committed.

### #60658: after a restore

`subscribers_restore` checks both fixes together, with all three notifications. [#60658](https://github.com/rails/rails/pull/60658) checks for an abort after `ensure_connection_ready` in `execute_intent` and `with_raw_connection` (also on retry), and after the `verify` of `commit_transaction`. It retries `reconnect!` only while the transactions can still be restored. `subscriber_restore_test.rb` failed both tests on `17cfd147d6d`, the first parent, and passed both on the merge, three runs each.

There is a third guard. When an aborted restore raises, `disconnect!` leaves no raw connection, and `keep_transactions_on_failure` puts back the aborted transactions. A statement with `materialize_transactions: false` does not raise `TransactionAborted`. It cannot reconnect either. With only the first two changes, it tries to use nil (`subscribers_restore_nil`); with all three, `NoInternalError` holds too.

```mermaid
sequenceDiagram
  autonumber
  participant A as application thread
  participant C as AbstractAdapter
  participant M as TransactionManager
  Note over A,M: within_new_transaction holds @lock
  M--xC: a restore raises after a subscriber aborted
  C->>C: disconnect!, keep the transactions
  A->>C: next query, do not materialize
  C->>M: restorable?
  M-->>C: false
  alt without the nil guard
    C--xA: perform_query on nil, StatementInvalid from NoMethodError
  else with the guard in ensure_connection_ready
    C--xA: ConnectionNotEstablished
  end
```

This is a guard on nil, not on every false `connected?`. MySQL, SQLite and PostgreSQL can also recognize a closed connection object, which is left to the adapter.

## Not modelled

- other threads on the connection's lock and the pool;
- `@unconfigured_connection`;
- `raw_connection` handed out (`@raw_connection_dirty`);
- a pinned connection and one of a `NullPool`, which `throw_away!` does not mark (#60564): they connect again, by design;
- `ConnectionFailed` and `ConnectionNotEstablished` as two errors: after a commit that raised with no connection left, the model allows both what `within_new_transaction` does for the one and for the other;
- `reset!`, and a driver recognizing a silently lost connection before the first error (`Closed` applies after an error);
- `ROLLBACK` and `ROLLBACK TO SAVEPOINT` as queries that can fail, in the configurations without `Deadlocks`, and `COMMIT` and `RELEASE SAVEPOINT` in those without `CommitQueries`;
- `before_commit_records` and the other callbacks of a commit, and the `COMMIT` of SQLite, which is sent with `allow_retry: true` and `materialize_transactions: false`;
- a block that goes on after its transaction was dropped, which commits through the `TransactionManager` it began in;
- a checkout, which clears `@verified`, inside a transaction block where `COMMIT` is a query;
- the savepoint a `ROLLBACK TO SAVEPOINT` leaves on the server, and, in the configurations without `Deadlocks`, the restart of the parent as queries when a nested transaction rolls back;
- a query that is retried after a deadlock or a lock timeout without reconnecting: with `Deadlocks` a deadlock is always raised, as it is inside a transaction that is invalidated;
- a deadlock in a statement the adapter sends itself, a `BEGIN`, `SAVEPOINT`, `RELEASE SAVEPOINT` or a rollback, and a `SerializationFailure`, which goes the same way as `Deadlocked`;
- except for the rollback variant above, an adapter without `savepoint_errors_invalidate_transactions?`, where a deadlock leaves the transaction to the application; with `Deadlocks` the server takes a `SAVEPOINT` outside any transaction, as MySQL does;
- `after_all_transactions_commit`, `ActiveRecord.all_open_transactions`, records other than those of the application's own statements and of restart subscribers, the records of a rollback whose own query raises, what a callback does, and what #60608 changes for them;
- a subscriber that runs more than one statement or begins a transaction, one that raises other than in the `:restart` outcome, a subscriber of the `:commit`, `:rollback` or `:incomplete` outcome, and one of the events of a savepoint's restart on PostgreSQL, where a failed statement aborts the transaction in another way;
- an `after_rollback` callback whose query deadlocks, which invalidates the transaction that was just popped through its parent's state, so that `throw_away!` runs;
- an interrupt while a transaction is aborted, and `@stack.slice!` after one: the interrupt model has neither #60608 nor #60625;
- exceptions that are not `StandardError`, such as a timeout, with what #60105, #60545 and #60561 do about a query one abandoned, and the interrupt masks of #60562 and #60564 (see [`active_record/interrupt`](../interrupt/README.md));
- the statement cache;
- more than one savepoint of the application, or one used from a nested block;
- on main, an eager transaction that restarts a lazy parent. The eager designs include it, with both kinds of parent;
- what the concrete adapters do differently: `reconnect` on PostgreSQL resets the connection in place.
