#!/usr/bin/env bash
# Part 8 - Acceptance criteria, checked against the LIVE cluster (namespace vprofileapp).
#
# Usage:  kyverno/acceptance/run-acceptance.sh | tee kyverno/evidence/part8-acceptance.txt
#
#   1. Admission enforcement   - non-compliant Pods are DENIED with a clear message
#   2. Automatic mutation      - a bare Pod is admitted with secure defaults injected
#   3. Automatic generation    - a new namespace gets NetworkPolicies, ResourceQuota,
#                                LimitRange and the cloned pull Secret
#   4. Compliance visibility   - PolicyReports, Policy Reporter metrics, alert delivered
#                                (from the Audit-mode require-probes policy)
#   5. Policy-as-code          - validate-policies.sh --cluster passes
# Everything the script creates is deleted again at the end.

set -uo pipefail
KYV="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NS=vprofileapp
TMPNS="acceptance-$(date +%s)"
failures=0
ok()   { echo "  PASS $*"; }
bad()  { echo "  FAIL $*"; failures=$((failures + 1)); }
step() { echo; echo "== $*"; }
cleanup() {
  kubectl delete pod -n "$NS" acc-bare --ignore-not-found --wait=false >/dev/null 2>&1
  kubectl delete ns "$TMPNS" --ignore-not-found --wait=false >/dev/null 2>&1
}
trap cleanup EXIT

echo "Acceptance run: $(date -u +%FT%TZ)   cluster: $(kubectl config current-context)"
kubectl get ns "$NS" >/dev/null 2>&1 || { echo "namespace $NS missing"; exit 1; }
alerts_before="$(kubectl logs -n policy-reporter deploy/alert-receiver 2>/dev/null | grep -c 'alert received')"

# ------------------------------------------------------------------ 1
step "1. Admission enforcement (kubectl apply into $NS must be denied)"
for f in privileged privilege-escalation root root-uid untrusted-registry latest-tag host-namespaces host-pid hostpath; do
  file="$KYV/tests/samples/noncompliant/$f.yaml"
  if out="$(kubectl apply -n "$NS" -f "$file" 2>&1)"; then
    bad "$f was ADMITTED"; kubectl delete -n "$NS" -f "$file" --wait=false >/dev/null 2>&1
  else
    ok "$f denied: $(grep -o 'Policy [a-z-]* failed: .*' <<<"$out" | cut -c1-120)"
  fi
done
echo "  NOTE no-resources.yaml is not expected to be denied: the add-default-resources"
echo "       mutation (criterion 2) fills in requests/limits before validation runs."

# ------------------------------------------------------------------ 2
step "2. Automatic mutation (Pod without securityContext / resources / labels)"
kubectl run acc-bare -n "$NS" --image=busybox:1.36 --command -- sleep 3600 >/dev/null 2>&1 \
  || bad "bare pod was not admitted"
spec="$(kubectl get pod acc-bare -n "$NS" -o json 2>/dev/null)"
check() { # description  jq-like python expression
  if python3 -c "import json,sys; p=json.loads(sys.argv[1]); sys.exit(0 if ($2) else 1)" "$spec" 2>/dev/null; then ok "$1"; else bad "$1"; fi
}
check "runAsNonRoot: true injected"              "p['spec']['securityContext'].get('runAsNonRoot') is True"
check "runAsUser: 1001 injected"                 "p['spec']['securityContext'].get('runAsUser') == 1001"
check "allowPrivilegeEscalation: false injected" "p['spec']['containers'][0]['securityContext'].get('allowPrivilegeEscalation') is False"
check "readOnlyRootFilesystem: true injected"    "p['spec']['containers'][0]['securityContext'].get('readOnlyRootFilesystem') is True"
check "requests + limits injected"               "all(k in p['spec']['containers'][0]['resources'].get(t,{}) for t in ('requests','limits') for k in ('cpu','memory'))"
check "team / environment labels injected"       "'team' in p['metadata']['labels'] and 'environment' in p['metadata']['labels']"
echo "  kubectl get pod acc-bare -n $NS -o yaml (excerpt):"
kubectl get pod acc-bare -n "$NS" -o jsonpath='    labels: {.metadata.labels}{"\n"}    podSecurityContext: {.spec.securityContext}{"\n"}    container securityContext: {.spec.containers[0].securityContext}{"\n"}    resources: {.spec.containers[0].resources}{"\n"}'

# ------------------------------------------------------------------ 3
step "3. Automatic generation (new namespace $TMPNS)"
kubectl create ns "$TMPNS" >/dev/null
for i in $(seq 1 30); do
  n="$(kubectl get networkpolicy,resourcequota,limitrange,secret -n "$TMPNS" --no-headers 2>/dev/null | grep -cE 'default-deny-all|allow-dns|default-quota|default-limits|regcred')"
  [[ "$n" -ge 5 ]] && break; sleep 2
done
for o in networkpolicy/default-deny-all networkpolicy/allow-dns resourcequota/default-quota limitrange/default-limits secret/regcred; do
  kubectl get "$o" -n "$TMPNS" >/dev/null 2>&1 && ok "$o created" || bad "$o missing"
done

# ------------------------------------------------------------------ 4
step "4. Compliance visibility"
for ns in dev "$NS"; do
  kubectl get policyreport -n "$ns" -o json | python3 -c '
import json,sys
from collections import Counter
c=Counter(x["result"] for r in json.load(sys.stdin)["items"] for x in r.get("results",[]))
print("  PolicyReports in %-12s" % sys.argv[1], dict(c))' "$ns"
done
if kubectl get svc policy-reporter -n policy-reporter >/dev/null 2>&1; then
  ok "Policy Reporter installed: $(kubectl get pods -n policy-reporter --no-headers | awk '{printf "%s(%s) ", $1, $3}')"
  metrics="$(kubectl get --raw /api/v1/namespaces/policy-reporter/services/policy-reporter:8080/proxy/metrics 2>/dev/null)"
  if grep -q '^policy_report_result' <<<"$metrics"; then
    ok "Prometheus metrics exposed ($(grep -c '^policy_report_result' <<<"$metrics") policy_report_result series)"
  else
    bad "no policy_report_result metrics"
  fi
  # acc-bare (step 2) has no probes -> require-probes (Audit, severity medium) reports a fail,
  # which Policy Reporter must push to the webhook target (minimumSeverity: medium)
  before="${alerts_before:-0}"
  for i in $(seq 1 30); do
    after="$(kubectl logs -n policy-reporter deploy/alert-receiver 2>/dev/null | grep -c 'alert received')"
    [[ "$after" -gt "$before" ]] && break; sleep 3
  done
  if [[ "${after:-0}" -gt "$before" ]]; then
    ok "violation notification delivered to the webhook target ($((after - before)) new alert(s))"
    kubectl logs -n policy-reporter deploy/alert-receiver --tail=40 2>/dev/null | grep -m1 -oE '"message":"[^"]{0,140}' | sed 's/^/        /'
  else
    bad "no notification received by alert-receiver within 90s"
  fi
else
  bad "Policy Reporter is not installed"
fi

# ------------------------------------------------------------------ 5
step "5. Policy-as-code (validate-policies.sh --cluster)"
gate="$("$KYV/validate-policies.sh" --cluster 2>&1)"; rc=$?
sed 's/\x1b\[[0-9;]*m//g; s/^/  /' <<<"$gate"
if [[ $rc -eq 0 ]]; then
  ok "validate-policies.sh passed"
else
  bad "validate-policies.sh failed"
fi

echo
[[ $failures -eq 0 ]] && { echo "ALL ACCEPTANCE CRITERIA PASSED"; exit 0; }
echo "$failures acceptance check(s) FAILED"; exit 1
