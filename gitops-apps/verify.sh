#!/usr/bin/env bash
set -euo pipefail
[[ $# == 1 ]] || { echo 'Usage: verify.sh LOCAL_KIND_KUBECONFIG' >&2; exit 2; }
cfg=$1
root=$(cd "$(dirname "$0")/.." && pwd)
k(){ kubectl --kubeconfig "$cfg" "$@"; }
context=$(k config current-context)
server=$(k config view --minify -o jsonpath='{.clusters[0].cluster.server}')
[[ $context == kind-* && $server == https://127.0.0.1:* ]] || { echo 'Disposable local Kind only' >&2; exit 2; }
[[ -z ${DOCKER_HOST:-} || $DOCKER_HOST == unix://* ]]
[[ $(docker context inspect --format '{{.Endpoints.docker.Host}}') == unix://* ]]
prefix="appgit-$(date +%s)-$$"
tmp=$(mktemp -d)
services=(node go spring)
stages=(candidate qa stage prod)
created=()
apps=()
cleanup(){
  for app in "${apps[@]}"; do k -n argocd delete application "$app" --ignore-not-found --wait=false >/dev/null 2>&1 || true; done
  for ns in "${created[@]}"; do k delete namespace "$ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true; done
  rm -rf "$tmp"
}
trap cleanup EXIT
images=()
for service in "${services[@]}"; do
  for version in v1 v2; do
    image="portfolio/rollout-$service:$version"
    docker build --build-arg VERSION="$version" -t "$image" "$root/languages/$service"
    images+=("$image")
  done
done
python3 "$root/gitops-apps/fixture.py" "$tmp/source"
base=$(git -C "$tmp/source" rev-parse qa)
candidate=$(git -C "$tmp/source" rev-parse candidate)
mkdir "$tmp/build" "$tmp/evidence"
chmod 700 "$tmp/evidence"
git clone -q --bare "$tmp/source" "$tmp/build/repo.git"
cp "$root/gitops-multi/git_server.py" "$root/gitops-multi/Dockerfile" "$tmp/build/"
docker build -t gitops-language-source:local "$tmp/build"
images+=(gitops-language-source:local)
arch=$(docker image inspect "${images[0]}" --format '{{.Architecture}}')
docker image save --platform "linux/$arch" -o "$tmp/images.tar" "${images[@]}"
kind load image-archive --name "${context#kind-}" "$tmp/images.tar"
source_ns="$prefix-source"
k create namespace "$source_ns"; created+=("$source_ns")
k -n "$source_ns" apply -f - <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: git-server}
spec:
  replicas: 1
  selector: {matchLabels: {app: git-server}}
  template:
    metadata: {labels: {app: git-server}}
    spec:
      automountServiceAccountToken: false
      containers:
        - name: git-server
          image: gitops-language-source:local
          imagePullPolicy: Never
          ports: [{containerPort: 8080}]
          readinessProbe: {tcpSocket: {port: 8080}}
---
apiVersion: v1
kind: Service
metadata: {name: git-server}
spec:
  selector: {app: git-server}
  ports: [{port: 8080, targetPort: 8080}]
YAML
k -n "$source_ns" rollout status deployment/git-server --timeout=180s
k -n "$source_ns" run probe --image=busybox:1.37 --restart=Never --command -- sleep 1800
k -n "$source_ns" wait --for=condition=Ready pod/probe --timeout=120s
url="http://git-server.$source_ns.svc.cluster.local:8080/repo.git"
for stage in "${stages[@]}"; do
  ns="$prefix-$stage"
  k create namespace "$ns"; created+=("$ns")
  k label namespace "$ns" pod-security.kubernetes.io/enforce=restricted --overwrite >/dev/null
  for service in "${services[@]}"; do
    app="$prefix-$stage-$service"
    k apply -f - <<YAML
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata: {name: $app, namespace: argocd}
spec:
  project: default
  source: {repoURL: $url, targetRevision: $stage, path: release/$service}
  destination: {server: 'https://kubernetes.default.svc', namespace: $ns}
  syncPolicy: {automated: {prune: true, selfHeal: true}}
YAML
    apps+=("$app")
  done
done
refresh(){ for service in "${services[@]}"; do k -n argocd annotate application "$prefix-$1-$service" argocd.argoproj.io/refresh=hard --overwrite >/dev/null; done; }
response(){ k -n "$source_ns" exec probe -- wget -qO- -T 3 "http://$2.$prefix-$1.svc.cluster.local:8080/version" 2>/dev/null || true; }
wait_stage(){
  local stage=$1 wanted=$2 commit=$3 service actual ready sync
  for service in "${services[@]}"; do
    for _ in $(seq 1 100); do
      actual=$(response "$stage" "$service")
      sync=$(k -n argocd get application "$prefix-$stage-$service" -o jsonpath='{.status.sync.status}:{.status.health.status}:{.status.sync.revision}' 2>/dev/null || true)
      ready=$(k -n "$prefix-$stage" get deployment "$service" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || true)
      if [[ $actual == "$service:$wanted" && $sync == "Synced:Healthy:$commit" && $ready == 1 ]]; then break; fi
      sleep 2
    done
    [[ $actual == "$service:$wanted" && $sync == "Synced:Healthy:$commit" && $ready == 1 ]]
    test "$(k -n "$prefix-$stage" get deployment "$service" -o jsonpath='{.spec.template.spec.containers[0].image}')" = "portfolio/rollout-$service:$wanted"
  done
}
for stage in "${stages[@]}"; do refresh "$stage"; done
wait_stage candidate v2 "$candidate"
for stage in qa stage prod; do wait_stage "$stage" v1 "$base"; done
gate(){ python3 "$root/gitops-apps/gate.py" "$tmp/evidence" "$tmp/source" "$1" "$candidate" "${@:2}"; }
if gate stage >/dev/null 2>&1; then echo 'Skipped QA unexpectedly accepted' >&2; exit 1; fi
for stage in qa stage prod; do
  if [[ $stage == prod ]]; then
    if gate prod >/dev/null 2>&1; then echo 'Missing approval unexpectedly accepted' >&2; exit 1; fi
    wait_stage prod v1 "$base"
    gate prod approve
  else
    gate "$stage"
  fi
  test "$(git -C "$tmp/source" rev-parse "$stage")" = "$candidate"
  k -n "$source_ns" exec deployment/git-server -- git --git-dir=/git/repo.git update-ref "refs/heads/$stage" "$candidate" "$base"
  refresh "$stage"
  wait_stage "$stage" v2 "$candidate"
  if [[ $stage == qa ]]; then wait_stage stage v1 "$base"; fi
  if [[ $stage != prod ]]; then wait_stage prod v1 "$base"; fi
done
k -n "$prefix-prod" scale deployment/node --replicas=0
refresh prod
wait_stage prod v2 "$candidate"
echo 'PASS: 12 actual application reconciliations, signed ordered QA/stage/prod promotion, later stages held, production drift repaired'
