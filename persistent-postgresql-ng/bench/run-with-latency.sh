#!/usr/bin/env bash
# Run benchmarks with artificial network latency on the loopback interface.
#
# Usage:
#   sudo ./bench/run-with-latency.sh [delay_ms]
#
# Default delay: 1ms (simulates a local datacenter hop)
#
# Requires root for pfctl/dnctl. Cleans up on exit.

set -euo pipefail

DELAY_MS="${1:-1}"
PG_PORT="${PGPORT:-5432}"
PIPE_NR=42

cleanup() {
    echo "Cleaning up dummynet rules..."
    pfctl -f /etc/pf.conf 2>/dev/null || true
    dnctl pipe "$PIPE_NR" delete 2>/dev/null || true
    echo "Done."
}
trap cleanup EXIT

echo "=== Adding ${DELAY_MS}ms latency to loopback port ${PG_PORT} ==="

dnctl pipe "$PIPE_NR" config delay "${DELAY_MS}ms"

# Build pf rules: anchor existing config + dummynet for localhost:PG_PORT
# Traffic in both directions goes through the pipe (so RTT = 2 * DELAY_MS)
{
    # Keep existing pf.conf rules
    cat /etc/pf.conf
    echo ""
    echo "dummynet in  quick on lo0 proto tcp from any to any port ${PG_PORT} pipe ${PIPE_NR}"
    echo "dummynet out quick on lo0 proto tcp from any port ${PG_PORT} to any pipe ${PIPE_NR}"
} | pfctl -f - -e 2>/dev/null || true

echo "=== Verifying latency ==="
# Quick check: time a trivial psql round-trip
START=$(python3 -c "import time; print(time.time())")
psql -h localhost -p "$PG_PORT" -c "SELECT 1" -t -q > /dev/null 2>&1 || true
END=$(python3 -c "import time; print(time.time())")
ELAPSED=$(python3 -c "print(f'{(${END} - ${START})*1000:.1f}ms')")
echo "Single SELECT 1 round-trip: ${ELAPSED} (expected ~${DELAY_MS}ms added)"

echo ""
echo "=== Running benchmarks with ${DELAY_MS}ms latency ==="
cd "$(dirname "$0")/../.."
stack bench persistent-postgresql-ng \
    --benchmark-arguments "--output persistent-postgresql-ng/bench/bench-latency-${DELAY_MS}ms.html"
