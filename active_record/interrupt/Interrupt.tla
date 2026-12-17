----------------------------- MODULE Interrupt -----------------------------
(* A query that an exception which is not a StandardError abandons, in
   ActiveRecord::ConnectionAdapters::AbstractAdapter, PostgreSQLAdapter
   and ConnectionPool as of rails/rails 7e7389cdaaad, with
   the server's side of each connection: a backend that goes on running the
   statement, in its transaction and with its lock, until the statement
   ends or is cancelled.
   rails/rails#60066 is the bug, and rails/rails#60105, merged as
   bd1d29a32690, the fix this model was used to check, with
   rails/rails#60545, #60561, #60562, #60564, #60594 and #60598, merged as
   599c887858bc, 2a215b2ee499, 96a9114192cb, d02ce181e085, c1c937c7c141 and
   8b2071180a6a.
   rails/rails#60593 and #60597, merged as bc6dccadaa84 and a42d5fc731f7,
   are findings of Adapter.tla, and switches here (Fix60593, Fix60597).
   rails/rails#59172, merged as bf7957a6acc4, is the pool's part of it
   (FixStall), and Pool.tla has the rest. It also checks the cancel #60105
   had at 6ad658931228 and left out. README.md maps actions to methods.
   Masks.tla checks the assumption of Interrupt and Deferred below: a
   synchronize inside throw_away! respects the enclosing :never. It replays
   #60644, #60654 and #60674 separately from the server. This graph keeps
   the reconnect cleanup before #60674; it has no lock steps or application
   masks.

   Pool.tla has no adapter and Adapter.tla has one thread and no server, so
   neither can say "the server still runs it". This module has a little of
   each: a pool that is a set of connections with an owner each, the
   adapter's flags and transactions, and the backends.

   One step is one round trip's half (a statement sent, its result read), a
   cancel request, a connect, or the Ruby between two of them that sets a
   flag another step reads. An interrupt (Timeout.timeout, Thread#raise, a
   fiber scheduler's cancel) or Thread#kill may arrive before any step of a
   client. The call stack is explicit, as in Adapter.tla, and `Unwind` does
   for each frame what its rescue and ensure clauses do.

   The code:
   Mysql      the adapter is Mysql2Adapter or TrilogyAdapter as the request
              describes them: active? is false at once on a connection with
              a statement in flight, a statement sent on it raises, nothing
              drains it and nothing cancels
   Fix60105   #60105: PostgreSQLAdapter#active? is false while libpq has a
              command in progress (PQTRANS_ACTIVE), and skip_verification?
              is false then when the connection can be restored
   Cancel     cancel_query before `reset` in reconnect and first thing in
              disconnect! ("both"), as #60105 had it in a7181fafe072, which
              did not merge.
              "reconnect" has only the first, "none" neither, and "skipped"
              none in a rollback either, as with libpq >= 18 and pg < 1.6
   CancelBounded  cancel_query is PG::CancelConnection with a deadline (pg >=
              1.6 and libpq >= 17): it gives up on a server that does not
              answer, and the statement runs on. FALSE: the blocking
              PG::Connection#cancel, which waits for the server
   CancelLate a bounded cancel may also give up on a server that answers,
              but not within the deadline
   Six changes this model was used to design, all merged: #60105 has A, B
   and D, #60545 is C, #60562 is E, #60564 is F, and #60561 widens B:
   FixA       rollback_savepoint_transaction cancels the statement in flight
              and reads its result before it asks active?
   FixB       the COMMIT of a transaction that sent statements is never sent
              after a reconnect: reconnect_can_restore_state? is false for
              it. "dirty" is what #60105 merged: for a transaction that is
              dirty?. An interrupt can keep one that sent a statement
              clean, so #60561 made it "in_flight": for a dirty one, and
              for a materialized one while the adapter's
              query_in_progress? is true, which only PostgreSQLAdapter
              says
   FixC       a RealTransaction whose BEGIN was sent is committed or rolled
              back, whether or not @materialized was set
   FixD       ConnectionPool#reap calls disconnect! on the connection it
              removes because active? was false
   FixE       a reconnect!(restore_transactions: true) that fails leaves the
              TransactionManager it found: keep_transactions_on_failure, a
              rescue Exception around attempt_configure_connection, puts it
              back and sets @needs_reconnect, since its transactions may say
              materialized of a socket that has none. "masked" is what
              #60562 merged: interrupts are deferred outside the
              attempt_configure_connection block, so while the rescue runs
              (Thread.handle_interrupt), and only for
              restore_transactions: true. "unmasked" has no mask
   FixF       a connection that a transaction block threw away is not
              connected again: throw_away! marks the adapter, and
              reconnect! raises ConnectionNotEstablished for one that is
              marked. "masked" is what #60564 merged: pool.remove, the mark
              and disconnect! with interrupts deferred until all three are
              done (Thread.handle_interrupt). It leaves the pinned
              connection and one with a NullPool unmarked, and the model
              has neither;
              "thrown" is the same without the mask, and "closed" is
              disconnect!, pool.remove, the mark without it.
              "invalidate" has no mark: the block invalidates the
              transactions around it, so that their rollback sends nothing
   FixG       the outer ensure of within_new_transaction, which throws away
              a connection whose transaction is not completed, runs with
              interrupts deferred. "masked" is what #60594 merged alone:
              Thread.handle_interrupt(Object => :never) is its first
              statement, around the test, throw_away! and incomplete!, so
              no method is called in the ensure before the mask begins.
              "popped" is main, with what #60598 merged on top of it: the
              ensure also takes the block's transaction off the @stack,
              where an interrupt outside the block's rescue left it, so
              that the block around it does not commit it in place of its
              own. "exception" masks Exception, which does not hold back
              Thread#kill; "none" is the code before #60594, where the mask
              begins inside throw_away!, two method calls later
   Fix60593   #60593: materialize_transactions calls verify! first when a
              transaction on the stack is restoring, which a reconnect that
              failed inside its restore leaves. The finding, a BEGIN sent
              twice, is Adapter.tla's: no property here sees it
   Fix60597   #60597: commit_transaction calls verify before it pops a
              transaction that is materialized, while no query is in
              progress, so that a reconnect restores that transaction too
              and its COMMIT or RELEASE SAVEPOINT goes to a connection that
              has it

   The environment:
   Rescues    the exceptions the application may rescue inside a transaction
              block and carry on from: "int" the interrupt, "err" a
              StandardError, and with "lost" also the one of a reconnect
              that failed and called disconnect!, which replaces the
              TransactionManager, and with "thrown" the one of an inner
              block whose rollback raised, which threw the connection away
   Kills      Thread#kill may arrive too: ensure clauses run, rescue
              Exception does not
   Outside    an interrupt or kill may also arrive in within_new_transaction
              outside its rescue: as begin_transaction is called, and once
              the block returned, before commit_transaction is called.
              FALSE in the configurations of the cancel #60105 left out,
              which are as they were checked
   MaxInt     how many interrupts and kills, MaxKill how many backends the
              server may terminate (pg_terminate_backend, a restart)
   FixStall   rails/rails#59172, merged as bf7957a6acc4: @maintaining maps each
              connection under maintenance to the time it started, one that
              has run for checkout_timeout no longer counts, and a wait
              behind maintenance that runs out goes on to
              try_to_checkout_new_connection instead of raising
   Stalls     the server may stop answering new connections and cancel
              requests, as behind a blackholed route (rails/rails#58990),
              and stays so
   Idlers     the clients that check a connection out and in and send
              nothing, to keep two clients small
   ReaperOps  what the reaper does: "preconnect", "keepalive", "reap",
              "flush"
   Shapes     what a request is: "plain" one statement, a write or a read,
              retryable or not, "read" one read that is not, "tx" a transaction
              block with a statement, then maybe a block with requires_new
              and a statement, then maybe another statement, "reconnect"
              the application's own reconnect! (restore_transactions:
              false) and then one statement
   Backends   the ids the server has for backends; one that ended is used
              again *)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS Clients, Idlers, Reaper, Conns, None, Backends,
          Mysql, Fix60105, Cancel, CancelBounded, CancelLate, FixA, FixB, FixC, FixD, FixE, FixF, FixG,
          Rescues, Kills, Outside, MaxInt, MaxKill, Stalls, ReaperOps, Shapes, FixStall, Fix60593,
          Fix60597

VARIABLES pool,      \* @connections
          owner,     \* AbstractAdapter#owner of each connection, or None
          maint,     \* @maintaining: "no" for a connection that is not in it,
                     \* "fresh" while `now - started_at < checkout_timeout`,
                     \* "stalled" after (FixStall)
          ad,        \* each adapter: sock its @raw_connection (0 nil, or the
                     \* backend it reaches), pend libpq has a command in
                     \* progress, @verified, recent (@last_activity within
                     \* verify_timeout), @needs_reconnect, txs the
                     \* transactions of the block's TransactionManager,
                     \* detached (@transaction_manager is a new, empty one),
                     \* @configuring_connection, thrown (FixF: throw_away!
                     \* marked it)
          be,        \* each backend of the server
          committed, \* the writes the server committed
          stalled,   \* the server answers no new connection
          th,        \* each thread
          nint, nkill,
          stray,     \* a statement sent outside any transaction block ran in
                     \* a transaction the server had open
          autoc,     \* a statement sent inside a transaction block ran
                     \* outside any transaction
          leaked,    \* a connection was dropped with its socket open, to a
                     \* backend that had not ended
          elsewhere  \* the COMMIT of a transaction that sent statements went to a
                     \* backend that has no transaction

vars == <<pool, owner, maint, ad, be, committed, stalled, th, nint, nkill, stray, autoc, leaked, elsewhere>>
poolv == <<pool, owner, maint>>
env == <<stalled, nint, nkill>>
hist == <<stray, autoc, leaked, elsewhere>>

Threads == Clients \cup {Reaper}
NoTok == <<>>
Toks(t) == {<<t, n>> : n \in 0..3}

Fresh == [sock |-> 0, pend |-> FALSE, verified |-> FALSE, recent |-> FALSE, needs |-> FALSE,
          txs |-> <<>>, detached |-> FALSE, configuring |-> FALSE, thrown |-> FALSE]
\* a transaction: @materialized, dirty?, on the @stack, its BEGIN was sent,
\* @restoring, its state is invalidated, and (history) a statement of the
\* application was sent in it, which dirty? misses when an interrupt arrives
\* inside the rescue that dirties
NewTx == [mat |-> FALSE, dirty |-> FALSE, on |-> TRUE, begun |-> FALSE, restoring |-> FALSE, inval |-> FALSE,
          used |-> FALSE]
\* a backend: st is "free" (none yet), "idle", "run" or "gone"; att its client
\* still has the socket; kind and tok the statement it runs; res its result;
\* tx, failed and sp its transaction, whether it is aborted and has the
\* savepoint; wOut and wIn the writes before and after the savepoint; lock the
\* row every write takes
Free == [st |-> "free", att |-> FALSE, kind |-> "", tok |-> NoTok, res |-> "ok", tx |-> FALSE,
         failed |-> FALSE, sp |-> FALSE, wOut |-> {}, wIn |-> {}, lock |-> FALSE]
Gone == [Free EXCEPT !.st = "gone"]
F(m) == [m |-> m, pc |-> "start", kind |-> "", mt |-> FALSE, ar |-> FALSE, tok |-> NoTok,
         restore |-> FALSE, old |-> FALSE, saved |-> FALSE, i |-> 0, exc |-> "none", tmd |-> FALSE]
\* exc: the exception a rescue clause holds while it calls disconnect!; tmd:
\* the TransactionManager a reconnect! found was a detached one
\* kind: "w" a write and "r" a read of the application, "begin", "sp"
\* (SAVEPOINT), "rbsp" (ROLLBACK TO SAVEPOINT), "relsp", "commit", "rollback",
\* "cfg" (configure_connection) and "ping"; mt and ar are
\* materialize_transactions and allow_retry
D == [F("disc") EXCEPT !.pc = "cancel"]
Q(kind, tok, mt, ar) == [F("q") EXCEPT !.kind = kind, !.tok = tok, !.mt = mt, !.ar = ar]

Init == /\ pool = {} /\ owner = [c \in Conns |-> None] /\ maint = [c \in Conns |-> "no"]
        /\ ad = [c \in Conns |-> Fresh]
        /\ be = [b \in Backends |-> Free]
        /\ committed = {} /\ stalled = FALSE
        /\ th = [t \in Threads |-> [pc |-> "idle", c |-> None, stk |-> <<>>, exc |-> "none",
                                    pexc |-> "none", ret |-> FALSE, alive |-> TRUE, dying |-> FALSE,
                                    acked |-> {}, undone |-> {}, csent |-> FALSE, sawErr |-> FALSE]]
        /\ nint = 0 /\ nkill = 0 /\ stray = FALSE /\ autoc = FALSE /\ leaked = FALSE /\ elsewhere = FALSE

\* --- the stack ---------------------------------------------------------------
Stk(t) == th[t].stk
Top(t) == Stk(t)[Len(Stk(t))]
Running(t) == Stk(t) # <<>> /\ th[t].exc = "none"
At(t, m, p) == Running(t) /\ Top(t).m = m /\ Top(t).pc = p
App(t, p) == Stk(t) = <<>> /\ th[t].exc = "none" /\ th[t].pc = p
SetTop(t, f) == [Stk(t) EXCEPT ![Len(Stk(t))] = f]
Push(t, f, g) == Append(SetTop(t, f), g)
Pop(t) == SubSeq(Stk(t), 1, Len(Stk(t)) - 1)
Goto(t, p) == SetTop(t, [Top(t) EXCEPT !.pc = p])
Call(t, p, g) == Push(t, [Top(t) EXCEPT !.pc = p], g)

\* --- the server --------------------------------------------------------------
Busy(b) == b # 0 /\ be[b].st = "run"
\* the client closes the socket, or resets it: a backend between statements
\* ends at once and rolls back, one that runs a statement goes on
Drop(bes, b) == IF b = 0 \/ bes[b].st \notin {"idle", "run"} THEN bes
                ELSE IF bes[b].st = "run" THEN [bes EXCEPT ![b].att = FALSE]
                ELSE [bes EXCEPT ![b] = Gone]
\* a cancel request reaches the backend: the statement it runs ends with an
\* error, which aborts its transaction. One step with the request: left out
\* is the statement that ends first
Cancelled(bes, b) ==
  IF b = 0 \/ bes[b].st # "run" THEN bes
  ELSE IF ~bes[b].att THEN [bes EXCEPT ![b] = Gone]
  ELSE [bes EXCEPT ![b].st = "idle", ![b].res = "error", ![b].failed = bes[b].tx,
                   ![b].lock = bes[b].tx /\ bes[b].lock]

\* a write takes the row's lock, and keeps it to the end of its transaction
ServerLock(b) ==
  /\ be[b].st = "run" /\ be[b].kind = "w" /\ ~be[b].lock /\ ~(be[b].tx /\ be[b].failed)
  /\ \A o \in Backends : ~be[o].lock
  /\ be' = [be EXCEPT ![b].lock = TRUE]
  /\ UNCHANGED <<poolv, ad, committed, th, env, hist>>

\* the statement ends. A backend whose client is gone commits it, when it ran
\* outside a transaction, and ends
ServerFinish(b) ==
  /\ be[b].st = "run"
  /\ LET r == be[b]
         bad == CASE r.kind \in {"w", "r", "cfg"} -> r.tx /\ r.failed
                  [] r.kind = "sp" -> ~r.tx \/ r.failed
                  [] r.kind = "rbsp" -> ~r.tx \/ ~r.sp
                  [] r.kind = "relsp" -> ~r.tx \/ ~r.sp \/ r.failed
                  [] OTHER -> FALSE
         done == [r EXCEPT !.st = "idle", !.res = IF bad THEN "error" ELSE "ok"]
         eff == IF bad THEN [done EXCEPT !.failed = r.tx]
                ELSE CASE r.kind = "w" ->
                            IF ~r.tx THEN [done EXCEPT !.lock = FALSE]
                            ELSE IF r.sp THEN [done EXCEPT !.wIn = @ \cup {r.tok}]
                            ELSE [done EXCEPT !.wOut = @ \cup {r.tok}]
                       [] r.kind = "begin" -> [done EXCEPT !.tx = TRUE]
                       [] r.kind = "sp" -> [done EXCEPT !.sp = TRUE]
                       [] r.kind = "rbsp" -> [done EXCEPT !.wIn = {}, !.failed = FALSE]
                       [] r.kind = "relsp" -> [done EXCEPT !.wOut = @ \cup r.wIn, !.wIn = {}, !.sp = FALSE]
                       \* the COMMIT of an aborted transaction rolls it back, and is no error
                       [] r.kind \in {"commit", "rollback"} ->
                            [done EXCEPT !.tx = FALSE, !.failed = FALSE, !.sp = FALSE,
                                         !.wOut = {}, !.wIn = {}, !.lock = FALSE]
                       [] OTHER -> done
     IN /\ r.kind = "w" => r.lock \/ (r.tx /\ r.failed)
        /\ be' = [be EXCEPT ![b] = IF r.att THEN eff ELSE Gone]
        /\ committed' = committed \cup
             (IF ~bad /\ r.kind = "w" /\ ~r.tx THEN {r.tok}
              ELSE IF r.kind = "commit" /\ r.tx /\ ~r.failed THEN r.wOut \cup r.wIn ELSE {})
  /\ UNCHANGED <<poolv, ad, th, env, hist>>

\* the server terminates a backend; its client finds out at its next round trip
ServerKill(b) ==
  /\ nkill < MaxKill /\ be[b].st \in {"idle", "run"} /\ be[b].att
  /\ be' = [be EXCEPT ![b] = Gone] /\ nkill' = nkill + 1
  /\ UNCHANGED <<poolv, ad, committed, th, stalled, nint, hist>>

Stall == /\ Stalls /\ ~stalled /\ stalled' = TRUE
         /\ UNCHANGED <<poolv, ad, be, committed, th, nint, nkill, hist>>

\* --- the adapter -------------------------------------------------------------
C(t) == th[t].c
OnStack(a) == {i \in 1..Len(a.txs) : a.txs[i].on}
Unmat(a) == IF a.detached THEN {} ELSE {i \in OnStack(a) : ~a.txs[i].mat}
Least(S) == CHOOSE i \in S : \A j \in S : i <= j
\* TransactionManager#restorable? of @transaction_manager
Restorable(a) == a.detached \/ \A i \in OnStack(a) : ~a.txs[i].dirty
\* reconnect_can_restore_state?, for the query f
\* FixB: @committing_dirty is a flag of the TransactionManager that commits,
\* which the adapter asks only while it is its own
Committing(a) == CASE FixB = "dirty" -> a.txs[1].dirty
                   [] FixB = "in_flight" -> a.txs[1].dirty \/ (a.txs[1].mat /\ a.pend /\ ~Mysql)
                   [] OTHER -> FALSE
CanRestore(a, f) == ~a.configuring /\ Restorable(a) /\ ~(~a.detached /\ f.kind = "commit" /\ Committing(a))
Skip(a, f) ==
  IF Fix60105 /\ ~Mysql /\ CanRestore(a, f) /\ a.pend THEN FALSE
  ELSE \/ a.verified /\ a.sock # 0 /\ ~a.needs
       \/ ~a.needs /\ a.sock # 0 /\ a.recent
       \/ IF CanRestore(a, f) THEN ~a.needs /\ f.ar ELSE TRUE
\* dirty_current_transaction
Dirtied(a) == IF a.detached \/ OnStack(a) = {} THEN a.txs
              ELSE LET S == OnStack(a)  m == CHOOSE i \in S : \A j \in S : j <= i
                   IN [a.txs EXCEPT ![m].dirty = TRUE]
\* downgrade_connection_after_error
Downgraded(a, needs) == [a EXCEPT !.verified = FALSE, !.recent = FALSE, !.needs = @ \/ needs]

\* with_raw_connection, or execute_intent: materialize_transactions. Since
\* #60593 it calls verify! first when a transaction is restoring; what that
\* raises leaves the query
QStart(t) ==
  /\ At(t, "q", "start")
  /\ LET a == ad[C(t)]  unmat == Top(t).mt /\ Unmat(a) # {}
     IN th' = [th EXCEPT ![t].stk = IF unmat /\ Fix60593 /\ \E i \in OnStack(a) : a.txs[i].restoring
                                      THEN Call(t, "start2", F("verify"))
                                    ELSE IF unmat THEN Call(t, "ready", F("mat")) ELSE Goto(t, "ready")]
  /\ UNCHANGED <<poolv, ad, be, committed, env, hist>>

\* ... and then each materialize! that is still to do
QStart2(t) ==
  /\ At(t, "q", "start2")
  /\ th' = [th EXCEPT ![t].stk = IF Unmat(ad[C(t)]) # {} THEN Call(t, "ready", F("mat")) ELSE Goto(t, "ready")]
  /\ UNCHANGED <<poolv, ad, be, committed, env, hist>>

\* ensure_connection_ready: connect! if !connected? && reconnect_can_restore_state?
QReady ==
  \E t \in Threads :
    /\ At(t, "q", "ready")
    /\ th' = [th EXCEPT ![t].stk = IF ad[C(t)].sock = 0 /\ CanRestore(ad[C(t)], Top(t))
                                     THEN Call(t, "ready2", F("verify")) ELSE Goto(t, "ready2")]
    /\ UNCHANGED <<poolv, ad, be, committed, env, hist>>

\* ... and verify! unless skip_verification?. ensure_connection_ready is
\* outside perform_sync_attempt: what verify! raises is not rescued there
QReady2 ==
  \E t \in Threads :
    /\ At(t, "q", "ready2")
    /\ th' = [th EXCEPT ![t].stk = IF Skip(ad[C(t)], Top(t)) THEN Goto(t, "send")
                                   ELSE Call(t, "verified", F("verify"))]
    /\ UNCHANGED <<poolv, ad, be, committed, env, hist>>

\* a StandardError leaves the query: downgrade_connection_after_error, no
\* retry (connection_retries is left out), and the ensure dirties
QRaise(t, a, needs) ==
  /\ ad' = [ad EXCEPT ![C(t)] = [Downgraded(a, needs) EXCEPT !.txs = IF Top(t).mt THEN Dirtied(a) ELSE a.txs]]
  /\ th' = [th EXCEPT ![t].stk = Pop(t), ![t].exc = "err"]

\* verify! returned: into perform_sync_attempt
QVerified ==
  \E t \in Threads :
    /\ At(t, "q", "verified")
    /\ th' = [th EXCEPT ![t].stk = Goto(t, "send")]
    /\ UNCHANGED <<poolv, ad, be, committed, env, hist>>

\* perform_query: discard_results, which waits for the command in progress
\* (PQgetResult), then send_query
QSend ==
  \E t \in Threads :
    /\ At(t, "q", "send")
    /\ LET c == C(t)  a == ad[c]  f == Top(t)  s == a.sock
           inBlock == \E i \in 1..Len(a.txs) : a.txs[i].on
       IN /\ ~(~Mysql /\ a.pend /\ Busy(s))
          /\ IF s = 0 THEN QRaise(t, a, TRUE) /\ UNCHANGED <<be, hist>>
             ELSE IF be[s].st = "gone" THEN QRaise(t, [a EXCEPT !.pend = FALSE], TRUE) /\ UNCHANGED <<be, hist>>
             ELSE IF Mysql /\ a.pend THEN QRaise(t, a, FALSE) /\ UNCHANGED <<be, hist>>
             ELSE /\ be' = [be EXCEPT ![s].st = "run", ![s].kind = f.kind, ![s].tok = f.tok]
                  /\ ad' = [ad EXCEPT ![c].pend = TRUE,
                                      ![c].txs = IF f.kind \in {"w", "r"} /\ a.txs # <<>> /\ ~a.detached
                                                   THEN [a.txs EXCEPT ![1].used = TRUE] ELSE a.txs]
                  /\ th' = [th EXCEPT ![t].stk = Goto(t, "wait"), ![t].csent = @ \/ f.kind = "commit"]
                  /\ stray' = (stray \/ (f.kind \in {"w", "r"} /\ ~inBlock /\ ~a.detached /\ be[s].tx))
                  /\ autoc' = (autoc \/ (f.kind = "w" /\ inBlock /\ ~be[s].tx))
                  /\ elsewhere' = (elsewhere \/ (f.kind = "commit" /\ a.txs[1].used /\ ~be[s].tx))
                  /\ UNCHANGED leaked
    /\ UNCHANGED <<poolv, committed, env>>

\* get_result, verified!, and the ensure: dirty_current_transaction
QWait ==
  \E t \in Threads :
    /\ At(t, "q", "wait")
    /\ LET c == C(t)  a == [ad[c] EXCEPT !.pend = FALSE]  f == Top(t)  s == a.sock
       IN /\ ~Busy(s)
          /\ IF be[s].st = "gone" THEN QRaise(t, a, TRUE)
             ELSE IF be[s].res = "error" THEN QRaise(t, a, FALSE)
             ELSE /\ ad' = [ad EXCEPT ![c] = [a EXCEPT !.verified = TRUE, !.recent = TRUE,
                                                      !.txs = IF f.mt THEN Dirtied(a) ELSE a.txs]]
                  /\ th' = [th EXCEPT ![t].stk = Pop(t),
                                      ![t].acked = IF f.kind = "w" THEN @ \cup {f.tok} ELSE @]
    /\ UNCHANGED <<poolv, be, committed, env, hist>>

\* the rescue Exception of perform_sync_attempt goes on:
\* dirty_current_transaction, and raise. An interrupt before it leaves the
\* transaction clean
QRescued ==
  \E t \in Threads :
    /\ At(t, "q", "rescued")
    /\ ad' = [ad EXCEPT ![C(t)].txs = IF Top(t).mt THEN Dirtied(ad[C(t)]) ELSE @]
    /\ th' = [th EXCEPT ![t].stk = Pop(t), ![t].exc = Top(t).exc]
    /\ UNCHANGED <<poolv, be, committed, env, hist>>

\* materialize_transactions: materialize! each, BEGIN or SAVEPOINT ...
MLoop ==
  \E t \in Threads :
    /\ At(t, "mat", "start")
    /\ LET c == C(t)  U == Unmat(ad[c])  i == Least(U)
       IN IF U = {} THEN th' = [th EXCEPT ![t].stk = Pop(t)] /\ UNCHANGED ad
          ELSE /\ ad' = [ad EXCEPT ![c].txs[i].begun = TRUE]
               /\ th' = [th EXCEPT ![t].stk = Push(t, [Top(t) EXCEPT !.pc = "set", !.i = i],
                                                   Q(IF i = 1 THEN "begin" ELSE "sp", NoTok, FALSE, i = 1))]
    /\ UNCHANGED <<poolv, be, committed, env, hist>>

\* ... and then @materialized = true
MSet ==
  \E t \in Threads :
    /\ At(t, "mat", "set")
    /\ ad' = [ad EXCEPT ![C(t)].txs[Top(t).i].mat = TRUE]
    /\ th' = [th EXCEPT ![t].stk = Goto(t, "start")]
    /\ UNCHANGED <<poolv, be, committed, env, hist>>

\* active?: false without a connection and, with #60105 or on MySQL, with a
\* command in progress; otherwise `query ";"`, which waits for that command
Active ==
  \E t \in Threads :
    /\ At(t, "active", "start")
    /\ LET c == C(t)  a == ad[c]  s == a.sock
           no == th' = [th EXCEPT ![t].stk = Pop(t), ![t].ret = FALSE]
       IN IF s = 0 \/ ((Fix60105 \/ Mysql) /\ a.pend) THEN no /\ UNCHANGED <<ad, be>>
          ELSE /\ ~Busy(s)
               /\ IF be[s].st = "gone" THEN no /\ ad' = [ad EXCEPT ![c].pend = FALSE] /\ UNCHANGED be
                  ELSE /\ be' = [be EXCEPT ![s].st = "run", ![s].kind = "ping", ![s].tok = NoTok]
                       /\ ad' = [ad EXCEPT ![c].pend = TRUE]
                       /\ th' = [th EXCEPT ![t].stk = Goto(t, "pong")]
    /\ UNCHANGED <<poolv, committed, env, hist>>

Pong ==
  \E t \in Threads :
    /\ At(t, "active", "pong")
    /\ LET c == C(t)  s == ad[c].sock
       IN /\ ~Busy(s)
          /\ IF be[s].st = "gone"
               THEN /\ ad' = [ad EXCEPT ![c].pend = FALSE]
                    /\ th' = [th EXCEPT ![t].stk = Pop(t), ![t].ret = FALSE]
               ELSE /\ ad' = [ad EXCEPT ![c].pend = FALSE, ![c].verified = TRUE, ![c].recent = TRUE]
                    /\ th' = [th EXCEPT ![t].stk = Pop(t), ![t].ret = TRUE]
    /\ UNCHANGED <<poolv, be, committed, env, hist>>

\* verify!, which connect! is
VStart ==
  \E t \in Threads :
    /\ At(t, "verify", "start")
    /\ th' = [th EXCEPT ![t].stk = IF ad[C(t)].needs THEN Call(t, "end", [F("reconnect") EXCEPT !.restore = TRUE])
                                   ELSE Call(t, "chk", F("active"))]
    /\ UNCHANGED <<poolv, ad, be, committed, env, hist>>

VCheck ==
  \E t \in Threads :
    /\ At(t, "verify", "chk")
    /\ th' = [th EXCEPT ![t].stk = IF th[t].ret THEN Goto(t, "end")
                                   ELSE Call(t, "end", [F("reconnect") EXCEPT !.restore = TRUE])]
    /\ UNCHANGED <<poolv, ad, be, committed, env, hist>>

VEnd ==
  \E t \in Threads :
    /\ At(t, "verify", "end")
    /\ ad' = [ad EXCEPT ![C(t)].verified = TRUE, ![C(t)].recent = TRUE]
    /\ th' = [th EXCEPT ![t].stk = Pop(t)]
    /\ UNCHANGED <<poolv, be, committed, env, hist>>

\* reconnect!: since #60351 it raises when it cannot restore the transactions
RStart ==
  \E t \in Threads :
    /\ At(t, "reconnect", "start")
    /\ LET c == C(t)  a == ad[c]
       IN IF a.thrown
            \* FixF: ConnectionNotEstablished, which a rollback takes for done
            THEN th' = [th EXCEPT ![t].stk = Pop(t), ![t].exc = "err"] /\ UNCHANGED ad
            ELSE IF Top(t).restore /\ ~Restorable(a)
            THEN /\ ad' = [ad EXCEPT ![c].verified = FALSE]
                 /\ th' = [th EXCEPT ![t].stk = Pop(t), ![t].exc = "err"]
            \* FixE: transactions = @transaction_manager, and into the
            \* :immediate block of keep_transactions_on_failure
            ELSE IF FixE # "none" /\ Top(t).restore
            THEN /\ th' = [th EXCEPT ![t].stk = SetTop(t, [Top(t) EXCEPT !.pc = "keep", !.tmd = a.detached])]
                 /\ UNCHANGED ad
            \* attempt_configure_connection: @configuring_connection = true
            ELSE /\ ad' = [ad EXCEPT ![c].configuring = TRUE]
                 /\ th' = [th EXCEPT ![t].stk = SetTop(t, [Top(t) EXCEPT !.pc = "cancel", !.saved = a.configuring,
                                                                         !.tmd = a.detached])]
    /\ UNCHANGED <<poolv, be, committed, env, hist>>

\* FixE: attempt_configure_connection, inside the :immediate block, where a
\* deferred interrupt is raised before it begins
RKeep ==
  \E t \in Threads :
    /\ At(t, "reconnect", "keep")
    /\ ad' = [ad EXCEPT ![C(t)].configuring = TRUE]
    /\ th' = [th EXCEPT ![t].stk = SetTop(t, [Top(t) EXCEPT !.pc = "cancel", !.saved = ad[C(t)].configuring])]
    /\ UNCHANGED <<poolv, be, committed, env, hist>>

\* cancel_query if query_in_progress?: a connection of its own to the
\* server. It reaches the backend, or with a deadline it gives up
Cancels(m) == Cancel = "both" \/ (Cancel = "reconnect" /\ m = "reconnect")
GivesUp == CancelBounded /\ (stalled \/ CancelLate)
CancelStep(t, m, next) ==
  /\ At(t, m, "cancel")
  /\ LET a == ad[C(t)]
     IN IF Cancels(m) /\ a.sock # 0 /\ a.pend
          THEN \/ ~stalled /\ be' = Cancelled(be, a.sock)
               \/ GivesUp /\ UNCHANGED be
          ELSE UNCHANGED be
  /\ th' = [th EXCEPT ![t].stk = Goto(t, next)]
  /\ UNCHANGED <<poolv, ad, committed, env, hist>>

\* `reconnect`: PG::Connection#reset, or close and connect, drops the socket
\* and gets a new backend; then reset_transaction sets the transactions aside
RReset ==
  \E t \in Threads, b \in Backends :
    /\ At(t, "reconnect", "reset")
    /\ ~stalled
    /\ LET c == C(t)  a == ad[c]  bes == Drop(be, a.sock)
           keep == Top(t).restore /\ ~a.detached /\ Restorable(a) /\ a.txs # <<>>
       IN /\ bes[b].st \in {"free", "gone"}
          /\ \A o \in Backends : bes[o].st \in {"free", "gone"} => b <= o
          /\ be' = [bes EXCEPT ![b] = [Free EXCEPT !.st = "idle", !.att = TRUE]]
          /\ ad' = [ad EXCEPT ![c] = [a EXCEPT !.sock = b, !.pend = FALSE, !.needs = FALSE, !.verified = TRUE,
                                               !.recent = TRUE, !.detached = a.txs # <<>>]]
          /\ th' = [th EXCEPT ![t].stk = SetTop(t, [Top(t) EXCEPT !.pc = "cfg", !.old = keep])]
    /\ UNCHANGED <<poolv, committed, env, hist>>

\* configure_connection sends a query
RConfigure ==
  \E t \in Threads :
    /\ At(t, "reconnect", "cfg")
    /\ th' = [th EXCEPT ![t].stk = Call(t, "cfgd", Q("cfg", NoTok, FALSE, FALSE))]
    /\ UNCHANGED <<poolv, ad, be, committed, env, hist>>

\* the block of reset_transaction returned: from here its rescue Exception,
\* which puts back the transactions it set aside, is behind
RConfigured ==
  \E t \in Threads :
    /\ At(t, "reconnect", "cfgd")
    /\ th' = [th EXCEPT ![t].stk = Goto(t, "restore")]
    /\ UNCHANGED <<poolv, ad, be, committed, env, hist>>

\* the end of reset_transaction: @transaction_manager = old_state, and
\* restore_transactions sends each BEGIN and SAVEPOINT again
RRestore ==
  \E t \in Threads :
    /\ At(t, "reconnect", "restore")
    /\ IF Top(t).old
         THEN /\ ad' = [ad EXCEPT ![C(t)].detached = FALSE]
              /\ th' = [th EXCEPT ![t].stk = SetTop(t, [Top(t) EXCEPT !.pc = "rloop", !.i = 1])]
         ELSE /\ th' = [th EXCEPT ![t].stk = Goto(t, "finish")] /\ UNCHANGED ad
    /\ UNCHANGED <<poolv, be, committed, env, hist>>

RLoop ==
  \E t \in Threads :
    /\ At(t, "reconnect", "rloop")
    /\ LET c == C(t)  a == ad[c]  i == Top(t).i
       IN IF i > Len(a.txs) THEN th' = [th EXCEPT ![t].stk = Goto(t, "finish")] /\ UNCHANGED ad
          ELSE IF a.txs[i].on /\ (a.txs[i].mat \/ a.txs[i].restoring)
            THEN /\ ad' = [ad EXCEPT ![c].txs[i].mat = FALSE, ![c].txs[i].restoring = TRUE]
                 /\ th' = [th EXCEPT ![t].stk = Call(t, "rset", Q(IF i = 1 THEN "begin" ELSE "sp", NoTok, FALSE, i = 1))]
            ELSE th' = [th EXCEPT ![t].stk = SetTop(t, [Top(t) EXCEPT !.i = i + 1])] /\ UNCHANGED ad
    /\ UNCHANGED <<poolv, be, committed, env, hist>>

RSet ==
  \E t \in Threads :
    /\ At(t, "reconnect", "rset")
    /\ ad' = [ad EXCEPT ![C(t)].txs[Top(t).i].mat = TRUE, ![C(t)].txs[Top(t).i].restoring = FALSE]
    /\ th' = [th EXCEPT ![t].stk = SetTop(t, [Top(t) EXCEPT !.pc = "rloop", !.i = @ + 1])]
    /\ UNCHANGED <<poolv, be, committed, env, hist>>

\* The ensure of attempt_configure_connection, and where reconnect! goes
\* from there with the exception e: with FixE to a rescue of its own around
\* it, which is one more step, since an interrupt may arrive before it. A
\* kill runs no rescue.
Leave(t, f, e) ==
  IF FixE # "none" /\ f.restore /\ e \notin {"none", "kill"}
    THEN [th EXCEPT ![t].exc = "none", ![t].stk = SetTop(t, [f EXCEPT !.pc = "ensure", !.exc = e])]
    ELSE [th EXCEPT ![t].exc = e, ![t].stk = Pop(t)]

\* the ensure of attempt_configure_connection; with FixE the :immediate
\* block is still to return (RDone)
RFinish ==
  \E t \in Threads :
    /\ At(t, "reconnect", "finish")
    /\ ad' = [ad EXCEPT ![C(t)].configuring = Top(t).saved]
    /\ th' = [th EXCEPT ![t].stk = IF FixE # "none" /\ Top(t).restore THEN Goto(t, "done") ELSE Pop(t)]
    /\ UNCHANGED <<poolv, be, committed, env, hist>>

RDone ==
  \E t \in Threads :
    /\ At(t, "reconnect", "done")
    /\ th' = [th EXCEPT ![t].stk = Pop(t)]
    /\ UNCHANGED <<poolv, ad, be, committed, env, hist>>

\* the rescue Exception of attempt_configure_connection, once its disconnect!
\* returned: raise, and the ensure
RRescued ==
  \E t \in Threads :
    /\ At(t, "reconnect", "rescue")
    /\ ad' = [ad EXCEPT ![C(t)].configuring = Top(t).saved]
    /\ th' = Leave(t, Top(t), Top(t).exc)
    /\ UNCHANGED <<poolv, be, committed, env, hist>>

\* An interrupt that arrived while they were masked is raised where the mask
\* ends, in place of the exception e that was on its way
Deferred(e) == {<<e, 0>>} \cup (IF nint < MaxInt THEN {<<"int", 1>>} \cup (IF Kills THEN {<<"kill", 1>>} ELSE {}) ELSE {})

\* FixE: @transaction_manager is the one
\* reconnect!(restore_transactions: true) found, and @needs_reconnect
REnsure ==
  \E t \in Threads :
    /\ At(t, "reconnect", "ensure")
    /\ ad' = [ad EXCEPT ![C(t)].detached = Top(t).tmd, ![C(t)].needs = TRUE]
    /\ \E d \in IF FixE = "unmasked" THEN {<<Top(t).exc, 0>>} ELSE Deferred(Top(t).exc) :
         /\ th' = [th EXCEPT ![t].stk = Pop(t), ![t].exc = d[1]]
         /\ nint' = nint + d[2]
    /\ UNCHANGED <<poolv, be, committed, stalled, nkill, hist>>

\* disconnect!: cancel_query (CancelStep), then reset_transaction and the
\* flags, ...
DFlags ==
  \E t \in Threads :
    /\ At(t, "disc", "flags")
    /\ ad' = [ad EXCEPT ![C(t)] = [@ EXCEPT !.verified = FALSE, !.recent = FALSE, !.needs = FALSE,
                                            !.detached = @ \/ ad[C(t)].txs # <<>>]]
    /\ th' = [th EXCEPT ![t].stk = Goto(t, "close")]
    /\ UNCHANGED <<poolv, be, committed, env, hist>>

\* ... then PG::Connection#close
DClose ==
  \E t \in Threads :
    /\ At(t, "disc", "close")
    /\ be' = Drop(be, ad[C(t)].sock)
    /\ ad' = [ad EXCEPT ![C(t)].sock = 0, ![C(t)].pend = FALSE]
    /\ th' = [th EXCEPT ![t].stk = Pop(t)]
    /\ UNCHANGED <<poolv, committed, env, hist>>

\* cancel_any_running_query of PostgreSQL: cancel_query, then wait for the
\* result (PG::Connection#block; the query that follows waits in QSend). The
\* cancel reaches the backend, or it gives up or is skipped and the statement
\* runs to its end
NeedsCancel(a) == ~Mysql /\ a.sock # 0 /\ a.pend /\ Busy(a.sock)
CancelAny(a) ==
  IF ~NeedsCancel(a) THEN UNCHANGED be
  ELSE \/ Cancel # "skipped" /\ ~stalled /\ be' = Cancelled(be, a.sock)
       \/ (Cancel = "skipped" \/ GivesUp) /\ UNCHANGED be

\* SavepointTransaction#rollback: rollback_to_savepoint(name) if active?
RbInStart ==
  \E t \in Threads :
    /\ At(t, "rbin", "start")
    /\ LET a == ad[C(t)]
       IN IF Len(a.txs) = 2 /\ a.txs[2].mat
            THEN IF FixA /\ ~Mysql
                   THEN CancelAny(a) /\ th' = [th EXCEPT ![t].stk = Goto(t, "drain")]
                   ELSE th' = [th EXCEPT ![t].stk = Call(t, "chk", F("active"))] /\ UNCHANGED be
            ELSE th' = [th EXCEPT ![t].stk = Goto(t, "pop")] /\ UNCHANGED be
    /\ UNCHANGED <<poolv, ad, committed, env, hist>>

\* FixA: block and discard_results wait for the statement and read its result
RbInDrain ==
  \E t \in Threads :
    /\ At(t, "rbin", "drain")
    /\ LET a == ad[C(t)]
       IN /\ ~(a.pend /\ Busy(a.sock))
          /\ ad' = [ad EXCEPT ![C(t)].pend = IF a.sock # 0 /\ be[a.sock].st # "gone" THEN FALSE ELSE @]
    /\ th' = [th EXCEPT ![t].stk = Call(t, "chk", F("active"))]
    /\ UNCHANGED <<poolv, be, committed, env, hist>>

RbInCheck ==
  \E t \in Threads :
    /\ At(t, "rbin", "chk")
    /\ th' = [th EXCEPT ![t].stk = IF th[t].ret THEN Call(t, "pop", Q("rbsp", NoTok, TRUE, FALSE))
                                   ELSE Goto(t, "pop")]
    /\ UNCHANGED <<poolv, ad, be, committed, env, hist>>

\* the ensure of rollback_transaction: @stack.pop. What the block wrote is undone.
InnerGone(t, thr) == [thr EXCEPT !.undone = @ \cup {<<t, 2>>}, !.acked = @ \ {<<t, 2>>}]
\* Once its COMMIT was sent, a block that raises may have committed all the same.
OuterGone(t, thr) == IF thr.csent THEN [thr EXCEPT !.acked = {}]
                     ELSE [thr EXCEPT !.undone = @ \cup {<<t, 1>>, <<t, 2>>, <<t, 3>>}, !.acked = {}]
RbInPop ==
  \E t \in Threads :
    /\ At(t, "rbin", "pop")
    /\ ad' = [ad EXCEPT ![C(t)].txs = SubSeq(@, 1, 1)]
    /\ th' = [th EXCEPT ![t] = [InnerGone(t, @) EXCEPT !.stk = Pop(t)]]
    /\ UNCHANGED <<poolv, be, committed, env, hist>>

\* RealTransaction#rollback: rollback_db_transaction if materialized? and
\* unless @state.invalidated?, which is cancel_any_running_query and ROLLBACK
RbOutStart ==
  \E t \in Threads :
    /\ At(t, "rbout", "start")
    /\ LET a == ad[C(t)]
       IN IF a.txs # <<>> /\ (a.txs[1].mat \/ (FixC /\ a.txs[1].begun)) /\ ~a.txs[1].inval
            THEN /\ CancelAny(a)
                 /\ th' = [th EXCEPT ![t].stk = Call(t, "pop", Q("rollback", NoTok, TRUE, FALSE))]
            ELSE th' = [th EXCEPT ![t].stk = Goto(t, "pop")] /\ UNCHANGED be
    /\ UNCHANGED <<poolv, ad, committed, env, hist>>

RbOutPop ==
  \E t \in Threads :
    /\ At(t, "rbout", "pop")
    /\ ad' = [ad EXCEPT ![C(t)].txs = <<>>]
    /\ th' = [th EXCEPT ![t] = [OuterGone(t, @) EXCEPT !.stk = Pop(t)]]
    /\ UNCHANGED <<poolv, be, committed, env, hist>>

\* throw_away!: pool.remove, then the mark of FixF, then disconnect!. With
\* "closed": disconnect!, pool.remove, the mark
TaStart ==
  \E t \in Threads :
    /\ At(t, "ta", "start")
    /\ th' = [th EXCEPT ![t].stk = IF FixF = "closed" THEN Call(t, "remove", D) ELSE Goto(t, "remove")]
    /\ UNCHANGED <<poolv, ad, be, committed, env, hist>>

TaRemove ==
  \E t \in Threads :
    /\ At(t, "ta", "remove")
    /\ pool' = pool \ {C(t)}
    /\ th' = [th EXCEPT ![t].stk = Goto(t, "mark")]
    /\ UNCHANGED <<owner, maint, ad, be, committed, env, hist>>

TaMark ==
  \E t \in Threads :
    /\ At(t, "ta", "mark")
    /\ ad' = [ad EXCEPT ![C(t)].thrown = @ \/ FixF \in {"thrown", "closed", "masked"}]
    /\ th' = [th EXCEPT ![t].stk = IF FixF = "closed" THEN Goto(t, "end") ELSE Call(t, "end", D)]
    /\ UNCHANGED <<poolv, be, committed, env, hist>>

\* FixF "invalidate", after throw_away!: the transactions around the block
\* went with the connection. With "masked" the mask ends here, and so does
\* the one of FixG, after `transaction&.incomplete!`
TaEnd ==
  \E t \in Threads :
    /\ At(t, "ta", "end")
    /\ ad' = [ad EXCEPT ![C(t)].txs = IF FixF = "invalidate" THEN [i \in DOMAIN @ |-> [@[i] EXCEPT !.inval = TRUE]]
                                      \* FixG "popped", #60598: the block takes its own transaction off the stack
                                      ELSE IF FixG = "popped" /\ th[t].pc = "tai" THEN SubSeq(@, 1, 1) ELSE @]
    /\ \E d \in IF FixF = "masked" \/ FixG # "none" THEN Deferred("none") ELSE {<<"none", 0>>} :
         /\ th' = [th EXCEPT ![t].stk = Pop(t), ![t].exc = d[1]]
         /\ nint' = nint + d[2]
    /\ UNCHANGED <<poolv, be, committed, stalled, nkill, hist>>

\* The interrupt arrived inside cancel_query: the request went out, or not
Interrupted(f, a) ==
  IF f.pc = "cancel" /\ Cancels(f.m) /\ a.sock # 0 /\ a.pend
    THEN (~stalled /\ be' = Cancelled(be, a.sock)) \/ UNCHANGED be
    ELSE UNCHANGED be

\* An exception leaves a frame: its rescue and ensure clauses.
Unwind ==
  \E t \in Threads :
    /\ th[t].exc # "none" /\ Stk(t) # <<>>
    /\ LET c == C(t)  a == ad[c]  f == Top(t)  e == th[t].exc
       IN CASE f.m = "q" /\ f.pc \in {"send", "wait"} /\ e = "int" ->
                 \* perform_sync_attempt: rescue Exception clears @verified,
                 \* and then dirties (QRescued). (with_raw_connection dirties
                 \* in an ensure; the QueryIntent path is modelled.)
                 /\ ad' = [ad EXCEPT ![c].verified = FALSE, ![c].recent = FALSE]
                 /\ th' = [th EXCEPT ![t].exc = "none", ![t].stk = SetTop(t, [f EXCEPT !.pc = "rescued", !.exc = e])]
                 /\ UNCHANGED be
            [] f.m = "q" /\ f.pc \in {"send", "wait"} ->
                 \* a kill does not run that rescue
                 /\ ad' = [ad EXCEPT ![c].txs = IF f.mt /\ e # "kill" THEN Dirtied(a) ELSE @]
                 /\ th' = [th EXCEPT ![t].stk = Pop(t)] /\ UNCHANGED be
            [] f.m = "reconnect" /\ f.pc = "ensure" ->
                 \* inside the rescue of FixE "unmasked", before its assignment
                 th' = [th EXCEPT ![t].stk = Pop(t)] /\ UNCHANGED <<ad, be>>
            [] f.m = "reconnect" /\ f.pc \in {"keep", "done"} ->
                 \* FixE: inside its :immediate block, outside
                 \* attempt_configure_connection: its rescue, which a kill skips
                 /\ th' = IF e = "kill" THEN [th EXCEPT ![t].stk = Pop(t)]
                          ELSE [th EXCEPT ![t].exc = "none", ![t].stk = SetTop(t, [f EXCEPT !.pc = "ensure", !.exc = e])]
                 /\ UNCHANGED <<ad, be>>
            [] f.m = "reconnect" /\ f.pc \notin {"start", "keep", "done"} /\ (e = "kill" \/ f.pc = "rescue") ->
                 \* attempt_configure_connection: only the ensure clauses
                 \* run, for a kill and for an exception that arrives inside
                 \* its rescue
                 /\ Interrupted(f, a)
                 /\ ad' = [ad EXCEPT ![c].configuring = f.saved]
                 /\ th' = Leave(t, f, e)
            [] f.m = "reconnect" /\ f.pc \notin {"start", "keep", "done"} ->
                 \* the rescue Exception of reset_transaction puts back the
                 \* transactions it set aside, unless its block had returned,
                 \* and the one of attempt_configure_connection calls
                 \* disconnect!, which is interrupted like any other
                 /\ Interrupted(f, a)
                 /\ ad' = [ad EXCEPT ![c].detached = IF f.pc \in {"cfg", "cfgd"} /\ f.old THEN FALSE ELSE @]
                 /\ th' = [th EXCEPT ![t].exc = "none",
                                     ![t].stk = Push(t, [f EXCEPT !.pc = "rescue", !.exc = e], D)]
            [] f.m = "disc" ->
                 /\ Interrupted(f, a)
                 /\ th' = [th EXCEPT ![t].stk = Pop(t)] /\ UNCHANGED ad
            [] f.m = "mat" /\ f.pc = "set" /\ e = "err" /\ ~a.detached /\ f.i <= Len(a.txs) ->
                 \* FixC: the server answered the BEGIN with an error, or the
                 \* connection is lost: there is no transaction to end
                 /\ ad' = [ad EXCEPT ![c].txs[f.i].begun = FALSE]
                 /\ th' = [th EXCEPT ![t].stk = Pop(t)] /\ UNCHANGED be
            [] f.m = "rbin" ->
                 /\ ad' = [ad EXCEPT ![c].txs = SubSeq(@, 1, 1)]
                 /\ th' = [th EXCEPT ![t] = [InnerGone(t, @) EXCEPT !.stk = Pop(t)]] /\ UNCHANGED be
            [] f.m = "rbout" ->
                 \* rollback_db_transaction rescues a connection error: it counts as a rollback
                 IF e = "err" THEN th' = [th EXCEPT ![t].exc = "none"] /\ UNCHANGED <<ad, be>>
                 ELSE /\ ad' = [ad EXCEPT ![c].txs = <<>>]
                      /\ th' = [th EXCEPT ![t] = [OuterGone(t, @) EXCEPT !.stk = Pop(t)]] /\ UNCHANGED be
            [] OTHER -> th' = [th EXCEPT ![t].stk = Pop(t)] /\ UNCHANGED <<ad, be>>
    /\ UNCHANGED <<poolv, committed, env, hist>>

\* --- the pool ----------------------------------------------------------------
Waiting == {t \in Clients : th[t].pc = "bgwait"}
\* upcoming_maintenance(checkout_timeout, now).size, and before #59172 @maintaining
Upcoming == Cardinality({c \in Conns : maint[c] = "fresh" \/ (~FixStall /\ maint[c] # "no")})
Room == Cardinality(pool) < Cardinality(Conns)
\* the reaper waits for a server that does not answer: in a connect, or in a
\* cancel without a deadline
ReaperStalled ==
  /\ Running(Reaper) /\ stalled
  /\ \/ Top(Reaper).m = "reconnect" /\ Top(Reaper).pc = "reset"
     \/ /\ Top(Reaper).m \in {"reconnect", "disc"} /\ Top(Reaper).pc = "cancel" /\ Cancels(Top(Reaper).m)
        /\ ad[C(Reaper)].pend /\ ~CancelBounded
\* a connection nobody holds any more goes with its socket
Forget(c) == /\ leaked' = (leaked \/ (ad[c].sock # 0 /\ be[ad[c].sock].st \in {"idle", "run"}))
             /\ be' = Drop(be, ad[c].sock)
             /\ ad' = [ad EXCEPT ![c] = Fresh]

\* checkout: a connection from the queue (checkout_and_verify: clean!), or
\* try_to_queue_for_background_connection, or a new one. With FixStall a wait
\* behind maintenance that ran out comes back at "new", past the first two.
Checkout(t) ==
  /\ (App(t, "idle") \/ App(t, "new")) /\ th[t].alive /\ th[t].c = None
  /\ LET idle == {c \in pool : owner[c] = None}
         start(c) == [th EXCEPT ![t] = [@ EXCEPT !.c = c, !.pc = "body", !.acked = {}, !.undone = {}, !.pexc = "none", !.csent = FALSE, !.sawErr = FALSE]]
     IN \/ \E c \in idle, r \in BOOLEAN :
             /\ th[t].pc = "idle"
             /\ owner' = [owner EXCEPT ![c] = t]
             /\ ad' = [ad EXCEPT ![c].verified = FALSE, ![c].recent = @ /\ r]
             /\ th' = start(c)
             /\ committed' = committed \ Toks(t)
             /\ UNCHANGED <<pool, maint>>
        \/ /\ th[t].pc = "idle" /\ idle = {} /\ Upcoming > Cardinality(Waiting)
           /\ th' = [th EXCEPT ![t].pc = "bgwait"]
           /\ UNCHANGED <<poolv, ad, committed>>
        \* a full pool: the rest of acquire_connection, from its start
        \/ /\ th[t].pc = "new" /\ ~Room
           /\ th' = [th EXCEPT ![t].pc = "idle"]
           /\ UNCHANGED <<poolv, ad, committed>>
        \/ /\ th[t].pc = "new" \/ (idle = {} /\ ~(Upcoming > Cardinality(Waiting)))
           /\ \E c \in Conns \ pool :
                /\ owner[c] = None
                /\ pool' = pool \cup {c} /\ owner' = [owner EXCEPT ![c] = t]
                /\ ad' = [ad EXCEPT ![c] = Fresh]
                /\ th' = start(c)
                /\ committed' = committed \ Toks(t)
                /\ UNCHANGED maint
  /\ UNCHANGED <<be, env, hist>>

\* the wait ends: with a connection in the queue, or with
\* ConnectionTimeoutError. With FixStall it returns nil instead, when the
\* maintenance it counted is stalled, and also earlier here: that maintenance
\* may have returned and another begun, and with one deadline for the whole
\* checkout the deadline may come first.
BgWait(t) ==
  /\ App(t, "bgwait")
  /\ LET idle == {c \in pool : owner[c] = None}
         \* rescue ConnectionTimeoutError; nil
         rescued == FixStall /\ idle = {}
     IN th' = [th EXCEPT ![t].pc = IF rescued THEN "new" ELSE "idle"]
  /\ UNCHANGED <<poolv, ad, be, committed, env, hist>>

\* Time passes: a maintenance has run for checkout_timeout.
MaintStalls ==
  /\ FixStall
  /\ \E c \in Conns : maint[c] = "fresh" /\ maint' = [maint EXCEPT ![c] = "stalled"]
  /\ UNCHANGED <<pool, owner, ad, be, committed, th, env, hist>>

\* checkin, at the end of with_connection; a killed thread ends after it
Release(t) ==
  /\ App(t, "rel")
  /\ LET c == C(t)
     IN IF c \in pool
          THEN /\ owner' = [owner EXCEPT ![c] = None]
               \* the block is over, and its transactions were popped; an
               \* interrupt inside throw_away! leaves the connection here
               /\ ad' = [ad EXCEPT ![c].detached = FALSE, ![c].txs = <<>>]
               /\ UNCHANGED <<be, leaked>>
          ELSE Forget(c) /\ owner' = [owner EXCEPT ![c] = None]
  /\ th' = [th EXCEPT ![t].c = None, ![t].pc = IF th[t].dying THEN "dead" ELSE "idle",
                      ![t].alive = ~th[t].dying]
  /\ UNCHANGED <<pool, maint, committed, env, stray, autoc, elsewhere>>

\* --- a request ---------------------------------------------------------------
Stmt(t, p, q) == th' = [th EXCEPT ![t].stk = <<q>>, ![t].pc = p]

Body(t) ==
  /\ App(t, "body")
  /\ \/ /\ t \in Idlers
        /\ th' = [th EXCEPT ![t].pc = "rel"] /\ UNCHANGED ad
     \/ /\ t \notin Idlers /\ "plain" \in Shapes
        /\ \E k \in {"w", "r"}, ar \in BOOLEAN : Stmt(t, "rel", Q(k, <<t, 0>>, TRUE, ar))
        /\ UNCHANGED ad
     \/ /\ t \notin Idlers /\ "read" \in Shapes
        /\ Stmt(t, "rel", Q("r", <<t, 0>>, TRUE, FALSE))
        /\ UNCHANGED ad
     \/ /\ t \notin Idlers /\ "tx" \in Shapes
        /\ ad' = [ad EXCEPT ![C(t)].txs = <<NewTx>>]
        /\ th' = [th EXCEPT ![t].pc = "tx1"]
     \/ /\ t \notin Idlers /\ "reconnect" \in Shapes
        /\ Stmt(t, "rc", F("reconnect"))
        /\ UNCHANGED ad
  /\ UNCHANGED <<poolv, be, committed, env, hist>>

\* after the application's reconnect!, a statement
Rc(t) == /\ App(t, "rc")
         /\ \E k \in {"w", "r"}, ar \in BOOLEAN : Stmt(t, "rel", Q(k, <<t, 0>>, TRUE, ar))
         /\ UNCHANGED <<poolv, ad, be, committed, env, hist>>

Tx1(t) == /\ App(t, "tx1") /\ Stmt(t, "tx2", Q("w", <<t, 1>>, TRUE, FALSE))
          /\ UNCHANGED <<poolv, ad, be, committed, env, hist>>

\* An inner block left its savepoint on the @stack: an interrupt once it
\* returned, before its commit_transaction was called. The stack is that of
\* the TransactionManager the outer block is a method of, whether or not
\* throw_away! gave the adapter a new one
Stale(t) == Len(ad[C(t)].txs) = 2 /\ ad[C(t)].txs[2].on

\* transaction(requires_new: true), a savepoint when its parent is dirty; a
\* parent that is not would be restarted instead, which is left out
Tx2(t) ==
  /\ App(t, "tx2")
  /\ \/ th' = [th EXCEPT ![t].pc = "tx3"] /\ UNCHANGED ad
     \/ /\ ad[C(t)].txs[1].dirty /\ ~ad[C(t)].detached
        /\ ad' = [ad EXCEPT ![C(t)].txs = Append(@, NewTx)]
        /\ th' = [th EXCEPT ![t].pc = "in1"]
  /\ UNCHANGED <<poolv, be, committed, env, hist>>

In1(t) == /\ App(t, "in1") /\ Stmt(t, "in2", Q("w", <<t, 2>>, TRUE, FALSE))
          /\ UNCHANGED <<poolv, ad, be, committed, env, hist>>

\* Fix60597, #60597: commit_transaction calls verify before it pops the
\* transaction i, @stack.last, when it is materialized and no query is in
\* progress (query_in_progress?, which only PostgreSQLAdapter says). verify
\* returns at once when @verified, after a recent query, or when the
\* adapter's transactions are not restorable?, which reads no flag another
\* thread sets. A transaction that restarts its parent is left out
Verifies(a, i) == /\ Fix60597 /\ a.txs[i].mat /\ ~(a.pend /\ ~Mysql)
                  /\ ~a.verified /\ ~a.recent /\ Restorable(a)
\* What raises there leaves the transaction popped by the ensure around it.
\* A savepoint stays in the sequence for the rollback that rescue Exception
\* sends, which pops it
Popped(txs) == IF Len(txs) = 2 /\ txs[2].on THEN [txs EXCEPT ![2].on = FALSE] ELSE [txs EXCEPT ![1].on = FALSE]

\* commit_transaction of the savepoint: verify (In2V), pop, dirty the parent,
\* RELEASE SAVEPOINT
CommitInner(t) ==
  LET a == ad[C(t)]
      txs == [a.txs EXCEPT ![2].on = FALSE, ![1].dirty = @ \/ a.txs[2].dirty]
  IN /\ ad' = [ad EXCEPT ![C(t)].txs = txs]
     /\ IF a.txs[2].mat THEN Stmt(t, "in3", Q("relsp", NoTok, TRUE, FALSE))
                        ELSE th' = [th EXCEPT ![t].pc = "in3"]
In2(t) ==
  /\ App(t, "in2")
  /\ IF Verifies(ad[C(t)], 2) THEN th' = [th EXCEPT ![t].pc = "in2v", ![t].stk = <<F("verify")>>] /\ UNCHANGED ad
     ELSE CommitInner(t)
  /\ UNCHANGED <<poolv, be, committed, env, hist>>

In2V(t) == /\ App(t, "in2v") /\ CommitInner(t)
           /\ UNCHANGED <<poolv, be, committed, env, hist>>

In3(t) == /\ App(t, "in3")
          /\ ad' = [ad EXCEPT ![C(t)].txs = SubSeq(@, 1, 1)]
          /\ th' = [th EXCEPT ![t].pc = "tx3"]
          /\ UNCHANGED <<poolv, be, committed, env, hist>>

Tx3(t) ==
  /\ App(t, "tx3")
  /\ \/ th' = [th EXCEPT ![t].pc = "tx4"]
     \/ Stmt(t, "tx4", Q("w", <<t, 3>>, TRUE, FALSE))
  /\ UNCHANGED <<poolv, ad, be, committed, env, hist>>

\* commit_transaction: with Fix60597 verify (Tx4V), then @stack.pop, then
\* COMMIT if materialized?, or with FixC if its BEGIN was sent. It is a
\* method of the TransactionManager the block began with, also once the
\* adapter has another
CommitOuter(t) ==
  IF Stale(t)
    \* transaction = @stack.last is the savepoint an inner block left:
    \* pop, dirty the parent, RELEASE SAVEPOINT, and no COMMIT
    THEN LET a == ad[C(t)]
         IN /\ ad' = [ad EXCEPT ![C(t)].txs = <<[a.txs[1] EXCEPT !.dirty = @ \/ a.txs[2].dirty]>>]
            /\ IF a.txs[2].mat THEN Stmt(t, "txs", Q("relsp", NoTok, TRUE, FALSE))
                               ELSE th' = [th EXCEPT ![t].pc = "txs"]
    ELSE /\ ad' = [ad EXCEPT ![C(t)].txs[1].on = FALSE]
         /\ IF ad[C(t)].txs[1].mat \/ (FixC /\ ad[C(t)].txs[1].begun)
              THEN Stmt(t, "tx5", Q("commit", NoTok, TRUE, FALSE))
              ELSE th' = [th EXCEPT ![t].pc = "tx5"]

Tx4(t) ==
  /\ App(t, "tx4")
  /\ IF Verifies(ad[C(t)], IF Stale(t) THEN 2 ELSE 1)
       THEN th' = [th EXCEPT ![t].pc = "tx4v", ![t].stk = <<F("verify")>>] /\ UNCHANGED ad
       ELSE CommitOuter(t)
  /\ UNCHANGED <<poolv, be, committed, env, hist>>

Tx4V(t) == /\ App(t, "tx4v") /\ CommitOuter(t)
           /\ UNCHANGED <<poolv, be, committed, env, hist>>

\* ... and the ensure of within_new_transaction finds the block's own
\* transaction not completed: throw_away!, with no exception on its way, so
\* the block returns (AfterRollback)
TxStale(t) ==
  /\ App(t, "txs")
  /\ th' = [th EXCEPT ![t].pc = "tar", ![t].stk = <<F("ta")>>]
  /\ UNCHANGED <<poolv, ad, be, committed, env, hist>>

\* the block returned
Tx5(t) == /\ App(t, "tx5")
          /\ ad' = [ad EXCEPT ![C(t)].txs = <<>>]
          /\ th' = [th EXCEPT ![t].pc = "rel"]
          /\ UNCHANGED <<poolv, be, committed, env, hist>>

\* the ensure of within_new_transaction, for a transaction that is not
\* completed: throw_away!
ThrowAway(t, p) == /\ th' = [th EXCEPT ![t].exc = "none", ![t].pc = p, ![t].stk = <<F("ta")>>,
                                       ![t].pexc = IF th[t].pexc = "none" THEN th[t].exc ELSE @]
                   /\ UNCHANGED poolv
\* rollback_transaction, for the exception e
RollBack(t, m, p, e) == /\ th' = [th EXCEPT ![t].exc = "none", ![t].pexc = e, ![t].pc = p, ![t].stk = <<F(m)>>]
                        /\ UNCHANGED poolv
\* the rescue Exception of the outer block: rollback_transaction is of
\* @stack.last, which is the savepoint an inner block left there
RollBackOuter(t, e) == IF Stale(t) THEN RollBack(t, "rbin", "rbs", e) ELSE RollBack(t, "rbout", "rbo", e)
\* the request ends: with_connection checks the connection in. A killed
\* thread that leased its connection (lease_connection) keeps it.
Ends(t, e) ==
  \/ th' = [th EXCEPT ![t].exc = "none", ![t].pexc = "none", ![t].pc = "rel", ![t].dying = e = "kill"]
  \/ /\ e = "kill" /\ C(t) \in pool /\ ad[C(t)].txs = <<>>
     /\ th' = [th EXCEPT ![t].exc = "none", ![t].pexc = "none", ![t].pc = "dead", ![t].alive = FALSE]

\* An exception reaches the application: within_new_transaction rolls back
\* (rescue Exception, or its ensure in a thread that is being killed) and
\* raises it again, the application may rescue it around a statement or
\* around the inner block, and a rollback or a COMMIT that raises throws the
\* connection away. Once a failed reconnect has replaced the
\* TransactionManager (detached) the application rescues inside the block
\* only with "lost" in Rescues.
AppRaise(t) ==
  /\ Stk(t) = <<>> /\ th[t].exc # "none"
  /\ LET e == th[t].exc  p == th[t].pc
         rescues == e \in Rescues /\ (~ad[C(t)].detached \/ "lost" \in Rescues)
         carryOn == th' = [th EXCEPT ![t].exc = "none", ![t].sawErr = @ \/ e = "err"] /\ UNCHANGED poolv
     IN CASE p \in {"tx2", "tx4"} -> (rescues /\ carryOn) \/ RollBackOuter(t, e)
          [] p = "in2" -> (rescues /\ carryOn) \/ RollBack(t, "rbin", "rbi", e)
          [] p = "in1" -> RollBack(t, "rbin", "rbi", e)
          [] p \in {"tx1", "tx3", "in3"} -> RollBackOuter(t, e)
          \* in commit_transaction: a StandardError invalidates, an interrupt
          \* rolls back (rescue Exception), a kill runs neither; the outer
          \* ensure throws away a connection whose transaction is not completed
          [] p \in {"tx5", "txs", "tx4v"} -> IF e = "int" THEN RollBack(t, "rbout", "rbo", e) ELSE ThrowAway(t, "tao")
          [] p = "in2v" -> IF e = "int" THEN RollBack(t, "rbin", "rbi", e) ELSE ThrowAway(t, "tai")
          [] p = "rbi" -> ThrowAway(t, "tai")
          [] p \in {"rbo", "rbs"} -> ThrowAway(t, "tao")
          \* out of the ensure, in place of the exception that was on its
          \* way. A Thread#raise in a thread that is being killed takes the
          \* place of the kill too: the thread goes on if something rescues it
          [] p \in {"tai", "tao"} -> th' = [th EXCEPT ![t].exc = "none", ![t].pexc = e] /\ UNCHANGED poolv
          [] OTHER -> Ends(t, e) /\ UNCHANGED poolv
  \* Fix60597: the verify of commit_transaction raised, and its ensure popped
  /\ ad' = IF th[t].pc \in {"tx4v", "in2v"} THEN [ad EXCEPT ![C(t)].txs = Popped(@)] ELSE ad
  /\ UNCHANGED <<be, committed, env, hist>>

\* the rollback is done: the exception goes on
AfterRollback(t) ==
  /\ Stk(t) = <<>> /\ th[t].exc = "none" /\ th[t].pc \in {"rbi", "tai", "rbo", "tao", "rbs", "tar"}
  /\ LET e == th[t].pexc
     IN CASE th[t].pc = "rbi" ->
               \/ /\ e \in Rescues /\ (~ad[C(t)].detached \/ "lost" \in Rescues)
                  /\ th' = [th EXCEPT ![t].pc = "tx3", ![t].pexc = "none", ![t].sawErr = @ \/ e = "err"]
               \/ th' = [th EXCEPT ![t].pc = "rbo", ![t].stk = <<F("rbout")>>]
          \* the inner block threw the connection away: the application may
          \* rescue around that block too, with "thrown" in Rescues
          [] th[t].pc = "tai" ->
               \/ /\ e \in Rescues /\ "thrown" \in Rescues
                  /\ th' = [th EXCEPT ![t].pc = "tx3", ![t].pexc = "none", ![t].sawErr = @ \/ e = "err"]
               \/ th' = IF Stale(t) THEN [th EXCEPT ![t].pc = "rbs", ![t].stk = <<F("rbin")>>]
                        ELSE [th EXCEPT ![t].pc = "rbo", ![t].stk = <<F("rbout")>>]
          \* the savepoint is rolled back and popped, and the outer block's
          \* own transaction is not completed: its ensure, throw_away!
          [] th[t].pc = "rbs" -> th' = [th EXCEPT ![t].pc = "tao", ![t].stk = <<F("ta")>>]
          \* the outer block returns, with no COMMIT sent
          [] th[t].pc = "tar" -> th' = [th EXCEPT ![t].pc = "tx5"]
          [] OTHER -> Ends(t, e)
  /\ UNCHANGED <<poolv, ad, be, committed, env, hist>>

Interrupt(t) ==
  /\ nint < MaxInt /\ t \notin Idlers /\ th[t].alive /\ th[t].c # None /\ th[t].exc = "none"
  /\ ~(FixE = "masked" /\ At(t, "reconnect", "ensure"))
  \* before the mask of throw_away! begins it may, and then nothing of it runs
  /\ ~(FixF = "masked" /\ \E i \in 1..Len(Stk(t)) : Stk(t)[i].m = "ta" /\ Stk(t)[i].pc # "start")
  \* FixG: nor anywhere in the outer ensure of within_new_transaction.
  \* "exception" does not hold back a kill
  /\ \E e \in {"int"} \cup (IF Kills THEN {"kill"} ELSE {}) :
       /\ ~(th[t].pc \in {"tai", "tao", "tar"} /\ (FixG \in {"masked", "popped"} \/ (FixG = "exception" /\ e = "int")))
       /\ th' = [th EXCEPT ![t].exc = e]
  /\ nint' = nint + 1
  /\ UNCHANGED <<poolv, ad, be, committed, stalled, nkill, hist>>

\* An interrupt in within_new_transaction where no rescue of it is around:
\* as begin_transaction is called (`transaction` is nil), or once the block
\* returned, in the inner ensure before commit_transaction
\* is called. Nothing rolls back: the outer ensure throws the connection
\* away, since a transaction that is nil or not completed is all it asks.
\* Once a block with requires_new returned, its savepoint stays on the
\* stack (Stale), where the outer block commits or rolls back it in place of
\* its own transaction. Left out: one inside begin_transaction after it
\* pushed the transaction.
InterruptOutsideRescue(t) ==
  /\ Outside /\ nint < MaxInt /\ t \notin Idlers /\ th[t].alive
  /\ \E e \in {"int"} \cup (IF Kills THEN {"kill"} ELSE {}) :
       \/ /\ App(t, "tx1") \/ App(t, "tx4")
          /\ th' = [th EXCEPT ![t] = [(IF th[t].pc = "tx4" THEN OuterGone(t, @) ELSE @)
                                        EXCEPT !.pexc = e, !.pc = "tao", !.stk = <<F("ta")>>]]
          /\ ad' = [ad EXCEPT ![C(t)].txs = IF th[t].pc = "tx1" THEN <<>> ELSE @]
       \/ /\ App(t, "in1") \/ App(t, "in2")
          /\ th' = [th EXCEPT ![t] = [(IF th[t].pc = "in2" THEN InnerGone(t, @) ELSE @)
                                        EXCEPT !.pexc = e, !.pc = "tai", !.stk = <<F("ta")>>]]
          \* before begin_transaction there is no savepoint yet
          /\ ad' = [ad EXCEPT ![C(t)].txs = IF th[t].pc = "in1" THEN SubSeq(@, 1, 1) ELSE @]
  /\ nint' = nint + 1
  /\ UNCHANGED <<poolv, be, committed, stalled, nkill, hist>>

\* --- the reaper --------------------------------------------------------------
Lease(c) == /\ owner' = [owner EXCEPT ![c] = Reaper] /\ maint' = [maint EXCEPT ![c] = "fresh"] /\ UNCHANGED pool
\* preconnect: connect! on a connection that is not connected or not verified
Preconnect ==
  /\ "preconnect" \in ReaperOps /\ App(Reaper, "idle")
  /\ \E c \in pool :
       /\ owner[c] = None /\ (ad[c].sock = 0 \/ ~ad[c].verified)
       /\ Lease(c)
       /\ th' = [th EXCEPT ![Reaper].c = c, ![Reaper].pc = "maint", ![Reaper].stk = <<F("verify")>>]
  /\ UNCHANGED <<ad, be, committed, env, hist>>

\* keep_alive: disconnect! unless active?
KeepAlive ==
  /\ "keepalive" \in ReaperOps /\ App(Reaper, "idle")
  /\ \E c \in pool :
       /\ owner[c] = None /\ ad[c].sock # 0
       /\ Lease(c)
       /\ th' = [th EXCEPT ![Reaper].c = c, ![Reaper].pc = "keep", ![Reaper].stk = <<F("active")>>]
  /\ UNCHANGED <<ad, be, committed, env, hist>>

KeepAlive2 ==
  /\ App(Reaper, "keep")
  /\ th' = [th EXCEPT ![Reaper].pc = "maint", ![Reaper].stk = IF th[Reaper].ret THEN <<>> ELSE <<D>>]
  /\ UNCHANGED <<poolv, ad, be, committed, env, hist>>

\* return_from_maintenance; preconnect rescues what connect! raised
Return ==
  /\ Stk(Reaper) = <<>> /\ th[Reaper].pc = "maint"
  /\ owner' = [owner EXCEPT ![C(Reaper)] = None] /\ maint' = [maint EXCEPT ![C(Reaper)] = "no"]
  /\ th' = [th EXCEPT ![Reaper].c = None, ![Reaper].pc = "idle", ![Reaper].exc = "none"]
  /\ UNCHANGED <<pool, ad, be, committed, env, hist>>

\* reap: steal! the connection of a thread that ended, then active?
Reap ==
  /\ "reap" \in ReaperOps /\ App(Reaper, "idle")
  /\ \E c \in pool, t \in Clients :
       /\ owner[c] = t /\ ~th[t].alive
       /\ owner' = [owner EXCEPT ![c] = Reaper]
       /\ th' = [th EXCEPT ![Reaper].c = c, ![Reaper].pc = "reap", ![Reaper].stk = <<F("active")>>, ![t].c = None]
  /\ UNCHANGED <<pool, maint, ad, be, committed, env, hist>>

\* ... reset! (ROLLBACK and DISCARD ALL) and checkin, or remove
Reap2 ==
  /\ App(Reaper, "reap")
  /\ LET c == C(Reaper)  s == ad[c].sock
     IN IF th[Reaper].ret
          THEN /\ be' = [be EXCEPT ![s] = [@ EXCEPT !.tx = FALSE, !.failed = FALSE, !.sp = FALSE, !.wOut = {},
                                                  !.wIn = {}, !.lock = FALSE]]
               /\ owner' = [owner EXCEPT ![c] = None]
               /\ th' = [th EXCEPT ![Reaper].c = None, ![Reaper].pc = "idle"]
               /\ UNCHANGED <<pool, ad, leaked>>
          ELSE /\ pool' = pool \ {c}
               /\ IF FixD THEN /\ th' = [th EXCEPT ![Reaper].pc = "drop", ![Reaper].stk = <<D>>]
                               /\ UNCHANGED <<owner, ad, be, leaked>>
                          ELSE /\ Forget(c) /\ owner' = [owner EXCEPT ![c] = None]
                               /\ th' = [th EXCEPT ![Reaper].c = None, ![Reaper].pc = "idle"]
  /\ UNCHANGED <<maint, committed, env, stray, autoc, elsewhere>>

\* flush: disconnect! a connection that was idle for long
Flush ==
  /\ "flush" \in ReaperOps /\ App(Reaper, "idle")
  /\ \E c \in pool :
       /\ owner[c] = None
       /\ pool' = pool \ {c} /\ owner' = [owner EXCEPT ![c] = Reaper]
       /\ th' = [th EXCEPT ![Reaper].c = c, ![Reaper].pc = "drop", ![Reaper].stk = <<D>>]
  /\ UNCHANGED <<maint, ad, be, committed, env, hist>>

Dropped ==
  /\ Stk(Reaper) = <<>> /\ th[Reaper].pc = "drop"
  /\ Forget(C(Reaper)) /\ owner' = [owner EXCEPT ![C(Reaper)] = None]
  /\ th' = [th EXCEPT ![Reaper].c = None, ![Reaper].pc = "idle", ![Reaper].exc = "none"]
  /\ UNCHANGED <<pool, maint, committed, env, stray, autoc, elsewhere>>

Adapter == QReady \/ QReady2 \/ QVerified \/ QSend \/ QWait \/ QRescued \/ MLoop \/ MSet \/ Active \/ Pong
           \/ VStart \/ VCheck \/ VEnd \/ RStart \/ RKeep \/ RReset \/ RConfigure \/ RConfigured \/ RRestore \/ RLoop
           \/ RSet \/ RFinish \/ RDone \/ RRescued \/ REnsure \/ TaStart \/ TaRemove \/ TaMark \/ TaEnd \/ DFlags \/ DClose
           \/ RbInStart \/ RbInDrain \/ RbInCheck \/ RbInPop
           \/ RbOutStart \/ RbOutPop \/ Unwind
           \/ \E t \in Threads : QStart(t) \/ QStart2(t) \/ CancelStep(t, "reconnect", "reset") \/ CancelStep(t, "disc", "flags")
Client(t) == Checkout(t) \/ BgWait(t) \/ Release(t) \/ Body(t) \/ Tx1(t) \/ Tx2(t) \/ In1(t) \/ In2(t)
             \/ In2V(t) \/ In3(t) \/ Tx3(t) \/ Tx4(t) \/ Tx4V(t) \/ TxStale(t) \/ Tx5(t) \/ Rc(t) \/ AppRaise(t) \/ AfterRollback(t) \/ Interrupt(t)
             \/ InterruptOutsideRescue(t)
Next == Adapter \/ (\E t \in Clients : Client(t))
        \/ MaintStalls \/ Preconnect \/ KeepAlive \/ KeepAlive2 \/ Return \/ Reap \/ Reap2 \/ Flush \/ Dropped
        \/ (\E b \in Backends : ServerLock(b) \/ ServerFinish(b) \/ ServerKill(b)) \/ Stall

Spec == Init /\ [][Next]_vars

\* --- properties --------------------------------------------------------------
\* The command in progress on c is one its thread gave up: no frame waits
\* for its result.
Abandoned(c) ==
  /\ ad[c].pend
  /\ ~\E t \in Threads :
        /\ th[t].c = c /\ th[t].exc = "none"
        /\ \E i \in 1..Len(Stk(t)) : \/ Stk(t)[i].m = "q" /\ Stk(t)[i].pc = "wait"
                                     \/ Stk(t)[i].m = "active" /\ Stk(t)[i].pc = "pong"
\* t waits for an abandoned statement of the application to end: in
\* discard_results, in the `query ";"` of active?, or in the rollback of a
\* savepoint whose cancel did nothing
Drains(t) ==
  /\ Running(t) /\ ~Mysql
  /\ \/ Top(t).m = "q" /\ Top(t).pc = "send"
     \/ Top(t).m = "rbin" /\ Top(t).pc = "drain"
     \/ Top(t).m = "active" /\ Top(t).pc = "start" /\ ~Fix60105
  /\ Busy(ad[C(t)].sock) /\ Abandoned(C(t)) /\ be[ad[C(t)].sock].kind \in {"w", "r"}
\* t waits for a server that does not answer: in a cancel, or in a connect
StalledIn(t) ==
  /\ Running(t) /\ stalled
  /\ \/ Top(t).m = "reconnect" /\ Top(t).pc = "reset"
     \/ /\ Top(t).m \in {"reconnect", "disc"} /\ Top(t).pc = "cancel" /\ Cancels(Top(t).m) /\ ad[C(t)].pend
        /\ ~CancelBounded

\* rails/rails#60066: outside a transaction, nothing waits for an abandoned
\* statement,
NoWaitOutsideTx == \A t \in Threads : Drains(t) => ad[C(t)].txs # <<>>
\* nor inside one,
NoWaitInTx == \A t \in Threads : Drains(t) => ad[C(t)].txs = <<>>
\* and no checkout waits, in a pool that has room, for a connection whose
\* maintenance waits for one.
Starved == Waiting # {} /\ Cardinality(pool) < Cardinality(Conns)
NoCheckoutBehindAbandoned == ~(Starved /\ Drains(Reaper))
\* rails/rails#58990: nor for a connection whose maintenance waits for a
\* server that does not answer.
NoCheckoutBehindStall == ~(Starved /\ StalledIn(Reaper))
\* rails/rails#59172 keeps that wait and bounds it: what it ends is the
\* ConnectionTimeoutError of a checkout the pool had room for.
\* A property of steps: the wait of a checkout does not end with nothing in
\* the queue, as it does when it raises, while the pool has room and the
\* maintenance waits for such a server.
NoTimeoutBehindStall ==
  [][\A t \in Clients :
       th[t].pc = "bgwait" /\ th'[t].pc = "idle"
         => ~(Room /\ ReaperStalled /\ \A c \in pool : owner[c] # None)]_vars
\* disconnect! never waits for the server without a bound: a cancel with a
\* deadline (CancelBounded) waits for it at most, and is not counted.
DisconnectNeverWaits == \A t \in Threads : StalledIn(t) => Top(t).m # "disc"
\* The server runs no statement of the application for a client that is gone
\* (one of configure_connection ends at once),
Orphan(b) == be[b].st = "run" /\ ~be[b].att /\ be[b].kind \in {"w", "r"}
NoOrphan == \A b \in Backends : ~Orphan(b)
\* so it has no more backends than the pool has connections,
BackendsBounded ==
  Cardinality({b \in Backends : (be[b].st \in {"idle", "run"} /\ be[b].att) \/ Orphan(b)}) <= Cardinality(Conns)
\* and no statement waits for a lock such a backend holds.
OrphanNeverBlocks ==
  ~\E b, o \in Backends : /\ be[b].st = "run" /\ be[b].att /\ be[b].kind = "w" /\ ~be[b].lock
                          /\ be[o].lock /\ ~be[o].att
\* The COMMIT of a transaction block goes to the connection that has its
\* transaction, never to a new one, which has nothing to commit.
CommitReachesTransaction == ~elsewhere
\* When a transaction block returns, what its statements wrote is committed,
\* unless the application rescued a StandardError inside it: PostgreSQL has
\* aborted the transaction then, and answers its COMMIT with a rollback.
CommitMeansCommitted == \A t \in Clients : (App(t, "tx5") /\ ~th[t].sawErr) => th[t].acked \subseteq committed
\* What a block that raised wrote is never committed.
RolledBackStaysOut == \A t \in Clients : th[t].undone \cap committed = {}
\* No connection waits in the pool with a transaction open on the server:
\* its next user would be inside it.
CheckedInClean == \A c \in pool : owner[c] = None /\ ad[c].sock # 0 =>
                    ~(be[ad[c].sock].st = "idle" /\ be[ad[c].sock].tx)
\* A statement outside any transaction block runs outside any transaction,
NoStrayTransaction == ~stray
\* and one inside a block runs in a transaction.
NoAutocommit == ~autoc
\* No connection is dropped with its socket open: its backend would stay
\* until the garbage collector finds the PG::Connection.
NoLeakedSocket == ~leaked
\* FixF: the pool has no connection that refuses to connect.
ThrownAwayIsRemoved == \A c \in pool : ~ad[c].thrown
\* Only the thread that owns a connection runs anything on it.
HolderOwns == \A t \in Threads : th[t].c # None => owner[th[t].c] = t
=============================================================================
