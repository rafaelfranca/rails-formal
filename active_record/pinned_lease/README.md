# `active_record/pinned_lease`

The lease and pin protocol of `ActiveRecord::ConnectionAdapters::ConnectionPool` as transactional system tests use it: a test thread pins one connection, and server threads borrow it for the length of a request.

The checkout queue, the pool size and the reaper are in [`active_record/pool`](../pool/README.md), which pins one connection without the units of work.

## Findings

| Finding | Configuration | Status | Ruby test |
|---|---|---|---|
| A thread held a lease on a connection that was neither its own nor the pinned one | `before_60182` | fixed by [#60182](https://github.com/rails/rails/pull/60182) | |
| A unit of work in flight at unpin keeps its lease, and another thread checks the same connection out | `unpin_in_flight` | open; [#60250](https://github.com/rails/rails/pull/60250) closes the system test case that reaches it, and the pool still allows it | `unpin_in_flight_test.rb`, `streaming_across_teardown_test.rb`, `live_system_test.rb` |

## The model

| Model action | Ruby |
|---|---|
| `Pin`, `Unpin` | `ConnectionPool#pin_connection!`, `#unpin_connection!` (with `AbstractAdapter#steal!` and `#checkin`) |
| `BeginTx`, `EndTx` | a joinable transaction opened by the test on the pinned connection |
| `Start`, `Complete` | `ConnectionPool::ExecutorHooks.run` and `.complete` around a unit of work |
| `Lease` | `ConnectionPool#lease_connection` and `#checkout` |
| `owner` | `AbstractAdapter#owner`, set by `#lease`, cleared by `#expire` |
| `err` | `Cannot expire connection, it is not currently leased` |

Invariant `LeaseOwned`: a thread never holds a lease on a connection that is neither its own nor the pinned one.

## Configurations

| Configuration | Meaning | Result |
|---|---|---|
| `before_60182` | the code before #60182 | violated in 8 states, the scenario that pull request describes |
| `after_60182` | with that fix, and no unit of work in flight at unpin | holds |
| `unpin_in_flight` | with that fix, unpin allowed while a unit of work is in flight | violated in 5 states |

## Open: a unit of work in flight at unpin

Three tests show the window of `unpin_in_flight`, each closer to what an application does.

- **`unpin_in_flight_test.rb`** reproduces it on the real pool (rails/rails `442cd549ef8`). The borrowing thread keeps its lease after the unpin, another thread checks the same connection out, and the unit of work ends with `Cannot expire connection, it is not currently leased`.
- **`streaming_across_teardown_test.rb`** reaches it through a real request. Capybara counts a request as pending only until the app returns its response, so `Capybara.reset_sessions!` does not wait for a body that is still streaming, while `ActionDispatch::Executor` completes only when the body is closed. A body that touches the database after the test ended then does one of two things:
  - it writes on the unpinned connection, outside any transaction, so the row stays in the database and the unit of work ends with `Cannot expire connection`;
  - or it writes into the next test's transaction.
- **`live_system_test.rb`** shows the same window with code applications write: an `ActionController::Live` action, fetched by a page in headless Firefox, in an `ActionDispatch::SystemTestCase`. The stream writes a record one second after the test that opened the page has passed. The next test sees that record in its own transaction. When no test follows, the record is committed and stays in the database. In that run the stream thread checked out its own connection after the unpin, so it shows the leak without the lease violation. Observed on SQLite only.

## Not modelled

- nested pins;
- non-joinable transactions;
- sticky versus non-sticky leases;
- the per-connection lock.
