#!/usr/bin/env bash
# Closes self sign-up (only an admin can create accounts). Existing users keep signing in.
# Runs the sign-up breaker function, so the pool is changed exactly the way the automatic
# breaker changes it (full copy + one flag + check that nothing else moved).
#
# Usage: infra/scripts/signup-close.sh
set -euo pipefail

export AWS_PROFILE="${AWS_PROFILE:-growit}" AWS_REGION="${AWS_REGION:-eu-central-1}"
cd "$(dirname "$0")/.."

FN=$(terraform output -raw signup_breaker_function_name)
OUT=$(mktemp)
trap 'rm -f "$OUT"' EXIT

aws lambda invoke --function-name "$FN" --cli-binary-format raw-in-base64-out \
  --payload '{"action": "close", "source": "signup-close.sh", "reason": "closed by hand"}' \
  "$OUT" --query FunctionError --output text | grep -qv None && { cat "$OUT" >&2; echo; exit 1; }

python3 -I -c '
import json, sys
r = json.load(open(sys.argv[1]))
print("Sign-up is now CLOSED." if not r["signup_open"] else "Unexpected: sign-up is OPEN.")
print("(It was already closed.)" if not r["changed"] else "")
if r["unexpected"]:
    print("WARNING, other pool settings changed:", json.dumps(r["unexpected"], indent=1)); sys.exit(1)
' "$OUT"
