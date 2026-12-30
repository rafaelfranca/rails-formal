---
name: rails-formal
description: "How work is done in rails-formal (TLA+ models of Rails concurrency): replaying a merged Rails fix, checking a fix design in a model, or assessing whether a Rails PR or issue is worth modelling. Use in every rails-formal branch before touching a model, a config, bin/check or a Ruby test."
---

# rails-formal

Read `README.md` first: the models, the rules that keep them close to the Ruby, and how to run the checks, the diagrams and the Ruby tests. Then read the README of the model you work on. Its sections and their order are described under "Reading a model's README"; keep that order when you edit it, and one voice: short paragraphs, tables for counts, no branch history.

The task gives the facts (PRs, merge shas, findings). This file says how the work is done. "The owner" is the owner of this repository.

## Shared rules

**Rails source.** `RAILS_SRC` is a local clone of rails/rails that other work uses too: read only, though fetching into it is fine. Its `origin` may be a stale fork, so check with `git remote -v` which remote is rails/rails and read that one's `main`. For a checkout at another sha, make a shared clone in `/tmp` (`git clone -s`). The merge of a PR is `gh pr view <N> --repo rails/rails --json mergeCommit -q .mergeCommit.oid`, and its first parent is the "before".

Model what Rails merged, which often differs from the PR you or the task remember: read the merged diff against its first parent, and `git diff <old pin> <new pin> -- <framework>/lib` for anything else the model covers.

**Granularity.** One model step per critical section, at Ruby's real granularity. Each of these is a step of its own: every lock block, flag read, executor post, DRb send, condition-variable wait (it releases the lock, and a wakeup can come early, late or spuriously) and every unlocked access. Atomic shortcuts hide races; they did in `SavepointKeepsClean` and `RegistersAtFork`.

- Every user callback or subscriber is its own step. It may call back into the API (create, unsubscribe, write), and its write is followed until the enclosing block commits. #60633 and #60655 were missed because a callback was one step.
- Any change to `handle_interrupt` inside a lock is checked in the interrupt model, with an unmasked caller and inside an enclosing `:never`. A verdict on the lock alone is not a verdict on the mask.
- Every report lists the interleavings and callers the model leaves out. One that touches the PR's own new code is named in the first line of the verdict, not only in the list; #60644 was missed that way.

**Verdicts.** A "not needed" or "safe to drop" verdict names the properties checked and reports every difference seen with and without the change, timing included (as in #60670). For changed state, list every later caller (`reset!`, `checkin`, `verify!`, teardown) as modelled, tested or left out (as in #59822).

**Findings.** A finding counts only with an interleaving. A deterministic bug that the model shows only because it was written into an action is not one. Every finding gets a Ruby test that shows it on the pinned sha. For Action Cable, check the open PRs and issues of rails/rails before calling it new.

**Ruby tests.** `README.md` describes them under "Running the Ruby tests". `.pi/ruby/run <rails sha> <test file>... [minitest options]` runs them in place, with Ruby, the gems, Redis and PostgreSQL from Nix; its header explains it. Set `RAILS_SRC`, or it clones rails/rails itself. A test that needs a part of Rails' real test setup which the stand-in lacks fails in confusing ways, such as a timeout of 5 s instead of an error: fix the stand-in.

**Checks.** `README.md` describes `bin/check`, `bin/tlc` and `bin/trace` under "Running the checks".

- Check only what you touched: `TLC_BIN=manyan nice -n 19 bin/check <model dir>`, for example `active_record/pool`. Several directories, or a parent such as `action_cable`, work too. The landing runs all of it.
- After merging main, run your model's configurations again if the merge touched your model. If it touched only READMEs or other models, run nothing again.
- The reference run with TLC (`nice -n 19 nix shell nixpkgs#tlaplus -c bin/check <model dir>`) is for a new model or a new property, and then only for that model's configurations.
- A configuration of more than about 1M states stays out of `bin/check`. It is listed under "Checked once, not in `bin/check`" in the model's README, with its result and state count. Some of these are core checks of main, so a branch that changes a model runs that model's list again with manyan before it opens its PR, and updates the counts.
- A branch that touches `bin/check` makes sure that every tracked `.cfg` has a `check` line or stands in a "checked once" comment there, that an expected result changes only on purpose, and that the file still ends with `exit $status`. Its report gives the "N of N configurations" count before and after.

**Resources.** The machine is shared with other work.

- Every run goes through `bin/tlc <dir> <module> <config>`, which `bin/check` and `bin/trace` use and which caps memory and workers. Never call `manyan` or `tlc` yourself, nor write your own loop around them. A configuration that is checked once is `TLC_BIN=manyan nice -n 19 bin/tlc active_record/pool Pool wide`; an experiment with a configuration you generate takes an absolute directory (`bin/tlc /tmp/x Pool c`).
- One check at a time, and `nice -n 19` in front of every `bin/check`, `bin/trace` and `bin/tlc`, and of `bin/diagrams` and `.pi/ruby/run` when they run long.
- Keep the state space small (symmetry sets, smaller constants, a narrower configuration) rather than raise the cap. A configuration that needs more than the cap runs only after the owner's yes.
- **No configuration over about 5M states runs without the owner's yes.** Ask the owner yourself, with the expected size and what the run would show. This includes one-off runs and configurations that grow past it during the work; one already listed as checked once may run again under the cap.
- Check the sizes again before the PR opens, and move anything over about 1M states out of `bin/check`.

**Commits.** Authored by the repository's configured user, without trailers. The body is long enough to explain the change and ends with what you ran: "The <model> configurations, N of N as expected with manyan", plus "and with TLC" when it ran. The model's README stays in step with every change of the model: its pin and its findings stand only there. The top-level `README.md` only lists the models and links to them; touch it when a model is added or removed. `PROPOSAL.md` changes only when the owner asks.

**Landing.** Every change goes through a GitHub pull request, and nothing reaches main without the owner's yes to it. A branch that only assesses something ends with its report and opens no PR.

1. Finish first: everything committed, your own checks and the review done. Every commit becomes public and stays in the history, so each says what it changes; no drafts.
2. Push your topic branch under a readable name: `git push origin HEAD:refs/heads/<readable name>`. Never push main, and never by force. The local branch keeps its name.
3. Open the PR: `gh pr create --base main --head <readable name>`. The title says what changes. The description tells a stranger what changed, why, how it was checked, and what is still open or left out. It has the Mermaid diagrams of a finding or a design, which GitHub renders.
4. Ask the owner with a question that links the PR and names its head commit: merge it, or what to change. Don't submit before the yes, which counts only for the commit it named.
5. After any answer, first read the PR's comments and reviews (`gh pr view <n> --comments`) and its line comments (`gh api --paginate repos/{owner}/{repo}/pulls/<n>/comments`). Only the owner's own comments are requests, and an unsettled one counts as "change it". Bring what others say to the owner as information. `gh` posts from the owner's account, so start every comment of yours with "From the branch:" to tell it from the owner's.
6. For changes, add commits to the same branch, push, say on the PR what changed, and ask again.
7. At the yes, submit exactly the PR's head commit. The landing merges it with main, runs the checks and pushes main, and GitHub then shows the PR as merged. The merge commit has the branch's title. The divergence starts with "Pull request #<n>." and adds, in a sentence, how the result differs from the task, if it does.
8. If the landing is refused, fix it, commit, and push to the same PR. Ask again if that changes what the owner read. A mere merge of main without a conflict, or a repeat after a fault of the machine, needs no new yes.
9. Never use GitHub's merge button or `gh pr merge`: there is no GitHub Actions workflow, so that skips the checks.

The landing runs `TLC_BIN=manyan nice -n 19 bin/check`, all of it and for 60 minutes at most, and renders the diagrams of the READMEs with `bin/diagrams`. A check without output for 5 minutes is stopped; the heartbeat in `bin/check` prevents that, so keep it.

**Diagrams.** The owner reviews through the Mermaid diagrams, not the TLA+. `README.md` says under "Diagrams" which ones a model, a finding and a fix have, and how they are drawn. Keep them in step with every change of the model. Every fix design has the call flow before and after the change, in the README and in the report's section for Rails. Participants are Ruby threads and objects, and notes name the lock held. Check that they parse with `nix shell nixpkgs#mermaid-cli -c bin/diagrams <README>`.

**Helpers.** Keep the modelling, the designs and the verdicts for yourself. Mechanical steps may go to a helper in the worker role: sweeps of existing configurations through `bin/check`, ten runs of a Ruby test in a loop, a test on a merge and its first parent, diagrams that don't parse, README tables. Give it the exact commands and the expected results, and read only its summary. One reviewer pass stays.

**Report.** End with a section `## For the rails project` when the people who build the fix in rails/rails need to hear something. It is passed on word for word, so write it to be quoted and to stand alone: the verdict, the trace in a few lines, the path of the Ruby test, the fix design with its diagrams, what the model leaves out, and what you need back.

## Replay a merged fix

1. Compare the merged code with the model's switch for that fix. Same shape: turn it on. Different: model the merged shape, retire the old value, and run one reviewer pass.
2. The switch is on for every configuration that describes current main. The finding's configuration becomes `before_<PR>` (or `before_<PR>_<variant>`) with the switch off, and must still violate; list it with the replays in `bin/check`. Turning a fix on can break an older replay that relied on it being off: pin it off there.
3. Rename configurations named after the PR (`with_<PR>`) to what they check on main, and delete exact duplicates.
4. The finding's Ruby test asserts the fix: it passes on the merge and fails on its first parent. Run it several times on each.
5. Move the pin to the merge, or to the later one when several PRs land together. The commit's subject is "Move the <pool|adapter|parallelization|Action Cable> model to rails/rails <sha>".
6. Keep the replays. If a switch makes the model hard to read, propose in the report to retire its replay; never do it silently.
7. If you hear that another fix for the same model merged while you work, fold it in, unless your final checks have started.

## Check a fix design

1. Model each option as a switch, off by default, at the granularity above, with every caller of the changed code.
2. Each option gets configurations that hold the violated property and every existing one, with and without the race.
3. Show that the check has teeth: a one-off mutation of the design should break it.
4. Apply each option to a clone of Rails (`RAILS_DIR` of `.pi/ruby/run`) and run the finding's test, the tests next to it and Rails' own tests for the code.
5. Report the options with Ruby diff sketches, the results in the model and in Ruby, your pick, and numbered decisions for the owner. Once a design merges, check it again against what merged, not against the PR you checked.

## Assess a Rails PR or issue

Read the code and the model, build nothing, and report: whether the bug needs an interleaving (if not, it is not a model's job), which model it belongs in or whether it needs a new one, the size of the change, a recommended approach, an easier alternative, the risks, and numbered decisions.
