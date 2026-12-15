# `active_record/interrupt`

A query abandoned by an exception that is not a `StandardError`: `Timeout.timeout`, `Thread#raise`, a fiber scheduler's cancel, `Thread#kill`. The model covers `AbstractAdapter`, `PostgreSQLAdapter` and `ConnectionPool` as of rails/rails `bd1d29a32690`, together with the server's side of each connection.

[rails/rails#60066](https://github.com/rails/rails/issues/60066) is the bug. [#60105](https://github.com/rails/rails/pull/60105) fixes it, and merged as `bd1d29a32690` with three changes this model was used to design (A, B and D below). [#60545](https://github.com/rails/rails/pull/60545) (`c3391d45383d`, open) is the fourth, C.

## Findings

#60105 closes its issue, outside a transaction block, in every interleaving the model has. The first commit of the pull request alone had three regressions; it merged with a change for each, and each is a replay here.

| Finding | Configuration | Where | Fix, or the change the model holds with | Ruby test |
|---|---|---|---|---|
| The next use of the connection, and a checkout behind its maintenance, wait for the abandoned statement (#60066) | `before_60105`, `before_60105_starved` | fixed | #60105 | `abandoned_query_test.rb` |
| A block with `requires_new: true` that timed out is committed | `before_60105_savepoint` | fixed before it merged | A, in #60105 | `interrupted_transaction_test.rb` |
| A transaction block returns and nothing is committed | `before_60105_commit_elsewhere`, `before_60105_commit_lost`, `before_60105_lost_connection` | fixed; the last was on main before #60105, after a lost connection | B, in #60105 | `interrupted_transaction_test.rb` |
| `reap` drops a connection with its socket open | `before_60105_leak` | fixed before it merged | D, in #60105 | `abandoned_query_test.rb` |
| Each reconnect leaves the statement running on a backend nobody owns, with its lock | `main_orphan`, `main_backends`, `main_orphan_lock`, `pool_main_backends`, and the three `main_no_flush_*` | main; before #60105 only once `flush` closed the connection | a cancel before `reset` and `close`, which is left out of Rails | `abandoned_query_test.rb` |
| A second interrupt keeps the transaction clean, and its `COMMIT` reconnects | `main_two_interrupts_commit` | main, since #60105 | `commit_in_flight`, in `designs.diff` | `interrupted_transaction_test.rb` |
| An interrupt between `BEGIN` and `@materialized = true` leaves the transaction open | `main_begin` | main | C, which is #60545 | `interrupted_transaction_test.rb` |
| A block that rescues a failed connect goes on outside any transaction | `main_lost_transactions`, `main_failed_connect` | main | `keep_transactions`, in `designs.diff` | `interrupted_transaction_test.rb` |
| A connection that was thrown away is connected again by the outer rollback | `main_leak` | main | `thrown_away`, in `designs.diff` | `interrupted_transaction_test.rb` |
| Inside a transaction block, after a rescued timeout, the next statement waits for the abandoned one | `main_waits_in_tx`, `fixed_waits_in_tx` | main, and with every change | none | |
| A checkout waits behind a `preconnect` that the server does not answer ([#58990](https://github.com/rails/rails/issues/58990)) | `stalled_main` | main | none here | `stalled_server_test.rb` |

`designs.diff` is against `bd1d29a32690`. Nothing in it is in a pull request.

## The model

It is a module of its own. `Pool.tla` has no adapter, and `Adapter.tla` has one thread and no server, so neither can say "the server still runs it", and adding backends to either would touch every action of theirs. This one has a little of each: a pool that is a set of connections with an owner each, the adapter's flags and transactions, and the server's backends.

A backend goes on running a statement, in its transaction and with its lock, until the statement ends or is cancelled. Closing or resetting the socket ends only a backend that is between statements.

One step is one half of a round trip (a statement sent, its result read), a cancel request, a connect, or the Ruby between two of them that sets a flag another step reads. An interrupt may arrive before any step of a client that holds a connection: in `with_raw_connection`, in `verify!`, in `reconnect!`, in a rollback, in `disconnect!`, in `throw_away!`.

`Unwind` does for each frame what its `rescue` and `ensure` clauses do; a kill runs the `ensure` clauses only. A `rescue` clause that has more than one step is steps here too, so an interrupt can arrive inside it: the one of `perform_sync_attempt` before it dirties the transaction, and the `disconnect!` that `attempt_configure_connection` calls from its own. Timeouts have no clock.

The pool and adapter models keep their pins: nothing they model changed up to `bd1d29a32690`.

### Switches

| Switch | Ruby |
|---|---|
| `Fix60105` | #60105: `PostgreSQLAdapter#active?` is false while libpq has a command in progress, and `skip_verification?` is false then when the connection can be restored |
| `FixA` | #60105: `rollback_savepoint_transaction` cancels the statement in flight and reads its result before it asks `active?` |
| `FixB` | `"dirty"`, #60105: the `COMMIT` of a transaction that is `dirty?` never reconnects. `"in_flight"`, a design: nor that of a materialized one while a command is in progress. `"materialized"`: nor that of any materialized one |
| `FixC` | #60545: a `RealTransaction` whose `BEGIN` was sent is committed or rolled back, whether or not `@materialized` was set |
| `FixD` | #60105: `reap` calls `disconnect!` on the connection it removes |
| `FixE` | a design: a `reconnect!(restore_transactions: true)` that fails puts the `TransactionManager` back and sets `@needs_reconnect`. `"masked"` defers interrupts while it does, `"unmasked"` does not |
| `FixF` | a design: `throw_away!` marks the adapter, and `reconnect!` refuses a marked one. `"masked"` defers interrupts for all of `throw_away!`; `"thrown"` and `"closed"` are two orders of its steps without that; `"invalidate"` has no mark |
| `Cancel`, `CancelBounded`, `CancelLate` | the cancel #60105 had at `6ad658931228`: in `reconnect` and `disconnect!`, in `reconnect` only, nowhere, or skipped in the rollbacks too; with a deadline or blocking; and one that may give up on a server that answers late |
| `Mysql` | `Mysql2Adapter` and `TrilogyAdapter`, as the request describes them |

### Actions

| Model action | Ruby |
|---|---|
| `QStart`, `QReady`, `QReady2` | `#with_raw_connection` and `#execute_intent`: `materialize_transactions`, `#ensure_connection_ready`, `#reconnect_can_restore_state?` and `#skip_verification?`, with the override of #60105 |
| `QSend`, `QWait`, `QRescued` | `perform_query`: `discard_results`, which waits for a command in progress, and `send_query`; then `get_result`, `verified!`, `downgrade_connection_after_error` and `dirty_current_transaction`, which the `rescue Exception` of `perform_sync_attempt` reaches in a step of its own. No retry: `connection_retries` is left to `Adapter.tla` |
| `MLoop`, `MSet` | `materialize_transactions`: `BEGIN` or `SAVEPOINT`, and after it `@materialized = true`, a step of its own |
| `Active`, `Pong` | `PostgreSQLAdapter#active?`: `query ";"`, or false at once with #60105 while `PQTRANS_ACTIVE` |
| `VStart`, `VCheck`, `VEnd` | `#verify!` and `#connect!` |
| `RStart`, `CancelStep`, `RReset`, `RConfigure`, `RConfigured`, `RRestore`, `RLoop`, `RSet`, `RFinish` | `#reconnect!`: the `ConnectionFailed` of #60351, `cancel_query`, `PG::Connection#reset`, `configure_connection` with one query, and `restore_transactions` |
| `RRescued`, `REnsure` | the `rescue Exception` of `attempt_configure_connection` once its `disconnect!` returned, and the rescue of `FixE` |
| `CancelStep`, `DFlags`, `DClose` | `#disconnect!`: `cancel_query`, the flags and `reset_transaction`, `PG::Connection#close` |
| `TaStart`, `TaRemove`, `TaMark`, `TaEnd` | `#throw_away!`: `pool.remove`, the mark of `FixF`, `disconnect!` |
| `RbInStart`, `RbInDrain`, `RbInCheck`, `RbInPop` | `rollback_transaction` of a savepoint: `cancel_any_running_query` and `discard_results`, then `rollback_to_savepoint(name) if active?` |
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
| `DisconnectNeverWaits` | `disconnect!` never waits for the server without a bound. A cancel with a deadline waits that long at most, and is not counted |
| `NoOrphan`, `BackendsBounded` | the server runs no statement of the application for a client that is gone, and has no more backends than the pool has connections |
| `OrphanNeverBlocks` | no statement waits for a lock such a backend holds |
| `CommitReachesTransaction` | the `COMMIT` of a transaction that sent statements goes to the connection that has it, never to a new one |
| `CommitMeansCommitted` | when a transaction block returns, what it wrote is committed, unless the application rescued a `StandardError` inside it |
| `RolledBackStaysOut` | what a block that raised wrote is never committed |
| `NoStrayTransaction`, `NoAutocommit` | a statement outside any transaction block runs outside any transaction, and one inside a block runs in one |
| `NoLeakedSocket` | no connection is dropped with its socket open to a backend that has not ended |
| `ThrownAwayIsRemoved` | the pool has no connection that refuses to connect (`FixF`) |
| `HolderOwns` | only the thread that owns a connection runs anything on it |

## Configurations

Unless the row says otherwise, a configuration has one client, one connection, one interrupt or kill, and the four kinds of maintenance. The application may rescue the interrupt inside a transaction block, but not, unless the row says so, the one that left a reconnect which then called `disconnect!`, nor the one of a block that threw the connection away.

The `pool_` and `stalled_` configurations have two clients and two connections, one client that only checks out and in, a request that is one read, an interrupt and no kill, and `preconnect`, `keep_alive` and `flush` without `reap`.

Every configuration was checked with TLC and with manyan, with the same result and, where it holds, the same number of states.

### Current main (`bd1d29a32690`)

| Configuration | Meaning | Result |
|---|---|---|
| `main` | `NoWaitOutsideTx`, `CommitReachesTransaction`, `CommitMeansCommitted`, `RolledBackStaysOut`, `NoLeakedSocket`, `NoAutocommit`, `HolderOwns` and the three of checkouts and `disconnect!` | holds, 50,853 states |
| `main_two_interrupts`, `main_lost_connection` | two interrupts; and a backend the server ends, where the application may rescue a `StandardError`: those but `NoLeakedSocket`, and with two interrupts but `CommitReachesTransaction` | hold, 732,563 and 214,228 states |
| `pool_main`, `pool_stalled_main` | two clients, and a server that may stop answering: `NoWaitOutsideTx`, `NoCheckoutBehindAbandoned`, `HolderOwns`, `DisconnectNeverWaits` | hold, 2,670,633 and 5,341,266 states |

### Open on main

| Configuration | Meaning | Result |
|---|---|---|
| `main_orphan`, `main_backends`, `main_orphan_lock`, `pool_main_backends` | each reconnect leaves the statement running | `NoOrphan`, `BackendsBounded`, `OrphanNeverBlocks` and `BackendsBounded` violated in 32, 36, 53 and 47 states |
| `main_no_flush_orphan`, `main_no_flush_backends`, `main_no_flush_orphan_lock` | the same without `flush` | violated in 33, 36 and 53 states |
| `main_two_interrupts_commit` | a second interrupt inside the rescue that dirties the transaction | `CommitReachesTransaction` violated in 67 states |
| `main_begin` | an interrupt after `BEGIN` | `NoStrayTransaction` violated in 45 states |
| `main_lost_transactions`, `main_failed_connect` | the application may rescue the interrupt of a reconnect that failed; and no interrupt: the server ends the connection being configured, and the application rescues the error | `NoAutocommit` violated in 46 and 53 states |
| `main_leak` | two interrupts | `NoLeakedSocket` violated in 52 states |
| `main_waits_in_tx` | a rescued timeout inside a transaction | `NoWaitInTx` violated in 45 states |
| `stalled_main` | the server may stop answering | `NoCheckoutBehindStall` violated in 12 states |

### Replays

| Configuration | Meaning | Result |
|---|---|---|
| `before_60105`, `before_60105_starved` | #60105 and its three changes off | `NoWaitOutsideTx` and `NoCheckoutBehindAbandoned` violated in 28 and 31 states |
| `before_60105_lost_connection` | the same, no interrupt: the server ends one backend, and the application may rescue a `StandardError` | `CommitReachesTransaction` violated in 63 states |
| `before_60105_savepoint` | main without A | `RolledBackStaysOut` violated in 71 states |
| `before_60105_commit_elsewhere`, `before_60105_commit_lost` | main without B | `CommitReachesTransaction` and `CommitMeansCommitted` violated in 66 and 75 states |
| `before_60105_leak` | main without D | `NoLeakedSocket` violated in 25 states |
| `before_60105_no_flush`, `before_60105_two_interrupts_commit` | where main is now worse: before #60105, no orphan without `flush`, and a `COMMIT` that waits instead of reconnecting | hold, 25,708 and 653,823 states |

### With #60545

| Configuration | Meaning | Result |
|---|---|---|
| `with_60545`, `with_60545_two_interrupts`, `with_60545_lost_connection` | C: the properties of `main`, `main_two_interrupts` and `main_lost_connection`, and `NoStrayTransaction` | hold, 46,112, 629,301 and 202,851 states |
| `fixed_three_interrupts_begin` | three interrupts | `NoStrayTransaction` violated in 49 states |

### The designs

| Configuration | Meaning | Result |
|---|---|---|
| `commit_in_flight`, `commit_in_flight_two_interrupts`, `commit_in_flight_lost_connection`, `commit_in_flight_with_60545` | `FixB = "in_flight"` on main, as `main`, `main_two_interrupts` with `CommitReachesTransaction`, `main_lost_connection`, and with C | hold, 50,853, 723,081, 214,228 and 619,819 states |
| `commit_materialized_two_interrupts` | `FixB = "materialized"`, the wider shape | holds, 723,071 states |
| `keep_transactions`, `keep_transactions_two_interrupts`, `keep_transactions_lost_connection`, `keep_transactions_four_interrupts` | `FixE` on `fixed`, where the application may rescue the interrupt of a failed reconnect; `NoAutocommit` and `NoStrayTransaction` with four interrupts | hold, 24,730, 128,236, 100,653 and 201,267 states |
| `keep_transactions_failed_connect` | `FixE` on `main_failed_connect` | holds, 9,994 states |
| `keep_transactions_unmasked`, `keep_transactions_thrown` | `FixE` without the mask; and where the application also rescues around a block that threw the connection away | `NoAutocommit` violated in 48 and 82 states |
| `fixed_lost_transactions`, `fixed_thrown` | `fixed` without `FixE`, as `main_lost_transactions`; and without `FixF`, an application that rescues around a block that threw the connection away | `NoAutocommit` violated in 46 and 82 states |
| `thrown_away`, `thrown_away_two_interrupts`, `thrown_away_lost_connection`, `thrown_away_three_faults`, `thrown_away_three_interrupts` | `FixF` on `fixed`: every property, `NoLeakedSocket` and `ThrownAwayIsRemoved` with up to three interrupts | hold, 24,501, 122,713, 96,121, 428,362 and 438,173 states |
| `thrown_away_remove_first`, `thrown_away_mark_last`, `thrown_away_invalidate_only` | three shapes of `FixF` that do not hold | `NoLeakedSocket` violated in 52, 88 and 52 states |
| `fixed_two_interrupts_leak`, `fixed_lost_connection_leak` | `fixed` without `FixF` | `NoLeakedSocket` violated in 52 and 87 states |
| `fixed_all`, `fixed_all_two_interrupts`, `with_60545_designs` | `FixE` and `FixF` on `fixed`, and all three designs on main with C, where the application may rescue everything | hold, 97,045, 124,684 and 626,381 states |

### The cancel that is left out

`fixed` is #60105 at `6ad658931228`: A to D and a cancel in `reconnect` and `disconnect!`, with a deadline.

| Configuration | Meaning | Result |
|---|---|---|
| `fixed`, `fixed_blocking_cancel`, `pool_fixed` | the cancel, bounded or blocking, on a server that answers: every property but `NoWaitInTx` | hold, 24,501, 24,501 and 939,605 states |
| `fixed_two_interrupts`, `fixed_lost_connection` | the same with two interrupts, and with a backend the server ends: every property but `NoWaitInTx` and `NoLeakedSocket`, and with two interrupts but `CommitReachesTransaction` | hold, 126,369 and 99,731 states |
| `stalled_fixed`, `pool_stalled_fixed` | the server may stop answering, and the bounded cancel gives up: `DisconnectNeverWaits`, `BackendsBounded`, `OrphanNeverBlocks` | hold, 51,091 and 2,047,230 states |
| `stalled_fixed_orphan`, `pool_stalled_fixed_checkout`, `stalled_fixed_blocking_cancel` | the same; and the blocking cancel | `NoOrphan`, `NoCheckoutBehindStall` and `DisconnectNeverWaits` violated in 33, 12 and 21 states |
| `fixed_late_cancel`, `fixed_skipped_cancel` | a bounded cancel that may give up on a server that answers too late; and no cancel at all: everything but the three of the orphan | hold, 59,048 and 58,016 states |
| `fixed_late_cancel_orphan`, `fixed_late_cancel_backends`, `fixed_late_cancel_orphan_lock`, `fixed_skipped_cancel_orphan`, `fixed_skipped_cancel_backends`, `fixed_skipped_cancel_orphan_lock` | the same | violated, as on main |
| `fixed_waits_in_tx` | a rescued timeout inside a transaction | `NoWaitInTx` violated in 45 states |
| `cancel_on_reconnect_orphan`, `stalled_cancel_on_reconnect` | the cancel in `reconnect` only | `NoOrphan` violated in 32 states; `DisconnectNeverWaits` holds, 5,200,850 states |

### `Mysql2Adapter` and `TrilogyAdapter`

| Configuration | Meaning | Result |
|---|---|---|
| `mysql` | the two adapters as the request describes them: `NoWaitOutsideTx`, `NoWaitInTx`, `RolledBackStaysOut` and the checkouts | hold, 93,214 states |
| `mysql_orphan`, `mysql_backends`, `mysql_orphan_lock`, `mysql_commit_elsewhere`, `mysql_commit_lost`, `mysql_begin`, `mysql_leak` | the same, with none of A to D | violated |

## Replayed: #60105

**What it fixes.** Before it the next use of the connection waited in `active?` or in `discard_results` for the abandoned statement (`before_60105`), and a checkout queued behind the `preconnect` that waited there (`before_60105_starved`). On main neither happens, in every interleaving of `main` and `pool_main`.

Not in the model: with a pinned connection `checkout` calls `verify` inside the pool's monitor, so before #60105 every user of the pool waited, `pool.stat` included. #60105 fixes that too (`abandoned_query_test.rb`).

**Change A.** With `active?` false while the statement runs, `SavepointTransaction#rollback`, which is `rollback_to_savepoint(name) if active?`, sent no `ROLLBACK TO SAVEPOINT`, and the outer `COMMIT` committed what a block that timed out wrote (`before_60105_savepoint`). `PostgreSQLAdapter#rollback_savepoint_transaction` now calls `cancel_any_running_query` and `discard_results` first.

**Change B.** The application rescues the timeout of a statement inside a transaction block, and the block returns. `commit_transaction` pops the transaction before it sends `COMMIT`, so `reconnect_can_restore_state?` saw an empty stack, `verify!` reconnected, and `COMMIT` succeeded on a connection that has no transaction (`before_60105_commit_elsewhere`, `before_60105_commit_lost`). `before_60105_lost_connection` is the same without an interrupt, and was on main: the server ends the connection, the application rescues `ConnectionFailed` from its next statement, and `COMMIT` reconnects and returns. `TransactionManager#restorable?` is now false while `commit_transaction` commits a transaction that is dirty.

**Change D.** `reap` removes a connection when `active?` is false, on the assumption that it is dead, and nothing closed the socket of a live one (`before_60105_leak`). `reap` now calls `disconnect!` on a connection it removes.

The merge changes `activerecord/lib` exactly as the pull request's head `873ed8c533f6` did, and the three changes have the shapes of the model's switches.

## Open findings

### Each reconnect leaves the abandoned statement running

`main_backends`, `main_orphan_lock`: `reconnect` is `PG::Connection#reset`, which closes the socket and leaves the statement running. That is one orphaned backend for each timeout, whose lock the next statement waits for, and whose write lands after a later one.

This is where main is worse than before #60105. Before it, the next request waited for the abandoned statement on its own connection, and an orphan needed `flush` to close an idle connection first (`before_60105_no_flush` holds). Now the next request gets a new connection at once, and the old backend goes on, with its locks, until the statement ends (`main_no_flush_orphan`). `statement_timeout` on the server bounds that; nothing in Rails does.

Change D adds no orphan: before it `reap` dropped the adapter and the garbage collector closed the socket later, which leaves the same backend running.

**The cancel, which is left out.** At `6ad658931228` #60105 had `cancel_query if query_in_progress?` before `reset` in `reconnect` and first thing in `disconnect!`. With pg 1.6 or later and libpq 17 or later it is a `PG::CancelConnection` with a deadline of one second; otherwise the blocking `PG::Connection#cancel`; and with libpq 18 or later and pg before 1.6, nothing. What the model says of it:

- A cancel that reaches the server bounds the backends and keeps the lock from outliving the connection (`fixed`, `pool_fixed`, `fixed_blocking_cancel`).
- A bounded cancel that gives up leaves the orphan. On a server that stopped answering `NoOrphan` is violated and `BackendsBounded` still holds, since no new connection is made either (`stalled_fixed`). On a server that answers too late all three are violated (`fixed_late_cancel`).
- The bounded cancel never waits without a bound in `disconnect!`, which `ConnectionPool#disconnect` calls inside the pool's monitor. It does wait up to its deadline there, which the model does not count: `stalled_server_test.rb` allows less than a second and fails on `6ad658931228`, where the `disconnect!` took 1.0 s and left the statement running.
- The blocking fallback waits for `connect_timeout`, which libpq does not bound by default, inside the monitor (`stalled_fixed_blocking_cancel`).
- Skipped, it is main again (`fixed_skipped_cancel`). The rollbacks cancel nothing then either, and wait for the statement to end.
- An interrupt inside `cancel_query` either sent the request or did not: nothing more comes of it than of a cancel that gave up.

### A second interrupt keeps the transaction clean, and its `COMMIT` reconnects

`main_two_interrupts_commit`: the first interrupt abandons a statement of a transaction that sent nothing else. The `rescue Exception` of `perform_sync_attempt` clears `@verified` and then calls `dirty_current_transaction`; a second interrupt between the two leaves the transaction clean. The application rescues it and the block returns. Change B looks at `dirty?`, so the `COMMIT` reconnects, succeeds on a connection that has no transaction, and the block returns with nothing committed.

Before #60105 the `COMMIT` waited for the statement instead (`before_60105_two_interrupts_commit` holds). It takes two interrupts, the second inside three lines of Ruby: `test_a_transaction_that_returns_after_two_interrupts_is_committed` puts it there by hand.

**The design** (`commit_in_flight`, `designs.diff`). `@committing_dirty` is also true when the transaction is materialized and the connection has a query in progress: an abandoned query is the one way a transaction that sent a statement stays clean. `query_in_progress?` becomes a method of every adapter, false unless the adapter knows better. The `COMMIT` then goes to the old connection: it waits for the statement and commits, as before #60105.

The wider shape, `materialized?` alone, holds too (`commit_materialized_two_interrupts`). It also stops a clean, materialized transaction whose connection was lost from committing on a new connection, which commits nothing and loses nothing, so it changes more than the finding needs.

An interrupt inside this fix has nothing to break: it is one assignment, and the `ensure` that clears the flag is there already.

### An interrupt between `BEGIN` and `@materialized = true` leaves the transaction open

`main_begin`: `RealTransaction#materialize!` sends `BEGIN` and then sets `@materialized`. An interrupt between the two leaves a transaction on the server that `rollback` skips, since it is not `materialized?`. The connection goes back to the pool inside a transaction: the next request's statements run in it and are never committed, and its locks stay until something resets the connection.

**Change C**, which is #60545. `materialize!` records that its `BEGIN` was sent, clears that when `BEGIN` raises a `StandardError`, and `rollback` and `commit` send their statement when either flag is set. It holds with one interrupt and with two (`with_60545`, `with_60545_two_interrupts`). With three it does not (`fixed_three_interrupts_begin`): one after `BEGIN`, one in the rollback, and one in `throw_away!` before it closes anything.

An interrupt while the reply of `BEGIN` is on its way was the same finding before #60105, and #60105 fixed it without C: the connection goes back to the pool with a command in progress, so its next use reconnects, and the backend that got the `BEGIN` ends when the socket closes. With interrupts only at that step the model holds `NoStrayTransaction` on main and not before #60105 (checked once, with a guard on `Interrupt` that is not committed), and `test_an_interrupt_during_begin_leaves_no_transaction_open` fails on `5431776e9964` and passes on the merge.

### A block that rescues a failed connect goes on outside any transaction

`main_lost_transactions`, `main_failed_connect`: `reconnect!` fails while it connects for the first `BEGIN` of a block. Either an interrupt arrives, or, with no interrupt, the server ends the new connection while `configure_connection` runs and the retries are used up. The `rescue Exception` of `attempt_configure_connection` calls `disconnect!`, whose `reset_transaction` replaces the `TransactionManager`.

An application that rescues the exception inside the block goes on with an adapter that has no transaction: its next statement is committed at once, and a rollback of the block undoes nothing. #60301 keeps the transactions across a retry of `reconnect!`, and the `disconnect!` after it drops them.

**The design** (`keep_transactions`, `designs.diff`). `reconnect!(restore_transactions: true)` remembers the `TransactionManager` it found, and a `rescue Exception` around `attempt_configure_connection` puts it back, sets `@needs_reconnect` and raises again. The next query of the block reconnects and restores the transactions, or raises if they cannot be restored.

`@needs_reconnect` is there because the transactions may say `materialized?` of a socket that got no `BEGIN`: an interrupt can leave the `disconnect!` of the inner rescue before it closes anything.

**An interrupt inside the fix.** The new rescue is two assignments, and an interrupt before the first loses the transactions again (`keep_transactions_unmasked`). So the design defers interrupts around it, as `ThreadMonitor#synchronize` does around its `ensure`: `Thread.handle_interrupt(Object => :never)` outside, `:immediate` around `attempt_configure_connection`. An interrupt that arrives while the rescue runs is raised when the mask ends, in place of the exception on its way, with the transactions back. It is `Object`, because `Exception` does not defer `Thread#kill`.

### A connection that was thrown away is connected again

`main_leak`: the rollback of an inner block raises, so `throw_away!` removes the connection from the pool and closes it. The exception goes on to the outer block, whose `ROLLBACK` connects the connection again, since the new `TransactionManager` is empty and so restorable. The pool does not have the connection any more, and nothing closes that socket.

An interrupt inside `throw_away!`, between `pool.remove` and `close`, does the same. And an application that rescues around the inner block goes on, on that connection, outside any transaction (`fixed_thrown`).

**The design** (`thrown_away`, `designs.diff`). `throw_away!` marks the adapter, and `reconnect!` raises `ConnectionNotEstablished` for one that is marked. `rollback_db_transaction` already takes that for a rollback, so the outer block ends as before; a statement of an application that rescued raises it. The pinned connection is not marked: the pool keeps it after `remove`, and it has to connect again.

**An interrupt inside the fix.** No order of the three steps survives one. With `pool.remove`, the mark, `disconnect!`, an interrupt after the first leaves a connected connection that no pool has (`thrown_away_remove_first`). With `disconnect!`, `pool.remove`, the mark, one before the mark lets the outer rollback connect it again (`thrown_away_mark_last`). Invalidating the outer transactions instead of marking does not cover the interrupt inside `throw_away!` either (`thrown_away_invalidate_only`).

So `throw_away!` runs with interrupts deferred, all of it or none. `NoLeakedSocket` and `ThrownAwayIsRemoved` then hold with up to three interrupts or kills.

### Inside a transaction, the next statement waits

`main_waits_in_tx`, `fixed_waits_in_tx`: inside a transaction, after a rescued timeout, the next statement waits for the abandoned one, as before #60105. It cannot reconnect, and a cancel would abort the transaction.

With change B the block then commits what it wrote, the abandoned statement included, if that statement succeeds. If it fails, PostgreSQL has aborted the transaction and answers the `COMMIT` with a rollback: the block returns and nothing is committed, as after any `StandardError` rescued inside a block. `CommitMeansCommitted` does not cover that: in the model an abandoned write fails only in a transaction that was aborted already.

## `Mysql2Adapter` and `TrilogyAdapter`

`mysql` takes the request's description of the two adapters as given: `active?` is false at once on a connection with a statement in flight, and nothing waits. A, B and D are off there: A is in the PostgreSQL adapter, and B and D were not checked against the description. Everything that follows from "`active?` is false on a live connection" then carries over: the orphans, the `COMMIT` on a new connection, the open socket after `reap`, and `mysql_begin` too.

`RolledBackStaysOut` holds only because the model has a statement on such a connection raise. None of it was run against a MySQL server.

## The Ruby tests

`abandoned_query_test.rb`, `interrupted_transaction_test.rb` and `stalled_server_test.rb` run against a real PostgreSQL server, named by libpq's environment, with `postgresql_helper.rb`.

Give them a server nothing else uses: they drop and create a table, terminate their own backends, and `stalled_server_test.rb` stops the whole server with `SIGSTOP` for a moment.

They assert what should hold, so they fail where the finding exists:

| Test | before #60105 | `bd1d29a32690` | with #60545 | `6ad658931228` | with `designs.diff` |
|---|---|---|---|---|---|
| the next query, the preconnect, the pinned checkout | fail | pass | pass | pass | pass |
| `reap` and the open socket | fails (it waits) | passes | passes | passes | passes |
| the connection lost inside a transaction | fails | passes | passes | passes | passes |
| the savepoint block committed, the block that returns uncommitted | pass | pass | pass | pass | pass |
| `flush` leaves the query running | fails | fails | fails | passes | fails |
| backends after three timeouts, the abandoned `UPDATE` that lands last | pass | fail | fail | pass | fail |
| the block that returns uncommitted after two interrupts | passes | fails | fails | fails | passes |
| the interrupt after `BEGIN` | fails | fails | passes | passes | fails |
| the interrupt during `BEGIN` | fails | passes | passes | passes | passes |
| the rescued interrupt of a connect, the rescued failure of one, the connection thrown away and connected again | fail | fail | fail | fail | pass |
| a checkout behind a preconnect the server does not answer | fails | fails | fails | fails | fails |
| `disconnect!` and the cancel the server does not answer | passes | passes | passes | fails (it waits 1 s) | passes |

"Before #60105" is `5431776e9964`, the first parent of the merge. The first three rows are the replay: they fail there and pass on the merge. The fourth passes on both, since A and B fix what only the first commit of the pull request had: its two tests fail on `9df8cafbd96e`. "With #60545" is that pull request at `c3391d45383d`, which is on the merge. Each column was run three times, with the same result.

Rails' own tests were run on PostgreSQL, with Rails' own test helper and the gems of this repository's runner, on the merge and on the merge with `designs.diff`: `transactions_test.rb`, `adapter_test.rb`, `connection_pool_test.rb`, `reaper_test.rb`, `connection_management_test.rb`, `disconnected_test.rb`, `transaction_callbacks_test.rb`, `transaction_isolation_test.rb`, `standalone_connection_test.rb` and the PostgreSQL adapter's `connection_test.rb`, `transaction_test.rb`, `transaction_nested_test.rb`, `interrupted_query_test.rb` and `interrupted_transaction_test.rb`. They pass.

Two things to know of `designs.diff` and Rails' tests:

- The two tests #60545 adds to `transaction_test.rb` raise `ConnectionNotEstablished` with the design for a connection that was thrown away. Their interrupt fires again inside the rollback, so the connection is thrown away, and the test then uses that connection, which otherwise connects again. They pass once the interrupt fires only once.
- `ractor_connection_handling_test.rb` runs nothing on Ruby 3.4, so the proxy adapter of the Ractor handler was not run. The design does not cover it: its `throw_away!` marks the proxy and not the connection behind it.

## Not modelled

- how long a cancel with a deadline waits: it gives up or it does not;
- a cancel that arrives once the statement has ended;
- an abandoned statement that fails by itself, as with a duplicate key;
- an interrupt of the reaper, or of a client inside `checkout`: `checkout_and_verify` removes a connection before it disconnects it, as `throw_away!` does, and `reap` and `flush` do the same from the reaper's thread;
- the lease that `remove` and `checkin` clear, as steps of their own;
- an interrupt that arrives while another exception unwinds, outside the rescue clauses that are steps;
- a checkout that connects a replacement while `flush` or `reap` still holds the connection it removed: the model keeps that slot until the socket is closed, so `BackendsBounded` does not count the overlap;
- which connections `preconnect` and `keep_alive` may pick (`allow_preconnect`, the age of `@last_activity`): here any idle one;
- `begin_transaction(_lazy: false)`, a transaction that restarts its parent, and more than two levels;
- `with_raw_connection` where it differs from a `QueryIntent`: its `ensure` dirties the transaction on a kill too;
- `connection_retries` and `retry_deadline`, which are in [`Adapter.tla`](../adapter/README.md): an interrupt does not go through `attempt_retry`;
- the pinned connection, which `throw_away!` leaves in the pool, and `lock_thread`, and the group operations;
- the proxy adapter of the Ractor handler;
- a fiber scheduler;
- `raw_connection` used directly, and the pipeline of async queries;
- `reset!` as more than its effect;
- a server that stops answering and comes back.
