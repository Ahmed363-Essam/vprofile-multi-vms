#!/usr/bin/env bash
# Install / upgrade the whole vprofile stack for the dev environment.
# Usage: envs/dev/deploy.sh [namespace]     (default namespace: default)
set -euo pipefail

NS="${1:-default}"
ENV_DIR="$(cd "$(dirname "$0")" && pwd)"
CHARTS="$ENV_DIR/../../helm"

# Backends first, app last (it needs all three). --wait blocks until pods are Ready.
for chart in mysql memcached rabbitmq vproapp; do
  echo ">>> $chart"
  helm upgrade --install "$chart" "$CHARTS/$chart" \
    --namespace "$NS" --create-namespace \
    -f "$ENV_DIR/$chart-values.yaml" \
    --wait --timeout 10m
done

helm list -n "$NS"

