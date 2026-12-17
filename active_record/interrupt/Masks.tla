------------------------------- MODULE Masks --------------------------------
(* The interrupt model at the granularity of Thread.handle_interrupt, rails/rails
   ca1c06298ac. Replay #60644, #60654 and #60674, refining the calls of
   Interrupt.tla without crossing the server with every lock and mask step.
   Start with a live socket. A block may fail synchronously. Each thread
   can receive one Thread#raise; the sender and delivery are separate steps. *)
EXTENDS Naturals, Sequences
CONSTANTS Paths, Locks, Fix60644, Fix60654, FixKeep, FixWith
VARIABLES path, lock, th, inside, mutex, owner, count, removed, connected
vars == <<path, lock, th, inside, mutex, owner, count, removed, connected>>
db == <<removed, connected>>
monitor == <<mutex, owner, count>>
locks == <<inside, monitor>>
Threads == IF path \in {"wait", "guardedWait"} THEN {1, 2} ELSE {1}

\* A stack frame holds its continuation (the remaining calls), mask and,
\* for ThreadMonitor, its own local entered. "caller" is :never too, but
\* belongs to the caller, not the bookkeeping that brackets an :immediate.
Frame(m, todo) == [m |-> m, pc |-> "body", todo |-> todo, mask |-> "inherit", entered |-> FALSE]
Guard(todo) == [Frame("guard", todo) EXCEPT !.mask = "caller"]
Start(p) == CASE p = "bulk" -> Frame("request", <<"throw">>)
              [] p = "wait" -> Frame("request", <<"query">>)
              [] p = "guardedWait" -> Guard(<<"query">>)
              [] p = "plain" -> Frame("request", <<"noRestore">>)
              [] p = "with" -> Frame("request", <<"cache">>)
              [] p = "connect" -> Frame("request", <<"reconnect">>)
              [] p \in {"throw", "transaction", "query"} -> Frame("request", <<p>>)
              [] OTHER -> Guard(<<p>>)
Init == /\ path \in Paths /\ lock \in Locks
        /\ th = [t \in Threads |-> [stk |-> <<Frame("return", <<>>), Start(path)>>, sent |-> FALSE, pending |-> FALSE,
                                    raised |-> FALSE, weakened |-> FALSE, interruptedWait |-> FALSE,
                                    original |-> TRUE, needs |-> FALSE, failed |-> FALSE, borrowed |-> 0]]
        /\ inside = <<0, 0>> /\ mutex = 0 /\ owner = 0 /\ count = 0
        /\ removed = FALSE /\ connected = TRUE

S(t) == th[t].stk
Top(t) == S(t)[Len(S(t))]
Pop(t) == SubSeq(S(t), 1, Len(S(t)) - 1)
Set(t, f) == [S(t) EXCEPT ![Len(S(t))] = f]
Go(t, p) == Set(t, [Top(t) EXCEPT !.pc = p])
Mask(t, p, mask) == Set(t, [Top(t) EXCEPT !.pc = p, !.mask = mask])
Stack(t, s) == th' = [th EXCEPT ![t].stk = s]
Frames(t, m) == {i \in DOMAIN S(t) : S(t)[i].m = m}
Active(t) == {i \in DOMAIN S(t) : S(t)[i].mask # "inherit"}
Effective(t) == IF Active(t) = {} THEN "immediate"
                ELSE S(t)[CHOOSE i \in Active(t) : \A j \in Active(t) : j <= i].mask
Waiting(t) == Top(t).pc = "lock" /\ mutex # 0
Deliverable(t) == Effective(t) = "immediate" \/ (Effective(t) = "blocking" /\ Waiting(t))

\* Thread#raise during a wait need not wait for the GVL of the waiter.
Send(t) == /\ ~th[t].sent
           /\ th' = [th EXCEPT ![t].sent = TRUE, ![t].pending = TRUE]
           /\ UNCHANGED <<locks, db>>

\* On an exception the rest of a body is skipped. The ensure of each
\* synchronize still runs, including when :never ends with an exception.
\* A raise in cleanup itself takes the rescue Exception path. Its first
\* statement installs the fallback mask; re-raise after finishing cleanup.

Repair(t) == Mask(t, "repair", IF FixKeep = "old" THEN "never" ELSE "inherit")
ReturnCache(t) == Mask(t, "checkin", IF FixWith = "old" THEN "never" ELSE "inherit")
Raise(t) ==
  LET f == Top(t)
      unwind == CASE f.m = "keep" /\ f.pc = "body" -> Repair(t)
                  [] f.pc = "repair" -> IF FixKeep = "bare" THEN Pop(t) ELSE Mask(t, "putBack", "never")
                  [] f.m = "keep" /\ f.pc = "returned" /\ FixKeep = "inherit" -> Mask(t, "putBack", "never")
                  [] f.m = "cache" /\ f.pc = "body" -> ReturnCache(t)
                  [] f.pc = "checkin" -> IF FixWith = "bare" THEN Pop(t) ELSE Mask(t, "ifHeld", "never")
                  [] f.m = "cache" /\ f.pc = "returned" -> Mask(t, "ifHeld", "never")
                  [] f.pc \in {"test", "clear"} ->
                       IF Fix60644 = "bare" THEN Pop(t) ELSE Mask(t, "test", "never")
                  [] f.pc = "exit" -> IF Fix60654 = "bare" THEN Pop(t) ELSE Mask(t, "exitIf", "never")
                  [] f.m = "monitor" /\ f.pc = "returned" -> Mask(t, "exitIf", "never")
                  [] f.m = "monitor" -> Mask(t, "exit", "inherit")
                  [] f.m \in {"check", "replacement"} -> Go(t, "test")
                  [] OTHER -> Pop(t)
  IN /\ th' = [th EXCEPT ![t].pending = FALSE, ![t].raised = TRUE, ![t].stk = unwind,
                         ![t].failed = (@ \/ (f.m = "keep" /\ f.pc = "body")),
                         ![t].weakened = (\E i \in Active(t) : S(t)[i].mask = "caller"),
                         ![t].interruptedWait = Waiting(t)]
     /\ UNCHANGED <<locks, db>>

\* The lock is entered afresh for another connection, even inside a
\* transaction. On the same one the owner's check just yields if reentrant.
Conn(m) == IF m = "replacement" THEN 2 ELSE 1
Sync(t, m, body) ==
  IF lock = "monitor" /\ m # "replacement"
    THEN [Frame("monitor", body) EXCEPT !.pc = "enter", !.mask = "never"]
  ELSE IF inside[Conn(m)] = t THEN Frame("reentrant", body)
  ELSE [Frame(m, body) EXCEPT !.pc = "mark", !.mask = IF Fix60644 = "old" THEN "never" ELSE "inherit"]

\* within_new_transaction holds the adapter lock THROUGH its outer ensure.
\* Model the incomplete transaction branch of that ensure (#60594, #60598).
\* In PostgreSQLAdapter#disconnect!, super takes the same lock once more.
Call(t, op) ==
  CASE op = "transaction" -> Sync(t, "check", <<"ensureTx">>)
    [] op = "ensureTx" -> Guard(<<"throw", "incomplete", "slice">>)
    [] op = "throw" -> [Guard(IF path = "bulk" THEN <<"remove", "replacement", "markThrown", "disconnect">>
                              ELSE <<"remove", "markThrown", "disconnect">>) EXCEPT !.m = "throw"]
    [] op = "disconnect" -> Sync(t, "check", <<"super", "close">>)
    [] op = "super" -> Sync(t, "check", <<"reset">>)
    [] op \in {"checkin", "replacement"} -> Sync(t, IF op = "replacement" THEN op ELSE "check", <<"expire">>)
    [] op = "query" -> Sync(t, "check", <<"work">>)
    [] op = "noRestore" -> Sync(t, "check", <<"reopen", "configure">>)
    [] op = "reconnect" -> Sync(t, "check", <<"keep">>)
    [] op = "keep" -> [Frame("keep", <<"reopen", "resetManager", "configure", "restoreManager", "subscriber">>)
                       EXCEPT !.pc = "save"]
    [] op = "subscriber" -> Frame("subscriber", <<"query">>)
    [] op = "cache" -> [Frame("cache", IF Frames(t, "cache") = {} THEN <<"work", "cache">> ELSE <<"work">>)
                        EXCEPT !.pc = "enterCache"]
    [] OTHER -> Frame(op, <<>>)

Body(t, f) ==
  /\ IF th[t].raised \/ f.todo = <<>>
       THEN LET done == CASE f.m = "monitor" -> IF Fix60654 = "old" THEN Mask(t, "exitIf", "never") ELSE Go(t, "exit")
                          [] f.m \in {"check", "replacement"} ->
                               IF Fix60644 = "old" THEN Mask(t, "test", "never") ELSE Go(t, "test")
                          [] f.m = "keep" -> IF th[t].raised THEN Repair(t) ELSE Mask(t, "completed", "inherit")
                          [] f.m = "cache" -> ReturnCache(t)
                          [] OTHER -> Pop(t)
            IN /\ th' = [th EXCEPT ![t].stk = done,
                                   ![t].failed = (@ \/ (f.m = "keep" /\ th[t].raised)),
                                   ![t].original = IF th[t].raised THEN @
                                                  ELSE CASE f.m = "resetManager" -> FALSE
                                                         [] f.m = "restoreManager" -> TRUE
                                                         [] OTHER -> @]
               /\ removed' = (removed \/ (~th[t].raised /\ f.m = "remove"))
               /\ connected' = (connected /\ (th[t].raised \/ f.m # "close"))
       ELSE /\ Stack(t, Append(Set(t, [f EXCEPT !.todo = Tail(@)]), Call(t, Head(f.todo))))
            /\ UNCHANGED db
  /\ UNCHANGED locks

\* A synchronous exception leaves a Thread#raise available for cleanup.
\* disconnect! can replace the manager even if configure had not done so.
Fail(t, f) == /\ f.m \in {"reopen", "configure", "subscriber", "work"}
              /\ Frames(t, "keep") \cup Frames(t, "cache") # {}
              /\ ~th[t].raised
              /\ th' = [th EXCEPT ![t].raised = TRUE, ![t].stk = Pop(t),
                                   ![t].original = IF Frames(t, "keep") # {} THEN FALSE ELSE @]
              /\ UNCHANGED <<locks, db>>

BlockMask(fix) == CASE fix = "old" -> "immediate"
                    [] fix = "slow" -> "never"
                    [] OTHER -> "inherit"

\* keep_transactions_on_failure: take the snapshot before the begin.
\* An interrupt after completed = true no longer makes the yield a failure.
Keep(t, f) ==
  /\ CASE f.pc = "save" -> Stack(t, Mask(t, "begin", IF FixKeep = "old" THEN "never" ELSE "inherit"))
       [] f.pc = "begin" -> Stack(t, Mask(t, "body", BlockMask(FixKeep)))
       [] f.pc = "completed" -> Stack(t, Pop(t))
       [] f.pc = "repair" -> Stack(t, Mask(t, "putBack", "never"))
       [] f.pc = "putBack" -> th' = [th EXCEPT ![t].original = TRUE, ![t].stk = Go(t, "flag")]
       [] f.pc = "flag" -> th' = [th EXCEPT ![t].needs = TRUE, ![t].stk = Mask(t, "returned", "inherit")]
       [] f.pc = "returned" -> Stack(t, Pop(t))
  /\ UNCHANGED <<locks, db>>

\* with (also then): one nested checkout of the same thread-local lease.
\* Disarm before checkin: neither an exception on mask exit nor an error
\* from checkin itself should call it a second time.
Cache(t, f) ==
  /\ CASE f.pc = "enterCache" -> Stack(t, Mask(t, "checkout", "never"))
       [] f.pc = "checkout" ->
            \/ th' = [th EXCEPT ![t].borrowed = @ + 1,
                                ![t].stk = Mask(t, "acquired", IF FixWith = "late" THEN "inherit" ELSE "never")]
            \/ th' = [th EXCEPT ![t].raised = TRUE, ![t].stk = IF FixWith = "old" THEN Pop(t) ELSE ReturnCache(t)]
       [] f.pc = "acquired" -> Stack(t, Set(t, [f EXCEPT !.entered = TRUE, !.pc = "body", !.mask = BlockMask(FixWith)]))
       [] f.pc = "checkin" -> Stack(t, Mask(t, "ifHeld", "never"))
       [] f.pc = "ifHeld" -> Stack(t, IF f.entered THEN Go(t, "disarm") ELSE Pop(t))
       [] f.pc = "disarm" -> Stack(t, Set(t, [f EXCEPT !.entered = (FixWith = "double"), !.pc = "release"]))
       [] f.pc = "release" -> th' = [th EXCEPT ![t].borrowed = @ - 1, ![t].stk = Mask(t, "returned", "inherit")]
       [] f.pc = "returned" -> Stack(t, Pop(t))
  /\ UNCHANGED <<locks, db>>

\* ConcurrentUseCheck#synchronize: no mutex. Separate the equal? call from
\* the assignment, so a raise in the ensure can strand the marker.
Check(t, f) ==
  LET c == Conn(f.m)
  IN /\ CASE f.pc = "mark" -> /\ inside' = [inside EXCEPT ![c] = t]
                               /\ Stack(t, Go(t, "yield"))
          [] f.pc = "yield" -> /\ Stack(t, Mask(t, "body", IF Fix60644 = "old" THEN "immediate" ELSE "inherit"))
                                /\ UNCHANGED inside
          [] f.pc = "test" -> /\ Stack(t, IF inside[c] = t THEN Go(t, "clear") ELSE Pop(t))
                               /\ UNCHANGED inside
          [] f.pc = "clear" -> /\ inside' = [inside EXCEPT ![c] = 0] /\ Stack(t, Pop(t))
     /\ UNCHANGED <<monitor, db>>

\* ThreadMonitor#synchronize. The old inner :immediate shadows :never only
\* during the yield. On main, entered = true is inside the enter mask and
\* the enclosing begin. An interrupt when the exit mask pops can take the
\* rescue again: entered = false prevents a second decrement.
Monitor(t, f) ==
  /\ CASE f.pc = "enter" ->
            /\ Stack(t, IF owner = t THEN Go(t, "owner")
                        ELSE Mask(t, "lock", IF Fix60654 = "blocking" THEN "blocking" ELSE "never"))
            /\ UNCHANGED monitor
       [] f.pc = "lock" -> /\ mutex = 0 /\ mutex' = t /\ UNCHANGED <<owner, count>>
                           /\ Stack(t, Mask(t, "owner", "never"))
       [] f.pc = "owner" -> /\ owner' = t /\ UNCHANGED <<mutex, count>> /\ Stack(t, Go(t, "increment"))
       [] f.pc = "increment" -> /\ count' = count + 1 /\ UNCHANGED <<mutex, owner>>
                                /\ Stack(t, Mask(t, "entered", IF Fix60654 = "late" THEN "inherit" ELSE "never"))
       [] f.pc = "entered" -> /\ Stack(t, Set(t, [f EXCEPT !.entered = TRUE, !.pc = "body",
                                                !.mask = IF Fix60654 = "old" THEN "immediate" ELSE "inherit"]))
                              /\ UNCHANGED monitor
       [] f.pc = "exit" -> /\ Stack(t, Mask(t, "exitIf", "never")) /\ UNCHANGED monitor
       [] f.pc = "exitIf" -> /\ Stack(t, IF f.entered THEN Go(t, "decrement") ELSE Pop(t)) /\ UNCHANGED monitor
       [] f.pc = "decrement" -> /\ count' = count - 1 /\ UNCHANGED <<owner, mutex>>
                                /\ Stack(t, Go(t, IF count = 1 THEN "clearOwner" ELSE "exited"))
       [] f.pc = "clearOwner" -> /\ owner' = 0 /\ UNCHANGED <<mutex, count>> /\ Stack(t, Go(t, "unlock"))
       [] f.pc = "unlock" -> /\ mutex' = 0 /\ UNCHANGED <<owner, count>> /\ Stack(t, Go(t, "exited"))
       [] f.pc = "exited" -> /\ Stack(t, Set(t, [f EXCEPT !.entered = FALSE, !.pc = "returned", !.mask = "inherit"]))
                             /\ UNCHANGED monitor
       [] f.pc = "returned" -> /\ Stack(t, Pop(t)) /\ UNCHANGED monitor
  /\ UNCHANGED <<inside, db>>

Next == /\ UNCHANGED <<path, lock>>
        /\ \E t \in Threads :
             /\ S(t) # <<>>
             /\ \/ Send(t)
                \/ IF th[t].pending /\ Deliverable(t) THEN Raise(t)
                   ELSE LET f == Top(t)
                        IN CASE f.pc = "body" -> Body(t, f) \/ Fail(t, f)
                             [] f.m = "keep" -> Keep(t, f)
                             [] f.m = "cache" -> Cache(t, f)
                             [] f.m = "monitor" -> Monitor(t, f)
                             [] OTHER -> Check(t, f)
Spec == Init /\ [][Next]_vars
Delivered == \A t \in Threads : S(t) = <<>> /\ th[t].sent => th[t].raised /\ ~th[t].pending
TransactionsRestored == \A t \in Threads :
  Frames(t, "keep") = {} => th[t].original /\ (th[t].failed => th[t].needs)
CacheReturned == \A t \in Threads :
  /\ th[t].borrowed \in 0..2
  /\ Frames(t, "cache") = {} => th[t].borrowed = 0
Prompt == \A t \in Threads :
  path \in {"connect", "plain", "with"} /\ S(t) # <<>> /\ Top(t).m \in {"reopen", "configure", "subscriber", "work"}
    => Deliverable(t)
MaskNotWeakened == \A t \in Threads : ~th[t].weakened
InsideCleared == \A t \in Threads, m \in {"check", "replacement"} :
                   Frames(t, m) = {} => inside[Conn(m)] # t
MonitorExited == /\ \A t \in Threads : Frames(t, "monitor") = {} => mutex # t /\ owner # t
                 /\ owner = 0 => count = 0
                 /\ owner # 0 => mutex = owner
WaitMasked == \A t \in Threads : ~th[t].interruptedWait
WaitInterruptible == \A t \in Threads : S(t) # <<>> /\ Waiting(t) => Deliverable(t)
NoLeakedSocket == removed /\ Frames(1, "throw") = {} => ~connected
=============================================================================
