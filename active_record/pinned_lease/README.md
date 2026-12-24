# `active_record/pinned_lease`

The lease and pin protocol of `ActiveRecord::ConnectionAdapters::ConnectionPool` as transactional system tests use it: a test thread pins one connection, and server threads borrow it for the length of a request.

Pinned to rails/rails `013d2ee8719`, the merge of [#60924](https://github.com/rails/rails/pull/60924).

The checkout queue, the pool size and the reaper are in [`active_record/pool`](../pool/README.md), which pins one connection without the units of work.

## Findings

| Finding | Configuration | Status | Ruby test |
|---|---|---|---|
| A thread held a lease on a connection that was neither its own nor the pinned one | `before_60182` | fixed by [#60182](https://github.com/rails/rails/pull/60182) | |
| A lookup after unpin returned a stale lease | `before_60924` | fixed by [#60924](https://github.com/rails/rails/pull/60924), unless the connection has been pinned again | `unpin_in_flight_test.rb` |
| A unit of work in flight at unpin can still use a connection that another thread owns or that belongs to the next pin | `unpin_in_flight` and its variants | [open](#open-a-unit-of-work-in-flight-at-unpin); #60924 narrows it, and [#60250](https://github.com/rails/rails/pull/60250) closes the system test case that reaches it | `lookup_check_test.rb`, `streaming_across_teardown_test.rb`, `live_system_test.rb` |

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
  S->>P: ExecutorHooks.complete: active_connection?<br/>connection_lease keeps the lease while pinned
  S->>P: connection.borrowed?, so release_connection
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
  stale --> no_lease: release_connection raises<br/>Cannot expire connection, when the<br/>lookup ran before the unpin
  stale --> no_lease: a lookup after unpin<br/>clears the lease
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
| `LookupCheck` | `TRUE` on main: since #60924, `connection_lease` clears a lease on a connection that is neither the thread's own nor pinned. `FALSE` for the replay of #60924 |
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
| `main` | current main, with no unit of work in flight at unpin: `LeaseOwned`, `NoExpireError`, `LookupDropsStale`, `LookupReturnsOwned`, the three `NoQuery` properties and `NoQueryAcrossPins` | holds, 190,605 states |
| `lookup_check` | current main, an unpin at any time, one pin: `LookupDropsStale` | holds, 507,000 states |
| `unpin_in_flight` | current main, an unpin at any time: `LeaseOwned` | violated in 12 states |
| `unpin_in_flight_in_hand` | `NoQueryOnOthers`, for a connection the borrower already has in hand | violated in 13 states |
| `unpin_in_flight_returns` | `LookupReturnsOwned` | violated in 16 states |
| `unpin_in_flight_expire` | `NoExpireError` | violated in 20 states |
| `unpin_in_flight_query` | `NoQueryOnOthersAfterLookup` | violated in 18 states |
| `unpin_in_flight_next_pin` | `NoQueryInNextPinAfterLookup` | violated in 21 states |
| `unpin_in_flight_crossing` | `NoCrossingAfterClear` | violated in 26 states |
| `unpin_waits` | the design `UnpinWaits`, without the check of #60924: `LeaseOwned`, `NoExpireError`, `LookupReturnsOwned` and the three `NoQuery` properties, an unpin at any time | holds, 767,283 states |
| `unpin_waits_crossing` | `UnpinWaits`, without it: `NoQueryAcrossPins` | violated in 26 states |
| `unpin_clears` | the design `UnpinClears`, without it: `NoExpireError` | violated in 18 states |
| `use_check` | the design `UseCheck`, without it, one pin: `NoExpireError` and the three `NoQuery` properties | holds, 174,787 states |
| `use_check_next_pin` | `UseCheck`, without it, two pins: `NoQueryInNextPin` | violated in 16 states |
| `lookup_check_generation` | on top of the check of #60924, the design `PinGeneration` and no `UseCheck`: `NoQueryInNextPinAfterLookup` | violated in 21 states |
| `before_60182` | `ExecutorHooks.complete` before #60182, with no unit of work in flight at unpin and with the lookup check still on: `LeaseOwned` | violated in 20 states |
| `before_60924` | before the lookup check, with an unpin at any time: `LookupDropsStale` | violated in 14 states |

### Checked once, not in `bin/check`

| Configuration | Meaning | Result |
|---|---|---|
| `lookup_check_two_pins` | `lookup_check` with two pins | holds, 19,403,870 states |
| `use_check_generation` | `UseCheck` with `PinGeneration`, without the check of #60924, two pins: `NoExpireError` and the three `NoQuery` properties | holds, 3,223,425 states |

## Open: a unit of work in flight at unpin

**[#60924](https://github.com/rails/rails/pull/60924) narrows the finding and does not close it.** [rails/rails#46797](https://github.com/rails/rails/issues/46797), a report of the Active Job `:async` adapter using connections without a lease, is open too. #60924 clears a stale lease when its thread looks it up after the unpin. It cannot take back a connection already in hand, stop an unpin between the check and the use, or tell a new pin of the same connection apart. It also brought two behaviours main did not have, marked **new on main** below. The model leaves out `permanent_lease?`, `sticky` and the lookup inside `checkin`, paths through the changed `connection_lease`.

**A lease is written during unpin** (`unpin_in_flight`). The lease does not have to exist when the unpin begins. `checkout` returns the pinned connection and lets go of its locks; `checkout_lease` writes `lease.connection` after that. The shortest trace of `LeaseOwned` writes the lease while the unpin is running. Clearing leases at unpin cannot cover that one.

```mermaid
sequenceDiagram
  autonumber
  participant T as test thread
  participant S as server thread<br/>a unit of work
  participant L as its Lease
  participant P as ConnectionPool
  T->>P: pin_connection!
  Note over S: holds the lock of the connection and the monitor
  S->>P: checkout returns @pinned_connection
  Note over S: holds no lock
  Note over T: holds the lock of the connection and the monitor
  T->>P: unpin_connection!: @pinned_connection = nil,<br/>connection.pinned = false
  rect rgb(255, 225, 225)
    S->>L: checkout_lease: lease.connection = connection
    Note over S,L: ✗ LeaseOwned: not its own and no longer pinned
  end
  T->>P: steal!, checkin
```

**The connection is already in hand** (`unpin_in_flight_in_hand`). Inside a `with_connection` block the thread does not look its lease up again, so the check of #60924 never runs:

```mermaid
sequenceDiagram
  autonumber
  participant T as test thread
  participant S as server thread<br/>a unit of work
  participant O as another thread
  participant P as ConnectionPool
  T->>P: pin_connection!
  S->>P: with_connection: checkout returns @pinned_connection
  Note over T: holds the lock of the connection and the monitor
  T->>P: unpin_connection!: @pinned_connection = nil,<br/>connection.pinned = false, steal!, checkin
  Note over T: holds no lock
  O->>P: checkout: the same connection
  rect rgb(255, 225, 225)
    S->>P: a query on the connection in hand
    Note over S,O: ✗ NoQueryOnOthers
  end
```

The model's shortest trace queries while `unpin_connection!` still owns the connection, before its `checkin`; the diagram is the same harm once another thread has checked it out.

**The check passes, and the unpin runs before the release** (`unpin_in_flight_expire`):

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

**The check passes, and another thread has the connection when the lookup returns** (`unpin_in_flight_returns`). The borrower can then query it (`unpin_in_flight_query`):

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
  rect rgb(255, 225, 225)
    S->>S: lease.connection: the connection of the other thread
    Note over S,O: ✗ LookupReturnsOwned
    S->>P: a query on it
    Note over S,O: ✗ NoQueryOnOthersAfterLookup
  end
```

**The same connection is pinned again before the thread looks** (`unpin_in_flight_next_pin`):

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

**New on main: the stale lease is cleared, and the new checkout is of the next pin** (`unpin_in_flight_crossing`):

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

Before #60924 the same thread kept A: its query ran on the other thread's connection or raised if that thread was inside a query. On main it can write into the next test instead, where that test may see the write before rolling it back. The model's shortest trace pins the same connection again; the diagram is the two-connection order of `lookup_check_test.rb`.

Even without a stale lease to clear, a unit of work that outlives its test can check out again after the next pin (`unpin_waits_crossing`). To prevent that, the work has to end before the next pin, which is what #60250 does for system tests.

**New on main: `ActiveRecord::Base.connection` can return `nil`,** only checked in Ruby. It looks the lease up twice, `pool.permanent_lease?` and then `pool.active_connection` (`connection_handling.rb:342-363`). With the unpin between the two, the first sees a lease with `sticky` set, and the second clears it and returns `nil`. Before #60924 it returned the connection.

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

**In Ruby.** `lookup_check_test.rb` shows five traces. For the release, the query on another thread's connection and `Base.connection`, it stops the borrower just after its read of `pinned` and unpins there. Two other tests assert that the borrower's query begins the next test's transaction, one after the lease is cleared and one after it is kept. On `013d2ee8719`: 5 runs, 19 assertions, three times. On its first parent `5dd96aef98ca`: the test of the re-pin with a kept lease passes, and the other four skip.

The browser and application tests were last run on `623fe7692a2` and `bde018ae82b`, not on the merge:

| Test | `623fe7692a2` | `bde018ae82b` |
|---|---|---|
| `streaming_across_teardown_test.rb`, `BETWEEN=1` | a late write is on the unpinned connection, owner `nil`, and the row stays | the late write is on a connection the thread checked out itself, and the row stays |
| `streaming_across_teardown_test.rb`, `BETWEEN=0` | the late write is in the next test's transaction | the same |
| `live_system_test.rb` | passes, the write is in the first test's transaction (#60250) | the same |

Capybara stops counting a pending request once the app returns the response, while `ActionDispatch::Executor` waits until the body is closed. The streaming test writes after teardown in that gap. The live test uses `ActionController::Live` in a browser: since #60250, system test teardown waits for the stream and rolls its write back with the first test.

## Designs for a connection already in hand

A unit of work that already has the connection object, as inside a `with_connection` block, never looks its lease up again, so no check in `connection_lease` reaches it. Four designs, as switches of the model; none was applied to Rails. `unpin_waits*`, `unpin_clears` and `use_check*` keep `LookupCheck` off: they show each design on its own, not on top of the check of #60924. Only `lookup_check_generation` is on top of it. One run of each on top of it, with one pin, gave the same verdicts: `UnpinWaits` holds its properties (119,393 states), `UseCheck` holds its own (398,018 states), and `UnpinClears` violates `NoExpireError`, in 20 states. With two pins the combinations were not run.

| Design | Result | Cost |
|---|---|---|
| `UnpinClears`: `unpin_connection!` clears the leases of the threads that borrow the connection | does not close it: `unpin_clears` violates `NoExpireError` in 18 states. `checkout_lease` writes the lease after the unpin cleared, and a connection in hand has no lease to clear | the pool would have to record its borrowers: `@leases` is a `WeakKeyMap` and cannot be enumerated |
| `UnpinWaits`: the pool counts the threads that borrow the pinned connection, and `unpin_connection!` waits until there are none | protects the borrowed connection until the borrower releases it; `unpin_waits_crossing` still finds a later checkout into the next pin | teardown waits for every borrower. A thread that called `lease_connection` outside an executor never releases, and a stream that never ends neither, so the wait needs a timeout, and after the timeout the finding is back |
| `UseCheck`: under the lock of the connection, a query raises and a `checkin` returns unless the connection is the thread's own or pinned | closes the harm to others for one pin (`use_check`). With a second pin of the same connection, `use_check_next_pin` violates `NoQueryInNextPin` in 16 states | one comparison on every query, and the unit of work that outlived its test gets an error |
| `UseCheck` with `PinGeneration`: `connection.pinned` is the token of its pin, and a borrower remembers the token it borrowed from | closes the harm to others: `use_check_generation` holds `NoExpireError` and the three `NoQuery` properties with two pins. It does not remove the stale lease or rule out a new checkout into the next pin | the same, and a token in the `Lease` |

`PinGeneration` alone does not make the lookup of #60924 enough: `lookup_check_generation` still violates `NoQueryInNextPinAfterLookup`, because the check still passes before the unpin. The check has to be made where the connection is used, under its lock.

**`UnpinClears`,** before and after:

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
  alt without UnpinClears
    T->>P: unpin_connection!: steal!, checkin
  else with UnpinClears
    T->>P: unpin_connection!: clears the leases it finds,<br/>steal!, checkin
  end
  Note over T: holds no lock
  S->>S: checkout_lease: lease.connection = connection
  S->>P: release_connection: checkin
  rect rgb(255, 225, 225)
    P-->>S: ✗ NoExpireError: Cannot expire connection
  end
```

The diagram is the design on its own. On top of the check of #60924 the release still raises when its lookup runs before `unpin_connection!` writes `connection.pinned = false`: the check passes, and the `checkin` comes after the unpin.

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
  S->>P: ExecutorHooks.complete: active_connection?<br/>the lookup keeps the lease while pinned
  alt before #35;60182
    S->>S: ExecutorHooks.complete: the transaction is open<br/>and joinable, so the lease is kept
    T->>T: the transaction ends
    T->>P: unpin_connection!: steal!, checkin
    rect rgb(255, 225, 225)
      Note over S,P: ✗ LeaseOwned: the server thread still leases<br/>a connection that is back in @available
    end
  else since #35;60182
    S->>P: connection.borrowed?, so release_connection
    T->>T: the transaction ends
    T->>P: unpin_connection!: steal!, checkin
    Note over S,P: no thread has a lease on it
  end
```

## Replay: #60924, a stale lease returned after unpin

`before_60924` turns off the merged lookup check and violates `LookupDropsStale`. On main, a lookup that begins with an already unpinned lease drops it unless a pin was made while it looked. It does not guarantee that a lease which passed the check is still usable when the lookup returns.

```mermaid
sequenceDiagram
  autonumber
  participant T as test thread
  participant S as server thread<br/>a unit of work
  participant L as its Lease
  participant P as ConnectionPool
  T->>P: pin_connection!
  S->>P: lease_connection: checkout returns @pinned_connection
  Note over T: holds the lock of the connection and the monitor
  T->>P: unpin_connection!: @pinned_connection = nil,<br/>connection.pinned = false, steal!, checkin
  Note over T: holds no lock
  S->>P: looks up its lease after unpin: connection_lease
  alt before #35;60924
    rect rgb(255, 225, 225)
      P-->>S: ✗ LookupDropsStale: the lease still has the unpinned connection
    end
  else since #35;60924
    Note over S: holds no lock
    S->>S: connection.owner != context: true, !connection.pinned: true
    S->>L: lease.clear(connection)
    P-->>S: the lease no longer has a connection
  end
```

`unpin_in_flight_test.rb` asserts that `active_connection?` returns `nil` after the unpin and the executor does not check the connection back in. It passes on `013d2ee8719` and fails on `5dd96aef98ca` at the stale-lease assertion, three runs each. Rails' own merged tests are `test_a_borrowed_connection_is_not_used_after_it_is_unpinned` and `test_a_borrowed_connection_is_not_checked_in_after_it_is_unpinned`.

## Not modelled

- nested pins, and a pin without a lock (`lock_threads = false`);
- non-joinable transactions, which is what transactional fixtures open: `ExecutorHooks.complete` releases the lease for those whatever `borrowed?` says;
- sticky versus non-sticky leases and `permanent_lease?`: the end of a `with_connection` block is a `release_connection` at any time. #60924 changes what `ActiveRecord::Base.connection` returns through them, which only the Ruby test shows;
- three more callers of `connection_lease`: `checkin`, whose `connection_lease.clear(conn)` under its locks can now first clear a stale lease on another connection; `pin_connection!`, where the test thread never has a stale lease; and the second lookup of `checkout_lease` after a `disconnect`;
- `checkout`'s read of the lock of the connection, its skip of a `ConcurrentUseCheck` and its comparison of the lock, which are one step with its recheck of `@pinned_connection`; and `ConcurrentUseCheck` raising while the owner is inside a query, which would stop some of the queries the model lets run on another thread's connection;
- the reaper, `steal!` by a group operation and `disconnect`, which are in [`active_record/pool`](../pool/README.md). They clear the lease of the thread that owns the connection (`abstract_adapter.rb:543`), never the lease of a borrower, and to a borrower they are another thread that owns the connection, which the model has;
- the lock of the connection as an object. A query is one step that waits for an unpin. In Ruby `unpin_connection!` replaces the lock, so a thread that read the lock before the unpin synchronizes on the old one: a design that checks under the lock has to read the lock again, as `checkout` does;
- a connection kept in hand after its lease was released, and fibers;
- waits for a connection: there are always enough. A checkout that times out builds its message from `inspect` and `stat`, after the wait and under the monitor it already holds.
