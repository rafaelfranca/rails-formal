# rails-formal

Formal models of concurrent designs in [Ruby on Rails](https://github.com/rails/rails), checked with the [TLA+](https://lamport.azurewebsites.net/tla/tla.html) model checker TLC.

This is an experiment. A model describes a design, not the Ruby code, so a passing model says nothing about Rails unless the model matches the code. Two rules keep them together:

- every model lists the Ruby methods its actions stand for;
- a finding counts only once a Ruby test reproduces it on the real code.

[PROPOSAL.md](PROPOSAL.md) is the case for keeping such models next to Rails.

## Models

Each model is pinned to a rails/rails commit, and its directory has a README with the action map, the properties, every configuration, the findings and what the model leaves out.

Each of those READMEs has diagrams of the Ruby the model stands for: the threads and the locks, the main call flow, the trace of every finding, and the call flow before and after every fix. [Diagrams](#diagrams) says how to read and check them.

| Model | Rails code | Pinned to |
|---|---|---|
| [`active_record/pinned_lease`](active_record/pinned_lease/README.md) | the lease and pin protocol of `ConnectionPool`, as transactional system tests use it | `013d2ee8719` |
| [`active_record/pool`](active_record/pool/README.md) | checkout, checkin, the reaper and the group operations of `ConnectionPool` | `0d690b5060c6` |
| [`active_record/adapter`](active_record/adapter/README.md) | queries, `verify!` and `reconnect!` of `AbstractAdapter`, with the `TransactionManager` and lazy transactional fixtures | `f45ac39814e` |
| [`active_record/interrupt`](active_record/interrupt/README.md) | abandoned queries, the server's backends and interrupt masks in the adapter, its locks and the cache pool, and `abandon_connection` | `7e7389cdaaad` (server), `ca1c06298ac` (masks), `ab05a255bf9` (`abandon_connection`) |
| [`active_record/load_async`](active_record/load_async/README.md) | a query scheduled with `load_async`: `QueryIntent`, the executor thread and the reader, including the first fixture `BEGIN` | `f45ac39814e` |
| [`active_support/parallelization`](active_support/parallelization/README.md) | the shutdown of the process executor of parallel tests | `e98e4d81f5f6` |
| [`action_cable/pubsub`](action_cable/pubsub/README.md) | the Redis, PostgreSQL and async subscription adapters, and the confirmation of a stream | `6b44454ea38` |
| [`action_cable/client`](action_cable/client/README.md) | the subscriptions of the JavaScript client, and the commands of one connection on the server | `bf2834b342d` |

## Findings

A fixed finding stays in its model as a replay: a `before_*` configuration turns the fix off, and TLC finds the bug again. An open finding has a configuration that is expected to fail.

| Model | Fixed and replayed | Open |
|---|---|---|
| `pinned_lease` | [#60182](https://github.com/rails/rails/pull/60182), [#60924](https://github.com/rails/rails/pull/60924) | a unit of work in flight at unpin keeps a connection another thread can check out: #60924 narrows it and does not close it. New with #60924: a borrower whose lease was cleared can check out the next test's pinned connection, and `ActiveRecord::Base.connection` can return `nil` (Ruby only) |
| `pool` | [#60249](https://github.com/rails/rails/pull/60249), [#60256](https://github.com/rails/rails/pull/60256), [#60257](https://github.com/rails/rails/pull/60257), [#60258](https://github.com/rails/rails/pull/60258), [#60259](https://github.com/rails/rails/pull/60259), [#60262](https://github.com/rails/rails/pull/60262), [#60263](https://github.com/rails/rails/pull/60263), [#60268](https://github.com/rails/rails/pull/60268), [#58490](https://github.com/rails/rails/pull/58490), [#59172](https://github.com/rails/rails/pull/59172), [#60610](https://github.com/rails/rails/pull/60610), [#60612](https://github.com/rails/rails/pull/60612), [#60621](https://github.com/rails/rails/pull/60621), and three earlier commits | the same unpin in flight; an abandoned fiber keeps its connection; a checkout that was connecting when the pool is discarded; a checkout waiting for a connection under maintenance |
| `adapter` | [#59567](https://github.com/rails/rails/pull/59567), [#60298](https://github.com/rails/rails/pull/60298), [#60301](https://github.com/rails/rails/pull/60301), [#60312](https://github.com/rails/rails/pull/60312), [#60315](https://github.com/rails/rails/pull/60315), [#60319](https://github.com/rails/rails/pull/60319), [#60330](https://github.com/rails/rails/pull/60330), [#60349](https://github.com/rails/rails/pull/60349), [#60351](https://github.com/rails/rails/pull/60351), [#60593](https://github.com/rails/rails/pull/60593), [#60597](https://github.com/rails/rails/pull/60597), and from the interrupt model [#60105](https://github.com/rails/rails/pull/60105), [#60562](https://github.com/rails/rails/pull/60562), [#60564](https://github.com/rails/rails/pull/60564), and [#60608](https://github.com/rails/rails/pull/60608) with [#60625](https://github.com/rails/rails/pull/60625), and [#60658](https://github.com/rails/rails/pull/60658), [#60673](https://github.com/rails/rails/pull/60673) and [#60655](https://github.com/rails/rails/pull/60655) | nothing |
| `interrupt` | [#60105](https://github.com/rails/rails/pull/60105), with the three changes it merged with, [#60545](https://github.com/rails/rails/pull/60545), [#60561](https://github.com/rails/rails/pull/60561), [#60562](https://github.com/rails/rails/pull/60562), [#60564](https://github.com/rails/rails/pull/60564), [#60594](https://github.com/rails/rails/pull/60594), [#60598](https://github.com/rails/rails/pull/60598), and from the adapter model [#60597](https://github.com/rails/rails/pull/60597), [#59172](https://github.com/rails/rails/pull/59172), [#60644](https://github.com/rails/rails/pull/60644), [#60654](https://github.com/rails/rails/pull/60654), [#60674](https://github.com/rails/rails/pull/60674), [#59822](https://github.com/rails/rails/pull/59822)'s `ensure` and [#60738](https://github.com/rails/rails/pull/60738) | each reconnect leaves the abandoned statement running on the server; the wait inside a transaction; in `abandon_connection`, an interrupt at the `ensure`'s write, which only a line hook delivers |
| `load_async` | [#60600](https://github.com/rails/rails/pull/60600), [#60648](https://github.com/rails/rails/pull/60648), [#60652](https://github.com/rails/rails/pull/60652), [#60650](https://github.com/rails/rails/pull/60650), [#60672](https://github.com/rails/rails/pull/60672) | the reader still uses the executor's connection for warnings |
| `parallelization` | [#57053](https://github.com/rails/rails/pull/57053), [#59730](https://github.com/rails/rails/pull/59730), [#60320](https://github.com/rails/rails/pull/60320), [#60323](https://github.com/rails/rails/pull/60323), [#60331](https://github.com/rails/rails/pull/60331), [#60363](https://github.com/rails/rails/pull/60363) | with work stealing, a worker whose setup raised may record no result; the tests left in a dead worker's queue get no result |
| `pubsub` | [#59751](https://github.com/rails/rails/pull/59751), [#59969](https://github.com/rails/rails/pull/59969), [#59023](https://github.com/rails/rails/pull/59023), [#59043](https://github.com/rails/rails/pull/59043), [#60422](https://github.com/rails/rails/pull/60422), [#60441](https://github.com/rails/rails/pull/60441), [#60442](https://github.com/rails/rails/pull/60442), [#60450](https://github.com/rails/rails/pull/60450), [#60472](https://github.com/rails/rails/pull/60472), [#60480](https://github.com/rails/rails/pull/60480) | nothing |
| `client` | [#58698](https://github.com/rails/rails/pull/58698), [#59371](https://github.com/rails/rails/pull/59371), [#60631](https://github.com/rails/rails/pull/60631), [#60649](https://github.com/rails/rails/pull/60649), [#60633](https://github.com/rails/rails/pull/60633), [#60671](https://github.com/rails/rails/pull/60671), [#60688](https://github.com/rails/rails/pull/60688) | nothing |

[#60689](https://github.com/rails/rails/pull/60689) and [#60742](https://github.com/rails/rails/pull/60742) are fixed and replayed in Ruby only; their PostgreSQL teardown sequences need no interleaving.

## Diagrams

The diagrams are [Mermaid](https://mermaid.js.org), which GitHub renders, and they are of the Ruby, with its names, so that a finding can be reviewed without reading TLA+.

- **The code of a model** is a flowchart of the threads and the locks each takes, a sequence diagram of the main call flow, and a state diagram of what the properties talk about.
- **A finding** is a sequence diagram of its trace. A participant is a thread, or what it talks to. A note says which locks a thread holds from there on. The step that breaks the property is in red, with the name of the property after a ✗.
- **A fix** is the same scenario before and after it: two diagrams, or one with an `alt` block when the two share most of their steps.

`bin/diagrams` renders every diagram of the READMEs with [mermaid-cli](https://github.com/mermaid-js/mermaid-cli) and fails if one does not parse:

```sh
nix shell nixpkgs#mermaid-cli -c bin/diagrams
OUT=/tmp/diagrams nix shell nixpkgs#mermaid-cli -c bin/diagrams action_cable/pubsub/README.md
```

The second keeps the images in `OUT`.

## Running the checks

`tlc` is expected on `PATH`. With Nix:

```sh
nix shell nixpkgs#tlaplus -c bin/check
```

`bin/check` runs the configurations and compares the outcome (pass, or the property that is violated) with the expected one. Configurations of more than a million states are checked once and left out of it; each model's README lists them with their results.

Set `TLC_BIN` to use another TLC-compatible command, or a `tlc` you built yourself. With [manyan](https://github.com/soasme/manyan) it is much faster, and it is the everyday check:

```sh
TLC_BIN=manyan bin/check
```

TLC stays the reference: confirm a finding with it before it counts.

`bin/check` with paths runs only the configurations of the models in them, e.g. `bin/check active_record/pool` or `bin/check action_cable`.

Each configuration prints the seconds it took, and the run ends with the ten slowest.

Every run goes through `bin/tlc <dir> <module> <config>`, which `bin/check` and `bin/trace` use too: 4 workers and at most 6G of memory, enforced with `systemd-run` where it exists, and a run over the cap stops with `out of memory`. Set `RF_WORKERS` and `RF_MEM` for a larger run, e.g. `RF_MEM=12G RF_WORKERS=8 bin/tlc active_record/pool Pool wide`.

`bin/trace <dir> <module> <config>` prints the trace of one configuration, each state as its difference from the one before:

```sh
bin/trace active_record/pool Pool before_60249
```

## Running the Ruby tests

The Ruby tests next to each model run against the real Rails code, at the commit the model is pinned to, or at the parent of a fix to see its replay fail.

- The test of a **fixed** finding asserts the fixed behaviour: it fails on the parent commit of the fix, and passes on the commit the model is pinned to.
- The test of an **open** finding says in its header what it asserts. Those of the pool, of `load_async` (`reader_touches_test.rb`) and of parallel tests assert the hazard, so they pass while it exists. Those of `active_record/interrupt` assert what should hold, so they fail while it exists.

The adapter also has a [Ruby-only PostgreSQL replay of #60689](active_record/adapter/README.md#a-timezone-change-before-fixture-teardown-60689). It fails with the decoder fix reverted on lazy fixtures (#60684), not on the eager first parent of #60689. A separate [configuration subscriber test](active_record/adapter/README.md#boundary-a-write-from-a-subscriber-of-configuration-sql) documents a boundary and still fails.

The interrupt model has a [Ruby-only PostgreSQL replay of #60742](active_record/interrupt/README.md#60742-postgresqls-reset-after-abandon_connection-kept-the-abandoned-transactions), `reset!` after `abandon_connection`. It fails on the first parent of the merge and passes on the merge.

### In a rails/rails checkout

Each test's header says how: copy it into the framework's test directory and use `bin/test`, with Rails' bundle.

### In place

The tests also run from this repository, with Ruby 3.4 and a few gems instead of Rails' bundle. Stand-ins for Rails' test helpers do what Rails' own setup does that these tests rely on, and nothing more:

- `active_record/cases/helper.rb` stands in for `activerecord/test/cases/helper.rb`: a SQLite database in a temporary directory, the global async executor on the pools as `ARTest.connect` sets it, `Thread.abort_on_exception`, and `ActiveRecord::TestCase` with transactional tests.
- `active_support/parallelization/abstract_unit.rb` stands in for `activesupport/test/abstract_unit.rb`, which the tests there `require_relative`.
- The Action Cable tests use Rails' own `actioncable/test/test_helper.rb`, which needs no bundle.
- The tests of `action_cable/client` that end in `.mjs` are JavaScript, and need Node alone: `RAILS=$RAILS node --test action_cable/client/`.

Install the gems once:

```sh
gem install minitest minitest-mock sqlite3 i18n tzinfo concurrent-ruby connection_pool base64 drb bigdecimal \
  json psych logger securerandom uri ractor-dispatch timeout nio4r websocket-driver zeitwerk puma rack \
  redis redis-client rake
```

Then, with rails/rails checked out at the commit to test in `$RAILS`, run a test from its framework's directory there, with these directories on the load path:

```sh
RF=$PWD # this repository
cd $RAILS/activerecord && ruby -I $RF/active_record -I lib -I ../activemodel/lib -I ../activesupport/lib -I ../railties/lib $RF/active_record/pool/stranded_waiter_test.rb
cd $RAILS/activesupport && ruby -I lib -I ../railties/lib $RF/active_support/parallelization/early_stop_test.rb
cd $RAILS/actioncable && ruby -I test -I lib -I ../actionpack/lib -I ../activemodel/lib -I ../activesupport/lib -I ../railties/lib $RF/action_cable/pubsub/listener_races_test.rb
```

`railties/lib` holds the Minitest plugin that `active_support/testing/autorun` loads.

Some tests need a server or an application:

| Tests | Need |
|---|---|
| those that read `REDIS_URL`, such as `listener_redis_test.rb` | a Redis server that nothing else uses, for example `REDIS_URL=redis://127.0.0.1:6379/1` |
| those that read `PGDATABASE`: `postgresql_shutdown_test.rb`, `timezone_reconnect_test.rb`, `configure_subscriber_test.rb` and the tests of `active_record/interrupt` (`reset_after_deadline_test.rb` also runs on SQLite without it) | a PostgreSQL server, the `pg` gem and `-I ../activerecord/lib`. They connect with libpq's environment (`PGHOST`, `PGUSER`), for example `PGDATABASE=activerecord_unittest` |
| `live_system_test.rb` and `streaming_across_teardown_test.rb` of `active_record/pinned_lease` | a Rails application, Capybara, a browser and Rails' test models: run them as their headers say |

## Reading a model's README

Every model's README has the same sections, in this order, where it has something to say in them:

- **Findings:** each finding in one line, with its configuration, its fix and its Ruby test.
- **The model:** what one step is, the Ruby each action stands for, and the properties.
- **Configurations:** every configuration, with what it allows and its result, and a list of those checked once and not in `bin/check`. "Holds, 93,100 states" is the number of distinct states TLC visits. "Violated in 15 states" is the length of the trace TLC reports.
- **Open findings** and **Replays:** the trace, the fix and the Ruby test of each.
- **Not modelled:** the interleavings and callers the model leaves out.

Three words recur:

- **Current main** is the commit the model is pinned to.
- **A switch** is a constant of the model that stands for one fix. Its default is the code as it is; a `before_*` configuration sets it to the code before the fix.
- **A design** is a fix that was modelled before it was written, or one a fix was chosen from. Designs that are not in rails/rails are kept as configurations when they show why the merged fix has the shape it has.
