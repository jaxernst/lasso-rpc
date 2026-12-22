# Test Guide

The test suites use ExUnit tags to separate local fixtures from tests requiring
additional services or live providers. Run commands from the repository root.
The executable source of CI requirements is [.github/workflows/ci.yml](../.github/workflows/ci.yml).

## Default suite

Install Elixir 1.18.4, Erlang/OTP 28, and Node.js 22 (the CI versions), then:

```bash
mix deps.get
mix test
```

This excludes `:skip`, `:integration`, `:real_providers`, `:slow`,
`:publication_db`, and `:anvil`. It needs no provider credentials, PostgreSQL,
or Anvil. Tests start a local Phoenix listener on port 4002; do not run two
suites concurrently on that port. Dashboard JavaScript contract tests run through
ExUnit, so Node.js must be on `PATH`.

## Focused mock-provider integration tests

```bash
mix test test/integration/archive_provider_diversity_test.exs --include integration
```

Run the relevant files explicitly when PostgreSQL and Anvil are unavailable.
`--include integration` across the whole tree also selects tests carrying both
`:integration` and `:publication_db` or `:anvil`; the global exclusions do not
remove those tests. Use the full CI setup below for a whole-tree integration run.

## Full CI integration suite

The CI integration job also verifies durable publication recovery. It requires:

- PostgreSQL 16, with a disposable `lasso_publication_test` database.
- Anvil v1.4.4 (Foundry), available as `anvil` on `PATH`.

If you do not already have a disposable PostgreSQL instance, start one with
Docker using a free local port (55432 here):

```bash
docker run --detach --name lasso-publication-test \
  --publish 127.0.0.1:55432:5432 \
  --env POSTGRES_USER=postgres \
  --env POSTGRES_PASSWORD=postgres \
  --env POSTGRES_DB=lasso_publication_test \
  postgres:16

docker exec lasso-publication-test pg_isready -U postgres
```

Wait until `pg_isready` reports that it is accepting connections. Use only a
disposable database: the publication tests create and clear their fixture data.
Set the URL to your local instance, then reproduce the CI commands:

```bash
export LASSO_TEST_PUBLICATION_DATABASE_URL=postgresql://postgres:postgres@127.0.0.1:55432/lasso_publication_test

mix deps.get
anvil --version
mix test --include integration --include publication_db --include anvil
```

The test harness starts its own Anvil processes. No paid provider credentials
are required. To remove the PostgreSQL container created above after testing:

```bash
docker rm --force lasso-publication-test
```

## Live provider and slow tests

```bash
mix test --include integration --include real_providers --include slow
```

These opt-in tests can make real network requests. Check the specific test's
configuration and credentials before running it. It also selects `:integration`
tests that carry `:publication_db` or `:anvil`.

Two wall-clock checks are tagged `:slow` because they measure the host's
scheduler rather than Lasso: the parser latency ceiling and the deadline-wakeup
p95. The same tests' correctness, memory and reduction checks run by default.
Run the timing checks on an idle machine:

```bash
mix test test/lasso/core/transport/upstream_response_test.exs test/lasso/core/request/request_owner_test.exs --include slow
```

## Tags

| Tag | Purpose | Default |
| --- | --- | --- |
| No tag | Unit and local fixture tests | Included |
| `:integration` | Multiple components with local mock providers | Excluded |
| `:publication_db` | PostgreSQL publication recovery | Excluded |
| `:anvil` | Local Ethereum execution fixture | Excluded |
| `:real_providers` | Live upstream RPC requests | Excluded |
| `:slow` | Expensive tests, which may also carry other tags | Excluded |
| `:skip` | Explicitly disabled tests | Excluded |

Use `@moduletag :integration` for a module or `@tag :integration` for one test.
Some tests carry multiple tags. An included tag wins over the default
exclusions, so `--include integration` also runs integration tests tagged
`:publication_db` or `:anvil`.

## Other CI checks

CI separately runs compilation with warnings as errors, formatting, Credo,
Dialyzer, container publication guard tests, and Docker build/boot checks. The
dependency audit (`mix hex.audit`) runs daily and on pull requests that change
`mix.lock`; a failing daily audit opens or comments on a "Dependency audit is
failing" issue, and the next passing run closes it. The main local commands are:

```bash
mix compile --warnings-as-errors
mix format --check-formatted
mix credo --strict
mix dialyzer
mix hex.audit
python3 -m unittest discover -s scripts/distribution -p 'test_*.py'
```

See the workflow for the complete container health-check invocation. Passing
`mix test` alone does not establish that the full CI workflow passed.

## Verification promises

The [verification map](verification/README.md) keeps each promise in
`docs/verification/core/<area>/<feature-id>.md`. Its filename matches the
literal ID declared in the file; the area's README holds shared preconditions.
Tests cite the promises they assert through surfaces with literal ExUnit feature
tags. Update the individual promise files when coverage changes. The checker
rejects missing guards, stale `unguarded` markers and files in the former flat
area layout. Run `node scripts/feature-map.mjs` to check catalogue and tag drift.
