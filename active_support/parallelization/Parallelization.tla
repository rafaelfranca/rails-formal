--------------------------- MODULE Parallelization ---------------------------
(* The shutdown of ActiveSupport::Testing::Parallelization, the process
   executor of parallel tests, as of rails/rails 922c7b9d65e5, with #59730,
   #60320, #60323 and #60331. The parent process runs a DRb server, forked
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
   and ends the process with a non-zero status, such as a LoadError. *)
EXTENDS Naturals, FiniteSets
CONSTANTS Stealing, Reaps, ReportsTeardown, DrainReaps, ExitStatus,
          Registers, RecordsAfterJoin, CrashAt, Raises, EarlyStop

RegistersAtFork == Registers # "worker"
OneMap == Registers = "fork"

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
  active,    \* Server @active_workers, before #60331
  pids,      \* the workers Server @worker_pids has a pid for
  call,      \* the start_worker or stop_worker a worker sent, until the server ran it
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
vars == <<queue, closed, ws, cur, bad, active, pids, call, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps>>

\* Parallelization#start forks the workers one after the other
Before(w) == IF w = "w2" THEN {"w1"} ELSE {}

Init ==
  /\ queue = [w \in Workers |-> {t \in Tests : Home[t] = w}]
  /\ closed = FALSE
  /\ ws = [w \in Workers |-> "unforked"]
  /\ cur = [w \in Workers |-> "none"]
  /\ bad = {} /\ inflight = {}
  /\ active = {} /\ pids = {}
  /\ call = [w \in Workers |-> "none"]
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

\* Worker#start sends @queue.start_worker, which Serve runs. Then after_fork,
\* which may raise an exception that is neither a StandardError nor an
\* Interrupt, such as a LoadError: the worker goes to its ensure, and exits
\* with that exception, a non-zero status, after stop_worker.
Start(w) ==
  /\ ws[w] = "forked"
  /\ call' = [call EXCEPT ![w] = "start"]
  /\ \/ ws' = [ws EXCEPT ![w] = "idle"] /\ UNCHANGED bad
     \/ /\ "after_fork" \in EarlyStop
        /\ ws' = [ws EXCEPT ![w] = "cleanup"] /\ bad' = bad \cup {w}
  /\ UNCHANGED <<queue, closed, cur, active, pids, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps>>

\* Server#pop returns a test
Take(w) ==
  /\ ws[w] = "idle"
  /\ \E v \in From(w) : \E t \in queue[v] :
       /\ queue' = [queue EXCEPT ![v] = @ \ {t}]
       /\ cur' = [cur EXCEPT ![w] = t]
       /\ inflight' = inflight \cup {t}
  /\ ws' = [ws EXCEPT ![w] = "running"]
  /\ UNCHANGED <<closed, bad, active, pids, call, rm, preg, res, werr, recorded, reaped, seen, died, ps>>

\* Server#pop returns nil: the queues it takes from are closed and empty
TakeNil(w) ==
  /\ ws[w] = "idle" /\ closed /\ \A v \in From(w) : queue[v] = {}
  /\ ws' = [ws EXCEPT ![w] = "cleanup"]
  /\ UNCHANGED <<queue, closed, cur, bad, active, pids, call, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps>>

\* the test runs, then Server#record
Record(w) ==
  /\ ws[w] = "running"
  /\ res' = [res EXCEPT ![cur[w]] = "ok"]
  /\ inflight' = inflight \ {cur[w]}
  /\ cur' = [cur EXCEPT ![w] = "none"]
  /\ ws' = [ws EXCEPT ![w] = "idle"]
  /\ UNCHANGED <<queue, closed, bad, active, pids, call, rm, preg, werr, recorded, reaped, seen, died, ps>>

\* The worker gets an Interrupt before start_worker, between two tests or in
\* a test: Server#interrupt clears and closes the queues, and the worker goes
\* to its ensure. The test it ran stays in flight.
Interrupt(w) ==
  /\ "interrupt" \in EarlyStop
  /\ ws[w] \in {"forked", "idle", "running"}
  /\ queue' = [v \in Workers |-> {}] /\ closed' = TRUE
  /\ ws' = [ws EXCEPT ![w] = "cleanup"]
  /\ UNCHANGED <<cur, bad, active, pids, call, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps>>

\* Worker#run_cleanup returns
Teardown(w) ==
  /\ ws[w] = "cleanup"
  /\ ws' = [ws EXCEPT ![w] = "stopping"]
  /\ UNCHANGED <<queue, closed, cur, bad, active, pids, call, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps>>

\* Worker#run_cleanup raises. Before #59730 the process ends there. With it
\* a StandardError is reported next, and any other exception ends the process
\* with a non-zero status after the stop_worker of the ensure.
TeardownRaises(w) ==
  /\ ws[w] = "cleanup"
  /\ \E k \in Raises :
       /\ ws' = [ws EXCEPT ![w] = IF ~ReportsTeardown THEN "failed"
                                  ELSE IF k = "std" THEN "reporting" ELSE "stopping"]
       /\ bad' = IF ReportsTeardown /\ k = "other" THEN bad \cup {w} ELSE bad
  /\ UNCHANGED <<queue, closed, cur, active, pids, call, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps>>

\* Worker#report_cleanup_error: Server#report_worker_error
Report(w) ==
  /\ ws[w] = "reporting"
  /\ werr' = werr \cup {w}
  /\ ws' = [ws EXCEPT ![w] = "stopping"]
  /\ UNCHANGED <<queue, closed, cur, bad, active, pids, call, rm, preg, inflight, res, recorded, reaped, seen, died, ps>>

\* the worker sends @queue.stop_worker, which Serve runs
Stop(w) ==
  /\ ws[w] = "stopping"
  /\ call' = [call EXCEPT ![w] = "stop"]
  /\ ws' = [ws EXCEPT ![w] = "stopped"]
  /\ UNCHANGED <<queue, closed, cur, bad, active, pids, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps>>

\* the process ends
Exit(w) ==
  /\ ws[w] = "stopped"
  /\ ws' = [ws EXCEPT ![w] = IF w \in bad THEN "failed" ELSE "exited"]
  /\ UNCHANGED <<queue, closed, cur, bad, active, pids, call, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps>>

\* the process dies
Crash(w) ==
  /\ ws[w] \in CrashAt
  /\ ws' = [ws EXCEPT ![w] = "failed"]
  /\ UNCHANGED <<queue, closed, cur, bad, active, pids, call, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps>>

\* A worker waits for the answer of its DRb call before its next step.
Step(w) == call[w] = "none" /\
           (Start(w) \/ Take(w) \/ TakeNil(w) \/ Record(w) \/ Interrupt(w) \/ Teardown(w)
            \/ TeardownRaises(w) \/ Report(w) \/ Stop(w) \/ Exit(w))

(* ------------------------------ the server ----------------------------- *)

\* A thread of the DRb server runs Server#start_worker or #stop_worker for a
\* worker. It runs in the parent, so it writes even when the worker has died
\* since it sent the call. With #60331 each is one write to @worker_pids.
\* Before it each wrote @active_workers first and @worker_pids in a second
\* step, and another thread could run between the two.
Serve(w) ==
  /\ call[w] # "none"
  /\ LET add == call[w] \in {"start", "start2"}
         first == call[w] \in {"start", "stop"} IN
       IF OneMap \/ ~first
       THEN /\ pids' = IF add THEN pids \cup {w} ELSE pids \ {w}
            /\ call' = [call EXCEPT ![w] = "none"]
            /\ UNCHANGED active
       ELSE /\ active' = IF add THEN active \cup {w} ELSE active \ {w}
            /\ call' = [call EXCEPT ![w] = IF add THEN "start2" ELSE "stop2"]
            /\ UNCHANGED pids
  /\ UNCHANGED <<queue, closed, ws, cur, bad, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps>>

(* ------------------------------ the parent ----------------------------- *)

\* Parallelization#start: Worker#start forks the next worker, once the
\* worker before it is forked and, with #60331, registered
Fork(w) ==
  /\ ws[w] = "unforked"
  /\ \A v \in Before(w) : ws[v] # "unforked" /\ (RegistersAtFork => preg[v] = "done")
  /\ ws' = [ws EXCEPT ![w] = "forked"]
  /\ UNCHANGED <<queue, closed, cur, bad, active, pids, call, rm, preg, inflight, res, werr, recorded, reaped, seen, died, ps>>

\* Parallelization#start with #60331: @queue_server.start_worker with the pid
\* fork returned, in the main thread of the parent. The worker runs
\* meanwhile: it may have called start_worker or stop_worker, or died. With
\* two maps this writes @active_workers, and Register2 writes @worker_pids.
Register(w) ==
  /\ RegistersAtFork /\ ws[w] # "unforked" /\ preg[w] = "no"
  /\ IF OneMap THEN pids' = pids \cup {w} /\ UNCHANGED active
     ELSE active' = active \cup {w} /\ UNCHANGED pids
  /\ preg' = [preg EXCEPT ![w] = IF OneMap THEN "done" ELSE "half"]
  /\ UNCHANGED <<queue, closed, ws, cur, bad, call, rm, inflight, res, werr, recorded, reaped, seen, died, ps>>

Register2(w) ==
  /\ preg[w] = "half"
  /\ pids' = pids \cup {w}
  /\ preg' = [preg EXCEPT ![w] = "done"]
  /\ UNCHANGED <<queue, closed, ws, cur, bad, active, call, rm, inflight, res, werr, recorded, reaped, seen, died, ps>>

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
  /\ UNCHANGED <<queue, closed, ws, cur, bad, active, call, preg, inflight, res, werr, recorded, reaped, seen, died, ps>>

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
  /\ UNCHANGED <<queue, closed, ws, cur, bad, call, preg, inflight, res, werr, recorded>>

Pending == \E w \in Workers : queue[w] # {}

\* Server#shutdown: `while @distributor.pending? && !@worker_died` ends,
\* then @distributor.close
Drain ==
  /\ ps = "drain" /\ rm = {} /\ (~Pending \/ died)
  /\ closed' = TRUE /\ ps' = "wait"
  /\ UNCHANGED <<queue, ws, cur, bad, active, pids, call, rm, preg, inflight, res, werr, recorded, reaped, seen, died>>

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
  /\ UNCHANGED <<queue, closed, ws, cur, bad, call, preg, inflight, res, werr, recorded, ps>>

\* Server#shutdown: no active worker is left, and the tests still in flight
\* are failed with "result not reported"
FailInFlight ==
  /\ ps = "wait" /\ rm = {} /\ Active = {}
  /\ res' = [t \in Tests |-> IF t \in inflight THEN "failed" ELSE res[t]]
  /\ recorded' = IF RecordsAfterJoin THEN recorded ELSE werr
  /\ ps' = "join"
  /\ UNCHANGED <<queue, closed, ws, cur, bad, active, pids, call, rm, preg, inflight, werr, reaped, seen, died>>

\* Parallelization#shutdown: waitpid(pid) for every worker, which raises
\* ECHILD for one that was reaped before, then with #60323 a failed result
\* for each non-zero exit status the parent kept, and Server#record_worker_errors
Join ==
  /\ ps = "join" /\ \A w \in Workers : Gone(w)
  /\ seen' = IF ExitStatus = "none" THEN seen ELSE seen \cup Failed(Workers \ reaped)
  /\ recorded' = IF RecordsAfterJoin THEN werr ELSE recorded
  /\ ps' = "done"
  /\ UNCHANGED <<queue, closed, ws, cur, bad, active, pids, call, rm, preg, inflight, res, werr, reaped, died>>

Parent == Sweep \/ Drain \/ FailInFlight \/ Join
          \/ \E w \in Workers : Fork(w) \/ Register(w) \/ Register2(w) \/ Reap(w) \/ Remove2(w)

Next == Parent \/ \E w \in Workers : Step(w) \/ Serve(w) \/ Crash(w)

\* Every process that can take a step takes it. A process is not bound to die.
Spec == Init /\ [][Next]_vars /\ WF_vars(Parent)
        /\ \A w \in Workers : WF_vars(Step(w)) /\ WF_vars(Serve(w))

(* ----------------------------- properties ------------------------------ *)

\* the run is reported as failed
RunFails == (\E t \in Tests : res[t] = "failed") \/ recorded # {} \/ seen # {}

\* The parent registered a worker after the server ran its stop_worker: the
\* worker is active again, and nothing but a reap removes it. The model
\* reaches this state; NeverActiveAfterStop is here to show that it does.
NeverActiveAfterStop == \A w \in Workers : ~(w \in pids /\ call[w] = "none" /\ ws[w] \in {"stopped", "exited"})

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
