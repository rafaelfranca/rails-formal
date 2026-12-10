--------------------------- MODULE Parallelization ---------------------------
(* The shutdown of ActiveSupport::Testing::Parallelization, the process
   executor of parallel tests, as of rails/rails e98e4d81f5f6, with #59730,
   #60320, #60323, #60331 and #60363. The parent process runs a DRb server, forked
   workers take tests from it and record results on it, and
   Parallelization#shutdown waits for them. README.md maps actions to methods.

   One step of a worker is one DRb call with the Ruby before it; one step of
   the parent is one pass of a loop of the shutdown, or one write of a
   registration. A worker process can die between any two of its steps.

   These are TRUE for the code as it is, and FALSE replays the code before
   the fix:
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

   This one is "reports_swallows" for #60363, "no" replays the code before
   it, and the others are designs it was chosen from:
   StopEnds         what ends the first loop of Server#shutdown for a worker
                    that stops early, which before #60363 called stop_worker
                    and left the loop waiting forever. "no": nothing.
                    "reports_swallows": such a worker rescues the exception,
                    reports it with report_worker_error and does not call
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
   stop_worker. *)
EXTENDS Naturals, FiniteSets
CONSTANTS Stealing, Reaps, ReportsTeardown, DrainReaps, ExitStatus,
          Registers, RecordsAfterJoin, CrashAt, Raises, EarlyStop, SetupStd,
          SetupRescues, StopEnds, ReportFails

RegistersAtFork == Registers # "worker"
OneMap == Registers = "fork"
ASSUME StopEnds \in {"no", "reports_no_stop", "reports_swallows"} \/ OneMap
\* the worker exits without stop_worker after the report of an early stop
NoStop == StopEnds \in {"reports_no_stop", "reports_swallows"}
\* the worker rescues the exception it stopped early with
Swallows == StopEnds = "reports_swallows"
ASSUME ReportFails => (StopEnds = "no" \/ NoStop)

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
  ps         \* where Parallelization#shutdown is
vars == <<queue, closed, ws, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps>>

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

Gone(w) == ws[w] \in {"exited", "failed"}
Failed(S) == {w \in S : ws[w] = "failed"}
\* the queues a worker takes from
From(w) == IF Stealing THEN Workers ELSE {w}
\* Server#active_workers?: with #60331 a worker is active while it has a pid
Active == IF OneMap THEN pids ELSE active

(* ------------------------------ a worker ------------------------------ *)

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
         leaves(B) == /\ ws' = [ws EXCEPT ![w] = "cleanup"] /\ bad' = bad \cup B
                      /\ early' = early \cup {w} /\ UNCHANGED sx IN
       \/ ws' = [ws EXCEPT ![w] = "idle"] /\ UNCHANGED <<bad, sx, early>>
       \/ SetupStd /\ keeps
       \/ "after_fork" \in EarlyStop /\ IF SetupRescues = "all" THEN keeps ELSE leaves(IF Swallows THEN {} ELSE {w})
       \/ "after_fork_exit" \in EarlyStop /\ IF SetupRescues = "all" THEN keeps ELSE leaves({})
  /\ UNCHANGED <<queue, closed, cur, active, pids, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps, late>>

\* Server#pop returns a test
Take(w) ==
  /\ ws[w] = "idle"
  /\ \E v \in From(w) : \E t \in queue[v] :
       /\ queue' = [queue EXCEPT ![v] = @ \ {t}]
       /\ cur' = [cur EXCEPT ![w] = t]
       /\ inflight' = inflight \cup {t}
  /\ ws' = [ws EXCEPT ![w] = "running"]
  /\ UNCHANGED <<closed, bad, sx, early, active, pids, call, late, rm, preg, res, werr, recorded, reaped, seen, died, ps>>

\* Server#pop returns nil: the queues it takes from are closed and empty
TakeNil(w) ==
  /\ ws[w] = "idle" /\ closed /\ \A v \in From(w) : queue[v] = {}
  /\ ws' = [ws EXCEPT ![w] = "cleanup"]
  /\ UNCHANGED <<queue, closed, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps>>

\* the test runs, then Server#record, with the exception of parallelize_setup
\* the worker kept as a failure of the result
Record(w) ==
  /\ ws[w] = "running"
  /\ res' = [res EXCEPT ![cur[w]] = IF w \in sx THEN "failed" ELSE "ok"]
  /\ inflight' = inflight \ {cur[w]}
  /\ cur' = [cur EXCEPT ![w] = "none"]
  /\ ws' = [ws EXCEPT ![w] = "idle"]
  /\ UNCHANGED <<queue, closed, bad, sx, early, active, pids, call, late, rm, preg, werr, recorded, reaped, seen, died, ps>>

\* The worker gets an Interrupt before start_worker, between two tests or in
\* a test: Server#interrupt clears and closes the queues, and the worker goes
\* to its ensure. The test it ran stays in flight.
Interrupt(w) ==
  /\ "interrupt" \in EarlyStop
  /\ ws[w] \in {"forked", "idle", "running"}
  /\ queue' = [v \in Workers |-> {}] /\ closed' = TRUE
  /\ ws' = [ws EXCEPT ![w] = "cleanup"]
  /\ UNCHANGED <<cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps>>

\* An exception leaves work_from_queue, and the worker goes to its ensure
\* while the queues are open: between two tests or in a test with an
\* exception, which before #60363 ended the process with a non-zero status,
\* or in a test with an exit. The test it ran stays in flight.
Leave(w) ==
  /\ \/ "run" \in EarlyStop /\ ws[w] \in {"idle", "running"} /\ bad' = (IF Swallows THEN bad ELSE bad \cup {w})
     \/ "run_exit" \in EarlyStop /\ ws[w] = "running" /\ UNCHANGED bad
  /\ early' = early \cup {w}
  /\ ws' = [ws EXCEPT ![w] = "cleanup"]
  /\ UNCHANGED <<queue, closed, cur, sx, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps>>

\* with #60363 and the "reports" designs, a worker that left early has that to report
Reports(w) == StopEnds \in {"reports", "reports_late", "reports_no_stop", "reports_swallows"} /\ w \in early

\* Worker#run_cleanup returns
Teardown(w) ==
  /\ ws[w] = "cleanup"
  /\ ws' = [ws EXCEPT ![w] = IF Reports(w) THEN "reporting_early" ELSE "stopping"]
  /\ UNCHANGED <<queue, closed, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps>>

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
       /\ bad' = IF ReportsTeardown /\ k = "other" THEN bad \cup {w} ELSE bad
  /\ UNCHANGED <<queue, closed, cur, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps>>

\* Worker#report_cleanup_error: the worker sends @queue.report_worker_error,
\* which ServeReport runs. The report of an early stop is a call of its own,
\* after the one for a teardown error. The worker waits for its answer, so
\* it exits only once the server has written the error.
Report(w) ==
  /\ ws[w] \in {"reporting", "reporting_early"}
  /\ call' = [call EXCEPT ![w] = "report"]
  /\ ws' = [ws EXCEPT ![w] = IF ws[w] = "reporting" /\ Reports(w) THEN "reporting_early" ELSE "stopping"]
  /\ UNCHANGED <<queue, closed, cur, bad, sx, early, active, pids, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps, late>>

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
  /\ late' \in {late, late \cup {w}}
  /\ ws' = [ws EXCEPT ![w] = IF ws[w] = "reporting" /\ Reports(w) THEN "reporting_early" ELSE "stopping"]
  /\ UNCHANGED <<queue, closed, cur, sx, early, active, pids, call, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps>>

\* the worker sends @queue.stop_worker, which Serve runs. With #60363 a
\* worker that left early sends nothing here.
Stop(w) ==
  /\ ws[w] = "stopping"
  /\ call' = [call EXCEPT ![w] = IF ~Reports(w) THEN "stop"
                                 ELSE CASE StopEnds = "reports" -> "flag_first"
                                        [] NoStop -> "none"
                                        [] OTHER -> "stop"]
  /\ ws' = [ws EXCEPT ![w] = "stopped"]
  /\ UNCHANGED <<queue, closed, cur, bad, sx, early, active, pids, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps, late>>

\* the process ends
Exit(w) ==
  /\ ws[w] = "stopped"
  /\ ws' = [ws EXCEPT ![w] = IF w \in bad THEN "failed" ELSE "exited"]
  /\ UNCHANGED <<queue, closed, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps>>

\* the process dies
Crash(w) ==
  /\ ws[w] \in CrashAt \/ (ws[w] = "reporting_early" /\ "reporting" \in CrashAt)
  /\ ws' = [ws EXCEPT ![w] = "failed"]
  /\ UNCHANGED <<queue, closed, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps>>

\* A worker waits for the answer of its DRb call before its next step.
\* Runs is what it does when left alone, and Step adds what may happen to it.
Runs(w) == call[w] = "none" /\
           (Start(w) \/ Take(w) \/ TakeNil(w) \/ Record(w) \/ Teardown(w)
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
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps, late>>

\* A thread of the DRb server runs Server#report_worker_error, also when the
\* worker has died since it sent the call, and when the parent has reaped it.
ServeReport(w) ==
  /\ call[w] = "report"
  /\ werr' = werr \cup {w}
  /\ call' = [call EXCEPT ![w] = "none"]
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, active, pids, rm, preg, inflight, res, recorded, reaped, seen, died, ps, late>>

\* the same for a call that raised in the worker, which did not wait for it
ServeLate(w) ==
  /\ w \in late
  /\ werr' = werr \cup {w}
  /\ late' = late \ {w}
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, active, pids, call, rm, preg, inflight, res, recorded, reaped, seen, died, ps>>

ServeFlag(w) ==
  /\ call[w] \in {"flag", "flag_first"}
  /\ died' = TRUE
  /\ call' = [call EXCEPT ![w] = IF call[w] = "flag" THEN "none" ELSE "stop"]
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, active, pids, rm, preg, inflight, res, werr, recorded, reaped, seen, ps, late>>

(* ------------------------------ the parent ----------------------------- *)

\* Parallelization#start: Worker#start forks the next worker, once the
\* worker before it is forked and, with #60331, registered
Fork(w) ==
  /\ ws[w] = "unforked"
  /\ \A v \in Before(w) : ws[v] # "unforked" /\ (RegistersAtFork => preg[v] = "done")
  /\ ws' = [ws EXCEPT ![w] = "forked"]
  /\ UNCHANGED <<queue, closed, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps>>

\* Parallelization#start with #60331: @queue_server.start_worker with the pid
\* fork returned, in the main thread of the parent. The worker runs
\* meanwhile: it may have called start_worker or stop_worker, or died. With
\* two maps this writes @active_workers, and Register2 writes @worker_pids.
Register(w) ==
  /\ RegistersAtFork /\ ws[w] # "unforked" /\ preg[w] = "no"
  /\ IF OneMap THEN pids' = pids \cup {w} /\ UNCHANGED active
     ELSE active' = active \cup {w} /\ UNCHANGED pids
  /\ preg' = [preg EXCEPT ![w] = IF OneMap THEN "done" ELSE "half"]
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, call, late, rm, inflight, res, werr, recorded, reaped, seen, died, ps>>

Register2(w) ==
  /\ preg[w] = "half"
  /\ pids' = pids \cup {w}
  /\ preg' = [preg EXCEPT ![w] = "done"]
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, active, call, late, rm, inflight, res, werr, recorded, reaped, seen, died, ps>>

\* Parallelization#start has returned
Started == \A w \in Workers : ws[w] # "unforked" /\ (RegistersAtFork => preg[w] = "done")

\* Server#reap_worker, with #60323: the exit status of the workers in S
Look(S) == IF ExitStatus = "all" THEN seen \cup Failed(S) ELSE seen

\* Server#remove_dead_workers for the workers in S that have a pid in
\* @worker_pids. With #60331 it deletes them from @worker_pids. Before it,
\* it deleted them from @active_workers here and from @worker_pids in
\* Remove2, and a thread of the server could run between the two.
Remove(S) ==
  IF OneMap THEN pids' = pids \ S /\ UNCHANGED <<active, rm>>
  ELSE active' = active \ (S \cap pids) /\ rm' = rm \cup (S \cap pids) /\ UNCHANGED pids

Remove2(w) ==
  /\ w \in rm
  /\ pids' = pids \ {w}
  /\ rm' = rm \ {w}
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, active, call, late, preg, inflight, res, werr, recorded, reaped, seen, died, ps>>

\* Parallelization#shutdown: waitpid(pid, WNOHANG) for every worker, with
\* #60323 through Server#reap_worker, then
\* Server#remove_dead_workers, which with #60320 sets @worker_died for a
\* worker that has a pid in @worker_pids
Sweep ==
  /\ ps = "sweep" /\ Started
  /\ LET dead == {w \in Workers : Gone(w)} IN
       /\ Remove(dead)
       /\ reaped' = reaped \cup dead
       /\ seen' = Look(dead)
       /\ died' = (died \/ (DrainReaps /\ dead \cap pids # {}))
  /\ ps' = "drain"
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, call, late, preg, inflight, res, werr, recorded>>

Pending == \E w \in Workers : queue[w] # {}

\* Server#shutdown: `while @distributor.pending? && !@worker_died` ends,
\* then @distributor.close. Each condition of the loop only ever changes
\* towards ending it, so reading them in one step loses nothing.
Drain ==
  /\ ps = "drain" /\ rm = {} /\ (~Pending \/ died \/ (StopEnds = "inactive" /\ Active = {}))
  /\ closed' = TRUE /\ ps' = "wait"
  /\ UNCHANGED <<queue, ws, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, recorded, reaped, seen, died>>

\* Server#reap_dead_workers: in wait_for_active_workers, and with #60320
\* in the first loop of Server#shutdown too. It looks at the pids in
\* @worker_pids, so it never finds a worker that is active without one.
Reap(w) ==
  /\ \/ ps = "wait" /\ Reaps
     \/ ps = "drain" /\ DrainReaps /\ Pending /\ ~died
  /\ rm = {} /\ w \in pids /\ Gone(w)
  /\ Remove({w})
  /\ reaped' = reaped \cup {w}
  /\ seen' = Look({w})
  /\ died' = (died \/ DrainReaps)
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, call, late, preg, inflight, res, werr, recorded, ps>>

\* Server#shutdown: no active worker is left, and the tests still in flight
\* are failed with "result not reported"
FailInFlight ==
  /\ ps = "wait" /\ rm = {} /\ Active = {}
  /\ res' = [t \in Tests |-> IF t \in inflight THEN "failed" ELSE res[t]]
  /\ recorded' = IF RecordsAfterJoin THEN recorded ELSE werr
  /\ ps' = "join"
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, werr, reaped, seen, died>>

\* Parallelization#shutdown: waitpid(pid) for every worker, which raises
\* ECHILD for one that was reaped before, then with #60323 a failed result
\* for each non-zero exit status the parent kept, and Server#record_worker_errors
Join ==
  /\ ps = "join" /\ \A w \in Workers : Gone(w)
  /\ seen' = IF ExitStatus = "none" THEN seen ELSE seen \cup Failed(Workers \ reaped)
  /\ recorded' = IF RecordsAfterJoin THEN werr ELSE recorded
  /\ ps' = "done"
  /\ UNCHANGED <<queue, closed, ws, cur, bad, sx, early, active, pids, call, late, rm, preg, inflight, res, werr, reaped, died>>

Parent == Sweep \/ Drain \/ FailInFlight \/ Join
          \/ \E w \in Workers : Fork(w) \/ Register(w) \/ Register2(w) \/ Reap(w) \/ Remove2(w)

Next == Parent \/ \E w \in Workers : Step(w) \/ Serve(w) \/ ServeFlag(w) \/ ServeReport(w) \/ ServeLate(w) \/ Crash(w)

\* Every process that can take a step takes it. A process is not bound to
\* die, to be interrupted or to leave its tests: a worker that waits for a
\* test may wait forever.
Spec == Init /\ [][Next]_vars /\ WF_vars(Parent)
        /\ \A w \in Workers : WF_vars(Runs(w)) /\ WF_vars(Serve(w) \/ ServeFlag(w) \/ ServeReport(w))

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

\* Once the server has failed the tests in flight, no worker has a test.
NoLateResult == ps \in {"join", "done"} => \A w \in Workers : ws[w] # "running"

\* The three waits of the shutdown end.
DrainEnds == <>closed
WaitEnds == closed ~> (ps \in {"join", "done"})
ShutdownEnds == <>(ps = "done")
=============================================================================
