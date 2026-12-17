------------------------------- MODULE Masks --------------------------------
(* The interrupt model at the granularity of Thread.handle_interrupt, rails/rails
   cdd145228daa. Refine the calls of Interrupt.tla without crossing every step
   of the server with every instruction of synchronize. Start with a live
   socket. No server failure or synchronous error. Each thread can receive
   one Thread#raise; the sender and the delivery are separate steps. *)
EXTENDS Naturals, Sequences
CONSTANTS Paths, Locks, Fix60644, Fix60654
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
              [] p = "connect" -> Frame("request", <<"reconnect">>)
              [] p \in {"throw", "transaction", "query"} -> Frame("request", <<p>>)
              [] OTHER -> Guard(<<p>>)
Init == /\ path \in Paths /\ lock \in Locks
        /\ th = [t \in Threads |-> [stk |-> <<Frame("return", <<>>), Start(path)>>, sent |-> FALSE, pending |-> FALSE,
                                    raised |-> FALSE, weakened |-> FALSE, interruptedWait |-> FALSE]]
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
Raise(t) ==
  LET f == Top(t)
      unwind == CASE f.pc \in {"test", "clear"} ->
                       IF Fix60644 = "bare" THEN Pop(t) ELSE Mask(t, "test", "never")
                  [] f.pc = "exit" -> IF Fix60654 = "bare" THEN Pop(t) ELSE Mask(t, "exitIf", "never")
                  [] f.m = "monitor" /\ f.pc = "returned" -> Mask(t, "exitIf", "never")
                  [] f.m = "monitor" -> Mask(t, "exit", "inherit")
                  [] f.m \in {"check", "replacement"} -> Go(t, "test")
                  [] OTHER -> Pop(t)
  IN /\ th' = [th EXCEPT ![t].pending = FALSE, ![t].raised = TRUE, ![t].stk = unwind,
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
    [] op = "reconnect" -> Sync(t, "check", <<"keep">>)
    [] op = "keep" -> [Frame("keep", <<"immediate">>) EXCEPT !.mask = "never"]
    [] op = "cache" -> [Frame("cache", <<"checkout", "immediate">>) EXCEPT !.mask = "never"]
    [] op = "immediate" -> [Frame("yield", <<"work">>) EXCEPT !.mask = "immediate"]
    [] OTHER -> Frame(op, <<>>)

Body(t, f) ==
  /\ IF th[t].raised \/ f.todo = <<>>
       THEN LET done == CASE f.m = "monitor" -> IF Fix60654 = "old" THEN Mask(t, "exitIf", "never") ELSE Go(t, "exit")
                          [] f.m \in {"check", "replacement"} ->
                               IF Fix60644 = "old" THEN Mask(t, "test", "never") ELSE Go(t, "test")
                          [] f.m = "keep" /\ th[t].raised -> Go(t, "restore")
                          [] f.m = "cache" -> Go(t, "checkinCache")
                          [] OTHER -> Pop(t)
            IN /\ Stack(t, done)
               /\ removed' = (removed \/ (~th[t].raised /\ f.m = "remove"))
               /\ connected' = (connected /\ (th[t].raised \/ f.m # "close"))
       ELSE /\ Stack(t, Append(Set(t, [f EXCEPT !.todo = Tail(@)]), Call(t, Head(f.todo))))
            /\ UNCHANGED db
  /\ UNCHANGED locks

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
                        IN CASE f.pc = "body" -> Body(t, f)
                             [] f.pc \in {"restore", "checkinCache"} -> Stack(t, Pop(t)) /\ UNCHANGED <<locks, db>>
                             [] f.m = "monitor" -> Monitor(t, f)
                             [] OTHER -> Check(t, f)
Spec == Init /\ [][Next]_vars
Delivered == \A t \in Threads : S(t) = <<>> /\ th[t].sent => th[t].raised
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
