# Integration tests

End-to-end tests that exercise the whole mirroring → indexing → serving
pipeline with the real controller image, in four scenarios.

## How every scenario is built

1. **Images.** `run.sh` builds the repository `Containerfile` first
   (`pistack-integration:base`), then `tests/integration/Containerfile` on top
   of it. The second step bakes in everything the containers need: the seed
   scripts (`/seed`), `configs.yaml` (`/configs.yaml`), `checks.py`
   (`/checks/checks.py`) and the public-inbox static CSS.

   Nothing is bind-mounted from the checkout, and all runtime state lives in
   compose named volumes (`upstream-data`, `stack-data`, `stack-configs`).
   That is deliberate: a CI job usually runs in a container whose working
   directory does not exist on the docker host (the GitLab docker executor
   keeps `/builds` inside the job container), so a bind mount of `./seed`
   silently becomes an empty directory and the upstream dies with
   `bash: /seed/entrypoint.sh: No such file or directory` (exit 127).

2. **Upstream** (`seed/`) generates public-inbox v2 inboxes, each with a few
   synthetic messages and a `refs/meta/origins` blob, then serves them with
   `public-inbox-netd` — so `grok-pull` mirrors it exactly like
   `lore.kernel.org`, through `/manifest.js.gz` and
   `/<inbox>/git/<epoch>.git`.

   After creating each inbox the seed **verifies its v2 layout** (`inbox.lock`,
   `all.git`, `msgmap.sqlite3` and a valid `git/0.git` HEAD). public-inbox
   decides v1-vs-v2 purely from `inbox.lock`, so a half-written inbox would
   otherwise surface much later as a mysteriously short `/manifest.js.gz` and
   `fatal: not a git repository: <inboxdir>` in the upstream logs — the check
   turns that into an immediate, named seed failure.

   The upstream **healthcheck probes a cheap 404 path** (`/healthz`) instead of
   `/manifest.js.gz`. Generating the manifest for hundreds of inboxes is
   expensive and runs on *every* healthcheck (forever), contending with
   grok-pull's own fetch of the same endpoint.
3. **Controller** (`compose.yaml`) runs the repository's real image with
   `mirroring: [{id: upstream, indexing: true, extindex: true}]`, so it pulls
   every inbox, initializes/indexes it, refreshes the extindex and serves the
   result over HTTP. The per-scenario leaf overrides (`INDEXING_LEVEL`,
   `MIRRORING_0_INTERVAL`) reach it as a dotenv file that its command writes
   from the environment `run.sh` exports.

   Its `configs.yaml` lives in the `stack-configs` volume (the command seeds it
   from the baked-in `/configs.yaml` on first start *only*), so a scenario can
   replace it and restart the controller — the production equivalent of editing
   the host's `configs.yaml` and restarting.
4. **Assertions** (`checks.py`, running inside the controller container) verify
   the result layer by layer:

   | Layer | Check |
   | --- | --- |
   | upstream | `manifest.js.gz` advertises an epoch for every list |
   | supervisor | `grokmirror_upstream`, `index_upstream`, `grok_extindex` ran; `public-inbox-netd` is running; nothing `fatal` |
   | mirror | every list has `git/N.git` under `/data/mirror/upstream` |
   | index | every list has `msgmap.sqlite3` and a xapian dir |
   | config | every list has a `publicinbox.<name>.inboxdir` section |
   | http | `/<list>/` returns 200 and its message marker; `/all/` returns 200 |

## Scenarios

| Scenario | What it proves |
| --- | --- |
| `baseline` | N lists are mirrored, indexed, in `PI_CONFIG` and served. Covers the "361 mirrored folders but only a few show up" bug (a served daemon that never reloads, indexing that stops part-way). |
| `incremental` | After the first cycle, the upstream gains **new lists** and **new messages in existing lists**. A second grok-pull + index + extindex must pick both up (`run_count >= 2`), the new lists must be served, each existing list must serve its `list_i new 0` marker, and every mirrored ref must still equal the upstream's (`--consistency`). |
| `concurrency` | With a 3s pull interval, grok-pull runs while an index or extindex pass is still running (`--overlap-detect` waits for that window). The stack must not go `fatal`, must converge, and the mirror must stay ref-consistent with the upstream. This is where a pull holding a repository lock meets the indexer. |
| `restart` | Phase 1 mirrors the first upstream; phase 2 **restarts the controller with no upstream or config change** and asserts the same lists are still served and ref-consistent (a restart must not lose data, and the fresh process must run one complete cycle); phase 3 starts a **second upstream** (`upstream2`, prefix `other_`) and installs `configs-two.yaml`; phase 4 restarts again and asserts *both* sources are mirrored, indexed, in `PI_CONFIG` and served. |

The incremental scenario needs controller behaviour that the baseline does not:
already-initialized inboxes are **re-indexed** (not skipped), so messages that
grok-pull brings into an existing epoch become searchable/visible. The
concurrency scenario needs the indexer to **defer** inboxes whose epoch repo is
locked by an in-flight pull (or not fully cloned), instead of indexing a
truncated history or reporting a failure.

## Usage

```bash
cd tests/integration

make integration-test              # all four scenarios (large scale)
make integration-test-smoke        # all four scenarios (small scale)
make integration-test-baseline     # one scenario at a time
make integration-test-incremental
make integration-test-concurrency
make integration-test-restart

make integration-check             # re-run assertions on a KEEP=1 stack
make integration-test-clean        # remove containers, volumes and .state/
```

Scale knobs (all overridable):

| Scenario | Default (full) | Default (smoke) | Variables |
| --- | --- | --- | --- |
| baseline | 360 lists | 20 | `LIST_COUNT` |
| incremental | 40 lists, +10 lists, +2 msgs/list, 60s interval | 20, +5, +2, 60s | `INC_LIST_COUNT`, `ADD_LIST_COUNT`, `NEW_EMAILS_PER_LIST`, `INC_INTERVAL` |
| concurrency | 150 lists, 3s interval | 60, 3s | `CONC_LIST_COUNT`, `CONC_INTERVAL`, `CONC_NEW_EMAILS` |
| restart | 40 lists + 20 from a second upstream | 12 + 6 | `RESTART_LIST_COUNT`, `UP2_LIST_COUNT`, `UP2_PREFIX`, `RESTART_INTERVAL` |

Global knobs: `INDEX_LEVEL` (default `basic`), `ITEST_TIMEOUT` (settle
timeout), `ITEST_OVERLAP_TIMEOUT`, `MESSAGES_PER_LIST`, `KEEP=1`,
`SKIP_BUILD=1`.

```bash
LIST_COUNT=100 ./run.sh baseline
INC_LIST_COUNT=20 ADD_LIST_COUNT=5 NEW_EMAILS_PER_LIST=2 ./run.sh incremental
CONC_LIST_COUNT=30 CONC_INTERVAL=3 ./run.sh concurrency
RESTART_LIST_COUNT=12 UP2_LIST_COUNT=6 ./run.sh restart
KEEP=1 ./run.sh concurrency        # leave it up and poke at it
```

`./run.sh` with no argument runs the baseline scenario, so
`LIST_COUNT=20 ./run.sh` keeps working.

## Re-checking a kept stack

`KEEP=1` leaves the last scenario running. `make integration-check` re-runs the
assertions without waiting; use the `CHECK_*` variables to match the scenario:

```bash
CHECK_BASELINE_COUNT=40 CHECK_LIST_COUNT=50 CHECK_NEW_EMAILS=2 \
  CHECK_CONSISTENCY=1 make integration-check

# two-upstream stack from a KEEP=1 restart run
CHECK_LIST_COUNT=40 CHECK_LIST2_COUNT=20 CHECK_CONSISTENCY=1 make integration-check
```

## Requirements

`docker compose` (v2) **or** `podman-compose`; `run.sh` (driven by `make`)
detects which one is available. No host ports are published and no host paths
are mounted; everything is driven through `compose exec` and compose named
volumes.

podman-specific configuration lives in `compose.podman.yaml` and is added
automatically when the compose command is podman-compose. It sets
`userns_mode: keep-id`, which rootless podman needs so the container user keeps
ownership of the named volumes (Docker rejects that key, hence the separate
file).

State lives in the compose project's named volumes, which `run.sh` removes
before every scenario (`compose down --volumes`) so each run starts clean:

```text
<project>_upstream-data    generated inboxes served by the fake upstream
<project>_stack-data       the controller's /data (mirror, extindex, ...)
<project>_stack-configs    the controller's /configs (rendered configs)
```

The only file on the host is diagnostics (gitignored `.state/`):

```text
.state/failure.log   collected when a run fails (uploaded by CI)
```

## Troubleshooting

**`still waiting for upstream manifest`.** This is expected for the first
minute or two: the upstream container generates every inbox on disk before it
starts serving. The wait line shows what is happening, for example:

```text
==> still waiting for upstream manifest (1738s left) [pistack-integration_upstream_1 Up 35 seconds · 214/360 lists generated]
```

If the container is not `Up`, `run.sh` stops waiting immediately, prints its
state and dumps `compose logs` (plus `/state`, the rendered config, the mirror
count and per-task supervisor logs) to `.state/failure.log`. Common causes:

- `bash: /seed/entrypoint.sh: No such file or directory` (exit 127) means the
  container is *not* running the test image (which has the seed scripts baked
  in). Rebuild with `./run.sh` instead of `SKIP_BUILD=1`, or clear a stale
  `ITEST_IMAGE` override.
- `Permission denied` writing `/data` — the container uid does not own the
  volume. With rootless podman this means the podman overrides were not
  applied: run `./run.sh` (or `make integration-test`) rather than
  `podman-compose up` directly, since run.sh adds `compose.podman.yaml`
  (`userns_mode: keep-id`, skipped automatically for rootful podman).
- `inbox 'list_N' is missing …` in the upstream log means the seed produced a
  half-written inbox (the layout is checked right after each inbox is created).
  This is the test failing *fast* on purpose: the same state would otherwise
  show up minutes later as a short `/manifest.js.gz`, a mirror missing lists,
  and `fatal: not a git repository: /data/list_N` in the upstream log.

**`Verifying the upstream advertises all N inboxes` fails.** `run.sh` fetches
`/manifest.js.gz` from the upstream *before* starting the controller and checks
it lists every inbox, so a partial manifest stops the run immediately instead
of timing out after the index never settles. A partial manifest here usually
means the upstream seed left broken inboxes (see above) or the on-demand
manifest generation is being interrupted; re-run and check `.state/failure.log`
for the upstream's own `fatal:`/`E:` lines.

**`unrecognized arguments: -a`** comes from an old `podman-compose` when `ps`
is called with `-a`. `run.sh` handles this (podman-compose always lists exited
containers itself); calling `podman-compose ps -a` by hand does not.

**Incremental: `timed out … requires >= 2 run(s)`.** The second cycle starts
after `INC_INTERVAL` (60s by default); raise `ITEST_TIMEOUT` if the second
index pass is slow, and check `index_upstream`/`grok_extindex` run counts in
`.state/failure.log`.

**Concurrency: `no grok-pull/index overlap observed`.** The pull interval was
too long relative to the index pass, or the index ran out of work. Lower
`CONC_INTERVAL` or raise `CONC_LIST_COUNT` so an index pass outlasts one pull
interval; `ITEST_OVERLAP_TIMEOUT` bounds the wait.

**Restart: `supervisor is missing tasks: ['grokmirror_upstream2', ...]`.** The
controller restarted but read a single-upstream config, so
`/configs/configs.yaml` was not replaced (or was replaced with a config whose
`mirroring:` list has one entry). The scenario installs
`/configs-two.yaml`; check the phase 3 log line and the file inside the
container (`compose exec public-inbox-stack cat /configs/configs.yaml`).

**Restart: `upstream2` never becomes ready.** Its container seeds its own
volume on first start, so the first `wait_for upstream2 manifest` takes as long
as any seeding. `run.sh` shows `n/m lists generated` progress for it too; if the
container is `Exited`, check that `UP2_LIST_COUNT`/`UP2_PREFIX` were exported
(`run.sh` does this) and that the volume is empty (`./run.sh clean`).

**Where do the progress numbers come from?** `run.sh` counts `/data/list_*`
inside the upstream container while waiting (`compose exec`), so it works the
same on a laptop and on a CI runner. Following the container logs directly
works too: `podman-compose logs -f upstream`.

## Scale and runtime

360 lists with `INDEX_LEVEL=basic` is the baseline default because it is close
to the production lore.kernel.org mirror that surfaced the original bug. The
incremental, concurrency and restart scenarios use smaller sets so the whole
`full` profile stays CI-friendly; the first build of the controller image
(compiling public-inbox and its Perl dependencies) dominates the very first
run. The restart scenario uses the default 3600s pull interval on purpose: a
restart starts a fresh tinySupervisor, whose counters begin at zero, so every
phase needs exactly one pull -> index -> extindex cycle rather than a short
interval.

## CI

Both forges run the same profiles:

| Pipeline | Profile | Job |
| --- | --- | --- |
| `.github/workflows/integration-test.yaml` | `smoke` on pull requests, `full` on `main`/manual dispatch | GitHub-hosted runner |
| `.gitlab-ci/integration-test.yml` | `smoke` on merge requests, `full` on the default branch, manual otherwise | self-hosted runner, docker socket mounted |

Both upload `.state/failure.log` (the collected diagnostics) when a run fails.

The GitLab job drives the runner's docker daemon through
`/var/run/docker.sock`, the way the MailingListsHeritage jobs do. Because the
suite mounts nothing from the checkout (fixtures are baked into the test image,
state lives in named volumes), no host path has to match the job container —
only the socket. Two things follow from sharing one daemon between jobs and
pipelines:

- the job sets a per-pipeline `COMPOSE_PROJECT_NAME`, so concurrent runs never
  delete each other's containers or volumes (which are namespaced by the
  project name);
- the jobs are serialized with `resource_group`, because they build the same
  image tags (`pistack-integration:base`, `pistack-integration:ci`).
