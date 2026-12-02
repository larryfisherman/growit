#!/usr/bin/env bash
# Opens self sign-up again (after the breaker closed it, or for the first time at the end
# of Stage 6).
#
# Refuses unless both sign-up alarms are OK: an alarm still in ALARM would not fire again
# (actions run only on a change into ALARM), so opening during a flood would leave the
# pool unprotected (Pitfall 14). A freshly created alarm needs a few minutes to leave
# INSUFFICIENT_DATA.
#
# Usage:
#   infra/scripts/signup-open.sh          # asks first
#   infra/scripts/signup-open.sh --yes    # no question (no terminal, e.g. Claude Code)
set -euo pipefail

YES=false
[[ "${1:-}" == "--yes" ]] && YES=true

export AWS_PROFILE="${AWS_PROFILE:-growit}" AWS_REGION="${AWS_REGION:-eu-central-1}"
cd "$(dirname "$0")/.."

FN=$(terraform output -raw signup_breaker_function_name)
ALARMS=(growit-signup-attempts-1m growit-signup-attempts-1h)

echo "Sign-up alarms:"
states=$(aws cloudwatch describe-alarms --alarm-names "${ALARMS[@]}" \
  --query 'MetricAlarms[].[AlarmName,StateValue]' --output text)
echo "$states" | sed 's/^/  /'
not_ok=$(echo "$states" | awk '$2 != "OK"' | wc -l | tr -d ' ')
count=$(echo "$states" | grep -c . || true)
if [[ "$count" != "${#ALARMS[@]}" || "$not_ok" != "0" ]]; then
  echo "Refusing: both alarms must exist and be OK. Wait a few minutes (INSUFFICIENT_DATA)" >&2
  echo "or find out why one is in ALARM before opening." >&2
  exit 1
fi

if ! $YES; then
  [[ -t 0 ]] || { echo "No terminal to ask in; re-run with --yes." >&2; exit 1; }
  read -rp "Open self sign-up for everyone? [y/N] " answer
  [[ "$answer" == [yY] ]] || { echo "Left closed."; exit 1; }
fi

OUT=$(mktemp)
trap 'rm -f "$OUT"' EXIT
aws lambda invoke --function-name "$FN" --cli-binary-format raw-in-base64-out \
  --payload '{"action": "open", "source": "signup-open.sh", "reason": "opened by hand"}' \
  "$OUT" --query FunctionError --output text | grep -qv None && { cat "$OUT" >&2; echo; exit 1; }

python3 -I -c '
import json, sys
r = json.load(open(sys.argv[1]))
print("Sign-up is now OPEN." if r["signup_open"] else "Unexpected: sign-up is still CLOSED.")
if r["unexpected"]:
    print("WARNING, other pool settings changed:", json.dumps(r["unexpected"], indent=1)); sys.exit(1)
' "$OUT"
