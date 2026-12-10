 #!/bin/bash
# Run the Python e2e/function and flow suites against the *debug* module without
# touching any FalkorDB/Redis/Valkey that is already running on this machine
# (e.g. a system service on 6379).
#
#   ./run-tests-local.sh            # e2e + function tests, then flow tests
#   ./run-tests-local.sh pytest     # only the pytest suites
#   ./run-tests-local.sh flow       # only the flow tests
#
# Env: RELEASE=1 (use target/release), FALKORDB_SERVER=redis|valkey (default
# valkey), TEST=<path[:name]> (narrow the flow tests, see flow.sh),
# FAIL_FAST=1 (see flow.sh), PYTEST_ARGS="..." (extra pytest args).
#
# - pytest suites: a server with the module is started on a free port and
#   tests/common.py is pointed at it (FALKORDB_PORT + EXISTING_ENV=1).
# - flow tests: RLTest spawns its own servers, worker i on <base> + 30*i, and
#   the tests connect to env.port. <base> defaults to 6379, where a system
#   service may listen, so a base with a fully free port range is passed via
#   --redis-port.
# Everything runs in its own process group, which is killed on exit, so no
# server or RLTest worker outlives the script.

set -u
cd "$(dirname "$0")" || exit 1
ROOT="$PWD"

WHAT="${1:-all}"
case "$WHAT" in all | pytest | flow) ;; *)
    echo "usage: $0 [all|pytest|flow]" >&2
    exit 2
    ;;
esac

SERVER="${FALKORDB_SERVER:-valkey}"
case "$SERVER" in redis | valkey) ;; *)
    echo "FALKORDB_SERVER must be redis or valkey, not '$SERVER'" >&2
    exit 2
    ;;
esac

if [[ "$(uname -s)" == "Darwin" ]]; then LIB=libfalkordb.dylib; else LIB=libfalkordb.so; fi
if [[ "${RELEASE:-}" == 1 ]]; then PROFILE=release; else PROFILE=debug; fi
MODULE="$ROOT/target/$PROFILE/$LIB"
if [[ ! -f "$MODULE" ]]; then
    echo "$MODULE not found; build first (CC=clang CXX=clang++ cargo build)" >&2
    exit 1
fi

# shellcheck disable=SC1091
source venv/bin/activate 2>/dev/null || source /data/venv/bin/activate || exit 1

# Run in our own process group so the EXIT trap can reap every child.
# (-w: wait and propagate the exit status; skipped where setsid is missing.)
if [[ -z "${RUN_TESTS_LOCAL_PGRP:-}" ]] && command -v setsid >/dev/null; then
    export RUN_TESTS_LOCAL_PGRP=1
    exec setsid -w bash "$0" "$@"
fi

WORKDIR="$(mktemp -d /tmp/falkordb-tests.XXXXXX)"
SERVER_PID=""
cleanup() {
    trap - EXIT INT TERM
    [[ -n "$SERVER_PID" ]] && kill "$SERVER_PID" 2>/dev/null
    # Whatever is left in this process group (RLTest workers, servers), but not
    # this script itself.
    local sig pids
    for sig in TERM KILL; do
        pids="$(pgrep -g $$ | grep -vx "$$")"
        # shellcheck disable=SC2086
        [[ -n "$pids" ]] && kill -"$sig" $pids 2>/dev/null
        [[ $sig == TERM ]] && sleep 1
    done
    rm -rf "$WORKDIR"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

free_port() {
    python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'
}

# Lowest port B (random, 20000-60000) such that every port in
# [B + 30*i, B + 30*i + 29], i < $1, is currently free.
free_port_range() {
    python3 - "$1" <<'EOF'
import random, socket, sys
jobs = int(sys.argv[1])
def free(p):
    for fam, addr in ((socket.AF_INET, "127.0.0.1"), (socket.AF_INET6, "::1")):
        s = socket.socket(fam)
        try:
            s.bind((addr, p))
        except OSError as e:
            if fam == socket.AF_INET or e.errno != 99:  # no IPv6 address: ignore
                return False
        finally:
            s.close()
    return True
for _ in range(200):
    base = random.randrange(20000, 60000 - 30 * jobs)
    if all(free(base + o) for o in range(30 * jobs)):
        print(base)
        sys.exit(0)
sys.exit(1)
EOF
}

RC=0

if [[ "$WHAT" == all || "$WHAT" == pytest ]]; then
    PORT="$(free_port)"
    echo ">> starting $SERVER-server with $MODULE on 127.0.0.1:$PORT"
    "$SERVER-server" --port "$PORT" --bind 127.0.0.1 --save "" --appendonly no \
        --dir "$WORKDIR" --logfile "$WORKDIR/server.log" \
        --enable-debug-command yes --enable-protected-configs yes \
        --loadmodule "$MODULE" >/dev/null 2>&1 &
    SERVER_PID=$!

    for _ in $(seq 1 300); do
        if python3 - "$PORT" <<'EOF' 2>/dev/null
import socket, sys
s = socket.create_connection(("127.0.0.1", int(sys.argv[1])), timeout=1)
s.sendall(b"PING\r\n")
sys.exit(0 if s.recv(16).startswith(b"+PONG") else 1)
EOF
        then READY=1; break; fi
        kill -0 "$SERVER_PID" 2>/dev/null || break
        sleep 0.2
    done
    if [[ -z "${READY:-}" ]]; then
        echo "server did not come up; log:" >&2
        cat "$WORKDIR/server.log" >&2
        exit 1
    fi

    export FALKORDB_HOST=127.0.0.1 FALKORDB_PORT="$PORT" PORT EXISTING_ENV=1
    echo ">> pytest e2e + functions + mvcc + concurrency against port $PORT"
    # shellcheck disable=SC2086
    pytest tests/test_e2e.py tests/test_functions.py tests/test_mvcc.py tests/test_concurrency.py -vv ${PYTEST_ARGS:-} || RC=1

    # Done with the shared server; flow tests start their own.
    kill "$SERVER_PID" 2>/dev/null
    wait "$SERVER_PID" 2>/dev/null
    SERVER_PID=""
    unset FALKORDB_HOST FALKORDB_PORT PORT EXISTING_ENV
fi

if [[ "$WHAT" == all || "$WHAT" == flow ]]; then
    if [[ "${FAIL_FAST:-}" == 1 ]]; then JOBS=1; else JOBS="${PARALLELISM_JOBS:-$(nproc 2>/dev/null || sysctl -n hw.ncpu)}"; fi
    BASE="$(free_port_range "$JOBS")" || { echo "no free port range found" >&2; exit 1; }
    echo ">> flow tests (RLTest, ports from $BASE, $JOBS workers)"
    RLTEST_EXTRA_ARGS="--redis-port $BASE" ./flow.sh || RC=1
fi

exit "$RC"
