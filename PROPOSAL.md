# Proposal: TLA+ models of the connection pool and the adapter in rails/rails

## What this is

`ActiveRecord::ConnectionAdapters::ConnectionPool` is 1,300 lines of locks, queues and a background thread, and its bugs are interleavings nobody wrote a test for until a user hit them. A model checker tries every interleaving of a small configuration. This repository holds two [TLA+](https://lamport.azurewebsites.net/tla/tla.html) models of the pool and one of the adapter's reconnect path, checked with TLC, and the Ruby tests that tie them to the code. The [README](README.md) has every trace.

## What was found

- **Thirteen windows**, each reproduced by a Ruby test on the real pool. None was reported by a user. Eleven were on main as of `5a40ffd1034`. Two came later: one a review of #60262 found and the model then reproduced, one the model found when it was moved to the code after the fixes.
  - **Fixed, ten.** Each fix is a switch in the model: with it off, TLC finds the bug again in 12 to 22 steps.
    - A checkout waits for its whole timeout and raises on a pool that has room: when it races a `disconnect`, and when `flush` takes the connection it was signalled for ([#60249](https://github.com/rails/rails/pull/60249)).
    - The same for the life of the pool after a `disconnect!` during maintenance ([#60256](https://github.com/rails/rails/pull/60256)).
    - With a pinned connection, as in transactional tests, `disconnect` takes a connection another thread is using, or never returns ([#60257](https://github.com/rails/rails/pull/60257)), and deadlocks with a checkout in another thread ([#60262](https://github.com/rails/rails/pull/60262)).
    - `clear_reloadable_connections` and then unpin make a pool of one give out two connections ([#60258](https://github.com/rails/rails/pull/60258)).
    - Under fiber isolation a waiting `disconnect` is not served first ([#60259](https://github.com/rails/rails/pull/60259)).
    - A thread that calls a group operation inside the pinned connection's lock deadlocks with a `disconnect` in another thread ([#60263](https://github.com/rails/rails/pull/60263)). #60262 left it and said so.
    - A checkout that waits behind two connects that fail waits for its whole timeout on an empty pool ([#60268](https://github.com/rails/rails/pull/60268)). A checkout that waits for a connection under maintenance is still not woken this way; #60268 says so.
  - **Open, three.**
    - A unit of work in flight at unpin keeps a connection another thread can check out ([#60250](https://github.com/rails/rails/pull/60250), merged, closes the system test case that reaches it; the pool still allows it).
    - Under fiber isolation an abandoned fiber's connection is never reaped, which may be a known limit.
    - A checkout that was connecting when the pool is discarded by hand returns a connection nobody owns.
- **A deadlock a user reported, fixed** ([#58478](https://github.com/rails/rails/issues/58478)): a checkout that read the pinned connection's lock just before an unpin and a new pin held the old pin's lock and the monitor, and waited for the new pin's lock, held by a thread that waited for the monitor. The model sees it once each pin has its own lock, and a Ruby test reproduces it. The fix, [#58490](https://github.com/rails/rails/pull/58490), held in the model before it was merged, with the Ruby test ported to it, and is replayed like the others.
- **In the adapter, eight more**, each reproduced by a Ruby test. There the model has one thread, and explores which round trip to the server fails.
  - **Fixed, all eight.** The first three as the model proposed.
    - A restore whose `BEGIN` is dropped left a transaction the server did not have, so a rolled back block was committed. A regression of [#59567](https://github.com/rails/rails/pull/59567), merged the day the model was written ([#60298](https://github.com/rails/rails/pull/60298)).
    - A `reconnect!` that was retried after `configure_connection` failed forgot the open transactions: the block went on outside any transaction, and a rolled back block was committed ([#60301](https://github.com/rails/rails/pull/60301)).
    - A reconnect inside a nested transaction that restarts its parent raised `InstrumentationNotStartedError` and disconnected ([#60312](https://github.com/rails/rails/pull/60312)).
    - A query was sent again after its `retry_deadline` when the reconnect of its retry took it past the deadline ([#60315](https://github.com/rails/rails/pull/60315)).
    - A `SAVEPOINT` dropped during a restore left the block outside any transaction, so a rolled back block was committed: a hazard in the design of the first three fixes ([#60319](https://github.com/rails/rails/pull/60319)). The change the model had checked for it was unsafe where the model cannot see, and the fix differs from it.
    - After a nested block rolled back before any query, a restore sent a savepoint's `SAVEPOINT` twice and raised `InstrumentationAlreadyStartedError` where it would have restored. The model found it once it checked #60319 with three nested transactions, and checked five designs for a fix: the fix is the one that held ([#60330](https://github.com/rails/rails/pull/60330)).
    - A savepoint the application made itself with `create_savepoint` left the transaction clean since #60319, so a nested block that restarted the transaction, or a restore, lost it, and the next `rollback_to_savepoint` raised. Nothing was committed outside the transaction. The model checked four designs for a fix, and the fix is one of the three that held ([#60349](https://github.com/rails/rails/pull/60349)).
    - `verify!` called in a dirty transaction, by the application or by a checkout of a pinned connection, reconnected without the transactions and returned, so what the application wrote next was committed at once. The model had left it out as by design. The fix is the design the model checked: `verify!` raises there, and leaves the transaction for the block to roll back ([#60351](https://github.com/rails/rails/pull/60351)).
- **In Action Cable's pub/sub, a fourth model** (`00014aad7de`), of the Redis and async adapters. It replays what four pull requests describe ([#59969](https://github.com/rails/rails/pull/59969), [#59043](https://github.com/rails/rails/pull/59043), [#59023](https://github.com/rails/rails/pull/59023), [#59751](https://github.com/rails/rails/pull/59751)), shows that each closes its issue and that the four compose, and finds what they leave, each reproduced by a Ruby test: a channel added while the Redis listener connects is never subscribed, one removed then ends the listener, a confirmation lost to an unlocked delete, a shutdown during a reconnect that raises or never returns, and a case the first version of #59023 did not close. All four are merged, and so is [#60422](https://github.com/rails/rails/pull/60422), the three designs the model had checked for the listener's windows. The model and the Ruby tests replay what each fixed: a confirmation sent twice (#59751, `before_59751`), a rejected or unsubscribed subscriber left in the map by tasks that ran out of order (#59969, `before_59969`), a confirmation kept across a reconnect that the next subscriber's acknowledgement took (#59023, `before_59023`), a listener that gave up and a new one that forgot the channels (#59043, `before_59043`), and the windows of the listener (#60422, `before_60422_*`). #59751, #59969 and #60422 were merged as the model had checked them, and #59023 with the design the model had checked for the case its first version left. The model checked #59043's listener that never gives up with a shutdown at the granularity of its `ConditionVariable`: a shutdown wakes it and ends it, even with Redis down. Two findings are open, both around `Server#restart`, each with a Ruby test and a design the model has checked: a subscribe that reaches the adapter once it was shut down starts a listener that nothing ends (`listener_after_shutdown`), and the listener's post to the executor that was shut down before the adapter raises in the main thread (`restart_rejects_post`). Two broadcasts to one subscriber may arrive out of order, which is documented behaviour.
- **Four earlier fixes, replayed** the same way: [#60182](https://github.com/rails/rails/pull/60182), [4992df6324f](https://github.com/rails/rails/commit/4992df6324f), [fb134455f47](https://github.com/rails/rails/commit/fb134455f47) and [9dbbff98885](https://github.com/rails/rails/commit/9dbbff98885). So is [#59567](https://github.com/rails/rails/pull/59567) in the adapter, which a user reported.
- **What holds on main** (`49ed62d584f`). On three threads, the reaper and two connections, in every reachable state: no connection is leased to two threads, none is lost, the pool never exceeds its size, every checkout ends with a connection or a timeout, a thread waits for its timeout only on a full pool, and the reaper and `disconnect` never take a connection in use. The same holds with a thread doing the reaper's maintenance work. Under fiber isolation the safety properties hold; that every checkout ends was not checked there. With a pinned connection, each pin with a lock of its own, it holds only under assumptions the README states.
- **Fixes checked as designs before they were written.** The model with the change of #60263 has no cycle between the reaper lock and the pinned connection's lock, in 5.2 million states. With the change of #60268 no checkout is stranded by a failed connect, and the model showed the one case that change leaves, a checkout waiting for a connection under maintenance.

## What it costs

- **Size:** three models, 1,755 lines of TLA+, 65 configurations. `bin/check` runs them in about twenty-two minutes on 12 cores.
- **Tools:** TLC is one jar and needs Java; nothing is added to the Gemfile.
- **Skill:** reading a model takes an afternoon to learn, writing one a few days. A model is a second description of the design and can drift from the code. Three things limit that:
  - each model maps its actions to Ruby methods;
  - a finding counts only once a Ruby test reproduces it;
  - a stress test checks the model's invariants on the real pool.
- **Limits:** a passing model says the design is sound for a small configuration under the model's assumptions, not that the Ruby code is. Fibers are modelled only as owners that stay alive and that the queue does not prefer, and `discard!` only in the same process.

## How it would live in rails/rails

- `tools/formal/active_record/` holds the models, their configurations and `bin/check`, with a README that has the action to method map. Nothing under `activerecord/lib` changes and no gem depends on it.
- An **advisory CI job** runs `bin/check` when `connection_pool.rb`, `connection_pool/` or `tools/formal/` change. It does not block a merge: a red run means the model and the code disagree, and someone decides which one is wrong.
- The stress test goes to `activerecord/test/cases/` as a normal test.
- A pull request that changes the pool's locking updates the model in the same pull request, or says why not. Whoever reviews pool changes owns the models; without an owner they should be deleted, not left to rot.

## Decisions asked of the team

1. Is the pool worth a second description, given the bugs above?
2. If yes: in `tools/formal/` with an advisory job, or kept in a separate repository and run by hand before pool changes?
