--------------------------- MODULE Parallelization ---------------------------
(* The shutdown of ActiveSupport::Testing::Parallelization, the process
   executor of parallel tests, as of rails/rails da433622f540, with #59730,
   #60320 and #60323. The parent process runs a DRb server, forked workers take
   tests from it and record results on it, and Parallelization#shutdown
   waits for them. README.md maps actions to methods.

   One step of a worker is one DRb call with the Ruby before it; one step of
   the parent is one pass of a loop of the shutdown. A worker process can die
   between any two of its steps.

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

   This one is TRUE for #59730, and FALSE is a variant it rules out:
   RecordsAfterJoin the teardown errors are recorded after every worker has
                    exited, not when the server has no active worker left

   This one is a change the model checks as a design. It is not in
   rails/rails:
   RegistersAtFork  the server knows a worker from its fork, not only once
                    the worker has called start_worker

   The others choose the environment. Stealing is work_stealing. CrashAt is
   the set of worker states in which the process may die (a kill, a segfault,
   exit!). Raises is what parallelize_teardown may raise: "std", a
   StandardError, and "other", any other exception that ends the process with
   a non-zero status, such as a failed assert. An exit(0) in the hook is not
   one: the process ends as one that succeeded. *)
EXTENDS Naturals, FiniteSets
CONSTANTS Stealing, Reaps, ReportsTeardown, DrainReaps, ExitStatus,
          RegistersAtFork, RecordsAfterJoin, CrashAt, Raises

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
  active,    \* Server @active_workers and @worker_pids
  inflight,  \* Server @in_flight
  res,       \* what the reporter has for each test
  werr,      \* Server @worker_errors
  recorded,  \* the teardown errors recorded as failed results
  reaped,    \* the workers a waitpid has already returned
  seen,      \* the workers whose non-zero exit status the parent kept
  died,      \* Server @worker_died
  ps         \* where Parallelization#shutdown is
vars == <<queue, closed, ws, cur, bad, active, inflight, res, werr, recorded, reaped, seen, died, ps>>

Init ==
  /\ queue = [w \in Workers |-> {t \in Tests : Home[t] = w}]
  /\ closed = FALSE
  /\ ws = [w \in Workers |-> "forked"]
  /\ cur = [w \in Workers |-> "none"]
  /\ bad = {} /\ inflight = {}
  /\ active = IF RegistersAtFork THEN Workers ELSE {}
  /\ res = [t \in Tests |-> "none"]
  /\ werr = {} /\ recorded = {} /\ reaped = {} /\ seen = {}
  /\ died = FALSE
  /\ ps = "sweep"

Gone(w) == ws[w] \in {"exited", "failed"}
Failed(S) == {w \in S : ws[w] = "failed"}
\* the queues a worker takes from
From(w) == IF Stealing THEN Workers ELSE {w}

(* ------------------------------ a worker ------------------------------ *)

\* Worker#start: @queue.start_worker
Start(w) ==
  /\ ws[w] = "forked"
  /\ ws' = [ws EXCEPT ![w] = "idle"]
  /\ active' = active \cup {w}
  /\ UNCHANGED <<queue, closed, cur, bad, inflight, res, werr, recorded, reaped, seen, died, ps>>

\* Server#pop returns a test
Take(w) ==
  /\ ws[w] = "idle"
  /\ \E v \in From(w) : \E t \in queue[v] :
       /\ queue' = [queue EXCEPT ![v] = @ \ {t}]
       /\ cur' = [cur EXCEPT ![w] = t]
       /\ inflight' = inflight \cup {t}
  /\ ws' = [ws EXCEPT ![w] = "running"]
  /\ UNCHANGED <<closed, bad, active, res, werr, recorded, reaped, seen, died, ps>>

\* Server#pop returns nil: the queues it takes from are closed and empty
TakeNil(w) ==
  /\ ws[w] = "idle" /\ closed /\ \A v \in From(w) : queue[v] = {}
  /\ ws' = [ws EXCEPT ![w] = "cleanup"]
  /\ UNCHANGED <<queue, closed, cur, bad, active, inflight, res, werr, recorded, reaped, seen, died, ps>>

\* the test runs, then Server#record
Record(w) ==
  /\ ws[w] = "running"
  /\ res' = [res EXCEPT ![cur[w]] = "ok"]
  /\ inflight' = inflight \ {cur[w]}
  /\ cur' = [cur EXCEPT ![w] = "none"]
  /\ ws' = [ws EXCEPT ![w] = "idle"]
  /\ UNCHANGED <<queue, closed, bad, active, werr, recorded, reaped, seen, died, ps>>

\* Worker#run_cleanup returns
Teardown(w) ==
  /\ ws[w] = "cleanup"
  /\ ws' = [ws EXCEPT ![w] = "stopping"]
  /\ UNCHANGED <<queue, closed, cur, bad, active, inflight, res, werr, recorded, reaped, seen, died, ps>>

\* Worker#run_cleanup raises. Before #59730 the process ends there. With it
\* a StandardError is reported next, and any other exception ends the process
\* with a non-zero status after the stop_worker of the ensure.
TeardownRaises(w) ==
  /\ ws[w] = "cleanup"
  /\ \E k \in Raises :
       /\ ws' = [ws EXCEPT ![w] = IF ~ReportsTeardown THEN "failed"
                                  ELSE IF k = "std" THEN "reporting" ELSE "stopping"]
       /\ bad' = IF ReportsTeardown /\ k = "other" THEN bad \cup {w} ELSE bad
  /\ UNCHANGED <<queue, closed, cur, active, inflight, res, werr, recorded, reaped, seen, died, ps>>

\* Worker#report_cleanup_error: Server#report_worker_error
Report(w) ==
  /\ ws[w] = "reporting"
  /\ werr' = werr \cup {w}
  /\ ws' = [ws EXCEPT ![w] = "stopping"]
  /\ UNCHANGED <<queue, closed, cur, bad, active, inflight, res, recorded, reaped, seen, died, ps>>

\* Server#stop_worker, and the process ends
Stop(w) ==
  /\ ws[w] = "stopping"
  /\ active' = active \ {w}
  /\ ws' = [ws EXCEPT ![w] = IF w \in bad THEN "failed" ELSE "exited"]
  /\ UNCHANGED <<queue, closed, cur, bad, inflight, res, werr, recorded, reaped, seen, died, ps>>

\* the process dies
Crash(w) ==
  /\ ws[w] \in CrashAt
  /\ ws' = [ws EXCEPT ![w] = "failed"]
  /\ UNCHANGED <<queue, closed, cur, bad, active, inflight, res, werr, recorded, reaped, seen, died, ps>>

Step(w) == Start(w) \/ Take(w) \/ TakeNil(w) \/ Record(w) \/ Teardown(w)
           \/ TeardownRaises(w) \/ Report(w) \/ Stop(w)

(* ------------------------------ the parent ----------------------------- *)

\* Server#reap_worker, with #60323: the exit status of the workers in S
Look(S) == IF ExitStatus = "all" THEN seen \cup Failed(S) ELSE seen

\* Parallelization#shutdown: waitpid(pid, WNOHANG) for every worker, with
\* #60323 through Server#reap_worker, then
\* Server#remove_dead_workers, which with #60320 sets @worker_died for a
\* worker that had called start_worker
Sweep ==
  /\ ps = "sweep"
  /\ LET dead == {w \in Workers : Gone(w)} IN
       /\ active' = active \ dead
       /\ reaped' = reaped \cup dead
       /\ seen' = Look(dead)
       /\ died' = (died \/ (DrainReaps /\ dead \cap active # {}))
  /\ ps' = "drain"
  /\ UNCHANGED <<queue, closed, ws, cur, bad, inflight, res, werr, recorded>>

Pending == \E w \in Workers : queue[w] # {}

\* Server#shutdown: `while @distributor.pending? && !@worker_died` ends,
\* then @distributor.close
Drain ==
  /\ ps = "drain" /\ (~Pending \/ died)
  /\ closed' = TRUE /\ ps' = "wait"
  /\ UNCHANGED <<queue, ws, cur, bad, active, inflight, res, werr, recorded, reaped, seen, died>>

\* Server#reap_dead_workers: in wait_for_active_workers, and with #60320
\* in the first loop of Server#shutdown too
Reap(w) ==
  /\ \/ ps = "wait" /\ Reaps
     \/ ps = "drain" /\ DrainReaps /\ Pending /\ ~died
  /\ w \in active /\ Gone(w)
  /\ active' = active \ {w}
  /\ reaped' = reaped \cup {w}
  /\ seen' = Look({w})
  /\ died' = (died \/ DrainReaps)
  /\ UNCHANGED <<queue, closed, ws, cur, bad, inflight, res, werr, recorded, ps>>

\* Server#shutdown: no active worker is left, and the tests still in flight
\* are failed with "result not reported"
FailInFlight ==
  /\ ps = "wait" /\ active = {}
  /\ res' = [t \in Tests |-> IF t \in inflight THEN "failed" ELSE res[t]]
  /\ recorded' = IF RecordsAfterJoin THEN recorded ELSE werr
  /\ ps' = "join"
  /\ UNCHANGED <<queue, closed, ws, cur, bad, active, inflight, werr, reaped, seen, died>>

\* Parallelization#shutdown: waitpid(pid) for every worker, which raises
\* ECHILD for one that was reaped before, then with #60323 a failed result
\* for each non-zero exit status the parent kept, and Server#record_worker_errors
Join ==
  /\ ps = "join" /\ \A w \in Workers : Gone(w)
  /\ seen' = IF ExitStatus = "none" THEN seen ELSE seen \cup Failed(Workers \ reaped)
  /\ recorded' = IF RecordsAfterJoin THEN werr ELSE recorded
  /\ ps' = "done"
  /\ UNCHANGED <<queue, closed, ws, cur, bad, active, inflight, res, werr, reaped, died>>

Parent == Sweep \/ Drain \/ FailInFlight \/ Join \/ \E w \in Workers : Reap(w)

Next == Parent \/ \E w \in Workers : Step(w) \/ Crash(w)

\* Every process that can take a step takes it. A process is not bound to die.
Spec == Init /\ [][Next]_vars /\ WF_vars(Parent) /\ \A w \in Workers : WF_vars(Step(w))

(* ----------------------------- properties ------------------------------ *)

\* the run is reported as failed
RunFails == (\E t \in Tests : res[t] = "failed") \/ recorded # {} \/ seen # {}

\* A worker that did not exit cleanly, or whose teardown raised, fails the run.
Accounted == ps = "done" => ((\E w \in Workers : ws[w] = "failed" \/ w \in werr) => RunFails)

\* Every test has a result at the end.
AllReported == ps = "done" => \A t \in Tests : res[t] # "none"

\* Once the server has failed the tests in flight, no worker has a test.
NoLateResult == ps \in {"join", "done"} => \A w \in Workers : ws[w] # "running"

\* The three waits of the shutdown end.
DrainEnds == <>closed
WaitEnds == closed ~> (ps \in {"join", "done"})
ShutdownEnds == <>(ps = "done")
=============================================================================
