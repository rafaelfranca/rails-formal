# `active_support/parallelization`

The shutdown of `ActiveSupport::Testing::Parallelization`, the process executor of parallel tests, as of rails/rails `18d78f77bdf5`, the merge of [#61388](https://github.com/rails/rails/pull/61388). "Current main" below means that commit.

The parent process runs a DRb server, two forked workers take three tests from it and record their results on it, and `Parallelization#shutdown` closes the queues and waits for the worker processes. A worker process may die between any two of its steps, as with a kill, a segfault or `exit!`.

## Findings

Five findings of this model are fixed. The model also replays #57053 and #59730.

| Finding | Configuration | Fix | Ruby test | Fails on |
|---|---|---|---|---|
| A worker that dies during the shutdown leaves it waiting forever | `before_57052` | [#57053](https://github.com/rails/rails/pull/57053) | | |
| A teardown that raises leaves the run passing | `before_59730` | [#59730](https://github.com/rails/rails/pull/59730) | | |
| The shutdown waits forever for the tests of a worker that died | `before_60320` | [#60320](https://github.com/rails/rails/pull/60320) | `dead_worker_pending_test.rb` | `2a50fce994f9` |
| A worker that fails in its teardown without a `StandardError` leaves the run passing | `before_60323` | [#60323](https://github.com/rails/rails/pull/60323) | `teardown_silent_test.rb` | `a086b0e5cda8` |
| A worker that dies before `start_worker` leaves the shutdown waiting forever; one that starts late and dies in its test leaves that test without a result | `before_60331`, `before_60331_late` | [#60331](https://github.com/rails/rails/pull/60331) | `unregistered_worker_test.rb` | `170f00632f82` |
| A worker that stops early leaves the shutdown waiting forever | `before_60363` | [#60363](https://github.com/rails/rails/pull/60363) | `after_fork_raises_test.rb`, `early_stop_test.rb` | `a157e4977455` |
| When that shutdown did end, the run passed without the tests of the worker | `before_60363_silent` | #60363 | | |

Two are open:

| Finding | Configuration | Ruby test |
|---|---|---|
| With work stealing, a worker whose `parallelize_setup` raised may record no result | `setup_unreported_stealing` | `setup_unreported_test.rb` |
| The tests left in a dead worker's queue get no result, which is a choice of #60320 | `crash_unreported` | `dead_worker_pending_test.rb` asserts it |

[#61388](#61388-one-blocking-wait-in-place-of-the-polling) fixed no finding. It brought three rare cases, which its description names, so they are documented behaviour. `blocking_shutdown_test.rb` asserts each:

| [Case](#what-61388-documents) | Configuration |
|---|---|
| A worker stops early, its report cannot be sent, and a teardown calls `exit`: the run passes without its tests | `exit_in_teardown` |
| A hook or a test that waits for the process of a killed worker to be gone may wait forever | outside the model |
| A test added while the shutdown waits is dropped | outside the model |

The Ruby tests were run against `18d78f77bdf5`, with a stand-in for `abstract_unit`, not through `bin/test`, and all of them pass there. The tests of the fixed findings assert the fixes, and fail on the commit in the last column. `setup_unreported_test.rb` and the three above assert a hazard, so they pass while it exists. The fixes of #57052, #59730, #60320, #60331 and #60363 also have tests in rails/rails, in `activesupport/test/parallelization_test.rb`, as has #61388.

## The model

### The code

The diagrams of this page are of the Ruby, with its names. A participant is a process, or a thread of the DRb server in the parent, a note says which locks it holds from there on, and the step that breaks a property is in red, with the name of the property.

**The processes and what they share.** No process holds a lock from one step to the next: the maps of the server are `Concurrent::Map`s, and the distributor takes its `@mutex` only inside one call. So the diagrams below have no lock notes, and what goes wrong is the order of the steps.

```mermaid
flowchart LR
  P["parent process, main thread<br/>Parallelization#start, #shutdown,<br/>Server#shutdown"]
  D["DRb server threads, in the parent<br/>Server#start_worker, pop, record,<br/>report_worker_error, stop_worker"]
  W["worker processes, forked<br/>Worker#start: after_fork,<br/>work_from_queue, run_cleanup"]
  pids[["@worker_pids, a Concurrent::Map<br/>the active workers, no lock"]]
  flight[["@in_flight, a Concurrent::Map<br/>the tests the workers run, no lock"]]
  mutex[["@mutex of the distributor<br/>guards @closed, @next_worker<br/>and the wait on @cv"]]
  rep[["reporter.synchronize<br/>guards the reporter"]]
  P -- "fork, a blocking waitpid2" --> W
  W -- "DRb calls, each waits<br/>for its answer" --> D
  P -- "start_worker, wait_for_active_workers,<br/>remove_dead_workers" --> pids
  D -- "start_worker,<br/>stop_worker" --> pids
  D -- "pop, record" --> flight
  P -- "Server#shutdown, once the workers<br/>it waited for are gone" --> flight
  P -- "close" --> mutex
  D -- "pop, interrupt" --> mutex
  D -- "record" --> rep
  P -- "record_worker_errors" --> rep
```

**The start and one test,** with one of the workers. Every finding below is another order of these steps and those of the shutdown, or a process that ends between two of them.

```mermaid
sequenceDiagram
  autonumber
  participant P as parent process<br/>Parallelization#35;start
  participant S as DRb server thread<br/>Server, in the parent
  participant W as worker process<br/>Worker#35;start
  Note over P,W: no process holds a lock from one step to the next
  P->>W: Worker#35;start: fork
  P->>P: @queue_server.start_worker(worker.id, pid):<br/>@worker_pids[worker_id] = worker_pid
  W->>S: @queue.start_worker(@id, Process.pid):<br/>@worker_pids[worker_id] = worker_pid
  W->>W: after_fork: the parallelize_setup hooks
  W->>S: @queue.pop(@number): @distributor.take,<br/>the test goes to @in_flight
  S-->>W: the test
  W->>W: perform_job: Minitest.run_one_method
  W->>S: @queue.record(reporter, result):<br/>@in_flight.delete, reporter.record(result)
```

**The shutdown,** as `Parallelization#shutdown` runs it once the tests are queued. `w1` stops early, and `w2` is slow to start.

```mermaid
sequenceDiagram
  autonumber
  participant P as parent process<br/>Parallelization#35;shutdown
  participant S as DRb server thread<br/>Server, in the parent
  participant W1 as worker w1<br/>stops early
  participant W2 as worker w2<br/>starts late
  P->>P: Server#35;shutdown: @distributor.close
  P->>P: wait_for_active_workers:<br/>pids = @worker_pids.values, w1 and w2
  P->>P: reap_worker: Process.waitpid2(pid of w1) blocks
  W1->>S: rescue Exception => error, report_cleanup_error(error):<br/>@worker_errors << [worker_number, error]
  W1->>W1: ensure: run_cleanup,<br/>the parallelize_teardown hooks
  W1->>S: @queue.stop_worker(@id):<br/>@worker_pids.delete(worker_id)
  W1-->>P: the process ends with a status of zero:<br/>@worker_exit_statuses[pid] = its status
  P->>P: reap_worker: Process.waitpid2(pid of w2) blocks
  W2->>S: @queue.start_worker, @queue.pop(@number):<br/>t2, from its closed queue, then nil
  W2->>S: run_cleanup, @queue.stop_worker(@id)
  W2-->>P: the process ends with a status of zero
  P->>P: remove_dead_workers(pids), @in_flight is empty
  P->>P: report_failed_exit for each: status.success?
  P->>P: record_worker_errors: the early stop of w1 fails the run
```

**A worker process.** `Accounted`, `NoLateResult`, `EarlyFails` and `EarlyTold` are about where it is.

```mermaid
stateDiagram-v2
  direction LR
  state "reports the early stop" as reporting
  state "exited, status of zero" as exited
  state "exited, non-zero status" as failed
  [*] --> starting: fork
  starting --> running: pop returns a test
  running --> idle: record
  idle --> running: pop returns a test
  starting --> stopping: pop returns nil
  idle --> stopping: pop returns nil
  running --> stopping: Interrupt
  running --> reporting: any other exception<br/>leaves work_from_queue
  reporting --> stopping: report_cleanup_error<br/>returns or raises
  stopping --> exited: run_cleanup, stop_worker
  stopping --> failed: an exception<br/>leaves the rescue or the ensure
  running --> failed: the process dies
```

`starting`, `idle` and `stopping` are the process titles `Worker#start` sets. A hook of `after_fork` that raises anything but a `StandardError` or an `Interrupt` takes `starting` to the report too, and the process may die in any state, not only in `running`.

**The shutdown in the parent.** `ShutdownEnds` says that it gets to the end.

```mermaid
stateDiagram-v2
  direction LR
  state "wait_for_active_workers" as pids
  state "blocked in waitpid2(pid)" as wait
  state "Server shutdown, after the wait" as fail
  state "rescue Interrupt: wait_for_active_workers again" as rescued
  state "reap_worker(pid) for the whole pool" as join
  state "record_worker_errors" as done
  [*] --> pids: Parallelization shutdown:<br/>@distributor.close
  pids --> wait: pids = @worker_pids.values
  wait --> wait: that worker process has ended:<br/>the next pid
  wait --> fail: every worker of pids has ended:<br/>remove_dead_workers(pids)
  fail --> join: the tests of @in_flight are failed
  join --> done: every worker process has ended:<br/>report_failed_exit
  done --> [*]
  wait --> rescued: an Interrupt of the parent:<br/>@distributor.close
  rescued --> join: the tests of @in_flight<br/>are not failed
```

An `Interrupt` of the parent that comes a second time, or outside `Server#shutdown`, leaves the shutdown.

### Steps

- One step of a worker is one DRb call with the Ruby before it.
- One step of the parent is going into the `waitpid` for one worker, its return, one delete of `remove_dead_workers`, or one write of a registration. Before #61388 it is one pass of a loop of the shutdown.
- A `start_worker` or `stop_worker` is two steps: the worker sends it, and a thread of the DRb server runs it in the parent, one step for each map it writes. Before #60331 it wrote two.
- A `report_worker_error` is two steps too. The worker waits for the answer before its next step, unless the call raised in the worker (`ReportFails`): then the server may still run it at any later time.
- With `SplitCalls` a `pop` or a `record` is three: the worker sends it, and a thread of the DRb server runs its two halves, `@in_flight` apart from the queue or the reporter. That thread goes on when its worker dies. Without it each is one step.

### Switches

| Fix | Constant | The code as it is | The code before |
|---|---|---|---|
| #57053 | `Reaps` | `TRUE` | `FALSE` |
| #59730 | `ReportsTeardown` | `TRUE` | `FALSE` |
| #60320 | `DrainReaps` | `TRUE` | `FALSE` |
| #60323 | `ExitStatus` | `"all"` | `"none"` |
| #60331 | `Registers` | `"fork"` | `"worker"` |
| #60363 | `StopEnds` | `"reports_first"` | `"no"` |
| #61388 | `Waits`, `StopEnds` | `"blocks"`, `"reports_first"` | `"polls"`, `"reports_swallows"` |

`Reaps` and `DrainReaps` are about loops that #61388 removed, and do nothing with `Waits = "blocks"`. The other values of `StopEnds` are the designs #60363 was chosen from. `SetupRescues` is a design that is not in rails/rails: `"std"` is the code as it is.

`SplitCalls` and `ParentFaults` are no fixes. They refine the model, and are on where a configuration is about them, since they multiply its states.

### Actions

| Model action | Ruby |
|---|---|
| `Fork`, `Register`, `Register2` | `Parallelization#start`: `Worker#start` forks a worker, and with #60331 `@queue_server.start_worker` registers it with the pid `fork` returned, before the next fork. `Register2` is the second write of the two-map variant |
| `Start`, `Stop`, `Exit` | `Worker#start`: the worker sends `@queue.start_worker`, sends `@queue.stop_worker` in its `ensure`, and the process ends. Between #60363 and #61388 a worker that stopped early sent no `stop_worker` |
| `Serve` | `Server#start_worker` and `Server#stop_worker`, run by a thread of the DRb server: with #60331 one write to `@worker_pids`, before it a write to `@active_workers` and then one to `@worker_pids` |
| `Interrupt` | with `EarlyStop`: an `Interrupt` in the worker, `Server#interrupt`, which clears and closes the queues, and the worker goes to its `ensure` |
| `Leave` | with `EarlyStop`: any other exception that leaves `work_from_queue`, between two tests or in a test. `"run"` is an exception, which ended the process with a non-zero status before #60363, and `"run_exit"` is an `exit` in a test. The worker rescues both, and reports them before its `ensure` |
| `Take`, `TakeNil` | `Server#pop` with `RoundRobinDistributor#take`, or `RoundRobinWorkStealingDistributor` with `Stealing` |
| `Record` | `Worker#perform_job` and `Server#record` |
| `Send`, `ServePop`, `ServePopNil`, `ServePopped`, `ServeRecord`, `ServeRecorded`, `ServeRecordRaises` | with `SplitCalls`, in place of `Take`, `TakeNil` and `Record`: the worker sends `@queue.pop` or `@queue.record`, and a thread of the DRb server takes the test, then writes `@in_flight`, or deletes from `@in_flight`, then calls the reporter, which may raise |
| `Teardown`, `TeardownRaises`, `Report` | `Worker#run_cleanup`, the `parallelize_teardown` hooks, and `Worker#report_cleanup_error`, which sends `@queue.report_worker_error`: for what a hook raises, and, in a call of its own, for an early stop, before `run_cleanup` with #61388 and after it with #60363 |
| `ReportRaises`, `ServeLate` | with `ReportFails`: `Worker#report_cleanup_error` raises, since the error could not cross DRb as it was or as a `RuntimeError`, or the connection was lost. The `ensure` around it still runs, and the process ends with a non-zero status. The server may have got the call all the same, and then runs it at any later time, also after `record_worker_errors` |
| `ServeReport` | `Server#report_worker_error`, run by a thread of the DRb server: it writes `@worker_errors` even when the worker has died or been reaped since it sent the call |
| `Crash` | the worker process dies |
| `Close`, `Pids` | `Server#shutdown`: `@distributor.close`, then `@worker_pids.values` in `wait_for_active_workers` |
| `Block`, `Unblock`, `RemoveReaped` | `Server#reap_worker`, the blocking `waitpid2` for one worker and its return, which keeps the exit status, and `Server#remove_dead_workers` once all have returned |
| `FailInFlight` | the end of `Server#shutdown`: the tests still in flight are failed with "result not reported" |
| `ReadInFlight`, `FailOne` | with `SplitCalls`, in place of `FailInFlight`: `@in_flight.values`, and then one test at a time |
| `ParentInterrupt`, `Rescue`, `Rescued` | with `ParentFaults`: an `Interrupt` of the parent, and the `rescue Interrupt` of `Server#shutdown`, which does not fail the tests in flight |
| `Join` | the end of `Parallelization#shutdown`: `Server#reap_worker` for every worker, then `report_failed_exit` for each, which reports a non-zero exit status as a teardown error, and `Server#record_worker_errors` |

These are only in the code before #61388, with `Waits = "polls"`:

| Model action | Ruby |
|---|---|
| `Sweep` | the start of `Parallelization#shutdown`: `waitpid(pid, WNOHANG)` for every worker, and `Server#remove_dead_workers`, which with #60320 sets `@worker_died` |
| `Drain` | `Server#shutdown`: `while @distributor.pending? && !@worker_died`, then `@distributor.close` |
| `Reap` | `Server#reap_dead_workers` in `#wait_for_active_workers`, and with #60320 in the first loop of `Server#shutdown` too |
| `Remove2` | before #60331, the second delete of `Server#remove_dead_workers`, from `@worker_pids`, after the one from `@active_workers` |
| `ServeFlag` | with the designs of `StopEnds` that are not in rails/rails: the write of `@worker_died` in `Server#stop_worker`, a step of its own before or after the delete |

### Variables

| Model variable | Ruby |
|---|---|
| `queue`, `closed` | the queues of the distributor, and whether it is closed |
| `pids` | `@worker_pids`: a worker is active while it has a pid there |
| `call` | the `start_worker`, `stop_worker` or `report_worker_error` a worker sent, until the server has run it |
| `late` | the workers with a `report_worker_error` that raised in the worker and that the server may still run |
| `preg` | how far `Parallelization#start` is with registering each worker |
| `todo`, `blk` | the `pids` of `wait_for_active_workers` still to wait for, and the one in `waitpid2` |
| `rm` | the workers `remove_dead_workers` has still to delete from `@worker_pids` |
| `inflight`, `werr` | `@in_flight`, `@worker_errors` |
| `sx` | the workers that keep an exception of `parallelize_setup` in `@setup_exception` |
| `early`, `told` | the workers that stopped early, not by an `Interrupt`, and those whose early stop is in `@worker_errors` |
| `res`, `recorded`, `twice` | what the reporter was given: a result for each test, the teardown errors, and the tests it was given twice |
| `reaped`, `seen` | the workers a `waitpid` already returned, and those whose non-zero exit status the parent kept. Before #60323 it kept none |
| `srv`, `snap` | with `SplitCalls`: the `pop` or `record` a server thread runs for each worker, and the tests the parent has read from `@in_flight` and has still to fail |
| `pint` | whether the parent had an `Interrupt` |
| `active`, `died` | `@active_workers`, which #60331 removed, and `@worker_died`, which #61388 removed |

### Properties

| Property | Meaning |
|---|---|
| `Accounted` | a worker that did not exit cleanly, or whose teardown raised, fails the run |
| `AllReported` | every test has a result at the end |
| `OnlyQueuedUnreported` | a test without a result is one still in its queue |
| `ResultOnce` | no test is given to the reporter twice |
| `NoLateResult` | once the server has failed the tests in flight, no worker is running a test |
| `NoSilentSkip` | a run in which a test has no result fails. Not for a run with an `Interrupt` in a worker, which clears the queues |
| `EarlyFails` | a worker that stopped early fails the run, whatever its exit status |
| `EarlyReported` | a worker that stopped early and exited with a status of zero has a report recorded: nothing else says that it left |
| `EarlyTold`, `EarlyAccounted` | as `EarlyReported` and `EarlyFails`, for each worker and its own report of the early stop, not one of its teardown |
| `ReportedOnce`, `ToldOnce` | a worker that stopped early fails the run by its report or by its exit status, not by both. `ToldOnce` looks at the report of the early stop alone, so a teardown may fail too |
| `SetupReported` | a worker whose `parallelize_setup` raised an exception it kept fails the run |
| `StopsEarlyOrClosed` | a worker is in its `ensure` before the queues are closed only when it stopped early or after an `Interrupt`, which closes them: designs for the polling shutdown rely on it |
| `NeverActiveAfterStop` | the server does not have a worker as active once it has run its `stop_worker`. It does not hold, and is here to show that the model reaches that state |
| `ShutdownEnds` | a temporal property: the shutdown ends. It assumes that a process that can take a step takes it; a process is not bound to die, to be interrupted or to leave its tests |
| `DrainEnds`, `WaitEnds` | the same for the two loops of `Server#shutdown` before #61388 |

## Configurations

The configurations of current main come in pairs, without and with work stealing (`_stealing`).

### Current main

| Configuration | Meaning | Result |
|---|---|---|
| `main`, `stealing` | no process dies, and a teardown may raise a `StandardError` or any other exception, with `SplitCalls`: `Accounted`, `AllReported`, `NoLateResult`, `ResultOnce` and `ShutdownEnds` | holds, 6,203 and 8,467 states |
| `crash`, `crash_stealing` | a worker may die at any step, also before `start_worker` and while the server runs its `pop` or `record`, and a teardown may raise anything, with `SplitCalls`: `Accounted`, `NoLateResult`, `NoSilentSkip` and `ShutdownEnds` | holds, 37,899 and 60,455 states |
| `interrupt`, `interrupt_stealing` | a worker may die at any step, a teardown may raise anything, and a worker may get an `Interrupt` before `start_worker`, between two tests or in a test: `Accounted`, `NoLateResult` and `ShutdownEnds` | holds, 222,302 and 428,068 states |
| `parent_interrupt`, `parent_interrupt_stealing` | an `Interrupt` of the parent at any point, a worker may die at any step, and a teardown may raise past its `rescue`: `Accounted`, `NoLateResult`, `NoSilentSkip` and `ShutdownEnds` | holds, 21,180 and 26,820 states |
| `report_fails`, `report_fails_stealing` | no early stop: a teardown may raise anything, its report may raise, and a worker may die at any step: `Accounted`, `NoLateResult`, `NoSilentSkip` and `ShutdownEnds` | holds, 85,595 and 294,027 states |
| `early_stop`, `early_stop_stealing` | every early stop below, a worker may die at any step, and a teardown may raise anything: `Accounted`, `NoLateResult`, `StopsEarlyOrClosed`, `EarlyFails`, `NoSilentSkip`, `EarlyReported`, `EarlyTold`, `EarlyAccounted` and `ShutdownEnds` | holds, 243,279 and 402,076 states |
| `early_stop_report_fails`, `early_stop_report_fails_stealing` | every early stop, a report may raise, whether or not the server runs it, a teardown may raise past its `rescue`, and a worker may die while it reports or after: the same properties | holds, 404,317 and 709,541 states |
| `early_stop_interrupt`, `early_stop_interrupt_stealing` | every early stop and an `Interrupt` in a worker, a report may raise, and a worker may die before its teardown has returned: `Accounted`, `NoLateResult`, `StopsEarlyOrClosed`, `EarlyFails`, `EarlyTold`, `EarlyAccounted` and `ShutdownEnds` | holds, 392,294 and 736,819 states |
| `early_stop_calls` | an exception leaves `work_from_queue`, also while the server runs the `pop` or `record`, and a worker may die in a test or in its teardown, with `SplitCalls`: `Accounted`, `NoLateResult`, `EarlyFails`, `NoSilentSkip`, `EarlyTold` and `ShutdownEnds` | holds, 648,001 states |
| `early_stop_once`, `early_stop_once_stealing` | every early stop and an `Interrupt` in a worker, no worker dies, and a teardown may raise a `StandardError`: `EarlyTold`, `EarlyAccounted`, `ToldOnce`, `ReportedOnce` and `ShutdownEnds` | holds, 140,033 and 263,597 states |
| `setup_unreported` | a `parallelize_setup` hook may raise a `StandardError`, no work stealing: `SetupReported` only | holds, 3,277 states |

The early stops are:

- a `parallelize_setup` hook raises an exception that is neither a `StandardError` nor an `Interrupt`, or calls `exit`;
- an exception leaves `work_from_queue`, between two tests or in a test;
- a test calls `exit`.

`ToldOnce` rules out that the exit status reports an early stop a second time. It does not count reports: one whose answer is lost is made again, and may be recorded twice.

A hook that raises a `StandardError` only marks the results of its worker as failed. That can make a run fail, never pass, so one configuration has it besides the open finding and `report_fails`.

### Open on current main

| Configuration | Meaning | Result |
|---|---|---|
| `setup_unreported_stealing` | a `parallelize_setup` hook may raise a `StandardError`, with work stealing: `SetupReported` only | violated in 29 states |
| `crash_unreported` | a worker may die at any step, `AllReported` only | violated in 17 states |

### What the code allows

| Configuration | Meaning | Result |
|---|---|---|
| `exit_in_teardown` | a worker stops early, its report may raise, and a teardown may call `exit`: `EarlyFails` and `NoSilentSkip` | `EarlyFails` violated in 23 states: [documented](#what-61388-documents) |
| `killed_in_call` | a worker is killed between the two writes of its `pop` or `record`, and the parent reads `@in_flight` there: a test that left its queue has no result. The run fails by the exit status. `OnlyQueuedUnreported` only | violated in 22 states |
| `reported_twice` | a worker is killed while the server runs its `record`: the test is failed as not reported, and its result recorded too. `ResultOnce` only | violated in 25 states |
| `status_lost` | an `Interrupt` of the parent comes as `waitpid` has reaped a killed worker: its status is lost. `Accounted` only | violated in 26 states |
| `exits_zero` | `exit!(0)` outside a test ends a worker as one that succeeded: `NoSilentSkip` only | violated in 17 states |
| `registers_after_stop` | a worker may get an `Interrupt`, `NeverActiveAfterStop` only | violated in 7 states: the model reaches a worker registered after it stopped |

### The shutdown before #61388, and each half of #61388 alone

| Configuration | Meaning | Result |
|---|---|---|
| `polls` | the polling shutdown with every fix before #61388: every early stop, a worker may die at any step, a report may raise, and a teardown may raise anything or call `exit`: `Accounted`, `NoLateResult`, `EarlyFails`, `NoSilentSkip` and `ShutdownEnds` | holds, 211,928 states |
| `reports_first_polls` | the worker of #61388 with the old parent: every early stop, `NoLateResult` and `ShutdownEnds` | `ShutdownEnds` violated in 18 states: the first loop waits forever, as in `before_60363` |
| `early_stop_no_report` | the parent of #61388 and a worker that does not report: every early stop, `NoSilentSkip` only | violated in 23 states: the run passes without the tests |

`polls` is the one configuration in which the polling shutdown holds. It says that `exit_in_teardown` came with #61388, and that the replays below fail by the fix they turn off, not by the polling.

### Variants of the code before #61388

| Configuration | Meaning | Result |
|---|---|---|
| `two_maps` | #60331 with `@active_workers` kept beside `@worker_pids` (`Registers = "fork_two_maps"`), a worker may get an `Interrupt`, no worker dies: `Accounted`, `NoLateResult` and `ShutdownEnds` | `ShutdownEnds` violated in 22 states |
| `two_maps_crash` | the same variant, a worker may die at any step, none stops early | `ShutdownEnds` violated in 16 states |
| `early_stop_no_exit_status` | #60363 without the exit status of #60323 (`ExitStatus = "none"`): a worker may leave `work_from_queue` with an exception, and its report may raise. `EarlyFails` only | violated in 23 states |
| `exit_status_at_join` | #60323 with the exit status kept only at the blocking `waitpid` at the end of the shutdown (`ExitStatus = "join"`), a worker may die at any step: `Accounted` only | violated in 11 states |
| `records_early` | #59730 with the teardown errors recorded at the end of `Server#shutdown`, on the code before #60331, `Accounted` only | violated in 33 states |

### Replays

Each has the polling shutdown, and the fixes before its own.

| Configuration | The code before | Result |
|---|---|---|
| `before_57052` | #57053 | `WaitEnds` violated in 19 states |
| `before_59730` | #59730 | `Accounted` violated in 27 states |
| `before_60320` | #60320 | `DrainEnds` violated in 12 states |
| `before_60323` | #60323 | `Accounted` violated in 13 states |
| `before_60331` | #60331 | `DrainEnds` violated in 6 states |
| `before_60331_late` | #60331 | `NoLateResult` violated in 15 states |
| `before_60363` | #60363, a hook that raises | `DrainEnds` violated in 18 states |
| `before_60363_silent` | #60363, an `exit` in a hook | `NoSilentSkip` violated in 21 states |

### The designs #60363 was chosen from

None but `reports_no_stop`, with one change, is in rails/rails. Each keeps the configurations that fail and show why #60363 has its shape.

| Configuration | Meaning | Result |
|---|---|---|
| `rescues_setup_silent_stealing` | `SetupRescues = "all"`: `Worker#start` rescues every exception of `after_fork` but an `Interrupt`, keeps it and goes on to its tests. With work stealing, no fault but such a hook: `SetupReported` only | violated in 29 states, as `setup_unreported_stealing` is |
| `rescues_setup_early` | the same design, a worker may leave `work_from_queue`: `DrainEnds` only | violated in 23 states: it does nothing for the early stops that do not come from a hook |
| `stop_inactive` | `StopEnds = "inactive"`: the first loop also ends when the server has no active worker. A hook may raise, `ShutdownEnds` only | violated in 18 states: the other worker is alive, idle, and active |
| `stop_any_silent` | `StopEnds = "any"`: `Server#stop_worker` sets `@worker_died` after its delete, for every worker. A hook may `exit`: `NoSilentSkip` only | violated in 23 states: the shutdown ends, and the run passes without the tests |
| `stop_reports_no_stop_twice` | `StopEnds = "reports_no_stop"`: a worker that leaves early reports the exception, raises it again and does not call `stop_worker`. Every early stop and no other fault: `ReportedOnce` only | violated in 23 states: the exception fails the run as the report and as the exit status of the worker. #60363 rescues it for that (`early_stop_once`) |

The configurations of these designs that held are no longer in `bin/check`; their switches stay in the model:

- **`rescues_setup`** held `Accounted`, `NoLateResult`, `StopsEarlyOrClosed`, `EarlyFails` and `ShutdownEnds` with a worker that may die or get an `Interrupt` and a hook that may raise anything or `exit`, in 562,604 states without work stealing and 245,916 with it. `SetupReported` held without work stealing.
- **`stop_inactive`** held with work stealing, in 2,157 states.
- **`stop_any`** held with every early stop, `Accounted`, `NoLateResult`, `StopsEarlyOrClosed` and `ShutdownEnds`, in 369,518 and 245,020 states when a worker may die at any step, and 75,137 and 181,737 with an `Interrupt` too.
- **`reports`** (`StopEnds = "reports"`: the worker reports the exception with `report_worker_error`, and then says so in `stop_worker`, which only then sets `@worker_died`, and deletes in a second step), **`reports_late`** (the same with the delete first) and **`reports_no_stop`** held `Accounted`, `NoLateResult`, `StopsEarlyOrClosed`, `EarlyFails`, `NoSilentSkip` and `ShutdownEnds` without a fault, in the 232 and 548 states of `main` and `stealing`, and with every early stop, a worker that may die and an `Interrupt`. With every fault at once, checked once with manyan, they held in 2.2 and 7.0 million states for `reports`, 2.4 and 7.7 for `reports_late`, and 1.5 and 4.8 for `reports_no_stop`.

### Checked once, not in `bin/check`

These have more than a million states, so they are not in `bin/check`. Each was checked with manyan.

| Configuration | Result |
|---|---|
| `early_stop_calls_stealing` | `early_stop_calls` with work stealing: holds, 1,548,880 states |
| `early_stop_both_reports_fail`, `early_stop_both_reports_fail_stealing` | `early_stop_report_fails` with a teardown that raises a `StandardError`, so that a worker makes two reports and both may raise, and no worker dies: holds, 1,124,391 and 1,943,994 states |
| `early_stop_report_fails_crash` | an exception leaves `work_from_queue`, its report may raise, a teardown may raise a `StandardError`, and the worker may die in a test, while it reports or at its end: holds, 1,765,213 states |

With an `Interrupt` of the parent, early stops and a worker that may die in a test all at once, `EarlyFails`, `NoSilentSkip` and `ShutdownEnds` held too, in a configuration that is not kept: 1,052,047 states with `SplitCalls`, and 137,738 without it and with work stealing.

## Open findings

### With work stealing, a worker whose `parallelize_setup` raised may record no result

`setup_unreported_stealing`: a `StandardError` of a `parallelize_setup` hook is kept in `@setup_exception` and added to every result that worker records. With work stealing the other workers may take all of its tests while its hook runs, and it records none: the run passes with a broken setup.

`setup_unreported_stealing`, with `w1` that takes every test while the hook of `w2` runs:

```mermaid
sequenceDiagram
  autonumber
  participant P as parent process<br/>Parallelization#35;shutdown
  participant S as DRb server thread<br/>Server, in the parent
  participant W1 as worker w1<br/>work_from_queue
  participant W2 as worker w2<br/>Worker#35;start
  P->>P: Server#35;shutdown: @distributor.close
  W1->>S: @queue.pop(@number), @queue.record:<br/>its own tests, t1 and t3
  W1->>S: @queue.pop(@number): its queue is empty,<br/>steal takes t2 from the queue of w2
  W1->>S: @queue.record(reporter, result) for t2
  W1->>S: pop returns nil: run_cleanup,<br/>@queue.stop_worker(@id)
  W2->>S: @queue.start_worker(@id, Process.pid)
  W2->>W2: after_fork raises a StandardError:<br/>rescue => @setup_exception
  W2->>S: @queue.pop(@number) returns nil:<br/>no add_setup_exception(result)
  W2->>S: run_cleanup, @queue.stop_worker(@id),<br/>the process ends with a status of zero
  P->>P: Process.waitpid2(pid) has returned for both
  rect rgb(255, 225, 225)
    P->>P: report_failed_exit: status.success?,<br/>record_worker_errors: @worker_errors is empty
    Note over P,W2: ✗ SetupReported: @setup_exception<br/>was added to no result, the run passes
  end
```

`setup_unreported_test.rb` shows it with a hook that raises once the other worker has run every test. Without work stealing the worker has tests of its own when there are at least as many tests as workers, and the model, where each worker has one, finds no trace (`setup_unreported`).

### The tests left in a dead worker's queue get no result

`crash_unreported`: `Server#shutdown` closes the distributor and leaves the tests in a dead worker's queue there, as since #60320. Without work stealing no living worker takes them, and nothing fails them.

In the shortest trace both workers die before their first `pop`. No worker is left to take a test, so no test has a result, and the run fails by their exit statuses:

```mermaid
sequenceDiagram
  autonumber
  participant P as parent process<br/>Parallelization#35;shutdown
  participant W as workers w1 and w2<br/>Worker#35;start
  P->>W: Parallelization#35;start: fork,<br/>@queue_server.start_worker(worker.id, pid)
  P->>P: Server#35;shutdown: @distributor.close,<br/>the tests stay in @queues
  P->>P: wait_for_active_workers:<br/>Process.waitpid2(pid of w1) blocks
  W->>W: w1 dies, t1 and t3 in its queue
  P->>P: Process.waitpid2(pid of w2) blocks
  W->>W: w2 dies, t2 in its queue
  P->>P: remove_dead_workers(pids),<br/>@in_flight is empty, no test is failed
  rect rgb(255, 225, 225)
    P->>P: report_failed_exit for both,<br/>record_worker_errors
    Note over P,W: ✗ AllReported: t1, t2 and t3 have no result
  end
```

The tests of #60320 assert that, so it is a choice. The test the worker died in is failed as not reported, and the run fails by it. A worker that dies between two tests has none in flight; since #60323 its exit status fails the run, still without results for the tests it never ran.

## What #61388 documents

Each of these is rare, and the description of #61388 names it. `blocking_shutdown_test.rb` asserts the three in the tests whose names start with "#61388:".

### A report that raises and a teardown that calls `exit`

`exit_in_teardown`: a worker that stops early reports the exception in its `rescue`. When that report raises, its exception is on the way out while the `ensure` runs the teardown, and an `exit` there is a `SystemExit` that replaces it. The process ends with a status of zero, and nothing says that the worker left its tests.

It takes three things at once: an early stop, a `report_cleanup_error` that raises, as when the connection is lost for its second try too, or when the exception cannot be marshalled and its `message` raises, and a `parallelize_teardown` that calls `exit`. Before #61388 the report came last, so its exception won, and the run failed (`polls`).

```mermaid
sequenceDiagram
  autonumber
  participant P as parent process<br/>Parallelization#35;shutdown
  participant S as DRb server thread<br/>Server, in the parent
  participant W as worker process<br/>Worker#35;start
  W->>W: an exception leaves after_fork or a test
  alt before #35;61388
    W->>W: ensure: run_cleanup, a hook calls exit:<br/>a SystemExit is on its way
    W->>W: ensure: report_cleanup_error(stopped_early) raises,<br/>and replaces the SystemExit
    W-->>P: the process ends with a status of one
    P->>P: report_failed_exit: the run fails
  else since #35;61388
    W->>W: rescue Exception => error:<br/>report_cleanup_error(error) raises
    W->>W: ensure: run_cleanup, a hook calls exit:<br/>the SystemExit replaces that exception
    W->>S: ensure: @queue.stop_worker(@id)
    W-->>P: the process ends with a status of zero
    rect rgb(255, 225, 225)
      P->>P: report_failed_exit: status.success?,<br/>record_worker_errors: @worker_errors is empty
      Note over P,W: ✗ EarlyFails: the tests of the worker<br/>have no result, and the run passes
    end
  end
```

A `rescue` of `SystemExit` around `run_cleanup` would close it, and would also fail a run that is otherwise fine and whose teardown calls `exit`, which #60323 let pass.

### A hook that waits for the process of a killed worker

The model leaves this out. The parent waits for one worker after the other, so a killed worker stays a zombie until the ones before it have ended. A hook or a test of one of those that waits until the process is gone waits forever. Before #61388 each pass of the loop reaped every dead worker, though not one that had called `stop_worker`.

```mermaid
sequenceDiagram
  autonumber
  participant P as parent process<br/>wait_for_active_workers
  participant W1 as worker w1<br/>Worker#35;start
  participant W2 as worker w2<br/>work_from_queue
  P->>P: reap_worker: Process.waitpid2(pid of w1) blocks
  W2->>W2: killed in its test:<br/>a zombie until the parent reaps it
  rect rgb(255, 225, 225)
    W1->>W1: run_cleanup: a hook waits until<br/>the process of w2 is gone
    Note over P,W2: ✗ only the parent can reap w2,<br/>and it waits for w1
  end
```

### A test added while the shutdown waits

The model leaves this out too: its tests are queued before the first step. `Server#shutdown` closes the distributor first, and `add_test` of a closed one returns without a word. So a test that a reporter adds as it records a result has no result, and the run passes. Before #61388 the distributor stayed open while a queue had a test. Minitest adds every test before the shutdown.

```mermaid
sequenceDiagram
  autonumber
  participant P as parent process<br/>Parallelization#35;shutdown
  participant S as DRb server thread<br/>Server, in the parent
  participant W as worker process<br/>work_from_queue
  P->>P: Server#35;shutdown: @distributor.close,<br/>then a blocking waitpid2
  W->>S: @queue.record(reporter, result)
  S->>S: reporter.record(result) adds a test
  rect rgb(255, 225, 225)
    S->>S: add_test: return if @closed
    Note over P,W: ✗ the test has no result
  end
```

## Replays

The replays have the shutdown before #61388, which polled: it swept the dead workers, waited in a first loop until no test was pending, closed the distributor, and waited in a second loop until no worker was active. In both loops the parent ran `reap_dead_workers` and slept 0.1 second, again and again. `DrainEnds` says that it leaves the first loop, `WaitEnds` the second.

```mermaid
stateDiagram-v2
  direction LR
  state "sweep" as sweep
  state "first loop of Server shutdown" as drain
  state "wait_for_active_workers" as wait
  state "blocking reap_worker(pid)" as join
  state "record_worker_errors" as done
  [*] --> sweep: Parallelization shutdown
  sweep --> drain: reap_worker(pid, WNOHANG),<br/>remove_dead_workers
  drain --> wait: no test is pending, or @worker_died:<br/>@distributor.close
  wait --> join: active_workers? is false,<br/>the tests of @in_flight are failed
  join --> done: every worker process has ended:<br/>report_failed_exit
  done --> [*]
```

### #61388: one blocking wait in place of the polling

[#61388](https://github.com/rails/rails/pull/61388), merged as `18d78f77bdf5`, is no fix of a finding. It made the shutdown shorter, since the polling added up to 0.2 seconds to a run, and with the polling went most of what the fixes below had added to the parent: the sweep, the first loop, `pending?`, `reap_dead_workers` and `@worker_died`.

- **The parent** has one wait. `Server#shutdown` closes the distributor at once, takes the pids of `@worker_pids` once, and waits for each in turn in a blocking `waitpid2`, which returns however the worker ended. Workers still run what is left in a closed queue, also one that first asks after the close.
- **A worker that stops early** reports the exception in its `rescue`, before its teardown, and then calls `stop_worker` like any other.

Neither holds without the other. With the old first loop that `stop_worker` is the hang of `before_60363` again (`reports_first_polls`), and without the report the run passes without the tests (`early_stop_no_report`).

A worker that stops early, whose queue has `t2`:

```mermaid
sequenceDiagram
  autonumber
  participant P as parent process<br/>Parallelization#35;shutdown
  participant S as DRb server thread<br/>Server, in the parent
  participant W as worker w2<br/>Worker#35;start
  W->>W: an exception leaves after_fork or a test
  alt before #35;61388
    W->>W: ensure: run_cleanup
    W->>S: report_cleanup_error(stopped_early), no stop_worker
    W-->>P: the process ends with a status of zero
    P->>P: while @distributor.pending? && !@worker_died:<br/>reap_dead_workers, sleep 0.1, again and again
    P->>P: reap_dead_workers finds the pid of w2:<br/>@worker_died = true, sleep 0.1, @distributor.close
    P->>P: wait_for_active_workers:<br/>reap_dead_workers, sleep 0.1, until no worker is active
  else since #35;61388
    P->>P: Server#35;shutdown: @distributor.close,<br/>pids = @worker_pids.values
    P->>P: reap_worker: Process.waitpid2(pid) blocks
    W->>S: rescue Exception => error:<br/>report_cleanup_error(error)
    W->>S: ensure: run_cleanup, @queue.stop_worker(@id)
    W-->>P: the process ends with a status of zero:<br/>waitpid2 returns
    P->>P: remove_dead_workers(pids)
  end
  P->>P: record_worker_errors: the early stop fails the run
```

What the fixes below rely on is still there: the registration at the fork (#60331) gives the parent every pid to wait for, the exit status (#60323) says that a worker died, and the errors are recorded after every worker has ended (#59730). Without the registration, or with a wait that skips the workers, `NoLateResult` is violated in `crash`.

`blocking_shutdown_test.rb` runs the shutdown with a worker killed at each step, a late start, early stops whose teardown or report fails too, and an `Interrupt` of the parent, without and with work stealing. Its 33 tests pass on `18d78f77bdf5`. On its first parent, `52d1c6260896`, the four named "#61388:" fail: the [three above](#what-61388-documents), and one that is better since, as an early stop is reported even when the worker dies in its teardown.

### A worker that dies during the shutdown leaves it waiting forever

`before_57052`: the queues are empty and closed, and `wait_for_active_workers` waits until every worker has called `stop_worker`. A worker that died never does. Only the sweep at the start of `Parallelization#shutdown` looked for dead workers, so one that died after it was waited for forever.

**Fix.** [#57053](https://github.com/rails/rails/pull/57053), merged as `09967838046c`, reaps in the loop. It fixes the issue [#57052](https://github.com/rails/rails/issues/57052), whose number the configuration has.

`before_57052`, with every result recorded and both workers idle:

```mermaid
sequenceDiagram
  autonumber
  participant P as parent process<br/>Parallelization#35;shutdown
  participant S as DRb server thread<br/>Server, in the parent
  participant W as workers w1 and w2<br/>work_from_queue
  P->>P: Process.waitpid(pid, Process::WNOHANG)<br/>for each pid: no worker is dead
  W->>S: @queue.record(reporter, result):<br/>the last results
  W->>W: w2 dies, idle
  P->>P: Server#35;shutdown: @distributor.pending? is false,<br/>@distributor.close
  W->>W: w1 dies before its pop returns nil
  alt before #35;57053
    rect rgb(255, 225, 225)
      P->>P: wait_for_active_workers: active_workers? is true,<br/>sleep 0.1, again and again
      Note over P,W: ✗ WaitEnds: no stop_worker will come
    end
  else since #35;57053
    P->>P: reap_dead_workers: Process.waitpid(pid, Process::WNOHANG)<br/>returns both pids
    P->>P: remove_dead_workers: @active_workers.delete(worker_id),<br/>@worker_pids.delete(worker_id)
    P->>P: active_workers? is false: the loop ends
  end
```

### A teardown that raises leaves the run passing

`before_59730`: `parallelize_teardown` raises in a worker. `run_cleanup` and `stop_worker` were two lines of one `ensure`, so the worker ended before `stop_worker` and reported nothing. The server reaped it, and the run was reported as passed.

The model finds this only because `TeardownRaises` says so. There is no interleaving in it, and the configuration is here to guard the fix, not as something the model found.

**Fix.** [#59730](https://github.com/rails/rails/pull/59730) reports what the teardown raises with `report_worker_error`, and records the errors after the blocking `waitpid` of every worker.

`before_59730`, and the same teardown since the fix:

```mermaid
sequenceDiagram
  autonumber
  participant P as parent process<br/>Parallelization#35;shutdown
  participant S as DRb server thread<br/>Server, in the parent
  participant W as worker process<br/>Worker#35;start
  W->>S: @queue.pop(@number) returns nil
  W->>W: ensure: run_cleanup,<br/>a parallelize_teardown hook raises
  alt before #35;59730
    W->>W: the ensure ends there: no @queue.stop_worker(@id),<br/>the process ends with the exception
    P->>P: reap_dead_workers, remove_dead_workers:<br/>the worker is no longer active
    P->>P: Process.waitpid(pid) for each pid
    rect rgb(255, 225, 225)
      P->>P: Parallelization#35;shutdown returns
      Note over P,W: ✗ Accounted: every test has passed,<br/>and nothing says the teardown raised
    end
  else since #35;59730
    W->>S: rescue => error, report_cleanup_error(error):<br/>@worker_errors << [worker_number, error]
    W->>S: ensure: @queue.stop_worker(@id)
    P->>P: wait_for_active_workers ends,<br/>Process.waitpid(pid) for each pid
    P->>P: record_worker_errors: a failed result<br/>named parallelize_teardown
  end
```

`records_early` shows what that order was for. Before #60331 a worker that had not called `start_worker` yet was not active, so the server could find no active worker while that worker had still to run its teardown. Errors recorded at that point missed the one it reported later. With #60331 the worker is active from its fork, and the model finds no trace for the early order.

`records_early`, with work stealing and `w2` that starts late:

```mermaid
sequenceDiagram
  autonumber
  participant P as parent process<br/>Server#35;shutdown
  participant S as DRb server thread<br/>Server, in the parent
  participant W1 as worker w1
  participant W2 as worker w2<br/>Worker#35;start
  W1->>S: @queue.start_worker, then every test:<br/>its own and, by steal, the one of w2
  P->>P: @distributor.pending? is false,<br/>@distributor.close
  W1->>S: run_cleanup, @queue.stop_worker(@id)
  P->>P: wait_for_active_workers: active_workers? is false,<br/>w2 has not called start_worker
  P->>P: record_worker_errors, at the end of Server#35;shutdown:<br/>@worker_errors is empty
  W2->>S: @queue.start_worker(@id, Process.pid),<br/>@queue.pop(@number) returns nil
  W2->>W2: run_cleanup: a parallelize_teardown hook raises
  W2->>S: report_cleanup_error(error):<br/>@worker_errors << [worker_number, error]
  W2->>S: @queue.stop_worker(@id), the process ends<br/>with a status of zero
  rect rgb(255, 225, 225)
    P->>P: reap_worker(pid) for each pid,<br/>Parallelization#35;shutdown returns
    Note over P,W2: ✗ Accounted: the error of w2<br/>is in @worker_errors, and never recorded
  end
```

### The shutdown waits forever for the tests of a worker that died

`before_60320`: the first loop of `Server#shutdown` waited until the queues were empty, and did not look for dead workers; #57053 added that to the second loop only. A worker that died while its own queue still had a test left the shutdown waiting forever.

With work stealing another worker takes those tests, and the wait was forever only once every worker was dead.

**Fix.** [#60320](https://github.com/rails/rails/pull/60320) reaps in the first loop too, and ends it once a worker has died. The distributor is closed, and the living workers still take what is left in their own queues, or in every queue with work stealing.

`before_60320`. In the trace both workers die; the diagram keeps `w1`, whose queue has `t1` and `t3`:

```mermaid
sequenceDiagram
  autonumber
  participant P as parent process<br/>Parallelization#35;shutdown
  participant S as DRb server thread<br/>Server#35;start_worker
  participant W1 as worker w1<br/>Worker#35;start
  W1->>S: @queue.start_worker(@id, Process.pid)
  P->>P: Process.waitpid(pid, Process::WNOHANG) is nil for w1,<br/>remove_dead_workers has nothing to remove
  W1->>W1: the process dies
  S->>S: @active_workers[worker_id] = true,<br/>@worker_pids[worker_id] = worker_pid
  alt before #35;60320
    rect rgb(255, 225, 225)
      P->>P: Server#35;shutdown: while @distributor.pending?,<br/>sleep 0.1, again and again
      Note over P,W1: ✗ DrainEnds: nobody takes t1 and t3
    end
  else since #35;60320
    P->>P: while @distributor.pending? && !@worker_died:<br/>reap_dead_workers finds the pid of w1
    P->>P: remove_dead_workers: @active_workers.delete,<br/>@worker_pids.delete, @worker_died = true
    P->>P: the loop ends: @distributor.close,<br/>wait_for_active_workers
  end
```

Both configurations leave out a worker that dies before `start_worker`, which #60320 did not cover (`before_60331`). `dead_worker_pending_test.rb` replays it.

### A worker that fails in its teardown without a `StandardError` left the run passing

`before_60323`: #59730 reports what `parallelize_teardown` raises with `rescue => error`, which is a `StandardError`. A failed assertion in the hook (`Minitest::Assertion`), a `NotImplementedError` or any other exception goes past it: the worker calls `stop_worker` and exits with that exception. A worker process can also die while it is idle or in its teardown, by `exit!` or a kill. Nothing looked at the exit status of a worker, so the run was reported as passed.

A worker that died while it ran a test was accounted for, since that test is failed as not reported. One that died between two tests was not. Since #60320 the shutdown ends there instead of waiting forever, so the run passed without the tests left in its queue.

In the trace `w1` starts and dies while idle, the sweep reaps it and the first loop ends, and `w2` dies before `start_worker`: the shutdown ends with no result and no error.

**Fix.** [#60323](https://github.com/rails/rails/pull/60323) reaps every worker through `Server#reap_worker`, which keeps its exit status: in the sweep at the start of `Parallelization#shutdown`, in `reap_dead_workers` and in the blocking `waitpid` at the end. After that last one it reports each non-zero status as a teardown error, which `record_worker_errors` of #59730 records as a failed `parallelize_teardown` result.

`before_60323`, and the same deaths since the fix:

```mermaid
sequenceDiagram
  autonumber
  participant P as parent process<br/>Parallelization#35;shutdown
  participant S as DRb server thread<br/>Server, in the parent
  participant W1 as worker w1
  participant W2 as worker w2
  W1->>S: @queue.start_worker(@id, Process.pid)
  W1->>W1: the process dies, idle
  alt before #35;60323
    P->>P: Process.waitpid(pid, Process::WNOHANG) returns w1:<br/>its exit status is dropped
    P->>P: remove_dead_workers: @worker_died = true.<br/>Server#35;shutdown: no wait, no active worker
    W2->>W2: the process dies before start_worker
    P->>P: Process.waitpid(pid) returns w2
    rect rgb(255, 225, 225)
      P->>P: record_worker_errors: @worker_errors is empty
      Note over P,W2: ✗ Accounted: no result, no error,<br/>the run passes
    end
  else since #35;60323
    P->>P: reap_worker(pid, Process::WNOHANG) returns w1:<br/>@worker_exit_statuses[pid] = result.last
    W2->>W2: the process dies before start_worker
    P->>P: reap_worker(pid) returns w2:<br/>@worker_exit_statuses[pid] = result.last
    P->>P: report_failed_exit for each: report_worker_error,<br/>worker exited unexpectedly
    P->>P: record_worker_errors: the run fails
  end
```

The model checked that as a design before. There a kept status fails the run as it is kept, which comes to the same at the end of the shutdown, where `Accounted` is checked.

Since #61388 `wait_for_active_workers` reaps every worker the server has a pid for, and the end of `Parallelization#shutdown` those that had called `stop_worker`, both through `Server#reap_worker`.

`exit_status_at_join` shows why the status is kept wherever a worker is reaped. Looking at it only at the blocking `waitpid` at the end missed the workers the sweep and `reap_dead_workers` had already reaped: their `waitpid` raises `ECHILD` there, and the status is gone.

An `exit(0)` in a teardown hook still passes, as accepted in rails/rails: it ends the worker as one that succeeded. The model has it where it hides an early stop (`exit_in_teardown`).

`teardown_silent_test.rb` replays three cases, a failed assertion, a `NotImplementedError` and an `exit!` in the hook. Each fails the run on `da433622f540`, and passed on `a086b0e5cda8`, the parent of the fix.

### A worker that dies before `start_worker` left the shutdown waiting forever

`before_60331`: #60320 ends the first loop of `Server#shutdown` once `remove_dead_workers` has removed a dead worker. It removed only workers that had called `start_worker`, the first DRb call a worker makes after the fork. A worker that died before that was reaped by the sweep at the start of `Parallelization#shutdown` and forgotten: `@worker_died` stayed false, and the loop waited forever for the tests in its queue.

In the trace `w1` dies before `start_worker`, `w2` starts and runs its own test, and `t1` and `t3` wait in the queue of `w1`. With work stealing it took every worker dying that way.

`before_60331_late`: since #60320 the first loop could end while a queue still had tests for a worker that had not called `start_worker` yet. In the trace `w1` starts and dies, the sweep finds it, and the loop ends. With no active worker left, the server fails the tests in flight, and `Parallelization#shutdown` goes on to its blocking `waitpid`. Only then does `w2` start and take its test from the closed queue. A result it recorded still reached the reporter, but if `w2` died in the test, nothing failed that test; since #60323 its exit status failed the run.

**Fix.** [#60331](https://github.com/rails/rails/pull/60331) has `Parallelization#start` register each worker with the pid `fork` returns, so the server knows the worker from its fork, and it drops `@active_workers`. With it `w2` is active from its fork, so the server waits for it and fails its test as not reported.

`before_60331`, and the same deaths since the fix:

```mermaid
sequenceDiagram
  autonumber
  participant P as parent process<br/>Parallelization#35;start, #35;shutdown
  participant W as workers w1 and w2<br/>Worker#35;start
  P->>W: Worker#35;start: fork, twice
  W->>W: both processes die before<br/>@queue.start_worker(@id, Process.pid)
  alt before #35;60331
    P->>P: reap_worker(pid, Process::WNOHANG) returns both
    P->>P: remove_dead_workers: @worker_pids.key(dead_pid)<br/>is nil, @worker_died stays false
    rect rgb(255, 225, 225)
      P->>P: while @distributor.pending? && !@worker_died:<br/>reap_dead_workers finds no pid, sleep 0.1
      Note over P,W: ✗ DrainEnds: nobody takes t1, t2 and t3
    end
  else since #35;60331
    P->>P: Parallelization#35;start, after each fork:<br/>@queue_server.start_worker(worker.id, pid)
    P->>P: reap_worker(pid, Process::WNOHANG) returns both
    P->>P: remove_dead_workers: @worker_pids.delete(worker_id),<br/>@worker_died = true
    P->>P: Server#35;shutdown: the first loop does not wait,<br/>@distributor.close
  end
```

`before_60331_late`, and the same late worker since the fix, when it dies in its test:

```mermaid
sequenceDiagram
  autonumber
  participant P as parent process<br/>Parallelization#35;shutdown
  participant S as DRb server thread<br/>Server, in the parent
  participant W1 as worker w1
  participant W2 as worker w2<br/>Worker#35;start
  W1->>S: @queue.start_worker(@id, Process.pid)
  W1->>W1: the process dies
  P->>P: reap_worker(pid, Process::WNOHANG) returns w1,<br/>remove_dead_workers: @worker_died = true
  P->>P: Server#35;shutdown: the first loop does not wait,<br/>@distributor.close
  alt before #35;60331
    P->>P: active_workers? is false: @in_flight is empty,<br/>no test is failed
    P->>P: reap_worker(pid) waits for w2
    W2->>S: @queue.start_worker(@id, Process.pid)
    rect rgb(255, 225, 225)
      W2->>S: @queue.pop(@number): t2,<br/>from its closed queue
      Note over P,W2: ✗ NoLateResult: if w2 dies in t2,<br/>nothing fails t2
    end
  else since #35;60331
    P->>P: active_workers? is true: @worker_pids has<br/>the pid of w2 from its fork
    W2->>S: @queue.start_worker(@id, Process.pid),<br/>@queue.pop(@number): t2
    W2->>W2: the process dies in t2
    P->>P: reap_dead_workers removes w2, the loop ends:<br/>t2 of @in_flight is failed, result not reported
  end
```

`unregistered_worker_test.rb` replays the three: a kill before `start_worker` without and with work stealing, and a worker that waits before `start_worker` and dies in its test. It fails on `170f00632f82`, the first parent of the merge: there the first two wait forever, and the test of the late worker has no result.

**Why one map.** The model had checked registering at fork as a design, in one step with the fork. In Ruby `Parallelization#start` registers a worker after `fork` has returned, while the worker runs: the worker may have called `start_worker` or `stop_worker`, or died, before the parent's write. The model now has that write as its own step, `Register`, which may come after any step of the worker.

With two maps that order hung the polling shutdown, as the review of #60331 found:

- **`two_maps`:** the parent has forked `w2` and not registered it yet when an `Interrupt` sends both workers to their `ensure`. The server runs the `stop_worker` of `w2` and has deleted it from `@active_workers`, not yet from `@worker_pids`. The parent then registers `w2` in both maps, and the server finishes `stop_worker`: `w2` is active and has no pid. `reap_dead_workers` looks at the pids of `@worker_pids`, so nothing ever removes it, and `wait_for_active_workers` waits forever.
- **`two_maps_crash`:** the same without an early stop. `w2` sends `start_worker` and dies, and the server runs that call between the two deletes of `remove_dead_workers` for it. The call writes both maps, the second delete takes the pid away, and `w2` is again active with no pid.

`two_maps`, for `w2`. `Server#stop_worker` and `Server#start_worker` are the ones of before #60331, with two writes each:

```mermaid
sequenceDiagram
  autonumber
  participant P as parent process<br/>Parallelization#35;start, #35;shutdown
  participant S as DRb server thread<br/>Server#35;stop_worker
  participant W2 as worker w2<br/>Worker#35;start
  P->>W2: Worker#35;start: fork
  W2->>S: rescue Interrupt: @queue.interrupt.<br/>ensure: run_cleanup, @queue.stop_worker(@id)
  S->>S: @active_workers.delete(worker_id)
  P->>P: @queue_server.start_worker(worker.id, pid):<br/>@active_workers[worker_id] = true
  P->>P: @worker_pids[worker_id] = worker_pid
  S->>S: @worker_pids.delete(worker_id)
  W2->>W2: the process ends
  rect rgb(255, 225, 225)
    P->>P: wait_for_active_workers: active_workers? is true,<br/>reap_dead_workers reads @worker_pids.values
    Note over P,W2: ✗ ShutdownEnds: w2 is in @active_workers<br/>and has no pid, nothing removes it
  end
```

`two_maps_crash`, for `w2`:

```mermaid
sequenceDiagram
  autonumber
  participant P as parent process<br/>Parallelization#35;start, #35;shutdown
  participant S as DRb server thread<br/>Server#35;start_worker
  participant W2 as worker w2<br/>Worker#35;start
  P->>W2: Worker#35;start: fork
  P->>P: @queue_server.start_worker(worker.id, pid):<br/>@active_workers[worker_id] = true
  W2->>S: @queue.start_worker(@id, Process.pid)
  P->>P: @worker_pids[worker_id] = worker_pid
  W2->>W2: the process dies
  P->>P: reap_worker(pid, Process::WNOHANG) returns w2.<br/>remove_dead_workers: @active_workers.delete(worker_id)
  S->>S: @active_workers[worker_id] = true,<br/>@worker_pids[worker_id] = worker_pid
  P->>P: remove_dead_workers: @worker_pids.delete(worker_id),<br/>@worker_died = true
  rect rgb(255, 225, 225)
    P->>P: wait_for_active_workers: active_workers? is true,<br/>reap_dead_workers reads @worker_pids.values
    Note over P,W2: ✗ ShutdownEnds: w2 is in @active_workers<br/>and has no pid, nothing removes it
  end
```

Before #60331 that order did no harm, since a worker the reap could find had been through `start_worker` already.

With the single map of #60331 every order of the two writes leaves the worker either without a pid, or with the pid of a process that has exited or is about to. `registers_after_stop` shows that the second case is reached: the parent registers `w1` after the server ran its `stop_worker`, and the server has an active worker that will never call `stop_worker` again. `interrupt` and `interrupt_stealing` check that it does no harm: the worker's process ends, the `waitpid2` for its pid returns, and the shutdown ends with every dead worker accounted for. That is the case `server_test.rb` of #60331 tests on the server alone.

`registers_after_stop`, and what the shutdown then does with `w1`:

```mermaid
sequenceDiagram
  autonumber
  participant P as parent process<br/>Parallelization#35;start, #35;shutdown
  participant S as DRb server thread<br/>Server#35;stop_worker
  participant W1 as worker w1<br/>Worker#35;start
  P->>W1: Worker#35;start: fork
  W1->>S: rescue Interrupt: @queue.interrupt.<br/>ensure: run_cleanup, @queue.stop_worker(@id)
  S->>S: @worker_pids.delete(worker_id):<br/>there is nothing to delete yet
  rect rgb(255, 225, 225)
    P->>P: @queue_server.start_worker(worker.id, pid):<br/>@worker_pids[worker_id] = worker_pid
    Note over P,W1: ✗ NeverActiveAfterStop: w1 is active<br/>and will not call stop_worker again
  end
  W1-->>P: the process ends
  P->>P: wait_for_active_workers: @worker_pids.values has w1,<br/>Process.waitpid2(pid) returns at once
  P->>P: remove_dead_workers: @worker_pids.delete(worker_id),<br/>the shutdown goes on
```

A worker that stopped but whose process never ends would be waited for forever; before #60331 it was only at the blocking `waitpid` at the end. The model leaves out a worker that hangs.

### A worker that stops early left the shutdown waiting forever

**`before_60363`: a hook that raises.** `Worker#start` rescues a `StandardError` of the `parallelize_setup` hooks and adds it to every result of that worker. An exception that is neither a `StandardError` nor an `Interrupt` goes past it: a `LoadError`, a `NotImplementedError` or a failed assertion (`Minitest::Assertion`). Before #60363 the worker ran its `ensure`, called `stop_worker` and exited with that exception. To the server it stopped; it did not die. `@worker_died` stayed false, and the first loop of `Server#shutdown` waited forever for the tests in that worker's queue.

In the trace one worker raises in its hook, stops and exits, and the test in its queue waits. The other worker runs its tests and stays idle. The Ruby test has one such worker too. With work stealing it took every worker raising that way. An `exit` in the hook hung the shutdown the same way.

It was not new in #60331: before it the server forgot the worker the same way. With #60331 the shutdown ended when the parent happened to register the worker after its `stop_worker`, since the reap then found the pid; the usual order is the other one.

**Any exception that leaves `work_from_queue`.** The hook is one case of something wider. `Worker#start` rescued an `Interrupt` around `work_from_queue`, and nothing else. Any other exception that left it did what the `LoadError` of the hook did: the worker ran its teardown, called `stop_worker` and exited, the server knew of no worker that died, and the first loop waited forever for the tests left in the queue of that worker.

Minitest passes `NoMemoryError`, `SignalException` and `SystemExit` through, so an `exit` in a test, a `SIGTERM` sent to a worker and a `NoMemoryError` in a test all do it, and so does an exception of `Server#record` or `Server#pop`, such as a reporter that raises. With work stealing it took every worker leaving that way. `rescues_setup_early` has that hang without the fix, since that design changes only the hook.

**`before_60363_silent`: the run passes without the tests.** When the shutdown did end after an `exit` in a hook, because the parent registered the worker after its `stop_worker` and reaped it as a dead one, the run passed without the tests of that worker: the status was zero, and nothing was in flight. It is the `exit(0)` that #60323 accepted for a teardown hook, but here tests were skipped. A fix for the hang makes this the usual outcome unless it also reports the early stop, which is why `stop_any` is not enough.

`before_60363_silent`, for `w2`. Since #60363 the worker rescues the `SystemExit` and reports it, as in the diagram above:

```mermaid
sequenceDiagram
  autonumber
  participant P as parent process<br/>Parallelization#35;start, #35;shutdown
  participant S as DRb server thread<br/>Server, in the parent
  participant W2 as worker w2<br/>Worker#35;start
  P->>W2: Worker#35;start: fork
  W2->>S: @queue.start_worker(@id, Process.pid)
  W2->>W2: after_fork: a hook calls exit
  W2->>S: ensure: run_cleanup, @queue.stop_worker(@id):<br/>@worker_pids.delete(worker_id)
  P->>P: @queue_server.start_worker(worker.id, pid):<br/>@worker_pids[worker_id] = worker_pid
  W2-->>P: the process ends with a status of zero
  P->>P: reap_worker(pid, Process::WNOHANG) returns w2,<br/>remove_dead_workers: @worker_died = true
  P->>P: Server#35;shutdown: the first loop does not wait,<br/>@distributor.close, @in_flight is empty
  rect rgb(255, 225, 225)
    P->>P: report_failed_exit: status.success?,<br/>record_worker_errors: @worker_errors is empty
    Note over P,W2: ✗ NoSilentSkip: t2 has no result,<br/>and the run passes
  end
```

**Fix.** [#60363](https://github.com/rails/rails/pull/60363) rescues every exception but an `Interrupt` around the loop of `Worker#start`. In the `ensure`, after the teardown, a worker that stopped early reported the exception with `report_cleanup_error` and did not call `stop_worker`. The server still had its pid and reaped it as a worker that died, which ended the first loop (#60320, #60331), and `record_worker_errors` records the report as a failed result (#59730). #61388 kept the `rescue` and the report, which now comes before the teardown, and dropped the special case for `stop_worker`, which no loop needs any more.

`before_60363`, for `w2`, whose queue has `t2`, and the same hook since the fix:

```mermaid
sequenceDiagram
  autonumber
  participant P as parent process<br/>Parallelization#35;shutdown
  participant S as DRb server thread<br/>Server, in the parent
  participant W2 as worker w2<br/>Worker#35;start
  W2->>S: @queue.start_worker(@id, Process.pid)
  W2->>W2: after_fork raises a LoadError,<br/>which rescue => @setup_exception lets through
  alt before #35;60363
    W2->>S: ensure: run_cleanup, @queue.stop_worker(@id):<br/>@worker_pids.delete(worker_id)
    W2-->>P: the process ends with the LoadError
    P->>P: reap_worker(pid, Process::WNOHANG) returns w2,<br/>remove_dead_workers: @worker_pids.key(dead_pid) is nil
    rect rgb(255, 225, 225)
      P->>P: while @distributor.pending? && !@worker_died:<br/>reap_dead_workers, sleep 0.1, again and again
      Note over P,W2: ✗ DrainEnds: nobody takes t2
    end
  else since #35;60363
    W2->>W2: rescue Exception => stopped_early.<br/>ensure: run_cleanup
    W2->>S: report_cleanup_error(stopped_early):<br/>@worker_errors << [worker_number, error]
    W2-->>P: no stop_worker: the process ends<br/>with a status of zero
    P->>P: reap_worker(pid, Process::WNOHANG) returns w2,<br/>remove_dead_workers: @worker_died = true
    P->>P: the first loop does not wait. At the end,<br/>record_worker_errors: a failed result
  end
```

It is `reports_no_stop`, the smallest of the designs below, with one change: the exception is rescued, not raised again. The process ends with a status of zero and the exception fails the run once (`early_stop_once`), where the design had it a second time as "worker exited unexpectedly" (`stop_reports_no_stop_twice`).

With a status of zero the report is the only thing that says the worker left. What the model checks of it, on current main:

- **The report is recorded** (`EarlyReported`, `EarlyTold`). `report_worker_error` is a DRb call the worker waits for, so the process ends with a status of zero only once the server has written the error, and `record_worker_errors` runs after the blocking `waitpid` of every worker. A report the server runs after `record_worker_errors` is lost, and the model has it: it is one whose worker died after sending it, or one that raised in the worker, and both end the process with a non-zero status, which #60323 keeps.
- **A report that raises fails the run by the exit status** (`early_stop_report_fails`). `report_cleanup_error` tries twice, the second time with a `RuntimeError`. When both raise, the exception leaves the `rescue` and ends the process with a non-zero status, unless a teardown [calls `exit`](#a-report-that-raises-and-a-teardown-that-calls-exit). It leans on #60323 there: without it nothing would fail the run. In the trace of `early_stop_no_exit_status` both workers leave `work_from_queue`, the report of each raises, they exit with that exception, and the shutdown ends with no result and no error.
- **With work stealing** a worker that stopped early may have recorded no result, and no other worker either. `record_worker_errors` then has no reporter and raises, which the model has as a failed run like any other. A living worker may take the tests of the one that stopped, and the run fails all the same (`EarlyFails`), so no run passes with a test that has no result (`NoSilentSkip`).
- **An `Interrupt` keeps its own path**: its `rescue` comes first, nothing is reported, and the worker calls `stop_worker` (`early_stop_interrupt`).

`after_fork_raises_test.rb` and `early_stop_test.rb` replay it: a `LoadError` in a hook without and with work stealing, an `exit` and a `SIGTERM` in a test, a reporter that raises in `record`, every worker leaving with work stealing, and a report that raises. In each the shutdown ends, the exception is reported once as a failed result of that worker, or raised when there is no reporter, and the workers exit with a status of zero, or of one when the report raised. They fail on `a157e4977455`, the first parent of the merge, where the shutdown waits forever.

**What this check leaves out,** beyond the list at the end:

- an exception in the `rescue Interrupt` clause, when `@queue.interrupt` fails, which is not an early stop to #60363 either, so the worker calls `stop_worker` with the queues open;
- a second exception or a signal while the worker reports or is in its `ensure`, other than what a teardown hook raises and a death of the process;
- a `report_worker_error` that raises the first time and returns the second, which the model has as one that returns; and one that hangs;
- the server writing the error and the answer never reaching a worker that then exits with a status of zero, which DRb does not do, since a lost answer raises;
- `at_exit` handlers of the worker, which run after its `ensure` and may change its exit status;
- `@worker_errors` as a list, where the model has a set, so a worker that reports two errors is one entry;
- the reporter, where the model only says that the run fails, be it by a failed result or by the `RuntimeError` of `record_worker_errors` without a reporter.

## The designs #60363 was chosen from

Five designs for the two hangs of `before_60363` were checked before the fix was written. #60363 took `reports_no_stop` and rescues the exception where the design raised it again. The others are not in rails/rails. All of them are about the first loop of the polling shutdown, which #61388 removed.

Each new Ruby step is its own action: the DRb call a worker sends, each write of the server thread that runs it, and each reap. The report of an early stop is a call of its own after the one for a teardown error, and the server may run it after the worker has died.

What the model says about each:

- **`rescues_setup` fixes the hook and nothing else.** The exception becomes a failure of every result of that worker, as a `StandardError` is today, which is the best report of the three for a hook. The hang of an exception that leaves `work_from_queue` stays (`rescues_setup_early`), and with work stealing the worker may record nothing (`rescues_setup_silent_stealing`). Rescuing `SystemExit` also turns an `exit` in a hook into failed tests.
- **`stop_inactive` does not fix it** without work stealing: one living worker keeps the loop waiting.
- **`stop_any` ends the shutdown and loses the report.** It needs no change in the worker: a `stop_worker` the first loop sees is always an early one (`StopsEarlyOrClosed`), and one after the loop sets a flag nobody reads any more. But an early stop with a status of zero then passes the run without its tests.
- **The three `reports` designs hold in every order of their steps**, so the order of the two writes in `stop_worker` does not matter. What they need is the report *before* the worker is gone from `@worker_pids`, which `record_worker_errors` after the blocking `waitpid` of #59730 gives for free.
- **`reports_no_stop` is the smallest**, and the one recommended to the rails project, as it was then, with `raise` in the `rescue`. It changes `Worker#start` alone and adds no state to the server. It leans on what #60320, #60323 and #60331 built: a worker registered from its fork that exits without `stop_worker` is reaped as a dead one, in the first loop or the second.

```ruby
          rescue Interrupt
            @queue.interrupt
          rescue Exception => stopped_early
            raise
          ensure
            set_process_title("(stopping)")

            begin
              run_cleanup
            rescue => error
              report_cleanup_error(error)
            ensure
              if stopped_early
                # The server would wait forever for the tests left in the
                # queue of a worker that stopped. Report why, and let the
                # server find this worker as one that died.
                report_cleanup_error(stopped_early)
              else
                @queue.stop_worker(@id)
              end
            end
          end
```

In Ruby, on `922c7b9d65e5` with each design applied:

- `after_fork_raises_test.rb` and the three hangs of `early_stop_test.rb`, as they were then, no longer time out with `stop_any`, `reports` and `reports_no_stop`. With `rescues_setup` the first no longer does and the second still does.
- The other three Ruby tests here and `parallelization_test.rb`, `server_test.rb`, `test_distributor_test.rb` and `thread_pool_executor_test.rb` of rails/rails pass with all four.
- With `reports_no_stop` a `LoadError` in a hook is reported twice, as the exception and as the exit status of the worker; an `exit` once, as `SystemExit`.

What the checks of the designs left out, beyond what the check of the fix does: an exception between the `fork` and `start_worker`, or raised by `start_worker` itself, which the model has in one step with the hook; and a `report_worker_error` that fails twice, which the model had as a worker that dies there.

One test of rails/rails fails about once in 60 runs with and without the designs: "shutdown runs the tests of living workers when another worker dies with work stealing" expects worker 0 to die, and worker 1 dies when it steals `test_dies` first. A hook that delays worker 0 makes it fail every time.

## Not modelled

- an `Interrupt` in the parent, in `Parallelization#start` between a fork and its registration, or, without `ParentFaults`, in the shutdown; one in a worker's report or teardown; and one while a worker waits for the answer of a DRb call: a worker takes its next step only once the server has run its `start_worker` or `stop_worker`;
- a DRb call other than `report_worker_error` that fails (a result that cannot be marshalled, a connection that is lost, a `start_worker` or `stop_worker` that never reaches the server), beyond the exception it raises in the worker, which is an early stop;
- a `fork` that raises;
- tests that arrive while workers run, or [during the shutdown](#a-test-added-while-the-shutdown-waits): every test is queued before the first step here, and the shutdown starts once `Parallelization#start` has returned;
- what one worker sees of another's process, such as [a hook that waits for it to be gone](#a-hook-that-waits-for-the-process-of-a-killed-worker);
- what `record_worker_errors` does in a run in which no result was recorded, where it has no reporter and raises: the model has such a run as one that fails;
- the parent's own teardown hooks and `DRb.stop_service`;
- the thread executor, which has no server and no registration;
- a worker that hangs without dying: the shutdown waits for it forever;
- child processes of a worker, and its `at_exit` handlers;
- a distributor of the application's own, whose `close` may drop what is queued.
