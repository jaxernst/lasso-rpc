# Releasing Lasso RPC

Source releases and container publication are separate steps. A container is built
from an exact published Git commit and promoted only after both native platforms
pass installation checks. A green build alone is not distribution verification.

## Prepare and verify the source release

1. Start from a clean checkout; review the changes since the previous release.
2. Update the version in `mix.exs`, `lasso_core/mix.exs` and
   `lasso_shared/mix.exs`, the default image tag in
   `deployment/compose.release.yml`, and the changelog/version comparison links
   together. Describe any configuration or storage compatibility changes.
   Leave the README's version badge and download links, and the `compose.yml` URL
   in `docs/DEPLOYMENT.md`, on the previous release; they move after publication.
3. Review public setup, API, configuration, deployment, and security guidance.
   Keep private operational material, credentials, `.env` files, local data, and
   generated build artifacts out of the commit.
4. Run `mix format` before committing Elixir changes. Run the repository CI checks
   and any focused regressions needed for the change. Container publication reuses
   successful CI for the exact release commit; it does not repeat the full suite.
5. Merge the release PR and require the merged commit's CI to pass before tagging.
   For releases that change request-path code, the maintainer cutting the release dispatches **CI → Certify request CPU** with the previous release commit as the baseline. Its verdict is advisory until self-compares stop reporting false changes.
6. Run the candidate checks below on that exact commit, before creating a tag.
   Both the controlled distribution and bundled public quickstart must pass;
   retain their JSON reports with the release evidence.
7. Create an annotated version tag and publish the GitHub source release with its
   finalized changelog and compatibility notes. Keep previous tags unchanged.
   Say in the notes that the standalone archives attach per platform and the
   macOS archive may come after the Linux ones (see
   [Standalone archives](#standalone-archives)).

```sh
git tag -a vX.Y.Z RELEASE_COMMIT -m 'Lasso RPC vX.Y.Z'
git push jaxernst refs/tags/vX.Y.Z
gh release create vX.Y.Z --repo jaxernst/lasso-rpc --verify-tag \
  --title 'Lasso RPC vX.Y.Z' --notes-file release-notes.md
```

### Patch releases

A fix for a published release that must not carry everything merged since goes on
a release branch, for example `release/v0.15.x` for v0.15.1:

1. Cut the branch from the release tag. Workflows run from the files in the pushed
   or tagged commit, so if that tag predates release-branch support, first
   cherry-pick the change that added `release/v*.x` to `ci.yml` and the branch
   check to `scripts/distribution/release.py`. Without it the branch gets no CI and
   container publication stops at "Resolve source".
2. Push the fix and the version and changelog commit straight to the branch.
   Pull request CI runs only against `main`, and only a push run counts. Wait for
   that run to pass on the exact branch tip, then run the candidate checks on it.
3. Tag the branch tip and publish as above. If a newer minor version is already
   published, add `--latest=false` to `gh release create`: the container's
   `latest` tag follows the release GitHub marks as Latest.
4. Land the fix on `main` too, by its own pull request.

## Check the candidate before tagging

Use a clean checkout of the exact release commit. The check host needs Docker
with Compose and host networking, Bash 5 or newer (for the proxy checks),
Python 3, Node.js 22 or newer, and outbound HTTPS access to the bundled public
providers. Build locally; these checks push no images or tags:

```sh
revision="$(git rev-parse HEAD)"
version="$(awk -F '"' '/^[[:space:]]*version:/ {print $2; exit}' mix.exs)"
docker build --tag lasso-rpc:release-check \
  --label "org.opencontainers.image.version=v$version" \
  --label "org.opencontainers.image.revision=$revision" .
python3 scripts/distribution/verify.py \
  --image lasso-rpc:release-check --compose deployment/compose.release.yml \
  --version "$version" --revision "$revision" --report distribution-candidate.json
python3 scripts/distribution/quickstart.py \
  --image lasso-rpc:release-check --compose deployment/compose.release.yml \
  --version "$version" --report quickstart-candidate.json
```

The `Check release candidate` workflow runs the same sequence when dispatched
with a full candidate SHA. If hosted execution is unavailable, run the commands
on an available check host and retain the reports; this does not waive the
source CI requirement. Repeat the checks if the release source or recipe changes.

The quickstart uses a fresh directory, generated secrets, a free localhost port,
and a disposable data volume. It preserves the recipe and bundled profiles;
only the candidate image and local port are selected through the recipe's
supported variables. It checks versioned health and `eth_blockNumber` through
the README's `fastest` route on every advertised chain, including every chain
the README promises. It makes one request per chain;
Lasso owns provider selection and failover. One unavailable provider does not
fail a chain that Lasso can still serve. Failure to boot or serve any chain
fails the check. A public-provider or network outage requires diagnosis, not a
skip or a passing report. This live check is separate from deterministic CI.

## Check the published downloads

After container promotion has attached the download recipe, the publication
workflow runs the same probe with no image override and retains its report.
The release is not fully verified until that report passes. For local execution:

```sh
python3 scripts/distribution/quickstart.py \
  --compose https://github.com/jaxernst/lasso-rpc/releases/download/vX.Y.Z/compose.yml \
  --version X.Y.Z --report quickstart-published.json
```

Retain this report alongside the native distribution evidence. It records the
resolved download URL, recipe hash, installed image ID, health and per-chain
responses. A failure after publication requires investigation before announcing
the release; it does not rewrite an immutable image version.

Once that report passes and the Linux standalone archives are attached, open a PR
that moves the README's version badge, Quick Start `compose.yml` URL and standalone
archive links, and the `compose.yml` URL in `docs/DEPLOYMENT.md`, to the new version. Until then they name the previous release, so
every download a reader copies from `main` exists. The README links only Linux
archives, so this need not wait for macOS.

A release containing `publish-container.yml` starts container publication when
published. To publish an existing source release, or retry explicitly:

```sh
gh workflow run publish-container.yml --repo jaxernst/lasso-rpc --ref main -f tag=vX.Y.Z
gh run list --repo jaxernst/lasso-rpc --workflow publish-container.yml
```

## Standalone archives

Publishing a release also starts the `Standalone archives` workflow. Linux and
macOS each build, run in clean environments, get their checksum, SBOM and
provenance, pass the downloader's verification and attach to the release on
their own path. The Linux archives attach once every Linux check passes, and the
macOS archive once both macOS runners pass. Hosted macOS runners are sometimes
unavailable, so the macOS archive can attach later than Linux.
Container publication and the `latest` tag do not depend on this workflow.

Each archive has its own `.sha256` file, so every attached file is final when it
is first uploaded. There is no combined sums file, since one could not be written
before macOS finishes without being replaced later. The workflow never replaces
an attached file: it skips a file the release already holds with the same
contents, and fails without uploading anything if one differs.

If a macOS job is cancelled or fails, use **Re-run failed jobs** on that run.
Build artifacts are kept for 7 days, so a rerun in that time reuses the macOS
build if it finished, and leaves the attached Linux files alone. Rerunning all
jobs, or dispatching the workflow with the tag later, rebuilds Linux too; a
rebuilt Linux archive whose contents differ fails the Linux publish and leaves
the attached one in place. Rerunning a platform's build or trust job can fail
that platform's publish once its files are attached, because a new SBOM records
a new creation time. If a platform is partly attached and its
artifacts have expired, the workflow cannot finish it: completing it means
removing a published file, which is a maintainer's decision. The same holds
for a file whose upload did not finish: the platform's publish stops and names
it, and it has to be removed by hand before a rerun can attach it.

## Container publication contract

The workflow has six stages:

1. **Resolve source:** require a stable published release, a matching application
   version, and successful CI from a push to `main` at the exact tagged commit. A
   patch such as v0.15.1 may instead come from `release/v0.15.x`, the one release
   branch that matches its tag (see [Patch releases](#patch-releases)).
2. **Build:** native Linux AMD64 and ARM64 runners build the pinned public Git
   source, embedding version/revision labels, BuildKit provenance, and SBOMs.
   Platform images are pushed by digest using the workflow's `GITHUB_TOKEN`.
3. **Assemble:** combine the recorded digests into a candidate multi-platform
   index and sign a GitHub publication attestation for that index. The source
   revision and publication-tooling revision are recorded separately.
4. **Verify:** fresh native runners pull that index without registry credentials,
   verify its signed attestation, and run `scripts/distribution/verify.py` against
   the downloadable Compose recipe. Failures preserve available JSON evidence.
5. **Promote:** create the version tag only after both architectures pass. An
   existing version with a different digest is rejected. `latest` moves only when
   the selected version is GitHub's current latest release. Attach `compose.yml`,
   the release manifest, and verification reports to the source release.
6. **Quickstart:** download the published Compose URL, boot its default image with
   the bundled public profiles, and require health and upstream-backed block
   numbers on every bundled chain. Attach the live-provider report to the release
   only when it passes; a failing report stays in the run's artifacts.

The acceptance suite requires Docker Compose, Python 3, and Node.js 22 or newer
for its built-in WebSocket client. These are verification-tool dependencies;
end users need Docker Compose and the downloaded configuration.

### First publication and package access

GHCR packages initially default to private. If the anonymous pull fails because
the package is private, open the repository-linked `lasso-rpc` package settings
and make that specific OSS package public. Do not change visibility of other
packages. Then rerun failed verification jobs. A package that already permits
anonymous pulls needs no visibility change. An authenticated push alone does not
establish public access.

If package access or runner capacity blocks a stage, retain the run and report the
actual blocker. Do not bypass anonymous verification or publish version tags to
make a failed run appear complete.

### Retries and immutable versions

A failed verification can be rerun against its already assembled digest using
GitHub's **Re-run failed jobs**. Rerunning all jobs rebuilds images and may yield a
different digest. If a version was already promoted, a rebuild with different
contents requires a new source version; never overwrite the existing version.
A retry never replaces an attached file: it keeps the first copy, says so in the
log and attaches only missing files. It stops instead if an attached file's upload
did not finish, which needs removing by hand, or if the attached
`container-release.json` names a different digest than the version tag.
Use the run's retained platform digests, `container-release.json`, and native
verification reports to distinguish build, access, acceptance, and promotion
failures. Candidate tags are not supported installation references.

## Verify the delivered artifact

Download the source archive and compare its contents to the tag. For the container,
use the immutable reference recorded in `container-release.json`:

```sh
docker pull ghcr.io/jaxernst/lasso-rpc@sha256:DIGEST
gh attestation verify oci://ghcr.io/jaxernst/lasso-rpc@sha256:DIGEST \
  --repo jaxernst/lasso-rpc
```

Follow the public setup instructions from an empty directory, without a checkout
or existing Docker login. Verify health, an upstream-backed request such as
`eth_blockNumber` or `eth_getBalance`, and the browser dashboard. `eth_chainId`
can be answered locally and is not sufficient evidence of upstream connectivity.
The deterministic suite uses a controlled upstream so public-provider outages do
not masquerade as packaging failures; record live-provider checks separately.

Confirm custom profile mounts, environment substitution, reload rejection,
container replacement, history persistence, and rollback instructions against the
actual installed version. Inspect available SBOMs and dependency advisories;
record exclusions and limits rather than claiming zero vulnerabilities.

Link the image reference and attached verification evidence from the release
notes. Maintain an `Unreleased` changelog section for follow-ups. Document only
behavior established by source review or executed checks; keep broad capacity,
continuity, and security claims within their separately measured scope.

## Block continuity qualification

The container acceptance suite also upgrades its initially database-free install
with a disposable PostgreSQL journal, runs the release migration command twice,
enables a file profile, and checks publication evidence and hash selectors through
actual HTTP and WebSocket RPC. It interrupts database connections, replaces the application
container and disables/reenables the scope while retaining the floor. The
controlled upstream is a packaging fixture; Anvil and three-BEAM tests in source
CI independently exercise logical-query reorg handling and fleet coordination.

Record these results for each native platform alongside ordinary install/upgrade
checks. Each release record names the exact source commit and links its
verification evidence. No destructive journal rollback is part of
an ordinary binary rollback.

The publication workflow runs the previous-version upgrade check on each native
architecture. It selects the highest published stable version below the candidate
and reads that architecture's immutable digest from its `container-release.json`
asset. Missing or unreadable records fail verification. When no older published
stable release exists, the job summary explicitly records that the check was
skipped. Upgrade evidence is included in the existing verification report and
release assets.

For the same check locally, provide the prior public image by digest:

```sh
python3 scripts/distribution/verify.py \
  --image CURRENT_IMAGE --version CURRENT_VERSION --revision CURRENT_COMMIT \
  --previous-image ghcr.io/jaxernst/lasso-rpc@sha256:PREVIOUS_DIGEST \
  --previous-version PREVIOUS_VERSION --report upgrade-verification.json
```

This first installs the old version, saves a custom profile and benchmark history,
then upgrades, rolls back, and recovers forward before enabling continuity. It
verifies ordinary RPC after each replacement. This rollback check applies only
before global publication has been enrolled; a pre-feature binary cannot enforce
an existing global guarantee. After enrollment, retain the journal and use a
compatible binary or the documented coordinated disable procedure.
