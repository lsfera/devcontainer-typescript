#!/bin/bash
# Runs on the host before compose starts. Writes .devcontainer/.env, which compose
# reads for interpolation. WS_PROJECT picks which ws/<project> is mounted at
# /workspace: taken from the environment when set, otherwise the last one used.
#   ./up.sh breeder
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/../.." && pwd)
ENV_FILE="$ROOT/.devcontainer/.env"

if [ -z "${WS_PROJECT:-}" ] && [ -f "$ENV_FILE" ]; then
    WS_PROJECT=$(sed -n 's/^WS_PROJECT=//p' "$ENV_FILE")
fi
WS_PROJECT=${WS_PROJECT:-circuit-breaker}

# Keep the Docker MCP gateway token across runs: a gateway still running from a
# previous start knows only the old one.
MCP_GATEWAY_AUTH_TOKEN=${MCP_GATEWAY_AUTH_TOKEN:-}
if [ -z "$MCP_GATEWAY_AUTH_TOKEN" ] && [ -f "$ENV_FILE" ]; then
    MCP_GATEWAY_AUTH_TOKEN=$(sed -n 's/^MCP_GATEWAY_AUTH_TOKEN=//p' "$ENV_FILE")
fi
MCP_GATEWAY_AUTH_TOKEN=${MCP_GATEWAY_AUTH_TOKEN:-$(openssl rand -hex 32)}

if [ ! -d "$ROOT/ws/$WS_PROJECT" ]; then
    echo "No such project: ws/$WS_PROJECT" >&2
    exit 1
fi

{
    echo "LOCAL_HOST_WORKSPACE=$ROOT"
    echo "WS_PROJECT=$WS_PROJECT"
    echo "MCP_GATEWAY_AUTH_TOKEN=$MCP_GATEWAY_AUTH_TOKEN"
} > "$ENV_FILE"
chmod 600 "$ENV_FILE"
echo "Mounting ws/$WS_PROJECT at /workspace"

# Make sure the host agent has a key to forward. Non-fatal: there is no TTY here,
# so a key whose passphrase isn't in the keychain can't be loaded automatically.
if ! ssh-add -l >/dev/null 2>&1; then
    echo "No keys in the host SSH agent; running setup-ssh-agent.sh"
    "$ROOT/.devcontainer/scripts/setup-ssh-agent.sh" </dev/null \
        || echo "WARNING: could not load an SSH key; run .devcontainer/scripts/setup-ssh-agent.sh in a terminal." >&2
fi

# Docker MCP Toolkit gateway on the host, so the container uses the servers and
# OAuth/secrets configured in Docker Desktop (e.g. github-official). Loopback
# only; the container reaches it at host.docker.internal:8811 with the token.
# Non-fatal: without the docker mcp plugin the container just has no MCP_DOCKER.
MCP_PORT=8811
MCP_LOG="$ROOT/.devcontainer/mcp-gateway.log"

# HTTP status of an authenticated initialize call (000 when nothing listens).
gateway_status() {
    curl -s -m 5 -o /dev/null -w '%{http_code}' -X POST \
        -H "Authorization: Bearer $MCP_GATEWAY_AUTH_TOKEN" \
        -H 'Accept: application/json, text/event-stream' -H 'Content-Type: application/json' \
        -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"initialize","version":"1"}}}' \
        "http://127.0.0.1:$MCP_PORT/mcp" 2>/dev/null || true
}

# Stop only the gateway this script started (matched by its own port and flags);
# leave alone other `docker mcp gateway run` processes (Claude Desktop, profiles).
stop_gateway() {
    pkill -f "mcp gateway run --transport streaming --host 127.0.0.1 --port $MCP_PORT" || true
    for _ in $(seq 1 10); do
        nc -z 127.0.0.1 "$MCP_PORT" 2>/dev/null || return 0
        sleep 1
    done
    return 1
}

start_gateway() {
    MCP_GATEWAY_AUTH_TOKEN=$MCP_GATEWAY_AUTH_TOKEN nohup docker mcp gateway run \
        --transport streaming --host 127.0.0.1 --port "$MCP_PORT" \
        </dev/null >"$MCP_LOG" 2>&1 &
    for _ in $(seq 1 20); do
        [ "$(gateway_status)" = 200 ] && return 0
        sleep 1
    done
    return 1
}

if ! docker mcp --help >/dev/null 2>&1; then
    echo "WARNING: 'docker mcp' not available (enable the MCP Toolkit in Docker Desktop); skipping the MCP gateway." >&2
elif nc -z 127.0.0.1 "$MCP_PORT" 2>/dev/null; then
    case "$(gateway_status)" in
        200) echo "Docker MCP gateway already listening on 127.0.0.1:$MCP_PORT (token accepted)" ;;
        401|403)
            echo "Docker MCP gateway on :$MCP_PORT has a different token; restarting it"
            if ! stop_gateway; then
                echo "WARNING: :$MCP_PORT is still in use and was not started by this script; stop it manually." >&2
            elif start_gateway; then
                echo "Restarted Docker MCP gateway on 127.0.0.1:$MCP_PORT"
            else
                echo "WARNING: could not restart the gateway on :$MCP_PORT; see $MCP_LOG" >&2
            fi ;;
        *) echo "WARNING: something other than the MCP gateway answers on :$MCP_PORT" >&2 ;;
    esac
else
    start_gateway && echo "Started Docker MCP gateway on 127.0.0.1:$MCP_PORT (log: .devcontainer/mcp-gateway.log)" \
        || echo "WARNING: Docker MCP gateway did not come up; see $MCP_LOG" >&2
fi
