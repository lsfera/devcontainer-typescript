#!/bin/bash
# Runs on every container start. Claude state lives in /workspace subfolders so it
# survives rebuilds:
#   ~/.claude-mem     -> /workspace/.claude-mem            (claude-mem data)
#   ~/.claude/plugins -> /workspace/.claude-plugins-cache  (marketplaces + plugin cache)
#   /workspace/.claude                                     (project/local settings)
set -euo pipefail

# Point $2 at directory $1, moving over anything already in a real $2.
link_dir() {
    local target=$1 link=$2
    mkdir -p "$target" "$(dirname "$link")"
    if [ -d "$link" ] && [ ! -L "$link" ]; then
        cp -a "$link/." "$target/"
        rm -rf "$link"
    fi
    ln -sfn "$target" "$link"
}

# Docker Desktop's forwarded agent socket is root-owned; let the node user use it.
if [ -S /ssh-agent.sock ]; then
    sudo chown "$(id -u):$(id -g)" /ssh-agent.sock
fi

link_dir /workspace/.claude-mem ~/.claude-mem
link_dir /workspace/.claude-plugins-cache ~/.claude/plugins

#######
# Keep Claude state out of the workspace repo (local only, never committed)
#######
if [ -d /workspace/.git ]; then
    EXCLUDE=/workspace/.git/info/exclude
    mkdir -p "$(dirname "$EXCLUDE")"
    for p in .claude/ .claude-mem/ .claude-plugins-cache/; do
        grep -qxF "$p" "$EXCLUDE" 2>/dev/null || echo "$p" >> "$EXCLUDE"
    done
fi

#######
# Docker MCP gateway (started on the host by initialize.sh). User scope, so it
# isn't committed into the ws/<project> repo; re-added each start to pick up the token.
# Name and URL come before -H: -H is variadic and would swallow them otherwise.
#
# The gateway accepts only a localhost Host header (DNS-rebinding guard: 403
# "invalid Host header" for host.docker.internal), so a socat relay on the
# container's 127.0.0.1:8811 forwards raw TCP to the host and clients talk to
# localhost:8811.
#######
MCP_URL=http://localhost:8811/mcp
if [ -n "${MCP_GATEWAY_AUTH_TOKEN:-}" ]; then
    if ! command -v socat >/dev/null 2>&1; then
        echo "WARNING: socat missing (post-create.sh installs it); no relay to the Docker MCP gateway."
    elif ! (exec 3<>/dev/tcp/127.0.0.1/8811) 2>/dev/null; then
        setsid nohup socat TCP-LISTEN:8811,bind=127.0.0.1,reuseaddr,fork \
            TCP:host.docker.internal:8811 </dev/null >/dev/null 2>&1 &
        sleep 1
    fi
    if command -v claude >/dev/null 2>&1; then
        claude mcp remove MCP_DOCKER -s user >/dev/null 2>&1 || true
        claude mcp add -s user --transport http \
            MCP_DOCKER "$MCP_URL" \
            -H "Authorization: Bearer $MCP_GATEWAY_AUTH_TOKEN" \
            || echo "WARNING: could not register the MCP_DOCKER server with Claude Code."
    fi
    code=$(curl -s -m 5 -o /dev/null -w '%{http_code}' -X POST \
        -H "Authorization: Bearer $MCP_GATEWAY_AUTH_TOKEN" \
        -H 'Accept: application/json, text/event-stream' -H 'Content-Type: application/json' \
        -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"post-start","version":"1"}}}' \
        "$MCP_URL" || true)
    case "$code" in
        200) echo "Docker MCP gateway reachable at $MCP_URL." ;;
        401) echo "WARNING: Docker MCP gateway rejected the token (stale gateway on the host). Reopen the devcontainer so initialize.sh restarts it." ;;
        403) echo "WARNING: Docker MCP gateway answered 403 (token or Host header); see .devcontainer/mcp-gateway.log on the host." ;;
        *) echo "WARNING: Docker MCP gateway not reachable via $MCP_URL (HTTP ${code:-none}); see .devcontainer/mcp-gateway.log on the host." ;;
    esac
fi

#######
# claude-mem plugin: its hooks fail with "plugin scripts not found" when the
# plugin is enabled but its scripts are missing from the plugin cache.
#######
claude_mem_installed() {
    local d
    for d in ~/.claude/plugins/cache/thedotmack/claude-mem/*/; do
        [ -e "${d}.orphaned_at" ] && continue
        [ -f "${d}scripts/bun-runner.js" ] && [ -f "${d}scripts/worker-service.cjs" ] && return 0
    done
    return 1
}

if ! claude_mem_installed; then
    if ! command -v claude >/dev/null 2>&1; then
        echo "WARNING: claude CLI not found; cannot install claude-mem."
    elif ! (cd /workspace &&
            { claude plugin marketplace list | grep -q thedotmack ||
              claude plugin marketplace add thedotmack/claude-mem; } &&
            claude plugin install claude-mem@thedotmack --scope local); then
        echo "WARNING: claude-mem install failed; its hooks will report 'plugin scripts not found'."
    fi
fi

#######
# SSH / rtk
#######
# known_hosts is bind-mounted from the host: add GitHub's pinned keys only when
# missing (no keyscan, so no trust-on-first-use and no duplicates each start).
mkdir -p ~/.ssh
ssh-keygen -F github.com >/dev/null 2>&1 || cat /scripts/github_known_hosts >> ~/.ssh/known_hosts
rtk init -g --auto-patch
