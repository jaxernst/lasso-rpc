# Deployment Guide

## Local Development

### Prerequisites

- **Elixir**: 1.18.4 (CI version)
- **Erlang/OTP**: 28 (CI version)
- **Node.js**: 22 (CI version)

### Setup

```bash
git clone https://github.com/jaxernst/lasso-rpc
cd lasso-rpc
mix deps.get
mix assets.setup
mix assets.build
mix phx.server
```

Available at `http://localhost:4000`. Dashboard at `http://localhost:4000/dashboard`.

The included `public` profile includes free public providers — no API keys required.

### `.env` File

Lasso loads a `.env` file from the project root if present (via Dotenvy). System environment variables take precedence over `.env` values.

```bash
# .env
LASSO_NODE_ID=local-dev
ALCHEMY_API_KEY=your-key-here
```

### Docker

The primary distribution is `ghcr.io/jaxernst/lasso-rpc`, with native Linux AMD64
and ARM64 images. Use the Compose attachment from the release you select. It
requires Docker Compose and OpenSSL for generating local secrets:

```bash
mkdir lasso && cd lasso
curl --fail --location https://github.com/jaxernst/lasso-rpc/releases/download/v0.17.0/compose.yml --output compose.yml
(umask 077; printf 'SECRET_KEY_BASE=%s\nRELEASE_COOKIE=%s\n' "$(openssl rand -hex 64)" "$(openssl rand -hex 32)" > .env)
docker compose up -d --wait
curl --fail http://localhost:4000/api/health
curl --fail http://localhost:4000/rpc/ethereum \
  -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}'
```

Open <http://localhost:4000/dashboard>. Preserve `.env` across restarts and keep it
private; it contains the signing and Erlang distribution secrets. Compose passes
its values into the container, including provider credentials you add. Changing
`.env` requires container recreation with `docker compose up -d --force-recreate
--wait`; reloading YAML does not change a running container's environment.

Compose binds port 4000 to localhost, runs as UID/GID `10001:10001`, and keeps the
root filesystem read-only. `/tmp` is temporary; the named `/data` volume retains
profiles and benchmark history. `docker compose down` retains that volume;
`docker compose down --volumes` deletes it. Set `LASSO_PORT` in `.env` to choose
another local port and `LASSO_NODE_ID` to give the instance a stable identity.

#### Verify or pin the image

Each release attaches `container-release.json`, native verification reports, and
`container-verification.md` with its immutable image digest. Version tags are
never replaced with different contents. For a digest-pinned installation, set
this in `.env`, using the digest from the selected release:

```dotenv
LASSO_IMAGE=ghcr.io/jaxernst/lasso-rpc@sha256:DIGEST
```

Then run `docker compose pull` and `docker compose up -d --wait`. To verify the
signed publication attestation, install the GitHub CLI and run:

```bash
gh attestation verify oci://ghcr.io/jaxernst/lasso-rpc@sha256:DIGEST \
  --repo jaxernst/lasso-rpc
```

The signed attestation identifies the publication workflow. Platform BuildKit
provenance records the pinned public source used for the build; the index also
contains SBOMs. Source and publication-tooling revisions are recorded separately
in `container-release.json`. See [Releasing](RELEASING.md) for the verification
scope, first-publication access setup, and retry behavior.

#### Custom profiles and credentials

An empty data volume is seeded with bundled profiles in
`/data/config/profiles`. Existing files are preserved on restart and upgrade.
Benchmark snapshots use `/data/benchmark_snapshots`.

To maintain profiles on the host, copy the starting configuration from the
running container:

```bash
mkdir profiles
docker compose cp lasso:/data/config/profiles/. ./profiles
```

Create `compose.override.yml` next to `compose.yml`:

```yaml
services:
  lasso:
    environment:
      LASSO_PROFILES_DIR: /profiles
    volumes:
      - type: bind
        source: ./profiles
        target: /profiles
        read_only: true
```

Edit the YAML in `profiles/`, retaining a valid `public.yml`. Additional profiles
need matching filenames and frontmatter slugs: a profile with `slug: my-app` must
be saved as `my-app.yml`. Lasso loads a profile only from a file named
`<slug>.yml`; a file under any other name, such as `my-app.yaml`, is not loaded. See [Configuration](CONFIGURATION.md)
for supported settings. Files must be readable by UID 10001 and directories
traversable by that UID; host directories used for writable history must also be
writable by UID 10001. Keep credential values in `.env` and reference them as
`${VARIABLE_NAME}` in provider URLs or headers. Add the variables to `.env`
before recreating the container; the container reads `.env` only when it is
created, and a profile with an unresolved variable is rejected.

Apply mount changes or environment changes:

```bash
docker compose up -d --force-recreate --wait
```

Then confirm the node accepts every file, including new ones. The profile count
it prints includes each file it read:

```bash
docker compose exec -T lasso /app/bin/lasso check-config
```

In v0.3.5, new profiles can reuse connected WebSocket upstreams after reload.
If you remain on v0.3.4, recreate the container after adding profiles to avoid
unavailable subscriptions. On Core v0.5 and later, validate new profiles and
YAML edits before reloading the running node:

```bash
docker compose exec -T lasso /app/bin/lasso check-config
docker compose exec -T lasso /app/bin/lasso reload
```

The commands exit nonzero on invalid files or a rejected reload. `check-config`
does not change the active configuration or write profile files. A rejected
reload reports its error and keeps the active configuration. Fix the file before
restarting: a cold start cannot
recover the prior in-memory configuration. Invalid files are logged during startup
retries and prevent the service becoming ready. Use `docker compose logs lasso`
to see the specific rejected field. A read-only mount supports loading
and reloading; application-side configuration saves need a writable mount.
`LASSO_PROFILES_DIR` overrides profile seeding and selection.
`LASSO_SNAPSHOTS_DIR` independently overrides the history directory at runtime.
On v0.4.x, reload with the earlier command:

```bash
docker compose exec -T lasso /app/bin/lasso rpc 'IO.inspect(Lasso.Config.ConfigStore.reload())'
```

#### Upgrade and rollback

1. Preserve `.env` and back up profiles and any history you need. For the default
   volume layout, `docker compose cp lasso:/data/config/profiles ./profiles-backup`
   and `docker compose cp lasso:/data/benchmark_snapshots ./history-backup` copy
   them out of the running container.
2. Read the target release's compatibility notes. Select its exact image tag or
   digest using `LASSO_IMAGE` in `.env`, and retain the previous value for rollback.
3. Run `docker compose pull`, then `docker compose up -d --wait`. Check health,
   an upstream-backed RPC request, and the dashboard.
4. Existing volume profiles are not replaced by newer bundled defaults. Compare
   provider changes with the target release's example profiles and merge them
   deliberately. YAML validation rejects unknown settings; check custom profiles
   before an upgrade rather than relying on formerly ignored options.
5. To roll back, restore the previous `LASSO_IMAGE`, pull, and recreate the
   container with the same environment. If the release changed the storage
   format, restore the matching backup according to its compatibility notes.

Do not run `down --volumes` as an upgrade step.

When migrating the v0.3.3 example profiles to v0.3.4, remove the ignored provider
fields `type` and `api_key_required`. Replace the old
`adapter_config.max_block_range` with `capabilities.limits.max_block_range`.
Preserve your own provider URLs, credentials, and supported settings. The target
release's bundled profiles show the supported shape.

Images built before the persistent `/data` layout used `/app/config/profiles`
and `/app/priv/benchmark_snapshots`. Copy customized configuration and history
out of the old container before replacing it; a new empty volume cannot recover
files from a deleted container. Restore the profiles into a readable host mount
and the history into the new data volume, with ownership suitable for UID/GID
`10001:10001`. Keep the old container/data and backups until the new deployment
passes verification.

#### Building locally

The source repository's `compose.yml` builds from its checkout. From the selected
Git tag, set `SECRET_KEY_BASE` and run `docker compose up --build -d`. Its local
image is `lasso-rpc:local`; the downloadable Compose attachment uses the registry
image instead. The foreground helper `./run-docker.sh` also builds locally and
persists data in its own `lasso-rpc-data` volume. These source-build paths are
useful for development or independently rebuilding a release.

---

## Production Deployment

Lasso is a standard Elixir/Phoenix release. It runs anywhere you can deploy an OTP release: containers, VMs, bare metal, or PaaS platforms.

### Building a Release

```bash
MIX_ENV=prod mix deps.get
MIX_ENV=prod mix assets.setup
MIX_ENV=prod mix assets.deploy
MIX_ENV=prod mix release
```

Or build a Docker image using the included `Dockerfile`.

### Launching a Native Release

A release carries the profiles from `config/profiles` and starts with no
environment variables:

```bash
_build/prod/rel/lasso/bin/lasso start
```

Started this way, the node runs without Erlang distribution. It opens no EPMD or
distribution port, uses the node ID `local`, generates a `SECRET_KEY_BASE` on
each boot, and writes benchmark snapshots under the release's `tmp` directory
(`RELEASE_TMP` moves it). Commands that reach the running node over
distribution (`rpc`, `remote`, `stop`, `restart`, `pid` and `reload`) report
that `RELEASE_COOKIE` is not set. Stop the node by pressing Ctrl-C twice in its
terminal, or with SIGTERM.

Setting `RELEASE_COOKIE` turns distribution on, in a release and in the
container image. Without it a node runs alone, whatever `CLUSTER_DNS_QUERY` or
`RELEASE_DISTRIBUTION` say, and logs at start that it ignores them, because the
cookie written into a release at build time is the same in every copy. A
distributed node refuses to start without `SECRET_KEY_BASE` and `LASSO_NODE_ID`,
because cluster members need distinct IDs and a shared signing secret. Set all
three for a server you operate:

```bash
export SECRET_KEY_BASE="$(openssl rand -base64 64)"
export RELEASE_COOKIE="$(openssl rand -hex 32)"
export LASSO_NODE_ID="node-1"
export PHX_HOST="rpc.example.com"
export LASSO_DATA_DIR="$HOME/lasso-data"
mkdir -p "$LASSO_DATA_DIR/config/profiles"
cp _build/prod/rel/lasso/config/profiles/*.yml "$LASSO_DATA_DIR/config/profiles/"

_build/prod/rel/lasso/bin/lasso start
```

With `LASSO_DATA_DIR` set, Lasso reads profiles from
`$LASSO_DATA_DIR/config/profiles` and writes snapshots to
`$LASSO_DATA_DIR/benchmark_snapshots`. `LASSO_PROFILES_DIR` and
`LASSO_SNAPSHOTS_DIR` override either path.

To run the release on another machine, copy the whole `_build/prod/rel/lasso`
directory. The runtime user needs read access to the profiles and write access
to the snapshots directory, and any `${VAR}` a profile references must be set in
its environment.

### Running Beside Another Application

When another application starts Lasso as a child process on the same machine,
start the release with:

```bash
RELEASE_VM_ARGS="$PWD/_build/prod/rel/lasso/sidecar.vm.args" RELEASE_MODE=interactive \
  _build/prod/rel/lasso/bin/lasso start
```

`sidecar.vm.args` runs two schedulers that sleep as soon as they are idle, in
place of one scheduler per core. Interactive mode loads modules on first use
rather than all at boot, which roughly halves resident memory and shortens
startup; the first request on each code path pays a one-time module load. Keep
the defaults for a node that serves a whole application fleet.

### Environment Variables for a Server

| Variable | Description |
|----------|-------------|
| `SECRET_KEY_BASE` | Phoenix signing/encryption secret. Generate with `mix phx.gen.secret` (64+ bytes). Required with distribution; without it a node generates one per boot, which signs out dashboard sessions on restart |
| `RELEASE_COOKIE` | Erlang distribution secret. Setting it turns distribution on; without it the node runs alone |
| `LASSO_NODE_ID` | Unique, stable identifier for this node. Required with distribution. Convention: use region names (e.g., `us-east-1`) for geo-distributed deployments |
| `PHX_HOST` | Public hostname for URL generation (e.g., `rpc.example.com`) |
| `PHX_SERVER` | Optional. Production releases already serve HTTP (`server: true` in `config/prod.exs`) |
| `PORT` | HTTP listener port (default: `4000`) |

### Standalone Archives

Releases from v0.9.0 carry archives that run without Erlang, Docker or system
OpenSSL:

| Platform | Archive | Needs |
|----------|---------|-------|
| Linux x86_64 | `lasso-<version>-linux-x86_64.tar.gz` | glibc 2.28 or later |
| Linux aarch64 | `lasso-<version>-linux-aarch64.tar.gz` | glibc 2.28 or later |
| macOS on Apple silicon | `lasso-<version>-macos-aarch64.tar.gz` | macOS 12 or later |

Each platform's archives are attached once that platform's checks pass, so for a
while after a release the Linux archives can be there before the macOS one. Until
it is, its download returns 404; use the previous release or try again later.

Download, check and start the Linux archive with the commands in the
[README Quick Start](../README.md#quick-start). For Linux aarch64, use
`linux-aarch64` in place of `linux-x86_64`.

To let only this machine call Lasso, start it with
`LASSO_BIND_ADDRESS=127.0.0.1`. In a systemd service, put
`Environment=LASSO_BIND_ADDRESS=127.0.0.1` in the unit file. To listen on one
interface, give that interface's address, and use it for local requests and
health checks too. Without the setting, Lasso answers on every IPv4 address, and
it has no login. v0.17.0 and earlier ignore the setting.

The node serves the bundled profiles on port 4000 with no environment variables,
as described in [Launching a Native Release](#launching-a-native-release). See
[Running Beside Another Application](#running-beside-another-application) when
another program starts it.

To serve your own profiles, keep them in a directory outside the unpacked
`lasso/` so an upgrade doesn't replace them, and set `LASSO_PROFILES_DIR` to it.
Start from the bundled files, which include the required `public.yml`:

```bash
mkdir -p ~/lasso-profiles
cp lasso/config/profiles/*.yml ~/lasso-profiles/
export LASSO_PROFILES_DIR="$HOME/lasso-profiles"
lasso/bin/lasso check-config
lasso/bin/lasso start
```

`check-config` reads every file without starting the node and exits nonzero on
an invalid one. A standalone node runs without Erlang distribution, so apply
later edits by restarting it (SIGTERM, then `start`) rather than with `reload`.

The node writes benchmark snapshots under the unpacked directory's `tmp`. When
that directory is read-only the node still starts and serves requests, and logs
that snapshots will not be saved. Set `RELEASE_TMP` or `LASSO_SNAPSHOTS_DIR` to
a writable directory to keep them.

Alpine and other musl systems need the container image. The macOS archive is
not notarized. Unpacked with `tar` it runs as is; if macOS blocks a copy
unpacked in Finder, clear the flag with `xattr -dr com.apple.quarantine lasso`.

Every archive has a `.sha256` file, an SPDX SBOM and build provenance. Check one
with `gh attestation verify <archive> --repo jaxernst/lasso-rpc`. The
`Standalone archives` workflow builds them with `scripts/standalone/`, compiling
Erlang/OTP with OpenSSL linked in statically and the native libraries from
source, then runs each one in bare Linux images and on clean macOS runners.
Each archive is attached with its `.sha256` and SBOM once its platform passes,
and an attached file is never replaced.

#### Run it as a service

On Linux with systemd, keep the program in `/opt/lasso` and your settings in
`/etc/lasso`. From the directory where you unpacked the archive:

```bash
sudo mv lasso /opt/lasso
sudo chown -R root:root /opt/lasso
sudo mkdir -p /etc/lasso/profiles
sudo install -m 644 /opt/lasso/config/profiles/*.yml /etc/lasso/profiles/
sudo install -m 600 /dev/null /etc/lasso/lasso.env
```

If you already have your own profiles, copy those into `/etc/lasso/profiles`
instead. Put any keys they reference as `${VAR}` in `/etc/lasso/lasso.env`, one
`NAME=value` per line.

Lasso listens on every network interface and has no client login. If other
machines can reach this one, read
[Before exposing Lasso](../README.md#before-exposing-lasso) before you start it.
Then create the service and start it:

```bash
sudo tee /etc/systemd/system/lasso.service > /dev/null <<'UNIT'
[Unit]
Description=Lasso RPC
Wants=network-online.target
After=network-online.target

[Service]
DynamicUser=yes
StateDirectory=lasso
Environment=PORT=4000
Environment=LASSO_PROFILES_DIR=/etc/lasso/profiles
Environment=RELEASE_TMP=/var/lib/lasso
EnvironmentFile=/etc/lasso/lasso.env
ExecStart=/opt/lasso/bin/lasso start
Restart=on-failure

[Install]
WantedBy=multi-user.target
UNIT
sudo systemctl daemon-reload
sudo systemctl enable --now lasso
```

It now starts with the machine, and again if it crashes. `DynamicUser` runs it
under an unprivileged account that systemd creates. After changing a profile or
a key, run `sudo systemctl restart lasso`.

#### Run it as a service without root

Without `sudo`, run Lasso under your own account. From the directory where you
unpacked the archive:

```bash
mkdir -p ~/.local ~/.config/lasso/profiles ~/.config/systemd/user
mv lasso ~/.local/lasso
cp ~/.local/lasso/config/profiles/*.yml ~/.config/lasso/profiles/
install -m 600 /dev/null ~/.config/lasso/lasso.env
```

Your profiles go in `~/.config/lasso/profiles`, and their keys in
`~/.config/lasso/lasso.env`.

This service listens on every network interface too, with no client login. If
other machines can reach this one, read
[Before exposing Lasso](../README.md#before-exposing-lasso) before you start it.
Then create the service and start it:

```bash
tee ~/.config/systemd/user/lasso.service > /dev/null <<'UNIT'
[Unit]
Description=Lasso RPC

[Service]
Environment=PORT=4000
Environment=LASSO_PROFILES_DIR=%h/.config/lasso/profiles
EnvironmentFile=%h/.config/lasso/lasso.env
ExecStart=%h/.local/lasso/bin/lasso start
Restart=on-failure

[Install]
WantedBy=default.target
UNIT
systemctl --user daemon-reload
systemctl --user enable --now lasso
loginctl enable-linger
```

`enable-linger` keeps it running after you log out and starts it with the
machine. After changing a profile or a key, run
`systemctl --user restart lasso`.

If you add `ERL_FLAGS` to either service as an `Environment=` line, put quotes
around the whole assignment, as in `Environment="ERL_FLAGS=+S 2:2"`. Without
them systemd drops everything after the space, and Lasso doesn't start. In
`lasso.env`, write it without quotes.

#### Read its logs

Lasso writes its logs to standard output and keeps no log file. Under systemd
they go to the journal:

```bash
sudo journalctl -u lasso -n 50 --no-pager
```

For the service without root, use `journalctl --user -u lasso`. Use `-f` in
place of `-n 50 --no-pager` to follow them. If Lasso doesn't answer, the reason
is there. A missing key reads `empty value or unresolved environment variable`,
next to the provider that needs it. `systemctl status` can still say `active`
then, because Lasso keeps retrying.

#### Check failover on a separate copy

This starts a second Lasso on port 4001 with its own profiles, and leaves the
running service alone. In the copy, the first provider can't be reached, so an
answer has to come from the next one. The copy uses the same providers and
keys, so its calls count toward the same plans. These commands are for the
service set up with `sudo`.

```bash
sudo cp -r /etc/lasso/profiles /etc/lasso/profiles-check
```

In `/etc/lasso/profiles-check/public.yml`, find the provider with the lowest
`priority` number on the chain you want to check. Set its `url` to
`http://127.0.0.1:9`, where nothing listens, and delete its `ws_url` if it has
one. Then start the copy:

```bash
sudo systemd-run --unit=lasso-check \
  --property=DynamicUser=yes --property=StateDirectory=lasso-check \
  --property=EnvironmentFile=/etc/lasso/lasso.env \
  --setenv=PORT=4001 \
  --setenv=LASSO_PROFILES_DIR=/etc/lasso/profiles-check \
  --setenv=RELEASE_TMP=/var/lib/lasso-check \
  /opt/lasso/bin/lasso start
curl --silent --retry 30 --retry-connrefused --retry-delay 1 --output /dev/null \
  http://localhost:4001/api/health
```

Send both the same read, through the `priority` route, which tries providers in
the order you gave:

```bash
for port in 4000 4001; do
  curl --silent "http://localhost:${port}/rpc/priority/ethereum?include_meta=body" \
    -H 'Content-Type: application/json' \
    -d '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}'
  echo
done
```

Look at `selected_provider` in each answer. The service on 4000 should name your
first provider, and the copy on 4001 the next one, with a `result` from both.
Then remove the copy:

```bash
sudo systemctl stop lasso-check
sudo rm -r /etc/lasso/profiles-check /var/lib/private/lasso-check /var/lib/lasso-check
```

### Provider API Keys

Provider URLs in profile YAML support `${ENV_VAR}` substitution. Lasso doesn't start serving while a placeholder is unresolved, and its log names the provider that needs it.

```yaml
providers:
  - id: "alchemy_ethereum"
    url: "https://eth-mainnet.g.alchemy.com/v2/${ALCHEMY_API_KEY}"
```

Set the variable in your environment or secrets manager:

```bash
export ALCHEMY_API_KEY="your-key-here"
```

### Liveness and readiness

Use `GET /api/health` for liveness and `GET /api/ready` for readiness.

`GET /api/health` confirms that the application is running and reports cluster
topology. For a known fleet size, set `LASSO_EXPECTED_CLUSTER_NODES` to a
positive integer on each node. The health response reports missing peers
against that count and includes a cached topology snapshot age and `current`,
`stale`, or `unavailable` status. A suspended or unavailable topology worker
does not delay or fail the local liveness response; monitor `cluster.status`
separately from HTTP status.

`GET /api/ready` returns HTTP 200 once this replica can serve as well as its
peers: configuration is loaded, the catalog is published, and distribution is
running when clustering is configured; before that it returns HTTP 503 with a
reason. It does not reflect upstream state, because an upstream outage affects
every replica alike and would otherwise take the whole fleet out of service.

Set `profile` and `chain` for the strict routing check on the route your
application uses. It returns HTTP 200 only when the chain has an eligible,
non-rate-limited HTTP upstream and a fresh head observation from that eligible
set, and HTTP 503 with a per-chain reason otherwise. Omit `chain` to check every
chain in the profile:

```bash
curl --fail-with-body 'http://localhost:4000/api/ready?profile=my-app&chain=ethereum'
```

The scoped check reads recent local routing state and makes no upstream request
of its own. It can remain unavailable during startup until head monitoring
observes a block. On a chain with a single provider it can stay HTTP 503
for up to 10 minutes after the latest of repeated refusals, or for an hour after
the latest HTTP 402 or reply that says the plan's allowance is used up, when it
names no wait. Each new refusal can extend it. Don't
take a node out of rotation on this check alone when its chain has one provider:
without reads, the node can't notice that the provider is answering again until
the rest runs out. Protect both endpoints at the deployment boundary, and keep a
separate upstream-backed application probe for the exact method and workload
you serve.

### Prometheus scrape

Scrape `GET /metrics` on each node to monitor routed request outcomes, local
circuit states, routing's head lag, sampled request latency, non-success attempt
diagnostics, stream pressure and
BEAM totals. Keep this path on a private network or
allow only your collector through the reverse proxy. It has no application
authentication and reports provider identifiers. See [Observability](OBSERVABILITY.md)
for series limits, units, and the versioned Grafana dashboard.

### HTTPS

Lasso serves HTTP. Terminate TLS at your reverse proxy or load balancer. Set `PHX_HOST` to your public hostname. Production URL generation defaults to HTTPS; set `PHX_SCHEME=http` when serving locally without a TLS proxy.

Lasso closes an idle HTTP connection after 65 seconds. Where your proxy allows it, set its upstream idle timeout below that so a request never lands on a closing connection.

### Upstream TLS trust

HTTPS and WSS upstreams are verified against the operating system's root store, as OTP's `:public_key.cacerts_get/0` loads it, with the hostname checked. That includes every root an administrator added to the store, such as a company's traffic-inspection root. On Linux OTP reads the first bundle it finds, `/etc/ssl/certs/ca-certificates.crt` on Debian and in the Lasso image; on macOS it reads the system root and System keychains. On macOS that is every certificate in those keychains, whatever their trust settings.

Lasso reads the store when it starts, before any upstream connects. OTP keeps a store that loads until the node stops:

- The store loads: upstream connections are verified against it.
- The store is empty or unreadable and `cacerts_path` is set: Lasso refuses to start and names the path and the reason.
- The store is empty or unreadable and `cacerts_path` is not set: Lasso starts and logs one warning. Upstream connections are then verified against Mint's fallback, the castore root bundle. OTP keeps no failed load, so every new connection tries the operating system's paths again. Once the system's root certificates are installed, for example with the `ca-certificates` package, new connections use the operating system's store without a restart and without a log line. Connections already open keep the roots they were verified against.

No connection is made unverified. Lasso has no setting that narrows the list. To trust fewer roots, give the node a smaller bundle at the operating system's path, or point OTP at one with `ERL_FLAGS="-public_key cacerts_path '\"/path/to/roots.pem\"'"`. A change to a store that loaded takes effect when the node restarts.

### Reverse proxy examples

The [Caddy](../deployment/proxy/Caddyfile) and
[nginx](../deployment/proxy/nginx.conf) examples keep the release on
`127.0.0.1:4000` and expose one authenticated HTTPS origin. They forward the
original paths for HTTP JSON-RPC (`/rpc/*`), WebSocket JSON-RPC (`/ws/rpc/*`),
the dashboard and its `/live/websocket` connection, `/api/ready`, and
`/metrics`. The proxy protects every path with HTTP Basic authentication;
configure your Prometheus collector to send the same credentials or put its
scrape traffic on a separate private listener. Lasso Core does not authenticate
clients itself.

For the downloadable Compose release, leave its loopback-only port binding in
place and set the public URL in `compose.override.yml`:

```yaml
services:
  lasso:
    environment:
      PHX_HOST: rpc.example.com
      PHX_SCHEME: https
```

Replace the hostname and ensure its DNS points at the proxy. For Caddy,
generate a password hash with `caddy hash-password`, set
`LASSO_BASIC_AUTH_HASH` in Caddy's service environment, and install the
example as its Caddyfile. Caddy obtains and renews the site's certificate when
the hostname is reachable. For nginx, install the example in `conf.d`, provide
the certificate and key at its indicated paths, and create
`/etc/nginx/lasso.htpasswd` with `htpasswd -cB`. Keep these secrets readable
only by the proxy. The nginx upgrade headers and two-hour-plus read timeout
support long-lived WebSocket sessions; Caddy handles upgrades automatically.
Proxy reloads can disconnect existing WebSocket sessions, so verify client
reconnection during maintenance.

Check both the auth boundary and each route after installation:

```bash
curl -i https://rpc.example.com/api/health                 # 401 without credentials
curl -u operator 'https://rpc.example.com/api/ready?chain=ethereum'
curl -u operator https://rpc.example.com/metrics
curl -u operator -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","method":"eth_blockNumber","params":[],"id":1}' \
  https://rpc.example.com/rpc/ethereum
```

Also load `/dashboard` in a browser and test a WebSocket client against
`wss://rpc.example.com/ws/rpc/ethereum` with credentials in its upgrade
request. A 200 health or readiness response is not upstream readiness; use the
scoped `/api/ready?chain=` probe and the RPC call above to check the route you
serve. The examples cover a single node. For multiple nodes, terminate TLS and
authentication at the shared proxy and route each WebSocket connection to one
backend for its lifetime.

### Observed container footprint

The [Core CI container verification run for source `f818a2e9`](https://github.com/jaxernst/lasso-rpc/actions/runs/36308993479)
recorded one Linux AMD64 container at **195.9 MiB memory and 1.58% CPU** in a
73-second controlled acceptance run. The checks exercised a local
upstream, HTTP and WebSocket RPC, readiness, scraping, reload, and container
replacement. This is a single Docker stats snapshot on a GitHub-hosted runner,
not peak usage, sustained throughput, or a production sizing guarantee.

Measure memory and CPU with your own profile count, upstream connections,
request and subscription mix, and traffic peaks before choosing container
limits. The per-request and per-node byte budgets in
[Configuration](CONFIGURATION.md) bound some retained data but are not a total
process-memory cap.

---

## Multi-Node Clustering

Clustering is optional. A single node works standalone. Clustering enables:

- Dashboard aggregates metrics across all nodes
- Per-region drill-down for provider performance comparison
- Cluster health monitoring (node status, region discovery)

Clustering does **not** affect routing. Each node makes independent routing decisions based on local latency measurements. There is no cross-node coordination in the request hot path.

### Requirements

- A private DNS A record that resolves to every node's reachable IP address.
- Named Erlang nodes in the form `lasso@<IP>`, with the same private cookie.
- Connectivity between nodes on EPMD port 4369 and Erlang distribution ports.
  Keep these ports private; Docker HTTP port mappings alone do not provide it.
- A unique, stable `LASSO_NODE_ID` for each instance.

### Configuration

For each release/container instance, set:

| Variable | Example | Meaning |
|----------|---------|---------|
| `RELEASE_DISTRIBUTION` | `name` | Enable long node names |
| `RELEASE_NODE` | `lasso@10.0.0.11` | This node's name, using its reachable private IP |
| `RELEASE_COOKIE` | Shared secret | Same private value on every node. Without it the node ignores the other settings here and runs alone |
| `CLUSTER_DNS_QUERY` | `lasso.internal` | DNS A record containing all node IPs |
| `CLUSTER_NODE_BASENAME` | `lasso` | Must match the name before `@` |
| `LASSO_NODE_ID` | `us-east-1` | Unique observability identity |

Replace the example IP and DNS name with your network's values. For a second
node at `10.0.0.12`, use `RELEASE_NODE=lasso@10.0.0.12` and a different
`LASSO_NODE_ID`; keep the cookie, DNS query, and basename the same. Supply matching
profile YAML to every node. Reload each node after adding or editing profiles.

In Compose, put these values in each instance's `.env` and recreate its container
with `docker compose up -d --force-recreate --wait`. Nodes poll DNS every five
seconds. The deployment network must allow direct access to the IPs in DNS.
An empty or partial DNS response does not disconnect peers that are already
connected. DNS adds connection candidates; distribution connection loss and
explicit shutdown determine when a peer leaves. If a peer disconnects while
its address is absent from DNS, it reconnects after DNS advertises it again.

Check the running node's name and peers:

```bash
docker compose exec -T lasso /app/bin/lasso rpc 'IO.inspect({node(), Node.list()})'
```

Each node should list the other members. An empty peer list means the node has
not joined; check names, cookie equality, DNS results, and private connectivity.
Setting discovery variables alone does not name a VM launched with plain
`mix phx.server`; the release settings above apply to release/container startup.

### Geo-Distributed Deployment

For optimal performance, deploy one Lasso node per region and route application traffic to the nearest node (via GeoDNS, anycast, or your load balancer's geographic routing).

Each node independently:
- Measures latency to upstream providers from its region
- Routes requests to the fastest provider for that region
- Maintains independent circuit breaker state

The dashboard aggregates data across all nodes for unified observability with regional drill-down.

---

## Environment Variables Reference

### Core

| Variable | Required | Description | Default |
|----------|----------|-------------|---------|
| `SECRET_KEY_BASE` | With distribution | Phoenix signing secret (64+ bytes) | Generated per boot without distribution |
| `PHX_HOST` | Prod | Public hostname | `localhost` |
| `PHX_SCHEME` | No | External URL scheme | `https` in production |
| `PHX_SERVER` | No | Starts the HTTP server; production already enables it in `config/prod.exs` | Enabled in production |
| `PORT` | No | HTTP listener port | `4000` |
| `LASSO_BIND_ADDRESS` | No | IPv4 or IPv6 address a release's HTTP listener binds, such as `127.0.0.1` or `::1` for a node only this machine calls. A value that is not an address fails startup; an empty value counts as unset. v0.17.0 and earlier ignore the setting. It does not move the EPMD port (4369) and distribution port a node opens when distribution is on; a node started without `RELEASE_COOKIE` opens neither (see [Launching a Native Release](#launching-a-native-release)). In the Docker image, the health check asks `127.0.0.1`, so any address that doesn't accept `127.0.0.1`, such as `::1` or the container's own, reports unhealthy, and `127.0.0.1` leaves the published port unreachable, because Docker forwards it to the container's own address. | Every IPv4 address (`0.0.0.0`) |
| `LASSO_NODE_ID` | With distribution | Unique node identifier | `"local"` |
| `LASSO_DATA_DIR` | No | Base directory for profiles and snapshots | `/data` in Docker; unset outside Docker |
| `LASSO_PROFILES_DIR` | No | Profile YAML directory; overrides the data directory | The release's `config/profiles` outside Docker |
| `LASSO_SNAPSHOTS_DIR` | No | Snapshot directory, selected at runtime | `$RELEASE_TMP/benchmark_snapshots` for a release outside Docker |
| `LASSO_VM_METRICS_ENABLED` | No | Set to `true` to enable VM metrics | `false` |
| `LASSO_OTEL_ENABLED` | No | Enable optional tracing (`true`, `false`, `1`, or `0`); invalid values fail startup. See [Tracing](TRACING.md). | `false` |
| `LASSO_HTTP_COMPRESSION` | No | Gzip HTTP RPC answers for clients that ask (`true`, `false`, `1`, or `0`). See [Compressed answers](CONFIGURATION.md#compressed-answers) | `false` |
| `LASSO_HTTP_RESPONSE_HEAP_TUNING_ENABLED` | No | Use a larger short-lived heap while validating completed HTTP upstream responses; benchmark before enabling for latency-bound traffic | `false` |
| `LASSO_MAX_BATCH_REQUESTS` | No | Most items in one HTTP or WebSocket JSON-RPC batch | `100` |
| `LASSO_HTTP_POOL_SIZE` | No | Maximum HTTP/1 connections per upstream host and pool | `256` |
| `LASSO_HTTP_POOL_COUNT` | No | Independent Finch pools per upstream host | `1` |
| `LASSO_CORS_ORIGINS` | No | Browser sites whose pages may read HTTP answers. See [Browser origins](CONFIGURATION.md#browser-origins) | Any site |

### Clustering

| Variable | Required | Description |
|----------|----------|-------------|
| `CLUSTER_DNS_QUERY` | For clustering | DNS name for node discovery |
| `CLUSTER_NODE_BASENAME` | For clustering | Erlang distribution node basename |
| `RELEASE_DISTRIBUTION` | No | `name` in a release and `sname` in the container image when `RELEASE_COOKIE` is set. Without `RELEASE_COOKIE` it is always `none` |
| `RELEASE_NODE` | For clustering | `<basename>@<reachable-private-IP>` |
| `RELEASE_COOKIE` | For clustering and operator commands | Private distribution secret; turns distribution on, which stays off without it; identical across cluster members. Generate it with `openssl rand -hex 32`. A value that starts with `+` or `-` is used with a `lasso` prefix, because `erl` parses such arguments as flags |

### Provider Keys

Any `${VAR_NAME}` in profile YAML is resolved from environment variables at startup.

---

## Production Checklist

- [ ] `SECRET_KEY_BASE` and `RELEASE_COOKIE` set
- [ ] `PHX_HOST` set to public hostname
- [ ] `LASSO_NODE_ID` set to a unique, stable value
- [ ] Provider credentials set when referenced by profile configuration
- [ ] Liveness (`GET /api/health`) and readiness (`GET /api/ready`) probes configured in the orchestrator
- [ ] Profile YAML validated (Lasso doesn't start serving while a `${ENV_VAR}` is unresolved)
- [ ] Client request limits enforced at the reverse proxy; profile rate settings only configure the dashboard tester
- [ ] TLS terminated at reverse proxy / load balancer
- [ ] Console log drain configured. Set `LOG_FORMAT=json` for single-line JSON
      with request IDs and safe route metadata; `LOG_LEVEL` accepts `debug`,
      `info`, `warning`, or `error`. The default remains human-readable text.
- [ ] RPC and dashboard protected by reverse-proxy authentication or a private network boundary (Lasso OSS has no built-in client authentication)
- [ ] If clustering: named nodes, shared cookie, DNS discovery, and private distribution connectivity configured; peers visible in `Node.list()`
