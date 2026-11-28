#!/usr/bin/env bash
# End-to-end integration tests for mirroring, indexing and serving.
#
# Scenarios (all use the real controller image against a generated upstream):
#
#   baseline      N lists mirrored -> indexed -> served
#   incremental   after the first cycle, add lists and messages to the
#                 upstream; the second pull/index cycle must pick both up and
#                 the mirror must stay consistent with the upstream
#   concurrency   a short pull interval makes grok-pull run while an index or
#                 extindex is still running; the stack must stay healthy and
#                 converge
#   restart       restart the controller over an already-mirrored stack, then
#                 add a second upstream and restart again with the
#                 two-upstream config; both sources must be served and stay
#                 consistent
#
# Usage:
#
#   ./run.sh                      # baseline only (LIST_COUNT, default 360)
#   ./run.sh baseline             # same
#   ./run.sh incremental          # incremental scenario
#   ./run.sh concurrency          # concurrency scenario
#   ./run.sh restart              # restart + second upstream scenario
#   ./run.sh full                 # all four (large scale)
#   ./run.sh smoke                # all four (small scale)
#   ./run.sh check                # re-run assertions on a KEEP=1 stack
#   ./run.sh clean                # remove containers and state
#
#   LIST_COUNT=20 ./run.sh        # smaller baseline
#   INC_LIST_COUNT=20 ADD_LIST_COUNT=5 NEW_EMAILS_PER_LIST=2 ./run.sh incremental
#   CONC_LIST_COUNT=30 CONC_INTERVAL=3 ./run.sh concurrency
#   RESTART_LIST_COUNT=12 UP2_LIST_COUNT=6 ./run.sh restart
#   KEEP=1 ./run.sh               # leave the last stack up
#   SKIP_BUILD=1 ./run.sh         # reuse an existing image
#   COMPOSE="podman-compose" ./run.sh   # force a specific compose command
#
# Works with `docker compose` (v2) and `podman-compose`; the podman-specific
# overrides are added automatically (see compose.podman.yaml). Nothing is
# bind-mounted from the checkout: the fixtures live in the test image and all
# state in compose named volumes, so the same commands work on a laptop and on
# a CI runner whose docker daemon cannot see the job's working directory.
#
# The heavy lifting (waiting + assertions) lives in checks.py, which runs
# inside the controller container so it sees the same files and endpoints the
# controller does.
set -euo pipefail

cd "$(dirname "$0")"

# -- scenario scale --------------------------------------------------------
# Per scenario and profile: "<lists> <added lists> <new messages> <interval>".
# Any of them can be overridden with the env variables listed below.
profile_values() { # profile_values <scenario>
	case "${PROFILE}:$1" in
		full:baseline) echo "360 0 0 3600" ;;
		smoke:baseline) echo "20 0 0 3600" ;;
		full:incremental) echo "40 10 2 60" ;;
		smoke:incremental) echo "20 5 2 60" ;;
		full:concurrency) echo "150 0 0 3" ;;
		smoke:concurrency) echo "60 0 0 3" ;;
		*) return 1 ;;
	esac
}

scenario_scale() { # scenario_scale <scenario>; sets SCALE_LISTS/_ADD/_NEW/_INTERVAL
	local values
	values=$(profile_values "$1") ||
		die "unknown scenario '$1' (expected baseline, incremental or concurrency)"
	read -r SCALE_LISTS SCALE_ADD SCALE_NEW SCALE_INTERVAL <<<"$values"

	case "$1" in
		baseline)
			SCALE_LISTS=${LIST_COUNT:-$SCALE_LISTS}
			;;
		incremental)
			SCALE_LISTS=${INC_LIST_COUNT:-$SCALE_LISTS}
			SCALE_ADD=${ADD_LIST_COUNT:-$SCALE_ADD}
			SCALE_NEW=${NEW_EMAILS_PER_LIST:-$SCALE_NEW}
			SCALE_INTERVAL=${INC_INTERVAL:-$SCALE_INTERVAL}
			;;
		concurrency)
			SCALE_LISTS=${CONC_LIST_COUNT:-$SCALE_LISTS}
			SCALE_INTERVAL=${CONC_INTERVAL:-$SCALE_INTERVAL}
			;;
	esac
}

# The restart scenario has its own shape: one source at first, then a second
# one. Both feed the same controller, so the second upstream's inboxes use a
# different name prefix (the public-inbox config is shared by every source).
restart_scale() { # restart_scale; sets RESTART_LISTS/_UP2/_INTERVAL/_PREFIX
	local default_up2
	case "$PROFILE" in
		full) RESTART_LISTS=40 default_up2=20 ;;
		smoke) RESTART_LISTS=12 default_up2=6 ;;
		*) die "unknown profile '$PROFILE' (expected full or smoke)" ;;
	esac
	RESTART_LISTS=${RESTART_LIST_COUNT:-$RESTART_LISTS}
	RESTART_UP2=${UP2_LIST_COUNT:-$default_up2}
	RESTART_INTERVAL=${RESTART_INTERVAL:-3600}
	UP2_PREFIX=${UP2_PREFIX:-other_}
	# SCALE_LISTS drives the seeding progress line of the first upstream.
	SCALE_LISTS=$RESTART_LISTS
}

INDEX_LEVEL=${INDEX_LEVEL:-basic}
ITEST_TIMEOUT=${ITEST_TIMEOUT:-2400}
ITEST_OVERLAP_TIMEOUT=${ITEST_OVERLAP_TIMEOUT:-180}
ITEST_HTTP_RETRY_TIMEOUT=${ITEST_HTTP_RETRY_TIMEOUT:-30}
KEEP=${KEEP:-0}
SKIP_BUILD=${SKIP_BUILD:-0}
STATE_DIR=${STATE_DIR:-$PWD/.state}
ITEST_IMAGE=${ITEST_IMAGE:-pistack-integration:local}
MESSAGES_PER_LIST=${MESSAGES_PER_LIST:-3}
# Seconds to wait for the upstream to seed+serve and for the controller to
# expose /state. Overridable for slow machines / large LIST_COUNT.
UPSTREAM_TIMEOUT=${UPSTREAM_TIMEOUT:-1800}
CONTROLLER_TIMEOUT=${CONTROLLER_TIMEOUT:-600}
POLL_INTERVAL=${POLL_INTERVAL:-5}
STATUS_INTERVAL=${STATUS_INTERVAL:-30}

# Image is built once per run.sh invocation, not once per scenario.
IMAGE_BUILT=0

# Repository root (this script lives in tests/integration).
REPO_ROOT=$(cd ../.. && pwd)
# The controller image, built from the repository Containerfile; the test image
# only adds the fixtures on top of it.
ITEST_BASE_IMAGE=${ITEST_BASE_IMAGE:-pistack-integration:base}

GID=${GID:-$(id -g)}
export MESSAGES_PER_LIST INDEX_LEVEL ITEST_TIMEOUT ITEST_OVERLAP_TIMEOUT
export ITEST_HTTP_RETRY_TIMEOUT

export STATE_DIR ITEST_IMAGE ITEST_BASE_IMAGE POLL_INTERVAL STATUS_INTERVAL
export UID GID

log() { printf '==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# -- compose command -------------------------------------------------------

if [[ -z ${COMPOSE:-} ]]; then
	if docker compose version >/dev/null 2>&1; then
		COMPOSE="docker compose"
	elif command -v docker-compose >/dev/null 2>&1; then
		COMPOSE="docker-compose"
	elif command -v podman-compose >/dev/null 2>&1; then
		COMPOSE="podman-compose"
	else
		die "no usable compose command (need 'docker compose' v2, docker-compose or podman-compose)"
	fi
fi
read -r -a COMPOSE_CMD <<<"$COMPOSE"

# Container engine used for the base image build (compose builds the test image
# on top of it). containers.mk passes this in from make; fall back to docker.
CONTAINER=${CONTAINER:-docker}
read -r -a CONTAINER_CMD <<<"$CONTAINER"

# Compose files: the base file plus the podman-only overrides. Rootless podman
# maps container uids to subordinate host uids, so `userns_mode: keep-id` keeps
# the container user identical to the invoking user and the named volumes
# writable. Docker and rootful podman reject that key, hence the separate file.
podman_is_rootful() {
	# `--userns=keep-id` is rootless-only, and podman cannot change mode per
	# invocation: a rootful podman is one started by root, i.e. this test
	# running as root.
	[[ $(id -u) -eq 0 ]]
}

COMPOSE_FILES=(-f compose.yaml)
if [[ $COMPOSE == *podman* ]]; then
	if podman_is_rootful; then
		log "podman runs as root: not using compose.podman.yaml (keep-id is rootless-only)"
	else
		COMPOSE_FILES+=(-f compose.podman.yaml)
	fi
fi
if [[ -n ${COMPOSE_EXTRA_FILES:-} ]]; then
	read -r -a _extra <<<"$COMPOSE_EXTRA_FILES"
	COMPOSE_FILES+=("${_extra[@]}")
fi

compose() { "${COMPOSE_CMD[@]}" "${COMPOSE_FILES[@]}" "$@"; }

# `podman-compose ps` always lists exited containers itself and rejects `-a`,
# while `docker compose ps` needs it to show them.
PS_FLAGS=()
if [[ $COMPOSE != *podman* ]]; then
	PS_FLAGS=(-a)
fi

# -- state ----------------------------------------------------------------

# State lives in compose-managed named volumes (upstream-data, stack-data,
# stack-configs); the per-scenario dotenv overrides are written by the
# controller's command from the environment run.sh exports here. Only
# diagnostics stay on the host ($STATE_DIR/failure.log).
prepare_state() { # prepare_state <pull-interval-seconds>
	log "Resetting stack state (fresh named volumes)"
	compose down --volumes --remove-orphans >/dev/null 2>&1 || true
	mkdir -p "$STATE_DIR"
	export MIRRORING_0_INTERVAL=$1
}

# One line per container of the service, e.g. "pistack-integration_upstream_1 Up 3 seconds".
#
# The match is anchored on the service-name separators ("-" for docker
# compose, "_" for podman-compose) plus the replica number, because a plain
# substring match would also return the `upstream2` container when asked about
# `upstream`, and vice versa.
service_status() { # service_status <service>
	compose ps "${PS_FLAGS[@]}" --format '{{.Names}} {{.Status}}' 2>/dev/null |
		grep -E "[_-]${1}[_-][0-9]+ " || true
}

# True when the service's container is no longer running (exited/dead/missing).
service_dead() { # service_dead <service>
	local line
	line=$(service_status "$1")
	[[ -z $line ]] && return 0
	grep -Eq 'Exited|Dead' <<<"$line"
}

# Seeding takes a while (a few hundred inboxes are created on disk), and its
# progress only shows up in the container logs. The inboxes live in a named
# volume, so count them through the container to keep the wait informative.
seed_progress() { # seed_progress <service>
	local total prefix=list_ done_count
	case "$1" in
		upstream)
			total=${SCALE_LISTS:-0}
			;;
		upstream2)
			total=${RESTART_UP2:-0}
			prefix=${UP2_PREFIX:-other_}
			;;
		*)
			return 0
			;;
	esac
	done_count=$(compose exec -T "$1" sh -c \
		"ls -d /data/${prefix}* 2>/dev/null | wc -l" 2>/dev/null | tr -d ' \r') || true
	printf ' · %s/%s lists generated' "${done_count:-0}" "$total"
}

wait_for() { # wait_for <label> <timeout-seconds> <service> <command...>
	local label=$1 timeout=$2 service=$3
	shift 3
	local started deadline now last status progress
	started=$(date +%s)
	deadline=$((started + timeout))
	last=$started

	until "$@" >/dev/null 2>&1; do
		# A container that died will never become ready: stop waiting and let
		# the EXIT trap dump its logs instead of burning the whole timeout.
		if service_dead "$service"; then
			status=$(service_status "$service")
			printf 'ERROR: %s container is not running: %s\n' \
				"$service" "${status:-<missing>}" >&2
			return 1
		fi

		now=$(date +%s)
		if ((now >= deadline)); then
			printf 'ERROR: timed out after %ss waiting for %s\n' "$timeout" "$label" >&2
			return 1
		fi
		if ((now - last >= STATUS_INTERVAL)); then
			status=$(service_status "$service")
			progress=$(seed_progress "$service")
			log "still waiting for $label ($((deadline - now))s left) [${status:-container missing}${progress}]"
			last=$now
		fi
		sleep "$POLL_INTERVAL"
	done
	log "$label ready after $(( $(date +%s) - started ))s"
}

# Verify the upstream manifest lists every expected inbox, failing fast instead
# of letting grok-pull mirror a partial manifest and the suite time out 40
# minutes later.  Runs checks.py *inside the upstream container* (which has the
# same image), because the controller container is not started yet.  The first
# source's inbox prefix is always `list_` (checks.py hardcodes it).
upstream_manifest_check() { # upstream_manifest_check <service> <count>
	local service=$1 count=$2
	compose exec -T "$service" python3 /checks/checks.py \
		--upstream-only \
		--list-count "$count" \
		--upstream http://localhost:8080
}

upstream_ready() {
	compose exec -T upstream curl -fsS -o /dev/null http://localhost:8080/manifest.js.gz
}

upstream2_ready() {
	compose exec -T upstream2 curl -fsS -o /dev/null http://localhost:8080/manifest.js.gz
}

supervisor_ready() {
	compose exec -T public-inbox-stack curl -fsS -o /dev/null http://localhost:8081/state
}

# Restart the controller in place (same volumes, fresh process).
#
# `compose restart` re-runs the container command, so the controller re-renders
# its configs and starts a new tinySupervisor with in-memory counters at zero:
# the assertions that follow wait for one full pull -> index -> extindex cycle
# *after* the restart. It does not re-evaluate depends_on, so the second
# upstream is not started by a restart (the scenario starts it explicitly).
restart_controller() {
	log "Restarting the controller"
	compose restart public-inbox-stack >/dev/null
	wait_for "controller /state" "$CONTROLLER_TIMEOUT" public-inbox-stack supervisor_ready
}

# -- stack lifecycle -------------------------------------------------------

ensure_image() {
	if ((IMAGE_BUILT)); then
		return 0
	fi
	if [[ $SKIP_BUILD == 1 ]]; then
		log "Skipping image build (SKIP_BUILD=1)"
	else
		for fixture in tests/integration/Containerfile tests/integration/configs.yaml \
			tests/integration/checks.py tests/integration/seed/entrypoint.sh; do
			[[ -e $REPO_ROOT/$fixture ]] ||
				die "missing fixture '$fixture' (is it committed? check .gitignore)"
		done
		# Two steps: the production image, then the fixtures on top of it.
		# Building with the engine directly (instead of `compose build` for
		# both) keeps the test image dependent on a tag we control.
		log "Building $ITEST_BASE_IMAGE (controller image)"
		"${CONTAINER_CMD[@]}" build -f "$REPO_ROOT/Containerfile" \
			-t "$ITEST_BASE_IMAGE" "$REPO_ROOT"
		log "Building $ITEST_IMAGE (test fixtures)"
		compose build
	fi
	IMAGE_BUILT=1
}

# Start the upstream and the controller with the given pull interval.
stack_up() { # stack_up <lists> <interval>
	local lists=$1 interval=$2
	prepare_state "$interval"

	log "Starting upstream ($lists lists x $MESSAGES_PER_LIST messages)"
	log "The upstream generates all inboxes first (a few minutes for $lists);"
	log "follow its progress with: $COMPOSE ${COMPOSE_FILES[*]} logs -f upstream"
	compose up -d --remove-orphans upstream
	wait_for "upstream manifest" "$UPSTREAM_TIMEOUT" upstream upstream_ready
	log "Verifying the upstream advertises all $lists inboxes"
	upstream_manifest_check upstream "$lists"

	log "Starting the controller (mirror + index $lists lists, pull every ${interval}s)"
	compose up -d --remove-orphans public-inbox-stack
	wait_for "controller /state" "$CONTROLLER_TIMEOUT" public-inbox-stack supervisor_ready
}

# Assertions run inside the controller container, where the data, configs and
# both HTTP endpoints are reachable.
checks() {
	compose exec -T public-inbox-stack python3 /checks/checks.py "$@"
}

# -- scenarios -------------------------------------------------------------

scenario_baseline() {
	scenario_scale baseline
	log "Scenario 'baseline': $SCALE_LISTS lists"
	ensure_image
	stack_up "$SCALE_LISTS" 3600
	log "Asserting mirroring, indexing and serving"
	checks --list-count "$SCALE_LISTS" --timeout "$ITEST_TIMEOUT"
}

scenario_incremental() {
	scenario_scale incremental
	local total=$((SCALE_LISTS + SCALE_ADD))
	log "Scenario 'incremental': $SCALE_LISTS lists, then +$SCALE_ADD lists and"
	log "  +$SCALE_NEW message(s) per existing list (pull every ${SCALE_INTERVAL}s)"
	ensure_image
	stack_up "$SCALE_LISTS" "$SCALE_INTERVAL"

	log "Phase 1: the initial lists must be served before mutating"
	checks --list-count "$SCALE_LISTS" --timeout "$ITEST_TIMEOUT"

	log "Phase 2: mutating the upstream (+$SCALE_ADD lists, +$SCALE_NEW msgs/list)"
	compose exec -T upstream perl /seed/mutate.pl \
		--baseline-count "$SCALE_LISTS" \
		--add-lists "$SCALE_ADD" \
		--add-emails "$SCALE_NEW"

	log "Phase 3: waiting for the second pull/index/extindex cycle"
	checks --list-count "$total" \
		--baseline-count "$SCALE_LISTS" \
		--new-emails "$SCALE_NEW" \
		--min-cycle 2 \
		--consistency \
		--timeout "$ITEST_TIMEOUT"
}

scenario_concurrency() {
	scenario_scale concurrency
	local new=${CONC_NEW_EMAILS:-2}
	log "Scenario 'concurrency': $SCALE_LISTS lists, pull every ${SCALE_INTERVAL}s"
	ensure_image
	stack_up "$SCALE_LISTS" "$SCALE_INTERVAL"

	log "Phase 1: waiting for a grok-pull to overlap an index/extindex run"
	checks --overlap-detect --overlap-timeout "$ITEST_OVERLAP_TIMEOUT"

	# Mutating while pulls keep running forces the pull to actually fetch (it
	# holds the repository locks) during an index pass, which is the window the
	# indexer has to survive.
	log "Phase 2: mutating the upstream (+$new messages per list) under load"
	compose exec -T upstream perl /seed/mutate.pl \
		--baseline-count "$SCALE_LISTS" \
		--add-lists 0 \
		--add-emails "$new"

	log "Phase 3: the stack must still converge, re-index and match the upstream"
	checks --list-count "$SCALE_LISTS" \
		--new-emails "$new" \
		--consistency \
		--timeout "$ITEST_TIMEOUT"
}

scenario_restart() {
	restart_scale
	log "Scenario 'restart': $RESTART_LISTS lists, one controller restart, then"
	log "  +$RESTART_UP2 lists from a second upstream (prefix '${UP2_PREFIX}')"
	log "  and a restart with the two-upstream config"
	ensure_image
	stack_up "$RESTART_LISTS" "$RESTART_INTERVAL"

	log "Phase 1: the first upstream must be mirrored, indexed and served"
	checks --list-count "$RESTART_LISTS" \
		--consistency \
		--timeout "$ITEST_TIMEOUT"

	# Restarting must be a no-op for the data: nothing re-clones, nothing is
	# lost, and the fresh process pulls/indexes the same refs again.
	log "Phase 2: restarting with an unchanged upstream and config"
	restart_controller
	checks --list-count "$RESTART_LISTS" \
		--consistency \
		--timeout "$ITEST_TIMEOUT"

	log "Phase 3: starting a second upstream with $RESTART_UP2 lists"
	# The scale is passed to this one compose call instead of being exported:
	# exporting it would make the value look like a user override to
	# restart_scale() if another scenario ran in the same process.
	UP2_LIST_COUNT="$RESTART_UP2" UP2_PREFIX="$UP2_PREFIX" compose up -d upstream2
	wait_for "upstream2 manifest" "$UPSTREAM_TIMEOUT" upstream2 upstream2_ready

	log "Phase 3: installing the two-upstream config (configs-two.yaml)"
	compose exec -T public-inbox-stack cp /configs-two.yaml /configs/configs.yaml

	log "Phase 4: restarting with both upstreams configured"
	restart_controller
	log "Phase 4: both sources must be mirrored, indexed and served"
	checks --list-count "$RESTART_LISTS" \
		--list2-count "$RESTART_UP2" \
		--consistency \
		--timeout "$ITEST_TIMEOUT"
}

run_scenarios() { # run_scenarios <profile> <scenario...>
	PROFILE=$1
	shift
	(( $# > 0 )) || die "no scenarios requested"

	local scenario index=0
	for scenario in "$@"; do
		if ((index > 0)); then
			log "Tearing down before scenario '$scenario'"
			compose down --remove-orphans >/dev/null 2>&1 || true
		fi
		"scenario_$scenario"
		index=$((index + 1))
	done
}

# -- diagnostics / teardown ------------------------------------------------

collect_diagnostics() {
	local out="$STATE_DIR/failure.log"
	mkdir -p "$STATE_DIR"
	log "Collecting diagnostics into $out"
	{
		echo "=== compose command: $COMPOSE ${COMPOSE_FILES[*]}"
		echo "=== containers"
		compose ps "${PS_FLAGS[@]}" --format '{{.Names}} {{.Status}}' || true
		echo
		echo "=== supervisor /state"
		compose exec -T public-inbox-stack curl -sS http://localhost:8081/state || true
		echo
		echo "=== rendered public-inbox config (inbox sections)"
		compose exec -T public-inbox-stack \
			git config -f /configs/pi-configs/config --get-regexp \
			'^publicinbox\..*\.inboxdir$' || true
		echo
		echo "=== mirror toplevel"
		compose exec -T public-inbox-stack sh -c \
			'ls /data/mirror/upstream 2>/dev/null | wc -l' || true
		echo
		echo "=== tinysupervisor task logs (last 60 lines each)"
		compose exec -T public-inbox-stack sh -c \
			'for f in /tmp/tinysup/log/*/*.log; do echo "--- $f"; tail -n 60 "$f"; done' || true
		echo
		echo "=== controller logs (tail 200)"
		compose logs --no-color --tail 200 public-inbox-stack || true
		echo
		echo "=== upstream logs (tail 200)"
		compose logs --no-color --tail 200 upstream || true
	} >"$out" 2>&1 || true
}

cleanup() {
	local rc=$?
	if ((rc != 0)); then
		collect_diagnostics || true
		echo
		log "Last 80 lines of $STATE_DIR/failure.log:"
		tail -n 80 "$STATE_DIR/failure.log" 2>/dev/null || true
	fi

	if [[ $KEEP == 1 ]]; then
		log "KEEP=1: leaving the stack running"
		log "  re-run assertions: (cd tests/integration && make integration-check)"
		log "  inspect:           $COMPOSE ${COMPOSE_FILES[*]} exec -T public-inbox-stack sh"
		log "  logs:              $COMPOSE ${COMPOSE_FILES[*]} logs -f"
		log "  stop:              (cd tests/integration && make integration-test-clean)"
	else
		log "Tearing down"
		compose down --volumes --remove-orphans >/dev/null 2>&1 || true
	fi
	exit $rc
}

# Re-run the assertions against a stack left up by `KEEP=1 run`.
#
# CHECK_* mirror the scenario knobs so a kept incremental/concurrency/restart
# stack can be re-checked without restarting it:
#   CHECK_LIST_COUNT, CHECK_LIST2_COUNT, CHECK_BASELINE_COUNT,
#   CHECK_NEW_EMAILS, CHECK_CONSISTENCY
check_only() {
	local lists=${CHECK_LIST_COUNT:-${LIST_COUNT:-360}}
	local args=(--list-count "$lists" --no-wait)
	[[ -n ${CHECK_LIST2_COUNT:-} ]] && args+=(--list2-count "$CHECK_LIST2_COUNT")
	[[ -n ${CHECK_BASELINE_COUNT:-} ]] && args+=(--baseline-count "$CHECK_BASELINE_COUNT")
	[[ -n ${CHECK_NEW_EMAILS:-} ]] && args+=(--new-emails "$CHECK_NEW_EMAILS")
	[[ ${CHECK_CONSISTENCY:-0} == 1 ]] && args+=(--consistency)
	log "Re-checking $lists lists (no waiting)"
	checks "${args[@]}"
}

# Remove the stack and its state (containers are not deleted on KEEP=1 runs).
clean_all() {
	log "Removing the integration-test stack and $STATE_DIR"
	compose down --volumes --remove-orphans >/dev/null 2>&1 || true
	rm -rf "$STATE_DIR"
}

# Allow the helpers to be sourced by tests without running the whole suite.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
	trap cleanup EXIT
	case ${1:-run} in
		run | baseline) run_scenarios full baseline ;;
		incremental) run_scenarios full incremental ;;
		concurrency) run_scenarios full concurrency ;;
		restart) run_scenarios full restart ;;
		full) run_scenarios full baseline incremental concurrency restart ;;
		smoke) run_scenarios smoke baseline incremental concurrency restart ;;
		check) check_only ;;
		clean) clean_all ;;
		*) die "unknown mode '${1}' (expected: run, baseline, incremental, concurrency, restart, full, smoke, check or clean)" ;;
	esac
fi
