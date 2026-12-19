# `active_record/interrupt`

A query abandoned by an exception that is not a `StandardError`: `Timeout.timeout`, `Thread#raise`, a fiber scheduler's cancel, `Thread#kill`. `Interrupt.tla` covers `AbstractAdapter`, `PostgreSQLAdapter` and `ConnectionPool` as of rails/rails `7e7389cdaaad`, together with the server's side of each connection. `Masks.tla` checks the adapter, its locks and the Active Support cache pool's interrupt masks as of `ca1c06298ac`, and `Abandon.tla`, which extends it, checks `AbstractAdapter#abandon_connection` as of `ab05a255bf9`.

[rails/rails#60066](https://github.com/rails/rails/issues/60066) is the bug. [#60105](https://github.com/rails/rails/pull/60105) fixes it, and merged as `bd1d29a32690` with three changes this model was used to design (A, B and D below). [#60545](https://github.com/rails/rails/pull/60545) is the fourth, C, and merged as `599c887858bc`. Five more findings of the model are fixed: [#60561](https://github.com/rails/rails/pull/60561) keeps a `COMMIT` from reconnecting while a query is in flight, which widens B, and merged as `2a215b2ee499`; [#60562](https://github.com/rails/rails/pull/60562) keeps a transaction block in its transaction when a reconnect fails, E below, and merged as `96a9114192cb`; [#60564](https://github.com/rails/rails/pull/60564) keeps a connection that a transaction block threw away from being connected again, F below, and merged as `d02ce181e085`; [#60594](https://github.com/rails/rails/pull/60594) defers interrupts for all of the `ensure` that throws a connection away, G below, and merged as `c1c937c7c141`; and [#60598](https://github.com/rails/rails/pull/60598) takes a transaction that an interrupt left on the stack off it there, and merged as `8b2071180a6a`. [#60597](https://github.com/rails/rails/pull/60597), a finding of the adapter model, reconnects before `commit_transaction` pops its transaction, and merged as `a42d5fc731f7`; here it closes one of the traces of three interrupts before a `COMMIT`. [#59172](https://github.com/rails/rails/pull/59172), for a checkout behind maintenance that stalls, merged as `bf7957a6acc4` and is replayed here too. [#59822](https://github.com/rails/rails/pull/59822), Executor Deadlines, merged as `9fd9f601e0e` with the `ensure` this model checked, and [#60738](https://github.com/rails/rails/pull/60738) moves its invalidation after the close, as checked, and merged as `ab05a255bf9`. [#60742](https://github.com/rails/rails/pull/60742), a PostgreSQL `reset!` after `abandon_connection` that kept the abandoned transactions, needs one thread only, merged as `b0e3b735073`, and is replayed in Ruby.

Since `cdd145228daa`, [#60658](https://github.com/rails/rails/pull/60658) guards a reconnect retry after a subscriber wrote, refuses a missing raw connection inside a transaction it cannot restore, and checks for an aborted transaction after verification or reconnect. [#60650](https://github.com/rails/rails/pull/60650) takes the adapter lock before the intent mutex in the async executor, and [#60672](https://github.com/rails/rails/pull/60672) reports cancellation when the async session ends before execution. [#60662](https://github.com/rails/rails/pull/60662) changes callback compilation, which neither graph models. Neither adapter lock, the PostgreSQL adapter nor the Active Record pool changed. [#60674](https://github.com/rails/rails/pull/60674) changes the masks in `keep_transactions_on_failure` and `ActiveSupport::ConnectionPool#with`; the server graph still models the earlier `keep_transactions_on_failure` and has neither subscribers nor an async executor.

The models follow the Rails main branch, not release branches. Rails 8.1 has the `ThreadMonitor` fix too as of [#60660](https://github.com/rails/rails/pull/60660), `e7ccce3019ce`; the backport was not checked here.

## Findings

#60105 closes its issue, outside a transaction block, in every interleaving the model has. The first commit of the pull request alone had three regressions; it merged with a change for each, and each is a replay here.

| Finding | Configuration | Where | Fix, or the change the model holds with | Ruby test |
|---|---|---|---|---|
| The next use of the connection, and a checkout behind its maintenance, wait for the abandoned statement (#60066) | `before_60105`, `before_60105_starved` | fixed | #60105 | `abandoned_query_test.rb` |
| A block with `requires_new: true` that timed out is committed | `before_60105_savepoint` | fixed before it merged | A, in #60105 | `interrupted_transaction_test.rb` |
| A transaction block returns and nothing is committed | `before_60105_commit_elsewhere`, `before_60105_commit_lost`, `before_60105_lost_connection` | fixed; the last was on main before #60105, after a lost connection | B, in #60105 | `interrupted_transaction_test.rb` |
| `reap` drops a connection with its socket open | `before_60105_leak` | fixed before it merged | D, in #60105 | `abandoned_query_test.rb` |
| Each reconnect leaves the statement running on a backend nobody owns, with its lock | `main_orphan`, `main_backends`, `main_orphan_lock`, `pool_main_backends`, and the three `main_no_flush_*` | main; before #60105 only once `flush` closed the connection | a cancel before `reset` and `close`, which is left out of Rails | `abandoned_query_test.rb` |
| An interrupt between `BEGIN` and `@materialized = true` leaves the transaction open | `before_60545` | fixed | C, which is #60545 | `interrupted_transaction_test.rb` |
| A second interrupt keeps the transaction clean, and its `COMMIT` reconnects | `before_60561` | fixed; it came with #60105 | #60561 | `interrupted_transaction_test.rb` |
| A block that rescues a failed connect goes on outside any transaction | `before_60562` | fixed | E, which is #60562 | `interrupted_transaction_test.rb` |
| A connection that was thrown away is connected again by the outer rollback | `before_60564`, `before_60564_rescues_thrown` | fixed | F, which is #60564 | `interrupted_transaction_test.rb` |
| An interrupt in the `ensure` of `within_new_transaction`, before `throw_away!` defers interrupts, leaves the transaction open | `before_60594` | fixed | G, which is #60594 | `interrupted_transaction_test.rb` |
| An interrupt once a block with `requires_new: true` returned leaves its savepoint on the stack, and the outer block returns with nothing committed | `before_60598` | fixed | #60598 | `interrupted_transaction_test.rb` |
| Inside a transaction block, after a rescued timeout, the next statement waits for the abandoned one | `main_waits_in_tx`, `fixed_waits_in_tx` | main, and with every change | none | |
| A checkout waits behind a `preconnect` that the server does not answer, and raises ([#58990](https://github.com/rails/rails/issues/58990)) | `before_59172`, `before_59172_raises` | fixed: the wait stays, bounded, and no longer raises (`stalled_main`, `stalled_main_waits`) | [#59172](https://github.com/rails/rails/pull/59172) | `stalled_server_test.rb` |
| A lock overrides the mask of `throw_away!` and the removed connection stays open | `before_60644`, `before_60654` and their `_leak` variants | fixed | #60644 (owner check), #60654 (thread monitor) | `interrupt_mask_test.rb` |
| A reconnect or the cache pool overrides an application's `:never` | `before_60674_reconnect`, `before_60674_cache` | fixed | #60674 | `interrupt_mask_test.rb` |
| An interrupt once `disconnect!` in `abandon_connection` replaced the transactions: the next write autocommits past the outer `ActiveRecord::Rollback` | `before_59822`, `before_59822_write` | fixed before it merged: on #59822's head, `218cc3ff974` | the `ensure` in #59822 | `abandon_connection_test.rb` |
| An interrupt after `abandon!` and before the close: the outer rollback sends no `ROLLBACK`, the connection is checked in inside the transaction, and on PostgreSQL the next request commits the rolled-back row | `before_60738` | fixed; it came with #59822 | #60738 | `abandon_connection_test.rb`, `abandon_rollback_test.rb` |
| A transactional test whose first query runs past its deadline: PostgreSQL's `reset!` in teardown raises and checks the connection in with its abandoned transactions, so the next test fails in setup (one thread, not a finding of the model) | none: Ruby only | fixed | [#60742](https://github.com/rails/rails/pull/60742) | `reset_after_deadline_test.rb` |
| An interrupt at the `ensure`'s write back, which Ruby 3.4 delivers only to a line hook: the next write autocommits | `abandon_gap`, `abandon_gap_write` | main | none without `handle_interrupt` | `abandon_connection_test.rb` |

## The model

`Interrupt.tla` checks the server and its clients. `Masks.tla` checks the locks and masks inside their calls. `Pool.tla` has no adapter, and `Adapter.tla` has one thread and no server, so neither can say "the server still runs it", and adding backends to either would touch every action of theirs. This one has a little of each: a pool that is a set of connections with an owner each, the adapter's flags and transactions, and the server's backends.

A backend goes on running a statement, in its transaction and with its lock, until the statement ends or is cancelled. Closing or resetting the socket ends only a backend that is between statements.

One step is one half of a round trip (a statement sent, its result read), a cancel request, a connect, or the Ruby between two of them that sets a flag another step reads. An interrupt may arrive before any step of a client that holds a connection: in `with_raw_connection`, in `verify!`, in `reconnect!`, in a rollback, in `disconnect!`, in `throw_away!`.

`reconnect!` has two kinds of caller. `verify!` passes `restore_transactions: true`: every reconnect inside a query, the pool's `preconnect` through `connect!`, the `verify` of a pinned checkout, and the `connect!` of a PostgreSQL `reset!` that has no connection. The application's own `reconnect!` passes false: the `reconnect` request shape calls it outside a transaction block and then sends a statement. In Rails the pool passes false only through the `reset!` of MySQL and SQLite in `reap`, which runs on the reaper and also inside a checkout that waits for a connection (`acquire_connection`); with false, #60562 changes nothing there. The model has `reap` on the reaper alone, which no interrupt reaches, and its `reset!` is only its effect.

`Unwind` does for each frame what its `rescue` and `ensure` clauses do; a kill runs the `ensure` clauses only. A `rescue` clause that has more than one step is steps here too, so an interrupt can arrive inside it: the one of `perform_sync_attempt` before it dirties the transaction, and the `disconnect!` that `attempt_configure_connection` calls from its own. Timeouts have no clock.

Since the previous adapter pin (`a42d5fc731f7`) and pool pin (`bf7957a6acc4`), #60621 gave ordinary connections the owner check and #60644 and #60654 changed the two locks. The mask checks are separate; the server graph is unchanged. Pool wakeups and unpin (#60610, #60612), async casting and logging, database-initiated transaction aborts, restarts and their notifications, explain and command-line changes do not add paths to that graph. See [`Pool.tla`](../pool/README.md), [`Adapter.tla`](../adapter/README.md) and [the async model](../load_async/README.md) for their scopes.

### The code

The diagrams of this page are of the Ruby, with its names. A participant is a thread or what it talks to, a note says which locks the thread holds from there on, and the step that breaks a property is in red, with the name of the property.

**The threads and the locks.** `@lock` is normally a `ConcurrentUseCheck`, not a mutex. A thread pin uses `ThreadMonitor`, a fiber pin `Monitor`, a lockless pin `NullLock`. On an ordinary connection what keeps two threads off one connection is its owner, which `lease` and `steal!` set inside the pool's monitor. The reaper thread works on a connection inside `@reaper_lock` and outside the monitor.

```mermaid
flowchart LR
  C["client thread<br/>with_connection, transaction do,<br/>a query"]
  R["reaper thread<br/>reap, flush, keep_alive, preconnect"]
  rlock[["@reaper_lock<br/>one pass of the reaper at a time"]]
  mon[["the pool's monitor, synchronize<br/>guards @connections, @available,<br/>@maintaining, and the owner<br/>of each connection"]]
  lock[["@lock of the adapter<br/>guards @raw_connection, @verified,<br/>@needs_reconnect, @transaction_manager"]]
  S[("server<br/>a backend for each socket")]
  C -- "checkout, and checkin<br/>inside @lock" --> mon
  C -- "each query, and all of<br/>a transaction block" --> lock
  R -- "first" --> rlock
  R -- "second: picks a connection,<br/>conn.lease or conn.steal!" --> mon
  R -- "third, outside the monitor:<br/>active?, connect!, disconnect!" --> lock
  lock -- "send_query, get_result,<br/>reset, close" --> S
```

**The first query of a new connection,** on current main, outside a transaction. No fault. Most findings below start with an interrupt after step 9, while the thread waits in `get_result`.

```mermaid
sequenceDiagram
  autonumber
  participant T as client thread<br/>with_connection, execute_intent
  participant B as backend<br/>on the server
  Note over T: checkout: holds the monitor
  T->>T: @available.poll is nil, try_to_checkout_new_connection:<br/>@now_connecting += 1
  Note over T: holds no lock
  T->>T: new_connection
  Note over T: holds the monitor
  T->>T: adopt_connection(conn), conn.lease
  Note over T: holds no lock
  T->>T: checkout_and_verify: conn.clean!
  Note over T: execute_intent: holds @lock
  T->>T: ensure_connection_ready: connected? is false, connect!,<br/>verify!, reconnect!(restore_transactions: true)
  T->>B: keep_transactions_on_failure,<br/>attempt_configure_connection: reconnect
  T->>B: reset_transaction(restore: true):<br/>configure_connection
  B-->>T: its result
  T->>B: perform_query: discard_results, send_query
  B-->>T: get_result
  T->>T: verified!, deliver_result
  Note over T: checkin: holds @lock and the monitor
  T->>T: connection_lease.clear(conn), conn.expire,<br/>@available.add conn
  Note over T: holds no lock
```

**A backend of the server.** `NoOrphan`, `BackendsBounded`, `OrphanNeverBlocks` and `NoLeakedSocket` are about where each one is.

```mermaid
stateDiagram-v2
  direction LR
  [*] --> idle: connect, or the reset<br/>of reconnect
  idle --> running: send_query
  running --> idle: the statement ends,<br/>or a cancel reaches it
  idle --> ended: close or reset of its socket,<br/>or the server terminates it
  running --> orphaned: close or reset<br/>of its socket
  orphaned --> ended: the statement ends
  running --> ended: the server<br/>terminates it
  ended --> [*]
```

An `orphaned` backend keeps its transaction and the row lock of its write until the statement ends. Outside a transaction its write is then committed, and inside one it is rolled back.

**A connection, as its adapter sees it.** `NoWaitOutsideTx`, `NoWaitInTx` and `NoCheckoutBehindAbandoned` are about the state `abandoned`.

```mermaid
stateDiagram-v2
  direction LR
  [*] --> disconnected
  disconnected --> verified: verify!,<br/>reconnect!
  verified --> unverified: a checkout,<br/>clean!
  unverified --> verified: verify!, or a query<br/>that succeeds
  verified --> abandoned: an interrupt in get_result,<br/>@verified = false
  abandoned --> verified: verify!, active? is false,<br/>reconnect!
  abandoned --> unverified: discard_results waits<br/>for the statement
  abandoned --> disconnected: disconnect!
  unverified --> disconnected: disconnect!
```

In `abandoned` libpq has a command in progress, and `query_in_progress?` is true. Since #60105 `active?` is false there at once, and a query that may reconnect does. `discard_results` is what is left to a query inside a transaction that sent statements, and to every use before #60105. The `disconnect!` is that of `keep_alive`, `reap`, `flush` or `throw_away!`.

### The nested masks

`Masks.tla` checks a premise of `Interrupt.tla`. `TaRemove` takes the connection out of the pool, `TaMark` marks it and calls `disconnect!`, `DClose` closes the socket. `Interrupt` rules out delivery between them with `FixF = "masked"`. The [pool model](../pool/README.md) checked #60621 for unexpected raises by the owner check, explicitly leaving out its interrupt masks; here there was no owner check at all. Neither check could catch a change to the caller’s mask. Is that what the locks inside those calls do? Check those calls separately, starting with an open socket, rather than multiply the server's states by the steps of every enter and exit.

One stack per thread. `Call` and `Body` push and pop Ruby calls. `Send` leaves a `Thread#raise` pending; `Raise` delivers it when the innermost matching mask permits, skips the remaining work and runs the cleanup of each enclosing lock. A `:never` that belongs to the caller (`caller`) and the local `:never` around a method's own `:immediate` have the same effect. Only the first is the promise `MaskNotWeakened` checks. `Effective` reads the innermost non-inherited mask; for the old locks the frame records only the effective mask of the current phase. `Object` and `Exception` both match the exception sent here.

```mermaid
stateDiagram-v2
  [*] --> Pending: Thread#raise
  Pending --> Pending: nearest mask is never
  Pending --> Raised: no mask, or nearest is immediate
  Pending --> Raised: on_blocking at a wait (alternative)
  Raised --> Cleanup: unwind through ensure
  Cleanup --> Returned: clear marker, exit monitor, repair manager or return lease
  Returned --> [*]: re-raise
```

| Call in `Masks.tla` | Ruby |
|---|---|
| `throw`, `disconnect`, `super` | `throw_away!` under `Object => :never`, the pool's `remove`, the mark, `PostgreSQLAdapter#disconnect!` and `AbstractAdapter#disconnect!`, each under the adapter lock, then `close` under the first lock |
| `transaction`, `ensureTx` | incomplete transaction: `within_new_transaction` still holds the adapter lock in its `ensure`. #60594 wraps `throw_away!`, `incomplete!` and, since #60598, removal from `@stack` |
| `checkin`, `replacement` | a guarded `checkin`, and one on a **different** connection: `remove` can find waiters and call `bulk_make_new_connections(1)`, which checks the new one in under the original `throw_away!` mask |
| `query`, `wait`, `guardedWait` | a lock body with no other mask; two threads taking the same `ThreadMonitor`, without and with a caller's `:never` |
| `connect`, `reconnect`, `Keep` | `reconnect!(restore_transactions: true)`, without and with a caller's `:never`. Save the manager, reconnect, replace it, configure, restore, then let a start subscriber reenter the lock for a query. On failure, put the manager back and set `@needs_reconnect` in separate steps. `plain` and `noRestore` pass false and just yield |
| `with`, `cache`, `Cache` | `ActiveSupport::ConnectionPool#with` (also `then`), without and with a caller's guard. Checkout, mark the lease held, yield, clear the mark and check in. The block can fail, or use the same pool once more, increasing the thread-local count. Not Active Record's pool |
| `Sync`, `Check` | `ConcurrentUseCheck#synchronize`, owner path. Reentry just yields. `Fix60644`: `old` masks bookkeeping and forces the block to `:immediate`; `merged` inherits and retries interrupted cleanup under `:never`; `bare` omits that rescue |
| `Sync`, `Monitor` | `ThreadMonitor#synchronize`, including reentry, mutex wait, owner, count and each frame's `entered`. `Fix60654`: `old` forces the block to `:immediate`; `merged` masks enter and exit separately; `bare` omits the rescue, `late` sets `entered` after unmasking, `blocking` allows interrupts at a blocking lock |

The socket is live until `close`. `NoLeakedSocket` checks that once `throw_away!` has left the stack, a removed connection is closed. `InsideCleared` checks that after the last check of that connection the caller is not marked as inside. `MonitorExited` checks the mutex and owner after the last exit and the count when there is no owner. `Delivered` checks that a thread that finished did not swallow an interrupt. `WaitMasked` forbids delivery during `Mutex#lock` contention; `WaitInterruptible` asks whether delivery there is enabled, not how soon it runs.

`FixKeep` and `FixWith` are `inherit` on main since #60674: the yield keeps the caller's mask and only bookkeeping is masked. `old` nests `:immediate` for the yield inside `:never`. `bare` leaves out its fallback and `slow` keeps the block masked. For the pool, `late` sets the flag after unmasking and `double` leaves it set during checkin. `Fail` lets the block raise independently of the interrupt, so cleanup itself can be interrupted. A failed configure can leave a different manager after `disconnect!`.

`TransactionsRestored` requires the original manager when the call is over, and `@needs_reconnect` too if the yield failed. `CacheReturned` checks that the count stays between zero and two and is zero on leaving the outer call. `Prompt` checks that delivery is enabled **inside** the block for an unmasked caller. A pending interrupt takes the next step there, not after the call returns. This is not a bound in milliseconds, nor does it ask for interruptible checkout.

### `abandon_connection` (`Abandon.tla`)

[rails/rails#59822](https://github.com/rails/rails/pull/59822), Executor Deadlines, adds `AbstractAdapter#abandon_connection`, which a statement past its deadline calls from `check_deadline!`, the retry backoff, `downgrade_connection_after_error`, Trilogy's `active?` and the `rescue DeadlineExceededError` of `rollback_transaction`. Inside the adapter lock it keeps `@transaction_manager`, calls `disconnect!`, which installs an empty `TransactionManager` before the concrete adapter closes the connection, writes the kept manager back in the `ensure` of a `begin` around `disconnect!`, and only then, since #60738, invalidates the outermost transaction (`transactions.abandon!`). On #59822's head, `218cc3ff974`, `abandon!` came first and the write back was the next statement after `disconnect!`; #59822 merged with the `ensure`, `abandon!` still first.

`Abandon.tla` extends `Masks.tla`: its stack, its delivery of one `Thread#raise` and both adapter locks, whose cleanup runs as there. The thread is inside `within_new_transaction`, which holds the lock, with a materialized transaction. An optional caller's `Object => :never` encloses the statement only, so the application rescues the interrupt inside the transaction, writes, and raises `ActiveRecord::Rollback`. The steps are those of Ruby: the three of `abandon!`, the read of `@transaction_manager`, each assignment of `AbstractAdapter#disconnect!` (the new manager is one), the close and `@raw_connection = nil`, and the write back. SQLite's `disconnect!` takes the lock only in `super`; the PostgreSQL and MySQL ones reenter it around `super` and the close.

What the write after the rescue does is decided by what is left. An invalidated manager raises `DeadlineExceededError`. Any original manager on a closed connection refuses to reconnect: the abandoned statement dirtied the transaction (`perform_sync_attempt`'s `rescue Exception`), so `restorable?` is false. When the deadline is found in `ensure_connection_ready`, before the statement is sent, the transaction may be clean, and a clean one is restored: `Abandon.tla` takes it as dirty, which makes the write refused instead of inside the transaction, and changes no result. An open connection runs the write inside the old `BEGIN`. Only the empty manager on a closed connection reconnects and autocommits.

| Property | Says |
|---|---|
| `ManagerRestored` | once `abandon_connection` is off the stack, however it left, `@transaction_manager` is the one it read |
| `NoWriteEscapesRollback` | the write after the rescue raises or is inside the transaction; it never autocommits |
| `RollbackEndsTransaction` | once the block has rolled back, the connection has no transaction open |
| `MaskNotWeakened`, `Delivered`, `InsideCleared`, `MonitorExited` | as in `Masks.tla` |

`Restores` is the shape: `late` is main (#60738: `abandon!` after the `ensure`), `ensure` is #59822 as it merged (`abandon!` first), `head` its head `218cc3ff974`, and `fallback` is main with a `rescue Exception` that writes again and re-raises, as #60674's, a design. `Paths` is where it is called from: a statement on SQLite or on an adapter whose `disconnect!` takes the lock, the rescue of `rollback_transaction` (whose interrupt leaves no block to write and goes to #60594's `throw_away!`), and a savepoint's rollback. `TraceLine` allows delivery at the write back. On Ruby 3.4.13 the `ensure` is `getlocal`, `setinstancevariable`, neither of which checks for interrupts; a `TracePoint(:line)` at that line does, and so does a debugger. `abandon_connection_test.rb` uses one. #60738 says so in a comment there.

### Switches

| Switch | Ruby |
|---|---|
| `Fix60105` | #60105: `PostgreSQLAdapter#active?` is false while libpq has a command in progress, and `skip_verification?` is false then when the connection can be restored |
| `FixA` | #60105: `rollback_savepoint_transaction` cancels the statement in flight and reads its result before it asks `active?` |
| `FixB` | `"dirty"`, #60105: the `COMMIT` of a transaction that is `dirty?` never reconnects. `"in_flight"`, #60561: nor that of a materialized one while `query_in_progress?`, which only `PostgreSQLAdapter` says |
| `FixC` | #60545, merged: a `RealTransaction` whose `BEGIN` was sent is committed or rolled back, whether or not `@materialized` was set |
| `FixD` | #60105: `reap` calls `disconnect!` on the connection it removes |
| `FixE` | #60562, `keep_transactions_on_failure`: a `reconnect!(restore_transactions: true)` that fails puts the `TransactionManager` back and sets `@needs_reconnect`. `"masked"` is what merged: interrupts are deferred outside the `attempt_configure_connection` block, so while the rescue runs, and only with `restore_transactions: true`. `"unmasked"` has no mask |
| `FixF` | #60564: `throw_away!` marks the adapter, and `reconnect!` refuses a marked one. `"masked"` is what merged: interrupts are deferred for all of `throw_away!`, and the pinned connection and one without a pool (`NullPool`) are not marked, neither of which the model has; `"thrown"` and `"closed"` are two orders of its steps without that; `"invalidate"` has no mark |
| `FixG` | `"masked"`, #60594: the `ensure` of `within_new_transaction` that throws the connection away runs with interrupts deferred, `Thread.handle_interrupt(Object => :never)` as its first statement. `"popped"`, #60598, is main: the `ensure` also takes the block's transaction off the stack. `"exception"` masks `Exception`, which does not hold back `Thread#kill` |
| `Fix60593` | [#60593](https://github.com/rails/rails/pull/60593), merged as `bc6dccadaa84`: `materialize_transactions` calls `verify!` first when a transaction on the stack is restoring. Its finding, a `BEGIN` sent twice, is `Adapter.tla`'s, and no property here sees it |
| `Fix60597` | [#60597](https://github.com/rails/rails/pull/60597), merged as `a42d5fc731f7`: `commit_transaction` calls `verify` before it pops a transaction that is `materialized?`, while `query_in_progress?` is false, so that a reconnect restores that transaction too |
| `Outside` | not a fix: whether an interrupt may arrive in `within_new_transaction` outside its rescue. Off in the configurations of the cancel, which are as they were checked |
| `Cancel`, `CancelBounded`, `CancelLate` | the cancel #60105 had at `6ad658931228`: in `reconnect` and `disconnect!`, in `reconnect` only, nowhere, or skipped in the rollbacks too; with a deadline or blocking; and one that may give up on a server that answers late |
| `FixStall` | [#59172](https://github.com/rails/rails/pull/59172), merged as `bf7957a6acc4`: `@maintaining` maps each connection under maintenance to its start time, `try_to_queue_for_background_connection` counts those that have run for less than `checkout_timeout`, and its wait, when it runs out, returns nil instead of raising, so that the checkout goes on to `try_to_checkout_new_connection` | `TRUE` | `FALSE` |
| `Mysql` | `Mysql2Adapter` and `TrilogyAdapter`, as the request describes them |

### Actions

| Model action | Ruby |
|---|---|
| `QStart`, `QStart2`, `QReady`, `QReady2`, `QVerified` | `#with_raw_connection` and `#execute_intent`: `materialize_transactions`, `#ensure_connection_ready`, `#reconnect_can_restore_state?` and `#skip_verification?`, with the override of #60105. What `verify!` raises there leaves the query without the rescue of `perform_sync_attempt`; `QVerified` is the step from its return into `perform_sync_attempt` |
| `QSend`, `QWait`, `QRescued` | `perform_query`: `discard_results`, which waits for a command in progress, and `send_query`; then `get_result`, `verified!`, `downgrade_connection_after_error` and `dirty_current_transaction`, which the `rescue Exception` of `perform_sync_attempt` reaches in a step of its own. No retry: `connection_retries` is left to `Adapter.tla` |
| `MLoop`, `MSet` | `materialize_transactions`: `BEGIN` or `SAVEPOINT`, and after it `@materialized = true`, a step of its own |
| `Active`, `Pong` | `PostgreSQLAdapter#active?`: `query ";"`, or false at once with #60105 while `PQTRANS_ACTIVE` |
| `VStart`, `VCheck`, `VEnd` | `#verify!` and `#connect!` |
| `RStart`, `RKeep`, `CancelStep`, `RReset`, `RConfigure`, `RConfigured`, `RRestore`, `RLoop`, `RSet`, `RFinish`, `RDone` | `#reconnect!`: the `ConnectionFailed` of #60351, the `:immediate` block of `keep_transactions_on_failure` (`RKeep` and `RDone` are its two ends, where an interrupt reaches its rescue and not that of `attempt_configure_connection`), `cancel_query`, `PG::Connection#reset`, `configure_connection` with one query, and `restore_transactions` |
| `RRescued`, `REnsure` | the `rescue Exception` of `attempt_configure_connection` once its `disconnect!` returned, and the rescue of `keep_transactions_on_failure`, at the end of whose mask a deferred interrupt is raised |
| `CancelStep`, `DFlags`, `DClose` | `#disconnect!`: `cancel_query`, the flags and `reset_transaction`, `PG::Connection#close` |
| `TaStart`, `TaRemove`, `TaMark`, `TaEnd` | `#throw_away!`: `pool.remove`, the mark of `FixF`, `disconnect!` |
| `RbInStart`, `RbInDrain`, `RbInCheck`, `RbInPop` | `rollback_transaction` of a savepoint: `cancel_any_running_query` and `discard_results`, then `rollback_to_savepoint(name) if active?` |
| `RbOutStart`, `RbOutPop` | `RealTransaction#rollback`: `cancel_any_running_query` and `ROLLBACK`, if `materialized?` or, since #60545, its `BEGIN` was sent |
| `Body`, `Tx1` to `Tx5`, `In1` to `In3`, `Rc` | a request: one statement, or a transaction block with a statement, maybe a block with `requires_new: true` and a statement, maybe another statement, and `commit_transaction`; or the application's `reconnect!` and a statement |
| `Tx4V`, `In2V` | `commit_transaction` once the `verify` of #60597 returned, before the `COMMIT` and before the `RELEASE SAVEPOINT`; what that `verify` raises leaves the transaction popped |
| `AppRaise`, `AfterRollback` | `within_new_transaction`: its `rescue Exception`, its `ensure` for a thread being killed, `throw_away!`, and an application that rescues the exception inside the block and goes on |
| `InterruptOutsideRescue` | an interrupt in `within_new_transaction` where no rescue of it is around: as `begin_transaction` is called, and once the block returned, in the `ensure` before `commit_transaction` is called. Nothing rolls back, and the outer `ensure` calls `throw_away!`. Once a block with `requires_new: true` returned its savepoint stays on the stack, and `Tx4`, `TxStale` and the rollback of the outer block then take it for the outer transaction, as `@stack.last` does |
| `Checkout`, `BgWait`, `MaintStalls`, `Release` | `#checkout` (`clean!`, `try_to_queue_for_background_connection`) and `#checkin`; with `FixStall`, a maintenance that has run for `checkout_timeout` |
| `Preconnect`, `KeepAlive`, `Return`, `Reap`, `Reap2`, `Flush`, `Dropped` | the reaper: `#preconnect`, `#keep_alive`, `#reap` with `reset!`, `#flush` |
| `ServerLock`, `ServerFinish`, `ServerKill`, `Stall` | the server: a write takes the row's lock, a statement ends, a backend is terminated, and the server stops answering new connections and cancel requests |

### Properties

| Property | Meaning |
|---|---|
| `NoWaitOutsideTx`, `NoWaitInTx` | nothing waits for an abandoned statement to end, outside a transaction block and inside one |
| `NoCheckoutBehindAbandoned`, `NoCheckoutBehindStall` | no checkout waits, in a pool that has room, for a connection whose maintenance waits for an abandoned statement, or for a server that does not answer |
| `NoTimeoutBehindStall` | a property of steps: such a wait behind a server that does not answer never ends with nothing, as it does when it raises `ConnectionTimeoutError`, while the pool has room |
| `DisconnectNeverWaits` | `disconnect!` never waits for the server without a bound. A cancel with a deadline waits that long at most, and is not counted |
| `NoOrphan`, `BackendsBounded` | the server runs no statement of the application for a client that is gone, and has no more backends than the pool has connections |
| `OrphanNeverBlocks` | no statement waits for a lock such a backend holds |
| `CommitReachesTransaction` | the `COMMIT` of a transaction that sent statements goes to the connection that has it, never to a new one |
| `CommitMeansCommitted` | when a transaction block returns, what it wrote is committed, unless the application rescued a `StandardError` inside it |
| `RolledBackStaysOut` | what a block that raised wrote is never committed |
| `CheckedInClean` | no connection waits in the pool with a transaction open on the server |
| `NoStrayTransaction`, `NoAutocommit` | a statement outside any transaction block runs outside any transaction, and one inside a block runs in one |
| `NoLeakedSocket` | no connection is dropped with its socket open to a backend that has not ended |
| `ThrownAwayIsRemoved` | the pool has no connection that refuses to connect (`FixF`) |
| `HolderOwns` | only the thread that owns a connection runs anything on it |

## Configurations

Unless the row says otherwise, a configuration has one client, one connection, one interrupt or kill, and the four kinds of maintenance. The application may rescue the interrupt inside a transaction block, but not, unless the row says so, the one that left a reconnect which then called `disconnect!`, nor the one of a block that threw the connection away.

The `pool_` and `stalled_` configurations have two clients and two connections, one client that only checks out and in, a request that is one read, an interrupt and no kill, and `preconnect`, `keep_alive` and `flush` without `reap`.

Every configuration of `bin/check` was checked with TLC and with manyan up to `8b2071180a6a`, with the same result and, where it holds, the same number of states. The replays of #59172 and #60597 were checked with manyan only: each turns a switch on in the configurations of current main, which have other numbers of states for it, and adds no property.

### The masks (`Masks.tla`)

One `Thread#raise` at most per thread. The waits have two threads, the rest one and a sender. The original mask checks and the #60674 design were checked with TLC and manyan; the replay and combined `masks` configuration were checked with manyan. Counts of violations are states in the original TLC trace, not distinct states explored.

| Configuration | Result |
|---|---|
| `masks` | direct throw, transaction, replacement checkin, guarded checkin and disconnect, query, and reconnect and cache calls with and without a caller's mask. Both values of `restore_transactions`, either adapter lock and always the owner check on a replacement. `MaskNotWeakened`, `InsideCleared`, `MonitorExited`, `NoLeakedSocket`, `Delivered`, `TransactionsRestored`, `CacheReturned` and `Prompt` hold, 2,052 states |
| `monitor_wait`, `before_60654_wait` | `WaitMasked`, the lock properties and `Delivered` hold with and without a caller's mask on main, 3,007 states, and without one before #60654, 1,955 states |
| `before_60644`, `before_60644_leak` | old owner check: `MaskNotWeakened`, `NoLeakedSocket` violated in 11 and 14 states |
| `before_60654`, `before_60654_leak` | old monitor: the same in 14 and 22 states |
| `before_60674_reconnect`, `before_60674_cache` | old reconnect and cache yield with an application's `:never`: `MaskNotWeakened` violated in 9 and 7 states |
| `owner_bare`, `monitor_bare`, `monitor_late` | without the fallback, `InsideCleared` and `MonitorExited` violated in 9 and 12 states; with a gap after enter, `MonitorExited` in 10 |
| `monitor_interruptible`, `monitor_blocking` | with `:on_blocking` for the wait, `WaitInterruptible`, `MonitorExited` and `Delivered` hold without a caller's mask, 2,547 states; with one, `MaskNotWeakened` violated in 8 |
| `reconnect_bare`, `cache_bare` | no fallback on an interrupt as cleanup starts: `TransactionsRestored` and `CacheReturned` violated in 12 and 10 states |
| `cache_late`, `cache_double` | drop the checkout mask before setting the flag, or leave the flag set through checkin: `CacheReturned` violated in 6 and 17 states |
| `reconnect_slow`, `cache_slow` | leave the whole block masked: `Prompt` violated in 9 and 6 states |

### `abandon_connection` (`Abandon.tla`)

Every path and both locks, one interrupt. Checked with TLC and manyan, with the same results, up to `1fa2c6c` of this repository; the replays of #59822 and #60738 rename those configurations and were checked with manyan only. Counts of violations are states in the trace.

| Configuration | Result |
|---|---|
| `abandon_main` | main, with and without the caller's mask, no line hook: every property, `RollbackEndsTransaction` included, holds, 2,843 states |
| `abandon_masked` | the head, #59822 and main inside the caller's `:never`, with a line hook: every property holds, 2,922 states |
| `abandon_gap`, `abandon_gap_write` | main with a line hook at the write back: `ManagerRestored` violated in 32 states, `NoWriteEscapesRollback` in 35 |
| `abandon_fallback` | main with the `rescue Exception` fallback, a line hook, and both masks: every property holds, 2,899 states. One interrupt only: a second in the rescue has the same gap |
| `before_59822`, `before_59822_write` | #59822's head, `218cc3ff974`, no caller's mask: `ManagerRestored` violated in 26 states, `NoWriteEscapesRollback` in 41 |
| `before_60738` | #59822 as merged, `abandon!` before `disconnect!`: `RollbackEndsTransaction` violated in 17 states |

A mutation of `abandon_main` that writes the empty manager back violates `ManagerRestored`.

### Server checks (`7e7389cdaaad`)

| Configuration | Meaning | Result |
|---|---|---|
| `main` | `NoWaitOutsideTx`, `CommitReachesTransaction`, `CommitMeansCommitted`, `RolledBackStaysOut`, `NoLeakedSocket`, `ThrownAwayIsRemoved`, `NoAutocommit`, `NoStrayTransaction`, `CheckedInClean`, `HolderOwns` and the three of checkouts and `disconnect!` | holds, 62,264 states |
| `main_lost_connection` | a backend the server ends, where the application may rescue a `StandardError`: the same | holds, 293,968 states |
| `main_failed_connect` | no interrupt: the server ends the connection being configured, and the application rescues the error. `NoAutocommit` | holds, 15,507 states |
| `main_reconnect_two_interrupts` | two interrupts, where the application also calls `reconnect!` itself (`restore_transactions: false`), and may rescue the interrupt of a reconnect that failed: every property of `main` | holds, 872,061 states |
| `main_rescues_thrown` | two interrupts, where the application may also rescue the interrupt of a reconnect that failed, and around a block that threw the connection away: every property of `main` | holds, 817,531 states |
| `main_three_interrupts` | three interrupts: those of `main` but `CommitReachesTransaction`, which three interrupts break (`main_three_interrupts_commit`, below), and `RolledBackStaysOut`, which the model cannot say of three | holds, 7,578,782 states |
| `main_four_interrupts`, `main_four_interrupts_clean` | four interrupts or kills in transaction blocks, where the application may rescue the interrupt of a reconnect that failed: `NoAutocommit` and `CommitMeansCommitted`; and four where it may not: `NoStrayTransaction` and `CheckedInClean` | hold, 7,930,837 and 48,627,592 states |
| `pool_main` | two clients: `NoWaitOutsideTx`, `NoCheckoutBehindAbandoned`, `NoCheckoutBehindStall`, `HolderOwns`, `DisconnectNeverWaits` | holds, 7,760,341 states |
| `stalled_main` | two clients, and a server that may stop answering: `NoTimeoutBehindStall`, and `HolderOwns`, `NoWaitOutsideTx`, `NoCheckoutBehindAbandoned` and `DisconnectNeverWaits` | holds, 15,520,682 states |

`main_two_interrupts`, `main_lost_transactions` and `main_reconnect` held, 813,855, 62,264 and 66,413 states, and are deleted: `main_rescues_thrown` and `main_reconnect_two_interrupts` have their constants with more rescues, request shapes or interrupts, each of which only adds a disjunct in `Interrupt.tla`, and check the same properties or more.

### Open in the server checks

| Configuration | Meaning | Result |
|---|---|---|
| `main_orphan`, `main_backends`, `main_orphan_lock`, `pool_main_backends` | each reconnect leaves the statement running | `NoOrphan`, `BackendsBounded`, `OrphanNeverBlocks` and `BackendsBounded` violated in 34, 39, 58 and 51 states |
| `main_no_flush_orphan`, `main_no_flush_backends`, `main_no_flush_orphan_lock` | the same without `flush` | violated in 35, 39 and 58 states |
| `main_three_interrupts_commit`, `main_four_interrupts_commit` | three and four interrupts before a `COMMIT`, which lose nothing the block was told it wrote, in the ways #60597 leaves | `CommitReachesTransaction` violated in 100 and 77 states |
| `main_waits_in_tx` | a rescued timeout inside a transaction | `NoWaitInTx` violated in 47 states |
| `stalled_main_waits` | the server may stop answering | `NoCheckoutBehindStall` violated in 13 states: the wait behind the `preconnect` is still there, bounded, and no longer raises |

### Replays

| Configuration | Meaning | Result |
|---|---|---|
| `before_60105`, `before_60105_starved` | #60105 and its three changes off | `NoWaitOutsideTx` and `NoCheckoutBehindAbandoned` violated in 28 and 31 states |
| `before_60105_lost_connection` | the same, no interrupt: the server ends one backend, and the application may rescue a `StandardError` | `CommitReachesTransaction` violated in 64 states |
| `before_60105_savepoint` | without A | `RolledBackStaysOut` violated in 71 states |
| `before_60105_commit_elsewhere`, `before_60105_commit_lost` | without B | `CommitReachesTransaction` and `CommitMeansCommitted` violated in 67 and 76 states |
| `before_60105_leak` | without D | `NoLeakedSocket` violated in 25 states |
| `held_before_60105_no_flush`, `held_before_60105_two_interrupts_commit` | not replays: where #60105 made main worse, before it no orphan without `flush`, and a `COMMIT` that waits instead of reconnecting | hold, 28,560 and 748,355 states |
| `before_60545` | without C | `NoStrayTransaction` violated in 45 states |
| `before_60561` | `599c887858bc`: two interrupts, B as #60105 has it | `CommitReachesTransaction` violated in 68 states |
| `before_60562` | `2a215b2ee499`, without E: the application may rescue the interrupt of a reconnect that failed | `NoAutocommit` violated in 46 states |
| `before_60564`, `before_60564_rescues_thrown` | `b838d9f53831`, without F: two interrupts; and an application that rescues around a block that threw the connection away, as `main_rescues_thrown` | `NoLeakedSocket` and `NoAutocommit` violated in 39 and 75 states |
| `before_60594` | `bc6dccadaa84`, without G: an interrupt in the `ensure` of `within_new_transaction`, before `throw_away!` defers interrupts, after one once the block returned, before `commit_transaction` is called | `NoStrayTransaction` violated in 55 states |
| `exception_mask` | G with `Exception => :never`, which does not defer a kill | `CheckedInClean` violated in 49 states |
| `before_59172`, `before_59172_raises` | `aad9b0aff4c7`, without `FixStall`: the server may stop answering | `NoCheckoutBehindStall` and `NoTimeoutBehindStall` violated in 13 and 14 states |
| `before_60597` | `1540b32b617f`, without `Fix60597`: `main_three_interrupts_commit` | `CommitReachesTransaction` violated in 87 states |
| `before_60598` | `3d88a5c20e4f`, G as #60594 has it: two interrupts, where the application rescues around the inner block, one of them once a block with `requires_new: true` returned, before its `commit_transaction` is called | `CommitMeansCommitted` violated in 66 states |

`before_60562_failed_connect` (no interrupt: a failed connect the application rescues, 53 states) and `before_60594_three_interrupts` (two interrupts from `BEGIN` and a third before the mask, 51 states) reached the property of the replay beside them by another route, and are deleted; the second's trace is drawn under #60545 below. `held_before_60105_two_interrupts_commit` is kept in `bin/check`, 8 s with manyan: it is the only check that the `COMMIT` before #60105 waited, which is what #60561 went back to.

Every switch these replays turn off is still the code of rails/rails main at `13f677740e2`: `active?` and `rollback_savepoint_transaction` of the PostgreSQL adapter, `@committing_dirty`, `@begin_sent`, the `disconnect!` of `reap`, `keep_transactions_on_failure`, `throw_away!`, the `ensure` of `within_new_transaction`, the `verify!` of `materialize_transactions` and the `verify` of `commit_transaction`, and `@maintaining` with its times. So no replay is retired.

### The shapes of #60562 and #60564 that do not hold

| Configuration | Meaning | Result |
|---|---|---|
| `keep_transactions_unmasked`, `keep_transactions_thrown` | E without the mask; and where the application also rescues around a block that threw the connection away | `NoAutocommit` violated in 51 and 86 states |
| `thrown_away_remove_first`, `thrown_away_mark_last`, `thrown_away_invalidate_only` | three shapes of `FixF` that do not hold | `NoLeakedSocket` violated in 52, 88 and 52 states |

These were checked on the cancel, as the designs were, before E and F merged. The checks of E and `FixF` that held there, `keep_transactions` with three variants, `thrown_away` with four and `fixed_all` with one, 25,646 to 645,277 states, are deleted: both merged and main checks them (`main_reconnect_two_interrupts`, `main_rescues_thrown`, `main_four_interrupts`). So are `fixed_lost_transactions`, `fixed_thrown`, `fixed_two_interrupts_leak` and `fixed_lost_connection_leak`, 46 to 87 states, which are `before_60562`, `before_60564_rescues_thrown` and `before_60564` again on the cancel.

### The cancel that is left out

`fixed` is #60105 at `6ad658931228`: A to D and a cancel in `reconnect` and `disconnect!`, with a deadline. B is as #60105 merged it, and E and F are off unless the row says so. These configurations, and the shapes of #60562 and #60564 above, have no interrupt outside the rescue of `within_new_transaction` (`Outside`). With two interrupts they leave out `NoStrayTransaction`, and `fixed_two_interrupts` also `OrphanNeverBlocks`: a `Thread#raise` in a thread that is being killed takes the place of the kill, so the thread goes on to its next request, which the model did not have before.

| Configuration | Meaning | Result |
|---|---|---|
| `fixed`, `fixed_blocking_cancel`, `pool_fixed` | the cancel, bounded or blocking, on a server that answers: every property but `NoWaitInTx` | hold, 24,592, 24,592 and 944,397 states |
| `fixed_two_interrupts`, `fixed_lost_connection` | the same with two interrupts, and with a backend the server ends: every property but `NoWaitInTx` and `NoLeakedSocket`, and with two interrupts but `CommitReachesTransaction`, `NoStrayTransaction` and `OrphanNeverBlocks` | hold, 161,070 and 102,937 states |
| `stalled_fixed`, `pool_stalled_fixed` | the server may stop answering, and the bounded cancel gives up: `DisconnectNeverWaits`, `BackendsBounded`, `OrphanNeverBlocks` | hold, 51,273 and 2,057,470 states |
| `stalled_fixed_orphan`, `pool_stalled_fixed_checkout`, `stalled_fixed_blocking_cancel` | the same; and the blocking cancel | `NoOrphan`, `NoCheckoutBehindStall` and `DisconnectNeverWaits` violated in 33, 12 and 21 states |
| `fixed_waits_in_tx` | a rescued timeout inside a transaction | `NoWaitInTx` violated in 45 states |

The limits of the cancel built on top of it are deleted, their switches kept: a bounded cancel that gives up on a server that answers too late (`fixed_late_cancel`, which held with everything but the three of the orphan, 59,309 states, and its three that violated them), no cancel at all (`fixed_skipped_cancel`, 58,269 states, and its three), and the cancel in `reconnect` only (`cancel_on_reconnect_orphan`, `NoOrphan` violated in 32 states, and `stalled_cancel_on_reconnect`, which held `DisconnectNeverWaits`, 5,232,554 states, checked once). [The open finding](#each-reconnect-leaves-the-abandoned-statement-running) keeps what they showed.

### `Mysql2Adapter` and `TrilogyAdapter`

| Configuration | Meaning | Result |
|---|---|---|
| `mysql` | the two adapters as the request describes them, with B, C, D and E, which are in code every adapter shares (B as #60561 has it, where `query_in_progress?` is false): `NoWaitOutsideTx`, `NoWaitInTx`, `RolledBackStaysOut`, `CommitReachesTransaction`, `CommitMeansCommitted`, `NoStrayTransaction`, `NoLeakedSocket` and the checkouts | holds, 108,127 states |
| `mysql_orphan`, `mysql_backends`, `mysql_orphan_lock` | the same | `NoOrphan`, `BackendsBounded` and `OrphanNeverBlocks` violated in 34, 39 and 58 states |


### Checked once, not in `bin/check`

These have more than a million states, so they are not in `bin/check`. Each was checked with manyan when it was moved out, those with a pool again with #59172, and those of main again with #60597; the tables above say what each checks.

| Configuration | Result |
|---|---|
| `main_four_interrupts` | holds, 7,930,837 states |
| `pool_main` | holds, 7,760,341 states |
| `pool_stalled_fixed` | holds, 2,057,470 states |
| `stalled_main` | holds, 15,520,682 states |
| `main_three_interrupts` | holds, 7,578,782 states |
| `main_four_interrupts_clean` | holds, 48,627,592 states |

## Replays

### #60105 and #60545

**What it fixes.** Before it the next use of the connection waited in `active?` or in `discard_results` for the abandoned statement (`before_60105`), and a checkout queued behind the `preconnect` that waited there (`before_60105_starved`). On main neither happens, in every interleaving of `main` and `pool_main`.

`before_60105`, a thread killed in `get_result` with its connection leased, and the `reap` that finds it:

```mermaid
sequenceDiagram
  autonumber
  participant T as client thread<br/>lease_connection, execute_intent
  participant R as reaper thread<br/>ConnectionPool#35;reap
  participant B as backend<br/>on the server
  Note over T: holds @lock
  T->>B: perform_query: send_query
  T->>T: Thread#35;kill in get_result:<br/>the thread ends, and owns the connection
  Note over R: holds @reaper_lock and the monitor
  R->>R: conn.in_use? and !conn.owner.alive?:<br/>conn.steal!
  Note over R: holds @reaper_lock, and @lock in active?
  alt before #35;60105
    rect rgb(255, 225, 225)
      R->>B: conn.active?: @raw_connection.query "#59;"<br/>waits for the abandoned statement
      Note over R,B: ✗ NoWaitOutsideTx
    end
  else since #35;60105
    R->>R: conn.active?:<br/>return false if query_in_progress?
    R->>R: remove conn
    R->>B: conn.disconnect!: @raw_connection.close
  end
```

`before_60105_starved`, a `keep_alive` on the connection that came back with the statement, and the next checkout:

```mermaid
sequenceDiagram
  autonumber
  participant A as client thread<br/>with_connection
  participant R as reaper thread<br/>ConnectionPool#35;keep_alive
  participant B as backend<br/>on the server
  Note over A: holds @lock
  A->>B: perform_query: send_query
  A->>A: an interrupt in get_result:<br/>rescue Exception, @verified = false
  Note over A: checkin: holds @lock and the monitor
  A->>A: conn.expire, @available.add conn
  Note over A: holds no lock
  Note over R: holds @reaper_lock and the monitor
  R->>R: checkout_for_maintenance:<br/>@maintaining += 1, conn.lease
  Note over R: holds @reaper_lock, and @lock in active?
  alt before #35;60105
    R->>B: conn.active?: @raw_connection.query "#59;"<br/>waits for the abandoned statement
    Note over A: holds the monitor
    rect rgb(255, 225, 225)
      A->>A: checkout: try_to_queue_for_background_connection,<br/>@available.poll(checkout_timeout)
      Note over A,R: ✗ NoCheckoutBehindAbandoned: the pool has room
    end
  else since #35;60105
    R->>R: conn.active?:<br/>return false if query_in_progress?
    R->>B: conn.disconnect!: @raw_connection.close
    Note over R: holds @reaper_lock and the monitor
    R->>A: return_from_maintenance: @available.add_back(conn),<br/>@maintaining -= 1
    Note over A: holds the monitor
    A->>A: checkout: @available.poll, conn.lease
  end
```

On main both end with a `close` that leaves the statement running on its backend: that is the first open finding below.

Not in the model: with a pinned connection `checkout` calls `verify` inside the pool's monitor, so before #60105 every user of the pool waited, `pool.stat` included. #60105 fixes that too (`abandoned_query_test.rb`).

**Change A.** With `active?` false while the statement runs, `SavepointTransaction#rollback`, which is `rollback_to_savepoint(name) if active?`, sent no `ROLLBACK TO SAVEPOINT`, and the outer `COMMIT` committed what a block that timed out wrote (`before_60105_savepoint`). `PostgreSQLAdapter#rollback_savepoint_transaction` now calls `cancel_any_running_query` and `discard_results` first.

`before_60105_savepoint`, an interrupt in a block with `requires_new: true`, which the application rescues around that block:

```mermaid
sequenceDiagram
  autonumber
  participant T as application thread<br/>transaction do, transaction(requires_new: true)
  participant B as backend<br/>on the server
  Note over T: holds @lock
  T->>B: BEGIN and a write of the outer block
  T->>B: the inner block: SAVEPOINT,<br/>then its write: send_query
  T->>T: an interrupt in get_result: rescue Exception,<br/>@verified = false, dirty_current_transaction
  T->>T: within_new_transaction: rescue Exception,<br/>rollback_transaction, SavepointTransaction#35;rollback
  alt #35;60105 without change A
    T->>T: rollback_savepoint_transaction:<br/>rollback_to_savepoint(name) if active?, which is false
    T->>T: the block of the application goes on:<br/>commit_transaction
    rect rgb(255, 225, 225)
      T->>B: commit_db_transaction: discard_results<br/>waits for the write, COMMIT
      Note over T,B: ✗ RolledBackStaysOut: the write of<br/>the inner block is committed
    end
  else since #35;60105
    T->>B: rollback_savepoint_transaction: cancel_any_running_query,<br/>@raw_connection.cancel
    B-->>T: @raw_connection.discard_results: the error
    T->>B: super: active? is true,<br/>rollback_to_savepoint(name)
    T->>T: the block of the application goes on:<br/>commit_transaction
    T->>B: commit_db_transaction: COMMIT,<br/>without the write of the inner block
  end
```

**Change B.** The application rescues the timeout of a statement inside a transaction block, and the block returns. `commit_transaction` pops the transaction before it sends `COMMIT`, so `reconnect_can_restore_state?` saw an empty stack, `verify!` reconnected, and `COMMIT` succeeded on a connection that has no transaction (`before_60105_commit_elsewhere`, `before_60105_commit_lost`). `before_60105_lost_connection` is the same without an interrupt, and was on main: the server ends the connection, the application rescues `ConnectionFailed` from its next statement, and `COMMIT` reconnects and returns. `TransactionManager#restorable?` is now false while `commit_transaction` commits a transaction that is dirty.

`before_60105_commit_elsewhere`, an interrupt that the application rescues inside the block:

```mermaid
sequenceDiagram
  autonumber
  participant T as application thread<br/>transaction do
  participant B1 as backend 1<br/>of the first socket
  participant B2 as backend 2<br/>of the second
  Note over T: holds @lock
  T->>B1: BEGIN, then a write: send_query
  T->>T: an interrupt in get_result: rescue Exception,<br/>@verified = false, dirty_current_transaction
  T->>T: the application rescues it, the block returns:<br/>commit_transaction, @stack.pop
  alt #35;60105 without change B
    T->>T: commit_db_transaction: restorable? is true<br/>of an empty @stack, skip_verification? is false
    T--xB1: verify!, active? is false, reconnect!:<br/>@raw_connection.reset
    T->>B2: configure_connection
    rect rgb(255, 225, 225)
      T->>B2: perform_query: COMMIT
      Note over T,B2: ✗ CommitReachesTransaction: backend 2<br/>has no transaction
    end
  else since #35;60105
    T->>T: @committing_dirty = transaction.dirty?,<br/>which is true
    T->>T: commit_db_transaction: restorable? is false,<br/>skip_verification? is true
    T->>B1: perform_query: discard_results<br/>waits for the write, COMMIT
    T->>T: ensure: @committing_dirty = false
  end
```

**Change D.** `reap` removes a connection when `active?` is false, on the assumption that it is dead, and nothing closed the socket of a live one (`before_60105_leak`). `reap` now calls `disconnect!` on a connection it removes.

`before_60105_leak`, a thread killed while `configure_connection` waits for its query:

```mermaid
sequenceDiagram
  autonumber
  participant T as client thread<br/>lease_connection, reconnect!
  participant R as reaper thread<br/>ConnectionPool#35;reap
  participant B as backend<br/>on the server
  Note over T: holds @lock
  T->>B: attempt_configure_connection:<br/>configure_connection, send_query
  T->>T: Thread#35;kill in get_result: no rescue runs,<br/>the thread ends, and owns the connection
  Note over R: holds @reaper_lock and the monitor
  R->>R: conn.in_use? and !conn.owner.alive?:<br/>conn.steal!
  Note over R: holds @reaper_lock
  R->>R: conn.active? is false:<br/>query_in_progress?
  alt #35;60105 without change D
    rect rgb(255, 225, 225)
      R->>R: remove conn, and nothing else
      Note over R,B: ✗ NoLeakedSocket: the socket is open
    end
  else since #35;60105
    R->>R: remove conn
    R->>B: conn.disconnect!: @raw_connection.close
  end
```

The merge changes `activerecord/lib` exactly as the pull request's head `873ed8c533f6` did, and the three changes have the shapes of the model's switches.

**Change C, #60545.** `RealTransaction#materialize!` sends `BEGIN` and then sets `@materialized`. An interrupt between the two left a transaction on the server that `rollback` skipped, since it was not `materialized?` (`before_60545`). The connection went back to the pool inside a transaction: the next request's statements ran in it and were never committed, and its locks stayed until something reset the connection. `materialize!` now records that its `BEGIN` was sent, clears that when `BEGIN` raises a `StandardError`, and `rollback` and `commit` send their statement when either flag is set.

`before_60545`, an interrupt once the reply of `BEGIN` is read:

```mermaid
sequenceDiagram
  autonumber
  participant T as application thread<br/>transaction do, then the next request
  participant B as backend<br/>on the server
  Note over T: holds @lock
  T->>B: materialize_transactions, RealTransaction#35;materialize!:<br/>begin_db_transaction, BEGIN
  B-->>T: its result
  T->>T: an interrupt before super<br/>sets @materialized = true
  T->>T: within_new_transaction: rescue Exception,<br/>rollback_transaction
  alt before #35;60545
    T->>T: RealTransaction#35;rollback: materialized? is false,<br/>no rollback_db_transaction
    Note over T: holds no lock
    T->>T: release_connection: checkin conn,<br/>and the checkout of the next request
    Note over T: holds @lock
    rect rgb(255, 225, 225)
      T->>B: a query outside any transaction block:<br/>perform_query
      Note over T,B: ✗ NoStrayTransaction: it runs in<br/>the transaction of that BEGIN
    end
  else since #35;60545
    T->>T: RealTransaction#35;rollback: materialized? is false,<br/>@begin_sent is true
    T->>B: rollback_db_transaction: ROLLBACK
  end
```

An interrupt while the reply of `BEGIN` is on its way was the same finding before #60105, and #60105 fixed it without C: the connection goes back to the pool with a command in progress, so its next use reconnects, and the backend that got the `BEGIN` ends when the socket closes. With interrupts only at that step the model holds `NoStrayTransaction` without C on `bd1d29a32690` and not before #60105 (checked once, with a guard on `Interrupt` that is not committed).

With three interrupts C was not enough (`before_60594_three_interrupts`, a configuration until it was deleted as another route to the property of `before_60594`): one after `BEGIN`, one at the start of the rollback, before it sends `ROLLBACK`, and one in the `ensure` of `within_new_transaction` before `throw_away!` defers interrupts. Nothing of `throw_away!` ran, and the connection went back to the pool inside the transaction. #60564 did not cover the third: its mask begins inside `throw_away!`. Two interrupts were enough when the first arrives once the block returned (`before_60594`). [#60594](#60594-an-interrupt-before-throw_away-deferred-interrupts-left-the-transaction-open) fixes both.

Three interrupts, on `bc6dccadaa84`:

```mermaid
sequenceDiagram
  autonumber
  participant T as application thread<br/>transaction do, then the next request
  participant B as backend<br/>on the server
  Note over T: holds @lock
  T->>B: RealTransaction#35;materialize!: @begin_sent = true,<br/>begin_db_transaction, BEGIN
  B-->>T: its result
  T->>T: interrupt 1, before @materialized = true:<br/>rescue Exception, rollback_transaction
  T->>T: interrupt 2, in RealTransaction#35;rollback before<br/>its ROLLBACK is sent: ensure, @stack.pop
  T->>T: the ensure of within_new_transaction:<br/>@connection.throw_away!
  T->>T: interrupt 3, as throw_away! is called,<br/>before Thread.handle_interrupt
  Note over T: holds no lock
  T->>T: release_connection: checkin conn,<br/>and the checkout of the next request
  Note over T: holds @lock
  rect rgb(255, 225, 225)
    T->>B: a query outside any transaction block:<br/>perform_query
    Note over T,B: ✗ NoStrayTransaction: it runs in<br/>the transaction of that BEGIN
  end
```

### #60561: a second interrupt kept the transaction clean, and its `COMMIT` reconnected

`before_60561`, on `599c887858bc`: the first interrupt abandons a statement of a transaction that sent nothing else. The `rescue Exception` of `perform_sync_attempt` clears `@verified` and then calls `dirty_current_transaction`; a second interrupt between the two leaves the transaction clean. The application rescues it and the block returns. Change B looked at `dirty?` only, so the `COMMIT` reconnected, succeeded on a connection that has no transaction, and the block returned with nothing committed. Before #60105 the `COMMIT` waited for the statement instead (`held_before_60105_two_interrupts_commit` holds).

```mermaid
sequenceDiagram
    autonumber
    participant App as Application thread
    participant TM as TransactionManager
    participant Ad as PostgreSQLAdapter
    participant B1 as PG backend 1
    participant B2 as PG backend 2
    Note over App,Ad: the thread holds the adapter's @lock from transaction do to its last line
    App->>Ad: execute(INSERT), the first statement of the block
    Ad->>B1: BEGIN, then INSERT is sent
    Note over App,Ad: interrupt 1 (Timeout) in get_result, the INSERT still runs
    Ad->>Ad: rescue Exception in perform_sync_attempt sets @verified = false
    Note over App,Ad: interrupt 2 before dirty_current_transaction, so the transaction stays clean
    App->>TM: the block rescues and returns, commit_transaction
    TM->>TM: @stack.pop, @committing_dirty = dirty? is false
    TM->>Ad: commit_db_transaction
    Ad->>Ad: restorable? is true and query_in_progress? is true, so verify! and reconnect!
    Ad-xB1: reset closes the socket, the INSERT runs on and rolls back
    rect rgb(255, 225, 225)
        Ad->>B2: COMMIT on a connection that has no transaction
        Note over Ad,B2: ✗ CommitReachesTransaction: COMMIT succeeds,<br/>the block returns, nothing is committed
    end
```

**The fix**, merged as `2a215b2ee499` with the shape the model checked (`FixB = "in_flight"`). `@committing_dirty` is also true when the transaction is materialized and the connection has a query in progress: an abandoned query is the one way a transaction that sent a statement stays clean. `query_in_progress?` is now a method of every adapter, false unless the adapter knows better, so on MySQL B is what it was. The `COMMIT` goes to the old connection: it waits for the statement and commits, as before #60105. The pull request also documents `statement_timeout` as what bounds a query that an interrupt abandoned.

`commit_transaction` before:

```mermaid
sequenceDiagram
    autonumber
    participant TM as TransactionManager
    participant Ad as PostgreSQLAdapter
    participant PG as PostgreSQL
    Note over TM,Ad: holds the adapter's @lock
    TM->>TM: @stack.pop
    TM->>TM: @committing_dirty = transaction.dirty?
    TM->>Ad: transaction.commit, commit_db_transaction
    Ad->>TM: reconnect_can_restore_state? asks restorable?
    TM-->>Ad: true when the transaction is clean, also with a query in flight
    Ad->>PG: skip_verification? is false, verify!, reconnect!, then COMMIT on the new connection
    TM->>TM: ensure @committing_dirty = false
```

and after:

```mermaid
sequenceDiagram
    autonumber
    participant TM as TransactionManager
    participant Ad as PostgreSQLAdapter
    participant PG as PostgreSQL
    Note over TM,Ad: holds the adapter's @lock
    TM->>TM: @stack.pop
    TM->>Ad: query_in_progress? (public now, false on other adapters)
    Ad-->>TM: true while PQTRANS_ACTIVE
    TM->>TM: @committing_dirty = dirty? or (materialized? and query_in_progress?)
    TM->>Ad: transaction.commit, commit_db_transaction
    Ad->>TM: reconnect_can_restore_state? asks restorable?
    TM-->>Ad: false, so no verify! and no reconnect
    Ad->>PG: discard_results waits for the abandoned statement, then COMMIT on the same connection
    TM->>TM: ensure @committing_dirty = false
```

An interrupt inside the fix has nothing to break: it is one assignment, and the `ensure` that clears the flag was there already. `CommitReachesTransaction` holds on main with two interrupts (`main_rescues_thrown`, `main_reconnect_two_interrupts`).

**What it leaves, with four interrupts** (`main_four_interrupts_commit`). After the two interrupts the block sends another statement, whose `verify!` reconnects and restores the transaction, which drops the abandoned `INSERT`, as it does with two interrupts. A third interrupt arrives while `configure_connection` waits on the new socket, and a fourth inside the `disconnect!` of the rescue, before it closes that socket. The application rescues it and the block returns. `query_in_progress?` is true of the configure query, so the `COMMIT` skips `verify!` in spite of `@needs_reconnect` and goes to the new socket, which never got a `BEGIN`. Nothing is lost that the block was told it wrote (`CommitMeansCommitted` holds in `main_four_interrupts`): with the reconnect done, the `COMMIT` would commit an empty transaction instead. So this is not a finding, and has no Ruby test.

**And with three** (`before_60597`, which #60597 fixed), by another way to the same end. After the two interrupts the block sends another statement, whose `verify!` begins the reconnect that restores the transaction. The third interrupt arrives inside it, before `reconnect` resets the socket. The rescue of `attempt_configure_connection` disconnects, `keep_transactions_on_failure` puts the transaction back and sets `@needs_reconnect`, the application rescues the interrupt and the block returns. `commit_transaction` pops the transaction and asks `query_in_progress?`, which is false now: there is no socket. The transaction is clean, so the `COMMIT` may reconnect, and it does. Nothing is restored, since the stack is empty, and the `COMMIT` goes to a backend that never got a `BEGIN`.

```mermaid
sequenceDiagram
    autonumber
    participant App as Application thread
    participant TM as TransactionManager
    participant Ad as PostgreSQLAdapter
    participant B1 as PG backend 1
    participant B2 as PG backend 2
    Note over App,Ad: the thread holds the adapter's @lock from transaction do to its last line
    App->>Ad: execute(INSERT), the first statement of the block
    Ad->>B1: BEGIN, then INSERT is sent
    Note over App,Ad: interrupt 1 in get_result, the INSERT still runs
    Ad->>Ad: rescue Exception in perform_sync_attempt sets @verified = false
    Note over App,Ad: interrupt 2 before dirty_current_transaction, so the transaction stays clean
    App->>Ad: the block rescues, execute(a second statement)
    Ad->>Ad: verify!, reconnect!(restore_transactions: true)
    Note over App,Ad: interrupt 3 in attempt_configure_connection, before reconnect
    Ad->>B1: rescue Exception: disconnect! closes the socket, the INSERT is never committed
    Ad->>Ad: keep_transactions_on_failure puts the transaction back, @needs_reconnect = true
    App->>TM: the block rescues and returns, commit_transaction
    TM->>TM: @stack.pop
    TM->>Ad: query_in_progress?
    Ad-->>TM: false, @raw_connection is nil
    TM->>Ad: @committing_dirty = false, commit_db_transaction
    Ad->>B2: verify! reconnects and restores nothing, then COMMIT
    Note over Ad,B2: ✗ CommitReachesTransaction: backend 2 has no transaction.<br/>No statement of the block was acknowledged
```

Neither statement returned to the block: each raised the interrupt that the block rescued, and `CommitMeansCommitted` holds with three interrupts (`main_three_interrupts`). Without the third interrupt that reconnect restores the transaction on backend 2 without the `INSERT`, as above, and the `COMMIT` commits what came after; here nothing came after, and the block cannot tell a `COMMIT` of nothing from a `COMMIT` outside a transaction. So this is not a finding either, and has no Ruby test. A property that saw it would have to say that a `COMMIT` is never sent outside a transaction, and what PostgreSQL answers to that is a warning. [#60597](#60597-a-commit-reconnected-once-its-transaction-was-popped) takes this trace away, and leaves two others of three interrupts (`main_three_interrupts_commit`).

### #60562: a block that rescued a failed connect went on outside any transaction

`before_60562`, on `2a215b2ee499`: `reconnect!` fails while it connects for the first `BEGIN` of a block. Either an interrupt arrives, or, with no interrupt, the server ends the new connection while `configure_connection` runs and the retries are used up. The `rescue Exception` of `attempt_configure_connection` calls `disconnect!`, whose `reset_transaction` replaces the `TransactionManager`. An application that rescues the exception inside the block goes on with an adapter that has no transaction: its next statement is committed at once, and a rollback of the block undoes nothing. #60301 keeps the transactions across a retry of `reconnect!`, and the `disconnect!` after it dropped them.

```mermaid
sequenceDiagram
    autonumber
    participant App as Application thread
    participant Ad as Adapter
    participant TM as TransactionManager of the block
    participant PG as PostgreSQL
    Note over App,Ad: the thread holds the adapter's @lock for the whole block
    App->>TM: transaction do, lazy, nothing sent yet
    App->>Ad: execute(INSERT 1)
    Ad->>Ad: materialize needs a connection, verify!, reconnect!(restore_transactions: true)
    Ad->>PG: connect
    Ad->>Ad: reset_transaction sets the block's manager aside
    Ad-xPG: configure_connection fails, the server ends the backend or an interrupt arrives
    Ad->>Ad: rescue in reset_transaction puts the block's manager back
    rect rgb(255, 225, 225)
        Ad->>Ad: rescue Exception in attempt_configure_connection calls disconnect!
        Note over Ad,TM: ✗ NoAutocommit: disconnect! does reset_transaction,<br/>@transaction_manager is a new, empty one
    end
    App->>Ad: the block rescues the error, execute(INSERT 2)
    Ad->>PG: no open transaction, so connect and INSERT 2 with no BEGIN, committed at once
    App->>TM: raise ActiveRecord::Rollback, rollback of a transaction that sent nothing undoes nothing
```

**The fix**, merged as `96a9114192cb`. `keep_transactions_on_failure` wraps `attempt_configure_connection` in `reconnect!`. With `restore_transactions: true` it remembers the `TransactionManager` it found, and its `rescue Exception` puts it back, sets `@needs_reconnect` and raises again; the next query of the block reconnects and restores the transactions, or raises if they cannot be restored. `@needs_reconnect` is there because the transactions may say `materialized?` of a socket that got no `BEGIN`: an interrupt can leave the `disconnect!` of the inner rescue before it closes anything.

The rescue is two assignments, and an interrupt before the first would lose the transactions again (`keep_transactions_unmasked`). So interrupts are deferred around it, as `ThreadMonitor#synchronize` did before #60654: `Thread.handle_interrupt(Object => :never)` outside, `:immediate` around the block. An interrupt that arrives while the rescue runs is raised when the mask ends, in place of the exception on its way, with the transactions back. It is `Object`, because `Exception` does not defer `Thread#kill`.

`reconnect!(restore_transactions: true)` that fails, before:

```mermaid
sequenceDiagram
    autonumber
    participant Cal as verify!
    participant Ad as Adapter#35;reconnect!
    participant ACC as attempt_configure_connection
    participant PG as PostgreSQL
    Note over Cal,ACC: holds the adapter's @lock, no interrupt mask
    Cal->>Ad: reconnect!(restore_transactions: true)
    Ad->>ACC: block
    ACC->>PG: reconnect, then reset_transaction(restore: true) with configure_connection
    PG--xACC: error or interrupt
    ACC->>ACC: rescue Exception calls disconnect!, which replaces @transaction_manager
    ACC-->>Ad: raise
    Ad-->>Cal: raise, with an empty TransactionManager
```

and after:

```mermaid
sequenceDiagram
    autonumber
    participant Cal as verify!
    participant Ad as Adapter#35;reconnect!
    participant KT as keep_transactions_on_failure
    participant ACC as attempt_configure_connection
    participant PG as PostgreSQL
    Note over Cal,ACC: holds the adapter's @lock
    Cal->>Ad: reconnect!(restore_transactions: true)
    Ad->>KT: restore_transactions is true
    KT->>KT: transactions = @transaction_manager
    Note over KT,ACC: Thread.handle_interrupt(Object => :never), with :immediate around the block
    KT->>ACC: block
    ACC->>PG: reconnect, then reset_transaction(restore: true) with configure_connection
    PG--xACC: error or interrupt
    ACC->>ACC: rescue Exception calls disconnect!, which replaces @transaction_manager
    ACC-->>KT: raise, the :immediate block is left, interrupts are deferred from here
    KT->>KT: rescue Exception puts transactions back, @needs_reconnect = true
    Note over KT,ACC: the mask ends, a deferred interrupt is raised here in place of the error
    KT-->>Cal: raise, the block still has its TransactionManager
```

**Narrower than the design this model checked.** The design deferred interrupts for every caller of `reconnect!`, and put the transactions back only with `restore_transactions: true`. The merged code returns `yield` at once with `restore_transactions: false`: no mask and no rescue, as before. For those callers the design's mask covered only a rescue that did nothing, so the two shapes do the same, and the model's `FixE = "masked"` is the merged one. The model checks both kinds of caller with an interrupt or kill before every step: `verify!` in `main_rescues_thrown` and `main_four_interrupts`, the application's own `reconnect!` in `main_reconnect_two_interrupts`. It also checks the two ends of the `:immediate` block (`RKeep`, `RDone`), where an interrupt that the outer mask deferred, or one just after `attempt_configure_connection` returned, reaches the new rescue and not the inner one: on success that sets `@needs_reconnect` on a good connection, and the next query reconnects once more.

### #60564: a connection that was thrown away was connected again

`before_60564`, on `b838d9f53831`: the rollback of an inner block raises, so the `ensure` of `within_new_transaction` calls `throw_away!`, which removes the connection from the pool and closes it. The exception goes on to the outer block, whose `ROLLBACK` connected the connection again, since the new `TransactionManager` is empty and so restorable. The pool did not have the connection any more, and nothing closed that socket. An application that rescues around the inner block went on, on that connection, outside any transaction (`before_60564_rescues_thrown`).

The outer rollback that connects again, with an interrupt in the rollback of the inner block and none inside `throw_away!`, as the Ruby test has it. This is not the trace of `before_60564` as it is committed, which is the shorter one below; it takes a guard that allows no interrupt inside `throw_away!`, run once:

```mermaid
sequenceDiagram
  autonumber
  participant App as application thread<br/>transaction do
  participant TM as TransactionManager
  participant Ad as AbstractAdapter
  participant Pool as ConnectionPool
  participant PG as PostgreSQL
  Note over App: holds @lock, for the whole outer block
  App->>Ad: outer transaction, INSERT, then an inner<br/>transaction(requires_new: true) raises
  TM->>Ad: rollback_transaction of the savepoint
  Note over TM,Ad: an interrupt arrives in that rollback,<br/>the inner transaction is not completed
  TM->>Ad: ensure of within_new_transaction calls throw_away!
  Ad->>Pool: remove(self), under the pool's monitor
  Ad->>PG: disconnect! does reset_transaction (a new, empty manager)<br/>and closes the socket
  TM->>Ad: the exception reaches the outer block,<br/>rollback_db_transaction
  Ad->>Ad: not connected, and the empty manager<br/>is restorable, so connect!
  rect rgb(255, 225, 225)
    Ad->>PG: reconnect! opens a new socket
    Note over Ad,PG: ✗ NoLeakedSocket: the pool does not have this connection,<br/>nothing will close the socket
  end
  Ad->>PG: ROLLBACK on a connection that has no transaction
  App->>Pool: with_connection finishes, its lease was cleared<br/>by remove, no checkin
```

`before_60564`, 39 states: an interrupt as `begin_transaction` is called, and then one inside `throw_away!`, between `pool.remove` and `disconnect!`, which leaves the socket open with no reconnect:

```mermaid
sequenceDiagram
  autonumber
  participant T as application thread<br/>transaction do
  participant P as ConnectionPool
  participant B as backend<br/>on the server
  Note over T: holds @lock
  T->>B: an earlier request: a query, on a new connection
  B-->>T: its result
  T->>T: transaction do: an interrupt as begin_transaction<br/>is called, transaction is nil
  T->>T: the ensure of within_new_transaction: no transaction<br/>that is completed, @connection.throw_away!
  T->>P: pool.remove self
  rect rgb(255, 225, 225)
    T->>T: an interrupt before disconnect!
    Note over T,B: ✗ NoLeakedSocket: the pool does not have<br/>the connection, and its socket is open
  end
```

**The fix**, merged as `d02ce181e085`. `throw_away!` sets `@thrown_away`, and `reconnect!` raises `ConnectionNotEstablished` for an adapter that has it, before anything else under its `@lock`. `rollback_db_transaction` already takes that for a rollback, so the outer block ends as before; a statement of an application that rescued raises it. No order of the three steps of `throw_away!` survives an interrupt between them: with `pool.remove`, the mark, `disconnect!`, one after the first leaves a connected connection that no pool has (`thrown_away_remove_first`); with `disconnect!`, `pool.remove`, the mark, one before the mark lets the outer rollback connect it again (`thrown_away_mark_last`); and invalidating the outer transactions instead of marking does not cover the interrupt inside `throw_away!` either (`thrown_away_invalidate_only`). So all of `throw_away!` runs under `Thread.handle_interrupt(Object => :never)`.

**Before #60564,** `throw_away!` and the outer rollback. An interrupt can arrive between any two steps.

```mermaid
sequenceDiagram
  autonumber
  participant TM as TransactionManager<br/>within_new_transaction
  participant Ad as AbstractAdapter<br/>throw_away!
  participant Pool as ConnectionPool
  participant PG as PostgreSQL
  Note over TM,Ad: holds @lock
  TM->>Ad: throw_away!
  Ad->>Pool: remove(self)
  Ad->>PG: disconnect! closes the socket
  TM->>Ad: outer rollback_db_transaction
  Ad->>Ad: ensure_connection_ready, connect!, reconnect!
  rect rgb(255, 225, 225)
    Ad->>PG: connect, then ROLLBACK
    Note over Ad,PG: ✗ NoLeakedSocket
  end
```

**After #60564:**

```mermaid
sequenceDiagram
  autonumber
  participant TM as TransactionManager<br/>within_new_transaction
  participant Ad as AbstractAdapter<br/>throw_away!
  participant Pool as ConnectionPool
  participant PG as PostgreSQL
  Note over TM,Ad: holds @lock
  TM->>Ad: throw_away!
  Ad->>Ad: Thread.handle_interrupt(Object => :never)<br/>for all three steps
  Ad->>Pool: remove(self)
  Ad->>Ad: @thrown_away = true unless pinned<br/>or the pool is a NullPool
  Ad->>PG: disconnect! closes the socket
  Ad->>Ad: the mask stops, a deferred interrupt is raised here
  TM->>Ad: outer rollback_db_transaction
  Ad->>Ad: ensure_connection_ready, connect!,<br/>reconnect! sees @thrown_away
  Ad--xTM: ConnectionNotEstablished, which rollback_db_transaction<br/>rescues as a rollback, and no socket is opened
```

**The shape the model checked, and two exemptions it does not have.** The merge is `FixF = "masked"`. It leaves two connections unmarked: the pinned one, which the pool keeps after `remove`, and one whose pool is a `NullPool`, a standalone connection that belongs to its caller; both connect again. The design had only the first, and Rails' `standalone_connection_test.rb` gained a statement after `throw_away!` for the second. Every connection of the model has a pool and none is pinned, so it has neither exemption, and marks every connection a block throws away. On main `NoLeakedSocket` and `ThrownAwayIsRemoved` hold with two interrupts (`main_rescues_thrown`), after a lost connection (`main_lost_connection`), and with the application's own `reconnect!` (`main_reconnect_two_interrupts`).

An interrupt that arrives before the mask begins, in the `ensure` of `within_new_transaction` before `throw_away!` runs, finds nothing done yet: the connection stays in the pool and connected, as with no `throw_away!` at all. That was the last interrupt of `before_60594`, and of its trace with three interrupts, which #60564 left and [#60594](#60594-an-interrupt-before-throw_away-deferred-interrupts-left-the-transaction-open) fixes.

### #60594: an interrupt before `throw_away!` deferred interrupts left the transaction open

`before_60594`, on `bc6dccadaa84`. `within_new_transaction` ends with an `ensure` that throws the connection away when its transaction is not completed. It is what is left when a rollback was interrupted, and when nothing rolled back at all. #60564 defers interrupts inside `throw_away!`. Between the start of that `ensure` and the mask were two method calls, `transaction&.state&.completed?` and the call of `throw_away!` itself, and an interrupt that arrived there left the `ensure`: nothing of `throw_away!` ran, the connection was checked in, and the server still had the transaction.

Two interrupts were enough (`before_60594`). The first arrives once the block returned, in the inner `ensure` before `commit_transaction` is called. No `rescue` is around that, so nothing rolls back. The next request got the connection inside the transaction of the block that raised, and with that block's transaction still on the stack of its `TransactionManager`, which `checkin` does not clear. Its statements ran in that transaction; a `transaction do` of its own joined it, sent no `BEGIN` and no `COMMIT`, and returned with nothing committed (run once on `d02ce181e085`: `open_transactions` is 1 at the checkout and after the block, and no row is there). The model empties the stack at `checkin`, and says only that the statement ran in a transaction it should not be in.

```mermaid
sequenceDiagram
  autonumber
  participant T as application thread<br/>transaction do, then the next request
  participant B as backend<br/>on the server
  Note over T: holds @lock
  T->>B: BEGIN and a write
  B-->>T: their results
  T->>T: the block returns
  T->>T: interrupt 1, in the inner ensure before<br/>commit_transaction is called: no rescue runs
  T->>T: the outer ensure: transaction.state.completed? is false,<br/>@connection.throw_away!
  T->>T: interrupt 2, as throw_away! is called,<br/>before Thread.handle_interrupt
  Note over T: holds no lock
  T->>T: release_connection: checkin conn,<br/>and the checkout of the next request
  Note over T: holds @lock
  rect rgb(255, 225, 225)
    T->>B: a query outside any transaction block:<br/>perform_query
    Note over T,B: ✗ NoStrayTransaction: it runs in the transaction<br/>of the block that raised, with its write
  end
```

With an interrupt inside the block it took three (drawn under #60545 above): the `rescue Exception` rolls back, a second interrupt has to stop that rollback before its `ROLLBACK` is sent, and the third arrived before the mask.

The first `ensure` is not the only way in. An interrupt as `begin_transaction` is called reaches the outer `ensure` with `transaction` nil, which throws the connection away too. The model has both (`InterruptOutsideRescue`).

**How wide the window was.** Ruby raises an asynchronous exception only where it checks for interrupts, and a method call is such a place. A thread that runs the `ensure` in a loop, with two threads that call `Thread#raise` on it, on Ruby 3.4.13:

| The `ensure` | Blocks | Left the `ensure` before its mask |
|---|---|---|
| a method call, then the mask, as before #60594 | 9,054,278 | 17 |
| the mask is its first statement, as #60594 has it | 10,101,626 | 0 |
| the mask begins before the block, with `:immediate` around the block | 6,411,031 | 0 |

**The fix**, merged as `c1c937c7c141` with the shape the model checked (`FixG = "masked"`): the change to `activerecord/lib` is this and nothing else. The mask is the first statement of the `ensure`, around the test, `throw_away!` and `incomplete!`:

```ruby
ensure
  # First thing, so that an interrupt cannot keep throw_away! from running.
  Thread.handle_interrupt(Object => :never) do
    unless transaction&.state&.completed?
      @connection.throw_away!
      transaction&.incomplete!
    end
  end
end
```

`Thread.handle_interrupt` is a method of the VM, and between the start of the `ensure` and its call Ruby runs two constant lookups and builds a hash: no method call, no branch backwards, no return. It is `Object`, as in #60562 and #60564, because `Exception` does not defer `Thread#kill` (`exception_mask`). An interrupt that arrives while the `ensure` runs is raised when the mask ends, in place of the exception on its way, with the connection thrown away.

The `ensure` before #60594, with an interrupt before the mask:

```mermaid
sequenceDiagram
  autonumber
  participant TM as TransactionManager<br/>within_new_transaction
  participant Ad as AbstractAdapter<br/>throw_away!
  participant Pool as ConnectionPool
  participant PG as PostgreSQL
  Note over TM,Ad: holds @lock, no interrupt mask
  TM->>TM: ensure: transaction.state.completed? is false
  TM->>Ad: @connection.throw_away!
  rect rgb(255, 225, 225)
    Note over TM,Ad: an interrupt, before the next line
  end
  Note over Ad,Pool: Thread.handle_interrupt(Object => :never) would begin here
  Ad--xPool: pool.remove self never runs
  Ad--xPG: disconnect! never runs
  TM-->>TM: the interrupt leaves the ensure
  Note over Pool,PG: the pool has the connection,<br/>and the server its transaction
```

and after:

```mermaid
sequenceDiagram
  autonumber
  participant TM as TransactionManager<br/>within_new_transaction
  participant Ad as AbstractAdapter<br/>throw_away!
  participant Pool as ConnectionPool
  participant PG as PostgreSQL
  Note over TM,Ad: holds @lock
  Note over TM,Ad: ensure: Thread.handle_interrupt(Object => :never),<br/>its first statement
  TM->>TM: transaction.state.completed? is false
  TM->>Ad: @connection.throw_away!
  Note over TM,Ad: an interrupt here is deferred
  Ad->>Pool: pool.remove self
  Ad->>Ad: @thrown_away = true
  Ad->>PG: disconnect!: close, the server rolls back
  TM->>TM: transaction.incomplete!
  Note over TM,Ad: the mask ends: the deferred interrupt is raised here,<br/>in place of the exception on its way
```

**It does not move the window,** for `Thread#raise`, `Timeout.timeout` and `Thread#kill`, which is what `handle_interrupt` defers. On main the model allows no interrupt in the `ensure` and one at each end of it, and `NoStrayTransaction` and `CheckedInClean`, which says it without a next request, hold with two, three and four interrupts or kills (`main_rescues_thrown`, `main_three_interrupts`, `main_four_interrupts_clean`). No count of them wins: what an interrupt does before the `ensure` leaves a transaction that is not completed, which the `ensure` throws away, and after it the connection is gone.

What the model takes as given is that no interrupt is raised between the start of the `ensure` and the mask. That is a property of the VM and not of the language: the table above measured it, and nothing promises it. The shape that needs no such promise begins the mask before `begin_transaction`, with `Thread.handle_interrupt(Object => :immediate)` around the block and its rescue, as `ThreadMonitor#synchronize` and `keep_transactions_on_failure` do. It was applied to `d02ce181e085` and run too, and does the same in the model. It indents all of `within_new_transaction`, and its `:immediate` lifts a mask of the caller's for the length of every transaction block, where what merged changes nothing outside the `ensure`.

Three things no mask holds back, measured on Ruby 3.4.13 and not in the model: an exception that a signal handler raises in the main thread, `Fiber#raise`, and so the cancel of a fiber scheduler.

**With three interrupts** main holds every property of `main` but two (`main_three_interrupts`). `CommitReachesTransaction` is broken by three, away from this `ensure`: two abandon the first statement and keep the transaction clean, and the third stops the reconnect of the next statement, so the `COMMIT` reconnects: `before_60597`, and since #60597 `main_three_interrupts_commit`, which loses nothing the block was told it wrote, as [#60561](#60561-a-second-interrupt-kept-the-transaction-clean-and-its-commit-reconnected) says where it draws it. `RolledBackStaysOut` the model cannot say of three.

**What it left.** The savepoint that the same interrupt leaves on the stack of a block with `requires_new: true`, which needs no interrupt in the outer `ensure`: #60598, next.

### #60598: an interrupt left the savepoint of an inner block on the stack

`before_60598`, on `3d88a5c20e4f`, which has #60594. A block with `requires_new: true` returns, and an interrupt arrives in its `ensure` before its `commit_transaction` is called. No `rescue` is around that, and nothing popped the savepoint. The outer `ensure` of the inner block calls `throw_away!`, which closes the connection and gives the adapter a new `TransactionManager`; the outer block is a method of the old one, whose stack still ended with the savepoint. An application that rescues the interrupt around the inner block goes on, and the `commit_transaction` of the outer block committed `@stack.last`, the savepoint, in place of its own transaction. No `COMMIT` was sent, the outer `ensure` found its transaction not completed and threw the connection away again, and `transaction do` returned as if it had committed.

The Ruby test needs one interrupt, with an inner block that sent nothing. In the model the inner block has a statement, so its savepoint is materialized, and the `RELEASE SAVEPOINT` of the outer block raises on the closed connection; it takes a second interrupt, which the application rescues inside the inner block and which keeps that statement from being sent.

```mermaid
sequenceDiagram
  autonumber
  participant T as application thread<br/>transaction do
  participant TM as TransactionManager<br/>of the outer block
  participant Ad as AbstractAdapter
  participant B as backend<br/>on the server
  Note over T: holds @lock
  T->>B: BEGIN and a write
  T->>TM: transaction(requires_new: true): begin_transaction,<br/>@stack is the real transaction and the savepoint
  T->>T: the inner block returns, having sent nothing
  T->>T: an interrupt, in the inner ensure before<br/>commit_transaction is called: nothing pops the savepoint
  T->>Ad: the outer ensure of the inner block: throw_away!
  Ad--xB: disconnect!: close, the server rolls back.<br/>@transaction_manager is a new one
  T->>T: the application rescues the interrupt around the inner block
  T->>TM: the outer block returns: commit_transaction
  TM->>TM: transaction = @stack.last is the savepoint:<br/>@stack.pop, and no COMMIT
  T->>Ad: the outer ensure: its transaction is not completed, throw_away!
  rect rgb(255, 225, 225)
    T->>T: transaction do returns
    Note over T,B: ✗ CommitMeansCommitted: the block returned,<br/>and what it wrote is not committed
  end
```

#60594 did not change it: this needs no interrupt in the outer `ensure`, and the test fails on `c1c937c7c141` and on `3d88a5c20e4f` as before.

**The fix**, merged as `8b2071180a6a` with the shape the model checked (`FixG = "popped"`): the change to `activerecord/lib` is these lines, inside the mask of #60594, and nothing else. The `ensure` takes the block's transaction, and what is above it, off the stack:

```ruby
ensure
  # First thing, so that an interrupt cannot keep throw_away! from running.
  Thread.handle_interrupt(Object => :never) do
    unless transaction&.state&.completed?
      @connection.throw_away!
      transaction&.incomplete!

      # An interrupt can leave the block before it popped its
      # transaction: the block around it must not take it for its own.
      if transaction && (index = @stack.index(transaction))
        @stack.slice!(index..)
      end
    end
  end
end
```

The outer `commit_transaction` then commits its own transaction, whose `COMMIT` raises `ConnectionNotEstablished` on the connection that was thrown away, and the block raises. On main `CommitMeansCommitted` holds with two interrupts where the application rescues around the inner block, with every other property (`main_rescues_thrown`), and with three (`main_three_interrupts`). An interrupt inside the fix has nothing to break: it runs inside the mask.

The outer block before #60598:

```mermaid
sequenceDiagram
  autonumber
  participant T as application thread<br/>transaction do
  participant TM as TransactionManager<br/>of the outer block
  participant Ad as AbstractAdapter
  Note over T: holds @lock. The inner block threw the connection away,<br/>and its savepoint is still on @stack
  T->>TM: the outer block returns: commit_transaction
  TM->>TM: transaction = @stack.last is the savepoint, @stack.pop
  TM->>TM: the savepoint sent nothing: no RELEASE, and no COMMIT
  Note over T,Ad: Thread.handle_interrupt(Object => :never)
  T->>Ad: the outer ensure: its transaction is not completed, throw_away!
  rect rgb(255, 225, 225)
    T->>T: transaction do returns
  end
```

and after:

```mermaid
sequenceDiagram
  autonumber
  participant T as application thread<br/>transaction do
  participant TM as TransactionManager<br/>of the outer block
  participant Ad as AbstractAdapter
  Note over T: holds @lock. The ensure of the inner block threw the connection away,<br/>and took its savepoint off @stack
  T->>TM: the outer block returns: commit_transaction
  TM->>TM: transaction = @stack.last is its own real transaction, @stack.pop
  TM->>Ad: transaction.commit: commit_db_transaction
  Ad--xTM: ConnectionNotEstablished: the connection was thrown away
  Note over T,Ad: Thread.handle_interrupt(Object => :never)
  T->>Ad: the outer ensure: its transaction is not completed, throw_away!
  T->>T: transaction do raises
```

### #60597: a `COMMIT` reconnected once its transaction was popped

`before_60597`, on `1540b32b617f`, the first parent of its merge: three interrupts, in the trace drawn under [#60561](#60561-a-second-interrupt-kept-the-transaction-clean-and-its-commit-reconnected). The third stops the reconnect of the block's next statement before `reconnect` resets the socket, `keep_transactions_on_failure` puts the transaction back and sets `@needs_reconnect`, and the block returns. `commit_transaction` pops the transaction, and only then does the `COMMIT` reconnect, which restores an empty stack: the `COMMIT` goes to a backend that never got a `BEGIN`. `Adapter.tla` found the same without interrupts, after a rescued connection error, with the `RELEASE SAVEPOINT` of a nested block, and it is that model's finding, with its Ruby test (`savepoint_release_test.rb`). Here no statement of the block was acknowledged, so nothing is lost that the block was told it wrote: it was not a finding of this model.

**The fix**, merged as `a42d5fc731f7` (`Fix60597`). `commit_transaction` calls `verify` first, inside the `begin` whose `ensure` pops, for a transaction that is `materialized?`, does not restart its parent, and while `query_in_progress?` is false. `verify` returns at once when `@verified`, after a query within `verify_timeout`, or when the transactions are not `restorable?`; otherwise `verify!` reconnects, and the restore includes the transaction being committed. When `verify` raises, the `ensure` has popped the transaction, and `within_new_transaction` goes on as for a `COMMIT` that raised. The model has it before the `COMMIT` (`Tx4V`) and before the `RELEASE SAVEPOINT` (`In2V`). A savepoint here always has a dirty parent, so its `verify` does something only once a failed reconnect left the adapter an empty `TransactionManager`.

```mermaid
sequenceDiagram
  autonumber
  participant T as application thread<br/>within_new_transaction
  participant TM as TransactionManager<br/>commit_transaction
  participant Ad as PostgreSQLAdapter
  participant B as backend 2<br/>on the server
  Note over T,Ad: holds @lock. A reconnect that an interrupt stopped closed the socket,<br/>left @needs_reconnect, and the transaction materialized and on @stack
  T->>TM: the block returns: commit_transaction
  alt before #35;60597
    TM->>TM: @stack.pop
    TM->>Ad: transaction.commit: commit_db_transaction
    Ad->>Ad: skip_verification? is false:<br/>verify!, reconnect!(restore_transactions: true)
    Ad->>B: connect, configure_connection,<br/>restore_transactions of an empty @stack
    rect rgb(255, 225, 225)
      Ad->>B: COMMIT
      Note over Ad,B: ✗ CommitReachesTransaction: backend 2 has no transaction
    end
  else since #35;60597
    TM->>Ad: materialized?, and query_in_progress? is false: verify
    Ad->>Ad: @verified is false, restorable? is true:<br/>verify!, reconnect!(restore_transactions: true)
    Ad->>B: connect, configure_connection, BEGIN
    TM->>TM: ensure: @stack.pop
    TM->>Ad: transaction.commit: commit_db_transaction
    Ad->>B: COMMIT, in the transaction the restore began
  end
```

**What it fixes here.** With the switch on the trace of `before_60597` is gone, and `main_reconnect_two_interrupts` and `main_rescues_thrown` have a few states fewer (6 and 384, and `main_two_interrupts`, since deleted, 6): a `COMMIT` that reconnected after the pop reconnects before it. Every other configuration of main has the same states as without it. With interrupts kept out of the two places below (a guard on `Interrupt`, not committed, run once with manyan), `main_three_interrupts_commit` holds, 1,138,592 states, and without #60597 it is violated in 87 states, as `before_60597`.

**What it leaves** (`main_three_interrupts_commit`, `main_four_interrupts_commit`). The `COMMIT` of a clean transaction still reaches a backend without its `BEGIN` after a reconnect that interrupts left half done, in three ways:

- the third interrupt arrives in the restore, as the `BEGIN` is sent again. `restore!` has set `@materialized = false` and `@restoring`, so `commit_transaction` does not call `verify`; `@begin_sent` is still true, so the `COMMIT` is sent, and its own `verify!` reconnects with the transaction popped. This is the shortest trace of `main_three_interrupts_commit` now, 100 states;
- the third interrupt arrives once the reconnect and its restore are done, at the end of the `:immediate` block of `keep_transactions_on_failure`. Its rescue sets `@needs_reconnect` on a connection that is `@verified`, and `verify` returns at `@verified`, where `skip_verification?` does not, so the `COMMIT`'s own `verify!` reconnects after the pop (105 states, with the first way kept out);
- four interrupts leave the configure query of the new socket in flight (`main_four_interrupts_commit`, 77 states, as before): `query_in_progress?` is true, so `commit_transaction` skips `verify` and the `COMMIT` skips `verify!`, as [#60561](#60561-a-second-interrupt-kept-the-transaction-clean-and-its-commit-reconnected) describes.

The first way, from the third interrupt:

```mermaid
sequenceDiagram
  autonumber
  participant T as application thread<br/>transaction do
  participant TM as TransactionManager
  participant Ad as PostgreSQLAdapter
  participant B2 as backend 2
  participant B3 as backend 3
  Note over T,Ad: holds @lock. Two interrupts abandoned the block's INSERT<br/>and kept the transaction clean
  T->>Ad: the block rescues, its next statement: verify!,<br/>reconnect!(restore_transactions: true)
  Ad->>B2: reconnect, configure_connection
  Ad->>TM: restore_transactions: restore!, @materialized = false,<br/>@restoring = true, materialize!
  T->>T: interrupt 3, before the BEGIN is sent
  Ad->>B2: rescue Exception: disconnect!, close
  Ad->>Ad: keep_transactions_on_failure: the transaction back,<br/>@needs_reconnect = true
  T->>TM: the block rescues and returns: commit_transaction
  TM->>TM: materialized? is false: no verify. @stack.pop
  TM->>Ad: transaction.commit: @begin_sent, commit_db_transaction
  Ad->>B3: verify!, reconnect!, restore_transactions of an empty @stack
  rect rgb(255, 225, 225)
    Ad->>B3: COMMIT
    Note over Ad,B3: ✗ CommitReachesTransaction: backend 3 has no transaction.<br/>No statement of the block was acknowledged
  end
```

In none of them was a statement of the block acknowledged, so `CommitMeansCommitted` holds, and they stay open configurations and not findings: a `COMMIT` of nothing, which PostgreSQL answers with a warning. A `verify` that also ran for a transaction that is `restoring?`, and also when `@needs_reconnect` is set, closes the two of three interrupts: `main_three_interrupts_commit` holds with it, 1,154,550 states, and `main_rescues_thrown` holds as with #60597 (checked once with manyan, not committed). The one of four stays, through the `query_in_progress?` test.

**The `query_in_progress?` test.** `before_60561` with #60597 on, and B as #60105 had it, is still violated in 68 states: with the abandoned `INSERT` in flight `commit_transaction` skips `verify`, and the `COMMIT` reconnects after the pop as before. So `before_60561` still replays #60561 and nothing else. Without the test, as #60597 was first written, `before_60561` holds (719,885 states), and so did `main_two_interrupts`, since deleted (814,249 states): `verify` reconnects before the pop and restores the transaction without the abandoned `INSERT`, and the `COMMIT` reaches it. The model takes that for correct, as it does when the block's next statement reconnects, since the `INSERT` raised to the block. `interrupted_transaction_test.rb` asserts more: a block that returns after two interrupts has committed the abandoned `INSERT`, which is what #60561 chose (the `COMMIT` waits for the statement). That is what failed on the first design, and only the Ruby test says it; no property of this model does. Both were checked once with manyan, with the test taken out of `Verifies`, which is not committed.

**Ruby.** On `a42d5fc731f7` the tests of this model give what they gave on `8b2071180a6a` ([The Ruby tests](#the-ruby-tests)), run once.

### #59172: a checkout waited behind a `preconnect` the server did not answer, and raised

`before_59172`, `before_59172_raises`, on `aad9b0aff4c7`: a `preconnect` on a connection that was checked in before it ever connected, and a checkout. The reaper is stuck in a connect, or in a cancel the server does not answer. The checkout waits behind that maintenance in a pool with room, and raises `ConnectionTimeoutError` when its timeout is up ([#58990](https://github.com/rails/rails/issues/58990)).

**The fix,** [#59172](https://github.com/rails/rails/pull/59172), merged as `bf7957a6acc4`. Here it is `FixStall`: `@maintaining` maps each connection under maintenance to the time it started, and a wait behind maintenance that runs out returns nil. The pool model has the rest of it. The wait stays and is bounded, so `NoCheckoutBehindStall`, which is about the wait, is violated on main as before, in the same trace (`stalled_main_waits`). What ended is the error: the wait runs out into `try_to_checkout_new_connection` (`NoTimeoutBehindStall` in `stalled_main`), which the pool model follows to its end (`NoTimeoutWithRoom` and `CheckoutEnds` there). Without the `rescue ConnectionTimeoutError`, `stalled_main` violates `NoTimeoutBehindStall` again.

```mermaid
sequenceDiagram
  autonumber
  participant A as checkout thread<br/>ConnectionPool#35;checkout
  participant R as reaper thread<br/>ConnectionPool#35;preconnect
  participant S as server
  Note over R: holds @reaper_lock and the monitor
  R->>R: checkout_for_maintenance: conn.lease,<br/>@maintaining += 1, since #35;59172 @maintaining[conn] = clock_gettime
  Note over R: holds @reaper_lock and @lock
  R->>S: conn.connect!: verify!, active? is false, reconnect!:<br/>connect, which the server does not answer
  Note over A: holds the monitor
  A->>A: acquire_connection: @available.poll is nil
  alt before #35;59172
    A->>A: try_to_queue_for_background_connection:<br/>@maintaining > @available.num_waiting,<br/>@available.poll(checkout_timeout)
    rect rgb(255, 225, 225)
      A->>A: checkout_timeout later: wait_poll raises<br/>ConnectionTimeoutError, out of acquire_connection
      Note over A,R: ✗ NoTimeoutBehindStall: the pool has room<br/>for a second connection
    end
  else since #35;59172
    A->>A: try_to_queue_for_background_connection: now = clock_gettime,<br/>upcoming.size > @available.num_waiting
    A->>A: @available.poll([upcoming.max + checkout_timeout, deadline].min - now):<br/>the wait NoCheckoutBehindStall counts, at most checkout_timeout
    A->>A: rescue ConnectionTimeoutError: nil
    Note over A: holds no lock
    A->>A: try_to_checkout_new_connection: the pool has room,<br/>@now_connecting += 1, new_connection, adopt_connection
  end
```

`stalled_server_test.rb` replays it: its first test fails on `aad9b0aff4c7` and passes on `bf7957a6acc4`.

### #60644 and #60654: a lock let an interrupt into `throw_away!`

`remove` clears the lease and removes the connection, **not** its owner. In `disconnect!` the same thread therefore takes the owner path of #60621's check. A `Thread#raise` sent during `remove` is deferred by `throw_away!` until the lock calls `handle_interrupt` again. Ruby takes the innermost matching mask, not the most restrictive. The monitor installed by `lock_thread = Thread.current` did the same thing.

Before, `6fa15bd56209` for the check and `022d4b209eb9` for the monitor:

```mermaid
sequenceDiagram
  participant S as Sender
  participant T as Owner thread
  participant P as ConnectionPool
  participant L as ConcurrentUseCheck or ThreadMonitor
  participant C as PostgreSQLAdapter
  Note over T: throw_away! under Object => never
  T->>P: remove (pool monitor)
  P-->>T: no longer pooled, still owned
  S->>T: Thread#raise, pending
  T->>C: disconnect!
  C->>L: synchronize
  Note over L: Exception => never, set @inside or enter monitor
  rect rgb(255, 220, 220)
    L-->>T: Exception => immediate, raise before close
    Note over T,L: ✗ MaskNotWeakened
    Note over C: cleanup releases the lock, not the socket<br/>✗ NoLeakedSocket
  end
```

After, [#60644](https://github.com/rails/rails/pull/60644) (`05c91b1d7f8e`) and [#60654](https://github.com/rails/rails/pull/60654) (`cdd145228daa`):

```mermaid
sequenceDiagram
  participant S as Sender
  participant T as Owner thread
  participant P as ConnectionPool
  participant L as ConcurrentUseCheck or ThreadMonitor
  participant C as PostgreSQLAdapter
  Note over T: throw_away! under Object => never
  T->>P: remove (pool monitor)
  S->>T: Thread#raise, pending
  T->>C: disconnect!
  C->>L: synchronize
  alt owner check
    Note over L: set @inside, no mutex
  else thread monitor
    Note over L: begin, then under never<br/>mon_enter and entered = true
  end
  L->>C: yield under inherited never
  C->>C: super reenters, then close socket
  C-->>L: return
  L-->>T: ensure clears @inside or exits monitor
  Note over T: leave throw_away!, now raise
```

`within_new_transaction` is a different entry: the block passed to `synchronize` **includes its ensure**. The owner check already has `@inside` set, so the same connection's nested `disconnect!` took the fast path even before #60644. The monitor enters recursively and the old one reapplied `:immediate` each time. A replacement connection checked in by `remove` has its own check, not a reentry. A real pin is retained by `@pinned_connection` and not marked thrown away; the test, like the PR's, installs its lock on a checkout. The failure shown here is a missed close, not a claim that an actual pin has lost its last reference.

**Bookkeeping.** Without a caller's mask, an interrupt can land during the conditional clear of `@inside` or before the monitor masks exit. Both rescues finish cleanup under `Exception => :never` and re-raise. The check tests the context again. The monitor puts `begin` **before** entering, sets `entered` before dropping the enter mask and resets it before dropping the exit mask. That last assignment matters: a deferred interrupt at the end of the exit mask can take the rescue too, and it must not exit twice.

```mermaid
sequenceDiagram
  participant S as Sender
  participant T as Caller thread
  participant L as Adapter lock
  T->>L: synchronize, no caller mask
  Note over L: @inside set or monitor held
  alt entered set too late
    S->>T: raise after mon_enter before entered = true
    rect rgb(255, 220, 220)
      Note over L: ensure skips exit, ✗ MonitorExited
    end
  else no rescue
    S->>T: raise at equal? or before exit mask
    rect rgb(255, 220, 220)
      Note over L: ✗ InsideCleared or MonitorExited
    end
  else merged
    S->>T: raise during cleanup
    T->>L: rescue under never, clear if ours or exit if entered
    L-->>T: re-raise
  end
```

**Waiting.** [#38069](https://github.com/rails/rails/pull/38069) (`4f4f8a705a8`) overrode `synchronize` in `LoadInterlockAwareMonitor` for Ruby 2.7 compatibility; it did not ask for an interruptible mutex wait. The `:immediate` was **after** `mon_enter`. On Ruby 3.4.13, on both sides of #60654, a second thread asleep in `Mutex#lock` was still waiting half a second after `Thread#raise`. Only on release did it catch the exception. The count was zero and a third thread entered. On the parent a tiny block even ran before delivery; on the merge it did not. A pending exception need not be raised at the first Ruby instruction. `:on_blocking` would change the wait and would override the caller too:

```mermaid
sequenceDiagram
  participant H as Holder thread
  participant W as Waiting thread
  participant M as ThreadMonitor
  participant S as Sender
  H->>M: synchronize
  Note over H,M: H holds the mutex
  W->>M: mon_enter, Mutex#lock
  S->>W: Thread#raise
  alt on_blocking with caller never
    rect rgb(255, 220, 220)
      M-->>W: raise while waiting, ✗ MaskNotWeakened
    end
  else before and after #60654, no caller mask
    Note over W: pending, still waiting
    H->>M: mon_exit, unlock
    M-->>W: enter, increment count under never
    Note over W: raise after the wait
    W->>M: ensure exits, count zero
  end
```

### #60674: reconnect and the cache pool overrode an application's mask

[rails/rails#60674](https://github.com/rails/rails/pull/60674) merged as `ca1c06298ac`, with the same library changes the model checked as a design. It leaves both yields under the caller's mask and defers interrupts only while repairing a failed reconnect or checking a cache lease out and back in.

Every `handle_interrupt` in Active Record's adapters and pool, and the two Active Support classes, on the merge (relative to each framework's `lib/active_record/connection_adapters` or `lib/active_support`):

| File and line | Mask and what can enclose it |
|---|---|
| `abstract/transaction.rb:802` | `within_new_transaction` outer ensure, `Object => :never`, inside the adapter lock and any caller mask |
| `abstract_adapter.rb:338` | `ConcurrentUseCheck` rescue, `Exception => :never`, under the caller of `synchronize`; before #60644, `334,336` were `Exception => :never` and `:immediate` |
| `abstract_adapter.rb:1022` | `throw_away!`, `Object => :never`, directly or under the transaction ensure |
| `abstract_adapter.rb:1634,1641` | `keep_transactions_on_failure` repair and fallback, `Object => :never`, under the lock in `reconnect!`; before #60674, `1626,1627` wrapped the yield in `Object => :never` and `:immediate` |
| `concurrency/thread_monitor.rb:22,30,38` | enter, exit, fallback: `Exception => :never`, under the caller's mask, including `throw_away!`; before #60654, `17,21` were `Exception => :never` and `:immediate` |
| `connection_pool.rb:85,92,100` | `ActiveSupport::ConnectionPool#with` checkout, checkin and fallback, `Exception => :never`; before #60674, `84,87` wrapped the yield in `Exception => :never` and `:immediate` |

No mask in Active Record's `abstract/connection_pool.rb` itself. Of the interrupt series, #60562 added the pair in `keep_transactions_on_failure`, #60564 and #60594 the two `Object => :never` guards. #60598 extended the work inside the latter.

`reconnect!` is the only caller of `keep_transactions_on_failure`, and only with `restore_transactions: true` does it mask. `verify!` passes true. Neither `throw_away!` nor the incomplete transaction cleanup directly calls it: even the replacement in `remove` is created lazily. That is not a guarantee about application code. An application can guard its own connect, and `incomplete!` can finish a transaction notification inside the mask. That subscriber is not modelled here. The subscriber of a restore in `Masks.tla` is a separate call.

The in-tree constructors of the Active Support pool are in `cache/mem_cache_store.rb:65` and `cache/deprecated_redis_cache_store.rb:199`. Neither is the Active Record pool. Before #60674, both methods weakened a caller's guard. The tests show early delivery, **not** a leaked socket or cache entry. MemCacheStore calls `with`; the deprecated Redis store also uses its alias `then`. The current Redis store uses redis-client's pool instead.

**Before (`3b1392186d0`):**

```mermaid
sequenceDiagram
  participant S as Sender
  participant T as Application thread
  participant L as Adapter or cache pool
  Note over T: Object => never
  alt reconnect! with restore_transactions
    T->>L: keep_transactions_on_failure
    Note over T,L: Adapter lock held. Object => never, then immediate for reconnect
  else cache
    T->>L: with, checkout
    Note over T,L: Stack mutex only during checkout. Exception => never, then immediate for yield
  end
  S->>T: Thread#raise in the block
  rect rgb(255, 220, 220)
    L-->>T: raise before the caller leaves never
    Note over T,L: ✗ MaskNotWeakened
  end
```

**After (`ca1c06298ac`).** The block inherits the caller's mask, as in #60644 and #60654. In the model the sender can raise before every step, including at the end of a mask or before the next one begins.

```mermaid
sequenceDiagram
  participant S as Sender
  participant T as Application thread
  participant A as AbstractAdapter
  participant P as ActiveSupport::ConnectionPool
  Note over T: Caller has Object => never, or no mask
  alt reconnect! restoring transactions
    T->>A: keep_transactions_on_failure
    Note over T,A: Adapter lock held throughout reconnect and repair
    A->>A: Save manager, yield under caller's mask
    S->>T: Thread#raise during configure
    alt caller masked
      A->>A: Restore transactions, completed = true
    else unmasked
      A->>A: Interrupt, disconnect! can replace the manager
      Note over A: ensure, or fallback if interrupted before the repair mask
      A->>A: Under Object => never, put manager back and set @needs_reconnect
    end
  else cache
    T->>P: with or then, begin before checkout
    Note over P: Exception => never, stack mutex inside checkout
    P->>P: Checkout and set checked_out
    P->>T: Yield with no pool mutex, caller's mask
    S->>T: Thread#raise during cache call
    T->>P: Return if masked, otherwise unwind immediately
    Note over P: ensure, or fallback if interrupted before the checkin mask
    P->>P: Under Exception => never, return the lease if held (stack mutex on final return)
  end
  Note over T: With caller never, raise only on leaving it
```

**On failure.** With `restore_transactions: true`, save the manager before the `begin` and mark a normal return from `yield` complete. Unless complete, the `ensure` makes both writes under `Object => :never`. If interrupted on the way into the mask, `rescue Exception` makes them under a new mask and re-raises. An interrupt deferred to the end of the mask can take the same rescue: repeating those two assignments is harmless. The `false` branch is still a plain `return yield`.

**Exactly one checkin.** The `begin` precedes the checkout mask, not just the yield. Set `checked_out` before leaving that mask. The `ensure` masks the test and checkin together, clearing the flag **before** calling `checkin`. The fallback masks and checks again: it returns the lease if interrupted before entering the mask, but not if the mask ended with a pending exception or if checkin itself raised.

```mermaid
sequenceDiagram
  participant S as Sender
  participant T as Unmasked caller
  participant A as Adapter or cache pool
  Note over T,A: Adapter lock held on reconnect, no pool mutex around a cache call
  alt no fallback
    T->>A: Configure failed, or cache call returned
    S->>T: Interrupt as ensure starts, before cleanup mask
    rect rgb(255, 220, 220)
      A--xT: No repair or no checkin
      Note over A: ✗ TransactionsRestored or CacheReturned
    end
  else flag set late or not cleared
    S->>T: Interrupt deferred to checkout or checkin mask exit
    rect rgb(255, 220, 220)
      Note over A: ✗ CacheReturned, skipped checkin or a second one
    end
  else block kept masked
    S->>T: Interrupt in a slow call
    rect rgb(255, 220, 220)
      Note over T: ✗ Prompt, caller has to wait for the call
    end
  end
```

**Upstream.** Rails inlined `connection_pool` at `5a3d762481b9`. The gem in Rails' lockfile, 3.0.2, has the same `:never` and `:immediate` at `lib/connection_pool.rb:64,67`. In 3.0.3 lines 43–44 name them `DEFER_INTERRUPTS` and `IMMEDIATE_INTERRUPTS`; `with` nests them at lines 72 and 75. With both gems the guarded block was interrupted early too, with the one connection idle afterwards. This matters to the current Redis store: Rails' locked redis-client 0.28.0 calls the gem's `pool.with` (`lib/redis_client/pooled.rb:26,83`), so #60674 does not change that path.

### #59822 and #60738: an interrupt in `abandon_connection`

[#59822](https://github.com/rails/rails/pull/59822) merged as `9fd9f601e0e`. Against its first parent, `bc248ac993c`, it adds `abandon_connection`, with the write back of the transactions in the `ensure` this model checked (`afc7048adfd`), and `verify!` raising `raise_if_aborted` before `reconnect!` on a closed connection (`95262089b63`). The PostgreSQL trigger commit is not in it: `disable_referential_integrity` runs its trigger path under `ActiveSupport.with_deadline(Deadline::Null)` instead (`a1020a2652d`), which has no interleaving. [#60738](https://github.com/rails/rails/pull/60738) merged as `ab05a255bf9`: against its first parent, `89f8c447ae4`, it moves `transactions.abandon!(error)` after the `ensure`, adds a comment that only a line hook can interrupt the write back, and adds a test to Rails' `adapter_test.rb`. Between the old pin, `218cc3ff974`, and `ab05a255bf9`, `abstract_adapter.rb` changed only by those, and the rest of `activerecord/lib/active_record/connection_adapters` only by `referential_integrity.rb` and a type comment in `connection_handler.rb`.

**Before #59822 merged** (`before_59822`, `before_59822_write`), on its head `218cc3ff974`, an interrupt from another thread once `disconnect!` installed its empty `TransactionManager` skipped the write back. A block that rescued it inside `transaction do` saw `open_transactions == 0`, and its next write reconnected and committed on its own. The outer `ActiveRecord::Rollback` rolled back nothing. Inside a caller's `Object => :never` around the statement it does not happen (`abandon_masked`). The write autocommits only outside the deadline that was exceeded, as with a nested `with_deadline`: under an exceeded executor deadline the reconnect raises in `check_deadline!`. #59822 merged with the `ensure`. On main the next write raises `ConnectionNotEstablished`: the original manager, not yet invalidated, cannot restore a transaction the abandoned statement dirtied.

```mermaid
sequenceDiagram
  autonumber
  participant S as another thread
  participant T as application thread<br/>transaction do
  participant A as SQLite3Adapter<br/>abandon_connection
  participant DB as SQLite database
  Note over T,A: holds @lock. A materialized transaction, a statement past its deadline
  T->>A: check_deadline!: abandon_connection(error)
  A->>A: transactions = @transaction_manager
  A->>A: disconnect!: reset_transaction,<br/>@transaction_manager = TransactionManager.new
  A->>DB: @raw_connection.close: SQLite rolls back
  S->>T: Thread#raise
  alt before #35;59822 merged: 218cc3ff974
    rect rgb(255, 225, 225)
      A--xA: @transaction_manager = transactions never runs
      T->>T: rescue the interrupt: open_transactions is 0
      T->>DB: INSERT: verify! reconnects, autocommits
      Note over T,DB: ✗ ManagerRestored, ✗ NoWriteEscapesRollback
    end
    T->>T: raise ActiveRecord::Rollback: nothing to roll back
  else since #35;59822 merged: the ensure
    A->>A: ensure: @transaction_manager = transactions
    T->>T: rescue the interrupt: open_transactions is 1
    T->>A: INSERT: ConnectionNotEstablished on main,<br/>DeadlineExceededError on 9fd9f601e0e
    T->>T: raise ActiveRecord::Rollback
  end
```

**Before #60738** (`before_60738`), on `9fd9f601e0e`, `abandon!` invalidated the transaction before `disconnect!`. An interrupt between the two kept the original manager and the open connection. `RealTransaction#rollback` sends no `ROLLBACK` for an invalidated transaction, and marks it rolled back, so `within_new_transaction`'s `ensure` did not throw the connection away either. The connection went back to the pool inside its transaction, with the first write in it, and `verify!` did not end it: `active?` is true. On PostgreSQL the next request's `BEGIN` only warns, and its `COMMIT` committed the row the application rolled back: `abandon_rollback_test.rb` shows it. On MySQL the `BEGIN` commits it at once. On SQLite the `BEGIN` raises, and the transaction keeps its write lock. #60738 invalidates only once the connection is closed: an interrupt before the close leaves the transaction valid and the outer rollback sends its `ROLLBACK` (`abandon_main`).

```mermaid
sequenceDiagram
  autonumber
  participant S as another thread
  participant T as application thread<br/>transaction do
  participant A as SQLite3Adapter<br/>abandon_connection
  participant DB as SQLite database
  Note over T,A: holds @lock. BEGIN and a first INSERT sent
  T->>A: check_deadline!: abandon_connection(error)
  alt before #35;60738: 9fd9f601e0e
    A->>A: transaction_manager.abandon!(error): invalidated
    S->>T: Thread#raise, before disconnect!
    T->>T: rescue the interrupt. INSERT raises DeadlineExceededError
    T->>T: raise ActiveRecord::Rollback: invalidated, no ROLLBACK sent
    rect rgb(255, 225, 225)
      Note over T,DB: ✗ RollbackEndsTransaction: the transaction stays open,<br/>open_transactions is 0
    end
  else since #35;60738: abandon! after the ensure
    A->>A: transactions = @transaction_manager
    S->>T: Thread#raise, before disconnect!
    T->>T: rescue the interrupt. INSERT runs in the transaction
    T->>DB: raise ActiveRecord::Rollback: ROLLBACK
  end
```

When the deadline is found before the statement is sent the transaction may be clean, and a clean one is restored on a new connection by the next write, which then goes into it, inside the transaction; the model counts that as refused, which changes no result.

### #60742: PostgreSQL's `reset!` after `abandon_connection` kept the abandoned transactions

This needs no second thread, so it is not a finding of the model, and its replay is in Ruby only. [#60742](https://github.com/rails/rails/pull/60742) fixes it and merged as `b0e3b735073`, on `d0ff10196b6`, with the commit checked here before it opened, `a817af08297`: its diff against the first parent is that commit's, in `postgresql_adapter.rb` and its test in `adapter_test.rb`. Deadlines are not released, so there is no backport.

On `ab05a255bf9`, a transactional test's fixture transaction is materialized at setup (`begin_transaction(joinable: false, _lazy: false)`). The test's first query runs past its deadline. `abandon_connection` closes the raw connection and keeps the transactions, invalidated, so the next statement raises rather than autocommits: what #59822 and #60738 rely on. `teardown_transactional_fixtures` asks the adapter for `transaction_open?`, which is false, and calls `reset!`. `PostgreSQLAdapter#reset!` has no raw connection, so it returns `connect!` and never reaches the abstract `reset!`, where `reset_transaction` is. `verify!` raises first, in the `raise_if_aborted` before `reconnect!` that #59822 added (`95262089b63`). The `ensure` unpins and checks in the same connection. The next test fails in its **setup**: `begin_transaction` materializes and raises `DeadlineExceededError`, "The database already rolled back this transaction", as does every later query on that connection. SQLite, Mysql2 and Trilogy alias `reset!` to `reconnect!`, which resets the transactions first, and recover.

```mermaid
sequenceDiagram
  autonumber
  participant T as test thread
  participant P as ConnectionPool
  participant A as PostgreSQLAdapter
  Note over T,A: pinned, a materialized fixture transaction
  T->>A: first query, past its deadline
  A->>A: abandon_connection: close, keep the transactions, abandon!
  T->>A: teardown: transaction_open? is false
  T->>A: reset!, holds @lock
  A->>A: no @raw_connection: connect!, verify!
  rect rgb(255, 225, 225)
    A--xT: raise_if_aborted: DeadlineExceededError
    T->>P: ensure: unpin_connection!, checkin
    Note over P,A: ✗ the pool keeps the invalidated transactions
  end
  T->>P: next test's setup: the same connection
  T->>A: begin_transaction: DeadlineExceededError again
```

**#60742.** In the branch without a raw connection, `reset!` calls `reset_transaction` before `connect!`, as the abstract `reset!` does and as the other adapters' `reconnect!` does:

```mermaid
sequenceDiagram
  autonumber
  participant T as test thread
  participant P as ConnectionPool
  participant A as PostgreSQLAdapter
  Note over T,A: after abandon_connection, invalidated transactions
  T->>A: teardown: transaction_open? is false
  T->>A: reset!, holds @lock
  A->>A: no @raw_connection: reset_transaction
  A->>A: connect!, verify!: nothing aborted, reconnect!
  T->>P: ensure: unpin_connection!, checkin
  T->>P: next test's setup: the same connection
  T->>A: begin_transaction, SELECT 3: 3
```

It keeps what the merged fixes rely on. Outside `reset!`, a query, a `begin_transaction` or a `verify!` on the abandoned connection still raises: #59822's write back and `raise_if_aborted`, #60738's order and #60658's checks after a reconnect are untouched. `verify!`'s `return if @needs_reconnect` (#60673) is still reached after `reconnect!`. It is false there, since `reconnect!` clears the flag and the new manager has nothing to restore. The `@unconfigured_connection` path of `verify!` is kept.

The design was compared with three others on `ab05a255bf9`:

| Candidate | Change | `reset_after_deadline_test.rb` on PostgreSQL |
|---|---|---|
| (a), what #60742 does | `reset_transaction` before `connect!` | passes 3 of 3; fails 3 of 3 without it |
| (b) | `verify!(reset: true)` skips `raise_if_aborted` | fails: `reconnect!(restore_transactions: true)` raises `ConnectionFailed`, the aborted manager is not restorable |
| (c) | `abandon_connection` resets the transactions of a pinned connection | fails: `open_transactions` is 0 after the deadline, so the next statement autocommits outside the fixture, which #59822 rules out |
| (d) | `return reconnect!` instead of `return connect!` | passes, run once. It also resets the transactions, but it skips `verify!`'s `@unconfigured_connection` path |

`reset_after_deadline_test.rb` replays it. With `.ultimate/ruby/run` on PostgreSQL it passes on `b0e3b735073` and fails on `d0ff10196b6` three times out of three, with `DeadlineExceededError` from `raise_if_aborted` in teardown's `reset!`. Before the merge, through Rails' test helper and `bin/test`, it failed on `e01e9598f0b` on PostgreSQL three times out of three and passed on SQLite, Mysql2 and Trilogy, and on `a817af08297` it passed on all four, three times each. The commit's own test and the rest of the abandon, deadline and reset tests of Rails' `adapter_test.rb` pass on all four adapters (18 to 20 runs each). With (a) on `ab05a255bf9`, Rails' `adapter_test.rb`, `transactions_test.rb`, `connection_pool_test.rb`, `test_fixtures_test.rb` and the PostgreSQL adapter's `connection_test.rb` and `postgresql_adapter_test.rb` pass on PostgreSQL (624 runs). So do this directory's `abandon_rollback_test.rb`, `interrupted_transaction_test.rb` and `abandon_connection_test.rb` (apart from the line-hook test, which fails on every sha), and the adapter model's `subscriber_restore_test.rb`, `subscriber_release_test.rb` and `dirty_verify_test.rb`.

**Open boundaries.** The fix leaves two paths as they were, by design, and neither is a finding.

- **Nested fixtures.** `reset_transaction` drops the whole stack, not only the inner fixture's transaction. With an outer fixture pinned around an inner one, as setup does twice, an abandoned inner query, then the inner teardown's `reset!`, leave the outer test without its transaction. `unpin_connection!` keeps the outer pin, and the outer test's next `INSERT` autocommits and outlives the outer rollback. This is not new to #60742. SQLite does it on `e01e9598f0b` as well, and so do the other aliased adapters, since `reconnect!` drops the stack too. Before #60742 PostgreSQL raised at the inner `reset!` instead. One-off probe on SQLite and PostgreSQL: `a817af08297` gives one escaped row on both, and `e01e9598f0b` gives one row on SQLite and `DeadlineExceededError` on PostgreSQL. The same holds for any explicit `reset!` inside a transaction block. `reset!`'s contract is to clear the transactions.
- **A transaction begun by hand and left on the stack.** It never reaches `reset!`. `checkin`, `clear_active_connections!` and the Executor's completion keep the manager. When `abandon_connection` invalidated it, the next borrower's first statement raises, and `preconnect` calls `verify!` and swallows that error. A transaction that was not abandoned goes on to the next borrower valid, as any leaked transaction does. One-off probes of these paths on `ab05a255bf9` give the same results with and without (a). A fix there would belong in `checkin`.

`reap`, `reset!`'s other caller, does not reset this connection: it skips a pinned connection, and removes an unpinned stale one whose `active?` is false, as here, without resetting it.

## Open findings

### The `ensure`'s write back in `abandon_connection`

`abandon_gap`, `abandon_gap_write`, on main. On Ruby 3.4.13 the `ensure` compiles to `getlocal` and `setinstancevariable`, and neither checks for pending interrupts, so ordinary MRI delivers nothing between the start of the `ensure` and the write. A `TracePoint(:line)` at that line does deliver there, as `abandon_connection_test.rb` shows, and so would a debugger or any VM that checks at line boundaries. Then the failure of #59822's head is back: the next write reconnects and autocommits. #60738 documents it in a comment and leaves it open. A `rescue Exception` that writes again and re-raises, as in #60674, closes that for one interrupt (`abandon_fallback`). A second interrupt in the rescue has the same gap: only `handle_interrupt` closes it. #60674's `ensure` was different: it called methods, which do check.

```mermaid
sequenceDiagram
  autonumber
  participant S as another thread
  participant T as application thread<br/>transaction do
  participant A as SQLite3Adapter<br/>abandon_connection
  participant DB as SQLite database
  Note over T,A: holds @lock. A materialized transaction, a statement past its deadline
  T->>A: check_deadline!: abandon_connection(error)
  A->>A: transactions = @transaction_manager
  A->>A: disconnect!: @transaction_manager = TransactionManager.new
  A->>DB: @raw_connection.close: SQLite rolls back
  A->>A: ensure: the line event of the write back
  S->>T: Thread#raise, delivered by a TracePoint(:line)
  rect rgb(255, 225, 225)
    A--xA: @transaction_manager = transactions never runs
    T->>T: rescue the interrupt: open_transactions is 0
    T->>DB: INSERT: verify! reconnects, autocommits
    Note over T,DB: ✗ ManagerRestored, ✗ NoWriteEscapesRollback
  end
```

### Each reconnect leaves the abandoned statement running

`main_backends`, `main_orphan_lock`: `reconnect` is `PG::Connection#reset`, which closes the socket and leaves the statement running. That is one orphaned backend for each timeout, whose lock the next statement waits for, and whose write lands after a later one.

`main_orphan_lock`, two requests of one thread, a write each:

```mermaid
sequenceDiagram
  autonumber
  participant T as client thread<br/>with_connection, twice
  participant B1 as backend 1<br/>of the first socket
  participant B2 as backend 2<br/>of the second
  Note over T: holds @lock
  T->>B1: perform_query: send_query, the first write
  T->>T: an interrupt in get_result: rescue Exception,<br/>@verified = false
  Note over T: holds no lock
  T->>T: release_connection: checkin conn,<br/>and the checkout of the next request
  Note over T: holds @lock
  T->>T: ensure_connection_ready: skip_verification? is false,<br/>verify!, active? is false, reconnect!
  T--xB1: reconnect: @raw_connection.reset
  T->>B2: configure_connection
  B1->>B1: the first write goes on,<br/>and takes the lock of its row
  rect rgb(255, 225, 225)
    T->>B2: perform_query: send_query, the second write,<br/>which waits for that lock
    Note over T,B2: ✗ OrphanNeverBlocks: backend 1 has no client
  end
```

`main_backends`, where the reconnect is that of `preconnect`:

```mermaid
sequenceDiagram
  autonumber
  participant T as client thread<br/>with_connection
  participant R as reaper thread<br/>ConnectionPool#35;preconnect
  participant B1 as backend 1<br/>of the first socket
  participant B2 as backend 2<br/>of the second
  Note over T: holds @lock
  T->>B1: perform_query: send_query
  T->>T: an interrupt in get_result: rescue Exception,<br/>@verified = false
  Note over T: checkin: holds @lock and the monitor
  T->>T: conn.expire, @available.add conn
  Note over T: holds no lock
  Note over R: holds @reaper_lock and the monitor
  R->>R: checkout_for_maintenance:<br/>@maintaining += 1, conn.lease
  Note over R: holds @reaper_lock and @lock
  R->>R: conn.connect!: verify!, active? is false,<br/>reconnect!(restore_transactions: true)
  rect rgb(255, 225, 225)
    R--xB1: reconnect: @raw_connection.reset
    R->>B2: @raw_connection.reset: its new socket
    Note over R,B2: ✗ BackendsBounded: two backends<br/>for a pool of one connection
  end
```

This is where main is worse than before #60105. Before it, the next request waited for the abandoned statement on its own connection, and an orphan needed `flush` to close an idle connection first (`held_before_60105_no_flush` holds). Now the next request gets a new connection at once, and the old backend goes on, with its locks, until the statement ends (`main_no_flush_orphan`). `statement_timeout` on the server bounds that, as the documentation of `PostgreSQLAdapter` says since #60561; nothing in Rails does.

Change D adds no orphan: before it `reap` dropped the adapter and the garbage collector closed the socket later, which leaves the same backend running.

**The cancel, which is left out.** At `6ad658931228` #60105 had `cancel_query if query_in_progress?` before `reset` in `reconnect` and first thing in `disconnect!`. With pg 1.6 or later and libpq 17 or later it is a `PG::CancelConnection` with a deadline of one second; otherwise the blocking `PG::Connection#cancel`; and with libpq 18 or later and pg before 1.6, nothing. What the model says of it:

- A cancel that reaches the server bounds the backends and keeps the lock from outliving the connection (`fixed`, `pool_fixed`, `fixed_blocking_cancel`).
- A bounded cancel that gives up leaves the orphan. On a server that stopped answering `NoOrphan` is violated and `BackendsBounded` still holds, since no new connection is made either (`stalled_fixed`). On a server that answers too late all three were violated (`fixed_late_cancel`, deleted).
- The bounded cancel never waits without a bound in `disconnect!`, which `ConnectionPool#disconnect` calls inside the pool's monitor. It does wait up to its deadline there, which the model does not count: `stalled_server_test.rb` allows less than a second and fails on `6ad658931228`, where the `disconnect!` took 1.0 s and left the statement running.
- The blocking fallback waits for `connect_timeout`, which libpq does not bound by default, inside the monitor (`stalled_fixed_blocking_cancel`).
- Skipped, it is main again (`fixed_skipped_cancel`, deleted). The rollbacks cancel nothing then either, and wait for the statement to end.
- An interrupt inside `cancel_query` either sent the request or did not: nothing more comes of it than of a cancel that gave up.

### Inside a transaction, the next statement waits

`main_waits_in_tx`, `fixed_waits_in_tx`: inside a transaction, after a rescued timeout, the next statement waits for the abandoned one, as before #60105. It cannot reconnect, and a cancel would abort the transaction.

`main_waits_in_tx`:

```mermaid
sequenceDiagram
  autonumber
  participant T as application thread<br/>transaction do
  participant B as backend<br/>on the server
  Note over T: holds @lock
  T->>B: BEGIN, then a write: send_query
  T->>T: an interrupt in get_result: rescue Exception,<br/>@verified = false, dirty_current_transaction
  T->>T: the application rescues it inside the block,<br/>and sends its next statement
  T->>T: ensure_connection_ready: restorable? is false,<br/>skip_verification? is true
  rect rgb(255, 225, 225)
    T->>B: perform_query: raw_connection.discard_results<br/>waits for the abandoned write
    Note over T,B: ✗ NoWaitInTx
  end
```

With change B the block then commits what it wrote, the abandoned statement included, if that statement succeeds. If it fails, PostgreSQL has aborted the transaction and answers the `COMMIT` with a rollback: the block returns and nothing is committed, as after any `StandardError` rescued inside a block. `CommitMeansCommitted` does not cover that: in the model an abandoned write fails only in a transaction that was aborted already.

## `Mysql2Adapter` and `TrilogyAdapter`

`mysql` takes the request's description of the two adapters as given: `active?` is false at once on a connection with a statement in flight, and nothing waits. B, C, D and E are in `TransactionManager`, `RealTransaction`, `AbstractAdapter` and `ConnectionPool`, which every adapter shares, so they are on, with `query_in_progress?` false; A is in the PostgreSQL adapter, and off. What follows from "`active?` is false on a live connection" and is still open carries over: the orphans.

`RolledBackStaysOut` holds only because the model has a statement on such a connection raise. None of it was run against a MySQL server.

## The Ruby tests

`interrupt_mask_test.rb` uses the same PostgreSQL helper. The owner check and monitor tests each fail three times out of three on the first parent of the respective merge (`6fa15bd56209`, `022d4b209eb9`), still connected after removal, and pass three times on the merge (`05c91b1d7f8e`, `cdd145228daa`). The three older files on `cdd145228daa` have just the three expected failures of `abandoned_query_test.rb`: the backend count, the query left by `flush` and the abandoned write that lands last.

The guarded reconnect and cache tests replay #60674. On the first parent, `3b1392186d0`, only those two fail in all three runs, interrupted before leaving the caller's mask (6 tests, 26 assertions each). On `ca1c06298ac` all six pass in all three runs (29 assertions each). The unmasked reconnect is interrupted in `configure_connection`; the unmasked cache worker has to exit and check in **before** the test releases its blocked call.

Before the merge, a one-off `TracePoint` check of the same change sent `Thread#raise` at four repair lines and twelve checkout, yield and checkin lines, both guarded and unguarded: all 32 passed. `interrupted_transaction_test.rb` passed too (12 tests).

Rails' own tests were checked with the design, not rerun on the merge, with Ruby 3.4.13, the runner's gems and a small cache test bundle (Dalli 5.0.6, Redis 5.4.1):

| File | Runs | Assertions | Skipped |
|---|---:|---:|---:|
| Active Record `connection_pool_test.rb`, SQLite | 208 | 1,266 | 2, remote disconnect unsupported |
| PostgreSQL `interrupted_transaction_test.rb` | 10 | 34 | 0 |
| Active Support `connection_pool_test.rb` | 7 | 15 | 0 |
| `mem_cache_store_test.rb`, local memcached | 347 | 1,331 | 0 |
| `deprecated_redis_cache_store_test.rb`, local Redis | 711 | 2,714 | 0 |
| `redis_cache_store_test.rb`, local Redis, redis-client 0.32.0 and connection_pool 3.0.3 | 722 | 2,748 | 0 |

No failures or errors.

`abandoned_query_test.rb`, `interrupted_transaction_test.rb` and `stalled_server_test.rb` run against a real PostgreSQL server, named by libpq's environment, with `postgresql_helper.rb`.

Give them a server nothing else uses: they drop and create a table, terminate their own backends, and `stalled_server_test.rb` stops the whole server with `SIGSTOP` for a moment.

They assert what should hold, so they fail where the finding exists:

| Test | before #60105 | before #60545 | before #60561 | before #60562 | before #60564 | before #60594 | before #60598 | `8b2071180a6a`, `a42d5fc731f7` | `bf7957a6acc4` | `6ad658931228` |
|---|---|---|---|---|---|---|---|---|---|---|
| the next query, the preconnect, the pinned checkout | fail | pass | pass | pass | pass | pass | pass | pass | pass | pass |
| `reap` and the open socket | fails (it waits) | passes | passes | passes | passes | passes | passes | passes | passes | passes |
| the connection lost inside a transaction | fails | passes | passes | passes | passes | passes | passes | passes | passes | passes |
| the interrupt during `BEGIN` | fails | passes | passes | passes | passes | passes | passes | passes | passes | passes |
| the interrupt after `BEGIN` | fails | fails | passes | passes | passes | passes | passes | passes | passes | passes |
| the savepoint block committed, the block that returns uncommitted | pass | pass | pass | pass | pass | pass | pass | pass | pass | pass |
| `flush` leaves the query running | fails | fails | fails | fails | fails | fails | fails | fails | fails | passes |
| backends after three timeouts, the abandoned `UPDATE` that lands last | pass | fail | fail | fail | fail | fail | fail | fail | fail | pass |
| the block that returns uncommitted after two interrupts | passes | fails | fails | passes | passes | passes | passes | passes | passes | fails |
| the rescued interrupt of a connect, the rescued failure of one | fail | fail | fail | fail | pass | pass | pass | pass | pass | fail |
| the connection thrown away and connected again | fails | fails | fails | fails | fails | passes | passes | passes | passes | fails |
| the interrupt before `throw_away!` defers interrupts, after one and after two | fail | fail | fail | fail | fail | fail | pass | pass | pass | fail |
| the savepoint an interrupt leaves on the stack | fails | fails | fails | fails | fails | fails | fails | passes | passes | fails |
| a checkout behind a preconnect the server does not answer | fails | fails | fails | fails | fails | fails | fails | fails | passes | fails |
| `disconnect!` and the cancel the server does not answer | passes | passes | passes | passes | passes | passes | passes | passes | passes | fails (it waits 1 s) |

The checkout behind a preconnect is the replay of #59172: it fails on `aad9b0aff4c7`, the first parent of its merge, and passes on `bf7957a6acc4`. The other rows of that column are those of `8b2071180a6a` again, run on the merge.

"Before #60105" is `5431776e9964`, the first parent of its merge, "before #60545" is `bda154313d6a`, "before #60561" is `599c887858bc`, "before #60562" is `2a215b2ee499`, "before #60564" is `b838d9f53831`, "before #60594" is `bc6dccadaa84` and "before #60598" is `3d88a5c20e4f`, each the first parent of its merge; `b838d9f53831` differs from `96a9114192cb` in `activerecord/lib` only in the text of deprecation warnings. The first four rows are the replay of #60105: they fail before it and pass after. The fifth is the replay of #60545, the ninth that of #60561, the tenth that of #60562, the eleventh that of #60564, the twelfth that of #60594 and the thirteenth that of #60598. The sixth passes everywhere here, since A and B fix what only the first commit of #60105 had: its two tests fail on `9df8cafbd96e`. Each column was run three times, with the same result, but `a42d5fc731f7`, which was run once and gave what `8b2071180a6a` gives.

Rails' own tests were run on PostgreSQL, with Rails' own test helper and the gems of this repository's runner, on `599c887858bc` and on it with the change for a connection that was thrown away together with what became #60561 and #60562: `transactions_test.rb`, `adapter_test.rb`, `connection_pool_test.rb`, `reaper_test.rb`, `connection_management_test.rb`, `disconnected_test.rb`, `transaction_callbacks_test.rb`, `transaction_isolation_test.rb`, `standalone_connection_test.rb` and the PostgreSQL adapter's `connection_test.rb`, `transaction_test.rb`, `transaction_nested_test.rb`, `interrupted_query_test.rb` and `interrupted_transaction_test.rb`. They pass. They were not run again on `96a9114192cb` or `d02ce181e085`, where #60564 has the exemption for a `NullPool` that the design had not.

With the two changes that became #60594 and #60598 on `d02ce181e085`, Rails' own tests were run once more, the same way: the files above, with `transaction_instrumentation_test.rb`, `query_cache_test.rb` and `fixtures_test.rb`. They pass. They were not run again on the merges.

`abandon_connection_test.rb` runs on SQLite, with the stand-in for `cases/helper`. The unmasked replay of #59822 fails three times out of three on its first parent, `bc248ac993c`, which has no `abandon_connection`, and on its head, `218cc3ff974`, with the row written; it passes three times on `9fd9f601e0e` and on `ab05a255bf9`. The masked one passes on every sha that has `abandon_connection`. The replay of #60738 on SQLite, an interrupt before the close, which leaves SQLite's `transaction_active?` true after the rollback, and the interrupt after the close, whose next write raises `ConnectionNotEstablished`, each fail three times out of three on `89f8c447ae4` and pass three times on `ab05a255bf9`. The test of the write back with a line hook is open, and fails on every sha. `abandon_rollback_test.rb` is the window before the close on PostgreSQL, through the pool: on `89f8c447ae4` the next request's transaction commits the rolled-back row, three times out of three, and on `ab05a255bf9` it passes three times.

`ractor_connection_handling_test.rb` runs nothing on Ruby 3.4, so the proxy adapter of the Ractor handler was not run. #60564 does not cover it: its `throw_away!` marks the proxy and not the connection behind it.

## Not modelled

`Abandon.tla` has one transaction level that the deadline abandons, the outer one, one interrupt and one write after it, and no deadlines: the write is taken to run outside the exceeded one. Not the second `abandon_connection` of a statement that `check_deadline!` failed inside `perform_query` (`deliver_failure` calls it again on a closed connection), the lock `clear_cache!` takes inside `disconnect!`, the retry and backoff paths before the call, Trilogy's `active?`, the async executor, a kill, or `verify!`. `Masks.tla` checks one `Thread#raise` per thread, not a second inside the fallback rescue, a kill (`Exception` does not mask it), or a synchronous failure of cleanup. It takes delivery at the first permitted model step, not at a particular VM instruction. No handoff between testing and clearing `@inside`, no non-owner, pin changes, actual wait queue, adapter work during the wait, or timing guarantee. The reconnect check follows one restore subscriber through lock reentry and return or failure, not the SQL, callbacks of its own, transaction outcome or retries (see the [adapter model](../adapter/README.md)). The cache check follows a lease count through two nested calls, not pool contention, factory or shutdown callbacks, a fork, or a client that changes its own interrupt mask. Like #60654 it assumes the fallback can install its mask first. The two waiting threads use the monitor, not the owner check. The bulk path is a replacement checkin without errors, not a model of `ActiveSupport.error_reporter`. `Interrupt.tla` checks multiple interrupts and kills but treats the merged locks as transparent and has no application masks. Its reconnect cleanup is still #60562's `rescue`, not #60674's `ensure`, which also runs on a kill. Neither graph checks the new reconnect cleanup with a kill or a second interrupt. The following limits are of the server model:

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
- the pinned connection, which `throw_away!` leaves in the pool and does not mark, and `lock_thread`, and the group operations;
- a connection without a pool (`NullPool`), which `throw_away!` does not mark either;
- the proxy adapter of the Ractor handler;
- a fiber scheduler;
- `raw_connection` used directly, and the pipeline of async queries;
- `reset!` as more than its effect, and the `reset!` of MySQL and SQLite, which is `reconnect!`;
- the application's own `reconnect!` inside a transaction block, which drops the block's transactions by design;
- an interrupt between the start of the `ensure` of `within_new_transaction` and a mask that is its first statement, which Ruby 3.4 does not raise, and one inside `begin_transaction` after it pushed the transaction;
- the `TransactionManager` of a connection that is checked in with a transaction on its stack, which no configuration of main reaches: `checkin` empties it here, and in Rails the next request's `transaction do` joins what is left;
- a `Thread#kill` between the block's return and the test of `Thread.current.status`, as anything but an interrupt there; and what `commit_transaction` and `rollback_transaction` do with a savepoint that is left on the stack, beyond `RELEASE` and `ROLLBACK TO`: its records and callbacks;
- an exception a signal handler raises, and `Fiber#raise`, which `Thread.handle_interrupt` does not defer;
- `RolledBackStaysOut` with more than two interrupts: a thread's writes have the same names in every request, so a `COMMIT` that a kill abandoned and that ends after the next checkout counts against the next block;
- a server that stops answering and comes back;
- with `FixStall`, `remove` and `flush`, which count the maintenance that is not stalled, and more than one maintenance at a time: [`Pool.tla`](../pool/README.md) has the first, and neither model the second.
