------------------------------- MODULE PubSub -------------------------------
(* The pub/sub of Action Cable with the Redis and the async subscription
   adapters, as of rails/rails bd3f8d6842d: SubscriberMap::Async, the Redis
   adapter's Listener, and the confirmation of a channel that streams.
   README.md maps actions to methods.

   Two subscriptions, each on a connection of its own, subscribe to a
   channel that calls stream_from once, and may be rejected or unsubscribe.
   Every add_subscriber, remove_subscriber and confirmation is a task of the
   "streamer" executor, a pool of threads that runs its tasks in any order.
   The Redis listener is one more thread. Redis is the subscriptions of the
   listener's connection and the queue of what it has still to read from
   it; the connection may drop, and Redis may be unreachable for a while.

   One step is one critical section, or one read or write of a variable
   that the Ruby does outside any lock. A task that waits for a lock while
   it holds another keeps the first.

   These are the pull requests merged since the model was written. TRUE is
   the code as it is, and FALSE replays the code before the pull request:
   ClaimsConfirmation   #59751: transmit_subscription_confirmation claims
                        the confirmation with an AtomicBoolean before it
                        sends it
   OrdersMap            #59969: SubscriberMap::Async runs add_subscriber
                        and remove_subscriber in the order they were posted
   MergesCallbacks      #59023: Listener#resubscribe drops the callbacks of
                        channels without subscribers and merges the others
                        into one entry, which one acknowledgement runs
   RestartResubscribes  #59043, its first commit: ensure_listener_running,
                        when it replaces a dead thread, clears
                        @subscribed_client and queues a resubscribe
   KeepsReconnecting    #59043, its second commit: retry_connecting? never
                        gives up. Listener#shutdown sets @stopping under
                        @subscription_lock and broadcasts @stopped;
                        retry_connecting? reads @stopping, waits on @stopped
                        under @subscription_lock unless it is set, and
                        reads it again. ensure_listener_running clears it
                        when it replaces a dead thread. FALSE has the
                        listener end after Attempts failed attempts in a
                        row, as with reconnect_attempts

   #60422 is three constants, and its values for the code as it is are
   ConnectsLocked = "sync", LocksCallbacks = TRUE and Stops = "flag". The
   other values are the code before it, "no", FALSE and "unsubscribe", and
   the designs it was chosen from:
   ConnectsLocked   "sync": Listener#listen, under @sync and then
                    @subscription_lock, reads @stopping, subscribes to
                    INTERNAL_CHANNEL, writes @subscribed_client and empties
                    @when_connected, where resubscribe takes no lock.
                    "order": it subscribes to INTERNAL_CHANNEL and then
                    writes @subscribed_client, without a lock. "lock": it
                    does that and empties @when_connected under
                    @subscription_lock alone, and resubscribe takes @sync
                    inside it
   LocksCallbacks   the listener, once next_event has returned an
                    acknowledgement, takes @subscription_lock, shifts,
                    tests and deletes under it, and posts the callbacks
                    once it has left it
   Stops            "flag": Listener#shutdown, under @subscription_lock,
                    sends UNSUBSCRIBE only if there is a client, rescues
                    ConnectionError, and joins the thread it read there;
                    the listener reads @stopping before each next_event,
                    which returns after 60 seconds without an event. It
                    needs KeepsReconnecting. "guard": resubscribe sends
                    nothing when @subscribed_client is nil

   Races is the set of unlocked windows of the listener's thread that other
   threads may enter, which the code before #60422 has both of:
   "when_connected"  Listener#listen writes @subscribed_client, subscribes
                     to INTERNAL_CHANNEL and empties @when_connected
                     without @subscription_lock. Without it, no
                     add_channel, remove_channel or shutdown runs between
                     that write and the end of that loop
   "callbacks"       the listener shifts a callback, tests the array and
                     deletes it from @subscribe_callbacks in three steps
                     without @subscription_lock. Without it, one step
   With ConnectsLocked = "lock" or "sync" the first assumes nothing, and
   with LocksCallbacks the second: the locks decide

   #60441 is StaysStopped = "channel": Listener#shutdown sets @stopping
   whether or not there is a thread, Redis#shutdown calls it on a listener
   it creates if it has none, ensure_listener_running leaves @stopping as
   it is, and add_channel and remove_channel return once @stopping is set.
   "no" is the code before it, and "listener" the design it was chosen
   from: the same shutdown, and ensure_listener_running starts no thread
   once @stopping is set, while add_channel still adds the callback and
   queues its block

   #60442 is Restart = "adapter". Restart says that the shutdown is the one
   of Server#restart, which shuts the executor down too: after the adapter
   with "adapter", as the code does, and before it with "executor", the
   code before #60442. "no" is Listener#shutdown alone, and no post is
   rejected

   Forgets is the designs for a finding that is open, and {} is the code
   as it is. With "drop" and "clear" together, or with "guard", no
   subscriber added once the listener was shut down is confirmed:
   "drop"   add_channel, when it returns because @stopping is set, deletes
            the channel from @subscribers, which its caller holds @sync for
   "clear"  Listener#shutdown, once it has joined the thread, takes @sync
            and clears @subscribers. A shutdown that found no thread
            returns before that
   "guard"  Listener#add_subscriber wraps the success callback in one that
            reads @stopping, without a lock as the listener's loop does,
            and returns if it is set. @subscribers is left as it is

   ShutdownAnytime is not a design: Listener#shutdown may start while tasks
   of the executor are queued or running, and clients may subscribe and leave after it.

   The others choose the environment. Adapter is "redis" or "async". Subs
   are the subscriptions, and SameStream says they stream from the same
   broadcasting. Rejects is how a subscription may be rejected: "before",
   reject and then stream_from, or "after". Leavers are the subscriptions
   that may unsubscribe once subscribe_to_channel has returned, and
   LeavesInBackoff says that a remove_subscriber may run between the
   listener's reset and its resubscribe, which is when it sleeps. MaxDrops is
   how often the listener's connection may drop, and Outage says that Redis
   may then be unreachable until it is restored. Shutdown says that the
   adapter may be shut down, once no task is left unless ShutdownAnytime.
   Msgs is the number of broadcasts to the first stream. *)
EXTENDS Naturals, Sequences, FiniteSets
CONSTANTS Adapter, Subs, SameStream, Rejects, Leavers, LeavesInBackoff, MaxDrops, Outage,
          Attempts, Shutdown, Msgs,
          OrdersMap, RestartResubscribes, KeepsReconnecting, MergesCallbacks, ClaimsConfirmation,
          Races, ConnectsLocked, LocksCallbacks, Stops, ShutdownAnytime, StaysStopped, Restart,
          Forgets

ASSUME Adapter \in {"redis", "async"} /\ Subs \subseteq {"s1", "s2"}
ASSUME Races \subseteq {"when_connected", "callbacks"}
ASSUME ConnectsLocked \in {"no", "order", "lock", "sync"}
ASSUME Stops \in {"unsubscribe", "guard", "flag"}
ASSUME Stops = "flag" => KeepsReconnecting
ASSUME StaysStopped \in {"no", "listener", "channel"}
ASSUME StaysStopped # "no" => Stops = "flag"
ASSUME Restart \in {"no", "executor", "adapter"}
ASSUME Restart # "no" => Adapter = "redis"
ASSUME Forgets \subseteq {"drop", "clear", "guard"}
ASSUME Forgets # {} => StaysStopped = "channel"

Redis == Adapter = "redis"
StopsByFlag == Stops = "flag"
TakesLock == ConnectsLocked \in {"lock", "sync"}
\* Where the listener's thread is while it waits in next_event. With
\* Stops = "flag" it gets there from "loop" by a read of @stopping
Waiting == IF StopsByFlag THEN "next" ELSE "loop"
Stream(s) == IF s = "s2" /\ ~SameStream THEN "b" ELSE "a"
Streams == {"a", "b"}
\* add: SubscriberMap#add_subscriber. remove: #remove_subscriber. confirm:
\* the success callback of stream_from, when the listener posts it
Tasks == {"add", "remove", "confirm"} \X Subs
None == <<"none">>
SD == <<"shutdown">>
LIS == <<"listener">>
Internal == "_action_cable_internal"
\* Redis answers an UNSUBSCRIBE with the number of subscriptions left, and
\* the listener's loop ends when it reads a zero
Unsubscribed(left, q) == IF left = {} THEN Append(q, <<"zero">>) ELSE q

VARIABLES
  wpc,      \* where each subscription's connection is, in its serial executor
  rej,      \* Channel @reject_subscription
  cnt,      \* Channel @defer_subscription_confirmation_counter
  sflag,    \* Channel @subscription_confirmation_sent
  claimed,  \* Channel @subscription_confirmation_claimed, since #59751
  conf,     \* how many confirm_subscription each subscription was sent
  task,     \* where each task of the executor is
  serq,     \* since #59969, the tasks of the SerializedExecution, in order
  sync,     \* who holds SubscriberMap @sync
  slock,    \* who holds Listener @subscription_lock
  map,      \* SubscriberMap @subscribers
  cbs,      \* Listener @subscribe_callbacks: for each channel a list of entries, each a set of callbacks
  wc,       \* Listener @when_connected
  client,   \* Listener @subscribed_client is not nil
  lpc,      \* where the listener's thread is
  lcur,     \* the channel whose acknowledgement it handles
  lsnap,    \* the channels resubscribe read from @subscribers
  lpost,    \* what the listener has still to post to the executor for the event it handles
  attempt,  \* Listener @reconnect_attempt
  rsub,     \* the channels Redis has the listener's connection subscribed to
  acks,     \* what Redis has sent on that connection and the listener has not read
  connok,   \* that connection is open
  up,       \* Redis can be reached
  drops,    \* how often the connection has dropped
  spc,      \* where Listener#shutdown is
  stopping, \* Listener @stopping, since #59043
  woken,    \* the listener waits on @stopped, and a broadcast has woken it
  gen,      \* with it, how often a dead thread was replaced
  sgen,     \* and the thread Listener#shutdown waits for
  lost,     \* Redis never answers the UNSUBSCRIBE of Listener#shutdown
  xdown,    \* Server#restart has shut the executor down
  pub,      \* the broadcasts made
  ppost,    \* async adapter: what a broadcast has still to post to the executor
  dl,       \* the invoke_callback tasks of the executor
  recv,     \* what each subscription was sent, in order
  late      \* not in Ruby: the subscriptions whose add_subscriber ran once Listener#shutdown had returned

chan == <<rej, cnt, sflag, claimed, conf>>
lis == <<lpc, lcur, lsnap, lpost, lpost, attempt>>
red == <<rsub, acks, connok, up, drops>>
pubv == <<pub, ppost, dl, recv, late>>
sd == <<spc, stopping, woken, gen, sgen, lost, xdown>>
vars == <<wpc, chan, task, serq, sync, slock, map, cbs, wc, client, lis, red, sd, pubv>>

Init ==
  /\ wpc = [s \in Subs |-> "idle"]
  /\ rej = [s \in Subs |-> FALSE]
  /\ cnt = [s \in Subs |-> 1]
  /\ sflag = [s \in Subs |-> FALSE]
  /\ claimed = [s \in Subs |-> FALSE]
  /\ conf = [s \in Subs |-> 0]
  /\ task = [T \in Tasks |-> "none"]
  /\ serq = <<>>
  /\ sync = None
  /\ slock = None
  /\ map = [c \in Streams |-> {}]
  /\ cbs = [c \in Streams |-> <<>>]
  /\ wc = <<>>
  /\ client = FALSE
  /\ lpc = "none"
  /\ lcur = "a"
  /\ lsnap = {}
  /\ lpost = {}
  /\ attempt = 0
  /\ rsub = {}
  /\ acks = <<>>
  /\ connok = FALSE
  /\ up = TRUE
  /\ drops = 0
  /\ spc = "off"
  /\ stopping = FALSE
  /\ woken = FALSE
  /\ gen = 0
  /\ sgen = 0
  /\ lost = FALSE
  /\ xdown = FALSE
  /\ pub = 0
  /\ ppost = {}
  /\ dl = {}
  /\ recv = [s \in Subs |-> <<>>]
  /\ late = {}

\* #59969 posts add_subscriber and remove_subscriber through one
\* Concurrent::SerializedExecution: one at a time, in the order of the posts
Serialized(T) == OrdersMap /\ T[1] \in {"add", "remove"}
Posted(T, q) == IF Serialized(T) THEN Append(q, T) ELSE q
MayStart(T) == task[T] = "queued" /\ (Serialized(T) => Head(serq) = T)
Released(l, T) == IF l = T THEN None ELSE l

\* The listener's thread is between its write of @subscribed_client and the
\* end of its loop over @when_connected
Draining == lpc \in {"sentinel", "drain", "snap", "prune", "resend"}
\* A task or a shutdown is between taking @subscription_lock and leaving it
Locked == slock # None \/ \E T \in Tasks : task[T] = "lock"
\* Without the "when_connected" window the two do not overlap: nothing
\* sets out for @subscription_lock while the listener is there, and the
\* listener does not get there while something has set out for it
\* With ConnectsLocked the listener takes the lock, and nothing is assumed
Window == "when_connected" \in Races \/ TakesLock
MayLock == Window \/ ~Draining
MayDrain == Window \/ ~Locked

(* ------------------------------ the channel ----------------------------- *)

\* The start of Channel#subscribe_to_channel: subscribed, which may reject,
\* calls stream_from, which posts the add_subscriber
Subscribe(s, mode) ==
  /\ wpc[s] = "idle" /\ (spc = "off" \/ ShutdownAnytime)
  /\ mode \in {"plain"} \cup Rejects
  /\ cnt' = [cnt EXCEPT ![s] = 2]
  /\ rej' = [rej EXCEPT ![s] = mode = "before"]
  /\ task' = [task EXCEPT ![<<"add", s>>] = "queued"]
  /\ serq' = Posted(<<"add", s>>, serq)
  /\ wpc' = [wpc EXCEPT ![s] = IF mode = "plain" THEN "ensure" ELSE IF mode = "before" THEN "reject" ELSE "rejectset"]
  /\ UNCHANGED <<sflag, claimed, conf, sync, slock, map, cbs, wc, client, lis, red, sd, pubv>>

SetReject(s) ==
  /\ wpc[s] = "rejectset"
  /\ rej' = [rej EXCEPT ![s] = TRUE]
  /\ wpc' = [wpc EXCEPT ![s] = "reject"]
  /\ UNCHANGED <<cnt, sflag, claimed, conf, task, serq, sync, slock, map, cbs, wc, client, lis, red, sd, pubv>>

\* stop_all_streams posts the remove_subscriber: in reject_subscription, or
\* for an unsubscribe command or a closed connection
Leave(s) ==
  /\ \/ wpc[s] = "reject"
     \/ wpc[s] = "live" /\ s \in Leavers /\ (spc = "off" \/ ShutdownAnytime)
  /\ task' = [task EXCEPT ![<<"remove", s>>] = "queued"]
  /\ serq' = Posted(<<"remove", s>>, serq)
  /\ wpc' = [wpc EXCEPT ![s] = "gone"]
  /\ UNCHANGED <<chan, sync, slock, map, cbs, wc, client, lis, red, sd, pubv>>

\* ensure_confirmation_sent at the end of subscribe_to_channel: the
\* decrement, the read of the counter, the test of the flag, and the
\* transmit with the write of the flag
WDec(s) ==
  /\ wpc[s] = "ensure"
  /\ cnt' = [cnt EXCEPT ![s] = @ - 1]
  /\ wpc' = [wpc EXCEPT ![s] = "eread"]
  /\ UNCHANGED <<rej, sflag, claimed, conf, task, serq, sync, slock, map, cbs, wc, client, lis, red, sd, pubv>>

WRead(s) ==
  /\ wpc[s] = "eread"
  /\ wpc' = [wpc EXCEPT ![s] = IF cnt[s] > 0 THEN "live" ELSE "echeck"]
  /\ UNCHANGED <<chan, task, serq, sync, slock, map, cbs, wc, client, lis, red, sd, pubv>>

Unsent(s) == IF ClaimsConfirmation THEN ~claimed[s] ELSE ~sflag[s]
Claim(s) == IF ClaimsConfirmation THEN [claimed EXCEPT ![s] = TRUE] ELSE claimed

WCheck(s) ==
  /\ wpc[s] = "echeck"
  /\ wpc' = [wpc EXCEPT ![s] = IF Unsent(s) THEN "esend" ELSE "live"]
  /\ claimed' = Claim(s)
  /\ UNCHANGED <<rej, cnt, sflag, conf, task, serq, sync, slock, map, cbs, wc, client, lis, red, sd, pubv>>

WSend(s) ==
  /\ wpc[s] = "esend"
  /\ conf' = [conf EXCEPT ![s] = @ + 1]
  /\ sflag' = [sflag EXCEPT ![s] = TRUE]
  /\ wpc' = [wpc EXCEPT ![s] = "live"]
  /\ UNCHANGED <<rej, cnt, claimed, task, serq, sync, slock, map, cbs, wc, client, lis, red, sd, pubv>>

(* ------------------------- tasks of the executor ------------------------ *)

\* the task ends, and leaves the locks it holds
Fin(T) ==
  /\ task' = [task EXCEPT ![T] = "done"]
  /\ serq' = IF Serialized(T) THEN Tail(serq) ELSE serq
  /\ sync' = Released(sync, T)
  /\ slock' = Released(slock, T)

\* SubscriberMap#add_subscriber under @sync. A channel that has subscribers,
\* or any channel of the async adapter, runs the success callback there
Add(s) ==
  LET T == <<"add", s>>  c == Stream(s) IN
  /\ MayStart(T) /\ sync = None
  /\ map[c] = {} /\ Redis => MayLock
  /\ map' = [map EXCEPT ![c] = @ \cup {s}]
  /\ sync' = T
  /\ task' = [task EXCEPT ![T] = IF map[c] = {} /\ Redis THEN "lock" ELSE IF "guard" \in Forgets THEN "guard" ELSE "cdec"]
  /\ late' = IF spc = "done" THEN late \cup {s} ELSE late
  /\ UNCHANGED <<wpc, chan, serq, slock, cbs, wc, client, lis, red, sd, pub, ppost, dl, recv>>

\* With "guard" in Forgets, the success callback reads @stopping, without
\* a lock, and returns if it is set: in the add task under @sync, or in a
\* task the listener posted
Guard(T) ==
  /\ task[T] = "guard"
  /\ IF stopping
       THEN Fin(T)
       ELSE task' = [task EXCEPT ![T] = "cdec"] /\ UNCHANGED <<serq, sync, slock>>
  /\ UNCHANGED <<wpc, chan, map, cbs, wc, client, lis, red, sd, pubv>>

\* The listener's thread is between its reset and the read of @subscribers
\* in resubscribe
Backoff == lpc \in {"retry", "wlock", "cvwait", "cvlock", "recheck", "requeue", "connect", "drain", "snap"} \/ \E i \in DOMAIN wc : wc[i] = <<"resub">>

\* SubscriberMap#remove_subscriber under @sync
Remove(s) ==
  LET T == <<"remove", s>>  c == Stream(s) IN
  /\ MayStart(T) /\ sync = None
  /\ LeavesInBackoff \/ ~Backoff
  /\ map[c] = {s} /\ Redis => MayLock
  /\ map' = [map EXCEPT ![c] = @ \ {s}]
  /\ IF map[c] = {s} /\ Redis
       THEN sync' = T /\ task' = [task EXCEPT ![T] = "lock"] /\ UNCHANGED <<serq, slock>>
       ELSE Fin(T)
  /\ UNCHANGED <<wpc, chan, cbs, wc, client, lis, red, sd, pubv>>

\* Listener#add_channel and #remove_channel take @subscription_lock.
\* add_channel: ensure_listener_running, which starts a thread or replaces a
\* dead one, and the callback is added to @subscribe_callbacks. With
\* StaysStopped = "listener", ensure_listener_running returns when it reads
\* @stopping, and since #60441 nothing clears it
Lock(T) ==
  LET c == Stream(T[2])  add == T[1] = "add"  dead == lpc \in {"dead", "crashed"} IN
  /\ T[1] \in {"add", "remove"} /\ task[T] = "lock"
  /\ slock = None
  /\ ~(StaysStopped = "channel" /\ stopping)
  /\ slock' = T
  /\ IF add /\ lpc \in {"none", "dead", "crashed"} /\ ~(StaysStopped = "listener" /\ stopping)
       THEN /\ lpc' = "connect" /\ attempt' = 0
            /\ wc' = IF dead /\ RestartResubscribes THEN Append(wc, <<"resub">>) ELSE wc
            /\ client' = IF dead /\ RestartResubscribes THEN FALSE ELSE client
            /\ stopping' = (StaysStopped # "no" /\ stopping)
            /\ gen' = IF dead /\ StopsByFlag THEN gen + 1 ELSE gen
       ELSE UNCHANGED <<lpc, attempt, wc, client, stopping, gen>>
  /\ cbs' = IF add THEN [cbs EXCEPT ![c] = Append(@, {T[2]})] ELSE cbs
  /\ task' = [task EXCEPT ![T] = "wc"]
  /\ UNCHANGED <<wpc, chan, serq, sync, map, lcur, lsnap, lpost, red, spc, woken, sgen, lost, xdown, pubv>>

\* Since #60441, add_channel and remove_channel return when they read
\* @stopping under @subscription_lock: no thread, no callback and no
\* block. With "drop" in Forgets, add_channel first deletes
\* the channel from @subscribers, under the @sync of add_subscriber
LockStopped(T) ==
  /\ T[1] \in {"add", "remove"} /\ task[T] = "lock"
  /\ slock = None
  /\ StaysStopped = "channel" /\ stopping
  /\ map' = IF "drop" \in Forgets /\ T[1] = "add" THEN [map EXCEPT ![Stream(T[2])] = {}] ELSE map
  /\ Fin(T)
  /\ UNCHANGED <<wpc, chan, cbs, wc, client, lis, red, sd, pubv>>

\* when_connected: the read of @subscribed_client
ReadClient(T) ==
  /\ T[1] \in {"add", "remove"} /\ task[T] = "wc"
  /\ task' = [task EXCEPT ![T] = IF client THEN "send" ELSE "queue"]
  /\ UNCHANGED <<wpc, chan, serq, sync, slock, map, cbs, wc, client, lis, red, sd, pubv>>

\* when_connected with a client: SUBSCRIBE or UNSUBSCRIBE is written to the
\* connection. On one that has dropped it is lost, or raises in the task
Send(T) ==
  LET c == Stream(T[2]) IN
  /\ T[1] \in {"add", "remove"} /\ task[T] = "send"
  /\ IF connok
       THEN IF T[1] = "add"
              THEN rsub' = rsub \cup {c} /\ acks' = Append(acks, <<"sub", c>>)
              ELSE rsub' = rsub \ {c} /\ acks' = Unsubscribed(rsub \ {c}, acks)
       ELSE UNCHANGED <<rsub, acks>>
  /\ Fin(T)
  /\ UNCHANGED <<wpc, chan, map, cbs, wc, client, lis, connok, up, drops, sd, pubv>>

\* when_connected without one: the block is added to @when_connected
Queue(T) ==
  /\ T[1] \in {"add", "remove"} /\ task[T] = "queue"
  /\ wc' = Append(wc, <<IF T[1] = "add" THEN "sub" ELSE "unsub", Stream(T[2])>>)
  /\ Fin(T)
  /\ UNCHANGED <<wpc, chan, map, cbs, client, lis, red, sd, pubv>>

\* The success callback of stream_from, ensure_confirmation_sent: in the
\* add task under @sync, or in a task the listener posted. The same four
\* steps as in the connection's thread
CDec(T) ==
  /\ T[1] \in {"add", "confirm"} /\ task[T] = "cdec"
  /\ IF rej[T[2]]
       THEN Fin(T) /\ UNCHANGED cnt
       ELSE /\ cnt' = [cnt EXCEPT ![T[2]] = @ - 1]
            /\ task' = [task EXCEPT ![T] = "cread"]
            /\ UNCHANGED <<serq, sync, slock>>
  /\ UNCHANGED <<wpc, rej, sflag, claimed, conf, map, cbs, wc, client, lis, red, sd, pubv>>

CRead(T) ==
  /\ task[T] = "cread"
  /\ IF cnt[T[2]] > 0
       THEN Fin(T)
       ELSE task' = [task EXCEPT ![T] = "ccheck"] /\ UNCHANGED <<serq, sync, slock>>
  /\ UNCHANGED <<wpc, chan, map, cbs, wc, client, lis, red, sd, pubv>>

CCheck(T) ==
  /\ task[T] = "ccheck"
  /\ IF Unsent(T[2])
       THEN task' = [task EXCEPT ![T] = "csend"] /\ UNCHANGED <<serq, sync, slock>>
       ELSE Fin(T)
  /\ claimed' = Claim(T[2])
  /\ UNCHANGED <<wpc, rej, cnt, sflag, conf, map, cbs, wc, client, lis, red, sd, pubv>>

CSend(T) ==
  /\ task[T] = "csend"
  /\ conf' = [conf EXCEPT ![T[2]] = @ + 1]
  /\ sflag' = [sflag EXCEPT ![T[2]] = TRUE]
  /\ Fin(T)
  /\ UNCHANGED <<wpc, rej, cnt, claimed, map, cbs, wc, client, lis, red, sd, pubv>>

\* SubscriberMap::Async#invoke_callback: one task for each subscriber and
\* message, which transmits it
Deliver(s, m) ==
  /\ <<s, m>> \in dl
  /\ dl' = dl \ {<<s, m>>}
  /\ recv' = [recv EXCEPT ![s] = Append(@, m)]
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, cbs, wc, client, lis, red, sd, pub, ppost, late>>

(* ------------------------------ the listener ---------------------------- *)

AckSeq(S) == (IF "a" \in S THEN <<<<"sub", "a">>>> ELSE <<>>) \o (IF "b" \in S THEN <<<<"sub", "b">>>> ELSE <<>>)

\* The thread of ensure_listener_running: redis_connection_for_subscriptions
\* and the start of Listener#listen, which writes @reconnect_attempt and
\* @subscribed_client
LConnect ==
  /\ lpc = "connect" /\ MayDrain
  /\ IF up
       THEN /\ connok' = TRUE /\ rsub' = {} /\ acks' = <<>>
            /\ IF TakesLock
                 THEN /\ lpc' = IF ConnectsLocked = "sync" THEN "csync" ELSE "clock"
                      /\ UNCHANGED <<client, attempt>>
                 ELSE IF StopsByFlag
                 THEN lpc' = "cset" /\ UNCHANGED <<client, attempt>>
                 ELSE /\ client' = IF ConnectsLocked = "no" THEN TRUE ELSE client
                      /\ attempt' = 0 /\ lpc' = "sentinel"
       ELSE lpc' = "rescue" /\ UNCHANGED <<connok, client, attempt, rsub, acks>>
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, cbs, wc, lcur, lsnap, lpost, up, drops, sd, pubv>>

\* With Stops = "flag" and without ConnectsLocked, Listener#listen takes
\* @subscription_lock for the read of @stopping and the two writes only
LSetClient ==
  /\ lpc = "cset" /\ slock = None
  /\ IF stopping
       THEN lpc' = "dead" /\ UNCHANGED <<client, attempt>>
       ELSE /\ client' = IF ConnectsLocked = "no" THEN TRUE ELSE client
            /\ attempt' = 0
            /\ lpc' = "sentinel"
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, cbs, wc, lcur, lsnap, lpost, red, sd, pubv>>

\* With ConnectsLocked, Listener#listen takes @sync when it is "sync", the
\* order of add_subscriber and add_channel
LTakeSync ==
  /\ lpc = "csync" /\ sync = None
  /\ sync' = LIS
  /\ lpc' = "clock"
  /\ UNCHANGED <<wpc, chan, task, serq, slock, map, cbs, wc, client, lcur, lsnap, lpost, attempt, red, sd, pubv>>

\* and then @subscription_lock, which it keeps until @when_connected is
\* empty or a command raises. With Stops = "flag" it reads @stopping
\* there, and ends
LTakeLock ==
  /\ lpc = "clock" /\ slock = None
  /\ IF stopping
       THEN lpc' = "dead" /\ sync' = Released(sync, LIS) /\ UNCHANGED <<slock, attempt>>
       ELSE slock' = LIS /\ attempt' = 0 /\ lpc' = "sentinel" /\ UNCHANGED sync
  /\ UNCHANGED <<wpc, chan, task, serq, map, cbs, wc, client, lcur, lsnap, lpost, red, sd, pubv>>

\* the listener's thread leaves the locks it holds
LLeave == sync' = Released(sync, LIS) /\ slock' = Released(slock, LIS)

\* SUBSCRIBE to INTERNAL_CHANNEL, which keeps the count of subscriptions
\* above zero. Its acknowledgement has no callback. With ConnectsLocked,
\* @subscribed_client is written after it
LSentinel ==
  /\ lpc = "sentinel"
  /\ IF connok
       THEN /\ rsub' = rsub \cup {Internal} /\ lpc' = "drain"
            /\ client' = IF ConnectsLocked = "no" THEN client ELSE TRUE
            /\ UNCHANGED <<sync, slock>>
       ELSE lpc' = "rescue" /\ LLeave /\ UNCHANGED <<rsub, client>>
  /\ UNCHANGED <<wpc, chan, task, serq, map, cbs, wc, lcur, lsnap, lpost, attempt, acks, connok, up, drops, sd, pubv>>

\* `until @when_connected.empty?`: one block, or the end of the loop. A
\* block that writes to a connection that dropped raises ConnectionError;
\* one that runs after the block of a shutdown calls a method on nil
LDrain ==
  /\ lpc = "drain"
  /\ IF wc = <<>>
       THEN lpc' = "loop" /\ LLeave /\ UNCHANGED <<wc, client, rsub, acks>>
       ELSE LET b == Head(wc) IN
            /\ wc' = Tail(wc)
            /\ IF b[1] = "resub"
                 THEN lpc' = "snap" /\ UNCHANGED <<client, rsub, acks, sync, slock>>
                 ELSE IF ~client
                 THEN lpc' = "crashed" /\ LLeave /\ UNCHANGED <<client, rsub, acks>>
                 ELSE IF ~connok
                 THEN lpc' = "rescue" /\ LLeave /\ UNCHANGED <<client, rsub, acks>>
                 ELSE /\ lpc' = "drain" /\ UNCHANGED <<sync, slock>>
                      /\ rsub' = IF b[1] = "sub" THEN rsub \cup {b[2]} ELSE IF b[1] = "unsub" THEN rsub \ {b[2]} ELSE {}
                      /\ acks' = IF b[1] = "sub" THEN Append(acks, b) ELSE Unsubscribed(rsub', acks)
                      /\ client' = (b[1] # "shutdown")
  /\ UNCHANGED <<wpc, chan, task, serq, map, cbs, lcur, lsnap, lpost, attempt, connok, up, drops, sd, pubv>>

Merged(q) == IF q = <<>> THEN <<>> ELSE <<UNION {q[i] : i \in DOMAIN q}>>
\* the callbacks of the channels that have subscribers, one entry for each
Pruned == [c \in Streams |-> IF map[c] = {} THEN <<>> ELSE Merged(cbs[c])]

\* Listener#resubscribe: the channels of @subscribers, read under @sync.
\* With ConnectsLocked = "sync" the thread has both locks, and #59023 needs
\* no step of its own. With "lock" it waits for @sync with
\* @subscription_lock held
LSnap ==
  /\ lpc = "snap"
  /\ lsnap' = {c \in Streams : map[c] # {}}
  /\ IF ConnectsLocked = "sync"
       THEN /\ cbs' = IF MergesCallbacks THEN Pruned ELSE cbs
            /\ lpc' = "resend" /\ UNCHANGED sync
       ELSE /\ sync = None
            /\ IF MergesCallbacks
                 THEN sync' = LIS /\ lpc' = "prune"
                 ELSE lpc' = "resend" /\ UNCHANGED sync
            /\ UNCHANGED cbs
  /\ UNCHANGED <<wpc, chan, task, serq, slock, map, wc, client, lcur, lpost, attempt, red, sd, pubv>>

\* #59023: still under @sync, it takes @subscription_lock for the callbacks
LPrune ==
  /\ lpc = "prune" /\ slock \in {None, LIS}
  /\ cbs' = Pruned
  /\ sync' = None
  /\ lpc' = "resend"
  /\ UNCHANGED <<wpc, chan, task, serq, slock, map, wc, client, lcur, lsnap, lpost, attempt, red, sd, pubv>>

\* and one SUBSCRIBE for all of them
LResend ==
  /\ lpc = "resend"
  /\ IF lsnap = {}
       THEN lpc' = "drain" /\ UNCHANGED <<rsub, acks, sync, slock>>
       ELSE IF ~client
       THEN IF Stops = "guard"
              THEN lpc' = "drain" /\ UNCHANGED <<rsub, acks, sync, slock>>
              ELSE lpc' = "crashed" /\ LLeave /\ UNCHANGED <<rsub, acks>>
       ELSE IF connok
       THEN lpc' = "drain" /\ rsub' = rsub \cup lsnap /\ acks' = acks \o AckSeq(lsnap) /\ UNCHANGED <<sync, slock>>
       ELSE lpc' = "rescue" /\ LLeave /\ UNCHANGED <<rsub, acks>>
  /\ UNCHANGED <<wpc, chan, task, serq, map, cbs, wc, client, lcur, lsnap, lpost, attempt, connok, up, drops, sd, pubv>>

\* next_event raises ConnectionError
LFail ==
  /\ lpc = Waiting /\ ~connok
  /\ lpc' = "rescue"
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, cbs, wc, client, lcur, lsnap, lpost, attempt, red, sd, pubv>>

\* With LocksCallbacks the listener shifts, tests and deletes under
\* @subscription_lock, and posts once it has left it
AfterAck == IF "callbacks" \in Races /\ ~LocksCallbacks THEN "ackempty" ELSE "loop"

\* next_event returns the acknowledgement of a SUBSCRIBE: the first entry
\* of the channel's callbacks is shifted and posted
\* With LocksCallbacks, next_event only returns it here: the listener
\* has the event whatever becomes of the connection, and LAckLock follows
LAck ==
  /\ lpc = Waiting /\ connok /\ acks # <<>> /\ Head(acks)[1] = "sub"
  /\ LET c == Head(acks)[2]
         now == IF cbs[c] = <<>> THEN {} ELSE Head(cbs[c])
         rest == IF cbs[c] = <<>> THEN <<>> ELSE Tail(cbs[c]) IN
     /\ acks' = Tail(acks)
     /\ lcur' = c
     /\ IF LocksCallbacks
          THEN lpc' = "acklock" /\ UNCHANGED <<cbs, lpost>>
          ELSE /\ cbs' = [cbs EXCEPT ![c] = rest]
               /\ lpost' = {<<"confirm", s>> : s \in now}
               /\ lpc' = IF now # {} THEN "ackpost" ELSE AfterAck
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, wc, client, lsnap, attempt, rsub, connok, up, drops, sd, pubv>>

\* With LocksCallbacks: under @subscription_lock, the shift, the test and
\* the delete
LAckLock ==
  /\ lpc = "acklock" /\ slock = None
  /\ LET now == IF cbs[lcur] = <<>> THEN {} ELSE Head(cbs[lcur])
         rest == IF cbs[lcur] = <<>> THEN <<>> ELSE Tail(cbs[lcur]) IN
     /\ cbs' = [cbs EXCEPT ![lcur] = rest]
     /\ lpost' = {<<"confirm", s>> : s \in now}
     /\ lpc' = IF now # {} THEN "ackpost" ELSE "loop"
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, wc, client, lcur, lsnap, attempt, red, sd, pubv>>

\* one post for each callback of the entry, since #59023; before it
\* `@executor.post(&next_callback)`, as each entry was one callback. An
\* executor that was shut down raises RejectedExecutionError, which the
\* thread does not rescue
LAckPost(T) ==
  /\ lpc = "ackpost" /\ T \in lpost
  /\ IF xdown
       THEN lpost' = {} /\ lpc' = "crashed" /\ UNCHANGED task
       ELSE /\ lpost' = lpost \ {T}
            /\ task' = [task EXCEPT ![T] = IF "guard" \in Forgets THEN "guard" ELSE "cdec"]
            /\ lpc' = IF lpost' = {} THEN AfterAck ELSE lpc
  /\ UNCHANGED <<wpc, chan, serq, sync, slock, map, cbs, wc, client, lcur, lsnap, attempt, red, sd, pubv>>

\* `if callbacks.empty?`
LAckEmpty ==
  /\ lpc = "ackempty"
  /\ lpc' = IF cbs[lcur] = <<>> THEN "ackdel" ELSE "loop"
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, cbs, wc, client, lcur, lsnap, lpost, attempt, red, sd, pubv>>

\* `@subscribe_callbacks.delete(chan)`
LAckDel ==
  /\ lpc = "ackdel"
  /\ cbs' = [cbs EXCEPT ![lcur] = <<>>]
  /\ lpc' = "loop"
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, wc, client, lcur, lsnap, lpost, attempt, red, sd, pubv>>

\* next_event returns a message: SubscriberMap#broadcast copies the
\* subscribers under @sync
LMessage ==
  /\ lpc = Waiting /\ connok /\ acks # <<>> /\ Head(acks)[1] = "msg" /\ sync = None
  /\ acks' = Tail(acks)
  /\ lpost' = {<<s, Head(acks)[3]>> : s \in map[Head(acks)[2]]}
  /\ lpc' = IF lpost' = {} THEN "loop" ELSE "msgpost"
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, cbs, wc, client, lcur, lsnap, attempt, rsub, connok, up, drops, sd, pubv>>

\* and posts an invoke_callback for each, outside the lock
LMsgPost(x) ==
  /\ lpc = "msgpost" /\ x \in lpost
  /\ IF xdown
       THEN lpost' = {} /\ lpc' = "crashed" /\ UNCHANGED dl
       ELSE /\ lpost' = lpost \ {x}
            /\ dl' = dl \cup {x}
            /\ lpc' = IF lpost' = {} THEN "loop" ELSE lpc
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, cbs, wc, client, lcur, lsnap, attempt, red, sd, pub, ppost, recv, late>>

\* next_event returns an "unsubscribe" that left no subscription, as the
\* one of a shutdown does: the thread ends
LZero ==
  /\ lpc = Waiting /\ connok /\ acks # <<>> /\ Head(acks)[1] = "zero" /\ slock = None
  /\ acks' = Tail(acks)
  /\ client' = FALSE
  /\ lpc' = "dead"
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, cbs, wc, lcur, lsnap, lpost, attempt, rsub, connok, up, drops, sd, pubv>>

\* Listener#reset in the rescue of ConnectionError, under @subscription_lock
LReset ==
  /\ lpc = "rescue" /\ slock = None
  /\ client' = FALSE
  /\ wc' = <<>>
  /\ lpc' = "retry"
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, cbs, lcur, lsnap, lpost, attempt, red, sd, pubv>>

\* retry_connecting?. Since #59043: `return false if @stopping`, then
\* wait_to_reconnect, which a delay of 0 skips, as the first of the default
\* schedule is. Before it: the thread ends after Attempts failed attempts in
\* a row, or it sleeps, then `when_connected { resubscribe }` and retry
LRetry ==
  /\ lpc = "retry"
  /\ IF KeepsReconnecting
       THEN /\ \E next \in {"wlock", "recheck"} : lpc' = IF stopping THEN "dead" ELSE next
            /\ UNCHANGED <<attempt, wc>>
       ELSE IF attempt >= Attempts
       THEN lpc' = "dead" /\ UNCHANGED <<attempt, wc>>
       ELSE /\ attempt' = attempt + 1
            /\ wc' = Append(wc, <<"resub">>) /\ lpc' = "connect"
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, cbs, client, lcur, lsnap, lpost, red, sd, pubv>>

\* wait_to_reconnect: under @subscription_lock,
\* `@stopped.wait(@subscription_lock, delay) unless @stopping`. The wait
\* leaves the lock as it starts, in the same step as the read: a broadcast
\* that comes once the lock is free finds the thread waiting
LWaitLock ==
  /\ lpc = "wlock" /\ slock = None
  /\ lpc' = IF stopping THEN "recheck" ELSE "cvwait"
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, cbs, wc, client, lcur, lsnap, lpost, attempt, red, sd, pubv>>

\* The wait ends: a broadcast of @stopped woke it, its delay ran out, or it
\* woke for no reason, as a ConditionVariable may. The model has no time,
\* so it may end at any step
LWake ==
  /\ lpc = "cvwait"
  /\ lpc' = "cvlock"
  /\ woken' = FALSE
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, cbs, wc, client, lcur, lsnap, lpost, attempt, red, spc, stopping, gen, sgen, lost, xdown, pubv>>

\* and takes @subscription_lock back before it leaves it
LWakeLock ==
  /\ lpc = "cvlock" /\ slock = None
  /\ lpc' = "recheck"
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, cbs, wc, client, lcur, lsnap, lpost, attempt, red, sd, pubv>>

\* `!@stopping`, the end of retry_connecting?: the thread ends, or goes on
\* to `when_connected { resubscribe }`
LRecheck ==
  /\ lpc = "recheck"
  /\ lpc' = IF stopping THEN "dead" ELSE "requeue"
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, cbs, wc, client, lcur, lsnap, lpost, attempt, red, sd, pubv>>

\* `when_connected { resubscribe }` and retry. @subscribed_client is nil
\* there: only this thread sets it, in listen
LRequeue ==
  /\ lpc = "requeue"
  /\ wc' = Append(wc, <<"resub">>)
  /\ lpc' = "connect"
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, cbs, client, lcur, lsnap, lpost, attempt, red, sd, pubv>>

\* With Stops = "flag", `until @stopping`: the read before each
\* next_event. The thread ends, or goes on to wait for an event
LStop ==
  /\ lpc = "loop" /\ StopsByFlag
  /\ lpc' = IF stopping THEN "dead" ELSE "next"
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, cbs, wc, client, lcur, lsnap, lpost, attempt, red, sd, pubv>>

\* and next_event returns nil after 60 seconds without an event. Only a
\* shutdown makes that a step: otherwise the thread is back where it was
LTimeout ==
  /\ lpc = "next" /\ stopping
  /\ lpc' = "loop"
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, cbs, wc, client, lcur, lsnap, lpost, attempt, red, sd, pubv>>

Listener == LConnect \/ LSetClient \/ LTakeSync \/ LTakeLock \/ LSentinel \/ LDrain \/ LSnap \/ LPrune \/ LResend \/ LFail \/ LAck \/ LAckLock \/ LAckEmpty \/ LAckDel \/ LMessage \/ LZero \/ LReset \/ LRetry \/ LWaitLock \/ LWake \/ LWakeLock \/ LRecheck \/ LRequeue \/ LStop \/ LTimeout

(* ------------------------------- shutdown ------------------------------- *)

\* A shutdown starts once no task is left, unless ShutdownAnytime
MayStop ==
  \/ ShutdownAnytime
  \/ /\ \A T \in Tasks : task[T] \in {"none", "done"}
     /\ \A s \in Subs : wpc[s] \in {"idle", "live", "gone"}

\* With Restart, the shutdown is the one of Server#restart, which also
\* shuts the executor down: after the adapter with "adapter", as the code
\* does since #60442, and before it with "executor". The executor still runs the tasks it
\* has, and rejects a post: SerializedExecution then runs an add_subscriber
\* or a remove_subscriber in the caller, which is a task here all the same,
\* and a post of the listener raises
XShutdown ==
  /\ Shutdown /\ ~xdown
  /\ \/ Restart = "executor" /\ spc = "off" /\ MayStop
     \/ Restart = "adapter" /\ spc = "done"
  /\ xdown' = TRUE
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, cbs, wc, client, lis, red, spc, stopping, woken, gen, sgen, lost, pubv>>

\* Listener#shutdown takes @subscription_lock, and returns if there never
\* was a thread. Since #59043 it sets @stopping there and broadcasts
\* @stopped, which wakes the listener if it waits on it. Since #60441 it
\* sets @stopping before it looks for a thread, and Redis#shutdown calls it
\* on a listener it creates if it has none
SStart ==
  /\ Shutdown /\ spc = "off" /\ slock = None /\ MayLock
  /\ MayStop
  /\ Restart = "executor" => xdown
  /\ IF lpc = "none"
       THEN spc' = "done" /\ stopping' = (StaysStopped # "no" \/ stopping) /\ UNCHANGED slock
       ELSE spc' = "wc" /\ slock' = SD /\ stopping' = KeepsReconnecting
  /\ woken' = (lpc = "cvwait")
  /\ sgen' = gen
  /\ UNCHANGED <<wpc, chan, task, serq, sync, map, cbs, wc, client, lis, red, gen, lost, xdown, pubv>>

\* the read of @subscribed_client. Before #60422 through when_connected,
\* which queues the block without a client
SRead ==
  /\ spc = "wc"
  /\ spc' = IF client THEN "send" ELSE IF StopsByFlag THEN "wait" ELSE "queue"
  /\ slock' = IF ~client /\ StopsByFlag THEN None ELSE slock
  /\ UNCHANGED <<wpc, chan, task, serq, sync, map, cbs, wc, client, lis, red, stopping, woken, gen, sgen, lost, xdown, pubv>>

\* With a client, UNSUBSCRIBE from everything, and the client is forgotten.
\* On a connection that has dropped the write raises, and shutdown with it,
\* or it is lost. Since #60422 shutdown rescues that, and the model also has
\* a write that Redis never answers on a connection that does not fail,
\* which the code before it waits for forever
SSend ==
  /\ spc = "send"
  /\ slock' = None
  /\ IF connok
       THEN /\ client' = FALSE /\ spc' = "wait"
            /\ \/ rsub' = {} /\ acks' = Append(acks, <<"zero">>) /\ UNCHANGED lost
               \/ StopsByFlag /\ lost' = TRUE /\ UNCHANGED <<rsub, acks>>
       ELSE /\ UNCHANGED <<rsub, acks, lost>>
            /\ IF StopsByFlag
                 THEN spc' = "wait" /\ client' = FALSE
                 ELSE \/ spc' = "raised" /\ UNCHANGED client
                      \/ client' = FALSE /\ spc' = "wait"
  /\ UNCHANGED <<wpc, chan, task, serq, sync, map, cbs, wc, lis, connok, up, drops, stopping, woken, gen, sgen, xdown, pubv>>

SQueue ==
  /\ spc = "queue"
  /\ wc' = Append(wc, <<"shutdown">>)
  /\ slock' = None
  /\ spc' = "wait"
  /\ UNCHANGED <<wpc, chan, task, serq, sync, map, cbs, client, lis, red, stopping, woken, gen, sgen, lost, xdown, pubv>>

\* Since #60422 shutdown joins the thread it read under the lock. Before it,
\* `Thread.pass while @thread.alive?` read @thread each time
CanReturn == lpc \in {"dead", "crashed"} \/ (StopsByFlag /\ gen # sgen)
SWait ==
  /\ spc = "wait" /\ CanReturn
  /\ spc' = IF "clear" \in Forgets THEN "clear" ELSE "done"
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, cbs, wc, client, lis, red, stopping, woken, gen, sgen, lost, xdown, pubv>>

\* With "clear" in Forgets, shutdown then takes @sync, with no
\* other lock, and clears @subscribers
SClear ==
  /\ spc = "clear" /\ sync = None
  /\ map' = [c \in Streams |-> {}]
  /\ spc' = "done"
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, cbs, wc, client, lis, red, stopping, woken, gen, sgen, lost, xdown, pubv>>

Stop == XShutdown \/ SStart \/ SRead \/ SSend \/ SQueue \/ SWait \/ SClear

(* ---------------------------- the environment --------------------------- *)

\* The listener's connection drops, and with o Redis cannot be reached
Drop(o) ==
  /\ drops < MaxDrops
  /\ o => Outage
  /\ connok \/ (o /\ up /\ lpc # "none")
  /\ drops' = drops + 1
  /\ connok' = FALSE /\ rsub' = {} /\ acks' = <<>>
  /\ up' = (up /\ ~o)
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, cbs, wc, client, lis, sd, pubv>>

Restore ==
  /\ ~up
  /\ up' = TRUE
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, cbs, wc, client, lis, rsub, acks, connok, drops, sd, pubv>>

\* Server#broadcast to the first stream, by one thread, one after the
\* other. Redis sends it to a connection that is subscribed; the async
\* adapter runs SubscriberMap#broadcast in the caller, which copies the
\* subscribers under @sync
Publish ==
  /\ pub < Msgs /\ ppost = {}
  /\ pub' = pub + 1
  /\ IF Redis
       THEN /\ acks' = IF connok /\ "a" \in rsub THEN Append(acks, <<"msg", "a", pub + 1>>) ELSE acks
            /\ UNCHANGED ppost
       ELSE /\ sync = None
            /\ ppost' = {<<s, pub + 1>> : s \in map["a"]}
            /\ UNCHANGED acks
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, cbs, wc, client, lis, rsub, connok, up, drops, sd, dl, recv, late>>

\* and posts an invoke_callback for each, outside the lock
PubPost(x) ==
  /\ x \in ppost
  /\ ppost' = ppost \ {x}
  /\ dl' = dl \cup {x}
  /\ UNCHANGED <<wpc, chan, task, serq, sync, slock, map, cbs, wc, client, lis, red, sd, pub, recv, late>>

\* every step of Action Cable and of its clients
Sys ==
  \/ \E s \in Subs : \/ \E mode \in {"plain", "before", "after"} : Subscribe(s, mode)
                     \/ SetReject(s) \/ Leave(s) \/ WDec(s) \/ WRead(s) \/ WCheck(s) \/ WSend(s)
                     \/ Add(s) \/ Remove(s)
                     \/ \E m \in 1..Msgs : Deliver(s, m) \/ LMsgPost(<<s, m>>) \/ PubPost(<<s, m>>)
  \/ \E T \in Tasks : LAckPost(T) \/ Lock(T) \/ LockStopped(T) \/ ReadClient(T) \/ Send(T) \/ Queue(T) \/ Guard(T) \/ CDec(T) \/ CRead(T) \/ CCheck(T) \/ CSend(T)
  \/ Listener \/ Stop

Next == Sys \/ Restore \/ Publish \/ \E o \in BOOLEAN : Drop(o)

Spec == Init /\ [][Next]_vars

\* Whatever can take a step takes it, every client subscribes and every
\* one that may leave does, and Redis comes back. The connection is not
\* bound to drop
FairSpec == Spec /\ WF_vars(Sys) /\ WF_vars(Restore) /\ WF_vars(Publish)
\* The same, but Redis may stay unreachable
DownSpec == Spec /\ WF_vars(Sys) /\ WF_vars(Publish)

(* ------------------------------ properties ------------------------------ *)

\* Nothing is left to run: only the environment can take a step. What
\* must happen in the end is stated as what holds in these states
Quiet ==
  /\ \A T \in Tasks : task[T] \in {"none", "done"}
  /\ \A s \in Subs : wpc[s] \in {"idle", "live", "gone"}
  /\ dl = {} /\ ppost = {}
  /\ lpc \in {"none", "dead", "crashed"} \/ (lpc = Waiting /\ connok /\ acks = <<>> /\ ~(StopsByFlag /\ stopping))
  /\ spc \in {"off", "wait", "done", "raised"}  \* "clear" waits for @sync only
  /\ spc = "wait" => ~CanReturn

Live(s) == wpc[s] = "live"
\* the listener's thread waits for events on an open connection, or the
\* adapter has no listener
Listens == IF Redis THEN lpc = Waiting ELSE TRUE
Running == Quiet /\ spc = "off" /\ Listens

\* No subscription is sent confirm_subscription twice
ConfirmedOnce == \A s \in Subs : conf[s] <= 1
\* A subscription that was rejected or has unsubscribed is not left in
\* @subscribers
NoLeak == Quiet => \A s \in Subs : wpc[s] = "gone" => s \notin map[Stream(s)]
\* and one that stays is in it. "drop" and "clear" have a shutdown forget them
Tracked == Quiet /\ ~(Forgets \cap {"drop", "clear"} # {} /\ stopping) => \A s \in Subs : Live(s) => s \in map[Stream(s)]
\* A subscription that stays is confirmed
Confirmed == Running => \A s \in Subs : Live(s) => conf[s] >= 1
\* Redis has the listener subscribed to every channel that has subscribers
Listening == Running /\ Redis => \A c \in Streams : map[c] # {} => c \in rsub
\* and to no other
NoIdleChannel == Running /\ Redis => \A c \in rsub \cap Streams : map[c] # {}
\* While Redis can be reached, the listener listens
StaysListening == Quiet /\ spc = "off" /\ Redis /\ up => lpc # "dead"
\* Listener#shutdown returns
ShutdownEnds == Quiet => spc # "wait"
\* A listener that waits to reconnect once a shutdown has set @stopping was
\* woken by its broadcast: the shutdown does not wait for its delay
ShutdownWakes == lpc = "cvwait" /\ stopping => woken
\* Once Listener#shutdown has returned, the listener has no thread
StaysShutDown == spc = "done" => lpc \in {"none", "dead", "crashed"}
\* and Redis, unless it never answered the UNSUBSCRIBE, has its connection
\* subscribed to nothing
NoSubscriptionLeft == spc = "done" /\ connok /\ ~lost => rsub = {}
\* A step that sends a SUBSCRIBE to Redis: Send of an add_channel, LSentinel,
\* a block of LDrain, and LResend
Subscribes ==
  \/ \E T \in Tasks : T[1] = "add" /\ task[T] = "send" /\ task'[T] = "done" /\ connok
  \/ lpc = "sentinel" /\ lpc' = "drain"
  \/ lpc = "drain" /\ lpc' = "drain" /\ wc # <<>> /\ Head(wc)[1] = "sub"
  \/ lpc = "resend" /\ lpc' = "drain" /\ lsnap # {} /\ client /\ connok
\* An action property: and Redis is sent no SUBSCRIBE
NoSubscribeAfterShutdown == [][spc = "done" => ~Subscribes]_vars
\* and a subscription whose add_subscriber ran after that is never sent
\* confirm_subscription, by the success callback or by the worker
NoConfirmationAfterShutdown == Redis => \A s \in late : conf[s] = 0
\* An action property, which holds with no design: and no client is sent
\* confirm_subscription at all. A subscription that was added before the
\* shutdown returned may be sent it afterwards, by a callback that had
\* started or was posted, or by the worker once the callback has run
NothingSentAfterShutdown == [][spc = "done" /\ Redis => conf' = conf]_vars
\* The listener's thread does not end with an exception it does not rescue
NoCrash == lpc # "crashed"
\* A temporal property, for FairSpec: every task and thread comes to rest.
\* No lock is waited for forever
Settles == <>[]Quiet
\* A temporal property: Listener#shutdown returns, even if Redis stays unreachable
ShutdownReturns == spc = "wait" ~> spc = "done"
\* A subscription is sent the broadcasts of its stream in their order
InOrder == \A s \in Subs : \A i, j \in DOMAIN recv[s] : i < j => recv[s][i] < recv[s][j]
=============================================================================
