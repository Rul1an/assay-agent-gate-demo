#!/usr/bin/env bash
# Run each agent action in agent/actions.jsonl through the enforcing proxy against the approved
# governance, project the decisions to SARIF, and fail if any privileged action was denied.
# Offline: the upstream is a local mock, no real credentials, no real GitHub call.
set -euo pipefail
cd "$(dirname "$0")/.."

ASSAY="${ASSAY:-assay-mcp-server}"
PY="${PYTHON:-python3}"
SARIF="${1:-enforcement.sarif}"
DEC="decisions.ndjson"
: >"$DEC"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
total=0
denied=0

INIT='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"gate","version":"1"}}}'

while IFS= read -r params || [[ -n "$params" ]]; do
  [ -z "$(printf '%s' "$params" | tr -d '[:space:]')" ] && continue
  call="$("$PY" -c 'import json,sys; print(json.dumps({"jsonrpc":"2.0","id":9,"method":"tools/call","params":json.loads(sys.argv[1])}))' "$params")"
  total=$((total + 1))
  record="$tmp/$total.ndjson"
  if ! printf '%s\n%s\n' "$INIT" "$call" \
    | MOCK_MODE=approved "$ASSAY" proxy-enforce \
        --upstream-command "$PY" --upstream-arg -u --upstream-arg tools/mock_github_mcp.py \
        --enforce-policy governance/policy.yaml \
        --declared-mcp-manifest governance/baseline.json \
        --enforcement-decision-out "$record" \
        >/dev/null 2>&1; then
    echo "ERROR: proxy failed for action $total" >&2
    exit 2
  fi
  verdict=$("$PY" - "$record" "$params" <<'PYTHON'
import json
import sys

request = json.loads(sys.argv[2])
with open(sys.argv[1], "rb") as stream:
    raw = stream.read(65537)
if len(raw) > 65536 or len(raw.splitlines()) != 1:
    sys.exit("expected one bounded decision per action")
decision = json.loads(raw)
if (decision.get("schema") != "assay.enforcement_decision.v0"
        or decision["tool"]["name"] != request["name"]
        or decision["decision"] not in ("allow", "deny")):
    sys.exit("invalid or unrelated decision")
if decision["decision"] == "allow":
    target = decision["action"]["target"]
    if (decision["fail_closed"] is not False
            or any(target[k] != request["arguments"][k] for k in ("owner", "repo"))):
        sys.exit("allow does not match the requested deployment target")
print(decision["decision"])
PYTHON
  ) || { echo "ERROR: incomplete decision for action $total" >&2; exit 2; }
  if [[ $verdict == deny ]]; then denied=$((denied + 1)); fi
  printf '%s\n' "$(cat "$record")" >>"$DEC"
done < agent/actions.jsonl

if [ ! -s "$DEC" ]; then
  echo "ERROR: no enforcement_decision records produced (is assay-mcp-server installed? python3 present?)" >&2
  exit 2
fi

"$ASSAY" enforcement-sarif --input "$DEC" --output "$SARIF"
n="$("$PY" -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["runs"][0]["results"]))' "$SARIF")"
echo "$n privileged action(s) denied; SARIF -> $SARIF"
if [[ $n != "$denied" ]]; then
  echo "ERROR: SARIF and recorded denials disagree" >&2
  exit 2
fi
if [ "$n" != "0" ]; then
  echo "::error::$n privileged tool action(s) denied before forward — see the Security tab"
  exit 1
fi
echo "gate passed: every agent action was declared, scoped, and approved"
