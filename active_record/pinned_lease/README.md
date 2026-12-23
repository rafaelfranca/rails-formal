# `active_record/pinned_lease`

The lease and pin protocol of `ActiveRecord::ConnectionAdapters::ConnectionPool` as transactional system tests use it: a test thread pins one connection, and server threads borrow it for the length of a request.

The checkout queue, the pool size and the reaper are in [`active_record/pool`](../pool/README.md), which pins one connection without the units of work.

## Findings

| Finding | Configuration | Status | Ruby test |
|---|---|---|---|
| A thread held a lease on a connection that was neither its own nor the pinned one | `before_60182` | fixed by [#60182](https://github.com/rails/rails/pull/60182) | |
| A unit of work in flight at unpin keeps its lease, and another thread checks the same connection out | `unpin_in_flight`, `unpin_in_flight_expire`, `unpin_in_flight_query`, `unpin_in_flight_next_pin` | open; [#60250](https://github.com/rails/rails/pull/60250) closes the system test case that reaches it, and the pool still allows it. [#60924](https://github.com/rails/rails/pull/60924), open, narrows it and does not close it: see [its section](#open-pull-request-60924-the-lease-is-checked-when-it-is-looked-up) | `unpin_in_flight_test.rb`, `streaming_across_teardown_test.rb`, `live_system_test.rb`, `lookup_check_test.rb` |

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
  stale --> no_lease: #35;60924, open: the next lookup<br/>of the lease clears it
  stale --> borrowed: the same connection<br/>is pinned again
```

In `stale` the thread still has the connection in its `connection_lease`, and the pool has it in `@available` or another thread has checked it out.

**Where the locks are.** `unpin_connection!` holds the lock of the connection and the pool's monitor from its first write to its `checkin`. A server thread holds them only inside `checkout` and inside `checkin`, and everything it does with its lease in between holds neither:

```mermaid
sequenceDiagram
  autonumber
  participant S as server thread
  participant L as its Lease
  participant C as the connection
  participant P as ConnectionPool
  S->>P: checkout: reads @pinned_connection
  Note over S: holds the lock of the connection and the monitor
  S->>P: checkout: @pinned_connection is still that connection
  Note over S: holds no lock
  S->>L: checkout_lease: lease.connection = connection
  S->>C: a query, under the lock of the connection
  S->>L: release_connection: connection_lease.release
  S->>P: checkin: reads @pinned_connection
  Note over S: holds the lock of the connection and the monitor
  S->>C: checkin: expire, unless it was the pinned one
  Note over S: holds no lock
```

The model has one step for each of these, and one for each read of `ExecutorHooks.complete` and of the `connection_lease` of #60924. A step that takes the monitor waits while `unpin_connection!` is between its steps, and `pin_connection!`, which takes no lock, is three steps.

| Model action | Ruby |
|---|---|
| `PinCheckout`, `PinFlag`, `PinSet` | `ConnectionPool#pin_connection!`: its `checkout`, `connection.pinned = true`, `@pinned_connection = connection` |
| `UnpinStart`, `UnpinFlag`, `UnpinCheckin` | `#unpin_connection!`: `@pinned_connection = nil`, `connection.pinned = false`, then `steal!` and `checkin` |
| `BeginTx`, `EndTx` | a joinable transaction opened by the test on the pinned connection |
| `Start`; `Complete`, `CmpRead`, `CmpTx`, `CmpPinned`, `CmpOwner`, `CmpRel` | `ConnectionPool::ExecutorHooks.run`; `.complete`: `active_connection?`, the transaction, `borrowed?` (two reads), `release_connection` |
| `Acquire`, `AcqRead`, `CoRead`, `CoPin`, `CoAcq`, `CoSet` | `#lease_connection` or `#with_connection`, `#checkout` and `checkout_lease` |
| `LkOwner`, `LkPinned`, `LkClear` | the `connection_lease` of #60924: `connection.owner != context`, `!connection.pinned`, `lease.clear(connection)` |
| `Query`, `Drop` | a query on the connection the caller has in hand, which waits for an unpin only until the unpin has replaced the lock of the connection; the caller lets go of it |
| `Release`, `RelTake`, `CiRead`, `CiExpire` | `#release_connection`, `Lease#release`, `#checkin` and `AbstractAdapter#expire` |
| `owner`, `flag`, `pinned` | `AbstractAdapter#owner`, `AbstractAdapter#pinned`, `@pinned_connection` |
| `err` | `Cannot expire connection` |

| Switch | Meaning |
|---|---|
| `Fix` | `FALSE` is `ExecutorHooks.complete` before #60182 |
| `Quiesce` | `TRUE` assumes no unit of work is in flight when the test unpins |
| `LookupCheck` | #60924, open: `connection_lease` clears a lease on a connection that is neither the thread's own nor pinned. `FALSE` for main |
| `UnpinWaits`, `UnpinClears`, `UseCheck`, `PinGeneration` | designs, not in Rails: see [the designs](#designs-for-a-connection-already-in-hand) |
| `MaxPins` | how many pins the test thread makes |

| Property | Says |
|---|---|
| `LeaseOwned` | a thread never holds a lease on a connection that is neither its own nor pinned |
| `NoExpireError` | no `checkin` raises `Cannot expire connection` |
| `LookupDropsStale` | what #60924 promises, as far as it holds: a lookup that began with a lease on a connection that was already unpinned returns no lease, unless a pin was made while it looked |
| `LookupReturnsOwned` | the lease a lookup returns is the thread's own or the pinned connection, at the moment it returns |
| `NoQueryOnOthers`, `NoQueryOnFree`, `NoQueryInNextPin` | harm to others: no query of a server thread runs on a connection another thread owns, on one in `@available`, or on the connection of a pin made after the one it borrowed from |
| `NoQueryOnOthersAfterLookup`, `NoQueryInNextPinAfterLookup` | the same, for a connection the thread got from a lookup of its lease rather than from `checkout` |
| `NoQueryAcrossPins` | a unit of work that borrowed from one pin never queries the connection of a later one, whether it kept a lease or checked out again |
| `NoCrossingAfterClear` | the same, for a unit of work whose stale lease the lookup of #60924 cleared |

A `checkin` of a connection another thread owns is `NoExpireError`: `expire` raises before it changes anything, so the other thread keeps its connection.

## Configurations

Two server threads, two connections and two pins, unless noted. "Violated in N states" is the length of the shortest trace.

| Configuration | Meaning | Result |
|---|---|---|
| `main` | the code as it is, with no unit of work in flight at unpin: `LeaseOwned`, `NoExpireError`, `LookupReturnsOwned`, the three `NoQuery` properties and `NoQueryAcrossPins` | holds, 157,193 states |
| `unpin_in_flight` | the same with an unpin at any time: `LeaseOwned` | violated in 12 states |
| `unpin_in_flight_expire` | `NoExpireError` | violated in 18 states |
| `unpin_in_flight_query` | `NoQueryOnOthers` | violated in 13 states |
| `unpin_in_flight_lookup` | `LookupDropsStale`, which only #60924 promises | violated in 14 states |
| `unpin_in_flight_next_pin` | `NoQueryInNextPin` | violated in 16 states |
| `unpin_in_flight_crossing` | `NoQueryAcrossPins` | violated in 16 states |
| `lookup_check` | #60924, an unpin at any time, one pin: `LookupDropsStale` | holds, 507,000 states |
| `lookup_check_quiesced` | #60924 with no unit of work in flight at unpin: every property of `main` and `LookupDropsStale` | holds, 190,605 states |
| `lookup_check_lease` | #60924: `LeaseOwned` | violated in 12 states |
| `lookup_check_returns` | #60924: `LookupReturnsOwned` | violated in 16 states |
| `lookup_check_expire` | #60924: `NoExpireError` | violated in 20 states |
| `lookup_check_query` | #60924: `NoQueryOnOthersAfterLookup` | violated in 18 states |
| `lookup_check_next_pin` | #60924: `NoQueryInNextPinAfterLookup` | violated in 21 states |
| `lookup_check_crossing` | #60924: `NoCrossingAfterClear` | violated in 26 states |
| `unpin_waits` | the design `UnpinWaits`: every property of `main` but `NoQueryAcrossPins`, an unpin at any time | holds, 767,283 states |
| `unpin_waits_crossing` | `UnpinWaits`: `NoQueryAcrossPins` | violated in 26 states |
| `unpin_clears` | the design `UnpinClears`: `NoExpireError` | violated in 18 states |
| `use_check` | the design `UseCheck`, one pin: `NoExpireError` and the three `NoQuery` properties | holds, 174,787 states |
| `use_check_next_pin` | `UseCheck` with two pins: `NoQueryInNextPin` | violated in 16 states |
| `use_check_generation` | `UseCheck` with `PinGeneration`, two pins: `NoExpireError` and the three `NoQuery` properties | holds, 3,223,425 states |
| `lookup_check_generation` | #60924 with `PinGeneration` and no `UseCheck`: `NoQueryInNextPinAfterLookup` | violated in 21 states |
| `before_60182` | the code before #60182, with no unit of work in flight at unpin: `LeaseOwned` | violated in 18 states, the scenario that pull request describes |

### Checked once, not in `bin/check`

| Configuration | Meaning | Result |
|---|---|---|
| `lookup_check_two_pins` | `lookup_check` with two pins | holds, 19,403,870 states |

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
  Note over T: holds the lock of the pinned connection and the monitor
  T->>P: unpin_connection!: @pinned_connection = nil,<br/>connection.pinned = false, steal!, checkin
  Note over T: holds no lock
  rect rgb(255, 225, 225)
    Note over S,P: ✗ LeaseOwned: the unit of work still has the connection
    O->>P: checkout: the same connection
    S->>P: a query on it
    Note over S,O: ✗ NoQueryOnOthers
    S->>P: ExecutorHooks.complete: release_connection
    P-->>S: ✗ NoExpireError: Cannot expire connection
  end
```

The configurations are what follows from the kept lease: `LeaseOwned` itself, a query on a connection another thread has checked out (`unpin_in_flight_query`), a query in the transaction of the next pin when the same connection is pinned again (`unpin_in_flight_next_pin`, and `unpin_in_flight_crossing` for the wider property), and the `checkin` that raises (`unpin_in_flight_expire`). `unpin_in_flight_lookup` is the control for #60924.

The lease does not have to exist at the unpin. `checkout` returns the pinned connection and lets go of its locks, and `checkout_lease` writes `lease.connection` after that, so the shortest trace of `LeaseOwned` (12 states) writes the lease while `unpin_connection!` is running. Nothing that the unpin does to the leases it finds can cover that one.

Four tests show the window, each closer to what an application does. They were run on rails/rails `623fe7692a2`, three runs each.

- **`unpin_in_flight_test.rb`** reproduces it on the real pool. The borrowing thread keeps its lease after the unpin, another thread checks the same connection out, and the unit of work ends with `Cannot expire connection, it is not currently leased`.
- **`lookup_check_test.rb`**, its test of a lease kept across an unpin: after a new pin of the same connection, the query of the borrowing thread begins the transaction of the new pin. The other four are for #60924, below.
- **`streaming_across_teardown_test.rb`** reaches it through a real request. Capybara counts a request as pending only until the app returns its response, so `Capybara.reset_sessions!` does not wait for a body that is still streaming, while `ActionDispatch::Executor` completes only when the body is closed. A body that touches the database after the test ended then does one of two things:
  - with `BETWEEN=1` it writes on the unpinned connection, which nobody owns, outside any transaction, so the row stays in the database;
  - with `BETWEEN=0` it writes into the next test's transaction.
- **`live_system_test.rb`** has code applications write: an `ActionController::Live` action, fetched by a page in headless Firefox, in an `ActionDispatch::SystemTestCase`. The stream writes a record one second after the test that opened the page has passed. Since #60250 the teardown of a system test waits for the stream, so on `623fe7692a2` the write lands in the transaction of the test that opened the page and is rolled back with it: the test passes, the second test sees nothing and no record is left. Before #60250 the next test saw the record.

## Open pull request: #60924, the lease is checked when it is looked up

[rails/rails#60924](https://github.com/rails/rails/pull/60924), open, at `bde018ae82b` on `623fe7692a2`. `connection_lease` clears a lease whose connection is neither the thread's own nor pinned:

```ruby
if (connection = lease.connection) && connection.owner != context && !connection.pinned
  lease.clear(connection)
end
```

**Verdict: it narrows the finding and does not close it, and it changes two behaviours. The model leaves out `permanent_lease?`, `sticky` and the lookup inside `checkin`, all callers of the changed method.** A thread that looks its lease up after the unpin has finished, and before a new pin, loses the stale lease and checks out a connection of its own. The check holds no lock, so an unpin can run between the check and what the caller does with the lease, and a new pin of the same connection makes the stale lease pass the check. The finding stays open.

The two changes: a thread that lost its stale lease checks out again, and when the next test has pinned by then it gets the next test's connection (`lookup_check_crossing`); and `ActiveRecord::Base.connection` can return `nil` (only in Ruby, below).

| Property | Base | #60924 |
|---|---|---|
| `LeaseOwned` | violated, 12 states | violated, 12 states (`lookup_check_lease`) |
| `NoExpireError` | violated, 18 | violated, 20 (`lookup_check_expire`) |
| `LookupDropsStale` | violated, 14 (`unpin_in_flight_lookup`) | **holds** (`lookup_check`, `lookup_check_two_pins`) |
| `LookupReturnsOwned` | violated, 14 | violated, 16 (`lookup_check_returns`) |
| `NoQueryOnOthersAfterLookup` | violated, 16 | violated, 18 (`lookup_check_query`) |
| `NoQueryInNextPinAfterLookup` | violated, 19 | violated, 21 (`lookup_check_next_pin`) |
| `NoCrossingAfterClear` | holds, there is no clear | violated, 26 (`lookup_check_crossing`) |
| `NoQueryAcrossPins` | violated, 16 (`unpin_in_flight_crossing`) | violated, 16 |
| all of them, with no unit of work in flight at unpin | hold (`main`) | hold (`lookup_check_quiesced`) |

The base column is `unpin_in_flight` and its variants where one is named, and one run of the same model with `LookupCheck` off for the rest.

`LookupDropsStale` is the promise that holds: a lookup that began with a lease on a connection that was already unpinned returns no lease, unless a pin was made while it looked.

**The check passes, and the unpin runs before the release** (`lookup_check_expire`):

```mermaid
sequenceDiagram
  autonumber
  participant T as test thread
  participant S as server thread<br/>a unit of work
  participant P as ConnectionPool
  T->>P: pin_connection!
  S->>P: lease_connection: checkout returns @pinned_connection
  S->>P: release_connection: connection_lease
  S->>S: connection.owner != context: true
  S->>S: !connection.pinned: false, so the lease is kept
  Note over T: holds the lock of the connection and the monitor
  T->>P: unpin_connection!: @pinned_connection = nil,<br/>connection.pinned = false, steal!, checkin
  Note over T: holds no lock
  S->>P: connection_lease.release, checkin(conn)
  S->>P: checkin: @pinned_connection.equal?(conn) is false
  Note over S: holds the lock of the connection and the monitor
  rect rgb(255, 225, 225)
    P-->>S: ✗ NoExpireError: conn.expire raises<br/>Cannot expire connection, it is not currently leased
  end
```

**The check passes, and another thread has the connection when it is used** (`lookup_check_query`):

```mermaid
sequenceDiagram
  autonumber
  participant T as test thread
  participant S as server thread<br/>a unit of work
  participant O as another thread
  participant P as ConnectionPool
  T->>P: pin_connection!
  S->>P: lease_connection: checkout returns @pinned_connection
  S->>P: lease_connection again: connection_lease
  S->>S: owner != context: true, !pinned: false,<br/>so the lease is kept
  Note over T: holds the lock of the connection and the monitor
  T->>P: unpin_connection!
  Note over T: holds no lock
  O->>P: checkout: the same connection
  S->>S: lease.connection: the connection of the other thread
  rect rgb(255, 225, 225)
    S->>P: a query on it
    Note over S,O: ✗ NoQueryOnOthersAfterLookup
  end
```

**The same connection is pinned again before the thread looks** (`lookup_check_next_pin`):

```mermaid
sequenceDiagram
  autonumber
  participant T as test thread
  participant S as server thread<br/>a unit of work of the first test
  participant P as ConnectionPool
  T->>P: pin_connection!, the first test
  S->>P: lease_connection: checkout returns @pinned_connection
  T->>P: unpin_connection!, the first test ends
  T->>P: pin_connection!, the next test:<br/>checkout returns the same connection
  T->>T: begins the transaction of the next test
  S->>P: lease_connection: connection_lease
  S->>S: owner != context: true, !pinned: false,<br/>so the lease is kept
  rect rgb(255, 225, 225)
    S->>P: a query, in the transaction of the next test
    Note over S,T: ✗ NoQueryInNextPinAfterLookup
  end
```

With a lock on the pin the query waits for the lock of the new pin, so the two threads do not interleave on the socket: the harm is to the isolation of the tests. The write of the first test's unit of work is seen by the next test and rolled back with it. In the model's trace the lookup can also pass before the next test has begun its transaction; the diagram is the order `lookup_check_test.rb` forces.

**The stale lease is cleared, and the new checkout is of the next pin** (`lookup_check_crossing`). This one the base does not have in this form:

```mermaid
sequenceDiagram
  autonumber
  participant T as test thread
  participant S as server thread<br/>a unit of work of the first test
  participant O as another thread
  participant P as ConnectionPool
  T->>P: pin_connection!, the first test, connection A
  S->>P: lease_connection: checkout returns A
  T->>P: unpin_connection!, the first test ends
  O->>P: checkout: A
  T->>P: pin_connection!, the next test:<br/>checkout returns connection B
  T->>T: begins the transaction of the next test
  S->>P: lease_connection: connection_lease
  S->>S: owner != context: true, !pinned: true
  S->>S: lease.clear(A)
  S->>P: checkout returns @pinned_connection, B
  rect rgb(255, 225, 225)
    S->>P: a query, in the transaction of the next test
    Note over S,T: ✗ NoCrossingAfterClear
  end
```

On the base the same thread keeps A: its query runs on the connection of the other thread, outside any transaction, or raises in the check for concurrent use when that thread is inside a query. With the pull request it writes into the next test instead. Which is worse is a judgement: the base's write can be committed where nobody rolls it back, and the pull request's is rolled back with a test that may have seen it. The model's shortest trace pins the same connection again; the diagram is the two-connection order of `lookup_check_test.rb`.

A unit of work that outlives its test and checks out for the first time after the next pin gets the next test's connection on the base too, with no stale lease involved (`unpin_waits_crossing` is that trace). No rule about leases closes that: the unit of work has to end before the next pin, which is what #60250 does for system tests.

**`ActiveRecord::Base.connection` returns `nil`,** not in the model. It looks the lease up twice, `pool.permanent_lease?` and then `pool.active_connection` (`connection_handling.rb:341-358`). With the unpin between the two, the first sees a lease with `sticky` set, and the second clears it and returns `nil`. On the base it returns the connection.

```mermaid
sequenceDiagram
  autonumber
  participant T as test thread
  participant S as server thread<br/>a unit of work
  participant P as ConnectionPool
  T->>P: pin_connection!
  S->>P: lease_connection: the lease is sticky
  S->>P: Base.connection: permanent_lease?
  S->>S: connection_lease: pinned, so the lease is kept,<br/>and sticky is true: not a permanent lease
  T->>P: unpin_connection!
  S->>P: active_connection: connection_lease
  S->>S: owner != context: true, !pinned: true,<br/>lease.clear
  rect rgb(255, 225, 225)
    P-->>S: nil
  end
```

`Lease#clear` also sets `sticky` to `nil`, which `permanent_lease?` reads as "no lease yet", and the `ensure` of `with_connection(prevent_permanent_checkout: true)` writes the old `sticky` back onto a lease that was cleared inside the block. Both were only read.

**In Ruby.** `lookup_check_test.rb` has the five traces on the real pool. For the two where the check passes and for `Base.connection`, it stops the borrowing thread right after its read of `pinned` and unpins there. The two about the next pin run a query and assert that it began the next test's transaction. On `bde018ae82b`: 5 runs, 19 assertions, three times. On `623fe7692a2` four tests skip, since there is no check, and the lease kept across an unpin passes. Of the tests of the finding, on the head of the pull request, three runs each:

| Test | `623fe7692a2` | `bde018ae82b` |
|---|---|---|
| `unpin_in_flight_test.rb` | passes: the hazard is there | fails at "the borrowing thread still leases the unpinned connection", `Expected nil`: the lookup cleared the lease, which is what the pull request is for |
| `streaming_across_teardown_test.rb`, `BETWEEN=1` | the late write is on the unpinned connection, owner `nil`, and the row stays | the late write is on a connection the thread checked out itself, and the row stays |
| `streaming_across_teardown_test.rb`, `BETWEEN=0` | the late write is in the next test's transaction | the same |
| `live_system_test.rb` | passes, the write is in the first test's transaction (#60250) | the same |

The pull request's own test, `test_borrower_lease_is_cleared_when_a_pin_is_released`, passes on its head and, with the change to `connection_pool.rb` reverted, ends with `Cannot expire connection, it is owned by a different thread`, three runs each.

## Designs for a connection already in hand

A unit of work that already has the connection object, as inside a `with_connection` block, never looks its lease up again, so no check in `connection_lease` reaches it. Four designs, as switches of the model; none is in Rails, and none was applied to Rails.

| Design | Result | Cost |
|---|---|---|
| `UnpinClears`: `unpin_connection!` clears the leases of the threads that borrow the connection | does not close it: `unpin_clears` violates `NoExpireError` in 18 states. `checkout_lease` writes the lease after the unpin cleared, and a connection in hand has no lease to clear | the pool would have to record its borrowers: `@leases` is a `WeakKeyMap` and cannot be enumerated |
| `UnpinWaits`: the pool counts the threads that borrow the pinned connection, and `unpin_connection!` waits until there are none | closes it: `unpin_waits` holds every property but `NoQueryAcrossPins`, which no rule about leases holds | teardown waits for every borrower. A thread that called `lease_connection` outside an executor never releases, and a stream that never ends neither, so the wait needs a timeout, and after the timeout the finding is back |
| `UseCheck`: under the lock of the connection, a query raises and a `checkin` returns unless the connection is the thread's own or pinned | closes the harm to others for one pin (`use_check`). With a second pin of the same connection, `use_check_next_pin` violates `NoQueryInNextPin` in 16 states | one comparison on every query, and the unit of work that outlived its test gets an error |
| `UseCheck` with `PinGeneration`: `connection.pinned` is the token of its pin, and a borrower remembers the token it borrowed from | closes the harm to others: `use_check_generation` holds `NoExpireError` and the three `NoQuery` properties with two pins. `LeaseOwned` stays violated: the lease is still there, it can no longer be used | the same, and a token in the `Lease` |

`PinGeneration` alone does not make the lookup of #60924 enough: `lookup_check_generation` still violates `NoQueryInNextPinAfterLookup`, because the check still passes before the unpin. The check has to be made where the connection is used, under its lock.

**`UnpinClears`,** and why it is not enough:

```mermaid
sequenceDiagram
  autonumber
  participant T as test thread
  participant S as server thread<br/>a unit of work
  participant P as ConnectionPool
  T->>P: pin_connection!
  Note over S: holds the lock of the connection and the monitor
  S->>P: checkout returns @pinned_connection
  Note over S: holds no lock
  Note over T: holds the lock of the connection and the monitor
  T->>P: unpin_connection! with UnpinClears:<br/>clears the leases on the connection, steal!, checkin
  Note over T: holds no lock
  S->>S: checkout_lease: lease.connection = connection
  S->>P: release_connection: checkin
  rect rgb(255, 225, 225)
    P-->>S: ✗ NoExpireError: Cannot expire connection
  end
```

**`UnpinWaits`,** before and after:

```mermaid
sequenceDiagram
  autonumber
  participant T as test thread
  participant S as server thread<br/>a unit of work
  participant P as ConnectionPool
  T->>P: pin_connection!
  alt as it is
    S->>P: checkout returns @pinned_connection
    T->>P: unpin_connection!
    Note over S,P: the unit of work still has the connection
  else with UnpinWaits
    Note over S: holds the lock of the connection and the monitor
    S->>P: checkout returns @pinned_connection<br/>and counts the thread as a borrower
    Note over S: holds no lock
    T->>P: unpin_connection!: waits on the monitor,<br/>without the lock of the connection
    S->>P: release_connection: checkin counts the thread out<br/>and signals
    Note over T: holds the lock of the connection and the monitor
    T->>P: no borrower is left: @pinned_connection = nil,<br/>steal!, checkin
  end
```

The count has to change in the same critical section in which `checkout` finds the connection still pinned. A one-off mutation that counts the thread where `checkout_lease` writes the lease, outside it, violates `LeaseOwned` again. The unpin cannot hold the lock of the connection while it waits, since the borrowers need it to finish.

**`UseCheck` alone,** before and after, and the second pin it does not tell apart:

```mermaid
sequenceDiagram
  autonumber
  participant T as test thread
  participant S as server thread<br/>a unit of work
  participant O as another thread
  participant C as the connection
  T->>C: pin_connection!
  S->>C: lease_connection: borrows it
  T->>C: unpin_connection!
  alt another thread checks it out
    O->>C: checkout
    Note over S: holds the lock of the connection
    S->>C: a query: as it is, it runs.<br/>With UseCheck the owner is another thread<br/>and nothing is pinned, so it raises
  else the next test pins it again
    T->>C: pin_connection!
    Note over S: holds the lock of the connection
    rect rgb(255, 225, 225)
      S->>C: a query: pinned is true again, so UseCheck lets it run
      Note over S,T: ✗ NoQueryInNextPin
    end
  end
```

**`UseCheck` with `PinGeneration`,** before and after:

```mermaid
sequenceDiagram
  autonumber
  participant T as test thread
  participant S as server thread<br/>a unit of work
  participant C as the connection
  participant P as ConnectionPool
  T->>P: pin_connection!: connection.pinned = a new token
  S->>P: checkout returns @pinned_connection:<br/>the lease remembers the token
  T->>P: unpin_connection!: connection.pinned = false
  T->>P: pin_connection!, the next test: another token
  alt as it is
    S->>C: a query, in the transaction of the next test
  else with UseCheck and PinGeneration
    Note over S: holds the lock of the connection
    S->>C: a query: the owner is another thread, and<br/>connection.pinned is not the token of the lease
    C-->>S: raises: the pin this thread borrowed from is gone
    S->>P: release_connection: checkin sees the same<br/>and returns without expire
  end
```

Three things the model does not settle for it. The pool's own paths use connections they have not checked out, and the check must let them through: #60621 found two such paths raising with a milder check, and `CheckNeverRaises` of [`active_record/pool`](../pool/README.md) was not run against this one. `unpin_connection!` replaces the lock of the connection, so a thread that read the lock before the unpin holds the old one: the check must read `owner` and `pinned` inside the lock, where the old lock still orders it against the unpin that held it. And the model's pin writes the flag and the generation in one step, which is why the token has to be the value of `pinned` itself.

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

## Not modelled

- nested pins, and a pin without a lock (`lock_threads = false`);
- non-joinable transactions, which is what transactional fixtures open: `ExecutorHooks.complete` releases the lease for those whatever `borrowed?` says;
- sticky versus non-sticky leases and `permanent_lease?`: the end of a `with_connection` block is a `release_connection` at any time. #60924 changes what `ActiveRecord::Base.connection` returns through them, which only the Ruby test shows;
- three more callers of `connection_lease`: `checkin`, whose `connection_lease.clear(conn)` under its locks would, with #60924, first clear a stale lease on another connection; `pin_connection!`, where the test thread never has a stale lease; and the second lookup of `checkout_lease` after a `disconnect`;
- `checkout`'s read of the lock of the connection, its skip of a `ConcurrentUseCheck` and its comparison of the lock, which are one step with its recheck of `@pinned_connection`; and `ConcurrentUseCheck` raising while the owner is inside a query, which would stop some of the queries the model lets run on another thread's connection;
- the reaper, `steal!` by a group operation and `disconnect`, which are in [`active_record/pool`](../pool/README.md). They clear the lease of the thread that owns the connection (`abstract_adapter.rb:521`), never the lease of a borrower, and to a borrower they are another thread that owns the connection, which the model has;
- the lock of the connection as an object. A query is one step that waits for an unpin. In Ruby `unpin_connection!` replaces the lock, so a thread that read the lock before the unpin synchronizes on the old one: a design that checks under the lock has to read the lock again, as `checkout` does;
- a connection kept in hand after its lease was released, and fibers;
- waits for a connection: there are always enough.
