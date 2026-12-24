#!/usr/bin/env bash
# ==============================================================================
# Non-regression tests for the Bind add-on image.
#
# Usage: tests/run-tests.sh <image>
#   <image>  a locally built add-on image, e.g. "addon-bind:test"
#
# The add-on image is started the way users run it today (no add-on options,
# configuration taken from /config, cache in /data), and checked from the host
# with dig. Each test prints PASS or FAIL; the script exits non-zero if any
# test failed. Container logs are printed for failed tests.
#
# Tests:
#   1. default_config  - first start with an empty /config: the shipped
#                        named.conf is installed unchanged, zones/ is created
#                        for the "named" user, and named answers queries.
#   2. secondary_zone  - a user-provided secondary named.conf is used as-is
#                        (byte-identical after start), the zone is transferred
#                        from a primary (itself the add-on image), a
#                        NOTIFY-driven update is applied, and the secondary
#                        still serves the zone after a restart with the
#                        primary down.
#
# Requirements on the host: docker, dig (dnsutils), sha256sum, sed, cmp, awk.
# ==============================================================================
set -Eeuo pipefail

# ------------------------------------------------------------------------------
# Settings (overridable from the environment)
# ------------------------------------------------------------------------------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(dirname "${SCRIPT_DIR}")"
readonly SCRIPT_DIR REPO_DIR
readonly FIXTURES_DIR="${SCRIPT_DIR}/fixtures"
readonly DEFAULT_NAMED_CONF="${REPO_DIR}/bind/rootfs/etc/named.conf"

readonly PREFIX="${TEST_PREFIX:-bindtest-$$}"
readonly NETWORK="${PREFIX}-net"
readonly SUBNET="172.28.53.0/24"       # must match tests/fixtures/*/named.conf
readonly PRIMARY_IP="172.28.53.10"
readonly SECONDARY_IP="172.28.53.20"
readonly DEFAULT_IP="172.28.53.30"
readonly ZONE="test.example"
readonly WAIT_SECONDS="${TEST_WAIT_SECONDS:-30}"

IMAGE=""
WORK_DIR=""
FAILURES=0

# ------------------------------------------------------------------------------
# Logging
# ------------------------------------------------------------------------------
log()  { printf '[%s] %s\n' "$(date +%H:%M:%S)" "$*"; }
pass() { log "PASS: $*"; }
fail() { log "FAIL: $*"; FAILURES=$((FAILURES + 1)); }

# ------------------------------------------------------------------------------
# Environment setup and teardown
# ------------------------------------------------------------------------------

# check_requirements: abort early if a host tool is missing.
check_requirements() {
    local tool
    for tool in docker dig sha256sum sed cmp awk; do
        command -v "${tool}" >/dev/null || { log "missing tool: ${tool}"; exit 2; }
    done
    docker image inspect "${IMAGE}" >/dev/null 2>&1 \
        || { log "image not found: ${IMAGE}"; exit 2; }
}

# setup: create the work directory and the test network.
setup() {
    WORK_DIR="$(mktemp -d)"
    docker network create --subnet "${SUBNET}" "${NETWORK}" >/dev/null
    log "network ${NETWORK} (${SUBNET}), work dir ${WORK_DIR}"
}

# cleanup: remove every container and the network created by this run.
# Runs on exit, whatever the outcome.
cleanup() {
    local -a ids
    mapfile -t ids < <(docker ps -aq --filter "name=^${PREFIX}-" || true)
    if ((${#ids[@]} > 0)); then
        docker rm -f "${ids[@]}" >/dev/null 2>&1 || true
    fi
    docker network rm "${NETWORK}" >/dev/null 2>&1 || true
    # Files created by named inside the containers belong to its uid: remove
    # them from a container so the runner does not need root.
    if [[ -n "${WORK_DIR}" && -d "${WORK_DIR}" ]]; then
        docker run --rm --entrypoint /bin/sh -v "${WORK_DIR}:/work" "${IMAGE}" \
            -c 'rm -rf /work/*' >/dev/null 2>&1 || true
        rm -rf "${WORK_DIR}" 2>/dev/null || true
    fi
}

# ------------------------------------------------------------------------------
# Container helpers
# ------------------------------------------------------------------------------

# start_addon <name> <ip> <config_dir>: start the add-on image like the
# Supervisor does (config in /config, persistent data in /data).
start_addon() {
    local name="$1" ip="$2" config_dir="$3"
    local data_dir="${WORK_DIR}/${name}-data"
    mkdir -p "${config_dir}" "${data_dir}"
    docker run -d --name "${PREFIX}-${name}" \
        --network "${NETWORK}" --ip "${ip}" \
        -v "${config_dir}:/config" -v "${data_dir}:/data" \
        "${IMAGE}" >/dev/null
}

# dump_logs <name>: print a container's logs, for failed tests. Root-zone
# priming noise (no Internet or IPv6 in the test network) is left out so it
# does not push the useful lines out of the tail.
dump_logs() {
    log "---- logs of ${1} ----"
    docker logs "${PREFIX}-${1}" 2>&1 \
        | grep -Ev "network unreachable resolving|insecurity proof failed" \
        | tail -n 40 || true
    log "---- end of logs ----"
}

# is_running <name>: true while the container is up. Used to stop waiting
# as soon as named has exited (bad configuration, missing file...).
is_running() {
    [[ "$(docker inspect -f '{{.State.Running}}' "${PREFIX}-${1}" 2>/dev/null)" == "true" ]]
}

# wait_for_dns <name> <ip>: wait until named in <name> answers DNS on <ip>.
wait_for_dns() {
    local name="$1" ip="$2" i
    for ((i = 0; i < WAIT_SECONDS; i++)); do
        dig +norec +tries=1 +time=1 @"${ip}" version.bind CH TXT >/dev/null 2>&1 \
            && return 0
        is_running "${name}" || return 1
        sleep 1
    done
    return 1
}

# zone_serial <ip>: print the SOA serial of the test zone as served by <ip>,
# only if <ip> answers authoritatively for it.
zone_serial() {
    local ip="$1" answer
    answer="$(dig +norec +tries=1 +time=1 @"${ip}" "${ZONE}" SOA 2>/dev/null)" || return 1
    grep -Eq 'flags:[^;]* aa[ ;]' <<<"${answer}" || return 1
    awk -v zone="${ZONE}." '$1 == zone && $4 == "SOA" { print $7 }' <<<"${answer}"
}

# wait_for_serial <name> <ip> <serial>: wait until named in <name> serves the
# test zone on <ip> with the expected serial.
wait_for_serial() {
    local name="$1" ip="$2" expected="$3" i
    for ((i = 0; i < WAIT_SECONDS; i++)); do
        [[ "$(zone_serial "${ip}" || true)" == "${expected}" ]] && return 0
        is_running "${name}" || return 1
        sleep 1
    done
    return 1
}

# ------------------------------------------------------------------------------
# Tests
# ------------------------------------------------------------------------------

# test_default_config: first start with an empty /config.
test_default_config() {
    local name="default" config_dir="${WORK_DIR}/default-config" owner
    log "== test_default_config"
    start_addon "${name}" "${DEFAULT_IP}" "${config_dir}"

    if wait_for_dns "${name}" "${DEFAULT_IP}"; then
        pass "named answers with the default configuration"
    else
        fail "named does not answer with the default configuration"
        dump_logs "${name}"
        return 0
    fi

    if cmp -s "${DEFAULT_NAMED_CONF}" "${config_dir}/named.conf"; then
        pass "default named.conf installed unchanged"
    else
        fail "installed named.conf differs from bind/rootfs/etc/named.conf"
    fi

    owner="$(docker exec "${PREFIX}-${name}" stat -c '%U' /config/zones 2>/dev/null || true)"
    if [[ "${owner}" == "named" ]]; then
        pass "/config/zones created and owned by named"
    else
        fail "/config/zones owner is '${owner}', expected 'named'"
    fi
}

# test_secondary_zone: user-provided secondary configuration.
test_secondary_zone() {
    local primary_dir="${WORK_DIR}/primary-config"
    local secondary_dir="${WORK_DIR}/secondary-config"
    local zone_file="${primary_dir}/zones/db.${ZONE}"
    local conf_sum www
    log "== test_secondary_zone"

    cp -r "${FIXTURES_DIR}/primary" "${primary_dir}"
    cp -r "${FIXTURES_DIR}/secondary" "${secondary_dir}"
    conf_sum="$(sha256sum <"${secondary_dir}/named.conf")"

    start_addon primary "${PRIMARY_IP}" "${primary_dir}"
    # The primary also runs the add-on image, with a user-provided primary
    # configuration: if it does not serve the zone, that is a regression too.
    if wait_for_serial primary "${PRIMARY_IP}" 2026010101; then
        pass "primary serves ${ZONE} from a user-provided configuration"
    else
        fail "primary did not serve ${ZONE}"
        dump_logs primary
        return 0
    fi

    start_addon secondary "${SECONDARY_IP}" "${secondary_dir}"
    if wait_for_serial secondary "${SECONDARY_IP}" 2026010101; then
        pass "secondary transferred ${ZONE} and answers authoritatively"
    else
        fail "secondary did not serve ${ZONE}"
        dump_logs secondary
        return 0
    fi

    www="$(dig +norec +short @"${SECONDARY_IP}" "www.${ZONE}" A)"
    if [[ "${www}" == "192.0.2.80" ]]; then
        pass "secondary answers records of the transferred zone"
    else
        fail "www.${ZONE} on secondary is '${www}', expected 192.0.2.80"
    fi

    if [[ "$(sha256sum <"${secondary_dir}/named.conf")" == "${conf_sum}" ]]; then
        pass "user named.conf left untouched"
    else
        fail "user named.conf was modified by the add-on"
    fi

    # NOTIFY: bump the serial on the primary, reload it (SIGHUP) and expect
    # the secondary to follow well before the 3600 s refresh interval.
    # The signal goes to named itself: PID 1 in the add-on is the s6
    # supervisor, which does not forward SIGHUP to its services.
    sed -i 's/2026010101 ; serial/2026010102 ; serial/' "${zone_file}"
    docker exec "${PREFIX}-primary" sh -c 'kill -HUP "$(pidof named)"'
    if wait_for_serial secondary "${SECONDARY_IP}" 2026010102; then
        pass "secondary applied the update after NOTIFY"
    else
        fail "secondary did not follow the primary after NOTIFY"
        dump_logs primary
        dump_logs secondary
        return 0
    fi

    # The point of a secondary: with the primary down, a restarted secondary
    # must still serve the zone from the copy it saved in /config/zones.
    docker stop -t 5 "${PREFIX}-primary" >/dev/null
    docker restart -t 5 "${PREFIX}-secondary" >/dev/null
    if wait_for_serial secondary "${SECONDARY_IP}" 2026010102; then
        pass "secondary serves the zone from disk after restart, primary down"
    else
        fail "secondary lost the zone after restart with the primary down"
        dump_logs secondary
    fi
}

# ------------------------------------------------------------------------------
# Main
# ------------------------------------------------------------------------------
main() {
    IMAGE="${1:-}"
    [[ -n "${IMAGE}" ]] || { echo "usage: $0 <image>" >&2; exit 2; }

    check_requirements
    trap cleanup EXIT
    setup

    test_default_config
    test_secondary_zone

    if ((FAILURES > 0)); then
        log "${FAILURES} check(s) failed"
        exit 1
    fi
    log "all checks passed"
}

main "$@"
