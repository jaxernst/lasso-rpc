# Pure request core

The request path is a pure core that decides and a thin OTP shell that performs. One request
is walked by `Lasso.RPC.RequestRunner`, which drives the Engine:

```elixir
LassoCore.Engine.step(state, event, now_us, now_ms) :: {state, commands}
```

The runner carries out each command against the request's candidates and feeds the outcome
back as the next event, until the Engine finishes. The state is plain data. Between Engine
steps, the runner may call `Engine.book/4` for a reserved send. It adds the same amount to both
deadlines, up to the scheduled wait or the remaining room under the caller's ceiling, whichever
is smaller. An earlier ceiling adds no time. Missing-block recovery may shorten the deadlines.
The Engine and the rules the shell calls live in
`lib/lasso_core/`: request preparation, analysis and method kinds, eligibility and ranking,
budgets and the breaker's transitions, an attempt's reply and report, error classification,
missing-block recovery, the stale hedge and its claim, transaction confirmation and the ending.

A core module reads no clock, process, table, configuration or randomness; every live value
reaches it as an argument or an observation. `tools/core_purity.ex` enforces that at compile
time, as a tracer and again over the compiled modules, and a violation fails the build.
`test/lasso_core/purity_test.exs` plants each kind of violation and checks the build refuses
it.

Behaviour on the request path matches what it was before the split, except for the approved
entries in [Intentional rulings](../rulings/README.md).

## Vectors

`test/lasso_core/vectors/` holds input and result vectors for the core's functions. A file's
first term names its module; every later term is `{Function, Args, Result}`, where
`Result` is `{ok, Value}` or `{raise, Class, Reason}`. A file's comment header says where its
results came from:

- A `_main` file holds results from main, computed by following the decisions as they were
  written inline in the shell before the split.
- Most other files are branch regression vectors with outer parity to main. They hold the
  calls the shell made into this core on generated inputs, kept only from cases whose outcome
  at Lasso's surfaces equals main's. Their results are this core's own, so they pin the core
  against regressions but are not results from main.
- `classify_bounded_rule` and `engine_book` are written from a documented rule where main has
  no equivalent, and their headers say which.

`test/lasso_core/vectors_test.exs` calls each function on each input and compares the result
exactly. It runs with the ordinary suite:

```bash
mix test test/lasso_core
```

## Mutation pass

`scripts/mutation/mutate.exs` mutates one core module at a time (comparisons, logic and
negations, integer and arithmetic offsets, literals, and deleted and swapped clauses), runs the core tests and vectors against each mutant, and
reports the mutants nothing kills. Run it after changing a core module:

```bash
MIX_ENV=test mix run --no-start scripts/mutation/mutate.exs lib/lasso_core/rank.ex \
  --expect scripts/mutation/rank.tsv --timeout 5000
```

- `--expect FILE` compares the survivors with the module's list in `scripts/mutation/`, where
  each surviving mutant has its id and the reason no test can kill it, usually that the
  mutant is equivalent. The run fails when a mutant survives that the list does not name, or
  when the list names one that is now killed or no longer exists. Ids hash the edit's place in
  the source, so changing a module can retire or rename entries; review the list then.
- `--timeout MS` bounds each test, so a mutant that loops fails quickly instead of holding the
  run.
- `--inventory` lists the mutants without running them, and `--only ID,ID` runs just those.

A module without a list in `scripts/mutation/` has every mutant killed. The pass is a tool to
run by hand; it is not part of `mix test` or CI.

## Run recorder

`LASSO_DIFF_TRACE=FILE` with the harness suite records what each test's clients received,
what its upstreams were sent, and its metric writes and logs, through
`test/support/differential/recorder.ex`.
