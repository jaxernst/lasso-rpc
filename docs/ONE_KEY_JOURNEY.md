# One key, from an empty folder

This walks through the first run with one provider key, and says which steps a test covers and
which still need a real key. [One-line provider setup](CONFIGURATION.md#one-line-provider-setup)
has the rules.

`LASSO_PROVIDERS` is not in v0.16.2 or earlier. Until a release has it, build the image from a
checkout that does with `docker build -t lasso:one-key .`.

## Steps

In an empty folder, copy in `deployment/compose.release.yml` as `compose.yml`, then write `.env`
and start:

```sh
(umask 077; cat > .env <<ENV
SECRET_KEY_BASE=$(openssl rand -hex 64)
RELEASE_COOKIE=$(openssl rand -hex 32)
LASSO_IMAGE=lasso:one-key
LASSO_PROVIDERS=alchemy://YOUR_KEY
ENV
)
docker compose up -d --wait
```

List the chains the key set up. Keys are printed as `<redacted>`:

```sh
docker compose exec lasso /app/bin/lasso check-config --expand
```

Then send a read that has to reach the provider. `eth_chainId` won't do: Lasso answers it itself,
so it succeeds with a wrong key.

```sh
curl -s 'http://localhost:4000/rpc/base?include_meta=body' -H 'content-type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"eth_getBalance","params":["0x0000000000000000000000000000000000000001","latest"]}'
```

The reply's `lasso_meta.selected_provider` names `alchemy`. Chains you haven't read from stay
asleep and send nothing. After changing the line, run
`docker compose up -d --force-recreate --wait`: a reload keeps the old one.

## Wide log reads

An `eth_getLogs` range wider than the account allows ends with error `-32005` and
`data.action: "reduce_block_range"`. Lasso doesn't cut the range up: ask for smaller ranges. The
split read that would do it (`log_ranges: split`) is not on this branch.

## What is tested

`test/integration/one_key_journey_test.exs` runs these over HTTP with a made-up key and a fake
provider on 127.0.0.1:

```sh
mix test test/integration/one_key_journey_test.exs --include integration
```

- The key sets up every chain in the provider's row, and `check-config` output doesn't show it.
- No chain calls the provider before it is used, `eth_chainId` included; a read on `base` then
  calls only Base's network.
- A balance read on each chain reaches that chain's own network with the key.
- An over-wide log range is refused with no `result`.

It doesn't show that a real key is entitled to any chain, what limits a plan has or how the
provider words its refusals, that the provider's addresses are right, that WebSockets work with
the key, or that the Docker steps above work from an empty folder.
