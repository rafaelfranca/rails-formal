---------------------------- MODULE Fixture -------------------------------
(* Lazy fixtures, as merged in rails/rails f45ac39814e (#60684). Run Adapter's
   call stack under the pinned connection's monitor. A second thread can
   still read the manager, the flags and the instrumenter before taking it.
   The first thread already has the monitor when the second arrives.
   LockedMaterialize and LocalSilence are TRUE on main. FALSE mutates the
   lazy fixture code; before #60684 the fixture began eagerly. *)
EXTENDS Adapter
CONSTANTS Scenario, LockedMaterialize, LocalSilence
VARIABLES phase, reader, manager, context, scopes, escaped
fixtureVars == <<vars, phase, reader, manager, context, scopes, escaped>>
ASSUME Scenario \in {"restore", "nested", "teardown", "configure"}

\* The outer transaction is a non-joinable fixture. Its child, if any, is
\* a savepoint: an ordinary begin_transaction, or a second fixture pin.
Silent(i) == i = 1 \/ Scenario = "nested"
Tx(i, begun) == [kind |-> IF i = 1 THEN "real" ELSE "savepoint",
                 mat |-> i <= begun, dirty |-> FALSE, pending |-> FALSE,
                 joinable |-> ~Silent(i), usp |-> FALSE, inval |-> FALSE, fin |-> FALSE]
MatCall(m) == [Blank EXCEPT !.m = "mat", !.tm = m]

FixtureInit ==
  /\ Init /\ phase = "setup" /\ manager = 0 /\ context = "none" /\ scopes = <<>>
  /\ escaped = FALSE
  /\ reader = CASE Scenario \in {"teardown", "configure"} -> "done"
                [] Scenario = "nested" -> "log"
                [] OTHER -> "manager"

\* Start clean: zero or more levels already materialized. In nested, the
\* SAVEPOINT will have to verify, restoring the outer BEGIN inside its mute.
\* In teardown, checkout of the pin needs verify! and the ping has failed.
Setup ==
  /\ phase = "setup"
  /\ \E n \in 1..MaxTx : \E b \in 0..n :
       /\ Scenario = "configure" => n = 1 /\ b = 0
       /\ Scenario = "teardown" => n = 1 /\ b = 0
       /\ Scenario = "nested" => n = 2 /\ b = 1
       /\ appTx' = n /\ srvTx' = IF Scenario = "restore" THEN b ELSE 0
       /\ tms' = <<[EmptyTm EXCEPT !.txs = [i \in 1..n |-> Tx(i,b)], !.unmat = b < n]>>
  /\ ad' = [ad EXCEPT !.raw = IF Scenario \in {"restore", "configure"} THEN "live" ELSE "lost",
                       !.needs = Scenario \in {"teardown", "nested"}]
  /\ stack' = <<CASE Scenario = "nested" -> MatCall(cur)
                  [] Scenario = "teardown" -> Verify
                  [] OTHER -> Reconnect(TRUE)>>
  /\ phase' = "first"
  /\ UNCHANGED <<reader, manager, exc, result, cur, appSp, srvSp, env, history>>

\* execute_intent, before @lock. The delegated call can see the temporary
\* empty manager of reset_transaction. Only a true unmat read takes the
\* materialization lock. A non-materializing SELECT starts at log instead.
Early ==
  /\ phase \in {"first", "free"}
  /\ UNCHANGED <<vars, phase, context, scopes>>
  /\ CASE reader = "manager" -> manager' = cur /\ reader' = "abort"
       [] reader = "abort" -> UNCHANGED manager /\ reader' = IF Aborted(manager) THEN "done" ELSE "flag"
       [] reader = "flag" -> UNCHANGED manager /\ reader' = IF tms[manager].unmat THEN "wait" ELSE "log"
       [] reader = "log" -> UNCHANGED manager /\ reader' = IF context = "none" THEN "lock" ELSE "compare"
       [] reader = "compare" -> UNCHANGED manager
            /\ reader' = IF ~LocalSilence \/ context = "reader" THEN "muted" ELSE "lock"
       [] OTHER -> FALSE

\* The other thread takes the monitor, first for materialize_transactions
\* if needed, then for ensure_connection_ready through perform_query.
Take ==
  /\ phase = "free"
  /\ UNCHANGED <<reader, manager>>
  /\ CASE reader = "wait" -> StartCall(MatCall(manager)) /\ phase' = "early"
       [] reader = "lock" ->
            /\ StartCall([Query(IF Scenario = "nested" THEN "bare" ELSE "app", FALSE,
                                Scenario # "nested") EXCEPT !.pc = "ready"])
            /\ phase' = "query"
       [] reader = "done" -> AppRollback /\ phase' = "rollback"
       [] OTHER -> FALSE

\* Release the monitor. Rescue a failed reconnect; the waiter must still
\* be safe. A failed checkout never reaches the rollback or its ensure.
Release ==
  /\ stack = <<>> /\ result # "none"
  /\ phase' = CASE phase = "first" /\ Scenario = "teardown" /\ result # "ok" -> "failed"
                [] phase = "rollback" /\ appTx = 0 -> "unpin"
                [] OTHER -> "free"
  /\ reader' = CASE phase = "early" -> IF result = "ok" THEN "log" ELSE "done"
                 [] phase = "query" -> "done"
                 [] OTHER -> reader
  /\ result' = "none"
  /\ UNCHANGED <<manager, stack, exc, ad, tms, cur, srv, app, env, history>>

\* with_sql_notifications wraps the entire fixture transaction statement,
\* not just perform_query. A reconnect inside it can enter this scope again.
\* Only begin, savepoint and rollback are reached here; a fixture does not commit.
Depth == Len(stack)
InScope == scopes # <<>> /\ Head(scopes).depth = Depth
Leaving == scopes # <<>> /\ Head(scopes).depth > Depth
Control == At("query", "start") /\ Top.kind \in {"begin", "savepoint", "rollback", "rbtx"}
           /\ Silent(IF Top.kind \in {"rollback", "rbtx"} THEN appTx ELSE stack[Depth - 1].i)
Enter ==
  /\ Control /\ ~InScope
  /\ scopes' = <<[depth |-> Depth, previous |-> context]>> \o scopes
  /\ context' = IF phase \in {"early", "query"} THEN "reader" ELSE "first"
  /\ UNCHANGED <<vars, phase, reader, manager>>
Leave ==
  /\ Leaving  \* ensure, including the unwind of a failed query
  /\ context' = Head(scopes).previous /\ scopes' = Tail(scopes)
  /\ UNCHANGED <<vars, phase, reader, manager>>

\* After the initial connect! of QReady and before QReady2's verification,
\* repeat materialization on the manager now installed. saved is unused by
\* Adapter's query frame. NullTransactionInstrumenter starts no subscriber.
LockedStep ==
  /\ UNCHANGED <<phase, reader, manager>>
  /\ IF At("query", "ready2") /\ Top.mt /\ LockedMaterialize /\ ~Top.saved
       THEN /\ Call([Top EXCEPT !.saved = TRUE], MatCall(cur))
            /\ UNCHANGED <<exc, result, ad, tms, cur, srv, app, env, history>>
     \* The sql.active_record subscriber of a successful SET runs on
     \* this thread, before reset_transaction puts back the old manager.
     ELSE IF Scenario = "configure" /\ At("reconnect", "configure")
       THEN /\ Call([Top EXCEPT !.pc = "notify"], Query("config", FALSE, TRUE))
            /\ UNCHANGED <<exc, result, ad, tms, cur, srv, app, env, history>>
     ELSE IF At("reconnect", "notify")
       THEN /\ Call([Top EXCEPT !.pc = "restore"], Subscriber)
            /\ UNCHANGED <<exc, result, ad, tms, cur, srv, app, env, history>>
     ELSE IF At("mat", "done") /\ Silent(Top.i) THEN MDoneFor("")
     ELSE IF At("reconnect", "rdone") /\ Silent(Top.i) THEN RDoneFor("")
     \* Fixtures call rollback_transaction directly: pop on failure, no
     \* within_new_transaction to throw the adapter away.
     ELSE IF Raised({"rollback"}) /\ Top.pc = "pop" /\ Top.tm = cur /\ appTx > 1
       THEN /\ tms' = Popped(cur) /\ appTx' = appTx - 1 /\ Finish(exc)
            /\ UNCHANGED <<ad, cur, srv, appSp, env, history>>
     ELSE Run

FixtureStep ==
  \/ Early
  \/ Leave
  \/ /\ ~Leaving
     /\ \/ Enter
        \/ /\ ~(Control /\ ~InScope)
           /\ UNCHANGED <<context, scopes>>
           /\ (Setup \/ Take \/ Release \/ LockedStep) /\ StaleStep
  \/ /\ phase = "unpin" /\ phase' = "done" /\ UNCHANGED <<vars, reader, manager, context, scopes>>
  \/ /\ phase \in {"done", "failed"} /\ UNCHANGED <<vars, phase, reader, manager, context, scopes>>

\* An autocommitted write survives every subsequent rollback.
FixtureNext == FixtureStep /\ escaped' = (escaped \/ lost')
FixtureSpec == FixtureInit /\ [][FixtureNext]_fixtureVars

NoWriteOutsideTestTx == ~escaped
RollbackErasesWrite == phase = "done" => ~escaped
TestBeginOnce == ~(At("query", "send") /\ Top.kind = "begin" /\ ad.raw = "live" /\ srvTx > 0)
RollbackSendsNothingUnbegun ==
  /\ ~(At("query", "start") /\ Top.kind \in {"begin", "rollback"})
  /\ phase = "done" => Txs(cur) = <<>> /\ srvTx = 0 /\ ~ad.needs /\ ad.verified
SilenceIsThreadLocal ==
  /\ reader # "muted"
  /\ context = IF scopes = <<>> THEN "none"
                ELSE IF phase \in {"early", "query"} THEN "reader" ELSE "first"
=============================================================================
