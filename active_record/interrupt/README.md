# `active_record/interrupt`

A query abandoned by an exception that is not a `StandardError`: `Timeout.timeout`, `Thread#raise`, a fiber scheduler's cancel, `Thread#kill`. The model covers `AbstractAdapter`, `PostgreSQLAdapter` and `ConnectionPool` as of rails/rails `640e7706a24`, together with the server's side of each connection.

[rails/rails#60066](https://github.com/rails/rails/issues/60066) is the bug. [#60105](https://github.com/rails/rails/pull/60105) (`c8d588726c5`, open) is the fix this model checks, without and with the `cancel` before `reset` and `close` that its review plans.

## Findings

#60105 closes its issue, outside a transaction block, in every interleaving the model has. The model shows what its reconnect leaves on the server, that the planned cancel bounds it, and the other findings below. Nothing here is merged, so nothing is a replay yet.

| Finding | Configuration | Where | Change the model holds with | Ruby test |
|---|---|---|---|---|
| The next use of the connection, and a checkout behind its maintenance, wait for the abandoned statement (#60066) | `main_waits`, `pool_main_starved` | main | #60105 | `abandoned_query_test.rb` |
| Inside a transaction block, after a rescued timeout, the next statement waits for the abandoned one | `main_waits_in_tx`, `with_60105_waits_in_tx`, `fixed_waits_in_tx` | main, and with every change | none | |
| Each reconnect leaves the statement running on a backend nobody owns, with its lock | `with_60105_orphan`, `with_60105_backends`, `with_60105_orphan_lock` | #60105; main once `flush` closes the connection | the planned cancel, for the number of backends and the lock; `with_cancel_orphan` still fails | `abandoned_query_test.rb` |
| A block with `requires_new: true` that timed out is committed | `with_60105_savepoint` | #60105 | A | `interrupted_transaction_test.rb` |
| A transaction block returns and nothing is committed | `with_60105_commit_elsewhere`, `with_60105_commit_lost`, `main_lost_connection` | #60105; main after a lost connection | B | `interrupted_transaction_test.rb` |
| An interrupt between `BEGIN` and `@materialized = true` leaves the transaction open | `main_begin` | main and #60105 | C | `interrupted_transaction_test.rb` |
| `reap` drops a connection with its socket open | `with_60105_leak` | #60105 | D | `abandoned_query_test.rb` |
| A block that rescues an interrupted connect goes on outside any transaction | `main_lost_transactions`, `fixed_lost_transactions` | main, and with every change | none | `interrupted_transaction_test.rb` |
| A connection thrown away by an inner block is connected again by the outer rollback | `fixed_two_interrupts_leak`, `fixed_lost_connection_leak` | main, and with every change | none | `interrupted_transaction_test.rb` |
| A cancel in `disconnect!` holds the pool's monitor against a server that does not answer | `stalled_with_cancel_disconnect` | the planned cancel | the cancel in `reconnect` only, which leaves the orphan | `stalled_server_test.rb` |

Changes A to D are in `changes.diff`, against `c8d588726c5`. None is in rails/rails.

## The model

It is a module of its own. `Pool.tla` has no adapter, and `Adapter.tla` has one thread and no server, so neither can say "the server still runs it", and adding backends to either would touch every action of theirs. This one has a little of each: a pool that is a set of connections with an owner each, the adapter's flags and transactions, and the server's backends.

A backend goes on running a statement, in its transaction and with its lock, until the statement ends or is cancelled. Closing or resetting the socket ends only a backend that is between statements.

One step is one half of a round trip (a statement sent, its result read), a cancel request, a connect, or the Ruby between two of them that sets a flag another step reads. An interrupt may arrive before any step of a client that holds a connection: in `with_raw_connection`, in `verify!`, in `reconnect!`, in a rollback, in `disconnect!`. `Unwind` does for each frame what its `rescue` and `ensure` clauses do; a kill runs the `ensure` clauses only. Timeouts have no clock.

The pool and adapter models keep their pins: nothing they model changed up to `640e7706a24`.

### Actions

| Model action | Ruby |
|---|---|
| `QStart`, `QReady`, `QReady2` | `#with_raw_connection` and `#execute_intent`: `materialize_transactions`, `#ensure_connection_ready`, `#reconnect_can_restore_state?` and `#skip_verification?`, with the override of #60105 |
| `QSend`, `QWait` | `perform_query`: `discard_results`, which waits for a command in progress, and `send_query`; then `get_result`, `verified!`, `downgrade_connection_after_error` and `dirty_current_transaction`. No retry: `connection_retries` is left to `Adapter.tla` |
| `MLoop`, `MSet` | `materialize_transactions`: `BEGIN` or `SAVEPOINT`, and after it `@materialized = true`, a step of its own |
| `Active`, `Pong` | `PostgreSQLAdapter#active?`: `query ";"`, or false at once with #60105 while `PQTRANS_ACTIVE` |
| `VStart`, `VCheck`, `VEnd` | `#verify!` and `#connect!` |
| `RStart`, `CancelStep`, `RReset`, `RConfigure`, `RRestore`, `RLoop`, `RSet`, `RFinish` | `#reconnect!`: the `ConnectionFailed` of #60351, the planned cancel, `PG::Connection#reset`, `configure_connection` with one query, and `restore_transactions` |
| `DStart`, `CancelStep`, `DClose` | `#disconnect!`: the flags, the planned cancel, `PG::Connection#close` |
| `RbInStart`, `RbInCheck`, `RbInPop` | `rollback_transaction` of a savepoint: `rollback_to_savepoint(name) if active?` |
| `RbOutStart`, `RbOutPop` | `RealTransaction#rollback`: `cancel_any_running_query` and `ROLLBACK`, if `materialized?` |
| `Body`, `Tx1` to `Tx5`, `In1` to `In3` | a request: one statement, or a transaction block with a statement, maybe a block with `requires_new: true` and a statement, maybe another statement, and `commit_transaction` |
| `AppRaise`, `AfterRollback` | `within_new_transaction`: its `rescue Exception`, its `ensure` for a thread being killed, `throw_away!`, and an application that rescues the exception inside the block and goes on |
| `Checkout`, `BgWait`, `Release` | `#checkout` (`clean!`, `try_to_queue_for_background_connection`) and `#checkin` |
| `Preconnect`, `KeepAlive`, `Return`, `Reap`, `Reap2`, `Flush`, `Dropped` | the reaper: `#preconnect`, `#keep_alive`, `#reap` with `reset!`, `#flush` |
| `ServerLock`, `ServerFinish`, `ServerKill`, `Stall` | the server: a write takes the row's lock, a statement ends, a backend is terminated, and the server stops answering new connections and cancel requests |

### Properties

| Property | Meaning |
|---|---|
| `NoWaitOutsideTx`, `NoWaitInTx` | nothing waits for an abandoned statement to end, outside a transaction block and inside one |
| `NoCheckoutBehindAbandoned`, `NoCheckoutBehindStall` | no checkout waits, in a pool that has room, for a connection whose maintenance waits for an abandoned statement, or for a server that does not answer |
| `DisconnectNeverWaits` | `disconnect!` never waits for the server |
| `NoOrphan`, `BackendsBounded` | the server runs no statement of the application for a client that is gone, and has no more backends than the pool has connections |
| `OrphanNeverBlocks` | no statement waits for a lock such a backend holds |
| `CommitReachesTransaction` | the `COMMIT` of a transaction that sent statements goes to the connection that has it, never to a new one |
| `CommitMeansCommitted` | when a transaction block returns, what it wrote is committed, unless the application rescued a `StandardError` inside it |
| `RolledBackStaysOut` | what a block that raised wrote is never committed |
| `NoStrayTransaction`, `NoAutocommit` | a statement outside any transaction block runs outside any transaction, and one inside a block runs in one |
| `NoLeakedSocket` | no connection is dropped with its socket open to a backend that has not ended |
| `HolderOwns` | only the thread that owns a connection runs anything on it |

## Configurations

Unless the row says otherwise, a configuration has one client, one connection, one interrupt or kill, and the four kinds of maintenance. The application may rescue the interrupt inside a transaction block, but not, unless the row says so, the one that left a reconnect which then called `disconnect!`.

The `pool_` and `stalled_` configurations have two clients and two connections, one client that only checks out and in, a request that is one read, an interrupt and no kill, and `preconnect`, `keep_alive` and `flush` without `reap`.

Every configuration was checked with TLC and with manyan, with the same result and, where it holds, the same number of states.

### Current main (`640e7706a24`)

| Configuration | Meaning | Result |
|---|---|---|
| `main` | `CommitReachesTransaction`, `CommitMeansCommitted`, `RolledBackStaysOut`, `NoLeakedSocket`, `NoAutocommit`, `HolderOwns` | holds, 44,949 states |
| `main_waits`, `main_waits_in_tx`, `pool_main_starved` | the same, #60066 | `NoWaitOutsideTx`, `NoWaitInTx` and `NoCheckoutBehindAbandoned` violated in 27, 35 and 29 states |
| `main_orphan`, `main_backends`, `main_orphan_lock` | the same: `flush` closes an idle connection whose statement runs | `NoOrphan`, `BackendsBounded` and `OrphanNeverBlocks` violated in 31, 42 and 55 states |
| `main_begin` | the same | `NoStrayTransaction` violated in 44 states |
| `main_lost_transactions` | the application may also rescue the interrupt of a reconnect that failed | `NoAutocommit` violated in 40 states |
| `main_lost_connection` | no interrupt: the server ends one backend, and the application may rescue a `StandardError` | `CommitReachesTransaction` violated in 60 states |
| `stalled_main` | the server may stop answering | `NoCheckoutBehindStall` violated in 12 states: [rails/rails#58990](https://github.com/rails/rails/issues/58990) |

### With #60105

| Configuration | Meaning | Result |
|---|---|---|
| `with_60105`, `pool_with_60105` | `NoWaitOutsideTx`, `NoCheckoutBehindAbandoned`, `HolderOwns`, and with one client `NoAutocommit` | hold, 63,109 and 2,469,769 states |
| `with_60105_orphan`, `with_60105_backends`, `with_60105_orphan_lock`, `pool_with_60105_backends` | each reconnect leaves the statement running | violated in 29, 34, 50 and 45 states |
| `with_60105_savepoint`, `with_60105_commit_elsewhere`, `with_60105_commit_lost`, `with_60105_begin`, `with_60105_leak`, `with_60105_waits_in_tx` | the findings below | `RolledBackStaysOut`, `CommitReachesTransaction`, `CommitMeansCommitted`, `NoStrayTransaction`, `NoLeakedSocket` and `NoWaitInTx` violated in 75, 63, 72, 44, 25 and 43 states |

### With #60105 and the planned cancel

| Configuration | Meaning | Result |
|---|---|---|
| `with_cancel`, `pool_with_cancel` | the properties of `with_60105`, and `BackendsBounded` and `OrphanNeverBlocks`; with two clients `NoOrphan` too, since they have no `reap` | hold, 29,749 and 847,635 states |
| `with_cancel_orphan`, `with_cancel_leak`, `with_cancel_savepoint`, `with_cancel_commit_elsewhere`, `with_cancel_commit_lost`, `with_cancel_begin`, `with_cancel_waits_in_tx` | the same | still violated, in 29, 25, 75, 63, 72, 44 and 43 states |
| `stalled_with_cancel`, `stalled_with_cancel_disconnect` | the same, and the server may stop answering | `NoCheckoutBehindStall` and `DisconnectNeverWaits` violated in 12 and 30 states |
| `stalled_cancel_on_reconnect` | the cancel in `reconnect` only, and the server may stop answering | `DisconnectNeverWaits` holds, 4,817,154 states |

### With changes A to D

| Configuration | Meaning | Result |
|---|---|---|
| `fixed` | #60105, the cancel and the four changes: every property but `NoWaitInTx` | holds, 23,446 states |
| `fixed_lost_connection`, `fixed_two_interrupts` | the same where the server ends a backend and the application may rescue a `StandardError`, and with two interrupts: every property but `NoWaitInTx` and `NoLeakedSocket` | hold, 85,597 and 106,542 states |
| `fixed_waits_in_tx`, `fixed_lost_connection_leak`, `fixed_two_interrupts_leak` | what the changes leave | `NoWaitInTx` and `NoLeakedSocket` violated in 43, 81 and 49 states |
| `fixed_lost_transactions` | as `main_lost_transactions`, with every change | `NoAutocommit` violated in 40 states |
| `cancel_on_reconnect_orphan` | `fixed` with the cancel in `reconnect` only | `NoOrphan` violated in 31 states |
| `without_a`, `without_b`, `without_c`, `without_d` | `fixed` without one of the four | `RolledBackStaysOut`, `CommitReachesTransaction`, `NoStrayTransaction` and `NoLeakedSocket` violated in 69, 63, 44 and 25 states |

### `Mysql2Adapter` and `TrilogyAdapter`

| Configuration | Meaning | Result |
|---|---|---|
| `mysql` | the two adapters as the request describes them: `NoWaitOutsideTx`, `NoWaitInTx`, `RolledBackStaysOut` and the checkouts | hold, 91,556 states |
| `mysql_orphan`, `mysql_backends`, `mysql_orphan_lock`, `mysql_commit_elsewhere`, `mysql_commit_lost`, `mysql_begin`, `mysql_leak` | the same | violated, as `with_60105` |

## What #60105 fixes, and what the cancel adds

**What it fixes.** On main the next use of the connection waits in `active?` or in `discard_results` for the abandoned statement (`main_waits`), and a checkout queues behind the `preconnect` that waits there (`pool_main_starved`). With #60105 neither happens, in every interleaving of `with_60105` and `pool_with_60105`.

Not in the model: with a pinned connection `checkout` calls `verify` inside the pool's monitor, so on main every user of the pool waits, `pool.stat` included. #60105 fixes that too (`abandoned_query_test.rb`).

**What it leaves on the server.** #60105 reconnects with `PG::Connection#reset`, which closes the socket and leaves the statement running. That is one orphaned backend for each timeout (`with_60105_backends`), whose lock the next statement waits for (`with_60105_orphan_lock`), and whose write lands after a later one. On main that needs `flush` to close the idle connection first.

**What the cancel adds.** The cancel bounds the backends and keeps the lock from outliving the connection (`with_cancel`). That is for a cancel that reaches the server and takes effect before the socket is closed, which is all the model has. `PG::Connection#cancel` returns an error message when the request fails and raises nothing, and the server may get to it late: then the statement runs on, as without it.

**What the cancel costs.** In `disconnect!` the cancel is a round trip to the server. `ConnectionPool#disconnect` calls `disconnect!` inside the pool's monitor, and `attempt_configure_connection` calls it in a `rescue Exception`. Against a server that accepts nothing, the cancel holds the monitor for `connect_timeout`, which libpq does not bound by default (`stalled_with_cancel_disconnect`, `stalled_server_test.rb`). In `reconnect` it costs nothing new, since the `reset` after it waits for the same server.

## Open findings

### A block with `requires_new: true` that timed out is committed (with #60105)

`with_60105_savepoint`: the application gives the inner block a timeout, rescues it and goes on with the outer transaction. `SavepointTransaction#rollback` is `rollback_to_savepoint(name) if active?`. With #60105 `active?` is false while the statement runs, so no `ROLLBACK TO SAVEPOINT` is sent, the statement ends, and the outer `COMMIT` commits what the block that raised wrote, the interrupted statement included. On main `active?` waits for the statement and the rollback is sent.

**Change A.** `PostgreSQLAdapter#rollback_savepoint_transaction` calls `cancel_any_running_query` and `discard_results` first, as `exec_rollback_db_transaction` cancels.

### A transaction block returns and nothing is committed

`with_60105_commit_elsewhere`, `with_60105_commit_lost`: the application rescues the timeout of a statement inside a transaction block, and the block returns. `commit_transaction` pops the transaction before it sends `COMMIT`, so `reconnect_can_restore_state?` sees an empty stack and is true. With #60105 `skip_verification?` is then false, `verify!` reconnects, and `COMMIT` goes to a connection that has no transaction and succeeds. The block returns, and the transaction is left on the orphaned backend, which rolls back when its statement ends.

`main_lost_connection` is the same on main without an interrupt: the server ends the connection, the application rescues `ConnectionFailed` from its next statement, and `COMMIT` reconnects (`@needs_reconnect`) and returns. Since #60351 `verify!` refuses to reconnect inside a dirty transaction; the `COMMIT` is past that check by one `@stack.pop`.

**Change B.** `TransactionManager#restorable?` is false while `commit_transaction` commits a transaction that is dirty, so the `COMMIT` goes to the old connection and raises.

### An interrupt between `BEGIN` and `@materialized = true` leaves the transaction open

`main_begin`, on main and with #60105: `RealTransaction#materialize!` sends `BEGIN` and then sets `@materialized`. An interrupt between the two, or while the reply is on its way on main, leaves a transaction on the server that `rollback` skips, since it is not `materialized?`. The connection goes back to the pool inside a transaction: the next request's statements run in it and are never committed, and its locks stay until something resets the connection.

**Change C.** `materialize!` records that its `BEGIN` was sent, clears that when `BEGIN` raises a `StandardError` (`Unwind` of `mat`), and `rollback` and `commit` send their statement when either flag is set.

### `reap` drops a connection with its socket open (with #60105)

`with_60105_leak`: a thread that leased a connection is killed while the server runs its statement. `reap` removes the connection when `active?` is false, on the assumption that it is dead, and with #60105 `active?` is false for a live one. Nothing closes the socket until the garbage collector finds it, and nothing cancels the statement.

**Change D.** `reap` calls `disconnect!` on a connection it removes.

### A block that rescues an interrupted connect goes on outside any transaction

`main_lost_transactions`, on main and with every change here: the interrupt arrives while `reconnect!` configures the connection for the first `BEGIN` of a block. The `rescue Exception` of `attempt_configure_connection` calls `disconnect!`, whose `reset_transaction` replaces the `TransactionManager`. An application that rescues the interrupt inside the block goes on with an adapter that has no transaction: its next statement is committed at once, and a rollback of the block undoes nothing (`test_a_block_that_rescues_an_interrupted_connect_stays_in_its_transaction`).

No change was designed for it. #60301 keeps the transactions across a retry of `reconnect!`, and the `disconnect!` after it drops them.

### A connection thrown away by an inner block is connected again

`fixed_two_interrupts_leak`, `fixed_lost_connection_leak`, on main too: the rollback of an inner block raises, so `throw_away!` removes the connection from the pool and closes it. The exception goes on to the outer block, whose `ROLLBACK` connects the connection again, since the new `TransactionManager` is empty and so restorable. The pool does not have the connection any more, and nothing closes that socket (`test_a_connection_thrown_away_by_an_inner_block_is_not_connected_again`).

An interrupt inside `throw_away!`, between `pool.remove` and `close`, does the same. No change was designed for it.

### What the four changes leave inside a transaction

`fixed_waits_in_tx`: inside a transaction, after a rescued timeout, the next statement waits for the abandoned one, as on main. It cannot reconnect, and a cancel would abort the transaction.

With change B the block then commits what it wrote, the abandoned statement included, if that statement succeeds. If it fails, PostgreSQL has aborted the transaction and answers the `COMMIT` with a rollback: the block returns and nothing is committed, as after any `StandardError` rescued inside a block. `CommitMeansCommitted` does not cover that: in the model an abandoned write fails only in a transaction that was aborted already.

## `Mysql2Adapter` and `TrilogyAdapter`

`mysql` takes the request's description of the two adapters as given: `active?` is false at once on a connection with a statement in flight, and nothing waits. Everything that follows from "`active?` is false on a live connection" carries over: the orphans, the `COMMIT` on a new connection, the open socket after `reap`, and `mysql_begin` too.

`RolledBackStaysOut` holds only because the model has a statement on such a connection raise. None of it was run against a MySQL server.

## The Ruby tests

`abandoned_query_test.rb`, `interrupted_transaction_test.rb` and `stalled_server_test.rb` run against a real PostgreSQL server, named by libpq's environment, with `postgresql_helper.rb`.

Give them a server nothing else uses: they drop and create a table, terminate their own backends, and `stalled_server_test.rb` stops the whole server with `SIGSTOP` for a moment.

They assert what should hold, so they fail where the finding exists:

| Test | `640e7706a24` | #60105 | with the cancel | with A to D |
|---|---|---|---|---|
| the next query, the preconnect, the pinned checkout | fail | pass | pass | pass |
| `flush` leaves the query running | fails | fails | passes | passes |
| backends after three timeouts, the abandoned `UPDATE` that lands last | pass | fail | pass | pass |
| `reap` and the open socket | fails (it waits) | fails | fails | passes |
| the savepoint block committed, the block that returns uncommitted | pass | fail | fail | pass |
| the connection lost inside a transaction | fails | fails | fails | passes |
| the interrupt after `BEGIN` | fails | fails | fails | passes |
| the interrupt during `BEGIN` | fails | passes | passes | passes |
| the rescued interrupt of a connect, the connection thrown away and connected again | fail | fail | fail | fail |
| a checkout behind a preconnect the server does not answer | fails | fails | fails | fails |
| `disconnect!` and the cancel the server does not answer | passes | passes | fails | fails |

Each column was run three times. The last two columns are #60105 with the cancel, and with the four changes, applied to a clone by hand (`changes.diff`). Rails' own tests were not run on them, only the tests of this repository for the pool and the adapter, which pass.

## Not modelled

- a cancel that fails or comes late, one that arrives once the statement has ended, and one that is itself interrupted halfway (the step before it and the step after it are);
- an abandoned statement that fails by itself, as with a duplicate key;
- a checkout that connects a replacement while `flush` or `reap` still holds the connection it removed: the model keeps that slot until the socket is closed, so `BackendsBounded` does not count the overlap;
- which connections `preconnect` and `keep_alive` may pick (`allow_preconnect`, the age of `@last_activity`): here any idle one;
- `begin_transaction(_lazy: false)`, a transaction that restarts its parent, and more than two levels;
- `with_raw_connection` where it differs from a `QueryIntent`: its `ensure` dirties the transaction on a kill too;
- `connection_retries` and `retry_deadline`, which are in [`Adapter.tla`](../adapter/README.md): an interrupt does not go through `attempt_retry`;
- the pinned connection and `lock_thread`, and the group operations;
- a fiber scheduler;
- `raw_connection` used directly, and the pipeline of async queries;
- `reset!` as more than its effect;
- a server that stops answering and comes back.
