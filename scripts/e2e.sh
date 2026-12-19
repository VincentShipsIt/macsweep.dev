#!/bin/zsh
# MacSweep CLI e2e safety smoke suite (#31).
#
# Deterministic, non-destructive end-to-end checks of the built `macsweep`
# binary: command parsing and exit codes, scan/dry-run behavior against a
# self-created fixture, protected-path refusal, and both shared confirmation
# call paths. The suite NEVER modifies real user directories:
#   * scans are read-only by design;
#   * cleanup is exercised only via dry-run and via apply WITHOUT --yes
#     (stdin is not a tty here, so the CLI must stop at the confirmation gate);
#   * the shred refusal case targets a symlink whose target is a fixture file
#     owned by this script — if the refusal guard ever regressed, the only
#     casualty would be the fixture, and the content check would catch it.
#
# All fixtures live in a UUID-scoped directory under $TMPDIR (the per-user
# /var/folders/…/T/ root that SystemCacheModule deliberately scans) and are
# removed on exit.
#
# Usage:
#   zsh scripts/e2e.sh                 # builds the debug CLI, then runs
#   MACSWEEP_BIN=/path/to/macsweep zsh scripts/e2e.sh   # use a prebuilt binary
set -uo pipefail

REPO_ROOT="${0:A:h:h}"
PKG="$REPO_ROOT/MacSweep"
source "$REPO_ROOT/scripts/toolchain.sh"

BIN="${MACSWEEP_BIN:-}"
if [[ -z "$BIN" ]]; then
  print "Building debug CLI…"
  swift build --package-path "$PKG" --product macsweep >/dev/null
  BIN="$(swift build --package-path "$PKG" --product macsweep --show-bin-path)/macsweep"
fi
[[ -x "$BIN" ]] || { print -u2 "error: macsweep binary not found at $BIN"; exit 1 }
print "Using binary: $BIN"

# Fixture root directly under the user temp dir (T/), where the system-cache
# module's temp-folder scan looks. Backdating the mtime moves it past the
# module's "modified within the last hour" in-use guard.
FIXTURE_ROOT="$(mktemp -d "${TMPDIR%/}/macsweep-e2e-XXXXXX")"
trap 'rm -rf "$FIXTURE_ROOT"' EXIT

typeset -i failures=0
OUT=""
LAST_RC=0

ok()   { print "ok   - $1" }
fail() { print -u2 "FAIL - $1"; failures+=1 }

# run_expect <expected-exit> <desc> <argv…> — runs the CLI with stdin closed
# (never interactive), captures combined output in $OUT, checks the exit code.
run_expect() {
  local expected="$1" desc="$2"; shift 2
  local rc
  OUT="$("$BIN" "$@" 2>&1 < /dev/null)"
  rc=$?
  LAST_RC=$rc
  if [[ ",$expected," == *",$rc,"* ]]; then
    ok "$desc (exit $rc)"
  else
    fail "$desc: expected exit $expected, got $rc"
    print -u2 "${OUT}" | head -20
  fi
}

# json_assert <desc> <python-expression over parsed dict d> — $OUT must be
# valid JSON and the expression must be truthy.
json_assert() {
  local desc="$1" expr="$2"
  if print -r -- "$OUT" | /usr/bin/python3 -c "
import json, sys
d = json.load(sys.stdin)
assert ($expr)
" 2>/dev/null; then
    ok "$desc"
  else
    fail "$desc"
  fi
}

# ---------------------------------------------------------------- basic CLI
run_expect 0 "version exits 0" version
run_expect 0 "version --format json emits JSON" version --format json
json_assert "version JSON has a version field" "'version' in json.dumps(d)"
run_expect 0 "help exits 0" help
run_expect 2 "unknown command is a usage error" definitely-not-a-command
run_expect 2 "unknown flag is a usage error" scan --definitely-not-a-flag
run_expect 2 "invalid module id is a usage error" scan --modules not-a-real-module --format json

# ------------------------------------------------------------- modules list
run_expect 0 "modules list emits JSON" modules list --format json
json_assert "modules list includes system-cache" "'system-cache' in json.dumps(d)"

# --------------------------------------------- fixture scan (system-cache)
# A >10KB fixture directory under T/ with an aged mtime must be surfaced by
# `scan --modules system-cache`.
SCAN_FIXTURE="$FIXTURE_ROOT/scan-target"
mkdir -p "$SCAN_FIXTURE"
dd if=/dev/urandom of="$SCAN_FIXTURE/junk.bin" bs=1024 count=64 2>/dev/null
touch -t 202401010000 "$SCAN_FIXTURE/junk.bin" "$SCAN_FIXTURE" "$FIXTURE_ROOT"

run_expect 0,1 "scan --modules system-cache emits complete or explicit partial JSON" scan --modules system-cache --format json
json_assert "scan exit status matches diagnostic errors" "($LAST_RC == 0) == (not d['summary']['errors'])"
json_assert "scan JSON has metadata/findings/summary" \
  "'metadata' in d and 'findings' in d and 'summary' in d"
json_assert "scan surfaces the temp fixture" "'$FIXTURE_ROOT' in json.dumps(d)"

# ------------------------------------------------------- dry-run is dry
run_expect 0,1 "dry-run --modules system-cache emits JSON" dry-run --modules system-cache --format json
json_assert "dry-run exit status matches diagnostic errors" "($LAST_RC == 0) == (not d['summary']['errors'])"
json_assert "dry-run JSON carries a cleanup preview" "'cleanup' in json.dumps(d)"
if [[ -f "$SCAN_FIXTURE/junk.bin" ]]; then
  ok "dry-run deleted nothing (fixture intact)"
else
  fail "dry-run DELETED the fixture — dry-run must never remove files"
fi

# -------------------------------------- apply without --yes must be gated
# stdin is not a tty, so the CLI must refuse with the confirmation-required
# exit code (3) BEFORE executing any cleanup.
run_expect 3 "apply without --yes stops at the confirmation gate" apply --modules system-cache --format json
if [[ -f "$SCAN_FIXTURE/junk.bin" ]]; then
  ok "gated apply deleted nothing (fixture intact)"
else
  fail "gated apply DELETED the fixture — confirmation gate regressed"
fi

# Exercise a generic confirmation caller too. Both cleanup previews and direct
# destructive commands must share the same non-TTY refusal behavior.
run_expect 3 "privacy action without --yes stops at the confirmation gate" privacy clear-clipboard

# --------------------------------------------------- protected-path refusal
# Shred refuses symlinks (overwriting would destroy the link target). The
# target is our own fixture, so a guard regression damages nothing real —
# and the content comparison below would catch it loudly.
SHRED_TARGET="$FIXTURE_ROOT/shred-target.txt"
SHRED_LINK="$FIXTURE_ROOT/shred-link"
print "precious bytes" > "$SHRED_TARGET"
ln -s "$SHRED_TARGET" "$SHRED_LINK"

run_expect 5 "shred refuses a symlink (protected-path guard)" shred "$SHRED_LINK" --yes --format json
if [[ "$(cat "$SHRED_TARGET")" == "precious bytes" ]]; then
  ok "refused shred left the link target untouched"
else
  fail "shred guard regressed: the symlink target was modified"
fi

run_expect 4 "shred of a missing path exits not-found" shred "$FIXTURE_ROOT/does-not-exist" --yes

# ------------------------------------------------------- local stdio MCP
MCP_ERR="$FIXTURE_ROOT/mcp-stderr.txt"
MCP_OUT="$(printf '%s\n%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
  | "$BIN" mcp 2>"$MCP_ERR")"
MCP_STATUS=$?
# stdout carries the protocol, so every line must be a JSON-RPC response.
if [[ "$MCP_STATUS" -eq 0 ]] && print -r -- "$MCP_OUT" | python3 -c '
import json, sys
replies = [json.loads(line) for line in sys.stdin if line.strip()]
assert [r.get("id") for r in replies] == [1, 2], "unexpected response ids"
assert all(r.get("jsonrpc") == "2.0" and "result" in r for r in replies), "missing result"
assert "serverInfo" in replies[0]["result"], "initialize returned no serverInfo"
names = {tool["name"] for tool in replies[1]["result"]["tools"]}
assert {
    "macsweep_audit_brief", "macsweep_dry_run", "macsweep_protect_path",
    "macsweep_request_cleanup", "macsweep_cleanup_status",
} <= names, names
' 2>>"$MCP_ERR"; then
  ok "mcp stdio server answers initialize and tools/list"
else
  fail "mcp stdio server failed initialize/tools/list"
  print -r -- "$MCP_OUT" | head -20 >&2
  tail -20 "$MCP_ERR" >&2
fi

# An agent can plan a cleanup but not run one. The fixture home keeps the plan
# out of the real plan store. Never request a valid plan here: that opens the app.
MCP_HOME="$FIXTURE_ROOT/home"
MCP_TRASHED="$MCP_HOME/.Trash/macsweep-e2e.log"
mkdir -p "${MCP_TRASHED:h}"
print "trashed" > "$MCP_TRASHED"
if CFFIXED_USER_HOME="$MCP_HOME" python3 - "$BIN" "$MCP_TRASHED" <<'PY' 2>"$MCP_ERR"
import json, os, subprocess, sys

binary, log = sys.argv[1:]
server = subprocess.Popen([binary, "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)

def call(tool, **arguments):
    request = {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": tool, "arguments": arguments}}
    server.stdin.write(json.dumps(request) + "\n")
    server.stdin.flush()
    result = json.loads(server.stdout.readline())["result"]
    return result.get("isError", False), result["content"][0]["text"]

failed, text = call("macsweep_dry_run", modules=["trash-bins"])
assert not failed, text
plan = json.loads(text)
# The module also lists the Trash of mounted volumes, so look only inside the fixture home.
home = os.path.realpath(os.environ["CFFIXED_USER_HOME"]) + os.sep
planned = [os.path.realpath(item["path"]) for item in plan["items"]]
assert [path for path in planned if path.startswith(home)] == [os.path.realpath(log)], text
for arguments in ({}, {"plan_id": "not-a-plan"}, {"plan_id": plan["planId"], "paths": [log]}):
    failed, text = call("macsweep_request_cleanup", **arguments)
    assert failed, text
failed, text = call("macsweep_cleanup_status", plan_id=plan["planId"])
assert not failed and json.loads(text)["state"] == "planned", text
assert os.path.exists(log), "the dry run removed a file"
server.stdin.close()
assert server.wait(timeout=30) == 0
PY
then
  ok "mcp plans a cleanup, refuses paths and removes nothing"
else
  fail "mcp cleanup plan check failed"
  tail -20 "$MCP_ERR" >&2
fi

# ------------------------------------------------------------------- result
print ""
if (( failures > 0 )); then
  print -u2 "e2e smoke suite: $failures failure(s)"
  exit 1
fi
print "e2e smoke suite: all checks passed"
