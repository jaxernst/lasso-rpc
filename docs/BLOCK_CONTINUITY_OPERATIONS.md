# Operating block regression protection

Use `head_policy: local` for protection with automatic peer sharing. It requires
no publication database. Use `head_policy: global` only when you need a durable
floor across every admitted serving instance and accept its coordination costs.
See [Block regression protection](BLOCK_CONTINUITY.md) for the affected
JSON-RPC methods and guarantees.

## Protection with automatic peer recovery

Set `head_policy: local` in each chain's file profile to enable protection with
automatic progress sharing across connected peers.
Local routing needs no PostgreSQL publication database. Each application retains
its accepted floor in memory; connected BEAM peers exchange height hints in the
background. Those hints prefer suitable providers without blocking requests or
removing valid fallback providers.

A worker restart retains application-owned state. A complete application restart,
node switch, partition or loss of all copies can lose continuity. Recovery has no
promised time or block-gap bound, and the total profile/chain inventory affects
propagation. Qualify actual provider capacity: a protected latest-block request
still fails
when every eligible provider is unavailable. If your application also reads
state at a chosen hash, qualify selector support and retained state for those
methods separately.

If this installation previously enrolled Global scopes, complete the coordinated
disable procedure below before changing their contract. Retain its journal and
member configuration so old durable history continues to be reconciled.

## Strict fleet coordination

`global` mode stores the monotonic floor, selected block and admitted instance
boots in PostgreSQL. Serving requests read local ETS grants. Runtime publication writes, operator commands and profile changes announce committed journal snapshots over PubSub; background reconciliation recovers missed messages, on every progress tick while the node manages a scope and every `reconcile_interval_ms` (by default the same tick) while it manages none.
PostgreSQL is required when enabling global continuity. Ordinary Core routing
requires no database.

Peers apply revision and boot checks before installing committed snapshots, then
progress the cutover locally. Every serving boot still closes before its durable
acknowledgment; a rejected acknowledgment retries from a newer received revision
or waits for reconciliation. Cached work can progress through a failed inventory
read, but writes still require PostgreSQL and only successful reconciliation
completes cold bootstrap. `Operator` commands, scope creation and fleet
configuration pushes announce each commit, so every runtime installs it without
waiting for an inventory; a change announced while an inventory is running
reruns the inventory as soon as it finishes. Reconciliation remains the fallback
for a write nothing announced, such as a direct `Postgres.command/2` from
another tool. A stalled inventory read can delay that fallback, so operators must verify
that the requested state has reached every serving instance.

Committed snapshots and invalidations use separate topics. Older runtimes receive
invalidations, while current runtimes recover older peers' writes through periodic
reconciliation during rolling replacement. Snapshot transport uses the existing
journal state and scope bounds. This changes neither the public continuity contract
nor the one-second request wait; geographic availability still needs qualification
on the intended serving fleet.

Read the [request behavior](BLOCK_CONTINUITY.md) before enabling Global mode.
Global mode can return an availability error to preserve continuity. It does not choose one
block automatically for unrelated state calls.

The remaining procedures apply to Global mode.

## Install the journal

Use one durable PostgreSQL database shared by every serving instance. Use the
same journal throughout the lifetime of each protected file-profile identity.
Start with `head_policy: off` while installing and validating infrastructure.

Provide these environment variables through your deployment's secret store:

```text
LASSO_BLOCK_PUBLICATION_DATABASE_URL=<PostgreSQL connection URL>
LASSO_BLOCK_PUBLICATION_MEMBERS=iad-1,sjc-1
LASSO_NODE_ID=iad-1
```

Each process needs a stable, unique `LASSO_NODE_ID`; the member list names
**every instance accepting protected traffic**, including multiple instances in
one region. All instances use the same initial member list. On the SJC instance,
set `LASSO_NODE_ID=sjc-1`. A replacement process receives a new boot identity.
Unknown or unfenced replacement boots cannot serve protected block choices.

A host can join under a member name other than its node ID with
`config :lasso, :block_publication, member: "iad"`, for example a region name
that outlives machine replacement. Run one publishing process per such name.
Fence and remove commands take this member name, not the node ID. A runtime
whose member is missing from a scope's durable roster logs an error once for
that scope and cannot join it.

Run migrations once using the new artifact and the database environment:

```sh
# Source checkout
mix lasso.block_publication.migrate

# Built release (also usable with a container exec/one-off command)
bin/lasso eval 'Lasso.BlockPublication.Storage.migrate()'
```

This command opens no RPC ingress. Repeating it applies only pending migrations.
It creates the journal and capacity ledger; ordinary installations need neither
the command nor a PostgreSQL server. The first migration does not import a local
instance's volatile floor. During enrollment, each live instance contributes its
accepted local floor; a previously stopped local-only service has no durable
cross-restart guarantee to recover.

The journal requires acknowledged transactions to survive database failover.
Retain the database, backups and schema along with the service's identity. A
point-in-time restore before an acknowledged floor cannot safely resume that
same contract. Stop protected ingress and reconcile the highest retained floor
before recovery; do not reset rows to fix an availability incident.

## Enable and verify

In the desired profile's YAML chain, configure:

```yaml
chains:
  ethereum:
    chain_id: 1
    block_time_ms: 12000
    head_policy: global
    # Keep this profile's configured providers and other chain settings.
```

Distribute/reload the file on every enrolled instance. First enrollment happens
in the background; a successful config load is not proof that a grant is ready.
Verify that your providers can serve protected latest-block requests within the
freshness limit. If your application also reads state at a selected block hash,
separately verify selector support and availability of that state.

Request `eth_getBlockByNumber` with `["latest", false]` and
`?include_meta=headers` through each instance's real ingress. Check the same
profile/chain, `head_policy.policy=global`, `scope=profile_chain_fleet`, number,
hash and serving instance. Decode the base64url `x-lasso-meta` header. If your
application also reads several values at one block, test
[Read at one block](READ_AT_ONE_BLOCK.md) through multiple instances.
Missing metadata means evidence is incomplete, not that a different block was
selected. An HTTP batch header holds one context per entry while it fits the
header limit; body mode carries them all.

In a release console:

```elixir
Lasso.BlockPublication.Operator.capacity()
Lasso.BlockPublication.Operator.status()
Lasso.BlockPublication.Gate.read({"public", 1})
```

A fresh grant permits local number/header responses even if a provider later
lags. Advancement waits until every admitted serving boot prepares the same
block and closes its prior grant. A disconnected instance can therefore stall
advancement; the retained block expires after `max(60_000, 4 * block_time_ms)`.
Publication changes can wait up to one second inside the RPC's existing deadline.
Already hash-pinned state reads do not wait for publication.

The initial operating limit is four active profile/chain scopes per journal,
1,024 retained scopes and 32 MiB of reserved state. A rejected enrollment does
not change an existing floor or reservation. These conservative limits bound
background work; they are not a high-throughput or broad-fleet certification.
Each runtime permits at most four provider-probe tasks and four independent
closure-acknowledgment tasks, with at most one closure task per scope. Gates
close locally before those acknowledgment writes start. The coordinator and its
task supervisor restart together, stopping old tasks before replacement work.
Measure your provider costs, publication age and request error rate before
expanding rollout. Do not remove the capacity constraints as a rollout shortcut.

## Changing or disabling the policy

A YAML value cannot override an existing durable grant or reset its floor.
For an enrolled scope, disabling requires both the desired file configuration
and a durable operation:

1. Set `head_policy: off` on every instance and reload. Existing grants still
   govern while the durable policy is active.
2. Run `Lasso.BlockPublication.Operator.disable({"public", 1})` in a release
   console. Wait for the journal's `phase` to become `disabled` and confirm
   each serving gate is `:unmanaged`. Until every admitted boot closes or is
   fenced, protected block choices may return an error.
3. Keep the journal and member configuration. An instance retaining YAML
   `global` fails closed after durable disable until its file is updated.

To reenable, restore the file's `global` value on every instance, then run
`Lasso.BlockPublication.Postgres.configure({"public", 1}, "global", 12_000)`.
This uses the configured roster, updates the age bound, reenables the scope and
retains its floor. `Operator.enable/1` reenables without changing that bound.
Verify each ingress again. Calls made while off were outside the guarantee.

Do not delete or rename a protected file profile before coordinated disable.
A new slug is a new service identity and does not inherit its former floor.
Removing the journal environment after enrollment bypasses its recovery; keep
that configuration even when every current YAML setting is off.

## Replace or remove an instance

A normal application shutdown permanently closes local gates and writes boot
fences before replacement. Check that it completed. If replacing an older
binary without this hook, first call
`Lasso.BlockPublication.Operator.quiesce_local()` on that running instance.
This operation cannot be undone within the same boot.

A crash or unavailable journal may prevent the shutdown fence. Stop the old
process or exclude it from **all** protected ingress before recording:

```elixir
Lasso.BlockPublication.Operator.record_external_fence(
  {"public", 1}, "iad-1", "EXACT_OLD_BOOT", "Evidence that this boot cannot serve"
)
```

Apply it to every retained scope bound to that boot, including disabled history.
A timeout or missed heartbeat is not proof that the old boot stopped serving.
Never automatically fence based only on reachability.

To add an instance, use `Operator.add_member(key, member)` for each relevant
scope before sending it protected traffic. To remove one, quiesce/fence its boot,
then use `Operator.remove_fenced_member(key, member)`. Reenabling a disabled
scope with `Postgres.configure(key, "global", block_time_ms)` replaces its roster
with the configured one in the same step. Members that stay keep their boots,
and the scope keeps its floor and fencing history. It refuses with
`member_requires_fence` while a member it would drop is still bound to a boot,
so fence that boot first. `Operator.enable/1` keeps the durable roster, and the
runtime never changes one. Keep environment rosters aligned with the durable
roster before creating scopes. Never route around an admission error through
an unenrolled binary.

## Recovery and rollback checks

Connection loss leaves existing fresh grants usable and prevents unsafe new
publication. Recovery reconciles the retained floor and boots before admitting
replacement processes. Once a grant expires, new block choices fail until fresh
publication resumes. Normal state requests retain their selectors and ordinary
provider retry budgets.

Before release, exercise journal interruption, worker restart, graceful and
unfenced process replacement, and disable/re-enable. Include hash-pinned state
reads if your application uses them.
The repository CI runs PostgreSQL-backed three-BEAM tests and an Anvil/viem/SEL
workflow with an actual branch replacement. It preserves correlated HTTP evidence.
These tests do not certify your database provider's infrastructure failover.

For rollback, coordinate disable and verify it before deploying a binary that
cannot read this journal or honor its gates. Preserve journal tables and rows.
An ordinary routing health check does not prove the continuity policy is active.

Journal reconciliation runs in at most one supervised background task per runtime.
A slow inventory read therefore cannot block committed notifications or closure
ACKs. The first successful inventory still gates cold bootstrap. Inventory results
use the same revision check as notifications, so an older reply cannot reopen a
closed gate or replace a newer published block. Failed reads keep cached work
progressing; they never create a grant.
