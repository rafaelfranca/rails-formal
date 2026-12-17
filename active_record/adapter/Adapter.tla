------------------------------ MODULE Adapter ------------------------------
(* Queries, verify! and reconnect! of
   ActiveRecord::ConnectionAdapters::AbstractAdapter with its
   TransactionManager, as of rails/rails 0f7a4a12049b. One thread, so there
   are no interleavings: what is explored is which round trip to the server
   fails. One step of the model is one round trip (a query, a ping, a
   connect) with the Ruby around it. README.md maps actions to methods.

   Interrupts, and what #60105, #60545 and #60561 do about a query one
   abandoned, are in Interrupt.tla.

   The call stack is explicit. Nothing says which method calls which query:
   every query, the application's, the one configure_connection sends and the
   BEGIN of a transaction, is the same frame and goes the same way, through
   ensure_connection_ready, the retry budget and, when it fails, verify! and
   reconnect!. What nests in what follows from that.

   These seven are TRUE, or "kept", for the code as it is, and FALSE, or
   "none", replays the code before the fix:
   Fix59567            #59567: reconnect_can_restore_state? is false while
                       attempt_configure_connection runs
   RestoreResumes      #60298: a transaction whose restore! failed after it
                       cleared @materialized is restored by the next
                       restore! (@restoring)
   KeepTxOnRetry       #60301: reset_transaction puts the transactions it set
                       aside back when its block raises, so the retry of
                       reconnect! sets them aside again
   RestartSkipsRestore #60312: restore! does nothing for a
                       RestartParentTransaction; its parent restores it
   RecheckDeadline     #60315: a query whose retry_deadline has passed by the
                       end of the reconnect of its retry is not sent again,
                       and raises its error
   SavepointKeepsClean #60319: the SAVEPOINT of a transaction calls
                       materialize_transactions, then sends SAVEPOINT with
                       materialize_transactions: false, so it does not dirty
                       the transaction. create_savepoint did that until
                       #60349, begin_savepoint_transaction does since
   RestoreGuard        #60330: restore_transactions sets
                       @materializing_transactions around its loop, so the
                       SAVEPOINT of a restore does not materialize,
                       and puts back the value it found ("kept"). "cleared",
                       a variant not in rails/rails, sets it to false
                       afterwards

   These three are other fixes for the bug #60330 fixed, checked as designs
   on the code before it, RestoreGuard "none". None is in rails/rails: FALSE
   is the code as it is.
   ClearsUnmat         commit_transaction and rollback_transaction work out
                       @has_unmaterialized_transactions again after the pop
   SkipsRestoring      materialize_transactions skips a transaction that is
                       @restoring
   BareSavepoint       begin_savepoint_transaction sends SAVEPOINT and does
                       not call materialize_transactions

   UserSavepoint is what the application does with savepoints of its own,
   create_savepoint("first") called directly and then rollback_to_savepoint
   or release_savepoint, and what the adapter does about them. "none": the
   application has none.
   "dirties"           the code as it is, #60349: create_savepoint is
                       query_command with its defaults, so it dirties the
                       transaction, and begin_savepoint_transaction sends the
                       clean SAVEPOINT of a transaction itself
   "clean"             replays the code before #60349, where the SAVEPOINT
                       of the application left the transaction clean
   The others are variants of "clean", not in rails/rails:
   "resent"            restore! sends the SAVEPOINT of the application again
                       after the BEGIN or SAVEPOINT it follows
   "resent_no_restart" the same, and a transaction with one is not restartable?
   "no_restore"        a transaction with one is neither restorable? nor
                       restartable?, and stays clean
   DirtyVerify is verify! called by the application in a transaction that
   cannot be restored. "none": it never is, as the replays of the fixes
   before #60351 have it.
   "raises"            the code as it is, #60351:
                       reconnect!(restore_transactions: true) raises
                       ConnectionFailed there, and leaves the connection
                       and the transactions as it found them, with
                       @verified false
   "drops"             replays the code before #60351, where reconnect!
                       dropped the transactions and returned, and a
                       checkout of a pinned connection called verify! there
                       too

   These five are TRUE for the code as it is, and FALSE replays the code
   before the fix. Each needs an application that rescues an error inside a
   transaction block (Rescues), and the first, the third and the fifth a
   COMMIT that is a query (CommitQueries).
   CommitGuard         #60105: restorable? is false while commit_transaction
                       commits a transaction that is dirty?
                       (@committing_dirty), so its COMMIT does not reconnect
   KeepTxOnFailure     #60562: a reconnect!(restore_transactions: true) that
                       fails puts back the TransactionManager it found and
                       sets @needs_reconnect (keep_transactions_on_failure)
   RefusesThrownAway   #60564: throw_away! marks the adapter, and reconnect!
                       raises ConnectionNotEstablished for one that is
                       marked
   RestoresFirst       #60593: materialize_transactions calls verify! first
                       when a transaction is @restoring, which a failed
                       reconnect left it (#60562)
   VerifiesBeforeCommit #60597: commit_transaction calls verify before it
                       pops a transaction that is materialized?, so a
                       reconnect restores that one too

   These are for a deadlock, rails/rails#60608 and rails/rails#60625.
   Deadlocks           a query of the application, or a COMMIT, may raise
                       Deadlocked, after which the server has rolled the
                       whole transaction back, as MySQL does
                       (savepoint_errors_invalidate_transactions?), and the
                       connection is fine. A block then ends in
                       rollback_transaction with its queries, or in
                       commit_transaction, and the application may rescue
                       any exception inside the blocks it is in
   AbortsTransaction   #60608 at 464fefac0d6: invalidate_transaction calls
                       TransactionManager#abort!; materialize_transactions,
                       commit_transaction and within_new_transaction raise
                       TransactionAborted while aborted?; and the rollback
                       of a RestartParentTransaction does not restart a
                       parent that is invalidated
   AbortedNotRestorable #60608 at 32b447ee7a7: restorable? is false while
                       aborted?
   Subscribers         which events have a subscriber that may run one
                       statement of the application and rescues what it
                       raises: "start", start_transaction.active_record of a
                       materialize! or of a restart; "restore", the same
                       event of a restore!; "restart", transaction.active_record
                       with the outcome :restart
   RestartSupport      supports_restart_db_transaction?: the restart of a
                       real transaction is ROLLBACK AND CHAIN. FALSE:
                       ROLLBACK, then materialize!
   FinishesAfterChain  #60625: RealTransaction#restart finishes the :restart
                       event after ROLLBACK AND CHAIN
   RaisesAfterBegins   #60625: materialize_transactions calls
                       raise_if_aborted again after its BEGINs
   RaisesBeforeSend    #60658: raise_if_aborted after
                       ensure_connection_ready and after the verify of
                       commit_transaction
   RetryChecksRestorable #60658: a retry of reconnect! raises
                       ConnectionFailed when the transactions it restores
                       are not restorable? any more

   RaisesWithoutConnection #60658: raise ConnectionNotEstablished on a nil
                       raw connection when the transactions cannot be restored
   Closed              the adapter may know a lost connection is closed
   RollbackRetries     ROLLBACK with allow_retry and without materializing,
                       as on SQLite, instead of the PostgreSQL and MySQL path
   VerifyResult        "mark": verify! sets @verified and @last_activity.
                       "keep": preserve a subscriber's connection failure.
                       "recent": preserve only @verified (mutation)
   Records             follow a successful write of a restart subscriber

   Designs, off on main. rails/rails#60655 at 6107535d87e uses "guard",
   "real", "incomplete" and RestoreRaises. With 3e5d61db762: "guard",
   "ensure", "resume" and no RestoreRaises.
   EagerOnStack        "guard": push before materializing, under the guard;
                       "double" omits the second materialized? test
   RestartEvents       "real": finish a real restart after the pop. "ensure":
                       also a savepoint's, and let finish subscribers raise.
                       "no_ensure" omits the start on that exception
   RestartBegin        "pr": unmaterialize for the replacement BEGIN;
                       "incomplete": invalidate on failure and finish the
                       event; "resume": also defer to a pending restore
   RecordsEnsure       rollback_records in an ensure after finish_rollback,
                       so a raising restart subscriber does not skip it
   RestoreRaises       raise_if_aborted at the end of restore_transactions;
                       keep the manager without setting @needs_reconnect on
                       TransactionAborted in keep_transactions_on_failure

   The others choose the environment. With Rescues the application may
   rescue the connection error of a call inside the transaction blocks it is in,
   and go on there. With CommitQueries the end of a block that commits is
   commit_transaction with its COMMIT or RELEASE SAVEPOINT as a query that
   can fail, and what within_new_transaction does when it raises. With Eager the application also begins
   transactions with _lazy: false. Retries is connection_retries.
   MaxFaults is how many round trips of one call the server may drop, MaxTx
   how deep the application nests transactions. With Timed a failed round
   trip and a backoff may take one tick, and Deadline is retry_deadline in
   ticks; MaxClock stops the clock. DepthBound, ConnectBound and
   DeadlineBound are the limits the properties below check. *)
EXTENDS Naturals, Sequences

CONSTANTS Retries, MaxFaults, MaxTx, Fix59567, RestoreResumes, KeepTxOnRetry,
          RestartSkipsRestore, RecheckDeadline, SavepointKeepsClean,
          ClearsUnmat, RestoreGuard, SkipsRestoring, BareSavepoint,
          UserSavepoint, DirtyVerify, CommitGuard, KeepTxOnFailure,
          RefusesThrownAway, RestoresFirst, VerifiesBeforeCommit, Deadlocks,
          AbortsTransaction, AbortedNotRestorable, Subscribers, RestartSupport,
          FinishesAfterChain, RaisesAfterBegins, RaisesBeforeSend,
          RetryChecksRestorable, RaisesWithoutConnection, Closed, RollbackRetries,
          VerifyResult, Records, RecordsEnsure, EagerOnStack, RestartEvents, RestartBegin, RestoreRaises,
          Rescues, CommitQueries, Eager, Timed, Deadline, MaxClock, DepthBound, ConnectBound, DeadlineBound

VARIABLES stack,    \* the call stack, the running method last
          exc,      \* the exception being raised: "none", "conn", "internal",
                    \* or "rejected", a RELEASE SAVEPOINT the server refused
          result,   \* what the application's last call did: "none" while one
                    \* runs or after it was read, "ok", or the exception
          ad,       \* the adapter: @raw_connection ("nil", "live", or "lost":
                    \* an object whose server is gone), @verified,
                    \* @needs_reconnect, whether @last_activity is within
                    \* verify_timeout, @configuring_connection
          tms,      \* every TransactionManager made so far
          cur,      \* which of them is @transaction_manager
          srvTx,    \* how many transactions and savepoints the server has open
          appTx,    \* how many `transaction do` blocks the application is in
          srvSp,    \* the savepoint of the application on the server: how many
                    \* of srvTx were open when it was made, 0 when it has none
          appSp,    \* the same as the application sees it: how many blocks
                    \* it was in, 0 when it holds none
          clock, faults,                  \* of the running call
          sent, connects, resentAfter, allowed, \* history of the last call
          lost,     \* a query of it reached the server outside any transaction,
                    \* from inside a block
          rec,      \* with Records, the deepest level of cur where a statement of the
                    \* application enrolled a record, 0 for none
          stale,    \* a popped restart child had such a record, and its after_rollback has not run
          write,    \* a returned write: enclosing block and server level
          misplaced \* its COMMIT, of a transaction that sent queries, reached
                    \* a connection that has no transaction

\* without the COMMIT as a query, the end of a block dirties its parent with
\* no round trip, also on a connection a rescued error left closed
ASSUME Rescues => CommitQueries
\* a block that a deadlock is raised in is left through rollback_transaction
\* or rescues it, and the two designs are about what a deadlock leaves
ASSUME Deadlocks => Rescues
ASSUME AbortedNotRestorable => AbortsTransaction
ASSUME Subscribers \subseteq {"start", "restore", "restart"}
ASSUME RaisesAfterBegins => AbortsTransaction
ASSUME RaisesBeforeSend => AbortsTransaction
ASSUME EagerOnStack \in {"none", "guard", "double"}
ASSUME RestartBegin \in {"none", "pr", "incomplete", "resume"}
ASSUME VerifyResult \in {"mark", "keep", "recent"}
ASSUME RestartEvents \in {"none", "real", "ensure", "no_ensure"}

srv == <<srvTx, srvSp>>
app == <<appTx, appSp>>
env == <<clock, faults>>
hist == <<sent, connects, resentAfter, allowed, lost, misplaced>>
history == <<hist, write>>
vars == <<rec, stale, write, stack, exc, result, ad, tms, cur, srv, app, env, hist>>
SrvGone == srvTx' = 0 /\ srvSp' = 0   \* the server lost the connection

\* committing is @committing_dirty
EmptyTm == [txs |-> <<>>, unmat |-> FALSE, busy |-> FALSE, committing |-> FALSE]
Blank == [m |-> "", pc |-> "start", kind |-> "", ar |-> FALSE, mt |-> FALSE,
          hasB |-> FALSE, left |-> 0, dl |-> 0, rcn |-> FALSE, r |-> FALSE,
          tm |-> 0, i |-> 0, restore |-> FALSE, old |-> 0, saved |-> FALSE,
          wasBusy |-> FALSE, j |-> FALSE, keep |-> 0, wrote |-> FALSE,
          err |-> "none"]
\* kind: "app", "config", "begin" or "savepoint", and for the savepoint of
\* the application "usp" (SAVEPOINT), "resp" (the same, sent by a restore),
\* "rbsp" (ROLLBACK TO SAVEPOINT) and "relsp" (RELEASE SAVEPOINT), and for
\* commit_transaction "commit" (COMMIT) and "release" (the RELEASE SAVEPOINT
\* of a transaction, where i is how many transactions and savepoints the
\* server has open when it has that one), and for rollback_transaction
\* "rollback" (ROLLBACK), "chain" (ROLLBACK AND CHAIN, the restart of a real
\* transaction on MySQL), "rbtx" (the ROLLBACK TO SAVEPOINT of a
\* transaction, with i as for "release") and "rstx" (the same, as the
\* restart of a savepoint, which stays); "bare" is a query of the
\* application with materialize_transactions: false; ar and mt are
\* allow_retry and materialize_transactions
Query(kind, ar, mt) == [Blank EXCEPT !.m = "query", !.kind = kind, !.ar = ar, !.mt = mt]
Verify == [Blank EXCEPT !.m = "verify"]
\* a subscriber of start_transaction.active_record, or of
\* transaction.active_record when the outcome is :restart
Subscriber == [Blank EXCEPT !.m = "sub"]
Reconnect(restore) == [Blank EXCEPT !.m = "reconnect", !.restore = restore]
\* begin_db_transaction: query_command("BEGIN", allow_retry: true,
\* materialize_transactions: false). The SAVEPOINT of a transaction was
\* create_savepoint, query_command with its defaults. Since #60319 it is
\* materialize_transactions, then query_command with materialize_transactions:
\* false, in create_savepoint and, since #60349, in begin_savepoint_transaction.
\* Either way it materializes first (QStart). Without that, a direct
\* create_savepoint or an eager savepoint on a lazy parent would send
\* SAVEPOINT with no BEGIN before it, which PostgreSQL rejects. Each SAVEPOINT
\* of a transaction block the model sends follows its parent's BEGIN, so it
\* cannot tell the two apart. With Eager it has the eager savepoint, and
\* QSend has the server reject a SAVEPOINT with no BEGIN.
RollbackQuery == Query("rollback", RollbackRetries, ~RollbackRetries)
BeginQuery(kind) == IF kind = "real" THEN Query("begin", TRUE, FALSE)
                                     ELSE Query("savepoint", FALSE, ~SavepointKeepsClean)

Top == stack[Len(stack)]
At(m, pc) == stack # <<>> /\ exc = "none" /\ Top.m = m /\ Top.pc = pc
Raised(ms) == stack # <<>> /\ exc # "none" /\ Top.m \in ms
SetTop(f) == stack' = [stack EXCEPT ![Len(stack)] = f]
Call(f, callee) == stack' = Append([stack EXCEPT ![Len(stack)] = f], callee)
\* an event is instrumented, and the method goes on as f
Notify(ev, f) == IF ev \in Subscribers THEN Call(f, Subscriber) ELSE SetTop(f)
\* return, or raise e, to the caller; the application gets it as `result`
Finish(e) == /\ stack' = SubSeq(stack, 1, Len(stack) - 1)
             /\ IF Len(stack) = 1
                  THEN result' = (IF e = "none" THEN "ok" ELSE e) /\ exc' = "none"
                  ELSE exc' = e /\ UNCHANGED result

Txs(m) == tms[m].txs
\* A RestartParentTransaction delegates materialize! and materialized? to its
\* parent: the transaction that has the BEGIN or SAVEPOINT of the i-th one
Owner(m, i) == LET S == {j \in 1..i : Txs(m)[j].kind # "restart"}
               IN CHOOSE j \in S : \A k \in S : k <= j
Mat(m, i) == Txs(m)[Owner(m, i)].mat
SpDirties == UserSavepoint = "dirties"
SpResent == UserSavepoint \in {"resent", "resent_no_restart"}
\* the adapter remembers, in usp, the transaction a savepoint was made in
SpTracked == UserSavepoint \in {"resent", "resent_no_restart", "no_restore"}
Restartable(t) == t.joinable /\ ~t.dirty
                  /\ ~(UserSavepoint \in {"resent_no_restart", "no_restore"} /\ t.usp)
\* fin: @instrumenter.finish(:restart) was called and @instrumenter.start
\* was not, yet. A restart without ROLLBACK AND CHAIN whose BEGIN raised leaves the
\* transaction materialized? with an instrumenter that is finished: the
\* next finish, of a restore (RLoop), a restart (XRestart), a rollback or a
\* commit, raises InstrumentationNotStartedError
Unstarted(t) == t.kind # "restart" /\ t.mat /\ t.fin
\* TransactionManager#aborted?: a transaction on the stack is invalidated
Aborted(m) == \E i \in 1..Len(Txs(m)) : Txs(m)[i].inval
Restorable(m) == ~tms[m].committing /\ ~(AbortedNotRestorable /\ Aborted(m))
                 /\ \A i \in 1..Len(Txs(m)) :
                   ~Txs(m)[i].dirty /\ ~(UserSavepoint = "no_restore" /\ Txs(m)[i].usp)
\* invalidate_transaction after a TransactionRollbackError, with
\* savepoint_errors_invalidate_transactions? true, and then the failed query
\* dirties the current transaction, when it materializes (mt). TransactionState#invalidate! invalidates
\* the children too, and each transaction is a child of the one below it, so
\* what is invalidated is the stack from one transaction up. Before
\* rails/rails#60608: current_transaction.invalidate!, the last one. Since:
\* TransactionManager#abort!, from the first transaction that is dirty?, or
\* the last, when only RestartParentTransactions are between it and the
\* first of the stack, and else the whole stack.
Invalidated(mt) ==
  LET ts == Txs(cur)  n == Len(ts)
      D == {i \in 1..n : ts[i].dirty}
      index == IF D = {} THEN n ELSE CHOOSE i \in D : \A k \in D : i <= k
      from == IF ~AbortsTransaction THEN n
              ELSE IF index > 1 /\ \A k \in 2..index : ts[k].kind = "restart" THEN index
              ELSE 1
      \* #60655 skips rolled-back children in TransactionState#invalidate!.
      \* A direct abort! on the top transaction still invalidates it.
      rolled == RestartEvents # "none" /\ from < n /\ ts[n].kind = "restart"
                /\ stack[1].m = "rollback" /\ stack[1].pc = "restart" /\ ~stack[1].saved
  IN [tms EXCEPT ![cur].txs = [i \in 1..n |-> [ts[i] EXCEPT !.inval = @ \/ (i >= from /\ ~(rolled /\ i = n)),
                                                            !.dirty = @ \/ (mt /\ i = n)]]]
\* the restore of the i-th transaction, which has a BEGIN or SAVEPOINT, sends
\* the savepoint of the application next: it was made in that transaction or
\* in one that restarts it
ResendsAfter(m, i) == SpResent /\ \E j \in i..Len(Txs(m)) : Owner(m, j) = i /\ Txs(m)[j].usp
CanRestore == ~(Fix59567 /\ ad.configuring) /\ Restorable(cur)
Skip(ar, rcn) == \/ ad.verified /\ ad.raw # "nil" /\ ~ad.needs
                 \/ ~ad.needs /\ ad.raw # "nil" /\ ad.recent
                 \/ IF rcn THEN ~ad.needs /\ ar ELSE TRUE
Dirtied == IF Txs(cur) = <<>> THEN tms
           ELSE [tms EXCEPT ![cur].txs[Len(Txs(cur))].dirty = TRUE]
Ticks == IF Timed /\ clock < MaxClock THEN {clock, clock + 1} ELSE {clock}
Expired(dl, c) == Timed /\ dl < c
Max(a, b) == IF a > b THEN a ELSE b

NoWrite == [block |-> 0, level |-> 0]
Init == /\ write = NoWrite /\ stale = FALSE /\ rec = 0
        /\ stack = <<>> /\ exc = "none" /\ result = "none"
        /\ ad = [raw |-> "nil", verified |-> FALSE, needs |-> FALSE,
                 recent |-> FALSE, configuring |-> FALSE, thrown |-> FALSE]
        /\ tms = <<EmptyTm>> /\ cur = 1 /\ srvTx = 0 /\ appTx = 0
        /\ srvSp = 0 /\ appSp = 0
        /\ clock = 0 /\ faults = 0
        /\ sent = 0 /\ connects = 0 /\ resentAfter = 0 /\ allowed = 0 /\ lost = FALSE
        /\ misplaced = FALSE

\* Choose any successful write of a restart notification (finish or start).
\* It belongs to the enclosing block, not necessarily current_transaction.
\* Follow it through RELEASE and nested commits. A server loss or rollback
\* can erase the row (level 0); the obligation survives until its block
\* rolls back, fails to commit or commits into the enclosing block.
TrackWrite ==
  IF ~Records THEN UNCHANGED write
  ELSE IF write.block = 0
    THEN \/ UNCHANGED write
         \/ /\ At("sub", "done") /\ stack[Len(stack) - 1].pc = "restart"
            /\ write' = [block |-> appTx - 1, level |-> srvTx]
  ELSE IF At("commit", "done") /\ write.block > appTx
    THEN write' = IF Top.err # "none" \/ Top.saved THEN NoWrite
                  ELSE IF appTx > 0 THEN [write EXCEPT !.block = appTx]
                  ELSE IF write.level = 0 THEN [write EXCEPT !.block = MaxTx + 1] ELSE NoWrite
  ELSE IF (Raised({"commit"}) /\ write.block > appTx')
          \/ (appTx' < appTx /\ write.block > appTx' /\ ~At("commit", "pop"))
    THEN write' = NoWrite
  ELSE IF At("query", "send") /\ exc' = "none" /\ Len(stack') < Len(stack)
    THEN write' = CASE Top.kind = "release" /\ write.level = Top.i -> [write EXCEPT !.level = @ - 1]
                    [] Top.kind \in {"rollback", "chain"}
                       \/ (Top.kind \in {"rstx", "rbtx"} /\ write.level >= Top.i) -> [write EXCEPT !.level = 0]
                    [] OTHER -> write
  ELSE IF srvTx' = 0 /\ srvTx > 0 THEN write' = [write EXCEPT !.level = 0]
  ELSE UNCHANGED write

\* --- a query: QueryIntent#execute! and #execute_intent ---------------------
QStart ==
  /\ At("query", "start")
  /\ IF Top.mt \/ (Top.kind = "savepoint" /\ ~BareSavepoint) \/ Top.kind = "usp"
       THEN Call([Top EXCEPT !.pc = "ready"], [Blank EXCEPT !.m = "mat", !.tm = cur])
       ELSE SetTop([Top EXCEPT !.pc = "ready"])
  /\ UNCHANGED <<exc, result, ad, tms, cur, srv, app, env, history>>

\* ensure_connection_ready: connect! if !connected? && reconnect_can_restore_state?
\* A lost connection can look connected, or the adapter can already know
\* it is closed. #60658 raises only for nil, not for a closed object.
QReady ==
  /\ At("query", "ready")
  /\ \E closed \in IF Closed /\ ad.raw = "lost" /\ ad.needs THEN BOOLEAN ELSE {FALSE} :
       IF (ad.raw = "nil" \/ closed) /\ CanRestore
         THEN Call([Top EXCEPT !.pc = "ready2"], Verify) /\ UNCHANGED <<exc, result>>
       ELSE IF RaisesWithoutConnection /\ ad.raw = "nil" THEN Finish("conn")
       ELSE SetTop([Top EXCEPT !.pc = "ready2"]) /\ UNCHANGED <<exc, result>>
  /\ UNCHANGED <<ad, tms, cur, srv, app, env, history>>

\* ... then verify! unless skip_verification?
QReady2 ==
  /\ At("query", "ready2")
  /\ LET f == [Top EXCEPT !.pc = "send", !.r = CanRestore]
     IN IF Skip(Top.ar, CanRestore) THEN SetTop(f) ELSE Call(f, Verify)
  /\ UNCHANGED <<exc, result, ad, tms, cur, srv, app, env, history>>

\* intent.retry_budget ||= build_retry_budget, perform_query, and what
\* deliver_result, deliver_failure and pump_retries do with the outcome.
\* A retry here always follows a connection error and a reconnect. #60315:
\* when the retry finds the budget expired after ensure_connection_ready,
\* abandon_retry raises the error that led to it, dirtying the transaction,
\* and the query is not sent. This frame is the QueryIntent path.
\* with_raw_connection does not materialize again before a retry, but checks
\* the deadline at the same point, after the reconnect with nothing between
\* it and the send, so for DeadlineRespected the two paths are the same.
QSend ==
  /\ At("query", "send")
  /\ LET f == IF Top.hasB THEN Top
              ELSE [Top EXCEPT !.hasB = TRUE, !.left = IF Top.ar THEN Retries ELSE 0,
                               !.dl = clock + Deadline, !.rcn = Top.r]
         own == IF f.kind = "app" THEN 1 ELSE 0   \* "sub": see `lost` below
         \* the server raises: a SAVEPOINT outside any transaction, or a
         \* savepoint it does not have (StatementInvalid)
         \* MySQL, which is what Deadlocks is about, takes a SAVEPOINT outside
         \* any transaction and does nothing (MariaDB 11.4.13)
         rejects == \/ f.kind \in {"savepoint", "usp", "resp"} /\ srvTx = 0 /\ (~Deadlocks \/ RollbackRetries)
                    \/ f.kind \in {"rbsp", "relsp"} /\ srvSp = 0
         Fail(e, c) ==
           \* downgrade_connection_after_error, then attempt_retry
           /\ ad' = [ad EXCEPT !.verified = FALSE, !.recent = FALSE, !.needs = @ \/ e = "conn",
                               !.raw = IF @ = "nil" THEN "nil" ELSE "lost"]
           /\ SrvGone
           /\ IF e = "conn" /\ f.left > 0 /\ ~Expired(f.dl, c) /\ f.rcn
                THEN /\ SetTop([f EXCEPT !.left = @ - 1, !.rcn = FALSE, !.pc = "start"])
                     /\ UNCHANGED <<exc, result, tms>>
                ELSE /\ tms' = IF f.mt THEN Dirtied ELSE tms
                     /\ Finish(e)
     \* #60658: raise_if_aborted once more after ensure_connection_ready,
     \* whose verify! may have restored a transaction, with the
     \* start_transaction.active_record event of each BEGIN it sent
     IN IF RaisesBeforeSend /\ Top.mt /\ Aborted(cur)
          THEN /\ Finish("aborted")
               /\ UNCHANGED <<ad, tms, srv, env, sent, resentAfter>>
        ELSE IF RecheckDeadline /\ Top.hasB /\ Expired(Top.dl, clock)
          THEN /\ tms' = IF f.mt THEN Dirtied ELSE tms
               /\ Finish("conn")
               /\ UNCHANGED <<ad, srv, env, sent, resentAfter>>
          ELSE \E c \in Ticks :
            /\ clock' = c
            /\ resentAfter' = IF Top.hasB THEN Max(resentAfter, clock - (Top.dl - Deadline))
                                         ELSE resentAfter
            /\ \/ /\ ad.raw = "live" /\ c = clock /\ rejects
                  /\ Finish("internal")
                  /\ UNCHANGED <<ad, tms, srv, faults, sent>>
               \* the RELEASE SAVEPOINT of a transaction whose savepoint the
               \* server does not have: StatementInvalid too, told apart
               \/ /\ ad.raw = "live" /\ c = clock /\ f.kind = "release" /\ srvTx < f.i
                  /\ Finish("rejected")
                  /\ UNCHANGED <<ad, tms, srv, faults, sent>>
               \* the same for the ROLLBACK TO SAVEPOINT of a transaction
               \/ /\ ad.raw = "live" /\ c = clock /\ f.kind \in {"rbtx", "rstx"} /\ srvTx < f.i
                  /\ Finish("internal")
                  /\ UNCHANGED <<ad, tms, srv, faults, sent>>
               \* Deadlocked, a TransactionRollbackError: the server rolled
               \* the whole transaction back, as MySQL does, and the
               \* connection is fine. perform_sync_attempt calls
               \* invalidate_transaction, and deliver_failure then
               \* downgrade_connection_after_error, where the query is not
               \* retryable in a transaction that is invalidated, and dirties
               \* the transaction. A query of the application deadlocks, and
               \* a COMMIT, as where a cluster certifies the transaction
               \* then: commit_transaction popped it, so abort! finds an
               \* empty stack, and nothing is invalidated, so the error
               \* counts as one a query may be retried after and the
               \* connection is not downgraded.
               \* RollbackRetries is the SQLite variant: its server does
               \* not roll the whole transaction back on a deadlock.
               \/ /\ Deadlocks /\ ~RollbackRetries /\ ad.raw = "live" /\ c = clock
                  /\ \/ f.kind \in {"app", "bare", "sub"} /\ Txs(cur) # <<>>
                     \/ f.kind = "sub" /\ srvTx > 0
                     \/ f.kind = "commit"
                  \* with an empty stack current_transaction is the
                  \* NullTransaction, which is not invalidated: the
                  \* connection is not downgraded
                  /\ ad' = IF Txs(cur) = <<>> THEN ad
                            ELSE [ad EXCEPT !.verified = FALSE, !.recent = FALSE]
                  /\ SrvGone
                  /\ tms' = Invalidated(f.mt)
                  /\ Finish("deadlock")
                  /\ UNCHANGED <<faults, sent>>
               \/ /\ ad.raw = "live" /\ c = clock /\ ~rejects
                  /\ ~(f.kind \in {"release", "rbtx", "rstx"} /\ srvTx < f.i)
                  /\ ad' = [ad EXCEPT !.verified = TRUE, !.recent = TRUE]
                  /\ srvTx' = IF f.kind = "savepoint" /\ srvTx = 0 THEN 0
                              ELSE IF f.kind \in {"begin", "savepoint"} /\ srvTx <= MaxTx
                                THEN srvTx + 1
                              ELSE IF f.kind \in {"commit", "rollback"} THEN 0
                              ELSE IF f.kind = "chain" THEN 1
                              ELSE IF f.kind = "rstx" THEN f.i
                              ELSE IF f.kind \in {"release", "rbtx"} THEN f.i - 1 ELSE srvTx
                  /\ srvSp' = IF f.kind \in {"usp", "resp"} THEN srvTx
                               ELSE IF f.kind \in {"relsp", "commit", "rollback", "chain"} THEN 0
                               ELSE IF f.kind \in {"release", "rbtx", "rstx"} /\ srvSp >= f.i THEN 0
                               ELSE srvSp
                  /\ sent' = sent + own
                  /\ tms' = IF f.mt THEN Dirtied ELSE tms
                  /\ Finish("none")
                  /\ UNCHANGED faults
               \/ /\ ad.raw = "live" /\ faults < MaxFaults    \* dropped: it may have run
                  /\ faults' = faults + 1 /\ sent' = sent + own
                  /\ Fail("conn", c)
               \/ /\ ad.raw = "lost" /\ Fail("conn", c) /\ UNCHANGED <<faults, sent>>
               \/ /\ ad.raw = "nil" /\ Fail("internal", c) /\ UNCHANGED <<faults, sent>>
  \* the statement of a subscriber reached the server when it returned, or
  \* when its round trip was dropped
  /\ LET reached == \/ sent' > sent
                    \/ /\ Top.kind = "sub"
                       /\ \/ faults' > faults
                          \/ Len(stack') < Len(stack) /\ exc' = "none"
     IN lost' = (lost \/ (reached /\ srvTx = 0 /\ appTx > 0))
  \* a COMMIT is never the call itself, so it returned when the stack is
  \* shorter and nothing is being raised
  /\ misplaced' = (misplaced \/ (Top.kind = "commit" /\ Top.wrote /\ srvTx = 0
                                  /\ Len(stack') < Len(stack) /\ exc' = "none"))
  /\ UNCHANGED <<cur, app, connects, allowed>>
  /\ TrackWrite

\* --- TransactionManager#materialize_transactions ----------------------------
MStart ==
  /\ At("mat", "start")
  \* rails/rails#60608: raise_if_aborted, TransactionAborted
  \* neither this nor the next test is made again after the verify! (r)
  /\ IF ~Top.r /\ AbortsTransaction /\ Aborted(Top.tm)
       THEN Finish("aborted") /\ UNCHANGED tms
     ELSE IF ~Top.r /\ (tms[Top.tm].busy \/ ~tms[Top.tm].unmat)
       THEN Finish("none") /\ UNCHANGED tms
     ELSE IF RestoresFirst /\ ~Top.r /\ \E i \in 1..Len(Txs(Top.tm)) : Txs(Top.tm)[i].pending
       \* #60593: a transaction a failed reconnect left @restoring is
       \* restored, by verify!, before anything is materialized
       \* (r: it has done so)
       THEN Call([Top EXCEPT !.r = TRUE], Verify) /\ UNCHANGED <<exc, result, tms>>
       ELSE /\ tms' = [tms EXCEPT ![Top.tm].busy = TRUE]
            /\ SetTop([Top EXCEPT !.pc = "loop", !.i = 1])
            /\ UNCHANGED <<exc, result>>
  /\ UNCHANGED <<ad, cur, srv, app, env, history>>

MLoop ==
  /\ At("mat", "loop")
  /\ LET m == Top.tm  i == Top.i
     IN IF i > Len(Txs(m))
          \* rails/rails#60625: raise_if_aborted again, after the BEGINs, whose
          \* start_transaction.active_record event a subscriber may have
          \* rescued a deadlock in
          THEN /\ tms' = [tms EXCEPT ![m].busy = FALSE, ![m].unmat = FALSE]
               /\ Finish(IF RaisesAfterBegins /\ Aborted(m) THEN "aborted" ELSE "none")
          ELSE /\ IF Mat(m, i) \/ (SkipsRestoring /\ Txs(m)[i].pending)
                    THEN SetTop([Top EXCEPT !.i = i + 1])
                  ELSE Call([Top EXCEPT !.pc = "done"], BeginQuery(Txs(m)[Owner(m, i)].kind))
               /\ UNCHANGED <<exc, result, tms>>
  /\ UNCHANGED <<ad, cur, srv, app, env, history>>

\* Transaction#materialize! after its BEGIN: @materialized = true and
\* @instrumenter.start, which raises when it had started. pending is
\* @restoring, which only restore! clears; clearing it here too changes
\* nothing, since restore! sets it first whenever @materialized is true.
\* @instrumenter.start instruments start_transaction.active_record.
Materialized(m, o, ev, next) ==
  IF Txs(m)[o].mat
    THEN exc' = "internal" /\ UNCHANGED <<stack, tms>>
    ELSE /\ tms' = [tms EXCEPT ![m].txs[o].mat = TRUE, ![m].txs[o].pending = FALSE]
         /\ Notify(ev, next) /\ UNCHANGED exc

MDone ==
  /\ At("mat", "done")
  /\ Materialized(Top.tm, Owner(Top.tm, Top.i), "start", [Top EXCEPT !.pc = "loop", !.i = @ + 1])
  /\ UNCHANGED <<result, ad, cur, srv, app, env, history>>

MRescue ==
  /\ Raised({"mat"})
  /\ tms' = [tms EXCEPT ![Top.tm].busy = FALSE]
  /\ Finish(exc)
  /\ UNCHANGED <<ad, cur, srv, app, env, history>>

\* --- verify!, which connect! is ----------------------------------------------
VStart ==
  /\ At("verify", "start")
  /\ \E c \in Ticks :
       \/ /\ ad.needs \/ ad.raw = "nil"                 \* no ping
          /\ c = clock
          /\ Call([Top EXCEPT !.pc = "end"], Reconnect(TRUE))
          /\ UNCHANGED <<exc, result, ad, srv, env>>
       \/ /\ ~ad.needs /\ ad.raw = "live" /\ c = clock  \* active?
          /\ ad' = [ad EXCEPT !.verified = TRUE, !.recent = TRUE]
          /\ Finish("none")
          /\ UNCHANGED <<srv, env>>
       \/ /\ ~ad.needs                                  \* the ping fails
          /\ \/ ad.raw = "lost" /\ UNCHANGED faults
             \/ ad.raw = "live" /\ faults < MaxFaults /\ faults' = faults + 1
          /\ clock' = c
          /\ ad' = [ad EXCEPT !.raw = "lost"]
          /\ SrvGone
          /\ Call([Top EXCEPT !.pc = "end"], Reconnect(TRUE))
          /\ UNCHANGED <<exc, result>>
  /\ UNCHANGED <<tms, cur, app, hist>>
  /\ TrackWrite

\* A subscriber can lose the connection during the restore and rescue the
\* error. Do not overwrite downgrade_connection_after_error on return.
VEnd ==
  /\ At("verify", "end")
  /\ ad' = IF ad.needs /\ VerifyResult # "mark"
             THEN IF VerifyResult = "keep" THEN ad ELSE [ad EXCEPT !.recent = TRUE]
             ELSE [ad EXCEPT !.verified = TRUE, !.recent = TRUE]
  /\ Finish("none")
  /\ UNCHANGED <<tms, cur, srv, app, env, history>>

\* --- reconnect! --------------------------------------------------------------
\* build_retry_budget, and attempt_configure_connection sets
\* @configuring_connection. Since #60564 (RefusesThrownAway) it raises
\* ConnectionNotEstablished first on a connection that was thrown away, and
\* since #60351 (DirtyVerify "raises") ConnectionFailed when it restores
\* transactions that are not restorable? Since #60562 (KeepTxOnFailure)
\* keep_transactions_on_failure remembers @transaction_manager (keep).
RStart ==
  /\ At("reconnect", "start")
  /\ IF RefusesThrownAway /\ ad.thrown
       THEN Finish("conn") /\ UNCHANGED ad
     ELSE IF Top.restore /\ DirtyVerify = "raises" /\ ~Restorable(cur)
       THEN /\ ad' = [ad EXCEPT !.verified = FALSE]
            /\ Finish("conn")
       ELSE /\ SetTop([Top EXCEPT !.pc = "connect", !.left = Retries, !.dl = clock + Deadline,
                                  !.saved = ad.configuring, !.keep = cur])
            /\ ad' = [ad EXCEPT !.configuring = TRUE]
            /\ UNCHANGED <<exc, result>>
  /\ UNCHANGED <<tms, cur, srv, app, env, history>>

\* `reconnect`, then reset_transaction(restore:) sets the transactions aside
RConnect ==
  /\ At("reconnect", "connect")
  /\ \E c \in Ticks :
       /\ clock' = c
       /\ connects' = connects + 1
       /\ SrvGone
       /\ \/ /\ c = clock
             /\ ad' = [ad EXCEPT !.raw = "live", !.needs = FALSE, !.verified = TRUE, !.recent = TRUE]
             /\ tms' = Append(tms, EmptyTm)
             /\ cur' = Len(tms) + 1
             /\ SetTop([Top EXCEPT !.pc = "configure",
                                   !.old = IF Top.restore /\ Restorable(cur) THEN cur ELSE 0])
             /\ UNCHANGED <<exc, faults>>
          \/ /\ faults < MaxFaults
             /\ faults' = faults + 1
             /\ ad' = [ad EXCEPT !.raw = "nil"]
             /\ exc' = "conn"
             /\ UNCHANGED <<stack, tms, cur>>
  /\ UNCHANGED <<result, app, sent, resentAfter, allowed, lost, misplaced>>
  /\ TrackWrite

\* configure_connection: no query, or one
RConfigure ==
  /\ At("reconnect", "configure")
  /\ \/ SetTop([Top EXCEPT !.pc = "restore"])
     \/ \E ar \in BOOLEAN : Call([Top EXCEPT !.pc = "restore"], Query("config", ar, FALSE))
  /\ UNCHANGED <<exc, result, ad, tms, cur, srv, app, env, history>>

\* the end of reset_transaction: @transaction_manager = old_state, and
\* restore_transactions, which does nothing unless restorable?
\* Since #60330 (RestoreGuard) its loop runs with @materializing_transactions
\* (busy) set, and an ensure puts back the value it found. A
\* materialize_transactions further up the stack may have set it already,
\* when the BEGIN it sent is what reconnects.
RRestore ==
  /\ At("reconnect", "restore")
  /\ IF Top.old # 0
       THEN /\ cur' = Top.old
            /\ IF Restorable(Top.old)
                 THEN /\ SetTop([Top EXCEPT !.pc = "rloop", !.i = 1, !.wasBusy = tms[Top.old].busy])
                      /\ tms' = IF RestoreGuard = "none" THEN tms
                                 ELSE [tms EXCEPT ![Top.old].busy = TRUE]
                 ELSE SetTop([Top EXCEPT !.pc = "finish"]) /\ UNCHANGED tms
       ELSE SetTop([Top EXCEPT !.pc = "finish"]) /\ UNCHANGED <<cur, tms>>
  /\ UNCHANGED <<exc, result, ad, srv, app, env, history>>

\* the ensure of that loop, when the frame f is in it
Unguarded(f) ==
  IF RestoreGuard = "none" \/ f.pc \notin {"rloop", "rdone", "rsp"} THEN tms
  ELSE [tms EXCEPT ![f.old].busy = RestoreGuard = "kept" /\ f.wasBusy]

\* Transaction#restore! for each: if materialized?, then incomplete!,
\* @materialized = false and @restoring = true; if @restoring, materialize!
\* and @restoring = false
RLoop ==
  /\ At("reconnect", "rloop")
  /\ LET m == Top.old  i == Top.i  t == Txs(m)[i]
         skip == SetTop([Top EXCEPT !.i = i + 1]) /\ UNCHANGED <<exc, tms>>
     IN IF i > Len(Txs(m))
          THEN /\ tms' = Unguarded(Top)
               /\ IF RestoreRaises /\ Aborted(m)
                    THEN exc' = "aborted" /\ UNCHANGED stack
                    ELSE SetTop([Top EXCEPT !.pc = "finish"]) /\ UNCHANGED exc
        ELSE IF t.kind = "restart"
          \* #60312 makes its restore! a no-op. Before, materialized? was its
          \* parent's, its own instrumenter never started, and incomplete! raised
          THEN IF Mat(m, i) /\ ~RestartSkipsRestore
                 THEN exc' = "internal" /\ UNCHANGED <<stack, tms>>
                 ELSE skip
        ELSE IF ~(t.mat \/ t.pending) THEN skip
        \* incomplete! finishes an instrumenter that a restart has finished
        \* and not started again: InstrumentationNotStartedError
        ELSE IF t.mat /\ t.fin THEN exc' = "unstarted" /\ UNCHANGED <<stack, tms>>
        ELSE /\ tms' = [tms EXCEPT ![m].txs[i].mat = FALSE, ![m].txs[i].pending = RestoreResumes]
             /\ Call([Top EXCEPT !.pc = "rdone"], BeginQuery(t.kind))
             /\ UNCHANGED exc
  /\ UNCHANGED <<result, ad, cur, srv, app, env, history>>

RDone ==
  /\ At("reconnect", "rdone")
  /\ Materialized(Top.old, Top.i, "restore", IF ResendsAfter(Top.old, Top.i) THEN [Top EXCEPT !.pc = "rsp"]
                                  ELSE [Top EXCEPT !.pc = "rloop", !.i = @ + 1])
  /\ UNCHANGED <<result, ad, cur, srv, app, env, history>>

\* a design: restore! sends the SAVEPOINT of the application again, and
\* nothing else, so it neither materializes nor dirties
RSavepoint ==
  /\ At("reconnect", "rsp")
  /\ Call([Top EXCEPT !.pc = "rloop", !.i = @ + 1], Query("resp", FALSE, FALSE))
  /\ UNCHANGED <<exc, result, ad, tms, cur, srv, app, env, history>>

RFinish ==
  /\ At("reconnect", "finish")
  /\ ad' = [ad EXCEPT !.configuring = Top.saved]
  /\ Finish("none")
  /\ UNCHANGED <<tms, cur, srv, app, env, history>>

\* the rescue of reconnect!: backoff and retry, or attempt_configure_connection
\* calls disconnect! and raises. #60301 puts old_state back in a rescue of
\* reset_transaction. The model does it here, on the retry: when reconnect!
\* gives up, disconnect! resets the transactions anyway, and a restore! that
\* raises runs after the swap at the end of reset_transaction, when cur is
\* Top.old already. Since #60562 (KeepTxOnFailure) the rescue of
\* keep_transactions_on_failure then puts back the TransactionManager that
\* reconnect!(restore_transactions: true) found and sets @needs_reconnect;
\* before, the empty one of disconnect! stayed.
RRescue ==
  /\ Raised({"reconnect"})
  \* #60658 (RetryChecksRestorable): no retry when the transactions that
  \* are restored are not restorable? any more, as after a subscriber of a
  \* restore's start_transaction.active_record wrote. @transaction_manager
  \* is the old one again by then, when there was one to restore.
  /\ IF /\ exc = "conn" /\ Top.left > 0 /\ ~Expired(Top.dl, clock)
        /\ ~(RetryChecksRestorable /\ Top.restore
             /\ ~Restorable(IF Top.old # 0 THEN Top.old ELSE cur))
       THEN /\ \E c \in Ticks : clock' = c
            /\ SetTop([Top EXCEPT !.pc = "connect", !.left = @ - 1])
            /\ exc' = "none"
            /\ cur' = IF KeepTxOnRetry /\ Top.old # 0 THEN Top.old ELSE cur
            /\ tms' = Unguarded(Top)
            /\ UNCHANGED <<result, ad, srv>>
       ELSE /\ LET keeps == KeepTxOnFailure /\ Top.restore
               IN /\ ad' = [ad EXCEPT !.raw = "nil", !.verified = FALSE, !.needs = keeps /\ ~(RestoreRaises /\ exc = "aborted"),
                                      !.recent = FALSE, !.configuring = Top.saved]
                  /\ tms' = IF keeps THEN Unguarded(Top) ELSE Append(Unguarded(Top), EmptyTm)
                  /\ cur' = IF keeps THEN Top.keep ELSE Len(tms) + 1
            /\ SrvGone
            /\ Finish(exc)
            /\ UNCHANGED clock
  /\ UNCHANGED <<app, faults, hist>>
  /\ TrackWrite

\* --- a subscriber ----------------------------------------------------------
\* It runs nothing, or one statement of the application, query_command with
\* its defaults, and rescues whatever that raises: Deadlocked, a connection
\* error, TransactionAborted.
SubStart ==
  /\ At("sub", "start")
  /\ \/ Finish("none")
     \* A finish subscriber can itself raise. Both restart paths have
     \* popped the child and finished the parent's event by now.
     \/ /\ RestartEvents \in {"ensure", "no_ensure"}
        /\ stack[Len(stack) - 1].m = "rollback" /\ stack[Len(stack) - 1].saved
        /\ Txs(cur)[Owner(cur, Len(Txs(cur)))].fin
        /\ Finish("subscriber")
     \/ Call([Top EXCEPT !.pc = "done"], Query("sub", FALSE, TRUE)) /\ UNCHANGED <<exc, result>>
  /\ UNCHANGED <<ad, tms, cur, srv, app, env, history>>

\* One fresh record per successful restart-subscriber write. The enrollment
\* depth is current_transaction (i); equal depths can share one marker.
\* TrackWrite independently follows the row on the server.
SubDone ==
  /\ stack # <<>> /\ Top.m = "sub" /\ (exc # "none" \/ Top.pc = "done")
  /\ LET p == Len(stack) - 1  f == stack[p]  n == Len(Txs(cur))
         rest == SubSeq(stack, 1, p)
     IN IF Records /\ exc = "none" /\ f.m = "rollback" /\ f.pc = "restart"
          THEN stack' = [rest EXCEPT ![p].i = n]
          ELSE stack' = rest
  /\ UNCHANGED tms
  /\ exc' = "none"
  /\ UNCHANGED <<result, ad, cur, srv, app, env, hist>>
  /\ TrackWrite

\* a query or verify! does not rescue what a method it called raised
Unwind ==
  /\ Raised({"query", "verify", "eager", "usp"})
  /\ ~(Top.m = "eager" /\ Top.pc = "direct")
  /\ Finish(exc)
  /\ UNCHANGED <<ad, tms, cur, srv, app, env, history>>

\* --- the application ---------------------------------------------------------
Idle == stack = <<>> /\ result = "none"
StartCall(f) == /\ stack' = <<f>> /\ clock' = 0 /\ faults' = 0
                /\ sent' = 0 /\ connects' = 0 /\ resentAfter' = 0 /\ lost' = FALSE
                /\ misplaced' = FALSE
                \* how often the server may get the application's query
                /\ allowed' = IF f.kind # "app" THEN 0
                              ELSE IF f.ar /\ Restorable(cur) THEN 2 ELSE 1
                /\ UNCHANGED <<exc, result, ad, tms, cur, srv, app, write>>

AppQuery == Idle /\ \E ar \in BOOLEAN :
              \/ StartCall(Query("app", ar, TRUE))
              \/ Deadlocks /\ StartCall(Query("bare", ar, FALSE))
\* verify! by hand, or by a checkout of the pinned connection, in a dirty
\* transaction only with DirtyVerify. Since #60351 the checkout calls verify,
\* which returns there without calling verify!, a stutter step; in a clean
\* transaction it calls verify!, unless @verified or a recent query let it
\* return first.
AppVerify == Idle /\ (DirtyVerify # "none" \/ Restorable(cur)) /\ StartCall(Verify)

\* TransactionManager#begin_transaction, lazy. rails/rails#60608:
\* within_new_transaction raises TransactionAborted first, in AppBeginAborted
AppBegin ==
  /\ Idle /\ Len(Txs(cur)) < MaxTx /\ appTx = Len(Txs(cur))
  /\ ~(AbortsTransaction /\ Aborted(cur))
  /\ \E j \in BOOLEAN :
       LET ts == Txs(cur)  n == Len(ts)
           kind == IF n = 0 THEN "real"
                   ELSE IF Restartable(ts[n]) THEN "restart" ELSE "savepoint"
       IN tms' = [tms EXCEPT ![cur].txs = Append(ts, [kind |-> kind, mat |-> FALSE, dirty |-> FALSE,
                                                     pending |-> FALSE, joinable |-> j, usp |-> FALSE,
                                                     inval |-> FALSE, fin |-> FALSE]),
                             ![cur].unmat = @ \/ ~(kind = "restart" /\ Mat(cur, n))]
  /\ appTx' = appTx + 1
  /\ UNCHANGED <<stack, exc, result, ad, cur, srv, appSp, env, history>>

AppBeginAborted ==
  /\ Idle /\ appTx = Len(Txs(cur)) /\ AbortsTransaction /\ Aborted(cur)
  /\ result' = "aborted"
  /\ UNCHANGED <<stack, exc, ad, tms, cur, srv, app, env, history>>

\* begin_transaction(_lazy: false): materialize! at once, and push when it
\* did not raise. Left out on main: an eager transaction that restarts a parent which
\* is not materialized. Its materialize! is the parent's. For a real
\* transaction that sends BEGIN. For a savepoint, begin_savepoint_transaction
\* materializes that same savepoint first, and it raises as in
\* before_60330, unless BareSavepoint. Nothing in rails/rails begins one.
AppBeginEager ==
  /\ Eager /\ Idle /\ Len(Txs(cur)) < MaxTx /\ appTx = Len(Txs(cur))
  /\ \E j \in BOOLEAN :
       LET ts == Txs(cur)  n == Len(ts)
           kind == IF n = 0 THEN "real"
                   ELSE IF Restartable(ts[n]) THEN "restart" ELSE "savepoint"
       \* Left out with the designs: a parent whose restore is still pending
       \* (@restoring), whose BEGIN the eager restart's own BEGIN would resume.
       IN /\ (kind = "restart" /\ EagerOnStack = "none") => Mat(cur, n)
          /\ kind = "restart" => ~Txs(cur)[Owner(cur, n)].pending
          /\ StartCall([Blank EXCEPT !.m = "eager", !.kind = kind, !.j = j])

EStart ==
  /\ At("eager", "start")
  /\ IF Top.kind = "restart" /\ Mat(cur, Len(Txs(cur))) THEN SetTop([Top EXCEPT !.pc = "push"])
     ELSE IF EagerOnStack # "none"
       THEN Call([Top EXCEPT !.pc = "prepare"], [Blank EXCEPT !.m = "mat", !.tm = cur])
     ELSE Call([Top EXCEPT !.pc = IF "start" \in Subscribers THEN "notify" ELSE "push"],
               BeginQuery(Top.kind))
  /\ UNCHANGED <<exc, result, ad, tms, cur, srv, app, env, history>>

\* #60655: the eager begin materializes the parents first. If it restarts
\* one of them, its materialized? is now true too. Otherwise push before
\* the BEGIN and guard against materializing the stack recursively.
EOnStack ==
  /\ At("eager", "prepare")
  /\ LET n == Len(Txs(cur))
         t == [kind |-> Top.kind, mat |-> FALSE, dirty |-> FALSE, pending |-> FALSE,
               joinable |-> Top.j, usp |-> FALSE, inval |-> FALSE, fin |-> FALSE]
     IN IF Top.kind = "restart" /\ Mat(cur, n) /\ EagerOnStack # "double"
          THEN SetTop([Top EXCEPT !.pc = "push"]) /\ UNCHANGED tms
          ELSE /\ tms' = [tms EXCEPT ![cur].txs = Append(@, t), ![cur].busy = TRUE]
               /\ Call([Top EXCEPT !.pc = "direct"],
                       BeginQuery(IF Top.kind = "restart" THEN Txs(cur)[Owner(cur, n)].kind ELSE Top.kind))
  /\ UNCHANGED <<exc, result, ad, cur, srv, app, env, history>>

EDone ==
  /\ At("eager", "direct") \/ At("eager", "started")
  /\ IF Top.pc = "direct"
       THEN /\ Materialized(cur, Owner(cur, Len(Txs(cur))), "start", [Top EXCEPT !.pc = "started"])
            /\ UNCHANGED <<result, appTx>>
       ELSE /\ tms' = [tms EXCEPT ![cur].busy = FALSE]
            /\ appTx' = appTx + 1
            /\ Finish("none")
  /\ UNCHANGED <<ad, cur, srv, appSp, env, history>>

\* Only the BEGIN itself can raise here: a raising start subscriber is
\* outside the model, unlike a raising finish subscriber in XEnsure.
ERescue ==
  /\ Raised({"eager"}) /\ Top.pc = "direct"
  /\ tms' = [tms EXCEPT ![cur].txs = SubSeq(@, 1, Len(@) - 1), ![cur].busy = FALSE]
  /\ Finish(exc)
  /\ UNCHANGED <<ad, cur, srv, app, env, history>>

\* materialize! goes on after its BEGIN or SAVEPOINT: @instrumenter.start,
\* the start_transaction.active_record event, before begin_transaction
\* pushes the transaction. abort! does not find it on the stack.
ENotify ==
  /\ At("eager", "notify")
  /\ Call([Top EXCEPT !.pc = "push"], Subscriber)
  /\ UNCHANGED <<exc, result, ad, tms, cur, srv, app, env, history>>

EPush ==
  /\ At("eager", "push")
  \* SavepointTransaction.new adds its state to its parent's children before
  \* materialize!, so an abort! during its start event invalidates it too.
  \* The parent was not invalidated before: its SAVEPOINT would have raised.
  /\ LET n == Len(Txs(cur))
         inval == Top.kind = "savepoint" /\ n > 0 /\ Txs(cur)[n].inval
     IN tms' = [tms EXCEPT ![cur].txs = Append(@, [kind |-> Top.kind, mat |-> Top.kind # "restart",
                                                    dirty |-> FALSE, pending |-> FALSE, joinable |-> Top.j,
                                                    usp |-> FALSE, inval |-> inval, fin |-> FALSE])]
  /\ appTx' = appTx + 1
  /\ Finish("none")
  /\ UNCHANGED <<ad, cur, srv, appSp, env, history>>

\* create_savepoint("first") called by the application, in a transaction
\* block and while it holds none, and rollback_to_savepoint("first") or
\* release_savepoint("first") while it holds one, in the block it made it
\* in: from a block nested in that one, either would take the SAVEPOINT of
\* that block with it. Since #60349 ("dirties") create_savepoint is
\* query_command with its defaults, as the other two are. Before it
\* ("clean") it called materialize_transactions and sent SAVEPOINT with
\* materialize_transactions: false.
AppSavepoint ==
  /\ UserSavepoint # "none" /\ Idle /\ appTx > 0 /\ appTx = Len(Txs(cur))
  /\ \E k \in IF appSp = 0 THEN {"usp"} ELSE IF appSp = appTx THEN {"rbsp", "relsp"} ELSE {} :
       StartCall([Blank EXCEPT !.m = "usp", !.kind = k])

UStart ==
  /\ At("usp", "start")
  /\ Call([Top EXCEPT !.pc = "done"], Query(Top.kind, FALSE, Top.kind # "usp" \/ SpDirties))
  /\ UNCHANGED <<exc, result, ad, tms, cur, srv, app, env, history>>

UDone ==
  /\ At("usp", "done")
  /\ appSp' = IF Top.kind = "usp" THEN appTx ELSE IF Top.kind = "relsp" THEN 0 ELSE appSp
  /\ tms' = IF Top.kind # "rbsp" /\ SpTracked /\ Txs(cur) # <<>>
              THEN [tms EXCEPT ![cur].txs[Len(Txs(cur))].usp = Top.kind = "usp"] ELSE tms
  /\ Finish("none")
  /\ UNCHANGED <<ad, cur, srv, appTx, env, history>>

\* commit_transaction or rollback_transaction, without their queries. Only a
\* commit dirties the parent: when the child was dirty, and when it sends
\* RELEASE SAVEPOINT, which is a query on the parent once the child is popped.
\* ROLLBACK TO SAVEPOINT leaves the savepoint on the server, where the next
\* one of that name shadows it: counted as gone. Neither clears
\* @has_unmaterialized_transactions (unmat) when the transaction it pops was
\* never materialized, unless ClearsUnmat. The rollback of a transaction that
\* restarts its parent is the parent's restart: ROLLBACK and BEGIN, or
\* ROLLBACK TO SAVEPOINT, which takes every savepoint made since with it,
\* the application's too. The application gives its savepoint up with the
\* block it made it in.
AppClose ==
  /\ ~Deadlocks /\ Idle /\ Txs(cur) # <<>> /\ appTx = Len(Txs(cur))
  /\ \E commit \in IF CommitQueries THEN {FALSE} ELSE BOOLEAN :
       LET ts == Txs(cur)  n == Len(ts)  t == ts[n]
           rest == SubSeq(ts, 1, n - 1)
           dirties == commit /\ n > 1 /\ (t.dirty \/ (t.kind = "savepoint" /\ t.mat))
           restarts == ~commit /\ t.kind = "restart" /\ Mat(cur, n)
       IN /\ tms' = [tms EXCEPT ![cur].txs = IF dirties THEN [rest EXCEPT ![n - 1].dirty = TRUE]
                                                           ELSE rest,
                                ![cur].unmat = IF ClearsUnmat THEN \E i \in 1..(n - 1) : ~Mat(cur, i)
                                                              ELSE @]
          /\ srvTx' = IF t.kind # "restart" /\ t.mat /\ srvTx > 0 THEN srvTx - 1 ELSE srvTx
          /\ srvSp' = IF srvSp > srvTx' \/ (restarts /\ srvSp = srvTx) THEN 0 ELSE srvSp
  /\ appTx' = appTx - 1
  /\ appSp' = IF appSp > appTx' THEN 0 ELSE appSp
  /\ UNCHANGED <<stack, exc, result, ad, cur, env, history>>

\* commit_transaction with CommitQueries, where the COMMIT of a real
\* transaction and the RELEASE SAVEPOINT of a savepoint are queries:
\* query_command with allow_retry: false and materialize_transactions: true,
\* as on PostgreSQL and MySQL, so the RELEASE dirties the parent. The
\* transaction is popped first, and a dirty one dirties its parent. Since
\* #60105 (CommitGuard) @committing_dirty then makes restorable? false while a
\* transaction that is dirty? commits, so its COMMIT does not reconnect. A
\* transaction that restarts its parent sends nothing, and so does one that
\* is not materialized: the @begin_sent of #60545 is false again once a
\* BEGIN raised, so without interrupts it is true only when @materialized is. The block is over
\* however the commit ends.
AppCommit ==
  /\ CommitQueries /\ Idle /\ Txs(cur) # <<>> /\ appTx = Len(Txs(cur))
  /\ StartCall([Blank EXCEPT !.m = "commit", !.tm = cur])

\* #60597: commit_transaction calls verify before it pops a transaction
\* that is materialized and clean, so a reconnect restores that one too. Not
\* for a transaction that restarts its parent, which sends nothing. The
\* verify is inside the begin whose ensure pops, so the transaction is
\* popped when it raises too (CRescue)
CVerify ==
  /\ At("commit", "start")
  \* rails/rails#60608: raise_if_aborted, before anything is popped, and
  \* within_new_transaction rolls the transaction back and raises
  \* TransactionAborted
  /\ IF AbortsTransaction /\ Aborted(cur)
       THEN SetTop([Blank EXCEPT !.m = "rollback", !.tm = cur, !.err = "aborted"])
  \* verify returns at once when @verified, after a recent query, or when
  \* the transactions are not restorable?
     ELSE IF VerifiesBeforeCommit /\ Txs(cur)[Len(Txs(cur))].kind # "restart"
             /\ Mat(cur, Len(Txs(cur))) /\ Restorable(cur)
             /\ ~ad.verified /\ ~ad.recent
       THEN Call([Top EXCEPT !.pc = "pop"], Verify)
       ELSE SetTop([Top EXCEPT !.pc = "pop"])
  /\ UNCHANGED <<exc, result, ad, tms, cur, srv, app, env, history>>

\* commit_transaction is a method of the TransactionManager the block began
\* in (m), also when the verify left the adapter with another
CStart ==
  /\ At("commit", "pop")
  /\ LET m == Top.tm  ts == Txs(m)  n == Len(ts)  t == ts[n]
         rest == SubSeq(ts, 1, n - 1)
         \* how many the server has open when it has this one
         level == Len(SelectSeq(ts, LAMBDA x : x.kind # "restart"))
         \* saved: Transaction#commit ends in @instrumenter.finish(:commit)
         \* if materialized?, and so does the rollback or the incomplete!
         \* that follows a commit that raised
         f == [Top EXCEPT !.pc = "done", !.saved = Unstarted(t)]
     IN /\ tms' = [tms EXCEPT ![m].txs = IF n > 1 /\ t.dirty THEN [rest EXCEPT ![n - 1].dirty = TRUE]
                                                           ELSE rest,
                              ![m].unmat = IF ClearsUnmat THEN \E i \in 1..(n - 1) : ~Mat(m, i)
                                                          ELSE @,
                              ![m].committing = CommitGuard /\ t.dirty]
        \* #60658: raise_if_aborted once more after the verify of #60597,
        \* which may have restored the transaction. The ensure pops it, and
        \* its rollback sends nothing: it is invalidated
        /\ IF RaisesBeforeSend /\ Aborted(m)
             THEN SetTop([f EXCEPT !.err = "aborted"])
           ELSE IF t.kind # "restart" /\ t.mat
             THEN Call(f, [Query(IF t.kind = "real" THEN "commit" ELSE "release", FALSE, TRUE)
                             EXCEPT !.i = level, !.wrote = t.dirty])
             ELSE SetTop(f)
  /\ appTx' = appTx - 1
  /\ appSp' = IF appSp > appTx' THEN 0 ELSE appSp
  /\ UNCHANGED <<exc, result, ad, cur, srv, env, history>>

CDone ==
  /\ At("commit", "done")
  /\ tms' = [tms EXCEPT ![Top.tm].committing = FALSE]
  /\ Finish(IF Top.saved THEN "unstarted" ELSE Top.err)
  /\ UNCHANGED <<ad, cur, srv, app, env, hist>>
  /\ TrackWrite

\* The ensure of commit_transaction, and what within_new_transaction does
\* when the commit raised. ConnectionFailed invalidates the transaction,
\* which is then not completed, so throw_away! removes the connection from
\* the pool, marks it (#60564) and disconnects it. Any other error rolls the
\* transaction back first. After ConnectionNotEstablished, which a connect
\* that failed or was refused raises and which leaves no connection, that
\* rollback sends nothing and completes the transaction, and the connection
\* stays; a reconnect that failed later, in its restore, raises
\* ConnectionFailed and leaves no connection either. The model has one
\* connection error, so with no connection it allows both, which is more
\* than Ruby does. The connection is in a pool and not pinned: throw_away!
\* does not mark a pinned one, or one of a NullPool. After an error of the server, which here is a RELEASE SAVEPOINT it
\* rejects, the ROLLBACK TO SAVEPOINT is rejected too, and the connection is
\* thrown away. Left out: the reconnect that rollback may try.
CRescue ==
  /\ Raised({"commit"})
  \* when the verify of #60597 raised, the ensure around it pops
  /\ LET popped == IF Top.pc = "pop"
                     THEN [tms EXCEPT ![Top.tm].txs = SubSeq(@, 1, Len(@) - 1)] ELSE tms
     IN
     \/ /\ exc = "conn" /\ ad.raw = "nil"
        /\ tms' = [popped EXCEPT ![Top.tm].committing = FALSE]
        /\ UNCHANGED <<ad, cur, srv>>
     \* a COMMIT that deadlocked: commit_transaction invalidates the
     \* transaction, so its rollback sends nothing and completes it
     \* and so does one whose verify raised InstrumentationNotStartedError:
     \* its ROLLBACK finds no connection, which is rescued
     \/ /\ exc \in {"deadlock", "unstarted"}
        /\ tms' = [popped EXCEPT ![Top.tm].committing = FALSE]
        /\ UNCHANGED <<ad, cur, srv>>
     \/ /\ exc \notin {"deadlock", "unstarted"}
        /\ ad' = [ad EXCEPT !.raw = "nil", !.verified = FALSE, !.needs = FALSE,
                             !.recent = FALSE, !.thrown = TRUE]
        /\ tms' = Append([popped EXCEPT ![Top.tm].committing = FALSE], EmptyTm)
        /\ cur' = Len(tms) + 1
        /\ SrvGone
  /\ appTx' = IF Top.pc = "pop" THEN appTx - 1 ELSE appTx
  /\ appSp' = IF appSp > appTx' THEN 0 ELSE appSp
  /\ Finish(IF Top.saved THEN "unstarted" ELSE exc)
  /\ UNCHANGED <<env, hist>>
  /\ TrackWrite

\* rollback_transaction, with its queries, at the end of a block that raises:
\* an exception of the application, or one of a call that it does not rescue.
\* Only with Deadlocks. Transaction#rollback:
\* - a RealTransaction sends ROLLBACK when it is materialized and not
\*   invalidated, and rollback_db_transaction rescues a connection error;
\* - a SavepointTransaction sends ROLLBACK TO SAVEPOINT when it is
\*   materialized, not invalidated and the connection is active?, a ping;
\* - a RestartParentTransaction is rolled back first (@state.rollback!, so
\*   it is not invalidated any more) and then restarts its parent, when that
\*   is materialized: ROLLBACK AND CHAIN, as on MySQL, or ROLLBACK TO
\*   SAVEPOINT. rails/rails#60608: unless the parent is invalidated.
\* Each of the three is query_command with allow_retry: false and
\* materialize_transactions: true.
AppRollback ==
  /\ Deadlocks /\ Idle /\ Txs(cur) # <<>> /\ appTx = Len(Txs(cur))
  /\ StartCall([Blank EXCEPT !.m = "rollback", !.tm = cur])

XStart ==
  /\ At("rollback", "start")
  /\ LET m == Top.tm  ts == Txs(m)  n == Len(ts)  t == ts[n]
         level == Len(SelectSeq(ts, LAMBDA x : x.kind # "restart"))
         f == [Top EXCEPT !.pc = "pop"]
         Q(kind) == [Query(kind, FALSE, TRUE) EXCEPT !.i = level]
         same == UNCHANGED <<ad, srv, faults>>
     IN IF t.kind = "restart"
          THEN /\ tms' = [tms EXCEPT ![m].txs[n].inval = FALSE]
               /\ IF Mat(m, n) /\ ~(AbortsTransaction /\ ts[n - 1].inval)
                    THEN IF Subscribers # {} \/ (~RestartSupport /\ level = 1) \/ RestartEvents # "none"
                           THEN SetTop([Top EXCEPT !.pc = "restart", !.left = 1])
                           ELSE Call(f, Q(IF level = 1 THEN "chain" ELSE "rstx"))
                    ELSE SetTop(f)
               /\ same
        ELSE IF ~t.mat \/ t.inval THEN SetTop(f) /\ same /\ UNCHANGED tms
        ELSE IF t.kind = "real" THEN Call(f, RollbackQuery) /\ same /\ UNCHANGED tms
        ELSE /\ \/ ad.raw = "live" /\ Call(f, Q("rbtx")) /\ same
                \/ ad.raw # "live" /\ SetTop(f) /\ same
                \/ /\ ad.raw = "live" /\ faults < MaxFaults   \* the ping fails
                   /\ faults' = faults + 1
                   /\ ad' = [ad EXCEPT !.raw = "lost"]
                   /\ SrvGone
                   /\ SetTop(f)
             /\ UNCHANGED tms
  /\ UNCHANGED <<exc, result, cur, app, clock, hist>>
  /\ TrackWrite

\* RealTransaction#restart and SavepointTransaction#restart, one step each,
\* when a subscriber may run in them or the adapter has no ROLLBACK AND
\* CHAIN (supports_restart_db_transaction?). "fin" is
\* @instrumenter.finish(:restart), the transaction.active_record event, and
\* "st" @instrumenter.start, the start_transaction.active_record event.
\* - a savepoint: both events, then ROLLBACK TO SAVEPOINT;
\* - a real transaction with ROLLBACK AND CHAIN: both events, then the
\*   statement. rails/rails#60625 (FinishesAfterChain): the statement first;
\* - without it: the :restart event, rollback_db_transaction, which rescues
\*   a connection error (XRollbackRescued), and materialize!, a BEGIN and the
\*   start event.
\* #60655 returns true from RealTransaction#restart, not SavepointTransaction's
\* (query_command returns nil). Only the former gets finish_restart after
\* rollback_transaction's pop. The follow-up returns true for both.
Pops(level) == RestartEvents \in {"ensure", "no_ensure"} \/ (RestartEvents = "real" /\ level = 1)
Events(level) == IF Pops(level) THEN <<"pop", "fin", "st">> ELSE <<"fin", "st">>
RestartSteps(level) ==
  IF level > 1 THEN IF Pops(level) THEN <<"rstx">> \o Events(level) ELSE <<"fin", "st", "rstx">>
  ELSE IF ~RestartSupport THEN
    IF RestartBegin # "none" THEN <<"rollback", "unmat", "begin", "mat">> \o Events(level)
    ELSE <<"fin", "rollback", "begin", "st">>
  ELSE IF FinishesAfterChain THEN <<"chain">> \o Events(level)
  ELSE <<"fin", "st", "chain">>
Level(m) == Len(SelectSeq(Txs(m), LAMBDA x : x.kind # "restart"))
Popped(m) == [tms EXCEPT ![m].txs = SubSeq(@, 1, Len(@) - 1)]

XRestart ==
  /\ At("rollback", "restart")
  /\ LET m == Top.tm  level == Level(m)  s == RestartSteps(level)  k == Top.left
         next == [Top EXCEPT !.left = k + 1]
         o == Owner(m, Len(Txs(m)))
         Started(b) == [tms EXCEPT ![m].txs[o].fin = ~b]
         same == UNCHANGED <<exc, tms>>
     IN IF k > Len(s)
          THEN SetTop([Top EXCEPT !.pc = IF Top.saved THEN "records" ELSE "pop"]) /\ same
        ELSE IF s[k] = "pop"
          THEN SetTop([next EXCEPT !.saved = TRUE]) /\ tms' = Popped(m) /\ UNCHANGED exc
        ELSE IF s[k] = "unmat" /\ RestartBegin = "resume" /\ Txs(m)[o].pending
          THEN SetTop([Top EXCEPT !.pc = "pop"]) /\ same
        ELSE IF s[k] \in {"unmat", "mat"}
          THEN /\ tms' = [tms EXCEPT ![m].txs[o].mat = s[k] = "mat"]
               /\ SetTop(next) /\ UNCHANGED exc
        ELSE IF s[k] = "fin" /\ Txs(m)[o].fin
          THEN exc' = "unstarted" /\ UNCHANGED <<stack, tms>>
        ELSE IF s[k] = "fin" THEN Notify("restart", next) /\ tms' = Started(FALSE) /\ UNCHANGED exc
        ELSE IF s[k] = "st" THEN Notify("start", next) /\ tms' = Started(TRUE) /\ UNCHANGED exc
        ELSE IF s[k] = "begin" THEN Call(next, Query("begin", TRUE, FALSE)) /\ same
        ELSE IF s[k] = "rollback" THEN Call(next, RollbackQuery) /\ same
        ELSE Call(next, [Query(s[k], FALSE, TRUE) EXCEPT !.i = level]) /\ same
  /\ UNCHANGED <<result, ad, cur, srv, app, env, history>>

\* finish_restart: @started was cleared before the notification. Keep
\* unwinding after start (which may itself notify); rollback_records is
\* not called when finish_rollback raises. The mutation skips the start.
XEnsure ==
  /\ Raised({"rollback"}) /\ exc = "subscriber"
  /\ SetTop([Top EXCEPT !.err = exc, !.pc = IF RestartEvents = "ensure" THEN "restart" ELSE "records"])
  /\ exc' = "none"
  /\ UNCHANGED <<result, ad, tms, cur, srv, app, env, history>>

RollbackRescued ==
  /\ Raised({"rollback"}) /\ Top.pc = "restart" /\ exc = "conn"
  /\ RestartSteps(Level(Top.tm))[Top.left - 1] = "rollback"

XRollbackRescued ==
  /\ RollbackRescued
  /\ exc' = "none"
  /\ UNCHANGED <<stack, result, ad, tms, cur, srv, app, env, history>>

\* the ensure of within_new_transaction: throw_away! for a transaction that
\* is not completed, which removes the connection from the pool, marks it
\* (#60564) and disconnects it
ThrownAway(popped) ==
  /\ ad' = [ad EXCEPT !.raw = "nil", !.verified = FALSE, !.needs = FALSE,
                       !.recent = FALSE, !.thrown = TRUE]
  /\ tms' = Append(popped, EmptyTm)
  /\ cur' = Len(tms) + 1
  /\ SrvGone
\* A RestartParentTransaction is rolled back before it restarts its parent.
\* A deadlock in the statement of a subscriber, during that restart,
\* invalidates it again, through abort!: it is not completed any more.
Reinvalidated(m) == LET t == Txs(m)[Len(Txs(m))] IN t.kind = "restart" /\ t.inval

\* the transaction is popped, and the exception goes on: err, or none when
\* the application rescues it around this block
XPop ==
  /\ At("rollback", "pop")
  /\ LET m == Top.tm  n == Len(Txs(m))  t == Txs(m)[n]
         popped == [tms EXCEPT ![m].txs = SubSeq(@, 1, n - 1)]
     \* the ensure of within_new_transaction then calls incomplete!, which
     \* finishes the instrumenter of a RestartParentTransaction, since
     \* materialized? is its parent's, and that one never started:
     \* InstrumentationNotStartedError ("unstarted") in place of the
     \* exception that ended the block
     IN IF Reinvalidated(m)
          THEN ThrownAway(popped) /\ Finish(IF RestartEvents = "none" THEN "unstarted" ELSE Top.err)
          \* Transaction#rollback ends in @instrumenter.finish(:rollback)
          \* if materialized?, after the state is rolled back: it raises
          \* when a restart left the instrumenter finished (Unstarted)
          ELSE IF Records /\ Top.i > 0
            THEN /\ tms' = popped /\ UNCHANGED <<ad, cur, srv>>
                 /\ SetTop([Top EXCEPT !.pc = "records"]) /\ UNCHANGED <<exc, result>>
            ELSE /\ tms' = popped /\ UNCHANGED <<ad, cur, srv>>
                 /\ Finish(IF Unstarted(t) THEN "unstarted" ELSE Top.err)
  /\ appTx' = appTx - 1
  /\ appSp' = IF appSp > appTx' THEN 0 ELSE appSp
  /\ UNCHANGED <<env, hist>>
  /\ TrackWrite

\* rollback_records fires after_rollback on each record enrolled on the
\* popped child. With finish_restart it runs after the events.
\* Without RecordsEnsure the exception of a restart subscriber that
\* finish_rollback re-raises skips rollback_records.
Notified == RecordsEnsure \/ Top.err # "subscriber"
XRecords ==
  /\ At("rollback", "records")
  /\ Finish(IF Top.i > Len(Txs(Top.tm)) /\ Notified THEN "afterRollback" ELSE Top.err)
  /\ appTx' = IF Top.saved THEN appTx - 1 ELSE appTx
  /\ appSp' = IF appSp > appTx' THEN 0 ELSE appSp
  /\ UNCHANGED <<ad, tms, cur, srv, env, hist>>
  /\ TrackWrite

\* The query of a rollback raised. rollback_db_transaction rescues a
\* connection error. Any other is raised, after the ensure of
\* rollback_transaction popped the transaction. A RestartParentTransaction
\* is rolled back by then; the others are not completed, so the ensure of
\* within_new_transaction calls throw_away!, as in CRescue.
XRescue ==
  /\ Raised({"rollback"}) /\ ~RollbackRescued /\ exc # "subscriber"
  /\ LET m == Top.tm  n == Len(Txs(m))  t == Txs(m)[n]
         popped == [tms EXCEPT ![m].txs = SubSeq(@, 1, n - 1)]
     IN IF t.kind = "real" /\ exc = "conn"
          THEN /\ tms' = popped /\ UNCHANGED <<ad, cur, srv>>
               /\ Finish(IF Unstarted(t) THEN "unstarted" ELSE Top.err)
        \* #60655: a failed replacement BEGIN invalidates the real parent
        \* and finishes its old event as incomplete. invalidate! skips the
        \* child whose state was already rolled back.
        ELSE IF RestartBegin \in {"incomplete", "resume"} /\ Top.pc = "restart" /\ ~RestartSupport /\ Level(m) = 1
                /\ RestartSteps(1)[Top.left - 1] = "begin"
          THEN /\ tms' = [popped EXCEPT ![m].txs = [i \in 1..(n - 1) |->
                             [Txs(m)[i] EXCEPT !.inval = TRUE, !.mat = FALSE, !.fin = i = 1]]]
               /\ Finish(exc) /\ UNCHANGED <<ad, cur, srv>>
        ELSE IF t.kind = "restart" /\ ~t.inval
          THEN tms' = popped /\ Finish(exc) /\ UNCHANGED <<ad, cur, srv>>
        ELSE ThrownAway(popped) /\ Finish(IF t.kind = "restart" /\ RestartEvents = "none" THEN "unstarted" ELSE exc)
  /\ appTx' = appTx - 1
  /\ appSp' = IF appSp > appTx' THEN 0 ELSE appSp
  /\ UNCHANGED <<env, hist>>
  /\ TrackWrite

\* The end of a block whose transaction the adapter does not have any more,
\* after a failed reconnect before #60562 or on a connection that was thrown
\* away. Left out: the block still has the TransactionManager it began in,
\* whose COMMIT or ROLLBACK goes to the adapter all the same. The pool does not have a connection that was
\* thrown away, so after its last block the application gets another.
AppLeave ==
  /\ Idle /\ appTx > Len(Txs(cur))
  /\ appTx' = appTx - 1
  /\ appSp' = IF appSp > appTx' THEN 0 ELSE appSp
  /\ IF appTx' = 0 /\ ad.thrown
       THEN /\ ad' = [raw |-> "nil", verified |-> FALSE, needs |-> FALSE,
                      recent |-> FALSE, configuring |-> FALSE, thrown |-> FALSE]
            /\ SrvGone
       ELSE UNCHANGED <<ad, srv>>
  /\ UNCHANGED <<stack, exc, result, tms, cur, env, hist>>
  /\ TrackWrite

\* Between two calls: the application reads the result. When it was an
\* exception it leaves its transaction blocks, and gets another connection
\* if this one was thrown away; or, with Rescues, it rescues a connection
\* error inside the blocks it is in and goes on. Time may pass, a checkout may
\* clear @verified (clean!), and the server may close the connection. With
\* CommitQueries no checkout happens inside a transaction block, where the
\* thread has the connection and a pinned one is not cleaned: without that,
\* a COMMIT or RELEASE SAVEPOINT would verify, and reconnect, where it does
\* not in Ruby. The configurations without CommitQueries keep that checkout.
Rest ==
  /\ stack = <<>> /\ result # "none"
  /\ result' = "none"
  /\ \E v \in BOOLEAN, r \in BOOLEAN, kill \in BOOLEAN, stays \in BOOLEAN :
       \* with Deadlocks every block ends in AppRollback or AppCommit, so
       \* an exception is rescued here and may leave the block there
       /\ stays => (result = "ok" \/ (Rescues /\ appTx > 0 /\ result = "conn") \/ Deadlocks)
       /\ ~stays => (result # "ok" /\ (Deadlocks => appTx = 0))
       /\ (CommitQueries /\ stays /\ appTx > 0) => v
       /\ ad' = [ad EXCEPT !.verified = @ /\ v, !.recent = @ /\ r,
                           !.raw = IF kill /\ @ = "live" THEN "lost" ELSE @,
                           !.thrown = @ /\ stays]
       /\ IF stays
            THEN /\ tms' = <<tms[cur]>> /\ UNCHANGED app
                 /\ IF kill THEN SrvGone ELSE UNCHANGED srv
            ELSE tms' = <<EmptyTm>> /\ SrvGone /\ appTx' = 0 /\ appSp' = 0
  /\ cur' = 1
  /\ UNCHANGED <<stack, exc, env, hist>>
  /\ TrackWrite

Run == QStart \/ QReady \/ QReady2 \/ QSend \/ MStart \/ MLoop \/ MDone \/ MRescue
       \/ VStart \/ VEnd \/ RStart \/ RConnect \/ RConfigure \/ RRestore \/ RLoop
       \/ RDone \/ RSavepoint \/ RFinish \/ RRescue \/ Unwind \/ EStart \/ ENotify \/ EPush \/ EOnStack \/ EDone \/ ERescue
       \/ UStart \/ UDone \/ CVerify \/ CStart \/ CDone \/ CRescue
       \/ XStart \/ XRestart \/ XRollbackRescued \/ XPop \/ XEnsure \/ XRecords \/ XRescue \/ SubStart \/ SubDone
\* rec follows a record of one of the application's own statements: a
\* successful statement enrolls one in the current transaction, a commit
\* hands it to the parent, a rollback ends it. stale: a restart popped the child that
\* holds them, its rows are gone, and rollback_records has not run yet. A
\* restart whose query raises skips rollback_records, as any failed
\* rollback does on main: the block raises, and that case is left out.
StaleStep ==
  LET n == Len(Txs(cur))  n2 == Len(tms'[cur'].txs)
  IN /\ stale' = IF Records /\ stack # <<>> /\ At("rollback", "restart") /\ n2 < n
                   THEN rec = n
                 ELSE IF stack # <<>> /\ At("rollback", "records") /\ Notified THEN FALSE
                 ELSE stale
     \* rec follows one record: a later successful statement may start
     \* following its own record, or keep the one it follows.
     /\ IF Records /\ Len(stack) = 1 /\ Top.m = "query" /\ Top.kind = "app"
           /\ stack' = <<>> /\ result' = "ok" /\ n > 0
          THEN rec' \in {rec, n} \ (IF rec = 0 THEN {0} ELSE {})
        ELSE rec' = IF cur' # cur THEN 0
               ELSE IF n2 < n /\ stack # <<>> /\ Top.m = "rollback" /\ rec >= n THEN 0
               ELSE IF rec > n2 THEN n2 ELSE rec

Next0 == Run \/ AppCommit \/ AppLeave \/ AppQuery \/ AppVerify \/ AppBegin \/ AppBeginEager \/ AppSavepoint
        \/ AppClose \/ AppBeginAborted \/ AppRollback \/ Rest
Next == Next0 /\ StaleStep

Spec == Init /\ [][Next]_vars
FairSpec == Spec /\ WF_vars(Run /\ StaleStep)

\* --- properties ----------------------------------------------------------------
\* The stack of one call is no deeper, and it connects no more often, than
\* connection_retries allows, however many round trips fail.
BoundedDepth == Len(stack) <= DepthBound
AttemptsBounded == connects <= ConnectBound
\* The application's query reaches the server once, or twice when it allowed
\* a retry and no transaction was dirty when it started.
SentBound == sent <= allowed
\* A call returns, or raises a connection error: never an internal error.
NoInternalError == exc # "internal" /\ result # "internal"
\* After a call that returned, the adapter has the application's transactions,
TxKept == result = "ok" => Len(Txs(cur)) = appTx
\* each has its BEGIN or will get it before the next query,
\* from materialize_transactions or, when a reconnect that failed left it
\* @restoring (#60562), from the reconnect the next query has to make,
Materializes == result = "ok" => \A i \in 1..Len(Txs(cur)) :
                  \/ Mat(cur, i) \/ tms[cur].unmat
                  \/ Txs(cur)[Owner(cur, i)].pending /\ (ad.needs \/ ad.raw = "nil")
\* A failed replacement BEGIN deliberately leaves the real transaction
\* unmaterialized and invalidated. Nothing may materialize it again.
MaterializesOrInvalid == Materializes \/ (Txs(cur) # <<>> /\ Txs(cur)[1].inval /\ srvTx = 0)
\* and the server has as many open as the adapter thinks.
TxAgreement == (result = "ok" /\ ad.raw = "live" /\ ~(AbortsTransaction /\ Aborted(cur)))
                 => srvTx = Len(SelectSeq(Txs(cur), LAMBDA t : t.kind # "restart" /\ t.mat))
\* Between two calls, the server has the savepoint the application holds.
SavepointKept == (stack = <<>> /\ result \in {"none", "ok"} /\ ad.raw = "live" /\ appSp # 0)
                   => srvSp # 0
\* No query of the application, sent from inside a transaction block, reaches
\* the server outside any transaction, where it is committed at once.
NoAutocommit == ~lost
\* The COMMIT of a transaction that sent queries goes to the connection that
\* has it, never to a new one, where it commits nothing and returns.
CommitReachesTransaction == ~misplaced
\* The RELEASE SAVEPOINT of a transaction goes to a connection that has its
\* savepoint.
ReleaseReachesSavepoint == exc # "rejected" /\ result # "rejected"
\* After a call that raised, the adapter does not count a dead connection as verified.
RaiseLeavesClean == result \notin {"none", "ok", "aborted"} => ~(ad.verified /\ ad.raw # "live")
\* No query is sent again later than DeadlineBound ticks after it was first sent.
DeadlineRespected == resentAfter <= DeadlineBound
\* No block ends in InstrumentationNotStartedError.
InstrumenterStarted == exc # "unstarted" /\ result # "unstarted"
\* A raising finish subscriber still leaves the parent with a new event.
RestartPaired == result = "subscriber" => ~Unstarted(Txs(cur)[Owner(cur, Len(Txs(cur)))])
\* (a) Once the outermost block has ended, the server has no transaction open.
NoTransactionLeft == (stack = <<>> /\ appTx = 0) => srvTx = 0
\* (c) While the transactions are aborted, where the next statement, nested
\* transaction or commit raises TransactionAborted, the server has no
\* transaction. (b) is NoAutocommit.
AbortedIsRolledBack == (AbortsTransaction /\ Aborted(cur)) => srvTx = 0
\* A restart subscriber's record does not belong to the child being rolled
\* back. No rollback of a restartable parent erases that write, whether in
\* this restart or a later one. Check at the server, not at enrollment.
RecordOnParent == result # "afterRollback"
\* Once the call ends, the records of a restart's rolled-back child got
\* after_rollback: none is left persisted? with its row gone.
RecordsRolledBack == stack = <<>> => ~stale
RestartKeepsWrite == write.block <= MaxTx
\* Every call ends.
Returns == []<>(stack = <<>>)
=============================================================================
