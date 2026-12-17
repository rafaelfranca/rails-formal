------------------------------- MODULE Client -------------------------------
(* The subscriptions of the Action Cable JavaScript client against the
   commands of one connection on the server, as of rails/rails 7e7389cdaaa,
   the merge of #60671: subscriptions.js, subscription_guarantor.js and
   connection.js of the client, and connection/subscriptions.rb,
   channel/base.rb, channel/streams.rb, server/socket.rb,
   server/socket/message_buffer.rb and server/worker.rb of the server.
   README.md maps actions to methods.

   One identifier. The page creates up to N subscriptions to it, one after
   the other, and removes any of them at any moment. Without Overlap it
   creates one only when it has none, as a page that replaces an element
   does. JavaScript runs one handler at a time, so a client step is one
   whole handler: a call of the page, a message, or a timer. A server step
   is one read or write of the connection's @subscriptions hash, one
   callback of the channel, or one transmit, and a thread of the worker
   pool may stop between two of them.

   A handler that calls a callback of the page for each of several
   subscriptions is one step a callback. A callback may call create and
   unsubscribe in between.

   These are the pull requests merged since. TRUE is the code as it is, and
   FALSE replays the code before the pull request:
   TracksState  #58698: the client keeps a state for each subscription,
                idle, pending or subscribed, sends one subscribe for an
                identifier, and its guarantor watches identifiers. FALSE is
                the client of 961e845a168, the first parent of the merge:
                every subscription sends its subscribe, and the guarantor
                watches subscriptions
   Ordered      #59371: Socket#send_async posts to a
                SerializedExecutionDelegator, so the commands of one
                connection run one at a time, in the order they came. It is
                in main and in no release. FALSE is the server of every
                release up to 8.1: each command is a task of the pool, and
                two of them run at once on two threads
   Joins        #60631: with the cooldown, a subscribe that finds a
                postponed one for its identifier waits with it, also once
                the cooldown has ended. FALSE sends it at once
   BufferLocked #60649: MessageBuffer#append and #process! each run under
                one lock, with Buffers. FALSE is the buffer of 8414acd9856,
                which takes none: append reads @processing and then posts or
                buffers, and process! sets it and then posts the buffered
                commands one by one
   ForgetsFirst #60633: reject forgets every subscription of the identifier
                before it notifies any "rejected". FALSE is the client of
                17e0ede56b1, which forgets one and notifies it, then the next
   NotifiesLive #60671: check registration before each callback except
                rejected, and the state for connected and rejected. FALSE
                is the client of 734da2e653b, which notifies the full list

   Cooldown is the wait of #58698 after an unsubscribe:
   "none"   the default, subscribeCooldownInterval = 0: a subscribe is
            sent at once
   "timer"  an interval the application sets: pendingUnsubscribes and
            postponedSubscribes, two timers of that interval
   "lower"  the interval drops to zero just before the first unsubscribe
            that finds a postponed timer
   "ack"    a design: the server answers every unsubscribe (Acks), and the
            client holds its subscribes until every answer has come
   Timing says when a timer of the client may fire, the cooldown's and the
   guarantor's:
   "any"       at any moment: the interval may be shorter than the server
   "executed"  once the pool has run every command the client sent: the
               interval is longer than the server takes

   IdleConfirm  what the client does with a confirmation that finds
                subscriptions which all wait for the cooldown: "ignore" is
                the code, and "unsubscribe" the design, which is what the
                code does when it finds no subscription

   FilterIdle   leave idle subscriptions out of reject, and do not forget
                the guarantee if there is nothing to reject

   Reschedules  on unsubscribe, cancel any postponed timer and set it
                again just after the cooldown timer if anyone still waits;
                flush it instead if the interval is now zero

   Fanout also delivers data and disconnects one callback at a time, and
   lets a connected callback replace the socket before the next callback.
   Buffers has the socket's MessageBuffer: the event loop thread buffers
   the commands that arrive before Socket#handle_open has called process!,
   and a thread of the pool posts them from there. Without it the open is
   one step, and a command is posted as the client sends it: no command
   arrives while handle_open runs.

   Defers has the channel call stream_from, so its confirmation is sent
   later, by the thread that runs the callback of pubsub.subscribe.
   Rejects = "any" lets each subscribed reject independently. "never"
   disables rejection; "fixed" keeps the earlier all-or-none checks. *)
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS N, Overlap, TracksState, Ordered, Threads, Cooldown, Timing, Joins, IdleConfirm, FilterIdle, Reschedules,
          Buffers, BufferLocked, ForgetsFirst, Fanout, NotifiesLive,
          Acks, Defers, Rejects, MaxRetries, MaxDrops

Subs == 1..N
Sym == Permutations(Threads)

ASSUME Rejects \in {"never", "fixed", "any"}
ASSUME Cooldown \in {"none", "timer", "lower", "ack"}
ASSUME Timing \in {"any", "executed"}
ASSUME IdleConfirm \in {"ignore", "unsubscribe"}
ASSUME ~TracksState => Cooldown = "none"
ASSUME Cooldown = "lower" => Reschedules
ASSUME Cooldown = "ack" => Acks
ASSUME NotifiesLive => TracksState /\ ForgetsFirst

VARIABLES
  conn,     \* the client's WebSocket: "closed", "open", or "ready" once the welcome came
  sub,      \* each subscription: "new", "live" (in Subscriptions#subscriptions), "rejected"
            \* (forgotten by reject, and the page may still call unsubscribe on it) or "gone"
  st,       \* the state of each, since #58698: "idle", "pending", "subscribed", or "rejected" with NotifiesLive
  cb,       \* how often `connected` was called on each since the socket opened, at most 2
  guar,     \* the guarantor: {"id"} for pendingIdentifiers, or the pendingSubscriptions before #58698
  pu,       \* pendingUnsubscribes[identifier]: 1 while its timer runs; with "ack", the answers awaited
  ps,       \* postponedSubscribes[identifier] relative to the cooldown (see Renew)
  hd,       \* the handler that is calling callbacks of the page, which may call create and unsubscribe
  retries, drops,
  queue,    \* the commands the server received and no thread has taken
  thr,      \* each thread of the worker pool: where it is in a command, and its channel
  srv,      \* @subscriptions[identifier] of the connection: a channel, or 0
  nch,      \* the channels made on this socket
  active,   \* the channels whose `subscribed` ran and whose `unsubscribed` did not
  unsubd,   \* the channels with @unsubscribed set
  defer,    \* the channels whose confirmation waits for pubsub.subscribe
  rejecting, \* "never", "always" or "any" at each subscribed
  wire,     \* the commands the client sent and the event loop has still to read
  el,       \* the command the event loop thread is in MessageBuffer#append with
  buf,      \* @buffered_messages of the socket
  processing, \* @processing of its MessageBuffer
  hpc,      \* where the worker is in Socket#handle_open
  inbox     \* what the server transmitted and the client has still to read

client == <<conn, sub, st, cb, guar, pu, ps, hd>>
boot == <<el, buf, processing, hpc>>
server == <<queue, thr, srv, nch, active, unsubd, defer, inbox, wire, boot>>
vars == <<client, server, retries, drops, rejecting>>

Live == {s \in Subs : sub[s] = "live"}
Open == conn \in {"open", "ready"}  \* Connection#isOpen
Idle(t) == thr[t].pc = "idle"
Free == [pc |-> "idle", ch |-> 0]
\* the first of a set of subscriptions, in the order of this.subscriptions
First(set) == CHOOSE s \in set : \A o \in set : s <= o

Handler(k, left) == [k |-> k, left |-> left, late |-> "none", unsent |-> {}, early |-> FALSE]
NoHandler == Handler("none", {})
\* The first callback runs in the step that takes the snapshot. Only a
\* close has work after the last callback: reset, in finally.
AfterFirst(k, set) ==
  LET left == set \ {First(set)} IN
  IF left = {} /\ k # "close" THEN NoHandler ELSE Handler(k, left)
\* no handler of the client is calling callbacks of the page
NoHandlerRuns == hd.k = "none"
NoCommand == [cmd |-> "none", saw |-> FALSE]
\* what is left in @buffered_messages once handle_open has ended stays there
Executed == /\ queue = <<>> /\ \A t \in Threads : Idle(t)
            /\ wire = <<>> /\ el = NoCommand /\ hpc \in {"off", "done"}
Delivered == Executed /\ defer = {} /\ inbox = <<>>
TimerMay == Timing = "any" \/ Executed

Init ==
  /\ conn = "closed"
  /\ sub = [s \in Subs |-> "new"]
  /\ st = [s \in Subs |-> "idle"]
  /\ cb = [s \in Subs |-> 0]
  /\ guar = {}
  /\ pu = 0
  /\ ps = "none"
  /\ hd = NoHandler
  /\ retries = 0
  /\ drops = 0
  /\ queue = <<>>
  /\ thr = [t \in Threads |-> Free]
  /\ srv = 0
  /\ nch = 0
  /\ active = {}
  /\ unsubd = {}
  /\ defer = {}
  /\ inbox = <<>>
  /\ wire = <<>>
  /\ el = NoCommand
  /\ buf = <<>>
  /\ processing = FALSE
  /\ hpc = "off"
  /\ rejecting \in (IF Rejects = "fixed" THEN {"never", "always"} ELSE {Rejects})

-----------------------------------------------------------------------------
(* The client. A handler is a function of the state it found: c is what it
   has done so far, and c.out the commands it sent. *)

Timer == Cooldown \in {"timer", "lower"}
Postponed(p) == p \notin {"none", "off"}
Start == [st |-> st, cb |-> cb, g |-> guar, pu |-> pu, ps |-> ps, hd |-> hd, out |-> <<>>]
More(n) == IF n < 2 THEN n + 1 ELSE 2

\* Subscriptions#subscribe(subscription), with `live` the subscriptions.
\* `connected` of a subscription that joins a subscribed one is called from
\* a timer of 0 ms, which is this step
SubscribeOne(c, s, live) ==
  IF ~TracksState THEN
    IF Open THEN [c EXCEPT !.g = @ \cup {s}, !.out = Append(@, "sub")] ELSE c
  ELSE IF c.st[s] = "subscribed" THEN c
  ELSE IF c.pu > 0 \/ (Joins /\ Postponed(c.ps)) THEN
    IF Postponed(c.ps) THEN c ELSE [c EXCEPT !.ps = "queued"]
  ELSE IF \E o \in live \ {s} : c.st[o] = "subscribed" THEN
    [c EXCEPT !.st[s] = "subscribed", !.cb[s] = More(@)]
  ELSE IF \E o \in live \ {s} : c.st[o] = "pending" THEN [c EXCEPT !.st[s] = "pending"]
  ELSE IF Open THEN [c EXCEPT !.st[s] = "pending", !.g = {"id"}, !.out = Append(@, "sub")]
  ELSE c

\* subscribe for each of `set`, in the order of this.subscriptions
RECURSIVE SubscribeFrom(_, _, _, _)
SubscribeFrom(c, i, set, live) ==
  IF i > N THEN c
  ELSE SubscribeFrom(IF i \in set THEN SubscribeOne(c, i, live) ELSE c, i + 1, set, live)
SubscribeAll(c, set) == SubscribeFrom(c, 1, set, Live)

\* resetUnsubscribeCooldownLater. With a fixed interval, a timer already
\* queued is due before the new cooldown ends ("first"). If it fires and
\* postpones again, that second deadline is later than the cooldown's.
\* With rescheduling the two deadlines coincide, cooldown timer first.
\* "empty" has the old timer but no waiter to which the bound applies.
Renew(c, live) ==
  IF c.ps = "off" THEN c
  ELSE IF ~Postponed(c.ps) THEN [c EXCEPT !.pu = 1]
  ELSE IF Cooldown = "lower" THEN
    SubscribeAll([c EXCEPT !.pu = 0, !.ps = "off"], live)
  ELSE IF Reschedules THEN
    [c EXCEPT !.pu = 1, !.ps = IF live = {} THEN "none" ELSE "aligned"]
  ELSE [c EXCEPT !.pu = 1, !.ps = IF live = {} THEN "empty" ELSE "first"]

\* remove calls this after forgetting the last subscription; cleanup can
\* still have live subscriptions. Both send before resetting the cooldown.
Unsubscribe(c, live) ==
  LET sent == [c EXCEPT !.g = {}, !.out = IF Open THEN Append(@, "unsub") ELSE @] IN
  IF Timer THEN Renew(sent, live)
  ELSE IF Cooldown = "ack" /\ Open THEN [sent EXCEPT !.pu = @ + 1]
  ELSE sent

Apply(c) ==
  /\ st' = c.st
  /\ cb' = c.cb
  /\ guar' = c.g
  /\ pu' = c.pu
  /\ ps' = c.ps
  /\ hd' = c.hd
  /\ IF Buffers THEN wire' = wire \o c.out /\ queue' = queue
     ELSE queue' = queue \o c.out /\ wire' = wire

\* WebSocket onopen
Opens ==
  /\ conn = "closed"
  /\ NoHandlerRuns
  /\ conn' = "open"
  /\ hpc' = IF Buffers THEN "welcome" ELSE "off"
  /\ UNCHANGED <<sub, st, cb, guar, pu, ps, hd, queue, thr, srv, nch, active, unsubd, defer, inbox,
                 wire, el, buf, processing, retries, drops, rejecting>>

\* the welcome message: Subscriptions#reload
Welcome ==
  /\ conn = "open"
  /\ NoHandlerRuns
  /\ hpc # "welcome"
  /\ conn' = "ready"
  /\ Apply(SubscribeAll(Start, Live))
  /\ UNCHANGED <<sub, thr, srv, nch, active, unsubd, defer, inbox, retries, drops, rejecting, boot>>

\* Subscriptions#create
Create(s) ==
  /\ sub[s] = "new"
  /\ \A j \in 1..(s - 1) : sub[j] # "new"
  /\ Overlap \/ Live = {}
  /\ sub' = [sub EXCEPT ![s] = "live"]
  /\ Apply(SubscribeOne(Start, s, Live \cup {s}))
  /\ UNCHANGED <<conn, thr, srv, nch, active, unsubd, defer, inbox, retries, drops, rejecting, boot>>

\* Subscription#unsubscribe: Subscriptions#remove, which forgets it and sends
\* an unsubscribe when no subscription of the identifier is left. The page
\* may call it on a subscription that was rejected, once
Remove(s) ==
  /\ sub[s] \in {"live", "rejected"}
  /\ sub' = [sub EXCEPT ![s] = "gone"]
  /\ LET c == [Start EXCEPT !.st[s] = "idle", !.cb[s] = 0, !.g = IF ~TracksState THEN @ \ {s} ELSE @] IN
     Apply(IF Live \ {s} # {} THEN c
           ELSE IF ~TracksState THEN [c EXCEPT !.out = IF Open THEN <<"unsub">> ELSE <<>>]
           ELSE Unsubscribe(c, {}))
  /\ UNCHANGED <<conn, thr, srv, nch, active, unsubd, defer, inbox, retries, drops, rejecting, boot>>

\* Pending and subscribed include joining a shared subscribe. An idle
\* subscription has not yet sent or joined one on this socket. Save that
\* fact before forget overwrites the state, until each callback's turn.
Waiting == {s \in Live : st[s] = "idle"}
Cleanup == IF IdleConfirm = "unsubscribe" THEN Waiting = Live ELSE Live = {}
Rejected == IF FilterIdle THEN Live \ Waiting ELSE Live
RejectHandler ==
  [AfterFirst("rej", Rejected) EXCEPT !.unsent = (Rejected \cap Waiting) \ {First(Rejected)},
                                     !.early = First(Rejected) \in Waiting]

Forgotten == [s \in Subs |-> IF sub[s] = "live" THEN "rejected" ELSE sub[s]]

\* Connection.events.message
Deliver ==
  /\ conn = "ready"
  /\ NoHandlerRuns
  /\ inbox # <<>>
  /\ inbox' = Tail(inbox)
  /\ LET pending == {s \in Live : st[s] = "pending"} IN
     CASE Head(inbox) = "conf" /\ ~TracksState ->
            \* confirmSubscription, then `connected` for every subscription of the identifier
            /\ Apply([Start EXCEPT !.g = @ \ Live,
                                   !.cb = [s \in Subs |-> IF s \in Live THEN More(cb[s]) ELSE cb[s]]])
            /\ UNCHANGED sub
       [] Head(inbox) = "conf" /\ TracksState ->
            /\ Apply(IF Cleanup THEN Unsubscribe(Start, Live)
                     ELSE IF pending = {} THEN [Start EXCEPT !.g = {}]
                     \* confirmSubscription marks every pending one subscribed, and
                     \* the handler then calls connected on each: on the first now
                     ELSE [Start EXCEPT !.g = {},
                                        !.st = [s \in Subs |-> IF s \in pending THEN "subscribed" ELSE st[s]],
                                        !.cb[First(pending)] = More(@),
                                        !.hd = AfterFirst("conf", pending)])
            /\ UNCHANGED sub
       [] Head(inbox) = "rej" /\ TracksState /\ Rejected # {} ->
            \* Subscriptions#reject: guarantor.forget, then, for each
            \* subscription selected, forget and notify "rejected".
            \* Since #60633 every forget runs before the first notify. The
            \* first is notified now
            LET forgot == IF ForgetsFirst THEN Rejected ELSE {First(Rejected)} IN
            /\ sub' = [s \in Subs |-> IF s \in forgot THEN "rejected" ELSE sub[s]]
            /\ Apply([Start EXCEPT !.g = {},
                                   !.st = [s \in Subs |-> IF s \notin forgot THEN st[s]
                                                          ELSE IF NotifiesLive THEN "rejected" ELSE "idle"],
                                   !.cb = [s \in Subs |-> IF s \in forgot THEN 0 ELSE cb[s]],
                                   !.hd = RejectHandler])
       [] Head(inbox) = "rej" /\ TracksState /\ Rejected = {} ->
            /\ UNCHANGED sub
            /\ Apply(IF FilterIdle THEN Start ELSE [Start EXCEPT !.g = {}])
       [] Head(inbox) = "rej" /\ ~TracksState ->
            \* Subscriptions#reject before #58698
            /\ sub' = Forgotten
            /\ Apply([Start EXCEPT !.g = @ \ Live,
                                   !.st = [s \in Subs |-> IF s \in Live THEN "idle" ELSE st[s]],
                                   !.cb = [s \in Subs |-> IF s \in Live THEN 0 ELSE cb[s]]])
       [] Head(inbox) = "ack" ->
            \* the design: the last answer sends what was held
            /\ Apply(IF Cooldown # "ack" \/ pu = 0 THEN Start
                     ELSE IF pu > 1 \/ ~Postponed(ps) THEN [Start EXCEPT !.pu = @ - 1]
                     ELSE SubscribeAll([Start EXCEPT !.pu = 0, !.ps = "none"], Live))
            /\ UNCHANGED sub
  /\ UNCHANGED <<conn, thr, srv, nch, active, unsubd, defer, retries, drops, rejecting, boot>>

(* The rest of a handler that calls callbacks of the page, one callback a
   step. A callback may call create and unsubscribe: Create and Remove may
   run between two of these steps, as calls of the callback notified last.
   The handler walks the subscriptions it found when it started. *)

\* Let an active channel send data. Only delivery is modelled, not the
\* broadcast. With one recipient there is no gap between callbacks.
Receive ==
  /\ Fanout /\ conn = "ready" /\ NoHandlerRuns
  /\ active # {} /\ Cardinality(Live) > 1
  /\ hd' = AfterFirst("data", Live)
  /\ UNCHANGED <<conn, sub, st, cb, guar, pu, ps, server, retries, drops, rejecting>>

\* reject has already forgotten even the subscriptions it should notify.
\* Only an explicit unsubscribe changes the marker back to idle.
Invoke(s) ==
  IF ~NotifiesLive THEN TRUE
  ELSE IF hd.k = "rej" THEN st[s] = "rejected"
  ELSE s \in Live /\ (hd.k # "conf" \/ st[s] = "subscribed")

NotifyNext ==
  /\ hd.left # {}
  /\ LET s == First(hd.left)
         left == hd.left \ {s}
         next == IF left = {} /\ hd.k # "close" THEN NoHandler ELSE Handler(hd.k, left)
         forget == hd.k = "rej" /\ ~ForgetsFirst IN
     /\ sub' = IF forget /\ s \in Live THEN [sub EXCEPT ![s] = "rejected"] ELSE sub
     /\ st' = IF forget THEN [st EXCEPT ![s] = "idle"] ELSE st
     /\ cb' = IF forget THEN [cb EXCEPT ![s] = 0]
              ELSE IF hd.k = "conf" /\ Invoke(s) THEN [cb EXCEPT ![s] = More(@)] ELSE cb
     \* Remember a callback on a removed subscription for the invariants.
     /\ hd' = [next EXCEPT !.late = IF Invoke(s) /\ sub[s] = "gone" THEN hd.k ELSE "none",
                           !.unsent = hd.unsent \ {s},
                           !.early = Invoke(s) /\ s \in hd.unsent]
  /\ UNCHANGED <<conn, guar, pu, ps, server, retries, drops, rejecting>>

\* the timer of resetUnsubscribeCooldownLater
CooldownEnds ==
  /\ Timer /\ pu > 0
  /\ ps \notin {"first", "empty"}
  /\ NoHandlerRuns
  /\ TimerMay
  /\ pu' = 0
  /\ UNCHANGED <<conn, sub, st, cb, guar, ps, hd, server, retries, drops, rejecting>>

\* The postponedSubscribes timer deletes its entry, then calls subscribe.
\* It can beat a renewed cooldown: SubscribeOne then postpones again.
DispatchPostponed == SubscribeAll([Start EXCEPT !.ps = "none"], Live)
PostponedFires ==
  /\ Timer /\ Postponed(ps)
  /\ pu = 0 \/ ps \in {"first", "empty"}
  /\ NoHandlerRuns
  /\ TimerMay
  /\ LET c == DispatchPostponed IN
     Apply(IF ps = "first" /\ Postponed(c.ps) THEN [c EXCEPT !.ps = "second"] ELSE c)
  /\ UNCHANGED <<conn, sub, thr, srv, nch, active, unsubd, defer, inbox, retries, drops, rejecting, boot>>

\* the guarantor's timer sends a subscribe for the pending identifier.
\* Before #58698 it subscribed each pending subscription again
Retry ==
  /\ retries < MaxRetries
  /\ guar # {}
  /\ Open
  /\ NoHandlerRuns
  /\ TimerMay
  /\ retries' = retries + 1
  /\ Apply(IF ~TracksState THEN SubscribeAll(Start, guar)
           ELSE [Start EXCEPT !.out = <<"sub">>])
  /\ UNCHANGED <<conn, sub, thr, srv, nch, active, unsubd, defer, inbox, drops, rejecting, boot>>

\* The socket closes. The server's Connection, its subscriptions and its
\* tasks belong to the old socket: the next one starts empty. Since #58698
\* Subscriptions#reset clears the states, the guarantor and the timers
Reset ==
  /\ cb' = [s \in Subs |-> 0]
  /\ st' = [s \in Subs |-> IF s \in Live THEN "idle" ELSE st[s]]
  /\ guar' = IF ~TracksState THEN guar ELSE {}
  /\ pu' = 0
  /\ ps' = IF ps = "off" THEN "off" ELSE "none"

FinishClose ==
  /\ hd.k = "close" /\ hd.left = {}
  /\ Reset
  /\ hd' = NoHandler
  /\ UNCHANGED <<conn, sub, server, retries, drops, rejecting>>

Drop ==
  /\ drops < MaxDrops
  /\ Open
  \* disconnect then connect in A.connected: Connection.open replaces a
  \* closing socket. It skips onclose and resets under the running loop.
  /\ NoHandlerRuns \/ (Fanout /\ hd.k = "conf")
  /\ drops' = drops + 1
  /\ conn' = "closed"
  /\ IF Fanout /\ NoHandlerRuns /\ Live # {} THEN
       /\ hd' = AfterFirst("close", Live)
       /\ UNCHANGED <<st, cb, guar, pu, ps>>
     ELSE /\ Reset
          /\ UNCHANGED hd
  /\ queue' = <<>>
  /\ thr' = [t \in Threads |-> Free]
  /\ srv' = 0
  /\ nch' = 0
  /\ active' = {}
  /\ unsubd' = {}
  /\ defer' = {}
  /\ inbox' = <<>>
  /\ wire' = <<>>
  /\ el' = NoCommand
  /\ buf' = <<>>
  /\ processing' = FALSE
  /\ hpc' = "off"
  /\ UNCHANGED <<sub, retries, rejecting>>

-----------------------------------------------------------------------------
(* The server: Subscriptions#execute_command on a thread of the worker pool *)

Goto(t, pc) == thr' = [thr EXCEPT ![t].pc = pc]
Done(t) == thr' = [thr EXCEPT ![t] = Free]
Transmit(m) == inbox' = Append(inbox, m)

\* a thread takes the next command; with #59371, once the one before has ended
Take(t) ==
  /\ Idle(t)
  /\ queue # <<>>
  /\ Ordered => (\A u \in Threads : Idle(u)) /\ hpc \in {"off", "done"}
  /\ queue' = Tail(queue)
  /\ Goto(t, IF Head(queue) = "sub" THEN "add_check" ELSE "rem_find")
  /\ UNCHANGED <<client, srv, nch, active, unsubd, defer, inbox, retries, drops, rejecting, wire, boot>>

(* Socket#on_message on the event loop thread, and Socket#handle_open on a
   thread of the pool, with Buffers. With BufferLocked (#60649),
   MessageBuffer#append and #process! each run under one lock. *)

\* MessageBuffer#append: processing?
AppendReads ==
  /\ Buffers /\ ~BufferLocked
  /\ wire # <<>> /\ el = NoCommand
  /\ el' = [cmd |-> Head(wire), saw |-> processing]
  /\ wire' = Tail(wire)
  /\ UNCHANGED <<client, queue, thr, srv, nch, active, unsubd, defer, inbox, buf, processing, hpc,
                 retries, drops, rejecting>>

\* and then receive, which posts the command, or buffer
AppendActs ==
  /\ el # NoCommand
  /\ IF el.saw THEN queue' = Append(queue, el.cmd) /\ buf' = buf
     ELSE buf' = Append(buf, el.cmd) /\ queue' = queue
  /\ el' = NoCommand
  /\ UNCHANGED <<client, thr, srv, nch, active, unsubd, defer, inbox, wire, processing, hpc,
                 retries, drops, rejecting>>

AppendLocked ==
  /\ Buffers /\ BufferLocked
  /\ wire # <<>>
  /\ wire' = Tail(wire)
  /\ IF processing THEN queue' = Append(queue, Head(wire)) /\ buf' = buf
     ELSE buf' = Append(buf, Head(wire)) /\ queue' = queue
  /\ UNCHANGED <<client, thr, srv, nch, active, unsubd, defer, inbox, el, processing, hpc,
                 retries, drops, rejecting>>

\* handle_open: @connection.handle_open, which sends the welcome
OpenWelcomes ==
  /\ hpc = "welcome"
  /\ hpc' = "process"
  /\ UNCHANGED <<client, queue, thr, srv, nch, active, unsubd, defer, inbox, wire, el, buf,
                 processing, retries, drops, rejecting>>

\* message_buffer.process!: @processing = true
OpenProcesses ==
  /\ hpc = "process"
  /\ processing' = TRUE
  /\ IF BufferLocked THEN queue' = queue \o buf /\ buf' = <<>> /\ hpc' = "done"
     ELSE hpc' = "drain" /\ UNCHANGED <<queue, buf>>
  /\ UNCHANGED <<client, thr, srv, nch, active, unsubd, defer, inbox, wire, el, retries, drops,
                 rejecting>>

\* receive_buffered_messages: receive buffered_messages.shift until
\* buffered_messages.empty?
OpenDrains ==
  /\ hpc = "drain"
  /\ IF buf = <<>> THEN hpc' = "done" /\ UNCHANGED <<queue, buf>>
     ELSE queue' = Append(queue, Head(buf)) /\ buf' = Tail(buf) /\ hpc' = hpc
  /\ UNCHANGED <<client, thr, srv, nch, active, unsubd, defer, inbox, wire, el, processing,
                 retries, drops, rejecting>>

\* add: raise AlreadySubscribedError if subscriptions.key?(id_key)
AddCheck(t) ==
  /\ thr[t].pc = "add_check"
  /\ IF srv # 0 THEN Done(t) ELSE Goto(t, "add_set")
  /\ UNCHANGED <<client, queue, srv, nch, active, unsubd, defer, inbox, retries, drops, rejecting, wire, boot>>

\* subscriptions[id_key] = subscription_from_identifier(id_key)
AddSet(t) ==
  /\ thr[t].pc = "add_set"
  /\ nch' = nch + 1
  /\ srv' = nch + 1
  /\ thr' = [thr EXCEPT ![t] = [pc |-> "add_run", ch |-> nch + 1]]
  /\ UNCHANGED <<client, queue, active, unsubd, defer, inbox, retries, drops, rejecting, wire, boot>>

\* subscribe_to_channel runs `subscribed`, which may reject, or call
\* stream_from, which returns at once when @unsubscribed is set
AddRun(t) ==
  /\ thr[t].pc = "add_run"
  /\ \/ /\ rejecting # "always"
        /\ active' = active \cup {thr[t].ch}
        /\ Goto(t, "add_conf")
        /\ UNCHANGED <<unsubd, defer>>
     \/ /\ Defers /\ rejecting # "always"
        /\ thr[t].ch \notin unsubd
        /\ active' = active \cup {thr[t].ch}
        /\ defer' = defer \cup {thr[t].ch}
        /\ Done(t)
        /\ UNCHANGED unsubd
     \/ /\ rejecting # "never"
        \* reject_subscription: remove_subscription(self), whose first half
        \* is unsubscribe_from_channel
        /\ unsubd' = unsubd \cup {thr[t].ch}
        /\ Goto(t, "rej_del")
        /\ UNCHANGED <<active, defer>>
  /\ UNCHANGED <<client, queue, srv, nch, inbox, retries, drops, rejecting, wire, boot>>

\* ensure_confirmation_sent, with nothing deferred
AddConfirm(t) ==
  /\ thr[t].pc = "add_conf"
  /\ Transmit("conf")
  /\ Done(t)
  /\ UNCHANGED <<client, queue, srv, nch, active, unsubd, defer, retries, drops, rejecting, wire, boot>>

\* and its second: subscriptions.delete(subscription.identifier), whatever
\* channel the identifier has by now
RejectDelete(t) ==
  /\ thr[t].pc = "rej_del"
  /\ srv' = 0
  /\ Goto(t, "rej_tx")
  /\ UNCHANGED <<client, queue, nch, active, unsubd, defer, inbox, retries, drops, rejecting, wire, boot>>

\* transmit_subscription_rejection
RejectTx(t) ==
  /\ thr[t].pc = "rej_tx"
  /\ Transmit("rej")
  /\ Done(t)
  /\ UNCHANGED <<client, queue, srv, nch, active, unsubd, defer, retries, drops, rejecting, wire, boot>>

\* the callback of pubsub.subscribe: ensure_confirmation_sent, which does
\* not look at whether the channel was unsubscribed since
DeferredConfirm(ch) ==
  /\ ch \in defer
  /\ defer' = defer \ {ch}
  /\ Transmit("conf")
  /\ UNCHANGED <<client, queue, thr, srv, nch, active, unsubd, retries, drops, rejecting, wire, boot>>

After(t) == IF Acks THEN Goto(t, "ack_tx") ELSE Done(t)

\* remove: subscription = find(data)
RemFind(t) ==
  /\ thr[t].pc = "rem_find"
  /\ IF srv = 0 THEN After(t) ELSE thr' = [thr EXCEPT ![t] = [pc |-> "rem_unsub", ch |-> srv]]
  /\ UNCHANGED <<client, queue, srv, nch, active, unsubd, defer, inbox, retries, drops, rejecting, wire, boot>>

\* remove_subscription: unsubscribe_from_channel, which sets @unsubscribed
\* and runs `unsubscribed`
RemUnsubscribe(t) ==
  /\ thr[t].pc = "rem_unsub"
  /\ active' = active \ {thr[t].ch}
  /\ unsubd' = unsubd \cup {thr[t].ch}
  /\ Goto(t, "rem_del")
  /\ UNCHANGED <<client, queue, srv, nch, defer, inbox, retries, drops, rejecting, wire, boot>>

\* and then subscriptions.delete(subscription.identifier), whatever
\* channel the identifier has by now
RemDelete(t) ==
  /\ thr[t].pc = "rem_del"
  /\ srv' = 0
  /\ After(t)
  /\ UNCHANGED <<client, queue, nch, active, unsubd, defer, inbox, retries, drops, rejecting, wire, boot>>

\* the design: an answer to every unsubscribe
AckTx(t) ==
  /\ thr[t].pc = "ack_tx"
  /\ Transmit("ack")
  /\ Done(t)
  /\ UNCHANGED <<client, queue, srv, nch, active, unsubd, defer, retries, drops, rejecting, wire, boot>>

Next ==
  \/ Opens \/ Welcome \/ Deliver \/ Receive \/ NotifyNext \/ Drop \/ FinishClose
  \/ CooldownEnds \/ PostponedFires \/ Retry
  \/ \E s \in Subs : Create(s) \/ Remove(s)
  \/ \E t \in Threads : Take(t) \/ AddCheck(t) \/ AddSet(t) \/ AddRun(t) \/ AddConfirm(t)
                        \/ RejectDelete(t) \/ RejectTx(t)
                        \/ RemFind(t) \/ RemUnsubscribe(t) \/ RemDelete(t) \/ AckTx(t)
  \/ \E ch \in defer : DeferredConfirm(ch)
  \/ AppendReads \/ AppendActs \/ AppendLocked \/ OpenWelcomes \/ OpenProcesses \/ OpenDrains

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
TypeOK ==
  /\ conn \in {"closed", "open", "ready"}
  /\ sub \in [Subs -> {"new", "live", "rejected", "gone"}]
  /\ st \in [Subs -> {"idle", "pending", "subscribed", "rejected"}]
  /\ cb \in [Subs -> 0..2]
  /\ guar \subseteq (IF ~TracksState THEN Live ELSE {"id"})
  /\ pu \in Nat
  /\ ps \in {"none", "queued", "empty", "first", "second", "aligned", "off"}
  /\ srv \in 0..nch
  /\ active \subseteq 1..nch
  /\ defer \subseteq 1..nch
  /\ unsubd \subseteq 1..nch
  /\ hpc \in {"off", "welcome", "process", "drain", "done"}
  /\ processing \in BOOLEAN
  /\ hd \in [k : {"none", "rej", "conf", "data", "close"}, left : SUBSET Subs,
             late : {"none", "rej", "conf", "data", "close"}, unsent : SUBSET Subs, early : BOOLEAN]

\* Nothing is on its way and no timer of the cooldown runs: what the client
\* and the server hold now is what they keep, but for the guarantor
Settled == conn = "ready" /\ Delivered /\ pu = 0 /\ ~Postponed(ps) /\ NoHandlerRuns
\* and the guarantor has nothing to send again
Quiet == Settled /\ guar = {}

\* the client told the subscription that it is connected
Believes(s) == IF ~TracksState THEN cb[s] >= 1 ELSE st[s] = "subscribed"

\* The guarantor does not retry forever: while it retries, the server has
\* no subscription, so the next subscribe is answered. With one, every
\* retry raises AlreadySubscribedError, and nothing answers
NoEndlessRetry == Settled /\ guar # {} => srv = 0
\* No ghost: a subscription that was told it is connected is one the server has
NoGhost == Quiet /\ (\E s \in Live : Believes(s)) => srv # 0
\* and the server has none that the client let go of
NoServerOnly == Quiet /\ srv # 0 => Live # {}
\* Every subscription the page keeps was told it is connected
AllConnected == Quiet => \A s \in Live : Believes(s)
\* A subscription left pending has a subscribe on its way, or the guarantor
\* sending one again. The client calls guarantee with every subscribe it
\* sends, and forgets the identifier once it is answered, so the guarantor
\* watches the identifier whenever a subscription is pending, but inside a
\* handler that has still to notify
PendingIsCovered ==
  TracksState /\ NoHandlerRuns /\ (\E s \in Live : st[s] = "pending") => guar # {}
\* `connected` is called once for each, for one socket
ConnectedOnce == \A s \in Subs : cb[s] <= 1
\* `connected` is not called on a subscription the page has unsubscribed
NoConnectedAfterUnsubscribe == \A s \in Subs : sub[s] = "gone" => cb[s] = 0
RejectedOnlyAfterOwnSubscribe == ~hd.early
\* Once reload has run, the timer (or an acknowledgement) must still
\* be due for any live subscription that has not yet joined a subscribe.
IdleIsCovered == TracksState /\ conn = "ready" /\ Waiting # {} => Postponed(ps)
\* At the renewed cooldown deadline, a subscribe already waiting at
\* renewal must not still need a second interval. This is timer order,
\* not a bound on when the event loop runs a task that is already due.
PostponedWithinCooldown ==
  conn = "ready" /\ pu = 0 /\ Waiting # {} =>
    /\ ps # "second"
    /\ ps = "aligned" => DispatchPostponed.out = <<"sub">>
NoRejectedAfterUnsubscribe == hd.late # "rej"
NoReceivedAfterUnsubscribe == hd.late # "data"
NoDisconnectedAfterUnsubscribe == hd.late # "close"
\* Registration survives a reset; a confirmation must not.
ConnectedOnlySubscribed == \A s \in Live : cb[s] > 0 => st[s] = "subscribed"
\* No command stays in @buffered_messages, which nothing reads once
\* handle_open has ended
NoStuckCommand == hpc = "done" /\ el = NoCommand => buf = <<>>
\* No channel is left running that the connection has lost: its streams
\* stay, and nothing unsubscribes it until the socket closes
NoLostChannel == Settled => active \subseteq {srv}
=============================================================================
