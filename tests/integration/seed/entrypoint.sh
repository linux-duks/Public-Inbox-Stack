#!/bin/bash
# Entrypoint of the integration-test "upstream" container.
#
# Seeds a throwaway public-inbox instance with LIST_COUNT generated v2 inboxes
# (once per /data volume) and then serves it with public-inbox-netd, so the
# stack under test can mirror it exactly like lore.kernel.org.
set -euo pipefail

LIST_COUNT=${LIST_COUNT:-360}
LIST_PREFIX=${LIST_PREFIX:-list_}
MESSAGES_PER_LIST=${MESSAGES_PER_LIST:-3}
SEED_ROOT=${SEED_ROOT:-/data}
LISTEN_PORT=${LISTEN_PORT:-8080}
export LIST_COUNT LIST_PREFIX MESSAGES_PER_LIST SEED_ROOT

mkdir -p "$SEED_ROOT"

# Fail with an actionable message instead of a stray EACCES deep inside perl:
# the compose volume mounted at $SEED_ROOT must be writable by the uid this
# container runs as. Its ownership comes from the test image (built with
# USER_ID/GROUP_ID), so a mismatch means the image was built for another uid or
# the container user was overridden. Rootless podman also maps that uid to a
# subordinate host uid unless userns_mode: keep-id is set (run.sh adds
# compose.podman.yaml for podman).
if ! { : >"$SEED_ROOT/.write-test"; } 2>/dev/null; then
	cat >&2 <<-EOM
		ERROR: ${SEED_ROOT} is not writable as uid $(id -u):$(id -g).
		       The integration test uses a compose named volume there, owned by
		       the uid baked into the test image. Rebuild it for this user with
		       ./run.sh (it passes USER_ID/GROUP_ID and adds compose.podman.yaml
		       automatically for podman) instead of calling the compose command
		       directly.
	EOM
	exit 1
fi
rm -f "$SEED_ROOT/.write-test"

if [[ ! -f "$SEED_ROOT/.seeded" ]]; then
	echo "==> Seeding ${LIST_COUNT} inboxes (prefix '${LIST_PREFIX}') in ${SEED_ROOT}"
	perl /seed/generate_lists.pl
	touch "$SEED_ROOT/.seeded"
else
	echo "==> Re-using ${SEED_ROOT} (already seeded)"
fi

echo "==> Serving ${SEED_ROOT} on http://0.0.0.0:${LISTEN_PORT}"
exec public-inbox-netd -l "http://0.0.0.0:${LISTEN_PORT}"
