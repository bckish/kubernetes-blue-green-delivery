#!/usr/bin/env bash
set -euo pipefail
[[ $# == 1 ]] || { echo 'Usage: bash scripts/verify-rollouts.sh LOCAL_KIND_KUBECONFIG' >&2; exit 2; }
cfg=$1
context=$(kubectl --kubeconfig "$cfg" config current-context)
server=$(kubectl --kubeconfig "$cfg" config view --minify -o jsonpath='{.clusters[0].cluster.server}')
[[ $context == kind-* && $server == https://127.0.0.1:* ]] || { echo 'Use disposable local Kind only' >&2; exit 2; }
root=$(cd "$(dirname "$0")/.." && pwd)
ns="rollout-lab-$(date +%s)-$$"
k(){ kubectl --kubeconfig "$cfg" -n "$ns" "$@"; }
kubectl --kubeconfig "$cfg" create namespace "$ns"
trap 'kubectl --kubeconfig "$cfg" delete namespace "$ns" --wait=false >/dev/null' EXIT
k apply -f "$root/rollouts/demo.yaml"
k run probe --image=busybox:1.37 --restart=Never --command -- sleep 600
k wait --for=condition=Ready pod/probe --timeout=120s
fetch(){ k exec probe -- wget -qO- -T 2 "http://$1/"; }
expect(){ for _ in $(seq 1 90); do if [[ $(fetch "$1" 2>/dev/null || true) == "$2" ]]; then return; fi; sleep 2; done; echo "Expected $1 to return $2" >&2; return 1; }
change(){ k patch rollout demo --type=json -p="[{\"op\":\"replace\",\"path\":\"/spec/template/spec/volumes/0/configMap/name\",\"value\":\"rollout-$1\"}]"; }
k wait --for=jsonpath='{.status.phase}'=Healthy rollout/demo --timeout=180s
expect active blue
expect preview blue
blue_hash=$(k get service active -o jsonpath='{.spec.selector.rollouts-pod-template-hash}')
change green
k wait --for=jsonpath='{.status.phase}'=Paused rollout/demo --timeout=180s
expect preview green
expect active blue
kubectl argo rollouts promote demo --kubeconfig "$cfg" -n "$ns"
k wait --for=jsonpath='{.status.phase}'=Healthy rollout/demo --timeout=180s
expect active green
k wait --for=jsonpath='{.spec.replicas}'=0 "rs/demo-$blue_hash" --timeout=90s
change blue
k wait --for=jsonpath='{.status.phase}'=Paused rollout/demo --timeout=180s
expect preview blue
expect active green
kubectl argo rollouts promote demo --kubeconfig "$cfg" -n "$ns"
k wait --for=jsonpath='{.status.phase}'=Healthy rollout/demo --timeout=180s
expect active blue
echo 'PASS: active traffic stayed on prior version until each explicit promotion; blue → green → blue'
