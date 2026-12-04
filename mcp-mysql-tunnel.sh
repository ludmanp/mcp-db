#!/usr/bin/env bash
#
# mcp-mysql-tunnel.sh <profile>
#
# Launches the read-only MySQL MCP server for a named profile, opening a
# tunnel first when the database is not directly reachable.
#
# Profiles live in ~/.config/mcp-db/<profile>.env (override the directory
# with MCP_DB_ENV_DIR). The profile selects one of three connection modes:
#
#   ssh     MCP_SSH_DEST is set            -> ssh -L local tunnel
#   kube    MCP_KUBE_CONTEXT is set        -> socat pod + kubectl port-forward
#   direct  neither is set                 -> connect straight to MYSQL_HOST
#
# Diagnostics:
#   MCP_TUNNEL_CHECK_ONLY=1  exit after the tunnel/port is ready
#   MCP_TUNNEL_CHECK_DB=1    additionally run SELECT 1 (with CHECK_ONLY)

set -euo pipefail

profile="${1:-}"

if [[ -z "${profile}" ]]; then
    echo "Usage: $0 <profile>" >&2
    exit 2
fi

env_dir="${MCP_DB_ENV_DIR:-${HOME}/.config/mcp-db}"
profile_env="${env_dir}/${profile}.env"

if [[ ! -f "${profile_env}" ]]; then
    echo "Missing ${profile_env}" >&2
    echo "Create it locally (chmod 600). See the examples/ folder of the mcp-db repo." >&2
    exit 2
fi

while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"

    if [[ -z "${line}" || "${line}" == \#* ]]; then
        continue
    fi

    if [[ "${line}" != *=* ]]; then
        echo "Invalid line in ${profile_env}: ${line}" >&2
        exit 2
    fi

    key="${line%%=*}"
    value="${line#*=}"
    key="${key%"${key##*[![:space:]]}"}"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"

    if [[ ! "${key}" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        echo "Invalid variable name in ${profile_env}: ${key}" >&2
        exit 2
    fi

    if [[ "${value}" == \"*\" && "${value}" == *\" ]]; then
        value="${value:1:${#value}-2}"
    elif [[ "${value}" == \'*\' && "${value}" == *\' ]]; then
        value="${value:1:${#value}-2}"
    fi

    export "${key}=${value}"
done < "${profile_env}"

required_vars=(
    MYSQL_USER
    MYSQL_PASS
    MYSQL_DB
)

if [[ -n "${MCP_SSH_DEST:-}" ]]; then
    mode="ssh"
    required_vars+=(MCP_TUNNEL_REMOTE_HOST MCP_TUNNEL_REMOTE_PORT MCP_TUNNEL_LOCAL_PORT)
elif [[ -n "${MCP_KUBE_CONTEXT:-}" ]]; then
    mode="kube"
    required_vars+=(MCP_KUBE_NAMESPACE MCP_TUNNEL_REMOTE_HOST MCP_TUNNEL_REMOTE_PORT MCP_TUNNEL_LOCAL_PORT)
else
    mode="direct"
    required_vars+=(MYSQL_HOST)
fi

for var_name in "${required_vars[@]}"; do
    if [[ -z "${!var_name:-}" ]]; then
        echo "Missing required variable ${var_name} in ${profile_env}" >&2
        exit 2
    fi
done

if [[ "${mode}" == "direct" ]]; then
    export MYSQL_PORT="${MYSQL_PORT:-3306}"
else
    export MYSQL_HOST="${MYSQL_HOST:-127.0.0.1}"
    export MYSQL_PORT="${MCP_TUNNEL_LOCAL_PORT}"
fi

export DB_HOST="${MYSQL_HOST}"
export DB_PORT="${MYSQL_PORT}"
export DB_DATABASE="${MYSQL_DB}"
export DB_USERNAME="${MYSQL_USER}"
export DB_PASSWORD="${MYSQL_PASS}"

script_dir="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"

# MYSQL_SSL=1: the MCP server passes no `ssl` option to mysql2, so preload a hook
# that adds one (mysql2-tls.cjs). Needed for users created with REQUIRE SSL.
if [[ "${MYSQL_SSL:-}" == "1" ]]; then
    export NODE_OPTIONS="--require=${script_dir}/mysql2-tls.cjs${NODE_OPTIONS:+ ${NODE_OPTIONS}}"
fi

tunnel_pid=""
tunnel_log="${TMPDIR:-/tmp}/mcp-db-${profile}.log"

cleanup() {
    if [[ -n "${tunnel_pid}" ]]; then
        kill "${tunnel_pid}" >/dev/null 2>&1 || true
        wait "${tunnel_pid}" >/dev/null 2>&1 || true
    fi
}

trap cleanup EXIT INT TERM

log_line() {
    printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$1" >> "${tunnel_log}"
}

start_ssh_tunnel() {
    log_line "starting ssh tunnel ${MYSQL_HOST}:${MYSQL_PORT} -> ${MCP_TUNNEL_REMOTE_HOST}:${MCP_TUNNEL_REMOTE_PORT} via ${MCP_SSH_DEST}"

    ssh \
        -nNT \
        -o BatchMode=yes \
        -o ExitOnForwardFailure=yes \
        -o ServerAliveInterval=30 \
        -o ServerAliveCountMax=3 \
        -L "${MYSQL_HOST}:${MYSQL_PORT}:${MCP_TUNNEL_REMOTE_HOST}:${MCP_TUNNEL_REMOTE_PORT}" \
        "${MCP_SSH_DEST}" \
        >> "${tunnel_log}" 2>&1 &
    tunnel_pid=$!
}

start_kube_tunnel() {
    local kubectl_cmd=(kubectl --context "${MCP_KUBE_CONTEXT}" --namespace "${MCP_KUBE_NAMESPACE}")
    local pod="${MCP_KUBE_POD:-mcp-db-proxy-${profile}}"
    local phase

    # The socat pod is left running between sessions; only the port-forward
    # is per-session. Recreate the pod if it exists in a non-Running state.
    phase="$("${kubectl_cmd[@]}" get pod "${pod}" -o jsonpath='{.status.phase}' 2>/dev/null || true)"

    if [[ -n "${phase}" && "${phase}" != "Running" && "${phase}" != "Pending" ]]; then
        log_line "deleting stale proxy pod ${pod} (phase=${phase})"
        "${kubectl_cmd[@]}" delete pod "${pod}" --wait=true >> "${tunnel_log}" 2>&1 || true
        phase=""
    fi

    if [[ -z "${phase}" ]]; then
        log_line "creating proxy pod ${pod} -> ${MCP_TUNNEL_REMOTE_HOST}:${MCP_TUNNEL_REMOTE_PORT}"
        "${kubectl_cmd[@]}" run "${pod}" \
            --image=alpine/socat \
            --restart=Never \
            --labels=app=mcp-db-proxy \
            -- \
            "tcp-listen:${MCP_TUNNEL_REMOTE_PORT},fork,reuseaddr" \
            "tcp-connect:${MCP_TUNNEL_REMOTE_HOST}:${MCP_TUNNEL_REMOTE_PORT}" \
            >> "${tunnel_log}" 2>&1
    fi

    if ! "${kubectl_cmd[@]}" wait --for=condition=Ready "pod/${pod}" --timeout=120s >> "${tunnel_log}" 2>&1; then
        echo "Proxy pod ${pod} did not become ready. See ${tunnel_log}" >&2
        exit 1
    fi

    log_line "starting port-forward ${MYSQL_HOST}:${MYSQL_PORT} -> ${pod}:${MCP_TUNNEL_REMOTE_PORT}"
    "${kubectl_cmd[@]}" port-forward "pod/${pod}" \
        --address "${MYSQL_HOST}" \
        "${MYSQL_PORT}:${MCP_TUNNEL_REMOTE_PORT}" \
        >> "${tunnel_log}" 2>&1 &
    tunnel_pid=$!
}

if [[ "${mode}" != "direct" ]] && ! nc -z "${MYSQL_HOST}" "${MYSQL_PORT}" >/dev/null 2>&1; then
    if [[ "${mode}" == "ssh" ]]; then
        start_ssh_tunnel
    else
        start_kube_tunnel
    fi
fi

# In direct mode nothing is tunnelled: the endpoint is either reachable now
# or not at all during this run, so probe it once with a short timeout. This
# fails fast when the VPN is down instead of entering the wait loop below,
# whose nc calls have no connect timeout and would block for minutes. The
# ssh/kube modes skip this: their tunnel legitimately needs time to come up.
# -G bounds the connect phase (BSD nc ignores -w while stuck in connect), -w
# the read phase; both use MCP_TUNNEL_PREFLIGHT_TIMEOUT (default 3s).
if [[ "${mode}" == "direct" ]]; then
    preflight_timeout="${MCP_TUNNEL_PREFLIGHT_TIMEOUT:-3}"
    if ! nc -G"${preflight_timeout}" -w"${preflight_timeout}" -z "${MYSQL_HOST}" "${MYSQL_PORT}" >/dev/null 2>&1; then
        echo "MySQL endpoint ${MYSQL_HOST}:${MYSQL_PORT} unreachable (VPN down?) - failing fast" >&2
        exit 1
    fi
fi

for attempt in {1..150}; do
    if nc -z "${MYSQL_HOST}" "${MYSQL_PORT}" >/dev/null 2>&1; then
        if [[ "${MCP_TUNNEL_CHECK_ONLY:-}" == "1" ]]; then
            if [[ "${MCP_TUNNEL_CHECK_DB:-}" == "1" ]]; then
                # With MYSQL_SSL=1 check through mysql2 and the TLS hook, the path
                # the MCP server takes; the mysql CLI would not exercise the hook.
                if [[ "${MYSQL_SSL:-}" != "1" ]] && command -v mysql >/dev/null 2>&1; then
                    MYSQL_PWD="${MYSQL_PASS}" mysql \
                        --protocol=tcp \
                        --host="${MYSQL_HOST}" \
                        --port="${MYSQL_PORT}" \
                        --user="${MYSQL_USER}" \
                        --database="${MYSQL_DB}" \
                        --batch \
                        --skip-column-names \
                        --execute="SELECT 1" >/dev/null
                else
                    # No mysql CLI on this machine — check with mysql2,
                    # the same driver the MCP server uses.
                    if [[ ! -d "${script_dir}/node_modules/mysql2" ]]; then
                        echo "mysql CLI not found and mysql2 not installed — run 'npm install' in ${script_dir}" >&2
                        exit 2
                    fi
                    node "${script_dir}/check-db.js"
                fi

                echo "MySQL query OK on ${MYSQL_HOST}:${MYSQL_PORT}/${MYSQL_DB}"
                exit 0
            fi

            echo "Tunnel ready on ${MYSQL_HOST}:${MYSQL_PORT}"
            exit 0
        fi

        npx -y @hovecapital/read-only-mysql-mcp-server
        exit $?
    fi

    if [[ -n "${tunnel_pid}" ]] && ! kill -0 "${tunnel_pid}" >/dev/null 2>&1; then
        wait "${tunnel_pid}" || true
        echo "Tunnel exited before opening ${MYSQL_HOST}:${MYSQL_PORT}. See ${tunnel_log}" >&2
        exit 1
    fi

    sleep 0.2
done

echo "MySQL endpoint never opened on ${MYSQL_HOST}:${MYSQL_PORT}. See ${tunnel_log}" >&2
exit 1
