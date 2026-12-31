# Lasso RPC

Lasso routes EVM JSON-RPC across execution nodes, RPC providers and private relays: it chooses an upstream for each request, governs attempts and failover, and keeps subscriptions continuous across upstream loss. People adopt this repository by reading it, so keep it small, public-safe and verifiable.

## Where things are

- `lasso_core/lib/lasso_core/`: pure decisions. The compiler tracer (`lasso_core/tools/core_purity.ex`) rejects I/O, ETS, clocks, processes, logging and telemetry in core code. Clocks arrive as integers. Core code uses plain maps, tagged tuples, records and `:lists` with static callbacks; the tracer rejects `Enum`, structs and protocols there, and its error says what to use instead.
- `lasso_shared/lib/lasso/`: shell modules that call nothing in the router or `lasso_core`, so another application can take them alone.
- `lib/lasso/`: the shell. It owns processes, sockets, ETS and time, and carries out the core's decisions.
- `CONTEXT.md`: the domain vocabulary. Use its terms; "attempt" and "admission" mean different things.
- `docs/ARCHITECTURE.md`: how the shipped code works. `docs/DESIGN.md`: the target design, with the three laws, the four domains, the Engine's commands and events, and the host extension points. A change to any of these edits the file that holds it in the same pull request with a short paragraph saying why.

## Check your work

Run `scripts/check` before you push. CI runs the parts of `scripts/check --full` as parallel jobs, adding the full suite, the integration, database and Anvil tests and the harness. A failing step names what to fix.

Follow the [Uphill rules](.agents/uphill/rules.md): @.agents/uphill/rules.md

`npx --yes uphill@0.0.13 --compare HEAD --compact` shows what your change made worse. Mutation sweeps run on demand, not in `scripts/check`.

## Design and tests

- **Simplify by subtraction. The best requirement is no requirement.** Prefer the change that removes code. Before adding a retry, timeout, flag, coordinator or abstraction, name the request, the observed failure or the protocol rule that needs it. Cut the rest, starting with the requirement itself.
- **Test through the seam.** Pure decisions are tested as data, as vectors over inputs and outputs. Shell behavior is tested through Lasso's surfaces (HTTP, WebSocket, telemetry), never internal state. A test that passes when behavior breaks, or fails when only internals change, gets fixed or deleted.
- **Act with high agency inside the seams.** Internal shapes can change freely as long as the laws, frozen seams and surfaces hold. Raise a frozen-seam change or a judgment call in the pull request instead of guessing.
