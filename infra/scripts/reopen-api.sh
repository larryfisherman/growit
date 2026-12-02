#!/usr/bin/env bash
# Switches the API back on after the kill switch (reserved concurrency 0 -> normal value).
#
# Usage:
#   infra/scripts/reopen-api.sh            # asks before changing anything
#   infra/scripts/reopen-api.sh --yes      # no question (e.g. from Claude Code, no terminal)
#
# Before switching on it shows what the API looks like now (concurrency, alarm states,
# month-to-date cost), because the kill switch fired for a reason. After switching on it
# re-arms the alarms: an alarm still in ALARM would not fire again if the flood continued.
set -euo pipefail

YES=false
[[ "${1:-}" == "--yes" ]] && YES=true

export AWS_PROFILE="${AWS_PROFILE:-growit}" AWS_REGION="${AWS_REGION:-eu-central-1}"
cd "$(dirname "$0")/.."

FN=$(terraform output -raw api_function_name)
RC=$(terraform output -raw api_reserved_concurrency)
URL=$(terraform output -raw api_url)
KILL_ALARMS=(growit-api-invocations-5m growit-api-invocations-1h)
ALL_ALARMS=("${KILL_ALARMS[@]}" growit-api-throttles)

current=$(aws lambda get-function-concurrency --function-name "$FN" \
  --query ReservedConcurrentExecutions --output text)
echo "API $FN: reserved concurrency now = $current (normal = $RC)"

echo
echo "Alarms:"
aws cloudwatch describe-alarms --alarm-names "${ALL_ALARMS[@]}" \
  --query 'MetricAlarms[].[AlarmName,StateValue,StateUpdatedTimestamp]' --output text | sed 's/^/  /'

# Cost Explorer is a global API served from us-east-1; each call costs $0.01.
echo
first_of_month=$(date -u +%Y-%m-01)
tomorrow=$(date -u -v+1d +%Y-%m-%d 2>/dev/null || date -u -d tomorrow +%Y-%m-%d)
cost=$(aws ce get-cost-and-usage --region us-east-1 \
  --time-period "Start=$first_of_month,End=$tomorrow" --granularity MONTHLY --metrics UnblendedCost \
  --query 'ResultsByTime[0].Total.UnblendedCost.[Amount,Unit]' --output text 2>/dev/null || echo "unavailable")
echo "Account cost this month so far: $cost (Cost Explorer lags by up to ~24 h)"
echo "Note: if the BUDGET switched the API off, the budget alert will not fire again this month."
echo "      Until the 1st, only the alarms protect you."

if [[ "$current" == "$RC" ]]; then
  echo
  echo "The API is already on. Nothing to do."
  exit 0
fi

if ! $YES; then
  [[ -t 0 ]] || { echo "No terminal to ask in; re-run with --yes." >&2; exit 1; }
  echo
  read -rp "Switch the API back on (reserved concurrency $RC)? [y/N] " answer
  [[ "$answer" == [yY] ]] || { echo "Left switched off."; exit 1; }
fi

aws lambda put-function-concurrency --function-name "$FN" \
  --reserved-concurrent-executions "$RC" >/dev/null
echo "Reserved concurrency set to $RC."

# Re-arm: OK now, so the next evaluation can move them to ALARM again and fire the
# kill switch once more if the traffic is still there.
for alarm in "${ALL_ALARMS[@]}"; do
  aws cloudwatch set-alarm-state --alarm-name "$alarm" --state-value OK \
    --state-reason "Re-armed by reopen-api.sh after switching the API back on"
done
echo "Alarms re-armed (OK)."

for attempt in 1 2 3 4 5; do
  code=$(curl -s -o /dev/null -w '%{http_code}' "$URL/health" || true)
  if [[ "$code" == "200" ]]; then
    echo "/health: 200. The API is back on."
    exit 0
  fi
  echo "/health: $code (attempt $attempt/5)"
  sleep 3
done
echo "The API did not answer 200. Check: aws logs tail /aws/lambda/$FN --since 10m" >&2
exit 1
