------------------------------ MODULE Abandon -------------------------------
(* rails/rails ab05a255bf9: #59822 (9fd9f601e0e) and #60738. One
   materialized outer transaction, one Thread#raise during abandon_connection.
   Reuse the mask stack and both adapter locks, not the server's query graph. *)
EXTENDS Masks
CONSTANTS Restores, Guarded, TraceLine
VARIABLES restore, guarded, saved, invalid, write, live
state == <<vars, restore, guarded, saved, invalid, write, live>>
result == <<saved, invalid, write, live>>

\* within_new_transaction already owns @lock. The application may guard
\* the failing call, then rescue outside its guard but inside the transaction.
\* For the rescue in rollback_transaction the failing level is already
\* invalidated. With a savepoint that is not yet true of the parent.
Begin ==
  /\ path \in Paths /\ lock \in Locks /\ restore \in Restores /\ guarded \in Guarded
  /\ LET outer == Frame(IF lock = "monitor" THEN "monitor" ELSE "check", <<>>)
         caller == [Frame("caller", <<>>) EXCEPT !.mask = IF guarded THEN "caller" ELSE "inherit"]
         stack == <<[outer EXCEPT !.entered = TRUE], Frame("rescue", <<>>), Frame("deliver", <<>>), caller,
                    Frame("abandon", <<"locked">>)>>
     IN th = [t \in {1} |-> [stk |-> stack, sent |-> FALSE, pending |-> FALSE,
                              raised |-> FALSE, weakened |-> FALSE, interruptedWait |-> FALSE,
                              original |-> TRUE, failed |-> FALSE]]
  /\ inside = IF lock = "check" THEN <<1, 0>> ELSE <<0, 0>>
  /\ mutex = IF lock = "monitor" THEN 1 ELSE 0
  /\ owner = mutex /\ count = mutex
  /\ removed = FALSE /\ connected = TRUE /\ live = TRUE
  /\ invalid = (path = "rollback") /\ saved = FALSE /\ write = "none"

\* AbstractAdapter#disconnect! resets before the concrete adapter closes.
\* SQLite has only the super lock. The other adapters reenter around both.
Reset == <<"clearCache", "newManager", "resetManager", "rawClean", "since",
           "activity", "unverify", "clearNeeds">>
Discard == <<"super", "close", "nilRaw">>
Invoke(op) ==
  CASE op = "locked" -> Sync(1, "check", IF restore \in {"late", "fallback"} THEN <<"save", "begin", "manager", "first", "cause", "invalidate">>
                                    ELSE <<"manager", "first", "cause", "invalidate", "save", "begin">>)
    [] op = "disconnect" -> IF path = "sqlite" THEN Frame("sqlite", Discard)
                            ELSE Sync(1, "check", Discard)
    [] op = "super" -> Sync(1, "check", Reset)
    [] OTHER -> Frame(op, <<>>)

\* The continuation is on the stack BEFORE entering disconnect!. Raised
\* skips a straight-line assignment but not an ensure. Raise itself pops
\* an interrupted assignment, leaving the optional rescue to repeat it.
Enter(f) ==
  LET rest == Set(1, [f EXCEPT !.todo = Tail(@)])
      op == Head(f.todo)
      handler == IF restore = "fallback" THEN Append(rest, Frame("fallback", <<>>)) ELSE rest
  IN /\ Stack(1, IF op = "begin" THEN Append(Append(handler, Frame("assign", <<>>)), Invoke("disconnect"))
                 ELSE Append(rest, Invoke(op)))
     /\ UNCHANGED <<locks, db, result>>

\* "late" (main, #60738): transactions.abandon!(error) after the
\* begin/ensure, so an interrupt that keeps disconnect! from closing leaves
\* the transactions valid, and the outer rollback sends its ROLLBACK.
\* "ensure" is #59822 as merged, "head" its head 218cc3ff974.
Restore(f) ==
  LET put == IF f.m = "fallback" THEN th[1].raised ELSE restore # "head" \/ ~th[1].raised
  IN /\ th' = [th EXCEPT ![1].stk = Pop(1), ![1].original = IF put THEN saved ELSE @]
     /\ UNCHANGED <<locks, db, result>>

\* The rollback rescue retries rollback on the invalidated level. An
\* interrupt escaping it leaves that level incomplete: #60594 throws the
\* connection away. A real rollback has no enclosing block left to write.
\* In the query case the application can rescue and continue on this adapter.
Caller ==
  LET discard == path \in {"rollback", "savepoint"} /\ th[1].raised
  IN /\ Stack(1, Pop(1)) /\ removed' = discard
     /\ connected' = (connected /\ ~discard) /\ live' = (live /\ ~discard)
     /\ UNCHANGED <<locks, saved, invalid, write>>

\* Keep manager, physical transaction and write separate. Only the empty
\* manager of disconnect! lets a closed connection reconnect and autocommit:
\* the original one, valid, raises when dirty (#60658) or restores its
\* BEGIN when clean. A still-live socket executes inside the old BEGIN.
\* within_new_transaction rolls back the stack of the manager it began on,
\* whatever @transaction_manager is; it sends nothing when invalidated.
Rescue(f) ==
  /\ IF f.pc = "body"
       THEN /\ write' = CASE path = "rollback" -> "noBlock"
                          [] removed \/ (th[1].original /\ invalid) -> "refused"
                          [] live -> "inTransaction"
                          [] th[1].original -> "refused"
                          [] OTHER -> "autocommit"
            /\ Stack(1, Go(1, "rollback")) /\ UNCHANGED live
       ELSE /\ live' = (live /\ invalid) /\ Stack(1, Pop(1)) /\ UNCHANGED write
  /\ UNCHANGED <<locks, db, saved, invalid>>

Run(f) ==
  CASE f.m = "caller" -> Caller
    [] f.m = "rescue" -> Rescue(f)
    [] f.m \in {"assign", "fallback"} -> Restore(f)
    [] f.pc # "body" -> /\ IF f.m = "monitor" THEN Monitor(1, f) ELSE Check(1, f)
                        /\ UNCHANGED result
    [] ~th[1].raised /\ f.todo # <<>> -> Enter(f)
    [] OTHER -> /\ Body(1, f)
                /\ saved' = IF f.m = "save" /\ ~th[1].raised THEN th[1].original ELSE saved
                /\ invalid' = (invalid \/ (f.m = "invalidate" /\ ~th[1].raised))
                /\ live' = (live /\ (f.m # "close" \/ th[1].raised))
                /\ UNCHANGED write

Step ==
  /\ S(1) # <<>> /\ UNCHANGED <<path, lock, restore, guarded>>
  /\ LET f == Top(1)
         \* MRI 3.4's inline getlocal/setinstancevariable has no call.
         \* A line hook before the write supplies a delivery point.
         poll == f.m # "assign" \/ TraceLine
     IN \/ /\ Frames(1, "abandon") # {} /\ Send(1) /\ UNCHANGED result
        \/ IF th[1].pending /\ Deliverable(1) /\ poll
             THEN Raise(1) /\ UNCHANGED result
             ELSE Run(f)
AbandonSpec == Begin /\ [][Step]_state
ManagerRestored == Frames(1, "abandon") = {} => th[1].original
NoWriteEscapesRollback == write # "autocommit"
RollbackEndsTransaction == Frames(1, "rescue") = {} => ~live
=============================================================================
