#!/usr/bin/env bash
# Part 7 - Policy-as-code gate: test every Kyverno policy BEFORE it reaches the cluster.
#
# Usage:
#   kyverno/validate-policies.sh            # offline checks only (CI / pull requests)
#   kyverno/validate-policies.sh --cluster  # + server-side dry-run against the live cluster
#
# Steps:
#   1. kyverno CLI is installed and matches the cluster version (v1.20.x)
#   2. kyverno test      -> every kyverno/tests/*/kyverno-test.yaml suite (validate, mutate, generate)
#   3. kyverno apply     -> compliant samples must PASS all validate policies
#   4. kyverno apply     -> every non-compliant sample must be rejected with the message
#                           named in its "# expect:" line
#   5. (--cluster) kubectl apply --dry-run=server -> Kyverno's own webhook accepts the policies
# Exit code 0 = safe to merge/apply, 1 = something is wrong.

set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"     # .../kyverno
POLICIES="$ROOT/policies"
TESTS="$ROOT/tests"
SAMPLES="$TESTS/samples"
EXPECTED_CLI="v1.20"

CLUSTER=false
[[ "${1:-}" == "--cluster" ]] && CLUSTER=true

failures=0
ok()   { printf '  \033[32mPASS\033[0m %s\n' "$*"; }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$*"; failures=$((failures + 1)); }
step() { printf '\n\033[1m== %s\033[0m\n' "$*"; }

# ---------------------------------------------------------------- 1. prerequisites
step "1. Kyverno CLI"
if ! command -v kyverno >/dev/null 2>&1; then
  bad "kyverno CLI not found (install ${EXPECTED_CLI}.x: https://github.com/kyverno/kyverno/releases)"
  exit 1
fi
cli_version="$(kyverno version 2>/dev/null | awk '/^Version:/ {print $2}')"
if [[ "$cli_version" == ${EXPECTED_CLI}* ]]; then
  ok "kyverno $cli_version"
else
  bad "kyverno $cli_version found, expected ${EXPECTED_CLI}.x (older CLIs do not understand policies.kyverno.io/v1)"
fi

# ---------------------------------------------------------------- 2. kyverno test
step "2. kyverno test (expected results per policy)"
while IFS= read -r suite; do
  dir="$(dirname "$suite")"
  name="${dir#"$ROOT"/}"
  if out="$(kyverno test "$dir" --remove-color 2>&1)"; then
    ok "$name: $(grep -o 'Test Summary:.*' <<<"$out")"
  else
    bad "$name: $(grep -o 'Test Summary:.*' <<<"$out" || echo 'error')"
    grep -E 'Want|rror' <<<"$out" | sed 's/^/        /'
  fi
done < <(find "$TESTS" -name kyverno-test.yaml | sort)

# ---------------------------------------------------------------- 3. compliant samples
step "3. kyverno apply - compliant manifests must pass"
for f in "$SAMPLES"/compliant/*.yaml; do
  if out="$(kyverno apply "$POLICIES/validate" --resource "$f" --remove-color 2>&1)"; then
    ok "$(basename "$f"): $(grep -o 'pass: .*' <<<"$out")"
  else
    bad "$(basename "$f") should pass but was rejected:"
    grep -E '^[0-9]+ - ' <<<"$out" | sed 's/^/        /'
  fi
done

# ---------------------------------------------------------------- 4. non-compliant samples
step "4. kyverno apply - non-compliant manifests must be rejected"
for f in "$SAMPLES"/noncompliant/*.yaml; do
  out="$(kyverno apply "$POLICIES/validate" --resource "$f" --remove-color 2>&1)"
  rc=$?
  fails="$(grep -oE 'fail: [0-9]+' <<<"$out" | awk '{print $2}')"
  # each sample names the exact violation it must be rejected for ("# expect: <message>"),
  # so a weakened rule cannot hide behind another rule of the same policy
  expect="$(sed -n 's/^# expect: //p' "$f" | head -1)"
  if [[ $rc -eq 0 || "${fails:-0}" -lt 1 ]]; then
    bad "$(basename "$f") was NOT rejected (a policy is too weak or broken)"
  elif [[ -n "$expect" ]] && ! grep -qF -- "$expect" <<<"$out"; then
    bad "$(basename "$f") rejected for the wrong reason, expected: \"$expect\""
    grep -E '^[0-9]+ - ' <<<"$out" | sed 's/^/        got: /'
  else
    ok "$(basename "$f") rejected -> ${expect:-$(grep -m1 -E '^[0-9]+ - ' <<<"$out" | cut -c1-90)}"
  fi
done

# ---------------------------------------------------------------- 5. live cluster (optional)
if $CLUSTER; then
  step "5. kubectl apply --dry-run=server (Kyverno accepts the policies)"
  for d in validate audit mutate generate; do
    if out="$(kubectl apply --dry-run=server -f "$POLICIES/$d" 2>&1)"; then
      ok "policies/$d"
    else
      bad "policies/$d"; sed 's/^/        /' <<<"$out"
    fi
  done
  if out="$(kubectl apply --dry-run=server -f "$ROOT/exceptions" 2>&1)"; then
    ok "exceptions"
  else
    bad "exceptions"; sed 's/^/        /' <<<"$out"
  fi
fi

# ---------------------------------------------------------------- summary
echo
if [[ $failures -eq 0 ]]; then
  printf '\033[32mAll checks passed - policies are safe to merge/apply.\033[0m\n'
  exit 0
fi
printf '\033[31m%d check(s) failed - do NOT merge/apply.\033[0m\n' "$failures"
exit 1
