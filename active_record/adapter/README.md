# `active_record/adapter`

Queries, `verify!` and `reconnect!` of `ActiveRecord::ConnectionAdapters::AbstractAdapter`, with the `TransactionManager`, as of rails/rails `d02ce181e085`. "Current main" below means that commit.

This model has no concurrency. One thread runs one call at a time, and what TLC explores is which round trip to the server fails. Interrupts, a second thread and the server's side of a connection are in [`active_record/interrupt`](../interrupt/README.md).

## Findings

Eight findings of this model are fixed, and two are open on current main. It also replays #59567, which a user reported, and three fixes for findings of the interrupt model, where they show without an interrupt.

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
| The `COMMIT` of a block that rescued a lost connection goes to a new connection | `before_60105` | [#60105](https://github.com/rails/rails/pull/60105) | `interrupted_transaction_test.rb` of the interrupt model | `5431776e9964` |
| A block that rescues a failed reconnect goes on outside any transaction | `before_60562` | [#60562](https://github.com/rails/rails/pull/60562) | the same | `2a215b2ee499` |
| A block that rescues around a connection that was thrown away goes on outside any transaction | `before_60564` | [#60564](https://github.com/rails/rails/pull/60564) | the same | `b838d9f53831` |
| After a reconnect that failed in its restore, the `BEGIN` of the transaction is sent twice | `restoring_begin_twice` | open; `restores_first` in `designs.diff` | `rescued_reconnect_test.rb` | `d02ce181e085` |
| The `RELEASE SAVEPOINT` of a block that rescued a failed reconnect goes to a connection without the savepoint | `release_elsewhere` | open; `verifies_before_commit` in `designs.diff` | `savepoint_release_test.rb` | `d02ce181e085` |

Each test asserts the fixed behaviour. The first nine pass on `d02ce181e085`, and each fails on the parent of its fix, the commit in the last column. The tests of the three replays from the interrupt model need PostgreSQL and are described in its README. The last two fail on `d02ce181e085` and pass with `designs.diff`; each was run three times on both. All were run with a stand-in for `cases/helper`, not through `bin/test`, and those of this directory on SQLite only.

What the tests cover, and how they fail on the parent:

- `nested_reconnect_test.rb` fails with `SystemStackError`, `restart_restore_test.rb` with `InstrumentationNotStartedError`, and `restore_twice_test.rb` with `InstrumentationAlreadyStartedError`.
- `retry_deadline_test.rb` goes through `with_raw_connection` and through a `QueryIntent`.
- `savepoint_restore_test.rb` has explicit `begin_transaction` and `materialize_transactions` calls, and the application's blocks.
- `user_savepoint_test.rb` has a nested block, and a query that loses the connection.
- `dirty_verify_test.rb` has `verify!`, `reconnect!(restore_transactions: true)`, and `verify!` in a nested block.
- `rescued_reconnect_test.rb` errors with `StatementInvalid`, "cannot start a transaction within a transaction": SQLite rejects the second `BEGIN`. Before #60562, on `2a215b2ee499`, it fails earlier, with no transaction open after the reconnect.
- Both open findings start from a query with `allow_retry` that loses the connection, with the faults that follow injected into `perform_query`, `begin_db_transaction` and `reconnect`. `savepoint_release_test.rb` has a savepoint and a transaction by itself. It fails with `StatementInvalid`, "no such savepoint: active_record_1" and "cannot commit - no transaction is active".

## The model

One step of the model is one round trip (a query, a ping, a connect) with the Ruby around it. The server may drop up to six round trips of one call, `connection_retries` is 1, and the application nests two transactions, unless the configuration says otherwise.

The call stack is explicit, and nothing in the model says which method sends which query. The application's query, the one `configure_connection` sends and the `BEGIN` of a transaction are the same frame and go the same way: `ensure_connection_ready`, the retry budget and, when the query fails, `verify!` and `reconnect!`. Two findings follow from that alone: that a query of `configure_connection` reconnects inside the `reconnect!` that is configuring (#59567), and that the `BEGIN` of a restore is a query that can be dropped too.

Time is ticks: a failed round trip and a backoff take none or one, and a round trip that succeeds takes none.

Two parts of the model are in some configurations only, because each makes the others' state space a different one. With `CommitQueries` the end of a block that commits is `commit_transaction` with its `COMMIT` or `RELEASE SAVEPOINT` as a query that can fail, and what `within_new_transaction` does when it raises. With `Rescues` the application may rescue a connection error inside the transaction blocks it is in and go on there; without it an exception ends every block.

```mermaid
flowchart TD
    Q["a query: the application's, BEGIN, SAVEPOINT,<br/>COMMIT, RELEASE SAVEPOINT, one of configure_connection"] --> M{"materialize_transactions?"}
    M -- yes --> MT["materialize_transactions:<br/>BEGIN or SAVEPOINT of each, a query"] --> E
    M -- no --> E["ensure_connection_ready"]
    E --> S{"skip_verification?"}
    S -- no --> V["verify!: active?"]
    S -- yes --> P["perform_query"]
    V -- alive --> P
    V -- dead --> R["reconnect!(restore_transactions: true)"]
    R --> T{"thrown away? (#60564)<br/>not restorable? (#60351)"}
    T -- yes --> X["raise"]
    T -- no --> C["reconnect, configure_connection,<br/>restore_transactions: BEGIN or SAVEPOINT of each, a query"]
    C -- ok --> P
    C -- "fails, retries left" --> C
    C -- "fails, none left" --> K["disconnect!, then put the transactions back<br/>and set @needs_reconnect (#60562)"] --> X
    P -- ok --> D["return"]
    P -- "connection error, retry allowed" --> E
    P -- "error" --> X
```

The state the properties talk about:

```mermaid
flowchart LR
    subgraph Application
        A["appTx: transaction do blocks it is in<br/>appSp: the savepoint it holds"]
    end
    subgraph Adapter
        TM["@transaction_manager: the stack, each transaction<br/>@materialized, @restoring, dirty?<br/>@has_unmaterialized_transactions, @committing_dirty"]
        F["@raw_connection, @verified, @needs_reconnect,<br/>@last_activity, @configuring_connection, @thrown_away"]
    end
    subgraph Server
        SV["srvTx: transactions and savepoints open<br/>srvSp: the application's savepoint"]
    end
    A -- "TxKept" --- TM
    TM -- "TxAgreement, NoAutocommit,<br/>CommitReachesTransaction, ReleaseReachesSavepoint" --- SV
    A -- "SavepointKept" --- SV
```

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

The last three need `Rescues`, and #60105 `CommitQueries` too: without them the switch changes nothing, so the replays of the earlier fixes have them off, with the three switches off as well (the code they replay), and each still fails as before.

Three more constants, and three more values of `UserSavepoint`, are other fixes for the bugs of #60330 and #60349, checked as designs on the code before them. `RestoresFirst` and `VerifiesBeforeCommit` are the designs for the two open findings.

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
| `AppCommit`, `CVerify`, `CStart`, `CDone`, `CRescue` | with `CommitQueries`, `TransactionManager#commit_transaction`: the pop, `@committing_dirty`, and `COMMIT` or `RELEASE SAVEPOINT` as a query with `allow_retry: false`; then its `ensure`, and in `#within_new_transaction` the rescue of a commit that raised, with `#throw_away!`. `CVerify` does nothing but in the design |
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
| `tms`, `cur` | every `TransactionManager` made so far, with `@committing_dirty`, and which one is `@transaction_manager` |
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
| `Materializes` | each of them has its `BEGIN`, or gets it before the next query: from `materialize_transactions`, or from the reconnect that query has to make when a failed one left the transaction `@restoring` |
| `TxAgreement` | the server has as many transactions open as the adapter thinks |
| `DeadlineRespected` | no query is sent again later than a given number of ticks after it was first sent |
| `NoAutocommit` | no query the application sends from inside a transaction block reaches the server outside any transaction, where it is committed at once |
| `SavepointKept` | between two calls, the server has the savepoint the application holds |
| `CommitReachesTransaction` | the `COMMIT` of a transaction that sent queries goes to the connection that has it, never to a new one, where it commits nothing and returns |
| `ReleaseReachesSavepoint` | the `RELEASE SAVEPOINT` of a transaction goes to a connection that has its savepoint |

## Configurations

### Current main

| Configuration | Meaning | Result |
|---|---|---|
| `main` | current main: the first four properties, `NoInternalError`, `TxKept`, `Materializes`, `TxAgreement` and `NoAutocommit` | holds, 31,475 states |
| `returns` | the same under `FairSpec` with three nested transactions and `_lazy: false`, `Returns` only | holds |
| `retries_two` | `connection_retries: 2`, up to nine dropped round trips | holds, 70,640 states |
| `deadline` | `retry_deadline` of one tick, where a failed round trip and a backoff may each take one, and up to twelve dropped round trips: the properties of `main`, and `DeadlineRespected` with the deadline itself as the limit | holds, 268,575 states |
| `three_levels` | three nested transactions, the properties of `main` | holds, 98,909 states |
| `eager` | `three_levels` where the application also begins transactions with `_lazy: false`, and the server rejects a `SAVEPOINT` outside any transaction | holds, 119,331 states |
| `user_savepoint` | `eager` where the application also makes a savepoint of its own: the properties of `main`, and `SavepointKept` | holds, 189,260 states |
| `commit`, `commit_user_savepoint` | `main` and `user_savepoint` with `CommitQueries`: their properties, `CommitReachesTransaction` and `ReleaseReachesSavepoint` | hold, 26,660 and 132,576 states |
| `rescues` | `commit` with `Rescues`: its properties but `NoInternalError` and `ReleaseReachesSavepoint`, which are the two open findings | holds, 42,531 states |
| `rescues_retries_two`, `rescues_deadline`, `rescues_user_savepoint` | the same on `retries_two`, `deadline` and `user_savepoint` | hold, 97,343, 318,552 and 239,599 states |
| `rescues_returns` | the same on `returns`, `Returns` only | holds |

Every configuration of current main has `verify!` in a dirty transaction. Those without `Rescues` and `CommitQueries` are what they were at `0ee00c2d630e`, with a few more states: a reconnect that failed now leaves `@needs_reconnect` set.

### Open on current main, and the designs

| Configuration | Meaning | Result |
|---|---|---|
| `restoring_begin_twice` | `rescues` with `NoInternalError` only | violated in 69 states |
| `release_elsewhere` | `rescues` with `ReleaseReachesSavepoint` only | violated in 68 states |
| `restores_first` | `rescues` with the first design: every property of `commit` but `ReleaseReachesSavepoint` | holds, 37,677 states |
| `verifies_before_commit` | `rescues` with the second design, `ReleaseReachesSavepoint` only | holds, 43,079 states |
| `rescues_skips_restoring` | `rescues` with `SkipsRestoring`, a design #60330 was chosen over, `NoInternalError` only | violated in 70 states |
| `designs` | `rescues` with both designs, every property of `commit` | holds, 38,223 states |
| `designs_retries_two`, `designs_deadline`, `designs_user_savepoint` | the same on `retries_two`, `deadline` and `user_savepoint` | hold, 84,078, 275,759 and 208,871 states |
| `designs_returns` | the same on `returns`, `Returns` only | holds |

### Checked once, not in `bin/check`

With three nested transactions, run with manyan on `d02ce181e085`:

| Configuration | Result |
|---|---|
| `retries_two` and `deadline` | hold, 215,222 and 801,693 states |
| `rescues_retries_two` and `rescues_deadline` | hold, 319,423 and 984,116 states |
| `designs_retries_two` and `designs_deadline` | hold, 262,398 and 810,001 states |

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
| `before_60105` | #60105, #60562 and #60564, `rescues` with `CommitReachesTransaction` only | violated in 41 states |
| `before_60562` | #60562 and #60564, `rescues` with `NoAutocommit` only | violated in 25 states |
| `before_60564` | #60564, `rescues` with `NoAutocommit` only | violated in 58 states |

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

## Open findings

Both need an application that rescues a connection error inside a transaction block and goes on, which is what #60562 is for: since it, the block keeps its transactions when a reconnect fails, "so its next query reconnects and restores them, or raises". In these two cases it raises an error that is not a connection error. Neither loses a write: the block ends with an exception and is rolled back.

### After a reconnect that failed in its restore, the `BEGIN` of the transaction is sent twice

`restoring_begin_twice`:

1. The application is in a transaction that is materialized and clean. A query with `allow_retry` loses the connection, and `verify!` calls `reconnect!(restore_transactions: true)`.
2. The connect succeeds. `restore!` clears `@materialized`, sets `@restoring` and sends `BEGIN`, which the server drops. The retry of `reconnect!` cannot connect, and the retries are used up.
3. `disconnect!` drops the transactions and `keep_transactions_on_failure` puts them back, with `@needs_reconnect` set. The transaction is neither materialized nor restored.
4. The application rescues the error inside the block, opens a nested block and sends a query. The nested transaction sets `@has_unmaterialized_transactions`.
5. `materialize_transactions` finds the outer transaction not materialized and calls its `materialize!`. Its `BEGIN` finds no connection and connects, and that reconnect restores the transaction: `BEGIN` is sent, `@materialized` is true and the instrumenter is started.
6. Back in `materialize!`, `BEGIN` is sent a second time. SQLite rejects it. Where the server takes it, as PostgreSQL does with a warning, `Transaction#materialize!` starts the instrumenter again: `InstrumentationAlreadyStartedError`.

```mermaid
sequenceDiagram
    participant App as Application thread
    participant Ad as Adapter
    participant TM as TransactionManager
    participant Tx as RealTransaction
    participant DB as Server
    Note over App,Tx: one thread, it holds the adapter's @lock in every call
    App->>Ad: execute(SELECT, allow_retry: true) in a clean, materialized transaction
    Ad-xDB: the connection is lost
    Ad->>Ad: verify!, reconnect!(restore_transactions: true)
    Ad->>DB: connect
    Ad->>Tx: restore!: @materialized = false, @restoring = true
    Tx-xDB: BEGIN is dropped
    Ad-xDB: the retry cannot connect, no retries left
    Ad->>Ad: disconnect!, then keep_transactions_on_failure puts the TransactionManager back, @needs_reconnect = true
    Ad-->>App: raise ConnectionFailed, which the block rescues
    App->>TM: transaction(requires_new: true), lazy: @has_unmaterialized_transactions = true
    App->>Ad: execute(INSERT)
    Ad->>TM: materialize_transactions
    TM->>Tx: materialize!, it is not materialized?
    Tx->>Ad: begin_db_transaction
    Ad->>Ad: not connected and restorable?: connect!, reconnect!
    Ad->>DB: connect
    Ad->>Tx: restore!: it is @restoring, so materialize!
    Tx->>DB: BEGIN
    Tx->>Tx: @materialized = true, @instrumenter.start
    Ad->>DB: BEGIN, the one that connected
    Note over Tx,DB: BROKEN: BEGIN twice, SQLite rejects it, PostgreSQL warns
    Tx->>Tx: @instrumenter.start raises InstrumentationAlreadyStartedError
```

The nested block is not needed: a nested transaction that rolled back before its first query leaves `@has_unmaterialized_transactions` set, as in `before_60330`, and the next query of the block then does the same.

It came with #60562. Before it the failed reconnect dropped the transactions, and the block went on outside any transaction (`before_60562`). `rescued_reconnect_test.rb` shows it on SQLite.

**The design** (`restores_first`, `RestoresFirst`, the first hunk of `designs.diff`). `materialize_transactions` calls `verify!` first when a transaction of the stack is `@restoring`. Such a transaction is left only by a reconnect that failed, so `@needs_reconnect` is set and `verify!` reconnects: the restore sends the `BEGIN` or `SAVEPOINT` of every transaction that had one, in order, and `materialize_transactions` then finds only those that never had one. When the reconnect fails again, the query raises that connection error.

`materialize_transactions` before:

```mermaid
sequenceDiagram
    participant Ad as Adapter
    participant TM as TransactionManager
    participant Tx as Transaction, @restoring
    participant DB as Server
    Note over Ad,Tx: holds the adapter's @lock
    Ad->>TM: materialize_transactions
    TM->>Tx: materialize! unless materialized?
    Tx->>Ad: begin_db_transaction
    Ad->>Ad: connect!, reconnect!, restore_transactions
    Ad->>Tx: restore!, materialize!
    Tx->>DB: BEGIN
    Ad->>DB: BEGIN again
    Tx->>Tx: @instrumenter.start raises
```

and after:

```mermaid
sequenceDiagram
    participant Ad as Adapter
    participant TM as TransactionManager
    participant Tx as Transaction, @restoring
    participant DB as Server
    Note over Ad,Tx: holds the adapter's @lock
    Ad->>TM: materialize_transactions
    TM->>TM: @stack.any?(&:restoring?)
    TM->>Ad: verify!
    Ad->>Ad: @needs_reconnect, so reconnect!, restore_transactions
    Ad->>Tx: restore!, materialize!
    Tx->>DB: BEGIN
    TM->>Tx: materialized? is true, nothing to send
    TM->>DB: BEGIN or SAVEPOINT of the transactions that never had one
```

`SkipsRestoring`, the design #60330 was chosen over, does not do: `materialize_transactions` then skips the transaction, and sends the same `BEGIN` for a transaction that restarts it (`rescues_skips_restoring`).

### The `RELEASE SAVEPOINT` of a block that rescued a failed reconnect goes to a connection without the savepoint

`release_elsewhere`:

1. The application is in a transaction and a savepoint, both materialized and clean. A query with `allow_retry` loses the connection, `verify!` calls `reconnect!(restore_transactions: true)`, and no connect succeeds.
2. `keep_transactions_on_failure` puts the transactions back, with no connection and `@needs_reconnect` set.
3. The inner block rescues the error and returns. `commit_transaction` pops the savepoint, which is clean, so `@committing_dirty` stays false, and sends `RELEASE SAVEPOINT`.
4. That query finds no connection and a stack it can restore, the one transaction left, so it connects, and the restore sends `BEGIN`.
5. `RELEASE SAVEPOINT` goes to a connection that never got the `SAVEPOINT`: `StatementInvalid`. The `ROLLBACK TO SAVEPOINT` that `within_new_transaction` sends next fails the same way, and the connection is thrown away.

```mermaid
sequenceDiagram
    participant App as Application thread
    participant TM as TransactionManager
    participant Ad as Adapter
    participant DB1 as Server, old connection
    participant DB2 as Server, new connection
    Note over App,Ad: one thread, it holds the adapter's @lock in every call
    App->>Ad: execute(SELECT, allow_retry: true) in a clean transaction and savepoint
    Ad-xDB1: the connection is lost
    Ad->>Ad: verify!, reconnect!(restore_transactions: true), no connect succeeds
    Ad->>Ad: keep_transactions_on_failure puts both transactions back, @needs_reconnect = true
    Ad-->>App: raise, which the inner block rescues, and returns
    App->>TM: commit_transaction
    TM->>TM: @stack.pop, @committing_dirty = false
    TM->>Ad: release_savepoint
    Ad->>Ad: not connected, and the stack that is left is restorable?: connect!
    Ad->>DB2: connect, then the restore sends BEGIN
    Ad->>DB2: RELEASE SAVEPOINT active_record_1
    Note over Ad,DB2: BROKEN: no such savepoint, StatementInvalid, the connection is thrown away
```

A real transaction does the same with its `COMMIT`: the stack that is left is empty, so the new connection gets no `BEGIN`, and then the `COMMIT`. PostgreSQL answers that with a warning; SQLite raises `StatementInvalid`, "cannot commit - no transaction is active". The transaction was clean, so it had sent nothing, and nothing is lost (`CommitReachesTransaction` holds). The model has the server take that `COMMIT`, and the Ruby test has this case too.

It is narrow. A savepoint whose parent is clean exists only when the parent is not joinable, as the transaction of a transactional test is: on a clean, joinable parent a nested block restarts the parent and sends no `SAVEPOINT`. `savepoint_release_test.rb` shows it on SQLite. In the model it came with #60562. In Ruby the test fails the same way on `2a215b2ee499`, before #60562: the block commits through the `TransactionManager` it began in, whichever one the adapter has, and `restorable?` is asked of the empty one the adapter has. The model leaves that path out.

**The design** (`verifies_before_commit`, `VerifiesBeforeCommit`, the second hunk of `designs.diff`). `commit_transaction` calls `verify` before it pops a transaction that is `materialized?` and does not restart its parent. `verify` returns at once when the connection is verified, was used within `verify_timeout`, or the transactions are not `restorable?`, so it costs no round trip unless the connection is in doubt. When it is, the reconnect restores the whole stack, the transaction being committed included, and its `RELEASE SAVEPOINT` or `COMMIT` goes to a connection that has it. When the reconnect fails, the commit raises that connection error.

`commit_transaction` of a clean savepoint, with no connection, before:

```mermaid
sequenceDiagram
    participant TM as TransactionManager
    participant Ad as Adapter
    participant DB as Server, new connection
    Note over TM,Ad: holds the adapter's @lock
    TM->>TM: @stack.pop
    TM->>Ad: release_savepoint
    Ad->>DB: connect!, the restore sends BEGIN for what is left
    Ad->>DB: RELEASE SAVEPOINT, which the server rejects
```

and after:

```mermaid
sequenceDiagram
    participant TM as TransactionManager
    participant Ad as Adapter
    participant DB as Server, new connection
    Note over TM,Ad: holds the adapter's @lock
    TM->>Ad: verify, if the transaction has a BEGIN or SAVEPOINT of its own and no query is in progress
    Ad->>DB: reconnect!, the restore sends BEGIN and SAVEPOINT
    TM->>TM: @stack.pop
    TM->>Ad: release_savepoint
    Ad->>DB: RELEASE SAVEPOINT
```

**Where this model was not enough.** The design as first written had no `query_in_progress?` test, and held here. `interrupted_transaction_test.rb` of the interrupt model then failed on it: after two interrupts the `COMMIT` reconnected while the abandoned query was in flight, the finding #60561 fixed. `designs.diff` has the test, and the model has no query in flight to check it with. The design is not checked in `Interrupt.tla`.

**Both designs together** hold every property, with `connection_retries: 2`, with `retry_deadline`, with a savepoint of the application, and `Returns` with three nested transactions and `_lazy: false` (`designs` and the four after it). A mutation of each breaks it: with `RestoresFirst` looking at the last transaction only, `NoInternalError` fails; with `VerifiesBeforeCommit` for a real transaction only, `ReleaseReachesSavepoint` fails.

The `verify` is inside the `begin` whose `ensure` pops the transaction, so a reconnect that fails there leaves the stack as a failed commit does, and it is skipped for a `RestartParentTransaction`, which sends nothing and whose instrumenter never started. A review found both in the first version of the patch; the model had the first wrong the same way and has it right now.

`designs.diff` is against `d02ce181e085`. With it, on SQLite, the two tests pass, the other nine of this directory pass as before, and `transactions_test.rb`, `adapter_test.rb`, `transaction_callbacks_test.rb`, `transaction_instrumentation_test.rb`, `connection_management_test.rb` and `disconnected_test.rb` of Active Record give the same counts as without it. On PostgreSQL `interrupted_transaction_test.rb` and `abandoned_query_test.rb` give the same results as on `d02ce181e085`.

## Replays

### A query of `configure_connection` reconnects inside `reconnect!`

`before_59567`: the server accepts every connect and drops the first query on the new connection, as a pooler can. That query is sent by `configure_connection`, inside `reconnect!`. It found `reconnect_can_restore_state?` true, so it called `verify!` and `reconnect!` itself, with a retry budget of its own, and the query of that `configure_connection` did the same. No budget ran out, and the call ended in `SystemStackError`.

**Fix.** [#59567](https://github.com/rails/rails/pull/59567) makes `reconnect_can_restore_state?` false while `attempt_configure_connection` runs.

### A restore whose `BEGIN` is dropped leaves a transaction the server does not have

`before_60298`:

1. A transaction is materialized and clean. A query with `allow_retry` fails, and `verify!` calls `reconnect!(restore_transactions: true)`.
2. `Transaction#restore!` sets `@materialized = false` and calls `materialize!`, which sends `BEGIN`. The server drops it.
3. Inside `attempt_configure_connection` the `BEGIN` may not reconnect, so it raises, and `reconnect!` retries.
4. `restore!` now finds a transaction that is not materialized and does nothing. `@has_unmaterialized_transactions` is false, so `materialize_transactions` does nothing either.
5. `reconnect!` returns, and the query is sent again, outside any transaction.

Every write of the block was committed at once, and a rollback at the end of the block sent nothing. It was a regression of #59567: before it, the dropped `BEGIN` reconnected by itself and was sent again.

**Fix.** [#60298](https://github.com/rails/rails/pull/60298) has `restore!` remember, in `@restoring`, that the transaction still needs its `BEGIN`, so the restore of the retry sends it again.

### A reconnect that is retried forgets the open transactions

`before_60301`:

1. The application is in a transaction that is still clean. `verify!` finds the connection dead and calls `reconnect!(restore_transactions: true)`.
2. `reset_transaction(restore: true)` sets the `TransactionManager` aside, installs an empty one and yields to `configure_connection`, which raises a connection error.
3. `reset_transaction` had no `ensure`, so the empty manager stayed. The `rescue` of `reconnect!` retried, and this time `reset_transaction` set the empty manager aside and restored that.
4. `reconnect!` returned. `transaction_open?` was false inside the application's `transaction do` block.

What the application wrote next was committed at once, and the block ended without a word, whether it committed or rolled back.

A `configure_connection` that raised by itself did this before #59567 too. Since #59567 a dropped query of `configure_connection` did too: before, that query reconnected by itself and never reached the retry of `reconnect!`.

**Fix.** [#60301](https://github.com/rails/rails/pull/60301) has `reset_transaction` put the transactions it set aside back when its block raises, so the retry sets them aside again and restores them.

### A reconnect inside a nested transaction raises an instrumentation error

`before_60312`: a nested transaction on a clean, joinable parent is a `RestartParentTransaction`, which has no `BEGIN` of its own and delegates `materialized?` to its parent. `restore!` asked `materialized?`, got the parent's answer, and called `incomplete!` on an instrumenter that never started: `InstrumentationNotStartedError`, "Called finish on a transaction that hasn't started". `attempt_configure_connection` then disconnected.

A query with `allow_retry` that lost the connection as the first query of a `transaction(requires_new: true)` block raised that error where it would have reconnected and run. It was there since 7.1.0.

**Fix.** [#60312](https://github.com/rails/rails/pull/60312) makes `restore!` of a `RestartParentTransaction` do nothing, since its parent restores the `BEGIN`.

### A query is sent again after `retry_deadline`

`before_60315`: the deadline was checked when a query failed, against the budget of that query. The reconnect that follows has a budget and a deadline of its own, and nobody looked at the query's deadline again before the query was sent the second time. A query that failed within the deadline, and a connect that failed once and backed off, added up to more than the deadline, and the query was sent after it.

The guide says a query is not retried once `retry_deadline` has passed since it was first tried. Before the fix the overrun was bounded: with a limit of three ticks, `DeadlineRespected` held.

**Fix.** [#60315](https://github.com/rails/rails/pull/60315) checks the query's budget again after the reconnect, in `with_raw_connection` and in `execute_intent`, and raises the error that led to the retry without sending the query.

In the model every retry follows a connection error and a reconnect, so its one frame for a query covers both paths: each checks the deadline after the reconnect, with nothing between that and the send. Retries without a reconnect, for deadlocks and lock timeouts, are not modelled, and the fix leaves them alone. `deadline` also checks the properties of `main` on the path that gives up a retry, which only a timed configuration reaches.

### A `SAVEPOINT` dropped during a restore leaves the block outside any transaction

`before_60319`, a hazard the model found in the design of #60298, #60301 and #60312:

1. The application is in three nested transactions, and the innermost block rolls back. That leaves a savepoint that is materialized and clean: committing the block would have dirtied it.
2. The connection is lost, and `reconnect!(restore_transactions: true)` restores.
3. `create_savepoint` sent the `SAVEPOINT` of the restore with the defaults of `query_command`, so it marked the current transaction, the savepoint's own, dirty. The server drops it.
4. The retry of `reconnect!` finds a dirty transaction, restores nothing, and returns with no transaction open.

What the application wrote next was committed at once, and a rollback of the blocks did not undo it.

**Fix.** [#60319](https://github.com/rails/rails/pull/60319) has `create_savepoint` call `materialize_transactions` and then send `SAVEPOINT` with `materialize_transactions: false`, so it no longer dirties the transaction. With three nested transactions a call nests seven frames deep, since the `SAVEPOINT` of a restore materializes first.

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

A restore needs no materializing: `restore!` runs over the stack from the outside in and sends the `BEGIN` or `SAVEPOINT` of each transaction that had one, and a transaction that had none stays for the next query. The model had checked this change as a design before it was written, and the fix is that design. It also held with `connection_retries: 2` and with `retry_deadline`, run once by hand with three nested transactions. #60330 adds three tests to `adapter_test.rb`.

**The designs it was chosen from.** Four other changes were checked on the code before #60330, with three nested transactions and every invariant. All four fail, and are kept for what they show:

| Design | Change | What it shows |
|---|---|---|
| `restore_guard_cleared` | the guard of #60330, but set to false afterwards | Why the guard has to put back the value it found. The first query of two nested transactions finds no connection. `materialize_transactions` sends `BEGIN`, which connects, and that `reconnect!` restores, though no transaction is materialized. The restore clears the guard that `materialize_transactions` had set, so the `create_savepoint` of the savepoint it materializes next materializes that savepoint itself: `SAVEPOINT` twice, and the same error |
| `clears_unmat` | `commit_transaction` and `rollback_transaction` work out `@has_unmaterialized_transactions` again after the pop | It closes the trace above, and leaves the one where the flag is not stale |
| `skips_restoring` | `materialize_transactions` skips a transaction that is `@restoring` | With a third transaction open and not materialized, the `create_savepoint` that restores the second one materializes the third, before the `SAVEPOINT` of the second is sent. `restore!` then finds the third materialized and restores it: its `SAVEPOINT` is sent twice, the first time out of order, and the server has one more savepoint than the adapter |
| `bare_savepoint` | `begin_savepoint_transaction` sends `SAVEPOINT` without `materialize_transactions`, and `create_savepoint` keeps it for direct calls, with `_lazy: false` | `begin_transaction(_lazy: false)` on a transaction that has no `BEGIN` yet sends `SAVEPOINT` outside any transaction. This is the design the model had passed before #60319 |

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

`before_60349_raises`: with a connection lost, the restore sent `BEGIN` and nothing for the savepoint, so the next `rollback_to_savepoint("first")` raised the same way.

In both cases the transaction itself was kept, and nothing was committed outside it: the application got an error, not a silent loss. The window was narrow. Any query after the `SAVEPOINT` dirties the transaction, as any before it does, so the savepoint had to be the first statement of the transaction, and the nested block or the lost connection had to come right after it.

**Fix.** [#60349](https://github.com/rails/rails/pull/60349) has `create_savepoint` be `query_command` with its defaults again, so it dirties the transaction. `begin_savepoint_transaction` sends the `SAVEPOINT` of a transaction block itself, as `create_savepoint` did since #60319: `materialize_transactions`, then `materialize_transactions: false`.

A dirty transaction is never restarted, so the nested block of the trace above nests a savepoint. It is never restored either, so a query that loses the connection raises and the application leaves its blocks. That is what every write does to a transaction. The savepoints of transaction blocks keep the fix of #60319: `before_60319` still fails only without it.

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
    Ad->>DB2: COMMIT
    Note over Ad,DB2: BROKEN before #60105: COMMIT succeeds, nothing is committed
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
    Note over Ad,DB: BROKEN before #60564: reconnect!, and the INSERT is committed at once on a connection no pool has
    Note over Ad,DB: since #60564 reconnect! raises ConnectionNotEstablished
```

The three configurations build on each other: `before_60564` has #60105 and #60562, `before_60562` has #60105, and `before_60105` has none of the three.

**What stays in the interrupt model.** The rest of what merged between `0ee00c2d630e` and `d02ce181e085` changes nothing this model can reach:

- #60105: `active?` and `skip_verification?` of `PostgreSQLAdapter` look at a query in progress, which only an interrupt leaves; change A cancels it before `ROLLBACK TO SAVEPOINT`; change D is in `ConnectionPool#reap`.
- #60545: `@begin_sent` is true only between a `BEGIN` and `@materialized = true`, or after them; a `BEGIN` that raised clears it. With no interrupt it says what `materialized?` says. A restore leaves it set on a transaction that is not materialized, and such a transaction is committed only after the reconnect that restores it.
- #60561: `query_in_progress?` is false without an interrupt.
- the masks of #60562 and #60564, `Thread.handle_interrupt`.

## Not modelled

- other threads on the connection's lock and the pool;
- `@unconfigured_connection`;
- `raw_connection` handed out (`@raw_connection_dirty`);
- a pinned connection and one of a `NullPool`, which `throw_away!` does not mark (#60564): they connect again, by design;
- `ConnectionFailed` and `ConnectionNotEstablished` as two errors: after a commit that raised with no connection left, the model allows both what `within_new_transaction` does for the one and for the other;
- `reset!`;
- `ROLLBACK` and `ROLLBACK TO SAVEPOINT` as queries that can fail, and `COMMIT` and `RELEASE SAVEPOINT` in the configurations without `CommitQueries`;
- `before_commit_records` and the other callbacks of a commit, and the `COMMIT` of SQLite, which is sent with `allow_retry: true` and `materialize_transactions: false`;
- a block that goes on after its transaction was dropped, which commits through the `TransactionManager` it began in;
- a checkout, which clears `@verified`, inside a transaction block where `COMMIT` is a query;
- the savepoint a `ROLLBACK TO SAVEPOINT` leaves on the server, and the restart of the parent when a nested transaction rolls back;
- the errors a query can be retried for without reconnecting: deadlocks, lock timeouts;
- exceptions that are not `StandardError`, such as a timeout, with what #60105, #60545 and #60561 do about a query one abandoned, and the interrupt masks of #60562 and #60564 (see [`active_record/interrupt`](../interrupt/README.md));
- the statement cache;
- more than one savepoint of the application, or one used from a nested block;
- an eager transaction that restarts a lazy savepoint;
- what the concrete adapters do differently: `reconnect` on PostgreSQL resets the connection in place.
