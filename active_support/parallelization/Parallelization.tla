--------------------------- MODULE Parallelization ---------------------------
(* The shutdown of ActiveSupport::Testing::Parallelization, the process
   executor of parallel tests, as of rails/rails 18d78f77bdf5, with #59730,
   #60320, #60323, #60331, #60363 and #61388. The parent process runs a DRb
   server, forked workers take tests from it and record results on it, and
   Parallelization#shutdown waits for them. README.md maps actions to methods.

   One step of a worker is one DRb call with the Ruby before it; one step of
   the parent is one waitpid of the shutdown, before #61388 one pass of a loop
   of it, or one write to a map of the server. A worker process can die between
   any two of its steps.

   This one is "blocks" for #61388, and "polls" replays the code before it:
   Waits            how the parent waits for the workers. "blocks":
                    Server#shutdown closes the distributor at once, takes the
                    pids the server has, waits for each in a blocking
                    waitpid, and then removes them from @worker_pids.
                    "polls": the sweep of Parallelization#shutdown, the first
                    loop of Server#shutdown, and wait_for_active_workers,
                    each with WNOHANG

   These are TRUE for the code as it is, and FALSE replays the code before
   the fix. Reaps and DrainReaps are about the loops of "polls", and do
   nothing with "blocks":
   Reaps            #57052: wait_for_active_workers reaps dead workers
   ReportsTeardown  #59730: a worker reports a StandardError of its
                    parallelize_teardown hooks, and always calls stop_worker
   DrainReaps       #60320: the first loop of Server#shutdown reaps dead
                    workers too, and stops waiting once it has found one

   This one is "all" for #60323, "none" replays the code before it, and
   "join" is a variant it rules out:
   ExitStatus       where the parent keeps a worker's exit status, to fail
                    the run at the end of the shutdown when it is non-zero:
                    "all" wherever it reaps the worker, "join" only at the
                    blocking waitpid at the end, "none" nowhere

   This one is "fork" for #60331, "worker" replays the code before it, and
   "fork_two_maps" is a variant it rules out:
   Registers        who tells the server of a worker, and what the server
                    keeps. "worker": only the worker, with start_worker, and
                    the server writes @active_workers and then @worker_pids.
                    "fork_two_maps": Parallelization#start too, with the pid
                    fork returned, and the server still writes the two maps.
                    "fork": the same with @worker_pids alone, so that
                    start_worker and stop_worker are one write each

   This one is TRUE for #59730, and FALSE is a variant it rules out:
   RecordsAfterJoin the teardown errors are recorded after every worker has
                    exited, not when the server has no active worker left

   The others choose the environment. Stealing is work_stealing. CrashAt is
   the set of worker states in which the process may die (a kill, a segfault,
   exit!). Raises is what parallelize_teardown may raise: "std", a
   StandardError, and "other", any other exception that ends the process with
   a non-zero status, such as a failed assert. An exit(0) in the hook is not
   one: the process ends as one that succeeded. EarlyStop is what may send a
   worker to its ensure before the queues are closed: "interrupt", an
   Interrupt in the worker, and "after_fork", a parallelize_setup hook that
   raises an exception that is neither a StandardError nor an Interrupt,
   such as a LoadError, which before #60363 ended the process with a
   non-zero status; "after_fork_exit", such a hook that calls exit, which
   ended the process as one that succeeded; "run", any other exception that
   leaves work_from_queue between two tests or in a test: a NoMemoryError or
   a SIGTERM in a test, an error of Server#pop or Server#record, with a
   non-zero status before #60363; and "run_exit", an exit in a test. SetupStd
   says that a parallelize_setup hook may raise a StandardError, which the
   worker keeps and adds to every result it records.

   This one is "reports_first" for #61388, "reports_swallows" for #60363, "no"
   replays the code before both, and the others are designs #60363 was chosen
   from:
   StopEnds         what a worker does that stops early, and what then ends
                    the first loop of "polls". "reports_first": it rescues
                    the exception, reports it with report_worker_error before
                    its teardown, and calls stop_worker like any other;
                    nothing ends the loop. "no": it calls stop_worker, and
                    nothing ends the loop.
                    "reports_swallows": it rescues the exception,
                    reports it after its teardown, and does not call
                    stop_worker, so that the server finds it as a worker
                    that died; the process ends with a status of zero once
                    the report has returned. "reports_no_stop": the same
                    with the exception raised again, so that the process
                    ends with a non-zero status. "any": Server#stop_worker
                    sets @worker_died after its delete, in a second step.
                    "reports": the worker reports the exception, a DRb call
                    of its own, and then says so in stop_worker, which only
                    then sets @worker_died, and deletes in a second step.
                    "reports_late": the same with the delete first.
                    "inactive": the loop also ends when the server has no
                    active worker

   This one is a design that is not in rails/rails:
   SetupRescues     what Worker#start rescues around after_fork and keeps
                    for the results of the worker: "std", a StandardError,
                    as the code does, or "all", any exception but a signal

   ReportFails says that a report_worker_error may raise in the worker,
   whether or not the server runs it: the error could not cross DRb, or the
   connection was lost. It is for StopEnds "no" and the two without
   stop_worker, and for "reports_first".

   These two refine the model. They are off where a configuration is about
   something else, for its size, and in the older replays:
   SplitCalls       Server#pop and Server#record are steps of a thread of the
                    DRb server: pop takes the test from its queue, and then
                    writes @in_flight; record deletes from @in_flight, and
                    then gives the result to the reporter. The worker waits
                    for the answer, and may die or leave meanwhile: the
                    thread goes on. The parent reads @in_flight once, and
                    fails the tests it read one by one
   ParentFaults     "interrupt": an Interrupt in the parent at any point of
                    Parallelization#shutdown; "loses_status": one that comes
                    as waitpid has reaped a worker, and before the parent
                    keeps its status

   Raises may also have "exit", a teardown hook that calls exit: a SystemExit
   replaces the exception that was on its way. CrashAt may also have "zero":
   the process may die with a status of zero, as with exit!(0). *)
EXTENDS Naturals, FiniteSets
CONSTANTS Stealing, Reaps, ReportsTeardown, DrainReaps, ExitStatus,
          Registers, RecordsAfterJoin, CrashAt, Raises, EarlyStop, SetupStd,
          SetupRescues, StopEnds, ReportFails, Waits, SplitCalls, ParentFaults

RegistersAtFork == Registers # "worker"
OneMap == Registers = "fork"
ASSUME StopEnds \in {"no", "reports_no_stop", "reports_swallows"} \/ OneMap
\* the worker exits without stop_worker after the report of an early stop
NoStop == StopEnds \in {"reports_no_stop", "reports_swallows"}
\* the worker rescues the exception it stopped early with
Swallows == StopEnds \in {"reports_swallows", "reports_first"}
\* and reports it before its teardown
ReportsFirst == StopEnds = "reports_first"
ASSUME ReportFails => (StopEnds = "no" \/ NoStop \/ ReportsFirst)
Blocks == Waits = "blocks"
ASSUME (Blocks \/ SplitCalls \/ ParentFaults # {}) => OneMap /\ RecordsAfterJoin /\ ExitStatus = "all"

Workers == {"w1", "w2"}
Tests == {"t1", "t2", "t3"}
\* RoundRobinDistributor#add_test, for tests that arrive in this order
Home == [t \in Tests |-> IF t = "t2" THEN "w2" ELSE "w1"]

VARIABLES
  queue,     \* the distributor's queue of each worker
  closed,    \* the distributor is closed
  ws,        \* where each worker process is
  cur,       \* the test it runs
  bad,       \* workers that will exit with an exception after stop_worker
  sx,        \* workers that keep an exception of parallelize_setup for their results
  early,     \* workers that left for their ensure before pop returned nil, not by an Interrupt
  active,    \* Server @active_workers, before #60331
  pids,      \* the workers Server @worker_pids has a pid for
  call,      \* the start_worker, stop_worker or report_worker_error a worker sent, until the server ran it
  late,      \* the workers with a report_worker_error that raised in the worker and that the server may still run
  rm,        \* the dead workers remove_dead_workers has still to delete from @worker_pids, before #60331
  preg,      \* how far Parallelization#start is with registering each worker
  inflight,  \* Server @in_flight
  res,       \* what the reporter has for each test
  werr,      \* Server @worker_errors
  recorded,  \* the teardown errors recorded as failed results
  reaped,    \* the workers a waitpid has already returned
  seen,      \* the workers whose non-zero exit status the parent kept
  died,      \* Server @worker_died
  ps,        \* where Parallelization#shutdown is
  told,      \* the workers whose early stop is in @worker_errors when it is read
  srv,       \* the pop or record of a worker that a thread of the server runs
  todo,      \* the workers wait_for_active_workers has still to wait for
  blk,       \* the worker the parent waits for in a blocking waitpid
  snap,      \* the tests the parent read from @in_flight, and has still to fail
  twice,     \* the tests that were given to the reporter twice
  pint       \* the parent is past the rescue Interrupt of Server#shutdown
new == <<told, srv, todo, blk, snap, twice, pint>>
vars == <<queue, closed, ws, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps, new>>

NoCall == [op |-> "none", t |-> "none"]

\* Parallelization#start forks the workers one after the other
Before(w) == IF w = "w2" THEN {"w1"} ELSE {}

Init ==
  /\ queue = [w \in Workers |-> {t \in Tests : Home[t] = w}]
  /\ closed = FALSE
  /\ ws = [w \in Workers |-> "unforked"]
  /\ cur = [w \in Workers |-> "none"]
  /\ bad = {} /\ sx = {} /\ early = {} /\ inflight = {}
  /\ active = {} /\ pids = {}
  /\ call = [w \in Workers |-> "none"] /\ late = {}
  /\ rm = {}
  /\ preg = [w \in Workers |-> "no"]
  /\ res = [t \in Tests |-> "none"]
  /\ werr = {} /\ recorded = {} /\ reaped = {} /\ seen = {}
  /\ died = FALSE
  /\ ps = "sweep"
  /\ told = {} /\ srv = [w \in Workers |-> NoCall]
  /\ todo = {} /\ blk = "none" /\ snap = {} /\ twice = {} /\ pint = FALSE

Gone(w) == ws[w] \in {"exited", "failed"}
Failed(S) == {w \in S : ws[w] = "failed"}
\* the queues a worker takes from
From(w) == IF Stealing THEN Workers ELSE {w}
\* Server#active_workers?: with #60331 a worker is active while it has a pid
Active == IF OneMap THEN pids ELSE active

(* ------------------------------ a worker ------------------------------ *)

\* where a worker goes that stops early: its ensure, or the report before it
Left == IF ReportsFirst THEN "reporting_early" ELSE "cleanup"

\* Worker#start sends @queue.start_worker, which Serve runs. Then after_fork.
\* The worker keeps a StandardError it raises, and goes on to its tests. It
\* may raise an exception that is neither a StandardError nor an Interrupt,
\* such as a LoadError, or call exit: the worker goes to its ensure. With
\* #60363 it rescues either, and the process ends with a status of zero
\* unless something else fails. Before it the worker exited with the
\* exception, a non-zero status, after stop_worker, and an exit did the
\* same with a status of zero. With SetupRescues = "all" the worker keeps
\* these two as well.
Start(w) ==
  /\ ws[w] = "forked"
  /\ call' = [call EXCEPT ![w] = "start"]
  /\ LET keeps == /\ ws' = [ws EXCEPT ![w] = "idle"] /\ sx' = sx \cup {w}
                  /\ UNCHANGED <<bad, early>>
         leaves(B) == /\ ws' = [ws EXCEPT ![w] = Left] /\ bad' = bad \cup B
                      /\ early' = early \cup {w} /\ UNCHANGED sx IN
       \/ ws' = [ws EXCEPT ![w] = "idle"] /\ UNCHANGED <<bad, sx, early>>
       \/ SetupStd /\ keeps
       \/ "after_fork" \in EarlyStop /\ IF SetupRescues = "all" THEN keeps ELSE leaves(IF Swallows THEN {} ELSE {w})
       \/ "after_fork_exit" \in EarlyStop /\ IF SetupRescues = "all" THEN keeps ELSE leaves({})
  /\ UNCHANGED <<queue, closed, cur, active, pids, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps, late, new>>

\* Server#pop returns a test
Take(w) ==
  /\ ~SplitCalls /\ ws[w] = "idle"
  /\ \E v \in From(w) : \E t \in queue[v] :
       /\ queue' = [queue EXCEPT ![v] = @ \ {t}]
       /\ cur' = [cur EXCEPT ![w] = t]
       /\ inflight' = inflight \cup {t}
  /\ ws' = [ws EXCEPT ![w] = "running"]
  /\ UNCHANGED <<closed, bad, sx, early, active, pids, call, late, rm, preg, res, werr, recorded, reaped, seen, died, ps, new>>

\* Server#pop returns nil: the queues it takes from are closed and empty
TakeNil(w) ==
  /\ ~SplitCalls /\ ws[w] = "idle" /\ closed /\ \A v \in From(w) : queue[v] = {}
  /\ ws' = [ws EXCEPT ![w] = "cleanup"]
  /\ UNCHANGED <<queue, closed, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps, new>>

\* the test runs, then Server#record, with the exception of parallelize_setup
\* the worker kept as a failure of the result
Record(w) ==
  /\ ~SplitCalls /\ ws[w] = "running"
  /\ res' = [res EXCEPT ![cur[w]] = IF w \in sx THEN "failed" ELSE "ok"]
  /\ inflight' = inflight \ {cur[w]}
  /\ cur' = [cur EXCEPT ![w] = "none"]
  /\ ws' = [ws EXCEPT ![w] = "idle"]
  /\ UNCHANGED <<queue, closed, bad, sx, early, active, pids, call, late, rm, preg, werr, recorded, reaped, seen, died, ps, new>>

\* With SplitCalls the worker sends @queue.pop, or runs the test and sends
\* @queue.record, and waits. A thread of the server runs it, in the steps
\* ServePop to ServeRecordRaises.
Send(w) ==
  /\ SplitCalls /\ ws[w] \in {"idle", "running"} /\ srv[w] = NoCall
  /\ srv' = [srv EXCEPT ![w] = [op |-> IF ws[w] = "idle" THEN "pop" ELSE "record", t |-> cur[w]]]
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps, told, todo, blk, snap, twice, pint>>

\* The worker gets an Interrupt before start_worker, between two tests or in
\* a test: Server#interrupt clears and closes the queues, and the worker goes
\* to its ensure. The test it ran stays in flight.
Interrupt(w) ==
  /\ "interrupt" \in EarlyStop
  /\ ws[w] \in {"forked", "idle", "running"}
  /\ queue' = [v \in Workers |-> {}] /\ closed' = TRUE
  /\ ws' = [ws EXCEPT ![w] = "cleanup"]
  /\ UNCHANGED <<cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps, new>>

\* An exception leaves work_from_queue, and the worker goes to its ensure
\* while the queues are open: between two tests or in a test with an
\* exception, which before #60363 ended the process with a non-zero status,
\* or in a test with an exit. The test it ran stays in flight.
Leave(w) ==
  /\ \/ "run" \in EarlyStop /\ ws[w] \in {"idle", "running"} /\ bad' = (IF Swallows THEN bad ELSE bad \cup {w})
     \/ "run_exit" \in EarlyStop /\ ws[w] = "running" /\ UNCHANGED bad
  /\ early' = early \cup {w}
  /\ ws' = [ws EXCEPT ![w] = Left]
  /\ UNCHANGED <<queue, closed, cur, sx, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps, new>>

\* with #60363 and the "reports" designs, a worker that left early has that to report after its teardown
Reports(w) == StopEnds \in {"reports", "reports_late", "reports_no_stop", "reports_swallows"} /\ w \in early

\* Worker#run_cleanup returns
Teardown(w) ==
  /\ ws[w] = "cleanup"
  /\ ws' = [ws EXCEPT ![w] = IF Reports(w) THEN "reporting_early" ELSE "stopping"]
  /\ UNCHANGED <<queue, closed, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps, new>>

\* Worker#run_cleanup raises. Before #59730 the process ends there. With it
\* a StandardError is reported next, and any other exception ends the process
\* with a non-zero status after the stop_worker of the ensure. The report of
\* an early stop is in an ensure, and is made after both.
TeardownRaises(w) ==
  /\ ws[w] = "cleanup"
  /\ \E k \in Raises :
       /\ ws' = [ws EXCEPT ![w] = IF ~ReportsTeardown THEN "failed"
                                  ELSE IF k = "std" THEN "reporting"
                                  ELSE IF Reports(w) THEN "reporting_early" ELSE "stopping"]
       /\ bad' = IF ReportsTeardown /\ k = "other" THEN bad \cup {w} ELSE IF k = "exit" THEN bad \ {w} ELSE bad
  /\ UNCHANGED <<queue, closed, cur, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps, new>>

\* which report it is, kept apart only where a property looks at it (told)
ReportOf(w) == IF ws[w] = "reporting_early" /\ (Blocks \/ SplitCalls) THEN "report_early" ELSE "report"

\* The report of an early stop comes after the one for a teardown error, and
\* before the teardown with "reports_first".
AfterReport(w) == IF ws[w] = "reporting" THEN (IF Reports(w) THEN "reporting_early" ELSE "stopping")
                  ELSE IF ReportsFirst THEN "cleanup" ELSE "stopping"

\* Worker#report_cleanup_error: the worker sends @queue.report_worker_error,
\* which ServeReport runs. The report of an early stop is a call of its own,
\* after the one for a teardown error. The worker waits for its answer, so
\* it exits only once the server has written the error.
Report(w) ==
  /\ ws[w] \in {"reporting", "reporting_early"}
  /\ call' = [call EXCEPT ![w] = ReportOf(w)]
  /\ ws' = [ws EXCEPT ![w] = AfterReport(w)]
  /\ UNCHANGED <<queue, closed, cur, bad, sx, early, active, pids, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps, late, new>>

\* Worker#report_cleanup_error raises: the error could not cross DRb as it
\* was or as a RuntimeError, or the connection was lost. The exception
\* leaves the rescue or the ensure the report is in, the ensure around it
\* still runs, with the report of an early stop or stop_worker, and the
\* process ends with a non-zero status. The server may not have run the
\* call, or may have: then it writes the error at any time from here on,
\* in ServeLate, while the worker goes on.
ReportRaises(w) ==
  /\ ReportFails
  /\ ws[w] \in {"reporting", "reporting_early"}
  /\ bad' = bad \cup {w}
  /\ late' \in {late, late \cup {<<w, ReportOf(w)>>}}
  /\ ws' = [ws EXCEPT ![w] = AfterReport(w)]
  /\ UNCHANGED <<queue, closed, cur, sx, early, active, pids, call, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps, new>>

\* the worker sends @queue.stop_worker, which Serve runs. With #60363 a
\* worker that left early sends nothing here.
Stop(w) ==
  /\ ws[w] = "stopping"
  /\ call' = [call EXCEPT ![w] = IF ~Reports(w) THEN "stop"
                                 ELSE CASE StopEnds = "reports" -> "flag_first"
                                        [] NoStop -> "none"
                                        [] OTHER -> "stop"]
  /\ ws' = [ws EXCEPT ![w] = "stopped"]
  /\ UNCHANGED <<queue, closed, cur, bad, sx, early, active, pids, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps, late, new>>

\* the process ends
Exit(w) ==
  /\ ws[w] = "stopped"
  /\ ws' = [ws EXCEPT ![w] = IF w \in bad THEN "failed" ELSE "exited"]
  /\ UNCHANGED <<queue, closed, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps, new>>

\* the process dies
Crash(w) ==
  /\ ws[w] \in CrashAt \/ (ws[w] = "reporting_early" /\ "reporting" \in CrashAt)
  /\ \/ ws' = [ws EXCEPT ![w] = "failed"]
     \/ "zero" \in CrashAt /\ ws' = [ws EXCEPT ![w] = "exited"]
  /\ UNCHANGED <<queue, closed, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps, new>>

\* A worker waits for the answer of its DRb call before its next step.
\* Runs is what it does when left alone, and Step adds what may happen to it.
Runs(w) == call[w] = "none" /\
           (Start(w) \/ Take(w) \/ TakeNil(w) \/ Record(w) \/ Send(w) \/ Teardown(w)
            \/ TeardownRaises(w) \/ Report(w) \/ Stop(w) \/ Exit(w))
Step(w) == Runs(w) \/ (call[w] = "none" /\ (Interrupt(w) \/ Leave(w) \/ ReportRaises(w)))

(* ------------------------------ the server ----------------------------- *)

\* A thread of the DRb server runs Server#start_worker or #stop_worker for a
\* worker. It runs in the parent, so it writes even when the worker has died
\* since it sent the call. With #60331 each is one write to @worker_pids.
\* Before it each wrote @active_workers first and @worker_pids in a second
\* step, and another thread could run between the two. With StopEnds a
\* stop_worker that ends the first loop of Server#shutdown is one step for
\* each write: the delete in Serve, and @worker_died in ServeFlag, after it
\* with "any" and "reports_late", before it with "reports".

FlagsLate(w) == StopEnds = "any" \/ (StopEnds = "reports_late" /\ w \in early)

Serve(w) ==
  /\ call[w] \in {"start", "start2", "stop", "stop2"}
  /\ LET add == call[w] \in {"start", "start2"}
         first == call[w] \in {"start", "stop"} IN
       IF OneMap \/ ~first
       THEN /\ pids' = IF add THEN pids \cup {w} ELSE pids \ {w}
            /\ call' = [call EXCEPT ![w] = IF call[w] = "stop" /\ FlagsLate(w) THEN "flag" ELSE "none"]
            /\ UNCHANGED active
       ELSE /\ active' = IF add THEN active \cup {w} ELSE active \ {w}
            /\ call' = [call EXCEPT ![w] = IF add THEN "start2" ELSE "stop2"]
            /\ UNCHANGED pids
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps, late, new>>

\* A thread of the DRb server runs Server#report_worker_error, also when the
\* worker has died since it sent the call, and when the parent has reaped it.
ServeReport(w) ==
  /\ call[w] \in {"report", "report_early"}
  /\ werr' = werr \cup {w}
  /\ told' = IF call[w] = "report_early" /\ ps # "done" THEN told \cup {w} ELSE told
  /\ call' = [call EXCEPT ![w] = "none"]
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, active, pids, late, rm, preg, inflight, res, recorded, reaped, seen, died, ps, srv, todo, blk, snap, twice, pint>>

\* the same for a call that raised in the worker, which did not wait for it
ServeLate(w) ==
  /\ \E k \in {"report", "report_early"} :
       /\ <<w, k>> \in late
       /\ late' = late \ {<<w, k>>}
       /\ told' = IF k = "report_early" /\ ps # "done" THEN told \cup {w} ELSE told
  /\ werr' = werr \cup {w}
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, active, pids, call, rm, preg, inflight, res, recorded, reaped, seen, died, ps, srv, todo, blk, snap, twice, pint>>

ServeFlag(w) ==
  /\ call[w] \in {"flag", "flag_first"}
  /\ died' = TRUE
  /\ call' = [call EXCEPT ![w] = IF call[w] = "flag" THEN "none" ELSE "stop"]
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, active, pids, rm, preg, inflight, res, werr, recorded, reaped, seen, ps, late, new>>

\* With SplitCalls: a thread of the server runs Server#pop for a worker, which
\* may have died or left since it sent the call. RoundRobinDistributor#take
\* takes the test from the queue, or waits until there is one or all it
\* takes from are closed and empty.
ServePop(w) ==
  /\ srv[w].op = "pop"
  /\ \E v \in From(w) : \E t \in queue[v] :
       /\ queue' = [queue EXCEPT ![v] = @ \ {t}]
       /\ srv' = [srv EXCEPT ![w] = [op |-> "popped", t |-> t]]
  /\ UNCHANGED <<closed, ws, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps, told, todo, blk, snap, twice, pint>>

ServePopNil(w) ==
  /\ srv[w].op = "pop" /\ closed /\ \A v \in From(w) : queue[v] = {}
  /\ srv' = [srv EXCEPT ![w] = NoCall]
  /\ ws' = [ws EXCEPT ![w] = IF @ = "idle" THEN "cleanup" ELSE @]
  /\ UNCHANGED <<queue, closed, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps, told, todo, blk, snap, twice, pint>>

\* then it writes @in_flight, and the worker gets the test
ServePopped(w) ==
  /\ srv[w].op = "popped"
  /\ inflight' = inflight \cup {srv[w].t}
  /\ srv' = [srv EXCEPT ![w] = NoCall]
  /\ IF ws[w] = "idle" THEN ws' = [ws EXCEPT ![w] = "running"] /\ cur' = [cur EXCEPT ![w] = srv[w].t]
     ELSE UNCHANGED <<ws, cur>>
  /\ UNCHANGED <<queue, closed, bad, sx, early, active, pids, call, late, rm, preg, res, werr, recorded, reaped, seen, died, ps, told, todo, blk, snap, twice, pint>>

\* Server#record deletes the test from @in_flight
ServeRecord(w) ==
  /\ srv[w].op = "record"
  /\ inflight' = inflight \ {srv[w].t}
  /\ srv' = [srv EXCEPT ![w] = [op |-> "recording", t |-> srv[w].t]]
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, active, pids, call, late, rm, preg, res, werr, recorded, reaped, seen, died, ps, told, todo, blk, snap, twice, pint>>

\* then it gives the result to the reporter, and the worker goes on. A
\* failure the reporter has stays.
ServeRecorded(w) ==
  /\ srv[w].op = "recording"
  /\ LET t == srv[w].t IN
       /\ res' = [res EXCEPT ![t] = IF w \in sx \/ @ = "failed" THEN "failed" ELSE "ok"]
       /\ twice' = IF res[t] = "none" THEN twice ELSE twice \cup {t}
  /\ srv' = [srv EXCEPT ![w] = NoCall]
  /\ IF ws[w] = "running" THEN ws' = [ws EXCEPT ![w] = "idle"] /\ cur' = [cur EXCEPT ![w] = "none"]
     ELSE UNCHANGED <<ws, cur>>
  /\ UNCHANGED <<queue, closed, bad, sx, early, active, pids, call, late, rm, preg, inflight, werr, recorded, reaped, seen, died, ps, told, todo, blk, snap, pint>>

\* or the reporter raises, which the worker gets as the answer
ServeRecordRaises(w) ==
  /\ "run" \in EarlyStop /\ srv[w].op = "recording"
  /\ srv' = [srv EXCEPT ![w] = NoCall]
  /\ IF ws[w] = "running"
     THEN /\ ws' = [ws EXCEPT ![w] = Left] /\ early' = early \cup {w}
          /\ bad' = IF Swallows THEN bad ELSE bad \cup {w}
     ELSE UNCHANGED <<ws, early, bad>>
  /\ UNCHANGED <<queue, closed, cur, sx, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps, told, todo, blk, snap, twice, pint>>

ServeCall(w) == ServePop(w) \/ ServePopNil(w) \/ ServePopped(w) \/ ServeRecord(w) \/ ServeRecorded(w)

(* ------------------------------ the parent ----------------------------- *)

\* Parallelization#start: Worker#start forks the next worker, once the
\* worker before it is forked and, with #60331, registered
Fork(w) ==
  /\ ws[w] = "unforked"
  /\ \A v \in Before(w) : ws[v] # "unforked" /\ (RegistersAtFork => preg[v] = "done")
  /\ ws' = [ws EXCEPT ![w] = "forked"]
  /\ UNCHANGED <<queue, closed, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps, new>>

\* Parallelization#start with #60331: @queue_server.start_worker with the pid
\* fork returned, in the main thread of the parent. The worker runs
\* meanwhile: it may have called start_worker or stop_worker, or died. With
\* two maps this writes @active_workers, and Register2 writes @worker_pids.
Register(w) ==
  /\ RegistersAtFork /\ ws[w] # "unforked" /\ preg[w] = "no"
  /\ IF OneMap THEN pids' = pids \cup {w} /\ UNCHANGED active
     ELSE active' = active \cup {w} /\ UNCHANGED pids
  /\ preg' = [preg EXCEPT ![w] = IF OneMap THEN "done" ELSE "half"]
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, call, late, rm, inflight, res, werr, recorded, reaped, seen, died, ps, new>>

Register2(w) ==
  /\ preg[w] = "half"
  /\ pids' = pids \cup {w}
  /\ preg' = [preg EXCEPT ![w] = "done"]
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, active, call, late, rm, inflight, res, werr, recorded, reaped, seen, died, ps, new>>

\* Parallelization#start has returned
Started == \A w \in Workers : ws[w] # "unforked" /\ (RegistersAtFork => preg[w] = "done")

\* Server#reap_worker, with #60323: the exit status of the workers in S. One
\* whose waitpid has returned before raises ECHILD, and has no status.
Look(S) == IF ExitStatus = "all" THEN seen \cup Failed(S \ reaped) ELSE seen

\* Server#remove_dead_workers for the workers in S that have a pid in
\* @worker_pids. With #60331 it deletes them from @worker_pids. Before it,
\* it deleted them from @active_workers here and from @worker_pids in
\* Remove2, and a thread of the server could run between the two.
Remove(S) ==
  IF OneMap THEN pids' = pids \ S /\ UNCHANGED <<active, rm>>
  ELSE active' = active \ (S \cap pids) /\ rm' = rm \cup (S \cap pids) /\ UNCHANGED pids

Remove2(w) ==
  /\ ~Blocks /\ w \in rm
  /\ pids' = pids \ {w}
  /\ rm' = rm \ {w}
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, active, call, late, preg, inflight, res, werr, recorded, reaped, seen, died, ps, new>>

\* Before #61388 Parallelization#shutdown began with waitpid(pid, WNOHANG) for
\* every worker, with #60323 through Server#reap_worker, then
\* Server#remove_dead_workers, which with #60320 sets @worker_died for a
\* worker that has a pid in @worker_pids
Sweep ==
  /\ ~Blocks /\ ps = "sweep" /\ Started
  /\ LET dead == {w \in Workers : Gone(w)} IN
       /\ Remove(dead)
       /\ reaped' = reaped \cup dead
       /\ seen' = Look(dead)
       /\ died' = (died \/ (DrainReaps /\ dead \cap pids # {}))
  /\ ps' = "drain"
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, call, late, preg, inflight, res, werr, recorded, new>>

Pending == \E w \in Workers : queue[w] # {}

\* Server#shutdown before #61388: `while @distributor.pending? && !@worker_died` ends,
\* then @distributor.close. Each condition of the loop only ever changes
\* towards ending it, so reading them in one step loses nothing.
Drain ==
  /\ ps = "drain" /\ rm = {} /\ (~Pending \/ died \/ (StopEnds = "inactive" /\ Active = {}))
  /\ closed' = TRUE /\ ps' = "wait"
  /\ UNCHANGED <<queue, ws, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, new>>

\* Server#reap_dead_workers, before #61388: in wait_for_active_workers, and with #60320
\* in the first loop of Server#shutdown too. It looks at the pids in
\* @worker_pids, so it never finds a worker that is active without one.
Reap(w) ==
  /\ ~Blocks
  /\ \/ ps = "wait" /\ Reaps
     \/ ps = "drain" /\ DrainReaps /\ Pending /\ ~died
  /\ rm = {} /\ w \in pids /\ Gone(w)
  /\ Remove({w})
  /\ reaped' = reaped \cup {w}
  /\ seen' = Look({w})
  /\ died' = (died \/ DrainReaps)
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, call, late, preg, inflight, res, werr, recorded, ps, new>>

\* Since #61388 Server#shutdown closes the distributor first
Close ==
  /\ Blocks /\ ps = "sweep" /\ Started
  /\ closed' = TRUE /\ ps' = "pids"
  /\ UNCHANGED <<queue, ws, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, new>>

\* wait_for_active_workers: pids = @worker_pids.values
Pids ==
  /\ ps = "pids"
  /\ todo' = pids /\ rm' = pids /\ ps' = "wait"
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, active, pids, call, late, preg, inflight, res, werr, recorded, reaped, seen, died, told, srv, blk, snap, twice, pint>>

\* pids.each { |pid| reap_worker(pid) }: the parent goes into a waitpid for
\* one worker, whatever the others do, and it returns once that one is gone
Block(w) ==
  /\ Blocks /\ ps = "wait" /\ blk = "none" /\ w \in todo
  /\ blk' = w
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps, told, srv, todo, snap, twice, pint>>

Unblock(w) ==
  /\ blk = w /\ Gone(w)
  /\ blk' = "none" /\ todo' = todo \ {w}
  /\ reaped' = reaped \cup {w} /\ seen' = Look({w})
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, died, ps, told, srv, snap, twice, pint>>

\* remove_dead_workers(pids), a delete for each
RemoveReaped(w) ==
  /\ Blocks /\ ps = "wait" /\ todo = {} /\ w \in rm
  /\ pids' = pids \ {w} /\ rm' = rm \ {w}
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, active, call, late, preg, inflight, res, werr, recorded, reaped, seen, died, ps, new>>

\* wait_for_active_workers returns
Waited == ps = "wait" /\ rm = {} /\ IF Blocks THEN todo = {} ELSE Active = {}

\* Server#shutdown: no active worker is left, and the tests still in flight
\* are failed with "result not reported"
FailInFlight ==
  /\ ~SplitCalls /\ ~pint /\ Waited
  /\ res' = [t \in Tests |-> IF t \in inflight THEN "failed" ELSE res[t]]
  /\ recorded' = IF RecordsAfterJoin THEN recorded ELSE werr
  /\ ps' = "join"
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, werr, reaped, seen, died, new>>

\* The same with SplitCalls: @in_flight.values, and then each test of it
ReadInFlight ==
  /\ SplitCalls /\ ~pint /\ Waited
  /\ snap' = inflight /\ ps' = "fail"
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, told, srv, todo, blk, twice, pint>>

FailOne ==
  /\ ps = "fail"
  /\ IF snap = {} THEN ps' = "join" /\ UNCHANGED <<res, twice, snap>>
     ELSE \E t \in snap : /\ res' = [res EXCEPT ![t] = "failed"] /\ snap' = snap \ {t}
                          /\ twice' = IF res[t] = "none" THEN twice ELSE twice \cup {t}
                          /\ UNCHANGED ps
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, werr, recorded, reaped, seen, died, told, srv, todo, blk, pint>>

\* An Interrupt in the parent. In Server#shutdown it is rescued once, and may
\* come as waitpid has reaped a worker whose status the parent then does not
\* keep. Anywhere else, or a second time, it leaves Parallelization#shutdown.
InServer == ps \in {"drain", "pids", "wait", "fail"} \/ (Blocks /\ ps = "sweep")
ParentInterrupt ==
  /\ "interrupt" \in ParentFaults /\ Started /\ ps \notin {"done", "aborted"}
  /\ ps' = IF InServer /\ ~pint THEN "rescue" ELSE "aborted"
  /\ pint' = TRUE /\ todo' = {} /\ rm' = {} /\ blk' = "none" /\ snap' = {}
  /\ \/ UNCHANGED reaped
     \/ /\ "loses_status" \in ParentFaults
        /\ \E w \in Workers \ reaped :
             /\ Gone(w) /\ IF Blocks THEN blk = w ELSE ps \in {"drain", "wait"} /\ w \in pids
             /\ reaped' = reaped \cup {w}
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, active, pids, call, late, preg, inflight, res, werr, recorded, seen, died, told, srv, twice>>

\* rescue Interrupt: @distributor.close and wait_for_active_workers again,
\* and the tests in flight are not failed
Rescue ==
  /\ ps = "rescue"
  /\ closed' = TRUE /\ ps' = IF Blocks THEN "pids" ELSE "wait"
  /\ UNCHANGED <<queue, ws, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, new>>

Rescued ==
  /\ pint /\ Waited
  /\ ps' = "join"
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, new>>

\* Parallelization#shutdown: waitpid(pid) for every worker, which raises
\* ECHILD for one that was reaped before, then with #60323 a failed result
\* for each non-zero exit status the parent kept, and Server#record_worker_errors
Join ==
  /\ ps = "join" /\ \A w \in Workers : Gone(w)
  /\ seen' = IF ExitStatus = "none" THEN seen ELSE seen \cup Failed(Workers \ reaped)
  /\ recorded' = IF RecordsAfterJoin THEN werr ELSE recorded
  /\ ps' = "done"
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, reaped, died, new>>

Parent == Sweep \/ Drain \/ FailInFlight \/ Join
          \/ Close \/ Pids \/ ReadInFlight \/ FailOne \/ Rescue \/ Rescued
          \/ \E w \in Workers : Fork(w) \/ Register(w) \/ Register2(w) \/ Reap(w) \/ Remove2(w)
                               \/ Block(w) \/ Unblock(w) \/ RemoveReaped(w)

Next == Parent \/ ParentInterrupt
        \/ \E w \in Workers : ServeCall(w) \/ ServeRecordRaises(w) \/ Step(w) \/ Serve(w) \/ ServeFlag(w) \/ ServeReport(w) \/ ServeLate(w) \/ Crash(w)

\* Every process that can take a step takes it. A process is not bound to
\* die, to be interrupted or to leave its tests: a worker that waits for a
\* test may wait forever.
Spec == Init /\ [][Next]_vars /\ WF_vars(Parent)
        /\ \A w \in Workers : WF_vars(Runs(w)) /\ WF_vars(Serve(w) \/ ServeFlag(w) \/ ServeReport(w)) /\ WF_vars(ServeCall(w))

(* ----------------------------- properties ------------------------------ *)

\* the run is reported as failed
RunFails == (\E t \in Tests : res[t] = "failed") \/ recorded # {} \/ seen # {}

\* The parent registered a worker after the server ran its stop_worker: the
\* worker is active again, and nothing but a reap removes it. The model
\* reaches this state; NeverActiveAfterStop is here to show that it does.
NeverActiveAfterStop == \A w \in Workers : ~(w \in pids /\ call[w] = "none" /\ ws[w] \in {"stopped", "exited"})

\* A worker that did not exit cleanly, or whose teardown raised, fails the run.
Accounted == ps = "done" => ((\E w \in Workers : ws[w] = "failed" \/ w \in werr) => RunFails)

\* A worker that left its tests early fails the run, whatever its exit status.
EarlyFails == ps = "done" => (early # {} => RunFails)

\* A worker that left its tests early and exited with a status of zero has
\* its report recorded: nothing else says that it left.
EarlyReported == ps = "done" => \A w \in early : ws[w] = "exited" => w \in recorded

\* The same, when a report of its teardown does not count for it.
EarlyTold == ps = "done" => \A w \in early : ws[w] = "exited" => w \in told

\* Each worker that left its tests early fails the run itself, by its report
\* or by its exit status, whatever else fails it.
EarlyAccounted == ps = "done" => \A w \in early : w \in told \/ w \in seen

\* and not by both, in a run in which a teardown may fail with a
\* StandardError, but no process dies and no report raises
ToldOnce == ps = "done" => early \cap told \cap seen = {}

\* A worker that left its tests early fails the run once, by its report or
\* by its exit status. It is for runs in which nothing else goes wrong.
ReportedOnce == ps = "done" => early \cap recorded \cap seen = {}

\* A run in which a test has no result fails. An Interrupt in a worker
\* clears the queues, so it is not for a run with one.
NoSilentSkip == ps = "done" => ((\E t \in Tests : res[t] = "none") => RunFails)

\* A worker whose parallelize_setup raised fails the run. It does not hold:
\* the worker adds the exception to its results, and it may record none.
SetupReported == ps = "done" => (sx # {} => RunFails)

\* A worker calls stop_worker before the queues are closed only when it left
\* early: any stop_worker the first loop of Server#shutdown sees is one.
StopsEarlyOrClosed == \A w \in Workers : ws[w] \in {"cleanup", "reporting", "reporting_early", "stopping", "stopped"} => (closed \/ w \in early)

\* Every test has a result at the end.
AllReported == ps = "done" => \A t \in Tests : res[t] # "none"

\* A test without a result is one that is still in its queue. It is for runs
\* without an Interrupt in a worker.
OnlyQueuedUnreported == ps = "done" => \A t \in Tests : res[t] = "none" => \E w \in Workers : t \in queue[w]

\* No test is given to the reporter twice.
ResultOnce == twice = {}

\* Once the server has failed the tests in flight, no worker has a test.
NoLateResult == ps \in {"join", "done"} => \A w \in Workers : ws[w] # "running"

\* The three waits of the shutdown end.
DrainEnds == <>closed
WaitEnds == closed ~> (ps \in {"join", "done", "aborted"})
ShutdownEnds == <>(ps \in {"done", "aborted"})
=============================================================================
