-------------------------------- MODULE Pool --------------------------------
(* Checkout, checkin, the reaper and the group operations of
   ActiveRecord::ConnectionAdapters::ConnectionPool, as of rails/rails
   0d690b5060c6. One step of the model is one critical section of the pool's
   monitor (`synchronize`); what Ruby does between two critical sections is
   where other threads' steps interleave. README.md maps actions to methods.

   Each of these constants is TRUE for the code as it is, and FALSE for the
   code before one fix:
   FixLease        4992df6324f
   FixReap         fb134455f47, with a `reset!` that can raise
   KeepLock        9dbbff98885: a nested pin keeps the pinned connection's lock
   AtomicWait      #60249: the last attempt to make a connection and the start
                   of the wait share one critical section
   FlushTopUp      #60249: `flush` makes a connection for each waiting thread,
                   up to the number of connections it took, as `#remove` does
   FixMaintaining  #60256: return_from_maintenance counts @maintaining down
                   when `expire` raises
   CountPinnedOnce #60257: a group operation takes the other connections from
                   the queue, not through checkout, which returns the
                   pinned one; without GroupHoldsMonitor it also counts
                   the pinned connection up front, a count #60612 removed
   KeepPinned      #60258: clear_reloadable_connections keeps the pinned
                   connection in @connections
   BiasContext     #60259: BiasableQueue compares execution contexts, so it
                   prefers a group operation under fiber isolation too
   LockOutside     #60262: disconnect and clear_reloadable_connections call
                   disconnect! on the pinned connection after they left the
                   monitor, inside its lock, and reap skips the pinned
                   connection
   UnlockFirst     #60263: the group operation calls disconnect! on the pinned
                   connection after it released the reaper lock
   WakeOnFailedConnect #60268: a connect that fails wakes the waiting
                   threads when that leaves room, and a woken thread that
                   finds room establishes its own connection
   RecheckPin      #58490: checkout uses the pinned connection whose lock it
                   holds only while that pin lasts, and otherwise releases
                   both locks and reads @pinned_connection again

   rails/rails#60612 is three constants, each TRUE for the code as it is.
   UnpinAtomic: unpin_connection! does all it does in one critical section
   of the monitor, inside the connection's lock. GroupHoldsMonitor: a group
   operation has every connection when each is its own or the pinned one,
   looked at again in every round, and it keeps the monitor from that look
   to the end of its block. RecheckPinnedDisc: the group operation calls
   disconnect! on the connection it saw pinned only when it still is, once
   it has the connection's lock and the monitor.

   rails/rails#59172 is three constants, each TRUE (BiasFix: "signals") for
   the code as it is.
   SkipStalled: @maintaining maps each connection under maintenance to the
   time it started, and one that has run for checkout_timeout or longer
   counts as stalled. try_to_queue_for_background_connection, remove and flush
   leave it out, and the wait behind maintenance lasts until the newest
   maintenance it counted is stalled; then the checkout goes on to
   try_to_checkout_new_connection instead of raising.
   OneDeadline: acquire_connection has one deadline, the wait behind
   maintenance ends at it when it comes before that maintenance is stalled,
   and the last wait gets what is left. With no clock, the deadline may pass
   at any moment.
   BiasFix: a wait of BiasedConditionVariable on @real_cond that was not
   signalled counts itself out of @num_waiting_on_real_cond in an ensure.
   "signals" is what merged, with a counter of the signals; "none" is the
   code before; "count" is the ensure without that counter, which no
   configuration has: it is wrong once two fibers of one thread wait.

   WakeOnRemove is rails/rails#60610, TRUE for the code as it is: remove
   calls @available.wake_all when it leaves a waiting thread to maintenance
   and can_establish_new_connection?, so not while a group operation blocks
   new connections. One waiting in try_to_checkout_new_connection then
   establishes its own connection, as it does since #60268 after a connect
   that failed.

   rails/rails#60621 is three constants, each TRUE for the code as it is.
   OwnerCheck: the lock of a connection that is not pinned is a ConcurrentUseCheck,
   whose synchronize raises when the caller is not the connection's owner and
   the owner is inside it and alive. A pinned connection has the lock of its
   pin, or a NullLock. CheckoutSkipsCheck and DisconnectSkipsCheck are its
   second commit: checkout and disconnect_pinned_connection, which read the
   lock of a connection they saw pinned, do not synchronize on a check.

   The others choose what the environment does.
   LockThreads is the argument of pin_connection!, what lock_threads is in a
   test: TRUE gives the pinned connection a lock of its own, FALSE (as
   parallelize(with: :threads) sets) leaves it its NullLock. Every
   `connection.lock.synchronize` then takes nothing, and every
   `connection.lock.equal?(lock)` holds: a thread in checkout is told that
   the pin changed by `@pinned_connection.equal?(connection)` alone.
   Spurious lets @cond.wait return with no signal and before its timeout, as
   ConditionVariable#wait may.
   Stalls lets maintenance work go on for checkout_timeout and longer, as a
   connect to a server that does not answer does (rails/rails#58990).
   ConnectMayFail lets establishing a connection raise.
   SyncMaint has the reaper thread do the maintenance work itself, as it does
   without an async executor; Workers are the executor's threads otherwise.
   MinConns is min_connections, for prepopulate and flush.
   Pinning lets a thread pin its connection (pin_connection!); Quiesce
   assumes no other thread borrows the pinned connection when it is unpinned,
   and GroupWhilePinned allows disconnect and clear_reloadable_connections
   while a connection is pinned.
   PinnedReloads says whether the pinned connection requires_reloading?, as
   every SQLite connection does: clear_reloadable_connections then calls
   disconnect! on it, inside its lock.
   GroupByPinner assumes only the thread that pinned runs a group operation
   while a connection is pinned. Another thread's would steal the pinned
   connection from the pinner and keep owning it.
   PinStable assumes no thread pins or unpins while a group operation runs.
   TxLocks lets a thread that has the pinned connection hold its lock, as
   inside a transaction block, and call a group operation from there.
   FiberIsolation is isolation_level = :fiber: an execution context is a
   fiber, which stays alive? when it is abandoned.
   Discards adds discard!, at any time, in the same process.
   Forced adds disconnect! and clear_reloadable_connections!, which go on
   when they cannot get every connection. Threads then hold connections the
   pool took back, by design, so only MaintainingCounts is checked with it.
   IdleTimeoutZero lets `flush` take a connection the moment it is idle
   (`flush!`, `flush(0)`); otherwise it only runs while no client is in the
   middle of a checkout, since idle_timeout is far longer than a checkout.
   Repin gives each pin a lock of its own, as Ruby does (pin_connection!
   installs a new lock, unpin_connection! a NullLock), and lets a thread be in
   checkout, between its read of @pinned_connection.lock and that lock, when
   the connection is unpinned, despite Quiesce. Without it the model has one
   lock for every pin, so a checkout that read the lock of an earlier pin
   enters the lock of the next. *)
EXTENDS Naturals, FiniteSets, TLC
CONSTANTS Clients, Reaper, Workers, Conns, None, Max, MaxDead, MinConns,
          FixLease, FixReap, ConnectMayFail, IdleTimeoutZero, AtomicWait,
          FlushTopUp, SyncMaint, Pinning, Quiesce, GroupWhilePinned, Forced,
          KeepLock, FiberIsolation, Discards, CountPinnedOnce,
          PinStable, PinnedReloads, GroupByPinner,
          FixMaintaining, KeepPinned, BiasContext, LockOutside, UnlockFirst,
          TxLocks, WakeOnFailedConnect, Repin, RecheckPin,
          RecheckPinnedDisc, UnpinAtomic, GroupHoldsMonitor, LockThreads,
          SkipStalled, WakeOnRemove, OneDeadline, Stalls, BiasFix, Spurious,
          OwnerCheck, CheckoutSkipsCheck, DisconnectSkipsCheck
VARIABLES conns,          \* @connections
          owner,          \* AbstractAdapter#owner, None when not in use
          avail,          \* @available, the queue's elements
          lease,          \* @leases: the connection in each thread's Lease
          stale,          \* the Lease a thread looked up was dropped by @leases.clear
          pc,             \* where each thread is
          loc,            \* the connection a client has in hand
          tmp,            \* the connection bulk_make_new_connections has in hand
          reapSet,        \* stale_connections of a thread inside #reap
          bulk,           \* connections bulk_make_new_connections still has to make
          alive,          \* Thread#alive?
          nowConnecting,  \* @now_connecting
          blocking,       \* @threads_blocking_new_connections
          reaperLock,     \* the thread holding @reaper_lock
          gop,            \* the group operation that thread runs, or the reaper's stage
          newly,          \* newly_checked_out of that operation
          err,            \* an error raised by lease, expire, steal! or checkout
          maintaining,    \* @maintaining
          visited,        \* connections_visited of a thread inside sequential_maintenance
          pinned,         \* @pinned_connection
          pinner,         \* the thread that pinned it
          collected,      \* collected_conns.size of the group operation
          plock,          \* the thread inside the pinned connection's lock
          mon,            \* a thread that waits for that lock with the pool's monitor
          depth,          \* @pinned_connections_depth
          discarded,      \* discarded?
          pdisc,          \* the thread has the pinned connection left to disconnect
          bgw,            \* the threads that wait for a connection under maintenance
          rlock,          \* the lock a thread read in checkout: "cur" the pinned
                          \* connection's; "held" or "free", that of a pin that
                          \* ended since, still held by its unpin or released
          \* SkipStalled only:
          stl,            \* the threads whose maintenance has run for
                          \* checkout_timeout: `now - started_at < limit` is false
          gstl,           \* the same for the limit a group operation passes,
                          \* what is left of its own timeout
          snap,           \* `upcoming` of a thread that waits behind maintenance:
                          \* its wait lasts until the newest of them is stalled
          bgp,            \* where that thread goes on when the wait runs out
          \* BiasedConditionVariable, the @cond of @available inside with_a_bias_for:
          bias,           \* it is installed
          nreal,          \* @num_waiting_on_real_cond
          sigs,           \* @signals (BiasFix = "signals")
          inside,         \* with OwnerCheck, @inside of each connection's check: the owner
                          \* that is inside it
          seen,           \* with OwnerCheck, the connection a thread read as pinned and
                          \* whose lock it reads next
          gdead           \* timeout_time of the group operation has passed: its
                          \* remaining_timeout is 0 from here on
base == <<conns, owner, avail, lease, stale, pc, loc, tmp, reapSet, bulk, alive,
          nowConnecting, blocking, reaperLock, gop, newly, err>>
ext == <<maintaining, visited, pinned, pinner, collected>>
ext2 == <<plock, mon, depth, rlock, discarded, pdisc, bgw>>
ext3 == <<stl, gstl, snap, bgp>>
bcv == <<bias, nreal, sigs, gdead>>
NoSig == UNCHANGED <<nreal, sigs>>
vars == <<conns, owner, avail, lease, stale, pc, loc, tmp, reapSet, bulk, alive,
          nowConnecting, blocking, reaperLock, gop, newly, err,
          maintaining, visited, pinned, pinner, collected,
          plock, mon, depth, rlock, discarded, pdisc, bgw, stl, gstl, snap, bgp, bias, nreal, sigs, gdead,
          inside, seen>>

Threads == Clients \cup {Reaper} \cup Workers
MaintOn == SyncMaint \/ Workers # {}
Min(a, b) == IF a < b THEN a ELSE b
Sym == Permutations(Clients) \cup Permutations(Conns)

Init == /\ conns = {} /\ avail = {}
        /\ owner = [c \in Conns |-> None]
        /\ lease = [t \in Threads |-> None]
        /\ stale = [t \in Threads |-> FALSE]
        /\ pc = [t \in Threads |-> "idle"]
        /\ loc = [t \in Threads |-> None]
        /\ tmp = [t \in Threads |-> None]
        /\ reapSet = [t \in Threads |-> {}]
        /\ bulk = [t \in Threads |-> 0]
        /\ alive = [t \in Threads |-> TRUE]
        /\ nowConnecting = 0 /\ blocking = 0
        /\ reaperLock = None /\ gop = "none" /\ newly = {} /\ err = ""
        /\ maintaining = 0 /\ visited = [t \in Threads |-> {}]
        /\ pinned = None /\ pinner = None /\ collected = 0
        /\ plock = None /\ mon = None /\ depth = 0 /\ discarded = FALSE
        /\ pdisc = [t \in Threads |-> FALSE] /\ bgw = {}
        /\ rlock = [t \in Threads |-> "cur"]
        /\ stl = {} /\ gstl = {} /\ snap = [t \in Threads |-> {}] /\ bgp = [t \in Threads |-> ""]
        /\ bias = FALSE /\ nreal = 0 /\ sigs = 0 /\ gdead = FALSE
        /\ inside = [c \in Conns |-> None] /\ seen = [t \in Threads |-> None]

\* --- the queue (connection_pool/queue.rb) ---
Waiters == {t \in Threads : pc[t] \in {"waiting", "woken", "expired"}}
NumWaiting == Cardinality(Waiters)                    \* @num_waiting
CanPoll == Cardinality(avail) > NumWaiting            \* can_remove_no_wait?
IsGroup(t) == reaperLock = t /\ t # Reaper
\* With GroupHoldsMonitor a group operation keeps no count: it looks at the owners.
Counted(n) == IF GroupHoldsMonitor THEN 0 ELSE n
\* upcoming_maintenance(limit, now), as thread t reads it under the monitor.
\* #remove and #flush pass @checkout_timeout, a checkout its own timeout,
\* which for a group operation is what is left of twice @checkout_timeout.
Maint == {m \in Threads : pc[m] = "m_work"}
UpcomingSet(t) == IF IsGroup(t) THEN (IF gdead THEN {} ELSE Maint \ gstl) ELSE Maint \ stl
\* where @cond.wait(remaining_timeout) leaves a group operation's thread
GWaitPc == IF gdead THEN "expired" ELSE "waiting"
Upcoming(t) == IF SkipStalled THEN Cardinality(UpcomingSet(t)) ELSE maintaining
\* t starts to wait behind the maintenance it counted, and goes on at p
BgSet(t, p) == IF SkipStalled
                 THEN /\ snap' = [snap EXCEPT ![t] = UpcomingSet(t)]
                      /\ bgp' = [bgp EXCEPT ![t] = p]
                 ELSE UNCHANGED <<snap, bgp>>
BgNone == UNCHANGED <<snap, bgp>>
\* WakeOnRemove: @available.wake_all if upcoming.any? &&
\* can_establish_new_connection?, in #remove, which has taken a connection
\* out by then. Not while a group operation blocks new connections: the others
\* would get ahead of it. #flush needs none: it takes idle connections, which
\* no thread waits with.
WakeLeft(t, p) == IF WakeOnRemove /\ Upcoming(t) > 0
                     /\ blocking = 0 /\ Cardinality(conns) - 1 + nowConnecting < Max
                    THEN [u \in Threads |-> IF p[u] = "waiting" THEN "woken" ELSE p[u]] ELSE p
ForcedOp == gop \in {"disconnect!", "clear!"}

\* --- @cond, and BiasableQueue ---
\* Inside with_a_bias_for, @cond is a BiasedConditionVariable. The thread of
\* the group operation waits on its @real_cond, which counts it in
\* @num_waiting_on_real_cond, and every other thread on the condition the
\* queue had, @other_cond. Before #60259 the comparison never held under fiber
\* isolation, and the group operation waited with the others.
OnReal(t) == bias /\ IsGroup(t) /\ (BiasContext \/ ~FiberIsolation)
\* BiasedConditionVariable#signal: @real_cond.signal while the count is
\* positive, which counts one out, and @other_cond.signal otherwise. Of k
\* signals with a count of n, that many go to @real_cond. One of them wakes
\* the group operation's thread when it waits there. The others wake nobody.
ToReal(k, n) == IF bias THEN Min(k, n) ELSE 0
SigReal(p) == [t \in Threads |-> IF p[t] = "waiting" /\ OnReal(t) THEN "woken" ELSE p[t]]
\* @other_cond.signal, or @cond.signal without a bias: one waiting thread
SigOther(p) ==
  LET W == {t \in Threads : p[t] = "waiting" /\ ~OnReal(t)}
  IN IF W = {} THEN {p} ELSE {[p EXCEPT ![t] = "woken"] : t \in W}
RECURSIVE SigOtherN(_, _)
SigOtherN(p, k) == IF k = 0 THEN {p} ELSE UNION {SigOtherN(q, k - 1) : q \in SigOther(p)}
\* the possible new pcs after k signals, the first with a count of n
SignalSet(p, k, n) == SigOtherN(IF ToReal(k, n) > 0 THEN SigReal(p) ELSE p, k - ToReal(k, n))
AfterN(k, n) == n - ToReal(k, n)
AfterS(k, n, s) == IF BiasFix = "signals" THEN s + ToReal(k, n) ELSE s
\* k times @cond.signal, as Queue#add and #add_back call it
Signals(p, k) == /\ pc' \in SignalSet(p, k, nreal)
                 /\ nreal' = AfterN(k, nreal)
                 /\ sigs' = AfterS(k, nreal, sigs)
\* BiasedConditionVariable#wait returns in thread t. In the code as it is
\* nothing happens to the count: only a signal counts a thread out, also one
\* whose wait timed out. BiasFix is a design for that, an ensure around
\* @real_cond.wait:
\*   "signals"  rails/rails#59172 at 34b7fe8c40d4: signal counts in @signals,
\*              and the ensure takes one of those, or else counts the thread out
\*   "count"    without @signals: @num_waiting_on_real_cond -= 1 if it is positive
ExitN(t) == IF ~OnReal(t) \/ BiasFix = "none" \/ (BiasFix = "signals" /\ sigs > 0) THEN nreal
            ELSE IF nreal > 0 THEN nreal - 1 ELSE 0
ExitS(t) == IF OnReal(t) /\ BiasFix = "signals" /\ sigs > 0 THEN sigs - 1 ELSE sigs
\* ... and t calls it: @num_waiting_on_real_cond += 1
Enter(t, n) == IF OnReal(t) THEN n + 1 ELSE n

\* @available.wake_all, when a connect failed and that leaves room: every
\* waiting thread looks again. Not while a group operation blocks new
\* connections, which would let the others get ahead of it. So no broadcast
\* reaches a BiasedConditionVariable: with_a_bias_for is inside
\* with_new_connections_blocked.
WakeAll(p) == IF WakeOnFailedConnect /\ blocking = 0 /\ Cardinality(conns) + nowConnecting - 1 < Max
                THEN [u \in Threads |-> IF p[u] = "waiting" THEN "woken" ELSE p[u]] ELSE p
CanConnect == blocking = 0 /\ Cardinality(conns) + nowConnecting < Max
\* stale_connections of #reap, which leaves the pinned connection alone since #60262
DeadOwned == {c \in conns : owner[c] # None /\ ~alive[owner[c]] /\ ~(LockOutside /\ c = pinned)}
\* steal! takes the connection out of its owner's Lease, and only that one
Unlease(S) == [u \in Threads |-> IF lease[u] \in S /\ owner[lease[u]] = u THEN None ELSE lease[u]]

\* --- a client: lease_connection / with_connection, then release_connection ---
StartLease(t) ==                                      \* lease = connection_lease
  /\ UNCHANGED bcv
  /\ pc[t] = "idle"
  /\ pc' = [pc EXCEPT ![t] = IF pinned # None THEN (IF OwnerCheck THEN "pin_rl" ELSE "pin_co")
                              ELSE "poll1"]                             \* unless @pinned_connection
  /\ stale' = [stale EXCEPT ![t] = FALSE]
  /\ UNCHANGED <<conns, owner, avail, lease, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err>>

\* @available.poll, ConnectionLeasingQueue leases what it returns
Poll(t) ==
  /\ UNCHANGED bcv
  /\ pc[t] \in {"poll1", "poll2", "wait"}
  /\ IF CanPoll
       THEN \E c \in avail :
              /\ avail' = avail \ {c}
              /\ owner' = [owner EXCEPT ![c] = t]
              /\ loc' = [loc EXCEPT ![t] = c]
              /\ pc' = [pc EXCEPT ![t] = "store"]
       ELSE /\ pc' = [pc EXCEPT ![t] = CASE pc[t] = "poll1" -> IF MaintOn THEN "bg1" ELSE "new1"
                                         [] pc[t] = "poll2" -> IF MaintOn THEN "bg2" ELSE "new2"
                                         [] pc[t] = "wait"  -> "waiting"]
            /\ UNCHANGED <<avail, owner, loc>>
  /\ UNCHANGED <<conns, lease, stale, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err>>

\* try_to_queue_for_background_connection: wait for a connection that is
\* under maintenance instead of making one
Bg(t) ==
  /\ UNCHANGED bcv
  /\ pc[t] \in {"bg1", "bg2"}
  /\ IF Upcoming(t) > NumWaiting
       THEN IF CanPoll
              THEN \E c \in avail :
                     /\ avail' = avail \ {c}
                     /\ owner' = [owner EXCEPT ![c] = t]
                     /\ loc' = [loc EXCEPT ![t] = c]
                     /\ pc' = [pc EXCEPT ![t] = "store"]
              ELSE /\ pc' = [pc EXCEPT ![t] = "waiting"]
                   /\ UNCHANGED <<avail, owner, loc>>
       ELSE /\ pc' = [pc EXCEPT ![t] = IF pc[t] = "bg1" THEN "new1" ELSE "new2"]
            /\ UNCHANGED <<avail, owner, loc>>
  /\ UNCHANGED <<conns, lease, stale, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err>>

\* try_to_checkout_new_connection, its first critical section. The second
\* attempt is followed by @available.poll(checkout_timeout) in a critical
\* section of its own; AtomicWait joins the two.
TryNew(t) ==
  /\ UNCHANGED bcv
  /\ pc[t] \in {"new1", "new2"}
  /\ IF CanConnect
       THEN /\ nowConnecting' = nowConnecting + 1
            /\ pc' = [pc EXCEPT ![t] = "connect"]
            /\ UNCHANGED <<avail, owner, loc>>
       ELSE /\ UNCHANGED nowConnecting
            /\ IF pc[t] = "new2" /\ AtomicWait /\ CanPoll
                 THEN \E c \in avail :
                        /\ avail' = avail \ {c}
                        /\ owner' = [owner EXCEPT ![c] = t]
                        /\ loc' = [loc EXCEPT ![t] = c]
                        /\ pc' = [pc EXCEPT ![t] = "store"]
                 ELSE /\ pc' = [pc EXCEPT ![t] = IF pc[t] = "new1" THEN "reap"
                                                   ELSE IF AtomicWait THEN "waiting"
                                                   ELSE "wait"]
                      /\ UNCHANGED <<avail, owner, loc>>
  /\ UNCHANGED <<conns, lease, stale, tmp, reapSet, bulk, alive,
                 blocking, reaperLock, gop, newly, err>>

\* ... and its second: adopt_connection and conn.lease, or the connect raised
Connect(t) ==
  /\ UNCHANGED bcv
  /\ pc[t] = "connect"
  /\ nowConnecting' = nowConnecting - 1
  /\ \/ \E c \in Conns \ conns :
          /\ conns' = conns \cup {c}
          /\ owner' = [owner EXCEPT ![c] = t]
          /\ loc' = [loc EXCEPT ![t] = c]
          /\ pc' = [pc EXCEPT ![t] = "store"]
     \/ /\ ConnectMayFail
        /\ pc' = WakeAll([pc EXCEPT ![t] = "idle"])
        /\ UNCHANGED <<conns, owner, loc>>
  /\ UNCHANGED <<avail, lease, stale, tmp, reapSet, bulk, alive,
                 blocking, reaperLock, gop, newly, err>>

\* lease.connection = checkout, on the Lease looked up before the checkout
Store(t) ==
  /\ UNCHANGED bcv
  /\ pc[t] = "store"
  /\ lease' = IF stale[t] /\ ~FixLease THEN lease ELSE [lease EXCEPT ![t] = loc[t]]
  /\ stale' = [stale EXCEPT ![t] = FALSE]
  /\ pc' = [pc EXCEPT ![t] = "holding"]
  /\ UNCHANGED <<conns, owner, avail, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err>>

\* release_connection: connection_lease.release ...
Release(t) ==
  /\ UNCHANGED bcv
  /\ pc[t] = "holding"
  /\ pc' = [pc EXCEPT ![t] = IF lease[t] = None THEN "idle" ELSE "checkin"]
  /\ loc' = [loc EXCEPT ![t] = lease[t]]
  /\ lease' = [lease EXCEPT ![t] = None]
  /\ UNCHANGED <<conns, owner, avail, stale, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err>>

\* ... then checkin: conn.expire and @available.add
Checkin(t) ==
  /\ UNCHANGED <<bias, gdead>>
  /\ pc[t] = "checkin"
  /\ IF loc[t] = pinned                               \* return if @pinned_connection.equal?(conn)
       THEN /\ loc' = [loc EXCEPT ![t] = None]
            /\ pc' = [pc EXCEPT ![t] = "idle"]
            /\ UNCHANGED <<owner, avail, err>> /\ NoSig
       ELSE IF owner[loc[t]] = t
       THEN /\ owner' = [owner EXCEPT ![loc[t]] = None]
            /\ avail' = avail \cup {loc[t]}
            /\ loc' = [loc EXCEPT ![t] = None]
            /\ Signals([pc EXCEPT ![t] = "idle"], 1)
            /\ UNCHANGED err
       ELSE err' = "Cannot expire connection" /\ UNCHANGED <<owner, avail, loc, pc>> /\ NoSig
  /\ UNCHANGED <<conns, lease, stale, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly>>

\* the thread ends without returning its connection. A fiber that is abandoned
\* while it is suspended does not end: it stays alive?.
Die(t) ==
  /\ UNCHANGED bcv
  /\ pc[t] = "holding"
  /\ ~(pinned # None /\ t = pinner)
  /\ Cardinality({u \in Threads : pc[u] = "dead"}) < MaxDead
  /\ alive' = IF FiberIsolation THEN alive ELSE [alive EXCEPT ![t] = FALSE]
  /\ pc' = [pc EXCEPT ![t] = "dead"]
  /\ loc' = [loc EXCEPT ![t] = None]
  /\ UNCHANGED <<conns, owner, avail, lease, stale, tmp, reapSet, bulk,
                 nowConnecting, blocking, reaperLock, gop, newly, err>>

\* --- Queue#wait_poll ---
\* For a group operation the timeout of the last wait is what is left until
\* timeout_time, so every wait after it has a timeout of 0 (gdead): it returns
\* at once, with what the queue has or to raise.
\* The wait behind maintenance does not end before the newest it counted is
\* stalled: upcoming.max + checkout_timeout - now. With OneDeadline it ends at
\* the deadline of the checkout when that comes first, at any moment here.
\* A group operation passes what is left until timeout_time as its limit, so
\* at its first wait every maintenance it counted is stalled before the
\* deadline. At its second ("g_final") one that started since is not, and
\* that wait may end at the deadline, with nothing left for the last one.
AtDeadline(t) == OneDeadline /\ bgp[t] # "" /\ (IsGroup(t) => bgp[t] = "g_final")
Expire(t) ==                                          \* the timeout passes
  /\ UNCHANGED <<bias, nreal, sigs>>
  /\ pc[t] = "waiting"
  /\ \/ /\ bgp[t] # "" => snap[t] \subseteq (IF IsGroup(t) THEN gstl ELSE stl)
        /\ gdead' = (gdead \/ (IsGroup(t) /\ bgp[t] = ""))
     \/ /\ AtDeadline(t)
        /\ gdead' = (gdead \/ IsGroup(t))
  /\ pc' = [pc EXCEPT ![t] = "expired"]
  /\ UNCHANGED <<conns, owner, avail, lease, stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err>>

\* @cond.wait returns early, with no signal: wait_poll looks at the queue and
\* the time, and waits again
SpuriousWake(t) ==
  /\ Spurious /\ pc[t] = "waiting"
  /\ pc' = [pc EXCEPT ![t] = "woken"]
  /\ UNCHANGED <<conns, owner, avail, lease, stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err, bcv>>

\* back from @cond.wait with the monitor: `return remove if any?`, else raise
\* ConnectionTimeoutError once the time is up, else wait again. With
\* WakeOnFailedConnect a thread that waits in try_to_checkout_new_connection
\* and finds room for a connection establishes one. A thread that waits for a
\* connection under maintenance (bgw) does not: there it waits with room.
\* With SkipStalled the wait behind maintenance does not raise when it runs
\* out: the rescue returns nil, and the checkout goes on (bgp) in a critical
\* section of its own, a group operation in the one it has.
Retries(t) == WakeOnFailedConnect /\ ~IsGroup(t) /\ t \notin bgw /\ CanConnect
Wake(t) ==
  /\ UNCHANGED <<bias, gdead>>
  /\ pc[t] \in {"woken", "expired"}
  /\ ~(pc[t] = "expired" /\ bgp[t] = "g_acq" /\ avail = {})     \* GAcq
  /\ IF avail # {}
       THEN \E c \in avail :
              /\ avail' = avail \ {c}
              /\ owner' = [owner EXCEPT ![c] = t]
              /\ IF IsGroup(t)
                   THEN /\ newly' = newly \cup {c}
                        /\ collected' = Counted(collected + 1)
                        /\ pc' = [pc EXCEPT ![t] = "g_loop"]
                        /\ UNCHANGED loc
                   ELSE /\ loc' = [loc EXCEPT ![t] = c]
                        /\ pc' = [pc EXCEPT ![t] = "store"]
                        /\ UNCHANGED <<newly, collected>>
              /\ UNCHANGED nowConnecting
       ELSE /\ UNCHANGED <<avail, owner, loc, newly, collected>>
            /\ IF Retries(t)
                 THEN /\ nowConnecting' = nowConnecting + 1
                      /\ pc' = [pc EXCEPT ![t] = "connect"]
                 \* ExclusiveConnectionTimeoutError leaves with_a_bias_for (GUnbias)
                 ELSE /\ pc' = [pc EXCEPT ![t] =
                                  IF pc[t] = "woken" THEN "waiting"
                                  ELSE IF bgp[t] = "g_final" THEN GWaitPc
                                  ELSE IF bgp[t] # "" THEN bgp[t]
                                  ELSE IF IsGroup(t) THEN "g_unb_fail"
                                  ELSE "idle"]
                      /\ UNCHANGED nowConnecting
  /\ bgw' = IF pc'[t] = "waiting" THEN bgw ELSE bgw \ {t}
  /\ LET stays == pc[t] = "woken" /\ pc'[t] = "waiting"
     IN /\ bgp' = IF stays THEN bgp ELSE [bgp EXCEPT ![t] = ""]
        /\ snap' = IF stays THEN snap ELSE [snap EXCEPT ![t] = {}]
  \* @cond.wait returned, and wait_poll calls it again when the thread goes on waiting
  /\ nreal' = IF pc'[t] \in {"waiting", "expired"} THEN Enter(t, ExitN(t)) ELSE ExitN(t)
  /\ sigs' = ExitS(t)
  /\ UNCHANGED <<conns, lease, stale, tmp, reapSet, bulk, alive,
                 blocking, reaperLock, gop, err,
                 maintaining, visited, pinned, pinner, stl, gstl>>

\* --- reap, from acquire_connection or from the reaper thread ---
Reap(t) ==                                            \* steal! from dead owners
  /\ UNCHANGED bcv
  /\ pc[t] = "reap"
  /\ owner' = [c \in Conns |-> IF c \in DeadOwned THEN t ELSE owner[c]]
  /\ lease' = Unlease(DeadOwned)
  /\ reapSet' = [reapSet EXCEPT ![t] = DeadOwned]
  /\ pc' = [pc EXCEPT ![t] = "reaping"]
  /\ UNCHANGED <<conns, avail, stale, loc, tmp, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err>>

Reaping(t) ==
  /\ UNCHANGED <<bias, gdead>>
  /\ pc[t] = "reaping"
  /\ IF reapSet[t] = {}
       THEN /\ pc' = [pc EXCEPT ![t] = IF t = Reaper THEN "flush" ELSE "poll2"]
            /\ UNCHANGED <<conns, owner, avail, reapSet, bulk, reaperLock>> /\ NoSig
       ELSE \E c \in reapSet[t] :
              \/ /\ owner[c] = t                              \* reset!, checkin
                 /\ reapSet' = [reapSet EXCEPT ![t] = @ \ {c}]
                 /\ IF c = pinned
                      THEN UNCHANGED <<owner, avail, pc>> /\ NoSig
                      ELSE /\ owner' = [owner EXCEPT ![c] = None]
                           /\ avail' = avail \cup {c}
                           /\ Signals(pc, 1)
                 /\ UNCHANGED <<conns, bulk, reaperLock>>
              \/ /\ conns' = conns \ {c}                      \* remove
                 /\ owner' = [owner EXCEPT ![c] = IF @ = t THEN None ELSE @]
                 /\ reapSet' = [reapSet EXCEPT ![t] = @ \ {c}]
                 /\ IF NumWaiting > Upcoming(t)               \* needs_new_connection
                      THEN /\ bulk' = [bulk EXCEPT ![t] = 1]
                           /\ pc' = [WakeLeft(t, pc) EXCEPT ![t] = "mk_reserve"]
                      ELSE pc' = WakeLeft(t, pc) /\ UNCHANGED bulk
                 /\ avail' = avail \ {c}
                 /\ UNCHANGED reaperLock /\ NoSig
              \/ /\ ~FixReap                                  \* reset! raises out of reap
                 /\ reapSet' = [reapSet EXCEPT ![t] = {}]
                 /\ pc' = [pc EXCEPT ![t] = "idle"]
                 /\ reaperLock' = IF reaperLock = t THEN None ELSE reaperLock
                 /\ UNCHANGED <<conns, owner, avail, bulk>> /\ NoSig
  /\ UNCHANGED <<lease, stale, loc, tmp, alive, nowConnecting, blocking, gop, newly, err>>

\* the reaper's next stage: prepopulate, then the maintenance work
AfterPrepopulate == IF SyncMaint THEN "m_pick" ELSE "r_unlock"
AfterFlush == IF MinConns > 0 THEN "pp" ELSE AfterPrepopulate

\* --- bulk_make_new_connections: try_to_checkout_new_connection, checkin ---
MkNext(t, p, n) == [p EXCEPT ![t] = IF n > 0 THEN "mk_reserve"
                                   ELSE IF IsGroup(t) THEN "g_unlock"
                                   ELSE IF t = Reaper /\ gop = "flush" THEN AfterFlush
                                   ELSE IF t = Reaper /\ gop = "prepopulate" THEN "pp_loop"
                                   ELSE "reaping"]
MkReserve(t) ==
  /\ UNCHANGED bcv
  /\ pc[t] = "mk_reserve"
  /\ IF CanConnect
       THEN /\ nowConnecting' = nowConnecting + 1
            /\ pc' = [pc EXCEPT ![t] = "mk_connect"]
            /\ UNCHANGED bulk
       ELSE /\ bulk' = [bulk EXCEPT ![t] = @ - 1]
            /\ pc' = MkNext(t, pc, bulk[t] - 1)
            /\ UNCHANGED nowConnecting
  /\ UNCHANGED <<conns, owner, avail, lease, stale, loc, tmp, reapSet, alive,
                 blocking, reaperLock, gop, newly, err>>

MkConnect(t) ==
  /\ UNCHANGED bcv
  /\ pc[t] = "mk_connect"
  /\ nowConnecting' = nowConnecting - 1
  /\ \/ \E c \in Conns \ conns :
          /\ conns' = conns \cup {c}
          /\ owner' = [owner EXCEPT ![c] = t]
          /\ tmp' = [tmp EXCEPT ![t] = c]
          /\ pc' = [pc EXCEPT ![t] = "mk_checkin"]
          /\ UNCHANGED bulk
     \/ /\ ConnectMayFail                              \* reported, the loop goes on
        /\ bulk' = [bulk EXCEPT ![t] = @ - 1]
        /\ pc' = WakeAll(MkNext(t, pc, bulk[t] - 1))
        /\ UNCHANGED <<conns, owner, tmp>>
  /\ UNCHANGED <<avail, lease, stale, loc, reapSet, alive,
                 blocking, reaperLock, gop, newly, err>>

MkCheckin(t) ==
  /\ UNCHANGED <<bias, gdead>>
  /\ pc[t] = "mk_checkin"
  /\ tmp' = [tmp EXCEPT ![t] = None]
  /\ bulk' = [bulk EXCEPT ![t] = @ - 1]
  /\ IF owner[tmp[t]] = t
       THEN /\ owner' = [owner EXCEPT ![tmp[t]] = None]
            /\ avail' = avail \cup {tmp[t]}
            /\ Signals(MkNext(t, pc, bulk[t] - 1), 1)
       ELSE /\ pc' = MkNext(t, pc, bulk[t] - 1)         \* stolen: expire raises, reported
            /\ UNCHANGED <<owner, avail>> /\ NoSig
  /\ UNCHANGED <<conns, lease, stale, loc, reapSet, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err>>

\* --- the reaper thread: pool.reaper_lock { pool.reap; pool.flush } ---
RStart ==
  /\ UNCHANGED bcv
  /\ pc[Reaper] = "idle" /\ reaperLock = None
  /\ reaperLock' = Reaper
  /\ pc' = [pc EXCEPT ![Reaper] = "reap"]
  /\ UNCHANGED <<conns, owner, avail, lease, stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, gop, newly, err>>

ClientsQuiet == \A t \in Clients : pc[t] \in {"idle", "holding", "using", "dead", "tx"}
\* FlushTopUp: bulk_make_new_connections for the waiting threads that no
\* connection under maintenance will serve, still under the reaper lock
Flush ==
  /\ UNCHANGED bcv
  /\ pc[Reaper] = "flush"
  /\ \E F \in SUBSET {c \in conns : owner[c] = None} :
       LET need == IF FlushTopUp /\ NumWaiting > Upcoming(Reaper)
                     THEN Min(Cardinality(F), NumWaiting - Upcoming(Reaper)) ELSE 0
       IN /\ F # {} => IdleTimeoutZero \/ ClientsQuiet
          \* idles_to_retain, unless everything is flushed
          /\ ~IdleTimeoutZero => Cardinality(conns \ F) >= Min(MinConns, Cardinality(conns))
          /\ conns' = conns \ F
          /\ avail' = avail \ F
          /\ IF need > 0
               THEN /\ bulk' = [bulk EXCEPT ![Reaper] = need]
                    /\ gop' = "flush"
                    /\ pc' = [pc EXCEPT ![Reaper] = "mk_reserve"]
                    /\ UNCHANGED reaperLock
               ELSE IF AfterFlush = "r_unlock"
               THEN /\ reaperLock' = None
                    /\ pc' = [pc EXCEPT ![Reaper] = "idle"]
                    /\ UNCHANGED <<bulk, gop>>
               ELSE /\ pc' = [pc EXCEPT ![Reaper] = AfterFlush]
                    /\ UNCHANGED <<bulk, gop, reaperLock>>
  /\ UNCHANGED <<owner, lease, stale, loc, tmp, reapSet, alive,
                 nowConnecting, blocking, newly, err>>

RUnlock ==
  /\ UNCHANGED bcv
  /\ pc[Reaper] = "r_unlock"
  /\ reaperLock' = None /\ gop' = "none"
  /\ pc' = [pc EXCEPT ![Reaper] = "idle"]
  /\ UNCHANGED <<conns, owner, avail, lease, stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, newly, err>>

\* prepopulate: while new_conn = try_to_checkout_new_connection { @connections.size < @min_connections }
Prepopulate ==
  /\ UNCHANGED bcv
  /\ pc[Reaper] \in {"pp", "pp_loop"}
  /\ \/ /\ pc[Reaper] = "pp"                          \* return unless @activated
        /\ pc' = [pc EXCEPT ![Reaper] = AfterPrepopulate]
        /\ UNCHANGED <<nowConnecting, bulk, gop>>
     \/ IF CanConnect /\ Cardinality(conns) < MinConns
          THEN /\ nowConnecting' = nowConnecting + 1
               /\ bulk' = [bulk EXCEPT ![Reaper] = 1]
               /\ gop' = "prepopulate"
               /\ pc' = [pc EXCEPT ![Reaper] = "mk_connect"]
          ELSE /\ pc' = [pc EXCEPT ![Reaper] = AfterPrepopulate]
               /\ UNCHANGED <<nowConnecting, bulk, gop>>
  /\ UNCHANGED <<conns, owner, avail, lease, stale, loc, tmp, reapSet, alive,
                 blocking, reaperLock, newly, err>>

\* --- sequential_maintenance: retire_old_connections, keep_alive, preconnect ---
\* They differ in the idle connection they pick and in what they do to it
\* outside the monitor, so they are one pass here. The reaper thread runs it
\* under the reaper lock (SyncMaint), an executor thread without it.
WStart(w) ==                                          \* @async_executor.post(&perform_work)
  /\ UNCHANGED bcv
  /\ pc[w] = "idle"
  /\ pc' = [pc EXCEPT ![w] = "m_pick"]
  /\ UNCHANGED <<conns, owner, avail, lease, stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err>>

\* perform_work picks a connection: checkout_for_maintenance
MPick(m) ==
  /\ UNCHANGED bcv
  /\ pc[m] = "m_pick"
  /\ \/ \E c \in {d \in conns : owner[d] = None} \ visited[m] :
          /\ owner' = [owner EXCEPT ![c] = m]
          /\ avail' = avail \ {c}
          /\ tmp' = [tmp EXCEPT ![m] = c]
          /\ maintaining' = maintaining + 1
          /\ visited' = [visited EXCEPT ![m] = @ \cup {c}]
          /\ pc' = [pc EXCEPT ![m] = "m_work"]
     \/ /\ visited' = [visited EXCEPT ![m] = {}]       \* no candidate is left
        /\ pc' = [pc EXCEPT ![m] = IF m = Reaper THEN "r_unlock" ELSE "idle"]
        /\ UNCHANGED <<owner, avail, tmp, maintaining>>
  /\ UNCHANGED <<conns, lease, stale, loc, reapSet, bulk, alive, nowConnecting,
                 blocking, reaperLock, gop, newly, err, pinned, pinner, collected, ext3>>

\* return_from_maintenance: conn.expire(false), @available.add_back, @maintaining -= 1.
\* expire raises when the connection was stolen. Before #60256 that was before
\* the count went down.
MReturn(m) ==
  /\ UNCHANGED <<bias, gdead>>
  /\ pc[m] = "m_work"
  /\ tmp' = [tmp EXCEPT ![m] = None]
  /\ IF owner[tmp[m]] = m
       THEN /\ owner' = [owner EXCEPT ![tmp[m]] = None]
            /\ avail' = avail \cup {tmp[m]}
            /\ maintaining' = maintaining - 1
            /\ Signals([pc EXCEPT ![m] = "m_pick"], 1)
            /\ UNCHANGED visited
       ELSE /\ pc' = [pc EXCEPT ![m] = IF m = Reaper THEN "r_unlock" ELSE "idle"]
            /\ visited' = [visited EXCEPT ![m] = {}]
            /\ maintaining' = IF FixMaintaining THEN maintaining - 1 ELSE maintaining
            /\ UNCHANGED <<owner, avail>> /\ NoSig
  \* @maintaining.delete(conn): a wait that counted it lasts no longer for it
  /\ stl' = stl \ {m} /\ gstl' = gstl \ {m}
  /\ snap' = [u \in Threads |-> snap[u] \ {m}]
  /\ UNCHANGED <<conns, lease, stale, loc, reapSet, bulk, alive, nowConnecting,
                 blocking, reaperLock, gop, newly, err, pinned, pinner, collected, bgp>>

\* Time passes: the maintenance of m has run for checkout_timeout, or for
\* what a group operation has left (the next one starts with twice
\* checkout_timeout again). Each is a clock read that some thread makes under
\* the monitor.
MStall(m) ==
  /\ UNCHANGED bcv
  /\ Stalls /\ pc[m] = "m_work" /\ m \notin stl
  /\ stl' = stl \cup {m}
  /\ UNCHANGED <<base, ext, ext2, gstl, snap, bgp>>
MStallG(m) ==
  /\ UNCHANGED bcv
  /\ Stalls /\ pc[m] = "m_work" /\ m \notin gstl
  /\ gstl' = gstl \cup {m}
  /\ UNCHANGED <<base, ext, ext2, stl, snap, bgp>>

\* --- pin_connection! and unpin_connection!, as transactional tests use them ---
\* The thread pins the connection it leases.
Pin(t) ==
  /\ UNCHANGED bcv
  /\ Pinning /\ pinned = None
  /\ pc[t] = "holding" /\ lease[t] = loc[t] /\ owner[loc[t]] = t
  /\ (GroupWhilePinned /\ ~PinStable) \/ reaperLock \in {None, Reaper}
  /\ pinned' = loc[t] /\ pinner' = t
  /\ UNCHANGED <<conns, owner, avail, lease, stale, pc, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err,
                 maintaining, visited, collected>>

\* checkout with a pinned connection: @pinned_connection.lock.synchronize {
\* synchronize { ... } }, the connection's lock first (PinLock), then the
\* pool's monitor. When the connection was unpinned while the thread waited
\* for its lock, it goes on to acquire_connection.
\* With Repin the lock it holds may be that of a pin that ended, and another
\* connection, or the same one with a new lock, may be pinned since. Then
\* `if @pinned_connection` still holds, and @pinned_connection.verify takes the
\* lock of the new pin (verify! and active? synchronize on it), unless verify
\* returns early. With RecheckPin (#58490) the thread releases both locks and
\* reads @pinned_connection again.
TakePinned(t) == /\ conns' = conns \cup {pinned}
                 /\ loc' = [loc EXCEPT ![t] = pinned]
                 /\ pc' = [pc EXCEPT ![t] = "store"]
                 /\ UNCHANGED mon
PinEnter(t) ==
  /\ UNCHANGED bcv
  /\ pc[t] = "pin_in"
  /\ rlock' = [rlock EXCEPT ![t] = "cur"]
  /\ CASE pinned = None ->
            /\ pc' = [pc EXCEPT ![t] = "poll1"]
            /\ UNCHANGED <<conns, loc, mon>>
       [] rlock[t] = "cur" -> TakePinned(t)
       [] RecheckPin ->
            /\ pc' = [pc EXCEPT ![t] = "pin_co"]
            /\ UNCHANGED <<conns, loc, mon>>
       [] OTHER ->
            \/ TakePinned(t)
            \* it waits for the new pin's lock with the monitor
            \/ /\ plock # None
               /\ mon' = t
               /\ pc' = [pc EXCEPT ![t] = "pin_wait"]
               /\ UNCHANGED <<conns, loc>>
  /\ UNCHANGED <<owner, avail, lease, stale, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err>>

Borrowing(u) == \/ pc[u] \in {"pin_rl", "pin_co", "pin_in", "tx", "g_enter"}
                \/ lease[u] = pinned
                \/ pc[u] \in {"store", "holding", "checkin"} /\ loc[u] = pinned
\* in checkout, and not inside the lock of this pin yet
\* Without a lock (~LockThreads) nothing keeps a thread that is past
\* `lock.synchronize` and waits for the monitor from an unpin.
Reading(u) == Repin /\ (pc[u] \in {"pin_rl", "pin_co"} \/ (pc[u] = "pin_in" /\ (rlock[u] # "cur" \/ ~LockThreads)))

\* unpin_connection!, outside the monitor: @pinned_connection = nil, steal!
UnpinFrom == {"idle", "holding"}
Unpin(t) ==
  /\ pinned # None /\ t = pinner /\ pc[t] \in UnpinFrom
  /\ Quiesce => \A u \in Clients \ {t} : ~Borrowing(u) \/ Reading(u)
  /\ PinStable => reaperLock \in {None, Reaper}
  /\ UNCHANGED reaperLock
  /\ IF LockThreads
       THEN /\ owner' = [owner EXCEPT ![pinned] = t]
            /\ lease' = [u \in Threads |-> IF u # t /\ lease[u] = pinned /\ owner[pinned] = u
                                             THEN None ELSE lease[u]]
       ELSE UNCHANGED <<owner, lease>>
  /\ tmp' = [tmp EXCEPT ![t] = pinned]
  /\ pinned' = None
  /\ pc' = [pc EXCEPT ![t] = IF LockThreads THEN "unpin" ELSE "unpin_s"]
  /\ UNCHANGED <<conns, avail, stale, loc, reapSet, bulk, alive, nowConnecting,
                 blocking, gop, newly, err,
                 maintaining, visited, pinner, collected>>

\* With a pin that has no lock, steal! is a step of its own. While the pin
\* has a lock, a group operation that comes between `@pinned_connection = nil`
\* and steal! waits for that lock in its checkin (UnpinRace). A NullLock
\* stops nobody: the block may have checked the connection in by now, and
\* another thread may have checked it out. steal! raises when nobody has the
\* connection, and otherwise takes it from whoever has.
UnpinSteal(t) ==
  /\ UNCHANGED bcv
  /\ pc[t] = "unpin_s"
  /\ IF owner[tmp[t]] # None
       THEN /\ owner' = [owner EXCEPT ![tmp[t]] = t]
            /\ lease' = [u \in Threads |-> IF u # t /\ lease[u] = tmp[t] /\ owner[tmp[t]] = u
                                             THEN None ELSE lease[u]]
            /\ pc' = [pc EXCEPT ![t] = "unpin"]
            /\ UNCHANGED <<err, loc, tmp, reaperLock>>
       ELSE /\ err' = "Cannot steal connection"
            /\ pc' = [pc EXCEPT ![t] = "idle"]
            /\ lease' = [lease EXCEPT ![t] = IF @ = tmp[t] THEN None ELSE @]
            /\ loc' = [loc EXCEPT ![t] = None]
            /\ tmp' = [tmp EXCEPT ![t] = None]
            /\ reaperLock' = IF reaperLock = t THEN None ELSE reaperLock
            /\ UNCHANGED owner
  /\ UNCHANGED <<conns, avail, stale, reapSet, bulk, alive, nowConnecting, blocking,
                 gop, newly, ext, ext2>>

\* ... then its checkin(connection). conn.expire raises when a group
\* operation took the connection since the steal!.
Unpinned(t) ==
  /\ UNCHANGED <<bias, gdead>>
  /\ pc[t] = "unpin"
  /\ rlock' = [u \in Threads |-> IF rlock[u] = "held" THEN "free" ELSE rlock[u]]
  /\ IF owner[tmp[t]] = t
       THEN /\ owner' = [owner EXCEPT ![tmp[t]] = None]
            /\ avail' = avail \cup {tmp[t]}
            /\ Signals([pc EXCEPT ![t] = "idle"], 1)
            /\ UNCHANGED err
       ELSE /\ err' = "Cannot expire connection"
            /\ pc' = [pc EXCEPT ![t] = "idle"]
            /\ UNCHANGED <<owner, avail>> /\ NoSig
  /\ lease' = [lease EXCEPT ![t] = IF @ = tmp[t] THEN None ELSE @]
  /\ loc' = [loc EXCEPT ![t] = None]
  /\ tmp' = [tmp EXCEPT ![t] = None]
  /\ Signals([pc EXCEPT ![t] = "idle"], 1)
  /\ reaperLock' = IF reaperLock = t THEN None ELSE reaperLock
  /\ UNCHANGED <<conns, stale, reapSet, bulk, alive, nowConnecting,
                 blocking, gop, newly>>

\* --- disconnect and clear_reloadable_connections, and their forced variants ---
\* @reaper_lock.synchronize { with_new_connections_blocked { ... } }
GStart(t, op) ==
  /\ UNCHANGED bcv
  /\ pc[t] \in {"idle", "holding", "g_enter"} /\ reaperLock = None
  /\ op \in {"disconnect!", "clear!"} => Forced
  /\ pinned # None => GroupWhilePinned /\ (GroupByPinner => t = pinner)
  /\ reaperLock' = t /\ gop' = op /\ newly' = {}
  /\ blocking' = blocking + 1
  /\ pc' = [pc EXCEPT ![t] = "g_reap"]
  /\ UNCHANGED <<conns, owner, avail, lease, stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, err>>

\* reap called with the monitor held runs in one critical section, and its
\* `remove` cannot make new connections while they are blocked
ReapInline(t, next) ==
  \E K \in SUBSET DeadOwned :
    /\ conns' = conns \ (DeadOwned \ K)
    \* the checkin of the pinned connection does nothing: the reaping thread keeps it
    /\ owner' = [c \in Conns |-> IF c \in DeadOwned
                                   THEN (IF c = pinned /\ c \in K THEN t ELSE None)
                                   ELSE owner[c]]
    /\ avail' = avail \cup (K \ {pinned})
    /\ lease' = Unlease(DeadOwned)
    /\ Signals([pc EXCEPT ![t] = next], Cardinality(K \ {pinned}))

\* attempt_to_checkout_all_existing_connections: reap, then collected_conns
\* starts with the connections the thread owns
GReap(t) ==
  /\ UNCHANGED <<bias, gdead>>
  /\ pc[t] = "g_reap"
  /\ ReapInline(t, "g_bias")
  /\ collected' = Counted(Cardinality({c \in conns' : owner'[c] = t \/ (CountPinnedOnce /\ c = pinned)}))
  /\ UNCHANGED <<stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err,
                 maintaining, visited, pinned, pinner>>

\* @available.with_a_bias_for around the loop: a critical section that makes
\* @cond a new BiasedConditionVariable, and in its ensure one that puts the
\* old condition back and calls broadcast_on_biased, where nobody waits. The
\* loop is left by its return, or by ExclusiveConnectionTimeoutError, after
\* which a forced group operation goes on with what it has.
GBias(t) ==
  /\ pc[t] = "g_bias"
  /\ bias' = TRUE /\ nreal' = 0 /\ sigs' = 0 /\ gdead' = FALSE
  /\ pc' = [pc EXCEPT ![t] = "g_loop"]
  /\ UNCHANGED <<conns, owner, avail, lease, stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err, ext, ext2, ext3>>
GUnbias(t) ==
  /\ pc[t] \in {"g_unb_ok", "g_unb_fail"}
  /\ bias' = FALSE /\ nreal' = 0 /\ sigs' = 0 /\ gdead' = FALSE
  /\ pc' = [pc EXCEPT ![t] = IF pc[t] = "g_unb_ok" \/ ForcedOp THEN "g_work" ELSE "g_fail"]
  /\ UNCHANGED <<conns, owner, avail, lease, stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err, ext, ext2, ext3>>

\* The rest of acquire_connection for a group operation, which has the
\* monitor throughout: reap, poll, and wait when that gave nothing. n is
\* @num_waiting without this thread. With SkipStalled the second
\* try_to_queue_for_background_connection may wait first ("g_final"). nr and
\* sg are @num_waiting_on_real_cond and @signals when it starts.
GReapPoll(t, n, nr, sg) ==
  \E K \in SUBSET DeadOwned :
    LET av == avail \cup K
        freed == [c \in Conns |-> IF c \in DeadOwned THEN None ELSE owner[c]]
    IN /\ conns' = conns \ (DeadOwned \ K)
       /\ lease' = Unlease(DeadOwned)
       /\ IF Cardinality(av) > n
            THEN \E c \in av :
                   /\ avail' = av \ {c}
                   /\ owner' = [freed EXCEPT ![c] = t]
                   /\ newly' = newly \cup {c}
                   /\ collected' = Counted(collected + 1)
                   /\ pc' \in SignalSet([pc EXCEPT ![t] = "g_loop"], Cardinality(K), nr)
                   /\ nreal' = AfterN(Cardinality(K), nr)
                   /\ snap' = [snap EXCEPT ![t] = {}] /\ bgp' = [bgp EXCEPT ![t] = ""]
            ELSE /\ avail' = av
                 /\ owner' = freed
                 /\ pc' \in {[q EXCEPT ![t] = GWaitPc] : q \in SignalSet([pc EXCEPT ![t] = "g_loop"], Cardinality(K), nr)}
                 /\ nreal' = Enter(t, AfterN(Cardinality(K), nr))
                 /\ IF SkipStalled /\ MaintOn /\ Upcoming(t) > n
                      THEN BgSet(t, "g_final")
                      ELSE snap' = [snap EXCEPT ![t] = {}] /\ bgp' = [bgp EXCEPT ![t] = ""]
                 /\ UNCHANGED <<newly, collected>>
       /\ sigs' = AfterS(Cardinality(K), nr, sg)

\* SkipStalled: the wait of a group operation behind maintenance ran out and
\* nothing is in the queue. rescue ConnectionTimeoutError, and the rest of
\* acquire_connection in the same critical section.
GAcq(t) ==
  /\ UNCHANGED <<bias, gdead>>
  /\ pc[t] = "expired" /\ bgp[t] = "g_acq" /\ avail = {}
  /\ GReapPoll(t, NumWaiting - 1, ExitN(t), ExitS(t))
  /\ UNCHANGED <<stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, err,
                 maintaining, visited, pinned, pinner, stl, gstl>>

\* one round of its loop: done when it collected as many connections as the
\* pool has, or checkout_for_exclusive_access. With a pinned connection every
\* checkout returns that one, and each counts.
Ready(t) == /\ GroupHoldsMonitor /\ nowConnecting = 0
            /\ \A c \in conns : owner[c] = t \/ c = pinned
GLoop(t) ==
  /\ UNCHANGED <<bias, gdead>>
  /\ pc[t] = "g_loop" /\ ~Ready(t)
  /\ IF ~GroupHoldsMonitor /\ collected = Cardinality(conns) /\ nowConnecting = 0
       THEN /\ pc' = [pc EXCEPT ![t] = "g_unb_ok"]                 \* return, through the ensure
            /\ BgNone /\ NoSig
            /\ UNCHANGED <<conns, owner, avail, lease, newly, collected>>
       ELSE IF pinned # None /\ ~CountPinnedOnce
         THEN /\ conns' = conns \cup {pinned}
              /\ collected' = Min(collected + 1, Max + 1)   \* past Max it never ends
              /\ BgNone /\ NoSig
              /\ UNCHANGED <<owner, avail, lease, newly, pc>>
       ELSE IF CanPoll
         THEN \E c \in avail :
                /\ avail' = avail \ {c}
                /\ owner' = [owner EXCEPT ![c] = t]
                /\ newly' = newly \cup {c}
                /\ collected' = Counted(collected + 1)
                /\ BgNone /\ NoSig
                /\ UNCHANGED <<conns, lease, pc>>
       \* try_to_queue_for_background_connection waits, before any reap. With
       \* SkipStalled a wait that runs out goes on in GAcq.
       ELSE IF MaintOn /\ Upcoming(t) > NumWaiting
         THEN /\ pc' = [pc EXCEPT ![t] = GWaitPc]
              /\ BgSet(t, "g_acq")
              /\ nreal' = Enter(t, nreal) /\ UNCHANGED sigs
              /\ UNCHANGED <<conns, owner, avail, lease, newly, collected>>
         \* acquire_connection goes on under the monitor: reap, poll again,
         \* and wait when that gave nothing
         ELSE GReapPoll(t, NumWaiting, nreal, sigs)
  /\ UNCHANGED <<stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, err,
                 maintaining, visited, pinned, pinner, stl, gstl>>

\* the block: every connection in use is stolen and checked in, then dropped.
\* Checking in the pinned connection does nothing: the thread keeps it. Since
\* #60262 its disconnect! is left for after the monitor (GPinnedDisc).
PinnedLeft == LockOutside /\ pinned # None /\ (gop \in {"disconnect", "disconnect!"} \/ PinnedReloads)
GWork(t) ==
  /\ pc[t] = "g_work" \/ (pc[t] = "g_loop" /\ Ready(t))
  \* from the loop, with GroupHoldsMonitor: through the ensure of with_a_bias_for
  /\ bias' = FALSE /\ nreal' = 0 /\ sigs' = 0 /\ gdead' = FALSE
  /\ pdisc' = [pdisc EXCEPT ![t] = PinnedLeft]
  /\ owner' = [c \in Conns |-> IF c \in conns /\ c = pinned THEN t
                                 ELSE IF c \in conns THEN None ELSE owner[c]]
  /\ avail' = {}
  /\ pc' \in SignalSet([pc EXCEPT ![t] = IF PinnedLeft /\ ~UnlockFirst THEN "g_pdisc" ELSE "g_ensure"],
                        Cardinality({c \in conns : owner[c] # None} \ {pinned}), 0)
  /\ IF gop \in {"disconnect", "disconnect!"}
       THEN /\ conns' = IF pinned # None THEN {pinned} ELSE {}
            /\ lease' = [u \in Threads |-> None]                 \* @leases.clear
            /\ stale' = [u \in Threads |->
                           u \in Clients /\ u # t /\ pc[u] \notin {"idle", "holding", "using", "dead", "tx", "g_enter"}]
       ELSE /\ \E R \in SUBSET (conns \ {pinned}) :                \* requires_reloading?
                 conns' = conns \ (R \cup (IF PinnedReloads /\ ~KeepPinned THEN {pinned} ELSE {}))
            \* steal! clears the lease of another owner, checkin the caller's
            \* own, unless that is the pinned connection
            /\ lease' = [u \in Threads |->
                           IF /\ lease[u] \in conns
                              /\ \/ u # t /\ owner[lease[u]] = u
                                 \/ u = t /\ lease[u] # pinned
                             THEN None ELSE lease[u]]
            /\ UNCHANGED stale
  /\ UNCHANGED <<loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err>>

\* ExclusiveConnectionTimeoutError: check in what this call checked out
GFail(t) ==
  /\ UNCHANGED <<bias, gdead>>
  /\ pc[t] = "g_fail"
  /\ IF newly = {}
       THEN /\ pc' = [pc EXCEPT ![t] = "g_ensure"]
            /\ UNCHANGED <<owner, avail, newly>> /\ NoSig
       ELSE \E c \in newly :
              /\ owner' = [owner EXCEPT ![c] = None]
              /\ avail' = avail \cup {c}
              /\ newly' = newly \ {c}
              /\ Signals(pc, 1)
  /\ UNCHANGED <<conns, lease, stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, err>>

\* the ensure of with_new_connections_blocked
GEnsure(t) ==
  /\ UNCHANGED <<bias, gdead>>
  /\ pc[t] = "g_ensure"
  /\ blocking' = blocking - 1
  /\ LET idle == {c \in conns : owner[c] = None}
         need == IF NumWaiting > Cardinality(idle) THEN NumWaiting - Cardinality(idle) ELSE 0
     IN /\ avail' = idle
        /\ bulk' = [bulk EXCEPT ![t] = need]
        /\ Signals(MkNext(t, pc, need), Cardinality(idle))
  /\ UNCHANGED <<conns, owner, lease, stale, loc, tmp, reapSet, alive,
                 nowConnecting, reaperLock, gop, newly, err>>

\* where a thread is once its group operation is over
Rest(t) == IF plock = t THEN "tx" ELSE IF lease[t] = None THEN "idle" ELSE "holding"
GUnlock(t) ==
  /\ UNCHANGED bcv
  /\ pc[t] = "g_unlock"
  /\ reaperLock' = None /\ gop' = "none" /\ newly' = {}
  /\ pc' = [pc EXCEPT ![t] = IF UnlockFirst /\ pdisc[t] THEN "g_pdisc" ELSE Rest(t)]
  /\ loc' = [loc EXCEPT ![t] = lease[t]]
  /\ collected' = 0
  /\ UNCHANGED <<conns, owner, avail, lease, stale, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, err, maintaining, visited, pinned, pinner>>

\* --- the pinned connection's lock, nested pins, discard! ---
\* Every other action needs the monitor, and a pool that is not discarded.
Free == mon = None /\ ~discarded

\* `lock.synchronize` on the pinned connection's lock. A NullLock yields at
\* once and keeps nobody out: plock stays None, and rlock "cur".
Take(t) == IF LockThreads THEN plock = None /\ plock' = t ELSE UNCHANGED plock

\* The lock of a pin that ended is held by its unpin until its checkin, and
\* nobody else needs it after: its connection has another lock by then. Two
\* threads that read it are not kept apart.
PinLock(t) ==
  /\ UNCHANGED bcv
  /\ Free /\ pc[t] = "pin_co" /\ rlock[t] # "held"
  /\ IF rlock[t] = "cur" THEN Take(t) ELSE UNCHANGED plock
  /\ pc' = [pc EXCEPT ![t] = "pin_in"]
  /\ UNCHANGED <<conns, owner, avail, lease, stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err, ext,
                 mon, depth, rlock, discarded, pdisc, bgw>>

Unlock(t) == plock' = IF plock = t THEN None ELSE plock

\* pin_connection! on a pool that is pinned: the connection goes back into
\* @connections when it is not there, the depth goes up, and before
\* 9dbbff98885 the connection got a new lock, whoever was inside the old one
NestedPin(t) ==
  /\ UNCHANGED bcv
  /\ Free /\ Pinning /\ pinned # None /\ t = pinner /\ depth = 1
  /\ pc[t] \in {"idle", "holding"}
  /\ conns' = conns \cup {pinned}
  /\ depth' = 2
  /\ plock' = IF KeepLock THEN plock ELSE None
  /\ UNCHANGED <<owner, avail, lease, stale, pc, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err,
                 ext, mon, rlock, discarded, pdisc, bgw>>

\* Since #60612 unpin_connection! takes the connection's lock, and the monitor
\* inside it, as checkout does.
UnpinLock(t) ==
  /\ UNCHANGED bcv
  /\ Free /\ UnpinAtomic /\ Take(t)
  /\ pinned # None /\ t = pinner /\ pc[t] \in {"idle", "holding"}
  /\ Quiesce => \A u \in Clients \ {t} : ~Borrowing(u) \/ Reading(u)
  /\ pc' = [pc EXCEPT ![t] = "unpin_r"]
  /\ UNCHANGED <<conns, owner, avail, lease, stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err, ext,
                 mon, depth, rlock, discarded, pdisc, bgw>>

\* unpin_connection! runs inside the connection's lock
\* With UnpinAtomic, the rest of unpin_connection! is one critical section of
\* the monitor: the depth, @pinned_connection = nil, steal!, lock_thread = nil
\* and the checkin.
UnpinNow(t) ==
  /\ UNCHANGED <<bias, gdead>>
  /\ Free /\ UnpinAtomic /\ pc[t] = "unpin_r" /\ pinned # None /\ t = pinner
  \* a NullLock kept nobody out since UnpinLock looked
  /\ Quiesce /\ ~LockThreads => \A u \in Clients \ {t} : ~Borrowing(u) \/ Reading(u)
  /\ PinStable => reaperLock \in {None, Reaper}
  /\ plock' = None
  /\ UNCHANGED <<mon, discarded, pdisc, bgw>>
  /\ UNCHANGED <<conns, stale, tmp, reapSet, bulk, alive, nowConnecting, blocking,
                 reaperLock, gop, newly, err, maintaining, visited, pinner, collected>>
  /\ IF depth = 2
       THEN /\ depth' = 1
            /\ pc' = [pc EXCEPT ![t] = IF loc[t] = None THEN "idle" ELSE "holding"]
            /\ UNCHANGED <<owner, avail, lease, loc, pinned, rlock>> /\ NoSig
       ELSE /\ depth' = 0 /\ pinned' = None
            /\ owner' = [owner EXCEPT ![pinned] = None]
            /\ avail' = avail \cup {pinned}
            /\ lease' = [u \in Threads |-> IF lease[u] = pinned /\ (u = t \/ owner[pinned] = u)
                                             THEN None ELSE lease[u]]
            /\ loc' = [loc EXCEPT ![t] = None]
            /\ rlock' = [u \in Threads |->
                           IF rlock[u] = "held" \/ (Repin /\ LockThreads /\ pc[u] = "pin_co" /\ rlock[u] = "cur")
                             THEN "free" ELSE rlock[u]]
            /\ Signals([pc EXCEPT ![t] = "idle"], 1)

\* With GroupHoldsMonitor the block is one step, and without UnpinAtomic the
\* unpin still writes @pinned_connection outside the monitor: it may do so
\* while the block runs. The block read the connection as pinned, and its
\* checkin of that connection now takes the connection's lock, which the
\* unpin is inside, with the monitor.
GMidBlock(t) ==
  /\ UNCHANGED bcv
  /\ Free /\ GroupHoldsMonitor /\ ~UnpinAtomic /\ LockThreads
  /\ IsGroup(t) /\ pc[t] = "g_loop" /\ Ready(t)
  /\ pinned \in conns /\ plock = None /\ depth = 1
  /\ \E u \in Clients \ {t} : Unpin(u) /\ plock' = u
  /\ depth' = 0 /\ mon' = t
  /\ UNCHANGED <<rlock, discarded, pdisc, bgw>>

UnpinA(t) ==
  /\ UNCHANGED bcv
  /\ Free /\ ~UnpinAtomic /\ UNCHANGED <<mon, discarded, pdisc, bgw>>
  /\ plock = None \/ ~LockThreads
  /\ IF depth = 2
       THEN /\ t = pinner /\ pc[t] \in UnpinFrom
            /\ depth' = 1
            /\ UNCHANGED <<conns, owner, avail, lease, stale, pc, loc, tmp, reapSet, bulk, alive,
                           nowConnecting, blocking, reaperLock, gop, newly, err, ext, rlock, plock>>
       ELSE /\ Unpin(t) /\ depth' = 0 /\ plock' = IF LockThreads THEN t ELSE plock
            \* a thread that read the lock of this pin and waits for it
            /\ rlock' = IF Repin /\ LockThreads THEN [u \in Threads |-> IF pc[u] = "pin_co" /\ rlock[u] = "cur"
                                                       THEN "held" ELSE rlock[u]]
                     ELSE rlock

\* Before #60257 and #60262 a group operation took the pinned connection's
\* lock while it had the monitor: in checkout_for_exclusive_access, in
\* conn.disconnect!, which disconnect calls on every connection and
\* clear_reloadable_connections on those that require reloading. Every other
\* thread takes the lock first and the monitor second. (So did the reset! of
\* a pinned connection whose owner ended, in reap; that wait is not modelled.)
NeedsLock(t) ==
  /\ pinned # None
  /\ \/ pc[t] = "pin_wait"
     \/ pc[t] = "g_loop" /\ ~CountPinnedOnce /\ ~(collected = Cardinality(conns) /\ nowConnecting = 0)
     \/ /\ pc[t] = "g_work" /\ pinned \in conns /\ ~LockOutside
        /\ gop \in {"disconnect", "disconnect!"} \/ PinnedReloads
Blocked(t) == NeedsLock(t) /\ plock \notin {None, t}
\* The block checks in every connection in use but the pinned one, and checkin
\* takes the connection's lock, with the monitor held. A connection whose
\* unpin is under way is not the pinned one any more, and has the lock of its
\* pin, which the unpin is inside, until `lock_thread = nil`, an unlocked
\* write before the unpin's own checkin. That write is not a step here: the
\* group operation may find either lock, so it may wait (GBlock) or go on
\* (GWork).
UnpinRace(t) == /\ pc[t] = "g_work"
                /\ \E u \in Clients \ {t} : pc[u] = "unpin" /\ plock = u /\ tmp[u] \in conns
GBlock(t) ==
  /\ UNCHANGED bcv
  /\ Free /\ IsGroup(t) /\ (Blocked(t) \/ UnpinRace(t))
  /\ mon' = t
  /\ UNCHANGED <<base, ext, plock, depth, rlock, discarded, pdisc, bgw>>
GResume(t) ==
  /\ UNCHANGED bcv
  /\ mon = t /\ ~Blocked(t) /\ ~UnpinRace(t) /\ pc[t] # "g_loop"
  /\ mon' = None
  /\ UNCHANGED <<base, ext, plock, depth, rlock, discarded, pdisc, bgw>>

\* The pinned connection's disconnect!, outside the monitor and inside its
\* lock: pinned_connection.lock.synchronize { pinned_connection.disconnect! }.
\* The thread still has the reaper lock, unless UnlockFirst. Without it the
\* connection may have been unpinned since the block: it is in the pool with
\* no lock, for any thread to check out, and disconnect! closes it all the
\* same. Which connection was pinned is not kept: a pin of another connection
\* since is not told apart.
\* With RecheckPinnedDisc the check and the disconnect! are one step while
\* something keeps an unpin out in between: the connection's lock, which
\* unpin_connection! is inside, or with UnpinAtomic the monitor. A NullLock
\* keeps nothing out, so without UnpinAtomic the check (g_pdisc) and the
\* disconnect! (g_pdisc2) are two steps then.
Stray == "disconnect! of a connection that is not pinned any more"
CheckApart == RecheckPinnedDisc /\ ~LockThreads /\ ~UnpinAtomic
GPinnedDisc(t) ==
  /\ UNCHANGED bcv
  /\ Free /\ pc[t] \in {"g_pdisc", "g_pdisc2"} /\ plock \in {None, t}
  /\ IF pc[t] = "g_pdisc" /\ CheckApart /\ pinned # None
       THEN /\ pc' = [pc EXCEPT ![t] = "g_pdisc2"]
            /\ UNCHANGED <<err, pdisc>>
       ELSE /\ err' = IF pinned = None /\ (~RecheckPinnedDisc \/ pc[t] = "g_pdisc2") THEN Stray ELSE err
            /\ pdisc' = [pdisc EXCEPT ![t] = FALSE]
            /\ pc' = [pc EXCEPT ![t] = IF IsGroup(t) THEN "g_ensure" ELSE Rest(t)]
  /\ UNCHANGED <<conns, owner, avail, lease, stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, ext,
                 plock, mon, depth, rlock, discarded, bgw>>

\* A thread that has the pinned connection holds its lock for a while, as
\* TransactionManager#within_new_transaction does around its block, and may
\* call a group operation from there (GCall, then GStart once the reaper
\* lock is free).
TxBegin(t) ==
  /\ UNCHANGED bcv
  /\ Free /\ TxLocks /\ LockThreads /\ pinned # None /\ plock = None
  /\ pc[t] = "holding" /\ loc[t] = pinned
  /\ plock' = t
  /\ pc' = [pc EXCEPT ![t] = "tx"]
  /\ UNCHANGED <<conns, owner, avail, lease, stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err, ext,
                 mon, depth, rlock, discarded, pdisc, bgw>>
TxEnd(t) ==
  /\ UNCHANGED bcv
  /\ Free /\ pc[t] = "tx"
  /\ plock' = None
  /\ pc' = [pc EXCEPT ![t] = IF loc[t] = None THEN "idle" ELSE "holding"]
  /\ UNCHANGED <<conns, owner, avail, lease, stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err, ext,
                 mon, depth, rlock, discarded, pdisc, bgw>>
GCall(t) ==
  /\ UNCHANGED bcv
  /\ Free /\ pc[t] = "tx"
  /\ GroupByPinner => t = pinner
  /\ pc' = [pc EXCEPT ![t] = "g_enter"]
  /\ UNCHANGED <<conns, owner, avail, lease, stale, loc, tmp, reapSet, bulk, alive,
                 nowConnecting, blocking, reaperLock, gop, newly, err, ext, ext2>>

\* discard!: @connections = @available = @leases = nil
Discard(t) ==
  /\ UNCHANGED bcv
  /\ Free /\ Discards /\ pc[t] \in {"idle", "holding"} /\ reaperLock = None
  /\ conns' = {} /\ avail' = {}
  /\ lease' = [u \in Threads |-> None]
  /\ discarded' = TRUE
  /\ UNCHANGED <<owner, stale, pc, loc, tmp, reapSet, bulk, alive, nowConnecting,
                 blocking, reaperLock, gop, newly, err, ext, plock, mon, depth, rlock, pdisc, bgw>>

\* The second critical section of try_to_checkout_new_connection on a
\* discarded pool: conn.discard!, and the connection is not adopted. The
\* method still returns it. Nothing else is modelled on a discarded pool.
ConnectDiscarded(t) ==
  /\ UNCHANGED bcv
  /\ discarded /\ pc[t] = "connect"
  /\ nowConnecting' = nowConnecting - 1
  /\ \E c \in Conns : loc' = [loc EXCEPT ![t] = c]
  /\ pc' = [pc EXCEPT ![t] = "store"]
  /\ UNCHANGED <<conns, owner, avail, lease, stale, tmp, reapSet, bulk, alive,
                 blocking, reaperLock, gop, newly, err, ext, ext2>>

\* the actions that leave maintaining, visited, pinned, pinner and collected alone
Plain ==
  \/ \E t \in Clients :
       \/ StartLease(t) \/ Poll(t) \/ TryNew(t) \/ Connect(t) \/ Store(t)
       \/ Release(t) \/ Checkin(t) \/ Die(t) \/ Expire(t) \/ SpuriousWake(t)
       \/ \E op \in {"disconnect", "clear", "disconnect!", "clear!"} : GStart(t, op)
       \/ GFail(t) \/ GEnsure(t)
  \/ \E t \in Threads : Reap(t) \/ Reaping(t) \/ MkReserve(t) \/ MkConnect(t) \/ MkCheckin(t)
  \/ \E w \in Workers : WStart(w)
  \/ RStart \/ Flush \/ Prepopulate \/ RUnlock
\* the two steps that change who waits for a connection under maintenance
NoLocks == UNCHANGED <<plock, mon, depth, rlock, discarded, pdisc>>
BgStep(t) == /\ Free /\ Bg(t) /\ UNCHANGED ext /\ NoLocks
             /\ bgw' = IF pc'[t] = "waiting" THEN bgw \cup {t} ELSE bgw
             /\ IF pc'[t] = "waiting" THEN BgSet(t, IF pc[t] = "bg1" THEN "new1" ELSE "new2") ELSE BgNone
             /\ UNCHANGED <<stl, gstl>>
WakeStep(t) == Free /\ Wake(t) /\ NoLocks
\* What every other step does to `seen`: a checkout reads @pinned_connection
\* when it starts, and the block of a group operation when it leaves the
\* pinned connection for disconnect_pinned_connection.
SeenNext ==
  seen' = [t \in Threads |->
             IF ~OwnerCheck THEN None
             ELSE IF pc'[t] = "pin_rl" THEN (IF pc[t] = "pin_rl" THEN seen[t] ELSE pinned)
             ELSE IF pdisc'[t] THEN (IF pdisc[t] THEN seen[t] ELSE pinned)
             ELSE None]
\* the steps of the pool leave @inside alone
Own == UNCHANGED inside /\ SeenNext

PoolStep ==
  \/ Free /\ Plain /\ UNCHANGED ext /\ UNCHANGED ext2 /\ UNCHANGED ext3
  \/ \E t \in Clients : BgStep(t) \/ WakeStep(t)
  \/ /\ Free /\ UNCHANGED ext2
     /\ \/ \E t \in Clients : \/ (GUnlock(t) /\ gstl' = {} /\ UNCHANGED <<stl, snap, bgp>>)
                               \/ (GReap(t) /\ ~Blocked(t) /\ UNCHANGED ext3)
                               \/ (GLoop(t) /\ ~Blocked(t))
        \/ \E m \in Workers \cup {Reaper} : MPick(m) \/ MReturn(m)
  \/ \E t \in Clients : Free /\ UNCHANGED ext2 /\ GAcq(t)
  \/ \E t \in Clients : Free /\ (GBias(t) \/ GUnbias(t))
  \/ \E m \in Workers \cup {Reaper} : Free /\ (MStall(m) \/ MStallG(m))
  \/ /\ UNCHANGED ext3
     /\ \E t \in Clients :
          \* the model has one lock: no pin while the last unpin is inside its own
          \/ Free /\ plock = None /\ Pin(t) /\ depth' = 1 /\ UNCHANGED <<plock, mon, rlock, discarded, pdisc, bgw>>
          \/ NestedPin(t) \/ UnpinLock(t) \/ UnpinA(t) \/ UnpinNow(t) \/ PinLock(t)
          \/ Free /\ PinEnter(t) /\ Unlock(t) /\ UNCHANGED <<ext, depth, discarded, pdisc, bgw>>
          \/ Free /\ Unpinned(t) /\ Unlock(t) /\ UNCHANGED <<ext, mon, depth, discarded, pdisc, bgw>>
          \/ Free /\ GWork(t) /\ ~Blocked(t) /\ UNCHANGED <<ext, plock, mon, depth, rlock, discarded, bgw>>
          \/ GPinnedDisc(t) \/ TxBegin(t) \/ TxEnd(t) \/ GCall(t)
          \/ Free /\ UnpinSteal(t)
          \/ GBlock(t) \/ GResume(t) \/ GMidBlock(t) \/ Discard(t) \/ ConnectDiscarded(t)

\* --- rails/rails#60621: the check for concurrent use ---
\* A thread that holds a connection runs a query on it: @lock.synchronize, on
\* the check when the connection is not pinned. The owner is marked as inside
\* until the query is over. Other threads' steps come in between.
others == <<conns, owner, avail, lease, stale, loc, tmp, reapSet, bulk, alive,
            nowConnecting, blocking, reaperLock, gop, newly, err, ext, ext2, ext3, bcv>>
UseBegin(t) ==
  /\ OwnerCheck /\ Free /\ pc[t] = "holding"
  /\ loc[t] # None /\ loc[t] # pinned /\ owner[loc[t]] = t
  /\ inside' = [inside EXCEPT ![loc[t]] = t]
  /\ pc' = [pc EXCEPT ![t] = "using"]
  /\ UNCHANGED <<others, seen>>
UseEnd(t) ==
  /\ pc[t] = "using"
  /\ inside' = [c \in Conns |-> IF inside[c] = t THEN None ELSE inside[c]]
  /\ pc' = [pc EXCEPT ![t] = "holding"]
  /\ UNCHANGED <<others, seen>>

\* checkout, between `connection = @pinned_connection` and `lock.synchronize`:
\* `lock = connection.lock`, an unlocked read. While the connection is still
\* the pinned one the lock is that of its pin, and the thread goes on to take
\* it (PinLock). Once it was unpinned the lock is its check: the thread
\* synchronizes on it, finds under the monitor that the pin is gone, and reads
\* @pinned_connection again. With CheckoutSkipsCheck it reads again at once.
PinReadLock(t) ==
  /\ pc[t] = "pin_rl"
  /\ IF pinned = seen[t]
       THEN /\ pc' = [pc EXCEPT ![t] = "pin_co"]
            /\ seen' = [seen EXCEPT ![t] = None]
       ELSE /\ pc' = [pc EXCEPT ![t] = IF pinned # None THEN "pin_rl" ELSE "poll1"]
            /\ seen' = [seen EXCEPT ![t] = pinned]
  /\ UNCHANGED <<others, inside>>

Next ==
  \/ PoolStep /\ Own
  \/ \E t \in Clients : UseBegin(t) \/ UseEnd(t) \/ PinReadLock(t)
Spec == Init /\ [][Next]_vars

\* A thread that can take a step of its checkout takes it, and the clock runs:
\* a thread that keeps going back to wait reaches its timeout.
Checkout(t) ==
  \/ WakeStep(t) \/ BgStep(t)
  \/ /\ Free /\ UNCHANGED ext /\ UNCHANGED ext2 /\ UNCHANGED ext3
     /\ \/ Poll(t) \/ TryNew(t) \/ Connect(t) \/ Store(t)
        \/ Reap(t) \/ Reaping(t) \/ MkReserve(t) \/ MkConnect(t) \/ MkCheckin(t)
  \/ (PinLock(t) /\ UNCHANGED ext3)
  \* a thread that has the monitor goes on
  \/ (Free /\ UNCHANGED ext2 /\ GAcq(t))
  \/ (Free /\ PinEnter(t) /\ Unlock(t) /\ UNCHANGED <<ext, depth, discarded, pdisc, bgw>> /\ UNCHANGED ext3)
\* ... and a maintenance that does not return comes to count as stalled.
FairSpec == /\ Spec
            /\ \A t \in Clients :
                 /\ WF_vars(Checkout(t) /\ Own)
                 /\ SF_vars(Free /\ Expire(t) /\ UNCHANGED ext /\ UNCHANGED ext2 /\ UNCHANGED ext3 /\ Own)
            /\ \A m \in Workers \cup {Reaper} : WF_vars(Free /\ MStall(m) /\ Own) /\ WF_vars(Free /\ MStallG(m) /\ Own)

\* The reaper thread gets the reaper lock again and again, and goes on.
ReaperSteps ==
  /\ Free /\ UNCHANGED ext /\ UNCHANGED ext2 /\ UNCHANGED ext3
  /\ \/ Reap(Reaper) \/ Reaping(Reaper) \/ Flush \/ Prepopulate \/ RUnlock
     \/ MkReserve(Reaper) \/ MkConnect(Reaper) \/ MkCheckin(Reaper)
GroupSteps(t) ==
  \/ /\ Free /\ UNCHANGED ext2
     /\ \/ (GUnlock(t) /\ gstl' = {} /\ UNCHANGED <<stl, snap, bgp>>)
        \/ (GReap(t) /\ ~Blocked(t) /\ UNCHANGED ext3)
        \/ (GLoop(t) /\ ~Blocked(t))
        \/ (UNCHANGED ext /\ UNCHANGED ext3 /\ (GFail(t) \/ GEnsure(t)))
  \/ (Free /\ UNCHANGED ext2 /\ GAcq(t))
  \/ (Free /\ (GBias(t) \/ GUnbias(t)))
  \/ (Free /\ GWork(t) /\ ~Blocked(t) /\ UNCHANGED <<ext, plock, mon, depth, rlock, discarded, bgw>> /\ UNCHANGED ext3)
  \/ (GPinnedDisc(t) /\ UNCHANGED ext3)
ReaperSpec == FairSpec /\ SF_vars(Free /\ RStart /\ UNCHANGED ext /\ UNCHANGED ext2 /\ UNCHANGED ext3 /\ Own)
                       /\ WF_vars(ReaperSteps /\ Own)
                       /\ \A t \in Clients : WF_vars(GroupSteps(t) /\ Own)

\* --- invariants ---
Holding(t) == pc[t] \in {"holding", "using"}

\* No connection is leased to two threads, but the pinned one, which is shared.
ExclusiveLease == \A t, u \in Clients :
                    Holding(t) /\ Holding(u) /\ t # u => loc[t] # loc[u] \/ loc[t] = pinned

\* The reaper and the group operations never take a connection in use: a
\* thread that holds a connection owns it, and the connection is in the pool.
\* The pinned connection is shared, and before #60258
\* clear_reloadable_connections took it out of the pool until the next
\* checkout put it back.
HolderOwns == \A t \in Clients :
                Holding(t) /\ loc[t] # pinned => loc[t] \in conns /\ owner[loc[t]] = t

\* No lost connections: the pool knows what a thread holds, a thread that is
\* done owns nothing, and a connection nobody uses can be checked out.
LeaseRecorded == \A t \in Clients : Holding(t) => lease[t] = loc[t] \/ loc[t] = pinned
\* A connection between the `@pinned_connection = nil` of its unpin and the
\* steal! that follows is still owned by whoever owned it as the pinned one.
Unpinning(c) == \E u \in Clients : pc[u] = "unpin_s" /\ tmp[u] = c
NoLeak == \A t \in Threads : pc[t] = "idle" => \A c \in conns : owner[c] = t => c = pinned \/ Unpinning(c)
IdleIsAvailable == blocking = 0 => \A c \in conns : owner[c] = None => c \in avail
AvailIsIdle == avail \subseteq {c \in conns : owner[c] = None}
Capacity == Cardinality(conns) + nowConnecting <= Max

\* A checkout ends: the thread gets a connection or ConnectionTimeoutError.
\* A temporal property, checked under FairSpec.
CheckoutEnds == \A t \in Clients : pc[t] \in {"poll1", "pin_co"} ~> pc[t] \in {"holding", "idle"}

\* A thread never waits for its timeout while the pool could serve it: once
\* every other thread is at rest, nothing is available and the pool is full.
Quiescent == \A t \in Threads : pc[t] \in {"idle", "holding", "using", "waiting", "dead"}
NoStrandedWaiter ==
  Quiescent => \A t \in Threads : pc[t] = "waiting" =>
                 /\ avail = {}
                 /\ IsGroup(t) \/ blocking > 0 \/ Cardinality(conns) = Max

\* rails/rails#58990: nor while the only maintenance left is stalled. With
\* SkipStalled a thread that waits behind maintenance is not counted: that
\* wait runs out by itself, once the maintenance it counted is stalled or
\* some time after it returned, and the thread goes on to
\* try_to_checkout_new_connection. What is counted is every other wait, and
\* on main every wait.
StalledQuiescent == \A t \in Threads :
                      pc[t] \in {"idle", "holding", "using", "waiting", "dead"} \/ (pc[t] = "m_work" /\ t \in stl)
NoWaiterBehindStalled ==
  StalledQuiescent => \A t \in Threads : pc[t] = "waiting" /\ bgp[t] = "" =>
                        /\ avail = {}
                        /\ IsGroup(t) \/ blocking > 0 \/ Cardinality(conns) = Max

\* And no checkout raises ConnectionTimeoutError while the pool has room for
\* a connection it could establish. A property of steps.
NoTimeoutWithRoom ==
  [][\A t \in Clients : pc[t] = "expired" /\ pc'[t] = "idle" => ~CanConnect]_vars

NoPoolError == err \in {"", Stray}

\* rails/rails#60621: the check never raises. A state property, about each
\* thread whose next step calls `synchronize` on the lock of a connection: a
\* check raises there when the connection has one (it is not pinned), another
\* thread owns it, and that thread is inside and alive. The places:
\* - a query of a thread that holds the connection;
\* - checkin, of a client, of bulk_make_new_connections, of reap, of an unpin
\*   before #60612, and of a group operation that timed out;
\* - reset! in reap, and the work of maintenance;
\* - checkout and disconnect_pinned_connection, on the lock of a connection
\*   they read as pinned and that is not any more, unless they skip a check.
\* The block of a group operation steals each connection before it checks it
\* in and disconnects it, in one critical section, as flush and remove lease
\* theirs: the caller owns the connection there.
HasCheck(c) == c # pinned /\ ~discarded
Raises(t, c) == /\ OwnerCheck /\ HasCheck(c)
                /\ owner[c] \notin {None, t} /\ inside[c] = owner[c] /\ alive[owner[c]]
Syncs(t, c) ==
  \/ pc[t] \in {"holding", "checkin"} /\ loc[t] = c
  \/ pc[t] \in {"mk_checkin", "m_work", "unpin"} /\ tmp[t] = c
  \/ pc[t] = "reaping" /\ c \in reapSet[t]
  \/ pc[t] = "g_fail" /\ c \in newly /\ reaperLock = t
  \/ pc[t] = "pin_rl" /\ seen[t] = c /\ pinned # c /\ ~CheckoutSkipsCheck
  \/ pc[t] = "g_pdisc" /\ seen[t] = c /\ pinned # c /\ ~DisconnectSkipsCheck
CheckNeverRaises == \A t \in Threads : \A c \in Conns : Syncs(t, c) => ~Raises(t, c)
\* A group operation calls disconnect! on the connection it saw pinned only
\* while it is pinned.
PinnedDisconnectIsPinned == err # Stray

\* @maintaining counts the connections that are under maintenance.
MaintainingCounts == maintaining = Cardinality({m \in Threads : pc[m] = "m_work"})

\* The pinned connection is in use and never in the queue, and a group
\* operation's loop ends.
PinnedHeld == pinned # None => owner[pinned] # None /\ pinned \notin avail
\* A group operation that does not force its way has every connection when it
\* goes on, and it never counts more connections than the pool can have. Once
\* it has, its loop cannot end: the count only grows.
GroupWaits == \A t \in Clients :
                IsGroup(t) /\ pc[t] = "g_work" /\ ~ForcedOp
                  => \A c \in conns : owner[c] = t \/ c = pinned
CollectedBounded == collected <= Max

\* A signal goes to a waiting group operation before any other thread, so it
\* is not left to its timeout behind the threads it shares the queue with.
\* BiasableQueue is what makes it so. A property of steps, not of states.
GroupSignalledFirst ==
  [][\A u \in Threads :
       pc[u] = "waiting" /\ pc'[u] = "woken" /\ ~IsGroup(u)
         => ~\E t \in Clients : IsGroup(t) /\ pc[t] = "waiting"]_vars

\* No signal is lost: while a connection is in the queue and a thread waits
\* for one, some waiting thread has been woken, by a signal or by its timeout,
\* and takes it once it has the monitor. Or a group operation is on its way to
\* the ensure of with_new_connections_blocked, which adds every idle
\* connection again, with a signal for each.
GroupRuns == \E t \in Clients :
                  IsGroup(t) /\ pc[t] \in {"g_reap", "g_bias", "g_loop", "g_unb_ok", "g_unb_fail",
                                           "g_work", "g_fail", "g_pdisc", "g_ensure"}
NoLostSignal ==
  (avail # {} /\ \E t \in Threads : pc[t] = "waiting")
    => GroupRuns \/ \E u \in Threads : pc[u] \in {"woken", "expired"}
\* The same without leaving it to that ensure: no signal goes to a condition
\* nobody waits on. Exempt is only a group operation that has the monitor and
\* is about to look at the queue itself, or to empty it.
NoSignalToNobody ==
  (avail # {} /\ \E t \in Threads : pc[t] = "waiting")
    => \/ \E u \in Threads : pc[u] \in {"woken", "expired"}
       \/ \E t \in Clients : IsGroup(t) /\ pc[t] \in {"g_loop", "g_work", "g_fail", "g_pdisc", "g_ensure"}
\* With @signals the two counters account for the thread in
\* BiasedConditionVariable#wait: it is counted, or its signal is.
\* Without @signals the count is at most the one thread, and counts it while
\* it waits.
InRealWait == {t \in Threads : OnReal(t) /\ pc[t] \in {"waiting", "woken", "expired"}}
BiasCounted ==
  \* with_a_bias_for is inside with_new_connections_blocked, so no wake_all,
  \* which asks can_establish_new_connection? first, reaches the bias
  /\ bias => blocking > 0
  /\ bias /\ BiasFix = "signals" => nreal + sigs = Cardinality(InRealWait)
  /\ bias /\ BiasFix = "count" => /\ nreal <= Cardinality(InRealWait)
                                  /\ \A t \in InRealWait : pc[t] = "waiting" => nreal = 1

\* One thread at a time is inside the pinned connection's lock.
LockExcludes == LockThreads => Cardinality({t \in Clients : pc[t] \in {"pin_in", "unpin_r", "unpin"} /\ rlock[t] = "cur"}) <= 1

\* No thread waits for the pinned connection's lock while it has the pool's
\* monitor. In this model whoever holds that lock needs the monitor next, so
\* such a wait never ends.
NoLockCycle == mon = None

\* No two threads wait for each other on the reaper lock and the pinned
\* connection's lock: one inside that lock calling a group operation, the
\* other inside a group operation calling the pinned connection's disconnect!.
\* Neither wait has a timeout.
NoReaperLockCycle ==
  ~\E t, u \in Clients : /\ pc[t] \in {"g_enter", "unpin_r"} /\ plock = t
                         /\ pc[u] = "g_pdisc" /\ reaperLock = u
\* discard! leaves the pool empty.
DiscardedIsEmpty == discarded => conns = {} /\ avail = {}
\* The connection a checkout returns is leased to the calling thread, or is
\* the pinned one.
CheckoutReturnsLeased ==
  \A t \in Clients : pc[t] = "store" => owner[loc[t]] = t \/ loc[t] = pinned

\* The connection of a thread that ended is taken back. A temporal property,
\* checked under ReaperSpec.
DeadReclaimed == \A t \in Clients :
                   (pc[t] = "dead" /\ \E c \in conns : owner[c] = t) ~> (\A c \in conns : owner[c] # t)
=============================================================================
