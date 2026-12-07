# Lasso RPC

Lasso routes EVM JSON-RPC across execution nodes, RPC providers and private relays: it chooses an upstream for each request, governs attempts and failover, and keeps subscriptions continuous across upstream loss. People adopt this repository by reading it, so keep it small and keep its claims checkable.

## Where things are

- `lib/lasso_core/`: pure decisions. The compiler tracer (`tools/core_purity.ex`) rejects I/O, ETS, clocks, processes, logging and telemetry in core code. Clocks arrive as integers. Core code uses plain maps, tagged tuples, records and `:lists` with static callbacks; the tracer rejects `Enum`, structs and protocols there, and its error says what to use instead.
- `lib/lasso/`: the shell. It owns processes, sockets, ETS and time, and carries out the core's decisions.
- `CONTEXT.md`: the domain vocabulary. Use its terms; "attempt" and "admission" mean different things.
- `docs/ARCHITECTURE.md`: how the shipped code works. `docs/DESIGN.md`: the target design, with the three laws, the four domains, the Engine's commands and events, and the host extension points. A change to any of these edits the file that holds it in the same pull request with a short paragraph saying why.

## Check your work

Run `scripts/check` before you push. CI runs `scripts/check --full`, which adds the integration, database and Anvil tests. A failing step names what to fix.

Follow the [Uphill rules](.agents/uphill/rules.md): @.agents/uphill/rules.md

`npx --yes uphill@0.0.13 --compare HEAD --compact` shows what your change made worse. Mutation sweeps run on demand, not in `scripts/check`.

## Tests

Pure decisions are tested as data: vectors over the core's inputs and outputs. Shell behavior is tested through Lasso's surfaces (HTTP, WebSocket, telemetry), not by reaching into internal state. A test that passes when the behavior breaks, or fails when only internals change, gets fixed or deleted. Add a test only when it guards behavior a reader could break.

## Writing code

- Prefer the change that removes code. Before adding a retry, timeout, flag, coordinator or abstraction, ask whether the protocol requires it or a simpler shape removes the need. Raise a frozen-seam change or a judgment call in the pull request instead of guessing.
- Finish what you start. If you cannot, say so in the pull request and leave a handoff, not a "for now" path.
- Comments describe what the code does and why, never how it changed or which ticket asked for it.
- Run `mix format`.

## Pull requests

State the problem you measured, what the change does, and what it deleted (or why nothing could be). Claim only what the change ships. This repository is public: name no private systems, customers or competitors, and give no time estimates.
