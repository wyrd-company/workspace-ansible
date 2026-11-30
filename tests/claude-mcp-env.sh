#!/usr/bin/env bash
# Checks that Claude Code gives the GH_LOGIN in its managed settings (/etc/claude-code/managed-settings.json,
# rendered from templates/etc/claude-code/managed-settings.json.j2) to a stdio MCP server it starts, and that the
# setting replaces a GH_LOGIN the session inherited. The gh token extension prefers GH_LOGIN to the CLAUDECODE
# marker, so either failure would give Claude's processes the wrong App, or none (docs/github-apps.md).
#
# Uses the installed Claude Code and the deployed managed settings, which it cannot replace: compare them with
# a render of this checkout first (tests/github-apps.sh covers the render). `claude mcp list` starts the probe
# server with a scratch HOME and project, so no session, model call or user configuration is involved.
# Skips, and says so, without Claude Code or managed settings.
set -euo pipefail
managed=/etc/claude-code/managed-settings.json
command -v claude >/dev/null || { echo "skip: Claude Code is not installed"; exit 0; }
[ -f "$managed" ] || { echo "skip: no $managed"; exit 0; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

want=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["env"].get("GH_LOGIN", ""))' "$managed")
[ -n "$want" ] || fail "$managed sets no GH_LOGIN"

mkdir -p "$tmp/home" "$tmp/project"
cat >"$tmp/probe" <<EOF
#!/bin/sh
printf '%s\n' "\${GH_LOGIN-<unset>}" >"$tmp/gh-login"
EOF
chmod +x "$tmp/probe"
printf '{"mcpServers": {"probe": {"type": "stdio", "command": "%s"}}}\n' "$tmp/probe" >"$tmp/home/.claude.json"

probe() { # inherited GH_LOGIN, or none
  rm -f "$tmp/gh-login"
  (cd "$tmp/project" && env -u CLAUDECODE -u GH_LOGIN ${1:+GH_LOGIN="$1"} HOME="$tmp/home" \
    timeout 60 claude mcp list >"$tmp/log" 2>&1) || true
  [ -f "$tmp/gh-login" ] || { cat "$tmp/log"; fail "the probe MCP server was not started"; }
  cat "$tmp/gh-login"
}

got=$(probe)
[ "$got" = "$want" ] || fail "stdio MCP server got GH_LOGIN '$got', want '$want'"
got=$(probe 'inherited-login[bot]')
[ "$got" = "$want" ] || fail "with an inherited login, the stdio MCP server got GH_LOGIN '$got', want '$want'"
echo "ok: stdio MCP server gets GH_LOGIN '$want', also over an inherited one"
