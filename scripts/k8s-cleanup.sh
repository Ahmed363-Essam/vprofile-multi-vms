#!/usr/bin/env bash
# Keep the local minikube cluster lean (2 vCPU / 10 GiB) between tasks.
#
#   scripts/k8s-cleanup.sh status            # CPU/RAM/disk usage + what reserves CPU
#   scripts/k8s-cleanup.sh ns <name>...      # delete finished task namespaces (+ finished pods)
#   scripts/k8s-cleanup.sh heal              # after an unclean stop: restart pods stuck in
#                                            # Completed/Error/Unknown (e.g. Kyverno admission)
#   scripts/k8s-cleanup.sh images            # remove unused images INSIDE minikube
#                                            # (frees disk; they must be downloaded again later)
#
# Protected namespaces are never deleted: system, kyverno, argocd, policy-reporter.
# A namespace that an ArgoCD Application deploys into is skipped: ArgoCD would recreate it.
# Remove the Application first (kubectl delete application <app> -n argocd).

set -uo pipefail
PROTECTED="kube-system kube-public kube-node-lease default kyverno argocd policy-reporter"

usage() { sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }

status() {
  echo "== Node reservations (pods cannot start when CPU requests reach 100%)"
  kubectl describe node minikube | grep -A6 'Allocated resources' | grep -E 'cpu|memory' | sed 's/^/  /'
  echo "== CPU requests per namespace"
  kubectl get pods -A -o json | python3 -c '
import json,sys,collections
def m(v): return int(float(v[:-1])) if v.endswith("m") else int(float(v)*1000)
c=collections.Counter()
for p in json.load(sys.stdin)["items"]:
  if p["status"].get("phase") in ("Succeeded","Failed"): continue
  for ct in p["spec"]["containers"]:
    c[p["metadata"]["namespace"]]+=m(ct.get("resources",{}).get("requests",{}).get("cpu","0"))
for k,v in c.most_common(): print(f"  {k:18} {v:>5}m")'
  echo "== Real usage (docker)"
  docker stats --no-stream --format '  {{.Name}}\t{{.MemUsage}}\tCPU {{.CPUPerc}}'
  echo "== Disk"
  df -h / | tail -1 | awk '{print "  host  /:", $4, "free of", $2}'
  minikube ssh -- df -h / 2>/dev/null | tail -1 | awk '{print "  minikube:", $4, "free"}'
  echo "== Pods not Running"
  kubectl get pods -A --no-headers 2>/dev/null | grep -v Running | sed 's/^/  /' || echo "  none"
}

delete_ns() {
  [[ $# -eq 0 ]] && usage
  local argocd_ns
  argocd_ns="$(kubectl get applications -n argocd -o jsonpath='{range .items[*]}{.spec.destination.namespace}{"\n"}{end}' 2>/dev/null | sort -u)"
  for ns in "$@"; do
    if [[ " $PROTECTED " == *" $ns "* ]]; then
      echo "SKIP $ns: protected namespace"; continue
    fi
    if grep -qx "$ns" <<<"$argocd_ns"; then
      echo "SKIP $ns: an ArgoCD Application deploys into it and would recreate it."
      echo "     Delete the Application first: kubectl get applications -n argocd"; continue
    fi
    if ! kubectl get ns "$ns" >/dev/null 2>&1; then
      echo "SKIP $ns: not found"; continue
    fi
    echo "DELETE namespace $ns ..."
    kubectl delete ns "$ns" --timeout=180s
  done
  echo "Deleting finished pods (Succeeded/Failed) in all namespaces ..."
  kubectl delete pods -A --field-selector=status.phase==Succeeded --ignore-not-found >/dev/null
  kubectl delete pods -A --field-selector=status.phase==Failed --ignore-not-found >/dev/null
  echo; status
}

heal() {
  # Pods of a Deployment/StatefulSet/DaemonSet that are not Running after a crash are
  # deleted; their controller recreates them. Pods of Jobs are left alone.
  kubectl get pods -A -o json | python3 -c '
import json,sys
for p in json.load(sys.stdin)["items"]:
  owners=[o["kind"] for o in p["metadata"].get("ownerReferences",[])]
  phase=p["status"].get("phase")
  ready=all(c.get("ready") for c in p["status"].get("containerStatuses",[]) or [{"ready":False}])
  if any(k in ("ReplicaSet","StatefulSet","DaemonSet") for k in owners) and (phase!="Running" or not ready):
    print(p["metadata"]["namespace"], p["metadata"]["name"])' | while read -r ns name; do
      echo "restart $ns/$name"; kubectl delete pod -n "$ns" "$name" --wait=false >/dev/null
    done
  # the minikube storage provisioner is a bare pod (no controller)
  if ! kubectl get pod storage-provisioner -n kube-system --no-headers 2>/dev/null | grep -q Running; then
    echo "restart kube-system/storage-provisioner"
    kubectl delete pod storage-provisioner -n kube-system --ignore-not-found >/dev/null
    minikube addons enable storage-provisioner >/dev/null 2>&1
  fi
  echo "waiting 60s for pods to come back ..."; sleep 60
  kubectl get pods -A --no-headers | grep -v Running || echo "all pods Running"
}

images() {
  echo "Images inside minikube that no container uses will be removed."
  echo "They must be downloaded again when needed (slow network!)."
  read -r -p "Continue? [y/N] " a; [[ "$a" == [yY] ]] || exit 0
  minikube ssh -- sudo crictl rmi --prune
  minikube ssh -- df -h / | tail -1
}

case "${1:-}" in
  status) status ;;
  ns)     shift; delete_ns "$@" ;;
  heal)   heal ;;
  images) images ;;
  *)      usage ;;
esac
