#!/usr/bin/env bash
set -euo pipefail
[[ $# == 1 ]] || { echo 'Usage: bash scripts/verify-resilience.sh LOCAL_KIND_KUBECONFIG' >&2; exit 2; }
cfg=$1
context=$(kubectl --kubeconfig "$cfg" config current-context)
server=$(kubectl --kubeconfig "$cfg" config view --minify -o jsonpath='{.clusters[0].cluster.server}')
[[ $context == kind-* && $server == https://127.0.0.1:* ]] || { echo 'Use disposable local Kind only' >&2; exit 2; }
root=$(cd "$(dirname "$0")/.." && pwd)
ns="resilience-lab-$(date +%s)-$$"
k(){ kubectl --kubeconfig "$cfg" -n "$ns" "$@"; }
kubectl --kubeconfig "$cfg" create namespace "$ns"
output=$(mktemp)
trap 'rm -f "$output"; kubectl --kubeconfig "$cfg" delete namespace "$ns" --wait=false >/dev/null' EXIT
k apply -k "$root/k8s"
k rollout status deployment/demo-api-blue --timeout=180s
k rollout status deployment/demo-api-green --timeout=180s
k run probe --image=busybox:1.37 --restart=Never --command -- sleep 300
k wait --for=condition=Ready pod/probe --timeout=120s
test "$(k exec probe -- wget -qO- http://demo-api)" = blue
victim=$(k get pods -l app=demo-api,release=blue -o jsonpath='{.items[0].metadata.name}')
old_uid=$(k get pod "$victim" -o jsonpath='{.metadata.uid}')
k exec probe -- sh -ec 'i=0; while [ "$i" -lt 45 ]; do if [ "$(wget -qO- -T 3 http://demo-api)" = blue ]; then echo OK; else echo FAIL; fi; i=$((i+1)); sleep 1; done' > "$output" &
probe_pid=$!
for _ in $(seq 1 10); do if [[ $(grep -c '^OK$' "$output" || true) -ge 2 ]]; then break; fi; sleep 1; done
test "$(grep -c '^OK$' "$output" || true)" -ge 2
k delete pod "$victim" --wait=false
k wait --for=delete "pod/$victim" --timeout=90s
k rollout status deployment/demo-api-blue --timeout=180s
test "$(k get deployment demo-api-blue -o jsonpath='{.status.readyReplicas}')" = 2
if k get pods -l app=demo-api,release=blue -o jsonpath='{.items[*].metadata.uid}' | grep -Fq "$old_uid"; then echo 'Original pod still exists' >&2; exit 1; fi
wait "$probe_pid"
test "$(grep -c '^OK$' "$output")" = 45
test "$(grep -c '^FAIL$' "$output" || true)" = 0
echo 'PASS: one active pod removed, Deployment restored two Ready replicas, 45/45 sampled requests returned blue'
