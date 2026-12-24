---------------------------- MODULE PinnedLease ----------------------------
(* The lease and pin protocol of ActiveRecord::ConnectionAdapters::ConnectionPool
   as transactional system tests use it, at rails/rails 013d2ee8719:
     pin_connection! / unpin_connection!                  (connection_pool.rb)
     connection_lease, lease_connection, with_connection,
     active_connection?, release_connection, checkin      (connection_pool.rb)
     ExecutorHooks.complete                               (connection_pool.rb)
     AbstractAdapter#lease, #expire, #borrowed?, #pinned  (abstract_adapter.rb)
   One step per critical section: a step that takes the pool's monitor waits
   for unpin_connection!, which holds it from its first write to its checkin,
   and every read outside a lock is a step of its own.

   Fix          FALSE is ExecutorHooks.complete before rails/rails#60182.
   Quiesce      TRUE assumes no unit of work is in flight when the test unpins.
   LookupCheck  FALSE is connection_lease before rails/rails#60924. Since it,
                a lease on a connection that is neither the thread's own nor
                pinned is cleared when its thread looks it up.
   UnpinWaits   a design, not in Rails: the pool counts the threads that borrow
                the pinned connection, and unpin_connection! waits for them.
   UseCheck     a design, not in Rails: under the lock of the connection, a
                query raises and a checkin returns unless the connection is
                the thread's own or pinned.
   PinGeneration  a design, not in Rails: every pin has a number, a checkout
                that returns the pinned connection gives the number with it,
                and the two checks above compare it too. It makes the lookup of
                #60924 and UseCheck tell a later pin of the same connection.
   UnpinClears  a design, not in Rails: unpin_connection! clears the leases of
                the threads that borrow the pinned connection. *)
EXTENDS FiniteSets, Naturals, TLC
CONSTANTS Conns, Servers, T, None, Fix, Quiesce, LookupCheck, UnpinWaits, UnpinClears, UseCheck, PinGeneration, MaxPins
VARIABLES owner,      \* AbstractAdapter#owner
          flag,       \* AbstractAdapter#pinned
          pinned,     \* ConnectionPool#@pinned_connection
          tpc, tconn, \* where the test thread is, and the connection it pins
          epoch,      \* ghost: how many pins there were
          txOpen,     \* the test's joinable transaction on the pinned connection
          pc, ret,    \* where a server thread is, and where it returns to
          lease,      \* connection_lease.connection of a server thread
          loc,        \* a connection in a local variable of a pool method
          hold,       \* the connection the caller has in hand
          gen,        \* ghost: the pin a thread borrowed from, 0 for its own connection
          counted,    \* UnpinWaits: the pool counts the thread as a borrower
          looked,     \* ghost: what the lease was when its lookup began
          via,        \* ghost: the connection in hand came from "checkout" or a "lookup"
          err,        \* "Cannot expire connection" was raised
          lastq,      \* ghost: what the connection of the thread's last query was to it
          first,      \* ghost: the first pin this unit of work borrowed from, 0 for none
          cleared     \* ghost: the lookup of #60924 cleared a lease of this unit of work
vars == <<owner, flag, pinned, tpc, tconn, epoch, txOpen, pc, ret, lease, loc, hold, gen, counted, looked, via, err, lastq, first, cleared>>
tvars == <<tpc, tconn, epoch, txOpen>>

Init == /\ owner = [c \in Conns |-> None] /\ flag = [c \in Conns |-> FALSE]
        /\ pinned = None /\ tpc = "idle" /\ tconn = None /\ epoch = 0 /\ txOpen = FALSE
        /\ pc = [s \in Servers |-> "out"] /\ ret = [s \in Servers |-> "out"]
        /\ lease = [s \in Servers |-> None] /\ loc = [s \in Servers |-> None]
        /\ hold = [s \in Servers |-> None] /\ gen = [s \in Servers |-> 0]
        /\ counted = [s \in Servers |-> FALSE] /\ looked = [s \in Servers |-> <<"none", "none", 0>>]
        /\ via = [s \in Servers |-> "none"] /\ err = FALSE /\ lastq = [s \in Servers |-> "fresh"] /\ first = [s \in Servers |-> 0] /\ cleared = [s \in Servers |-> FALSE]

\* unpin_connection! holds the pool's monitor, and the lock of the connection
MonitorFree == tpc \notin {"unpin_flag", "unpin_checkin"}

\* --- the test thread ---
\* pin_connection! takes no lock: its checkout, connection.pinned = true and
\* @pinned_connection = connection are three steps
PinCheckout == /\ tpc = "idle" /\ epoch < MaxPins
               /\ \E c \in Conns : /\ owner[c] = None
                                   /\ owner' = [owner EXCEPT ![c] = T]
                                   /\ tconn' = c
               /\ tpc' = "pin_flag"
               /\ UNCHANGED <<flag, pinned, epoch, txOpen, pc, ret, lease, loc, hold, gen, counted, looked, via, err, lastq, first, cleared>>
PinFlag == /\ tpc = "pin_flag" /\ tpc' = "pin_set"
           /\ flag' = [flag EXCEPT ![tconn] = TRUE] /\ epoch' = epoch + 1
           /\ UNCHANGED <<owner, pinned, tconn, txOpen, pc, ret, lease, loc, hold, gen, counted, looked, via, err, lastq, first, cleared>>
PinSet == /\ tpc = "pin_set" /\ tpc' = "pinned" /\ pinned' = tconn
          /\ UNCHANGED <<owner, flag, tconn, epoch, txOpen, pc, ret, lease, loc, hold, gen, counted, looked, via, err, lastq, first, cleared>>

BeginTx == tpc = "pinned" /\ ~txOpen /\ txOpen' = TRUE
           /\ UNCHANGED <<owner, flag, pinned, tpc, tconn, epoch, pc, ret, lease, loc, hold, gen, counted, looked, via, err, lastq, first, cleared>>
EndTx   == txOpen /\ txOpen' = FALSE
           /\ UNCHANGED <<owner, flag, pinned, tpc, tconn, epoch, pc, ret, lease, loc, hold, gen, counted, looked, via, err, lastq, first, cleared>>

\* unpin_connection!, under the lock of the connection and the monitor:
\* @pinned_connection = nil, then connection.pinned = false, then steal! and
\* checkin. Threads that read without a lock see each of the three.
UnpinStart ==
  /\ tpc = "pinned" /\ ~txOpen
  /\ Quiesce => \A s \in Servers : pc[s] = "out"
  /\ UnpinWaits => \A s \in Servers : ~counted[s]
  /\ pinned' = None /\ tpc' = "unpin_flag"
  /\ lease' = [s \in Servers |->
                 IF UnpinClears /\ lease[s] = tconn /\ owner[tconn] # s THEN None ELSE lease[s]]
  /\ UNCHANGED <<owner, flag, tconn, epoch, txOpen, pc, ret, loc, hold, gen, counted, looked, via, err, lastq, first, cleared>>
UnpinFlag == /\ tpc = "unpin_flag" /\ tpc' = "unpin_checkin"
             /\ flag' = [flag EXCEPT ![tconn] = FALSE]
             /\ UNCHANGED <<owner, pinned, tconn, epoch, txOpen, pc, ret, lease, loc, hold, gen, counted, looked, via, err, lastq, first, cleared>>
UnpinCheckin == /\ tpc = "unpin_checkin" /\ tpc' = "idle"
                /\ owner' = [owner EXCEPT ![tconn] = None] /\ tconn' = None
                /\ UNCHANGED <<flag, pinned, epoch, txOpen, pc, ret, lease, loc, hold, gen, counted, looked, via, err, lastq, first, cleared>>

\* --- server threads: a unit of work between ExecutorHooks.run and .complete ---
\* "connection.pinned" as a check of s reads it: with PinGeneration, pinned by
\* the pin the thread borrowed from
PinnedFor(s, c) == flag[c] /\ (PinGeneration => gen[s] = epoch)

\* What a connection is to a thread: its own or the connection of the pin it
\* borrowed from; borrowed from a pin made after the first one this unit of work
\* borrowed from; kept from an earlier pin; in @available; or another thread's.
Kind(s, c) == IF c = None THEN "none"
              ELSE IF owner[c] = s THEN "fresh"
              ELSE IF flag[c] /\ gen[s] = epoch THEN (IF first[s] = epoch THEN "fresh" ELSE "crossed")
              ELSE IF flag[c] THEN "repinned"
              ELSE IF owner[c] = None THEN "free" ELSE "others"

\* connection_lease, called for o: "acq" (lease_connection, with_connection),
\* "rel" (release_connection) or "cmp" (active_connection? in ExecutorHooks.complete);
\* r is where the caller goes when it is done.
\* With #60924 it reads the lease, then owner, then pinned, then clears.
Lookup(s, o, r) ==
  /\ looked' = [looked EXCEPT ![s] = <<o, Kind(s, lease[s]), epoch>>]
  /\ IF LookupCheck /\ lease[s] # None
       THEN pc' = [pc EXCEPT ![s] = "lk_owner"] /\ loc' = [loc EXCEPT ![s] = lease[s]]
       ELSE pc' = [pc EXCEPT ![s] = o] /\ loc' = [loc EXCEPT ![s] = None]
  /\ ret' = [ret EXCEPT ![s] = r]
  /\ UNCHANGED <<owner, flag, pinned, tvars, lease, hold, gen, counted, via, err, lastq, first, cleared>>

Start(s) == pc[s] = "out" /\ pc' = [pc EXCEPT ![s] = "idle"]
            /\ first' = [first EXCEPT ![s] = 0] /\ cleared' = [cleared EXCEPT ![s] = FALSE]
            /\ UNCHANGED <<owner, flag, pinned, tvars, ret, lease, loc, hold, gen, counted, looked, via, err, lastq>>

\* lease_connection or with_connection; release_connection; ExecutorHooks.complete
Acquire(s)  == pc[s] = "idle" /\ hold[s] = None /\ Lookup(s, "acq", "idle")
Release(s)  == pc[s] = "idle" /\ hold[s] = None /\ Lookup(s, "rel", "idle")
Complete(s) == pc[s] = "idle" /\ hold[s] = None /\ Lookup(s, "cmp", "out")

\* #60924: connection.owner != context
LkOwner(s) == /\ pc[s] = "lk_owner"
              /\ pc' = [pc EXCEPT ![s] = IF owner[loc[s]] = s THEN looked[s][1] ELSE "lk_pinned"]
              /\ UNCHANGED <<owner, flag, pinned, tvars, ret, lease, loc, hold, gen, counted, looked, via, err, lastq, first, cleared>>
\* #60924: !connection.pinned
LkPinned(s) == /\ pc[s] = "lk_pinned"
               /\ pc' = [pc EXCEPT ![s] = IF PinnedFor(s, loc[s]) THEN looked[s][1] ELSE "lk_clear"]
               /\ UNCHANGED <<owner, flag, pinned, tvars, ret, lease, loc, hold, gen, counted, looked, via, err, lastq, first, cleared>>
\* #60924: lease.clear(connection)
LkClear(s) == /\ pc[s] = "lk_clear"
              /\ lease' = [lease EXCEPT ![s] = IF lease[s] = loc[s] THEN None ELSE lease[s]]
              /\ pc' = [pc EXCEPT ![s] = looked[s][1]]
              /\ cleared' = [cleared EXCEPT ![s] = cleared[s] \/ lease[s] = loc[s]]
              /\ UNCHANGED <<owner, flag, pinned, tvars, ret, loc, hold, gen, counted, looked, via, err, lastq, first>>

\* lease_connection: "checkout_lease(lease) unless lease.connection";
\* with_connection: "if lease.connection ... yield lease.connection"
AcqRead(s) == /\ pc[s] = "acq"
              /\ IF lease[s] # None
                   THEN /\ hold' = [hold EXCEPT ![s] = lease[s]] /\ pc' = [pc EXCEPT ![s] = "idle"]
                        /\ via' = [via EXCEPT ![s] = "lookup"]
                   ELSE UNCHANGED <<hold, via>> /\ pc' = [pc EXCEPT ![s] = "co"]
              /\ UNCHANGED <<owner, flag, pinned, tvars, ret, lease, loc, gen, counted, looked, err, lastq, first, cleared>>
\* checkout: "while (connection = @pinned_connection)", read without a lock
CoRead(s) == /\ pc[s] = "co"
             /\ loc' = [loc EXCEPT ![s] = pinned]
             /\ pc' = [pc EXCEPT ![s] = IF pinned = None THEN "co_acq" ELSE "co_pin"]
             /\ UNCHANGED <<owner, flag, pinned, tvars, ret, lease, hold, gen, counted, looked, via, err, lastq, first, cleared>>
\* checkout, under the lock of the connection and the monitor: still pinned?
CoPin(s) == /\ pc[s] = "co_pin" /\ MonitorFree
            /\ IF pinned = loc[s]
                 THEN /\ pc' = [pc EXCEPT ![s] = "co_set"]
                      /\ gen' = [gen EXCEPT ![s] = epoch]
                      /\ counted' = [counted EXCEPT ![s] = UnpinWaits]
                      /\ first' = [first EXCEPT ![s] = IF first[s] = 0 THEN epoch ELSE first[s]]
                 ELSE pc' = [pc EXCEPT ![s] = "co"] /\ UNCHANGED <<gen, counted, first>>
            /\ UNCHANGED <<owner, flag, pinned, tvars, ret, lease, loc, hold, looked, via, err, lastq, cleared>>
\* checkout: acquire_connection and AbstractAdapter#lease, under the monitor
CoAcq(s) == /\ pc[s] = "co_acq" /\ MonitorFree
            /\ \E c \in Conns : /\ owner[c] = None
                                 /\ owner' = [owner EXCEPT ![c] = s]
                                 /\ loc' = [loc EXCEPT ![s] = c]
            /\ gen' = [gen EXCEPT ![s] = 0]
            /\ pc' = [pc EXCEPT ![s] = "co_set"]
            /\ UNCHANGED <<flag, pinned, tvars, ret, lease, hold, counted, looked, via, err, lastq, first, cleared>>
\* checkout_lease: "lease.connection = connection", with no lock
CoSet(s) == /\ pc[s] = "co_set"
            /\ lease' = [lease EXCEPT ![s] = loc[s]]
            /\ hold' = [hold EXCEPT ![s] = loc[s]]
            /\ pc' = [pc EXCEPT ![s] = "idle"]
            /\ via' = [via EXCEPT ![s] = "checkout"]
            /\ UNCHANGED <<owner, flag, pinned, tvars, ret, loc, gen, counted, looked, err, lastq, first, cleared>>

\* A query on the connection in hand, under the lock of the connection. It
\* waits for an unpin until the unpin has replaced the lock (lock_thread = nil,
\* in the same block as pinned = false), and not for its checkin. ConcurrentUseCheck, the lock of a connection nobody
\* pins, raises only while the owner is inside a query of its own.
\* With UseCheck the thread raises instead, once it has the lock, unless the
\* connection is its own or pinned.
Query(s) == /\ pc[s] = "idle" /\ hold[s] # None
            /\ ~(tpc = "unpin_flag" /\ hold[s] = tconn)
            /\ IF UseCheck /\ owner[hold[s]] # s /\ ~PinnedFor(s, hold[s])
                 THEN hold' = [hold EXCEPT ![s] = None] /\ UNCHANGED lastq
                 ELSE lastq' = [lastq EXCEPT ![s] = Kind(s, hold[s])] /\ UNCHANGED hold
            /\ UNCHANGED <<owner, flag, pinned, tvars, pc, ret, lease, loc, gen, counted, looked, via, err, first, cleared>>
\* the block of with_connection ends, or the caller drops the connection
Drop(s) == /\ pc[s] = "idle" /\ hold[s] # None
           /\ hold' = [hold EXCEPT ![s] = None]
           /\ lastq' = [lastq EXCEPT ![s] = "fresh"]
           /\ UNCHANGED <<owner, flag, pinned, tvars, pc, ret, lease, loc, gen, counted, looked, via, err, first, cleared>>

\* release_connection: "if conn = connection_lease.release"
RelTake(s) == /\ pc[s] = "rel"
              /\ loc' = [loc EXCEPT ![s] = lease[s]]
              /\ lease' = [lease EXCEPT ![s] = None]
              /\ pc' = [pc EXCEPT ![s] = IF lease[s] = None THEN ret[s] ELSE "ci"]
              /\ UNCHANGED <<owner, flag, pinned, tvars, ret, hold, gen, counted, looked, via, err, lastq, first, cleared>>
\* checkin: "return if @pinned_connection.equal?(conn)", read without a lock
CiRead(s) == /\ pc[s] = "ci"
             /\ IF pinned = loc[s]
                  THEN /\ pc' = [pc EXCEPT ![s] = ret[s]]
                       /\ counted' = [counted EXCEPT ![s] = FALSE]
                  ELSE pc' = [pc EXCEPT ![s] = "ci_expire"] /\ UNCHANGED counted
             /\ UNCHANGED <<owner, flag, pinned, tvars, ret, lease, loc, hold, gen, looked, via, err, lastq, first, cleared>>
\* checkin, under the lock of the connection and the monitor: conn.expire,
\* which raises for a connection of another thread or of none, and changes
\* nothing. With UseCheck it returns instead.
CiExpire(s) == /\ pc[s] = "ci_expire" /\ MonitorFree
               /\ IF owner[loc[s]] = s
                    THEN owner' = [owner EXCEPT ![loc[s]] = None] /\ UNCHANGED err
                    ELSE err' = ~UseCheck /\ UNCHANGED owner
               /\ pc' = [pc EXCEPT ![s] = ret[s]]
               /\ counted' = [counted EXCEPT ![s] = FALSE]
               /\ UNCHANGED <<flag, pinned, tvars, ret, lease, loc, hold, gen, looked, via, lastq, first, cleared>>

\* ExecutorHooks.complete: "if (connection = pool.active_connection?)"
CmpRead(s) == /\ pc[s] = "cmp"
              /\ loc' = [loc EXCEPT ![s] = lease[s]]
              /\ pc' = [pc EXCEPT ![s] = IF lease[s] = None THEN "out" ELSE "cmp_tx"]
              /\ UNCHANGED <<owner, flag, pinned, tvars, ret, lease, hold, gen, counted, looked, via, err, lastq, first, cleared>>
\* "transaction.closed? || !transaction.joinable?": only the test opens one
CmpTx(s) == /\ pc[s] = "cmp_tx"
            /\ pc' = [pc EXCEPT ![s] = IF ~(txOpen /\ loc[s] = tconn) THEN "cmp_rel"
                                         ELSE IF Fix THEN "cmp_pinned" ELSE "out"]
            /\ UNCHANGED <<owner, flag, pinned, tvars, ret, lease, loc, hold, gen, counted, looked, via, err, lastq, first, cleared>>
\* #60182, connection.borrowed?: "@pinned && ..."
CmpPinned(s) == /\ pc[s] = "cmp_pinned"
                /\ pc' = [pc EXCEPT ![s] = IF flag[loc[s]] THEN "cmp_owner" ELSE "out"]
                /\ UNCHANGED <<owner, flag, pinned, tvars, ret, lease, loc, hold, gen, counted, looked, via, err, lastq, first, cleared>>
\* "... && @owner != context"
CmpOwner(s) == /\ pc[s] = "cmp_owner"
               /\ pc' = [pc EXCEPT ![s] = IF owner[loc[s]] # s THEN "cmp_rel" ELSE "out"]
               /\ UNCHANGED <<owner, flag, pinned, tvars, ret, lease, loc, hold, gen, counted, looked, via, err, lastq, first, cleared>>
\* pool.release_connection
CmpRel(s) == pc[s] = "cmp_rel" /\ Lookup(s, "rel", "out")

Next == PinCheckout \/ PinFlag \/ PinSet \/ BeginTx \/ EndTx \/ UnpinStart \/ UnpinFlag \/ UnpinCheckin
        \/ \E s \in Servers :
             \/ Start(s) \/ Acquire(s) \/ Release(s) \/ Complete(s)
             \/ LkOwner(s) \/ LkPinned(s) \/ LkClear(s)
             \/ AcqRead(s) \/ CoRead(s) \/ CoPin(s) \/ CoAcq(s) \/ CoSet(s)
             \/ Query(s) \/ Drop(s)
             \/ RelTake(s) \/ CiRead(s) \/ CiExpire(s)
             \/ CmpRead(s) \/ CmpTx(s) \/ CmpPinned(s) \/ CmpOwner(s) \/ CmpRel(s)
Spec == Init /\ [][Next]_vars
Sym == Permutations(Servers) \cup Permutations(Conns)

\* A thread never holds a lease on a connection that is neither its own nor pinned.
LeaseOwned == \A s \in Servers :
                lease[s] # None => (owner[lease[s]] = s \/ flag[lease[s]])
\* No checkin raises "Cannot expire connection".
NoExpireError == ~err
\* What #60924 promises, as far as it holds: a lookup that began with a lease
\* on a connection that was unpinned returns no lease, unless a pin was made
\* while it looked.
LookupDropsStale == \A s \in Servers :
  (pc[s] \in {"acq", "rel", "cmp"} /\ looked[s][2] \in {"free", "others"} /\ lease[s] # None)
    => epoch > looked[s][3]
\* What it does not: the lease a lookup returns is the thread's own or the
\* pinned connection.
LookupReturnsOwned == \A s \in Servers :
  (pc[s] \in {"acq", "rel", "cmp"} /\ lease[s] # None)
    => (owner[lease[s]] = s \/ flag[lease[s]])
\* Harm to others: no query of a server thread runs on a connection another
\* thread owns, on one in @available, or in the transaction of a later pin.
\* A checkin of such a connection is NoExpireError: expire raises before it
\* changes anything.
Queried(k) == \E s \in Servers : lastq[s] = k
NoQueryOnOthers  == ~Queried("others")
NoQueryOnFree    == ~Queried("free")
NoQueryInNextPin == ~Queried("repinned")
\* A unit of work that borrowed from one pin never queries the connection of a
\* later one, whichever way it got it: a checkout after the next pin does too.
NoQueryAcrossPins == ~Queried("repinned") /\ ~Queried("crossed")
\* The same, for a thread that had a stale lease and lost it to the lookup of #60924.
NoCrossingAfterClear == \A s \in Servers : ~(lastq[s] = "crossed" /\ cleared[s])
\* The same for a connection that a lookup of the lease returned, rather than
\* the checkout: with #60924, a lookup whose check passed.
NoQueryOnOthersAfterLookup  == \A s \in Servers : ~(lastq[s] = "others" /\ via[s] = "lookup")
NoQueryInNextPinAfterLookup == \A s \in Servers : ~(lastq[s] = "repinned" /\ via[s] = "lookup")
=============================================================================
