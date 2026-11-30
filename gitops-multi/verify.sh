#!/usr/bin/env bash
set -euo pipefail
[[ $# == 1 ]] || { echo 'Usage: bash gitops-multi/verify.sh LOCAL_KIND_KUBECONFIG' >&2; exit 2; }
cfg=$1
context=$(kubectl --kubeconfig "$cfg" config current-context)
server=$(kubectl --kubeconfig "$cfg" config view --minify -o jsonpath='{.clusters[0].cluster.server}')
[[ $context == kind-* && $server == https://127.0.0.1:* ]] || { echo 'Use disposable local Kind only' >&2; exit 2; }
root=$(cd "$(dirname "$0")" && pwd)
k(){ kubectl --kubeconfig "$cfg" "$@"; }
for ns in git-promotion argo-dev argo-qa argo-prod flux-dev flux-qa flux-prod; do if k get namespace "$ns" >/dev/null 2>&1; then echo "Namespace exists: $ns" >&2; exit 2; fi; done
bash "$root/fixture.sh"
archive=$(mktemp)
trap 'rm -f "$archive"' EXIT
arch=$(docker image inspect gitops-promotion-source:local --format '{{.Architecture}}')
docker image save --platform "linux/$arch" -o "$archive" gitops-promotion-source:local
kind load image-archive --name "${context#kind-}" "$archive"
k apply -f "$root/server.yaml"
k -n git-promotion rollout status deployment/git-server --timeout=180s
url=http://git-server.git-promotion.svc.cluster.local:8080/repo.git
for env in dev qa prod; do
  k create namespace "argo-$env"
  k create namespace "flux-$env"
  k apply -f - <<EOF
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata: {name: promotion-$env, namespace: argocd}
spec:
  project: default
  source: {repoURL: $url, targetRevision: $env, path: release}
  destination: {server: 'https://kubernetes.default.svc', namespace: argo-$env}
  syncPolicy: {automated: {prune: true, selfHeal: true}}
---
apiVersion: source.toolkit.fluxcd.io/v1
kind: GitRepository
metadata: {name: promotion-$env, namespace: flux-system}
spec:
  interval: 10s
  url: $url
  ref: {branch: $env}
---
apiVersion: kustomize.toolkit.fluxcd.io/v1
kind: Kustomization
metadata: {name: promotion-$env, namespace: flux-system}
spec:
  interval: 10s
  retryInterval: 5s
  prune: true
  sourceRef: {kind: GitRepository, name: promotion-$env}
  path: ./release
  targetNamespace: flux-$env
EOF
done
refresh(){ k -n argocd annotate application "promotion-$1" argocd.argoproj.io/refresh=hard --overwrite >/dev/null; k -n flux-system annotate gitrepository "promotion-$1" reconcile.fluxcd.io/requestedAt="$(date +%s)" --overwrite >/dev/null; }
version(){ k -n "$1-$2" get configmap release-state -o jsonpath='{.data.release}' 2>/dev/null || true; }
wait_stage(){ for _ in $(seq 1 100); do if [[ $(version argo "$1") == "$2" && $(version flux "$1") == "$2" ]]; then return; fi; sleep 3; done; echo "Stage $1 did not reach $2" >&2; return 1; }
for env in dev qa prod; do refresh "$env"; wait_stage "$env" v1; done
candidate=$(k -n git-promotion exec deployment/git-server -- git --git-dir=/git/repo.git rev-parse refs/heads/candidate)
for env in dev qa prod; do
  k -n git-promotion exec deployment/git-server -- git --git-dir=/git/repo.git update-ref "refs/heads/$env" "$candidate"
  refresh "$env"
  wait_stage "$env" v2
  if [[ $env == dev ]]; then test "$(version argo qa)" = v1 && test "$(version flux qa)" = v1; fi
  if [[ $env != prod ]]; then test "$(version argo prod)" = v1 && test "$(version flux prod)" = v1; fi
done
for controller in argo flux; do k -n "$controller-prod" patch configmap release-state --type=merge -p '{"data":{"release":"drift"}}'; done
refresh prod
wait_stage prod v2
for env in dev qa prod; do
  test "$(k -n argocd get application "promotion-$env" -o jsonpath='{.status.sync.revision}')" = "$candidate"
  k -n flux-system get kustomization "promotion-$env" -o jsonpath='{.status.lastAppliedRevision}' | grep -Fq "$candidate"
done
echo 'PASS: actual Argo CD and Flux reconciled separate dev, QA and prod stages at the same candidate commit and repaired drift'
