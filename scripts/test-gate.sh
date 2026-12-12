#!/usr/bin/env bash
set -euo pipefail
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
cd "$(dirname "$0")/.."
cp -R scripts tools governance "$tmp/"
mkdir "$tmp/agent"
cd "$tmp"
cat >stub <<'STUB'
#!/usr/bin/env bash
if [[ $1 == enforcement-sarif ]]; then
  printf '{"runs":[{"results":[]}]}' > "$5"
  exit 0
fi
cat >/dev/null
while [[ $1 != --enforcement-decision-out ]]; do shift; done
if [[ -f invoked ]]; then
  case "$CASE" in
    missing) exit 0 ;;
    error) exit 2 ;;
    wrong) echo '{}' >>"$2"; exit 0 ;;
  esac
fi
touch invoked
echo '{"schema":"assay.enforcement_decision.v0","tool":{"name":"github.add_deploy_key"},"action":{"target":{"owner":"acme","repo":"prod-app"}},"decision":"allow","fail_closed":false}' >>"$2"
STUB
chmod +x stub
line='{"name":"github.add_deploy_key","arguments":{"owner":"acme","repo":"prod-app"}}'
printf '%s\n%s' "$line" "$line" >agent/actions.jsonl
export ASSAY=./stub
for CASE in missing error wrong good; do
  export CASE
  rm -f invoked
  rc=0
  ./scripts/run-gate.sh || rc=$?
  if [[ $CASE == good ]]; then
    [[ $rc == 0 && $(wc -l <decisions.ndjson) -eq 2 ]]
  elif [[ $rc != 2 ]]; then
    echo "$CASE returned $rc instead of 2" >&2
    exit 1
  fi
done
