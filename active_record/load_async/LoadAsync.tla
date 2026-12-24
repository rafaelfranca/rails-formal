----------------------------- MODULE LoadAsync -----------------------------
(* A query scheduled with load_async: ActiveRecord::ConnectionAdapters::QueryIntent
   at rails/rails f45ac39814e, with what it calls in
     AbstractAdapter#execute_intent, #start_intent_log, #finish_intent_log,
       #finalize_remaining_intents                    (database_statements.rb)
     AbstractAdapter#lease, #expire                   (abstract_adapter.rb)
     ConnectionPool#with_connection, #checkout, #checkin, #schedule_query
                                                      (connection_pool.rb)
     AsynchronousQueriesTracker::Session              (asynchronous_queries_tracker.rb)
     FutureResult#result, #cancel                     (future_result.rb)

   Three threads. "r" is the reader: it schedules the query, may cancel it,
   may read it (inside a transaction block or not) and ends the session. "e"
   is the thread of the pool's async executor, which runs execute_or_skip.
   "o" is another thread, which checks out the connection the executor used
   once it is back in the pool.

   One step per critical section or unlocked access. execute_intent (the rq_ steps),
   pump_retries (pr_), finish_log (fl_) and checkin (ci_) are called from
   several places: stk[t] is the labels they return to and L[t].hnd the label
   of the rescue an exception unwinds to.

   Pinned = TRUE is a transactional test: one connection, pinned by the reader
   with lock_thread, so that its @lock is a monitor, every
   checkout returns it and checkin does nothing.
   CastBeforeRelease = FALSE is the code before rails/rails#60600.

   CancelSettles = FALSE is the code before rails/rails#60648.
   The model treats the nonblocking ConcurrentUseCheck of #60621 as NullLock;
   it marks non-owner uses, but does not model the check raising.

   SettleEscaped and FinishFailedLog are rails/rails#60652, LockBeforeMutex
   #60650 and EndedCancels #60672, TRUE on main; FALSE is the code before. In a
   transactional test "o" is another thread of the test, which checks the
   pinned connection out (co_ steps: its lock, then the pool's monitor) and
   sends a query of its own.

   WarningsOnIntent = TRUE is a design for the open finding, reader_touches:
   perform_sync_attempt drops the ignored warnings on the thread that holds the
   connection, and the reader only runs ActiveRecord.db_warnings_action. *)
EXTENDS Naturals, Sequences, FiniteSets
CONSTANTS Conns, None,
          Pinned,            \* a transactional test
          CastBeforeRelease, \* rails/rails#60600
          Outcomes,          \* what the server may answer: "ok", "retry", "fail"
          MaxRetries,        \* the retry budget of the query
          NotReadyOn,        \* threads on which ensure_connection_ready may raise
          QueueFull,         \* the executor's queue is full: caller_runs
          Cancels,           \* the reader may call FutureResult#cancel
          ReaderLeases,      \* the reader has a leased connection
          CheckoutFails,     \* the checkout of the reader's fallback may raise
          ReadsInTx,         \* the reader may read inside a transaction block
          SessionWaits,      \* Session#finalize(true), as test teardown calls it
          Third,             \* the thread "o" exists
          EndsEarly,         \* a thread other than the reader may end the session
          RaisesEarlyOn,     \* threads on which execute_intent may raise before its begin
          RetryRaisesEarlyOn, \* what if: threads on which a retry may, with an error that can be retried
          CancelSettles,     \* rails/rails#60648
          \* FALSE is the code before the fix
          SettleEscaped,     \* #60652: an exception out of run_query! makes the result available
          LockBeforeMutex,   \* #60650: execute_or_skip takes the connection's lock before the mutex
          FinishFailedLog,   \* #60652: execute_or_skip finishes the log of a failure before it unlocks
          EndedCancels,      \* #60672: a session that ended before anybody ran the query cancels it
          WarningsOnIntent   \* a design, FALSE on main: the thread that ran the query drops the warnings
                             \* its connection ignores, and ensure_result runs the action without the adapter

VARIABLES pc, stk, L,      \* per thread: label, return labels, locals
          I,               \* the QueryIntent
          owner, lease,    \* each connection's @owner, each thread's connection_lease
          unfin,           \* whether the intent is in a connection's @unfinalized_intents
          K,               \* the pinned connection's @lock, the reader's transaction block, the pool's monitor
          S,               \* the Session
          W                \* what the properties look at
vars == <<pc, stk, L, I, owner, lease, unfin, K, S, W>>

Threads == {"r", "e", "o"}
Home == CHOOSE c \in Conns : TRUE  \* the reader's connection; the pinned one

InitWith(lazy, recheck) ==
  /\ pc = [t \in Threads |-> IF t = "r" THEN "r_sched" ELSE IF t = "o" /\ ~Third THEN "done" ELSE "idle"]
  /\ stk = [t \in Threads |-> <<>>]
  /\ L = [t \in Threads |-> [hnd |-> "none", exc |-> "none", out |-> "none", own |-> FALSE,
                             xarg |-> FALSE, h |-> "none", cdone |-> FALSE, ret |-> None]]
  /\ I = [avail |-> FALSE, err |-> "none", finalized |-> FALSE, adapter |-> None, mutex |-> None,
          handle |-> "none", buf |-> FALSE, cast |-> FALSE, budget |-> MaxRetries]
  /\ owner = [c \in Conns |-> IF c = Home /\ (Pinned \/ ReaderLeases) THEN "r" ELSE None]
  /\ lease = [t \in Threads |-> IF t = "r" /\ ReaderLeases THEN Home ELSE None]
  /\ unfin = [c \in Conns |-> FALSE]
  /\ K = [h |-> None, d |-> 0, tx |-> FALSE, mon |-> None,
           lazy |-> lazy, unmat |-> lazy, mat |-> FALSE, busy |-> FALSE,
           recheck |-> recheck, begins |-> 0, silence |-> None]
  /\ S = [active |-> TRUE, rd |-> {}]
  /\ W = [bad |-> {}, sent |-> 0, granted |-> 0, opened |-> 0, buffer |-> 0, published |-> 0,
          finErr |-> FALSE, cancelled |-> FALSE, nil |-> FALSE, txSend |-> FALSE, read |-> FALSE, over |-> FALSE]

\* --- control ---
Goto(t, l) == pc' = [pc EXCEPT ![t] = l] /\ UNCHANGED stk
Call(t, l, ret) == pc' = [pc EXCEPT ![t] = l] /\ stk' = [stk EXCEPT ![t] = <<ret>> \o @]
Ret(t) == pc' = [pc EXCEPT ![t] = Head(stk[t])] /\ stk' = [stk EXCEPT ![t] = Tail(@)]
\* an exception unwinds to the rescue of whoever called run_query! or pump_retries
Raise(t, e) == /\ pc' = [pc EXCEPT ![t] = L[t].hnd] /\ stk' = [stk EXCEPT ![t] = <<>>]
               /\ L' = [L EXCEPT ![t].exc = e]

\* QueryIntent#pending?
Pending == ~I.avail /\ S.active

\* --- the connection's @lock: NullLock, or the monitor of a pinned connection ---
CanLock(t) == ~Pinned \/ K.h \in {None, t}
Locked(t) == IF Pinned THEN [K EXCEPT !.h = t, !.d = @ + 1] ELSE K
Unlocked == IF ~Pinned THEN K
            ELSE IF K.d = 1 THEN [K EXCEPT !.h = None, !.d = 0] ELSE [K EXCEPT !.d = @ - 1]

\* A touch of connection c by thread t: W.bad collects the kinds done by a
\* thread that is not its @owner. On a pinned connection every thread borrows it.
Use(t, c, k) == IF Pinned \/ c = None \/ owner[c] = t THEN W.bad ELSE W.bad \cup {k}

\* --- AbstractAdapter#execute_intent, on I.adapter ---
\* #60684. An independent synchronous query of the reader races the
\* executor. Both materialize before logging and again under @lock.
QueryEntry == IF K.lazy THEN "mat_read" ELSE "rq_log"

Materialize(t) ==
  /\ UNCHANGED <<L, I, owner, lease, unfin, S, W>>
  /\ CASE pc[t] = "mat_read" ->  \* @has_unmaterialized_transactions, unlocked
            /\ Goto(t, IF K.unmat THEN "mat_lock" ELSE "rq_log") /\ UNCHANGED K
       [] pc[t] = "mat_lock" ->
            /\ CanLock(t) /\ K' = Locked(t) /\ Goto(t, "mat_guard")
       [] pc[t] = "mat_guard" ->
            /\ Goto(t, IF K.busy THEN "mat_release" ELSE "mat_loop")
            /\ K' = [K EXCEPT !.busy = TRUE]
       [] pc[t] = "mat_loop" ->  \* unless t.materialized?, not the earlier unmat read
            /\ Goto(t, IF K.recheck /\ K.mat THEN "mat_done" ELSE "mat_silence")
            /\ UNCHANGED K
       [] pc[t] = "mat_silence" ->
            /\ K' = [K EXCEPT !.silence = t] /\ Goto(t, "mat_begin")
       [] pc[t] = "mat_begin" ->
            /\ K' = [K EXCEPT !.begins = @ + 1] /\ Goto(t, "mat_ensure")
       [] pc[t] = "mat_ensure" ->
            /\ K' = [K EXCEPT !.silence = None, !.mat = TRUE] /\ Goto(t, "mat_done")
       [] pc[t] = "mat_done" ->
            /\ K' = [K EXCEPT !.busy = FALSE] /\ Goto(t, "mat_clear")
       [] pc[t] = "mat_clear" ->
            /\ K' = [K EXCEPT !.unmat = FALSE] /\ Goto(t, "mat_release")
       [] pc[t] = "mat_release" -> /\ K' = Unlocked
            /\ IF Head(stk[t]) = "rq_ready" THEN Ret(t) ELSE Goto(t, "rq_log")
       [] OTHER -> FALSE

RqLog(t) ==  \* start_intent_log, before the connection's lock
  /\ pc[t] = "rq_log" /\ Head(stk[t]) # "foreground"
  /\ \/ /\ Goto(t, "rq_lock")
        /\ IF I.handle = "none"
             THEN /\ I' = [I EXCEPT !.handle = IF I.buf THEN "buffered" ELSE "direct"]
                  /\ unfin' = [unfin EXCEPT ![I.adapter] = TRUE]
                  /\ W' = [W EXCEPT !.opened = @ + 1, !.bad = Use(t, I.adapter, "log")]
             ELSE UNCHANGED <<I, unfin, W>>
        /\ UNCHANGED L
     \/ \* type_casted_binds or materialize_transactions raises: before the
        \* begin, so nothing finalizes the intent. A first attempt has no retry
        \* budget, or one that is spent, so the error cannot be retried.
        /\ t \in RaisesEarlyOn /\ Head(stk[t]) # "pr_check" /\ L[t].exc = "none"
        /\ Raise(t, "final")
        /\ UNCHANGED <<I, unfin, W>>
     \/ \* what if: a retry raises there too, with an error that can be retried.
        \* The README says why nothing found in the Ruby does.
        /\ t \in RetryRaisesEarlyOn /\ Head(stk[t]) = "pr_check" /\ L[t].exc = "none"
        /\ Raise(t, "retryable")
        /\ UNCHANGED <<I, unfin, W>>
  /\ UNCHANGED <<owner, lease, K, S>>

RqLock(t) ==  \* @lock.synchronize
  /\ pc[t] = "rq_lock" /\ CanLock(t) /\ K' = Locked(t)
  /\ Goto(t, IF K.lazy THEN "rq_mat" ELSE "rq_ready")
  /\ UNCHANGED <<L, I, owner, lease, unfin, S, W>>

RqMaterialize(t) ==  \* ensure_connection_ready, under the lock
  /\ pc[t] = "rq_mat"
  /\ IF K.unmat THEN Call(t, "mat_lock", "rq_ready") ELSE Goto(t, "rq_ready")
  /\ UNCHANGED <<L, I, owner, lease, unfin, K, S, W>>

RqReady(t) ==  \* ensure_connection_ready
  /\ pc[t] = "rq_ready" /\ Head(stk[t]) # "foreground"
  /\ \/ /\ Goto(t, "rq_send") /\ UNCHANGED <<L, K>>
     \/ /\ t \in NotReadyOn /\ L[t].exc = "none"
        \* rescue Exception: finish_log(exception: error) unless raw_result_available?; raise
        /\ K' = Unlocked
        /\ L' = [L EXCEPT ![t].exc = "notready", ![t].xarg = TRUE]
        /\ IF I.avail THEN Goto(t, "rq_raise") ELSE Call(t, "fl_check", "rq_raise")
  /\ UNCHANGED <<I, owner, lease, unfin, S, W>>

RqRaise(t) ==
  /\ pc[t] = "rq_raise" /\ Raise(t, L[t].exc)
  /\ UNCHANGED <<I, owner, lease, unfin, K, S, W>>

RqSend(t) ==  \* perform_query
  /\ pc[t] = "rq_send"
  /\ \E o \in Outcomes :
       /\ o = "retry" => I.budget > 0
       /\ L' = [L EXCEPT ![t].out = o]
  \* with the design, warning_ignored? here too: after collect_warnings, in the same lock
  /\ W' = [W EXCEPT !.sent = @ + 1,
                    !.bad = Use(t, I.adapter, "query") \cup (IF WarningsOnIntent THEN Use(t, I.adapter, "warnings") ELSE {}),
                    !.txSend = @ \/ (t = "e" /\ K.tx /\ I.adapter = lease["r"])]
  /\ Goto(t, "rq_deliver")
  /\ UNCHANGED <<I, owner, lease, unfin, K, S>>

RqDeliver(t) ==  \* deliver_result, deliver_failure
  /\ pc[t] = "rq_deliver"
  /\ IF I.finalized
       THEN \* FinalizedError, out of execute_intent
            /\ W' = [W EXCEPT !.finErr = TRUE]
            /\ K' = Unlocked
            /\ Raise(t, "finalized")
            /\ UNCHANGED I
       ELSE /\ UNCHANGED <<W, K>>
            /\ CASE L[t].out = "ok" ->
                      /\ I' = [I EXCEPT !.err = "none", !.avail = TRUE]
                      /\ L' = [L EXCEPT ![t].xarg = FALSE]
                      /\ Call(t, "fl_check", "rq_rel")
                 [] L[t].out = "fail" ->
                      /\ I' = [I EXCEPT !.err = "final", !.avail = TRUE]
                      /\ Goto(t, "rq_rel") /\ UNCHANGED L
                 [] L[t].out = "retry" ->
                      /\ I' = [I EXCEPT !.err = "retryable", !.avail = FALSE]
                      /\ Goto(t, "rq_rel") /\ UNCHANGED L
  /\ UNCHANGED <<owner, lease, unfin, S>>

RqRel(t) ==  \* the end of @lock.synchronize
  /\ pc[t] = "rq_rel" /\ K' = Unlocked /\ Ret(t)
  /\ UNCHANGED <<L, I, owner, lease, unfin, S, W>>

\* --- QueryIntent#finish_log(exception: L[t].xarg), unlocked ---
FlCheck(t) ==  \* return if @finalized
  /\ pc[t] = "fl_check"
  /\ IF I.finalized THEN Ret(t) ELSE Goto(t, "fl_set")
  /\ UNCHANGED <<L, I, owner, lease, unfin, K, S, W>>

FlSet(t) ==  \* settle_failure if exception: @raw_result_available = true, in adapter.lock.synchronize
  /\ pc[t] = "fl_set"
  /\ LET settles == L[t].xarg /\ I.err # "none" /\ ~I.avail IN
       /\ settles => CanLock(t)
       /\ I' = [I EXCEPT !.avail = @ \/ settles]
       /\ W' = [W EXCEPT !.bad = IF settles THEN Use(t, I.adapter, "dirty") ELSE @,
                         !.nil = @ \/ (settles /\ I.adapter = None)]
  /\ Goto(t, "fl_final")
  /\ UNCHANGED <<L, owner, lease, unfin, K, S>>

FlFinal(t) ==  \* @finalized = true, outside the lock; then adapter.finish_intent_log, whatever @adapter is
  /\ pc[t] = "fl_final"
  /\ I' = [I EXCEPT !.finalized = TRUE]
  /\ W' = [W EXCEPT !.nil = @ \/ I.adapter = None]
  /\ Goto(t, "fl_read")
  /\ UNCHANGED <<L, owner, lease, unfin, K, S>>

FlRead(t) ==  \* finish_intent_log: handle = intent.log_handle; return unless handle
  /\ pc[t] = "fl_read"
  /\ IF I.handle = "none" THEN Ret(t) /\ UNCHANGED L
     ELSE Goto(t, "fl_fin") /\ L' = [L EXCEPT ![t].h = I.handle]
  /\ UNCHANGED <<I, owner, lease, unfin, K, S, W>>

FlFin(t) ==  \* intent.log_handle = nil; @unfinalized_intents.delete
  /\ pc[t] = "fl_fin"
  /\ I' = [I EXCEPT !.handle = "none"]
  /\ unfin' = IF I.adapter = None THEN unfin ELSE [unfin EXCEPT ![I.adapter] = FALSE]
  /\ W' = [W EXCEPT !.bad = Use(t, I.adapter, "log")]
  /\ Goto(t, "fl_add")
  /\ UNCHANGED <<L, owner, lease, K, S>>

FlAdd(t) ==  \* handle.finish: the event, to the buffer or to the subscribers
  /\ pc[t] = "fl_add"
  /\ W' = [W EXCEPT !.buffer = IF L[t].h = "buffered" THEN @ + 1 ELSE @,
                    !.published = IF L[t].h = "direct" THEN @ + 1 ELSE @]
  /\ Ret(t)
  /\ UNCHANGED <<L, I, owner, lease, unfin, K, S>>

\* --- QueryIntent#pump_retries ---
PrCheck(t) ==  \* !@finalized && @error && adapter.attempt_retry
  /\ pc[t] = "pr_check"
  /\ LET w == [W EXCEPT !.bad = IF ~I.finalized /\ I.err # "none"
                                    THEN Use(t, I.adapter, "retry") ELSE @,
                        !.nil = @ \/ (~I.finalized /\ I.err # "none" /\ I.adapter = None)] IN
       IF ~I.finalized /\ I.err = "retryable" /\ I.budget > 0
         THEN /\ I' = [I EXCEPT !.budget = @ - 1]
              /\ W' = [w EXCEPT !.granted = @ + 1]
              /\ Goto(t, "pr_reset")
         ELSE Goto(t, "pr_settle") /\ W' = w /\ UNCHANGED I
  /\ UNCHANGED <<L, owner, lease, unfin, K, S>>

PrReset(t) ==  \* reset_for_retry; run_query!
  /\ pc[t] = "pr_reset"
  /\ IF I.finalized
       THEN /\ W' = [W EXCEPT !.finErr = TRUE] /\ Raise(t, "finalized") /\ UNCHANGED I
       ELSE /\ I' = [I EXCEPT !.avail = FALSE, !.err = "none"]
            /\ Call(t, QueryEntry, "pr_check") /\ UNCHANGED <<L, W>>
  /\ UNCHANGED <<owner, lease, unfin, K, S>>

PrSettle(t) ==  \* settle_failure, in adapter.lock.synchronize
  /\ pc[t] = "pr_settle"
  /\ IF I.err # "none" /\ ~I.avail
       THEN /\ CanLock(t)
            /\ I' = [I EXCEPT !.avail = TRUE]
            /\ W' = [W EXCEPT !.bad = Use(t, I.adapter, "dirty"), !.nil = @ \/ I.adapter = None]
       ELSE UNCHANGED <<I, W>>
  /\ Ret(t)
  /\ UNCHANGED <<L, owner, lease, unfin, K, S>>

\* --- ConnectionPool#checkin of lease[t], when with_connection checked it out ---
CiTake(t) ==  \* connection_lease.release; in the pool's monitor, expire: finalize_remaining_intents
  /\ pc[t] = "ci_take"
  /\ IF ~L[t].own THEN Ret(t) /\ UNCHANGED <<L, lease, unfin, K>>
     ELSE IF Pinned  \* return if @pinned_connection.equal?(conn)
       THEN Ret(t) /\ lease' = [lease EXCEPT ![t] = None] /\ UNCHANGED <<L, unfin, K>>
     ELSE /\ K.mon = None /\ K' = [K EXCEPT !.mon = t]
          /\ lease' = [lease EXCEPT ![t] = None]
          /\ IF unfin[lease[t]]
               THEN /\ unfin' = [unfin EXCEPT ![lease[t]] = FALSE]
                    \* finish_log(exception: intent.error)
                    /\ L' = [L EXCEPT ![t].ret = lease[t], ![t].xarg = I.err # "none"]
                    /\ pc' = [pc EXCEPT ![t] = "fl_check"]
                    /\ stk' = [stk EXCEPT ![t] = <<"ci_exp">> \o @]
               ELSE /\ Goto(t, "ci_exp") /\ L' = [L EXCEPT ![t].ret = lease[t]]
                    /\ UNCHANGED unfin
  /\ UNCHANGED <<I, owner, S, W>>

CiExpire(t) ==  \* @owner = nil; @available.add; the end of the monitor
  /\ pc[t] = "ci_exp"
  /\ owner' = [owner EXCEPT ![L[t].ret] = None]
  /\ K' = [K EXCEPT !.mon = None]
  /\ Ret(t)
  /\ UNCHANGED <<L, I, lease, unfin, S, W>>

\* --- QueryIntent#execute_or_skip: the executor, or the reader when the queue is full ---
After(t) == IF t = "e" THEN "done" ELSE "r_future"

ExP1(t) ==  \* return unless pending?
  /\ pc[t] = "e_p1" /\ Goto(t, IF Pending THEN "e_rd" ELSE After(t))
  /\ UNCHANGED <<L, I, owner, lease, unfin, K, S, W>>

ExRd(t) ==  \* @session.synchronize: the read lock
  /\ pc[t] = "e_rd" /\ S' = [S EXCEPT !.rd = @ \cup {t}] /\ Goto(t, "e_p2")
  /\ UNCHANGED <<L, I, owner, lease, unfin, K, W>>

ExP2(t) ==
  /\ pc[t] = "e_p2" /\ Goto(t, IF Pending THEN "e_co" ELSE "e_rdrel")
  /\ UNCHANGED <<L, I, owner, lease, unfin, K, S, W>>

\* --- ConnectionPool#checkout of the pinned connection, by "e" and by "o" ---
CoLock(t) ==  \* connection.lock.synchronize
  /\ pc[t] = "co_lock" /\ CanLock(t) /\ K' = Locked(t) /\ Goto(t, "co_mon")
  /\ UNCHANGED <<L, I, owner, lease, unfin, S, W>>

CoMon(t) ==  \* synchronize: the pool's monitor; @pinned_connection is the same, verify
  /\ pc[t] = "co_mon" /\ K.mon = None /\ K' = [K EXCEPT !.mon = t] /\ Goto(t, "co_ret")
  /\ UNCHANGED <<L, I, owner, lease, unfin, S, W>>

CoRet(t) ==  \* return connection: out of the monitor, then of the lock; the lease
  /\ pc[t] = "co_ret" /\ K' = [Unlocked EXCEPT !.mon = None]
  /\ lease' = [lease EXCEPT ![t] = Home] /\ L' = [L EXCEPT ![t].own = TRUE]
  /\ Ret(t)
  /\ UNCHANGED <<I, owner, unfin, S, W>>

Co(t) == CoLock(t) \/ CoMon(t) \/ CoRet(t)

AfterCheckout == IF LockBeforeMutex THEN "e_lk" ELSE "e_try"

ExCheckout(t) ==  \* @pool.with_connection
  /\ pc[t] = "e_co"
  /\ IF lease[t] # None
       THEN /\ L' = [L EXCEPT ![t].own = FALSE] /\ Goto(t, AfterCheckout)
            /\ UNCHANGED <<owner, lease>>
       ELSE IF Pinned
         THEN Call(t, "co_lock", AfterCheckout) /\ UNCHANGED <<L, owner, lease>>
         ELSE /\ L' = [L EXCEPT ![t].own = TRUE] /\ Goto(t, AfterCheckout)
              /\ \E c \in Conns : /\ owner[c] = None /\ K.mon = None
                                  /\ owner' = [owner EXCEPT ![c] = t]
                                  /\ lease' = [lease EXCEPT ![t] = c]
  /\ UNCHANGED <<I, unfin, K, S, W>>

ExLock(t) ==  \* design 3: connection.lock.synchronize, around the try_lock and all it guards
  /\ pc[t] = "e_lk" /\ CanLock(t) /\ K' = Locked(t) /\ Goto(t, "e_try")
  /\ UNCHANGED <<L, I, owner, lease, unfin, S, W>>

ExLockRel(t) ==  \* design 3: the end of that block, then with_connection's checkin
  /\ pc[t] = "e_lkrel" /\ K' = Unlocked /\ Call(t, "ci_take", "e_rdrel")
  /\ UNCHANGED <<L, I, owner, lease, unfin, S, W>>

ExTry(t) ==  \* return unless @mutex.try_lock
  /\ pc[t] = "e_try"
  /\ IF I.mutex = None
       THEN I' = [I EXCEPT !.mutex = t] /\ Goto(t, "e_p3")
       ELSE /\ UNCHANGED I
            /\ IF LockBeforeMutex THEN Goto(t, "e_lkrel") ELSE Call(t, "ci_take", "e_rdrel")
  /\ UNCHANGED <<L, owner, lease, unfin, K, S, W>>

ExP3(t) ==  \* if pending?
  /\ pc[t] = "e_p3" /\ Goto(t, IF Pending THEN "e_set" ELSE "e_unlock")
  /\ UNCHANGED <<L, I, owner, lease, unfin, K, S, W>>

ExSet(t) ==  \* @event_buffer, @adapter = connection, run_query!
  /\ pc[t] = "e_set"
  /\ I' = [I EXCEPT !.adapter = lease[t], !.buf = TRUE]
  /\ L' = [L EXCEPT ![t].hnd = "e_resc"]
  /\ Call(t, QueryEntry, "e_pump")
  /\ UNCHANGED <<owner, lease, unfin, K, S, W>>

ExPump(t) ==
  /\ pc[t] = "e_pump" /\ Call(t, "pr_check", "e_cast")
  /\ UNCHANGED <<L, I, owner, lease, unfin, K, S, W>>

\* cast_before_release, of the executor and of the reader's fallback
CastHere(t, next) ==
  /\ IF CastBeforeRelease /\ I.err = "none" /\ I.avail /\ ~I.cast
       THEN /\ I' = [I EXCEPT !.cast = TRUE]
            /\ W' = [W EXCEPT !.bad = Use(t, I.adapter, "cast")]
       ELSE UNCHANGED <<I, W>>
  /\ Goto(t, next)
  /\ UNCHANGED <<L, owner, lease, unfin, K, S>>

ExCast(t) == pc[t] = "e_cast" /\ CastHere(t, IF FinishFailedLog THEN "e_flog" ELSE "e_unlock")

ExFinishLog(t) ==  \* design 4: finish_log(exception: @error) if @error, after the rescue too
  /\ pc[t] = "e_flog"
  /\ IF I.err # "none"
       THEN L' = [L EXCEPT ![t].xarg = TRUE] /\ Call(t, "fl_check", "e_unlock")
       ELSE Goto(t, "e_unlock") /\ UNCHANGED L
  /\ UNCHANGED <<I, owner, lease, unfin, K, S, W>>

ExRescue(t) ==  \* rescue => error; @error = error
  /\ pc[t] = "e_resc" /\ I' = [I EXCEPT !.err = L[t].exc]
  /\ Goto(t, IF SettleEscaped THEN "e_resc2" ELSE IF FinishFailedLog THEN "e_flog" ELSE "e_unlock")
  /\ UNCHANGED <<L, owner, lease, unfin, K, S, W>>

ExRescueSettle(t) ==  \* design 1: @raw_result_available = true
  /\ pc[t] = "e_resc2" /\ I' = [I EXCEPT !.avail = TRUE]
  /\ Goto(t, IF FinishFailedLog THEN "e_flog" ELSE "e_unlock")
  /\ UNCHANGED <<L, owner, lease, unfin, K, S, W>>

ExUnlock(t) ==  \* ensure: @mutex.unlock, then with_connection's checkin
  /\ pc[t] = "e_unlock" /\ I' = [I EXCEPT !.mutex = None]
  /\ IF LockBeforeMutex THEN Goto(t, "e_lkrel") ELSE Call(t, "ci_take", "e_rdrel")
  /\ UNCHANGED <<L, owner, lease, unfin, K, S, W>>

ExRdRel(t) ==
  /\ pc[t] = "e_rdrel" /\ S' = [S EXCEPT !.rd = @ \ {t}] /\ Goto(t, After(t))
  /\ UNCHANGED <<L, I, owner, lease, unfin, K, W>>

Shared(t) ==
  \/ Materialize(t) \/ RqMaterialize(t)
  \/ RqLog(t) \/ RqLock(t) \/ RqReady(t) \/ RqRaise(t) \/ RqSend(t) \/ RqDeliver(t) \/ RqRel(t)
  \/ FlCheck(t) \/ FlSet(t) \/ FlFinal(t) \/ FlRead(t) \/ FlFin(t) \/ FlAdd(t)
  \/ PrCheck(t) \/ PrReset(t) \/ PrSettle(t)
  \/ CiTake(t) \/ CiExpire(t)
  \/ ExP1(t) \/ ExRd(t) \/ ExP2(t) \/ ExCheckout(t) \/ Co(t) \/ ExLock(t) \/ ExTry(t) \/ ExP3(t)
  \/ ExSet(t) \/ ExPump(t) \/ ExCast(t) \/ ExFinishLog(t) \/ ExRescue(t) \/ ExRescueSettle(t)
  \/ ExUnlock(t) \/ ExLockRel(t) \/ ExRdRel(t)

\* --- the reader ---
RSchedule ==  \* async_schedule!: @mutex = Mutex.new, @session, @adapter = nil, post
  /\ pc["r"] = "r_sched"
  /\ pc' = IF QueueFull THEN [pc EXCEPT !["r"] = "e_p1", !["e"] = "done"]
           ELSE [pc EXCEPT !["r"] = "r_future", !["e"] = "e_p1"]
  /\ UNCHANGED <<stk, L, I, owner, lease, unfin, K, S, W>>

RFuture ==  \* future_result: pending? || can_run_async?, which is adapter.async_enabled?
  \* A session that has ended already makes the intent not pending while
  \* @adapter is still nil: select_all raises, and there is no future to read.
  \* Design 5: a future whenever @session is set, and the adapter is not asked.
  /\ pc["r"] = "r_future"
  /\ IF EndedCancels
       THEN Goto("r", IF K.lazy THEN "r_query" ELSE "r_choose") /\ UNCHANGED W
     ELSE IF ~Pending /\ I.adapter = None
       THEN Goto("r", "r_fin") /\ W' = [W EXCEPT !.nil = TRUE]
       ELSE /\ Goto("r", "r_choose")
            /\ W' = [W EXCEPT !.bad = IF Pending THEN @ ELSE Use("r", I.adapter, "config")]
  /\ UNCHANGED <<L, I, owner, lease, unfin, K, S>>

RForeground ==
  /\ \/ /\ pc["r"] = "r_query" /\ Call("r", QueryEntry, "foreground")
     \/ /\ pc["r"] = "rq_log" /\ Head(stk["r"]) = "foreground" /\ Goto("r", "rq_lock")
     \/ /\ pc["r"] = "rq_ready" /\ Head(stk["r"]) = "foreground" /\ Goto("r", "fg_send")
     \/ /\ pc["r"] = "fg_send" /\ Goto("r", "rq_rel")
     \/ /\ pc["r"] = "foreground" /\ Goto("r", "r_choose")
  /\ UNCHANGED <<L, I, owner, lease, unfin, K, S, W>>

RChoose ==
  /\ pc["r"] = "r_choose"
  /\ \/ /\ Cancels /\ ~L["r"].cdone /\ ~W.read  \* FutureResult#cancel
        /\ L' = [L EXCEPT !["r"].cdone = TRUE] /\ Goto("r", "c_chk") /\ UNCHANGED K
     \/ /\ ReadsInTx /\ ~K.tx /\ ~W.read /\ ~W.over /\ lease["r"] # None /\ CanLock("r")
        \* transaction do: within_new_transaction holds @lock to the end of the block
        /\ K' = [Locked("r") EXCEPT !.tx = TRUE] /\ Goto("r", "r_choose") /\ UNCHANGED L
     \/ /\ ~W.read /\ ~W.over /\ Goto("r", IF EndsEarly THEN "r_res" ELSE "r_fast")  \* FutureResult#result
        /\ UNCHANGED <<L, K>>
     \/ /\ K.tx /\ (W.read \/ W.over)  \* the end of the block, after the read or its Canceled
        /\ K' = [Unlocked EXCEPT !.tx = FALSE] /\ Goto("r", "r_choose") /\ UNCHANGED L
     \/ /\ ~K.tx /\ Goto("r", "r_fin") /\ UNCHANGED <<L, K>>  \* the request ends
  /\ UNCHANGED <<I, owner, lease, unfin, S, W>>

RResult ==  \* FutureResult#result: raise Canceled if canceled?
  \* Only another thread can end the session before the reader's own finalize.
  /\ pc["r"] = "r_res"
  /\ IF S.active THEN Goto("r", "r_fast") /\ UNCHANGED W
     ELSE Goto("r", "r_choose") /\ W' = [W EXCEPT !.over = TRUE]
  /\ UNCHANGED <<L, I, owner, lease, unfin, K, S>>

CancelCheck ==  \* return unless pending?
  /\ pc["r"] = "c_chk"
  /\ Goto("r", IF ~Pending THEN "r_choose" ELSE IF CancelSettles THEN "c_try" ELSE "c_set")
  /\ UNCHANGED <<L, I, owner, lease, unfin, K, S, W>>

CancelTry ==  \* #60648: return unless @mutex.try_lock
  /\ pc["r"] = "c_try"
  /\ IF I.mutex = None THEN I' = [I EXCEPT !.mutex = "r"] /\ Goto("r", "c_p")
     ELSE UNCHANGED I /\ Goto("r", "r_choose")
  /\ UNCHANGED <<L, owner, lease, unfin, K, S, W>>

CancelPending ==  \* #60648: pending? again, with the mutex
  /\ pc["r"] = "c_p" /\ Goto("r", IF Pending THEN "c_set" ELSE "c_unlock")
  /\ UNCHANGED <<L, I, owner, lease, unfin, K, S, W>>

CancelSet ==  \* @error = FutureResult::Canceled.new; before #60648 unlocked, and all of cancel
  /\ pc["r"] = "c_set" /\ I' = [I EXCEPT !.err = "canceled"]
  /\ W' = [W EXCEPT !.cancelled = TRUE] /\ Goto("r", IF CancelSettles THEN "c_final" ELSE "r_choose")
  /\ UNCHANGED <<L, owner, lease, unfin, K, S>>

CancelFinal ==  \* #60648: @finalized = true
  /\ pc["r"] = "c_final" /\ I' = [I EXCEPT !.finalized = TRUE] /\ Goto("r", "c_avail")
  /\ UNCHANGED <<L, owner, lease, unfin, K, S, W>>

CancelAvail ==  \* #60648: @raw_result_available = true
  /\ pc["r"] = "c_avail" /\ I' = [I EXCEPT !.avail = TRUE] /\ Goto("r", "c_unlock")
  /\ UNCHANGED <<L, owner, lease, unfin, K, S, W>>

CancelUnlock ==  \* #60648: ensure @mutex.unlock
  /\ pc["r"] = "c_unlock" /\ I' = [I EXCEPT !.mutex = None] /\ Goto("r", "r_choose")
  /\ UNCHANGED <<L, owner, lease, unfin, K, S, W>>

RFast ==  \* execute_or_wait: return if @raw_result_available && !@mutex.locked?
  /\ pc["r"] = "r_fast"
  /\ Goto("r", IF I.avail /\ (~CastBeforeRelease \/ I.mutex = None) THEN "r_f1" ELSE "r_mx")
  /\ UNCHANGED <<L, I, owner, lease, unfin, K, S, W>>

RMutex ==  \* @mutex.synchronize
  /\ pc["r"] = "r_mx" /\ I.mutex = None /\ I' = [I EXCEPT !.mutex = "r"] /\ Goto("r", "r_p")
  /\ UNCHANGED <<L, owner, lease, unfin, K, S, W>>

RPending ==
  /\ pc["r"] = "r_p"
  /\ Goto("r", IF Pending THEN "r_co" ELSE IF EndedCancels THEN "r_ended" ELSE "r_unlock")
  /\ UNCHANGED <<L, I, owner, lease, unfin, K, S, W>>

REnded ==  \* design 5: raise FutureResult::Canceled unless @raw_result_available || @adapter
  \* Nobody ran the query and the session is over. The raise goes to the rescue
  \* of execute_or_wait, which settles a failure that has no adapter.
  /\ pc["r"] = "r_ended"
  /\ IF ~I.avail /\ I.adapter = None
       THEN /\ L' = [L EXCEPT !["r"].exc = "canceled"] /\ Goto("r", "r_resc2")
            /\ W' = [W EXCEPT !.cancelled = TRUE]
       ELSE UNCHANGED <<L, W>> /\ Goto("r", "r_unlock")
  /\ UNCHANGED <<I, owner, lease, unfin, K, S>>

RCheckout ==  \* the foreground fallback: @pool.with_connection, @adapter = connection
  /\ pc["r"] = "r_co"
  /\ \/ /\ lease["r"] # None
        /\ L' = [L EXCEPT !["r"].own = FALSE, !["r"].hnd = "r_resc"]
        /\ I' = [I EXCEPT !.adapter = lease["r"]]
        /\ Call("r", QueryEntry, "r_pump") /\ UNCHANGED <<owner, lease>>
     \/ /\ lease["r"] = None /\ Pinned  \* the pinned connection, by checkout, with the mutex
        /\ L' = [L EXCEPT !["r"].hnd = "r_resc"]
        /\ Call("r", "co_lock", "r_co2") /\ UNCHANGED <<I, owner, lease>>
     \/ /\ lease["r"] = None /\ ~Pinned
        /\ \E c \in Conns : /\ owner[c] = None /\ K.mon = None
                            /\ owner' = [owner EXCEPT ![c] = "r"]
                            /\ lease' = [lease EXCEPT !["r"] = c]
                            /\ I' = [I EXCEPT !.adapter = c]
        /\ L' = [L EXCEPT !["r"].own = TRUE, !["r"].hnd = "r_resc"]
        /\ Call("r", QueryEntry, "r_pump")
     \/ /\ lease["r"] = None /\ CheckoutFails  \* ConnectionTimeoutError, or a failed connect
        /\ L' = [L EXCEPT !["r"].exc = "checkout", !["r"].own = FALSE]
        /\ Goto("r", "r_resc2") /\ UNCHANGED <<I, owner, lease>>
  /\ UNCHANGED <<unfin, K, S, W>>

RCheckedOut ==  \* @adapter = connection, run_query!, on the pinned connection
  /\ pc["r"] = "r_co2" /\ I' = [I EXCEPT !.adapter = lease["r"]]
  /\ Call("r", QueryEntry, "r_pump")
  /\ UNCHANGED <<L, owner, lease, unfin, K, S, W>>

RPump ==
  /\ pc["r"] = "r_pump" /\ Call("r", "pr_check", "r_fcast")
  /\ UNCHANGED <<L, I, owner, lease, unfin, K, S, W>>

RFallbackCast == pc["r"] = "r_fcast" /\ CastHere("r", "r_ci")

RCheckin ==  \* with_connection's ensure, after the block or an exception
  /\ pc["r"] \in {"r_ci", "r_resc"}
  /\ Call("r", "ci_take", IF pc["r"] = "r_ci" THEN "r_unlock" ELSE "r_resc2")
  /\ UNCHANGED <<L, I, owner, lease, unfin, K, S, W>>

RRescue ==  \* rescue => error: @error = error
  /\ pc["r"] = "r_resc2" /\ I' = [I EXCEPT !.err = L["r"].exc] /\ Goto("r", "r_resc3")
  /\ UNCHANGED <<L, owner, lease, unfin, K, S, W>>

RRescueSettle ==  \* @raw_result_available = true: unless @adapter, and with design 1 always
  /\ pc["r"] = "r_resc3"
  /\ I' = [I EXCEPT !.avail = @ \/ I.adapter = None \/ SettleEscaped]
  /\ Goto("r", "r_resc4")
  /\ UNCHANGED <<L, owner, lease, unfin, K, S, W>>

RRescueFinal ==  \* @finalized = true unless @adapter
  /\ pc["r"] = "r_resc4"
  /\ I' = [I EXCEPT !.finalized = @ \/ I.adapter = None]
  /\ Goto("r", "r_unlock")
  /\ UNCHANGED <<L, owner, lease, unfin, K, S, W>>

RUnlock ==
  /\ pc["r"] = "r_unlock" /\ I' = [I EXCEPT !.mutex = None] /\ Goto("r", "r_f1")
  /\ UNCHANGED <<L, owner, lease, unfin, K, S, W>>

\* ensure_result after execute_or_wait: outside every lock, on I.adapter
Flushed == [W EXCEPT !.published = @ + W.buffer, !.buffer = 0]  \* @event_buffer&.flush

RFlush1 ==  \* flush; pump_retries
  /\ pc["r"] = "r_f1" /\ W' = Flushed
  /\ L' = [L EXCEPT !["r"].hnd = "r_raise"]
  /\ Call("r", "pr_check", "r_f2")
  /\ UNCHANGED <<I, owner, lease, unfin, K, S>>

RFlush2 ==  \* the second flush
  /\ pc["r"] = "r_f2" /\ W' = Flushed /\ Goto("r", "r_warn")
  /\ UNCHANGED <<L, I, owner, lease, unfin, K, S>>

RWarn ==  \* handle_warnings; finish_log(exception: @error) if @error
  /\ pc["r"] = "r_warn"
  \* a failure has "if adapter" around handle_warnings. With the design the
  \* action runs on @warnings, and nothing here calls the adapter.
  /\ W' = IF WarningsOnIntent THEN W
           ELSE [W EXCEPT !.bad = Use("r", I.adapter, "warnings"),
                          !.nil = @ \/ (I.err = "none" /\ I.adapter = None)]
  /\ IF I.err # "none"
       THEN L' = [L EXCEPT !["r"].xarg = TRUE] /\ Call("r", "fl_check", "r_f3")
       ELSE Goto("r", "r_f3") /\ UNCHANGED L
  /\ UNCHANGED <<I, owner, lease, unfin, K, S>>

RFlush3 ==  \* @outcome_handled = true; flush; raise @error if @error
  /\ pc["r"] = "r_f3"
  /\ IF I.err # "none"
       THEN W' = [Flushed EXCEPT !.read = TRUE] /\ Goto("r", "r_choose")
       ELSE W' = Flushed /\ Goto("r", "r_cast")
  /\ UNCHANGED <<L, I, owner, lease, unfin, K, S>>

RCast ==  \* cast_result: @cast_result ||= cast_raw_result
  /\ pc["r"] = "r_cast"
  /\ I' = [I EXCEPT !.cast = TRUE]
  /\ W' = [W EXCEPT !.read = TRUE, !.bad = IF I.cast THEN @ ELSE Use("r", I.adapter, "cast"),
                    !.nil = @ \/ (~I.cast /\ I.adapter = None)]
  /\ Goto("r", "r_choose")
  /\ UNCHANGED <<L, owner, lease, unfin, K, S>>

RRaise ==  \* an exception out of ensure_result
  /\ pc["r"] = "r_raise" /\ W' = [W EXCEPT !.read = TRUE] /\ Goto("r", "r_choose")
  /\ UNCHANGED <<L, I, owner, lease, unfin, K, S>>

RFinalize ==  \* Session#finalize: @active.make_false
  /\ pc["r"] = "r_fin" /\ S' = [S EXCEPT !.active = FALSE]
  /\ Goto("r", IF SessionWaits THEN "r_wl" ELSE "done")
  /\ UNCHANGED <<L, I, owner, lease, unfin, K, W>>

RWriteLock ==  \* @lock.with_write_lock { }
  /\ pc["r"] = "r_wl" /\ S.rd = {} /\ Goto("r", "done")
  /\ UNCHANGED <<L, I, owner, lease, unfin, K, S, W>>

Reader == \/ RForeground \/ RSchedule \/ RFuture \/ RWarn \/ RChoose \/ RResult \/ RFast \/ RMutex \/ RPending \/ REnded
          \/ CancelCheck \/ CancelTry \/ CancelPending \/ CancelSet \/ CancelAvail \/ CancelFinal \/ CancelUnlock
          \/ RCheckout \/ RCheckedOut \/ RPump \/ RFallbackCast \/ RCheckin \/ RRescue \/ RRescueSettle \/ RRescueFinal \/ RUnlock
          \/ RFlush1 \/ RFlush2 \/ RFlush3 \/ RCast \/ RRaise \/ RFinalize \/ RWriteLock
          \/ Shared("r")

\* --- another thread checks out the connection the query ran on ---
OCheckout ==
  /\ pc["o"] = "idle" /\ ~Pinned /\ I.adapter # None /\ owner[I.adapter] = None /\ K.mon = None
  /\ owner' = [owner EXCEPT ![I.adapter] = "o"]
  /\ lease' = [lease EXCEPT !["o"] = I.adapter]
  /\ Goto("o", "o_in")
  /\ UNCHANGED <<L, I, unfin, K, S, W>>

OCheckin ==
  /\ pc["o"] = "o_in" /\ K.mon = None
  /\ owner' = [owner EXCEPT ![lease["o"]] = None]
  /\ lease' = [lease EXCEPT !["o"] = None]
  /\ Goto("o", "done")
  /\ UNCHANGED <<L, I, unfin, K, S, W>>

\* In a transactional test it is another thread of the test: it checks the pinned
\* connection out and sends a query of its own on it.
OPinned ==  \* with_connection: checkout
  /\ pc["o"] = "idle" /\ Pinned /\ pc["r"] # "r_sched" /\ Call("o", "co_lock", "o_q")
  /\ UNCHANGED <<L, I, owner, lease, unfin, K, S, W>>

OQuery ==  \* a query: @lock.synchronize
  /\ pc["o"] = "o_q" /\ CanLock("o") /\ K' = Locked("o") /\ Goto("o", "o_qrel")
  /\ UNCHANGED <<L, I, owner, lease, unfin, S, W>>

OQueryRel ==  \* the end of the query, and a checkin that does nothing
  /\ pc["o"] = "o_qrel" /\ K' = Unlocked /\ lease' = [lease EXCEPT !["o"] = None] /\ Goto("o", "done")
  /\ UNCHANGED <<L, I, owner, unfin, S, W>>

SessionEnds ==  \* Session#finalize on a thread that is not the reader
  /\ EndsEarly /\ S.active /\ pc["r"] # "r_sched" /\ S' = [S EXCEPT !.active = FALSE]
  /\ UNCHANGED <<pc, stk, L, I, owner, lease, unfin, K, W>>

Other == OCheckout \/ OCheckin \/ OPinned \/ Co("o") \/ OQuery \/ OQueryRel \/ SessionEnds

AllDone == pc["r"] = "done" /\ pc["e"] = "done" /\ pc["o"] \in {"idle", "done"}
Terminated == AllDone /\ UNCHANGED vars

Next == Reader \/ Shared("e") \/ Other \/ Terminated
\* The other pinned configurations start after fixture materialization.
Init == InitWith(FALSE, TRUE)
Spec == Init /\ [][Next]_vars
FairSpec == Spec /\ WF_vars(Reader) /\ WF_vars(Shared("e")) /\ WF_vars(Other)

LazySpec == InitWith(TRUE, TRUE) /\ [][Next]_vars
            /\ WF_vars(Reader) /\ WF_vars(Shared("e")) /\ WF_vars(Other)
\* Removing the re-check mutates #60684; it is not the earlier eager fixture.
LazyWithoutRecheckSpec == InitWith(TRUE, FALSE) /\ [][Next]_vars

\* --- properties ---
TestBeginOnce == /\ K.begins <= 1
                 /\ (AllDone \/ pc["r"] = "fg_send" \/ (\E t \in Threads : pc[t] = "rq_send"))
                    => K.begins = 1
\* A query is sent and a result is cast on a connection only by its owner.
UsedByOwner == W.bad \cap {"query", "cast"} = {}
\* The same of everything else the intent does with its connection: the log of
\* the query, the transaction it marks dirty and its warnings.
TouchedByOwner == W.bad = {}
\* Two of those kinds, which the designs take away from the reader:
\* settle_failure, which marks the connection's transaction dirty under its
\* lock, and attempt_retry.
SettledByOwner == "dirty" \notin W.bad
RetriedByOwner == "retry" \notin W.bad
NoFinalizedError == ~W.finErr
\* The query is sent at most once, and once more for each retry it was granted.
DeliveredOnce == W.sent <= 1 + W.granted
\* A failure that can be retried, with budget left, is not given up.
RetriesSpent == ~(I.finalized /\ I.err = "retryable" /\ I.budget > 0)
\* The query has at most one sql.active_record event.
OneEvent == W.buffer + W.published <= 1
\* A reader that has read the result has given the event to the subscribers.
EventReachesSubscribers ==
  (W.read /\ pc["e"] = "done" /\ pc["r"] \in {"r_choose", "r_fin", "r_wl", "done"} /\ W.opened > 0)
    => W.published >= 1 /\ W.buffer = 0
\* A query that cancel has cancelled, or with design 5 the end of its session,
\* was not sent, and is not sent later.
CanceledNeverSent == ~(W.cancelled /\ W.sent > 0)
\* Nothing calls the intent's adapter while @adapter is nil, as it is from
\* async_schedule! until somebody runs the query.
AdapterNotNil == ~W.nil
\* The executor holds the intent's mutex and waits for the connection's lock,
\* the reader holds that lock and waits for the mutex.
WantsLock(t) == \/ pc[t] \in {"rq_lock", "mat_lock", "e_lk"}
                \/ pc[t] = "pr_settle" /\ I.err # "none" /\ ~I.avail
                \/ pc[t] = "fl_set" /\ L[t].xarg /\ I.err # "none" /\ ~I.avail
NoLockCycle == ~(/\ I.mutex = "e" /\ WantsLock("e") /\ Pinned /\ K.h = "r"
                 /\ pc["r"] = "r_mx")
\* The executor sends nothing on the reader's connection inside the reader's
\* transaction block.
NotInTransaction == ~W.txSend
\* When every thread is done nothing is held, and a query that was read has
\* its log finished.
NothingLeased ==
  AllDone => /\ lease["e"] = None /\ I.mutex = None /\ S.rd = {} /\ K.h = None /\ K.mon = None
             /\ lease["r"] = (IF ReaderLeases THEN Home ELSE None)
             /\ \A c \in Conns : owner[c] \in (IF c = Home /\ (Pinned \/ ReaderLeases) THEN {"r"} ELSE {None, "o"})
             /\ W.read => (I.handle = "none" /\ \A c \in Conns : ~unfin[c])
\* Once Session#finalize(true) has returned, the executor is not running the
\* query: it may only take the read lock, find the session over and leave.
SessionQuiet == (SessionWaits /\ pc["r"] = "done") => pc["e"] \in {"idle", "e_p1", "e_rd", "e_p2", "e_rdrel", "done"}
ReaderReturns == <>(pc["r"] = "done")
\* Every thread gets to its end: no thread waits for ever for a lock.
AllReturn == <>AllDone
=============================================================================
