# `active_record/pinned_lease`

The lease and pin protocol of `ActiveRecord::ConnectionAdapters::ConnectionPool` as transactional system tests use it: a test thread pins one connection, and server threads borrow it for the length of a request.

The checkout queue, the pool size and the reaper are in [`active_record/pool`](../pool/README.md), which pins one connection without the units of work.

## Findings

| Finding | Configuration | Status | Ruby test |
|---|---|---|---|
| A thread held a lease on a connection that was neither its own nor the pinned one | `before_60182` | fixed by [#60182](https://github.com/rails/rails/pull/60182) | |
| A unit of work in flight at unpin keeps its lease, and another thread checks the same connection out | `unpin_in_flight` | open; [#60250](https://github.com/rails/rails/pull/60250) closes the system test case that reaches it, and the pool still allows it | `unpin_in_flight_test.rb`, `streaming_across_teardown_test.rb`, `live_system_test.rb` |

## The model

### The code

The diagrams of this page are of the Ruby, with its names. A participant is a thread or what it talks to, a note says which locks the thread holds from there on, and the step that breaks a property is in red, with the name of the property.

**The threads and what they share.** The test thread pins one connection, and every server thread that checks out while it is pinned gets that connection.

```mermaid
flowchart LR
  T["test thread<br/>pin_connection!, a joinable transaction,<br/>unpin_connection!"]
  S["server threads<br/>ExecutorHooks.run, lease_connection,<br/>ExecutorHooks.complete"]
  P[["@pinned_connection<br/>its @owner is the test thread"]]
  A[["@available<br/>connections nobody owns"]]
  T -- "pins, and unpins with<br/>steal! and checkin" --> P
  S -- "checkout returns it<br/>while it is pinned" --> P
  S -- "checkout and checkin<br/>when nothing is pinned" --> A
  P -- "checkin, at the unpin" --> A
```

**A request during a transactional system test,** on current main:

```mermaid
sequenceDiagram
  autonumber
  participant T as test thread
  participant S as server thread<br/>a unit of work
  participant P as ConnectionPool
  T->>P: pin_connection!: @pinned_connection = connection
  T->>T: begins a joinable transaction
  S->>S: ExecutorHooks.run
  S->>P: lease_connection: checkout returns @pinned_connection
  S->>P: ExecutorHooks.complete: connection.borrowed?,<br/>so release_connection
  Note over S,P: the lease is cleared, and checkin returns:<br/>the connection is the pinned one
  T->>T: the transaction ends
  T->>P: unpin_connection!: steal!, checkin
```

**The lease of one server thread.** `LeaseOwned` says that the thread is never in a state where the connection it leases is neither its own nor the pinned one.

```mermaid
stateDiagram-v2
  direction LR
  [*] --> no_lease
  no_lease --> borrowed: lease_connection<br/>while a connection is pinned
  no_lease --> own: lease_connection<br/>when nothing is pinned
  borrowed --> no_lease: release_connection
  own --> no_lease: release_connection, checkin
  borrowed --> stale: unpin_connection!
  stale --> no_lease: release_connection raises<br/>Cannot expire connection
```

In `stale` the thread still has the connection in its `connection_lease`, and the pool has it in `@available`.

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

## Replay: #60182, a lease kept across the end of a unit of work

`before_60182`. `ExecutorHooks.complete` keeps the connection of a thread whose transaction is open and joinable. On the pinned connection that transaction is the test's, not the server thread's:

```mermaid
sequenceDiagram
  autonumber
  participant T as test thread
  participant S as server thread<br/>a unit of work
  participant P as ConnectionPool
  T->>P: pin_connection!
  T->>T: begins a joinable transaction
  S->>P: lease_connection: checkout returns @pinned_connection
  alt before #35;60182
    S->>S: ExecutorHooks.complete: the transaction is open<br/>and joinable, so the lease is kept
    T->>T: the transaction ends
    T->>P: unpin_connection!: steal!, checkin
    rect rgb(255, 225, 225)
      Note over S,P: ✗ LeaseOwned: the server thread still leases<br/>a connection that is back in @available
    end
  else since #35;60182
    S->>P: ExecutorHooks.complete: connection.borrowed?,<br/>so release_connection
    T->>T: the transaction ends
    T->>P: unpin_connection!: steal!, checkin
    Note over S,P: no thread has a lease on it
  end
```

## Open: a unit of work in flight at unpin

`unpin_in_flight`, on current main: the test unpins while a unit of work that borrowed the connection is still running.

```mermaid
sequenceDiagram
  autonumber
  participant T as test thread
  participant S as server thread<br/>a unit of work
  participant O as another thread
  participant P as ConnectionPool
  T->>P: pin_connection!
  S->>S: ExecutorHooks.run
  S->>P: lease_connection: checkout returns @pinned_connection
  Note over T: holds the lock of the pinned connection
  T->>P: unpin_connection!: @pinned_connection = nil,<br/>steal!, checkin: @available.add conn
  Note over T: holds no lock
  rect rgb(255, 225, 225)
    Note over S,P: ✗ LeaseOwned: the unit of work still has the connection
    O->>P: checkout: the same connection
    S->>P: ExecutorHooks.complete: release_connection
    P-->>S: Cannot expire connection
  end
```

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
