#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
[[ -z ${DOCKER_HOST:-} || $DOCKER_HOST == unix://* ]]
[[ $(docker context inspect --format '{{.Endpoints.docker.Host}}') == unix://* ]]
tmp=$(mktemp -d)
chmod 700 "$tmp"
suffix="$(date +%s)-$$"
cluster="platform-$suffix"
registry="registry-$suffix"
network="registry-net-$suffix"
cfg="$tmp/kubeconfig"
cleanup(){
  local result=$?
  if [[ $result != 0 && -f $cfg ]]; then
    k -n no-credentials describe pod private-image >&2 || true
    k -n candidate get pods >&2 || true
    k -n qa get pods >&2 || true
  fi
  kind delete cluster --name "$cluster" --kubeconfig "$cfg" >/dev/null 2>&1 || true
  docker rm -fv "$registry" >/dev/null 2>&1 || true
  docker network rm "$network" >/dev/null 2>&1 || true
  rm -rf "$tmp"
}
trap cleanup EXIT
k(){ kubectl --kubeconfig "$cfg" "$@"; }
kind create cluster --name "$cluster" --image kindest/node:v1.34.3 --kubeconfig "$cfg" --wait 120s
[[ $(k config current-context) == "kind-$cluster" && $(k config view --minify -o jsonpath='{.clusters[0].cluster.server}') == https://127.0.0.1:* ]]
docker network create --internal "$network" >/dev/null
docker network connect "$network" "$cluster-control-plane"
mkdir "$tmp/registry" "$tmp/auth" "$tmp/source" "$tmp/manifests" "$tmp/source-build"
password=$(openssl rand -hex 24)
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=$registry" -addext "subjectAltName=DNS:$registry" -keyout "$tmp/registry/key.pem" -out "$tmp/registry/ca.crt" >/dev/null 2>&1
docker run --rm --entrypoint htpasswd httpd:2.4-alpine -Bbn lab "$password" > "$tmp/auth/htpasswd"
docker run -d --name "$registry" --network "$network" -v "$tmp/registry:/certs:ro" -v "$tmp/auth:/auth:ro" -e REGISTRY_HTTP_TLS_CERTIFICATE=/certs/ca.crt -e REGISTRY_HTTP_TLS_KEY=/certs/key.pem -e REGISTRY_AUTH=htpasswd -e REGISTRY_AUTH_HTPASSWD_REALM=Local -e REGISTRY_AUTH_HTPASSWD_PATH=/auth/htpasswd registry:3.0.0 >/dev/null
repo="$registry:5000"
certdir="/etc/containerd/certs.d/$repo"
docker exec "$cluster-control-plane" mkdir -p "$certdir"
docker cp "$tmp/registry/ca.crt" "$cluster-control-plane:$certdir/ca.crt"
printf 'server = "https://%s"\n[host."https://%s"]\n  capabilities = ["pull", "resolve"]\n  ca = "%s/ca.crt"\n' "$repo" "$repo" "$certdir" | docker exec -i "$cluster-control-plane" cp /dev/stdin "$certdir/hosts.toml"
# Skopeo uses only the lab trust anchor and generated basic credentials, not host Docker configuration.
skopeo(){ docker run --rm --network "$network" -v "$tmp:/scratch" -v "$tmp/registry/ca.crt:/certs/ca.crt:ro" quay.io/skopeo/stable:v1.21.0 "$@"; }
git -C "$tmp/source" init -q -b main
git -C "$tmp/source" config user.name 'Synthetic CI'
git -C "$tmp/source" config user.email ci@example.invalid
cp "$root/languages/node/"{Dockerfile,server.mjs} "$tmp/source/"
cp "$root/platform/smoke.mjs" "$tmp/source/"
printf '#!/bin/sh\ngit rev-parse HEAD > .git/pending-revision\n' > "$tmp/source/.git/hooks/post-commit"
chmod +x "$tmp/source/.git/hooks/post-commit"
source_commit(){
  printf '%s\n' "$1" > "$tmp/source/version"
  git -C "$tmp/source" add .
  git -C "$tmp/source" commit -qm "synthetic source $1"
  git -C "$tmp/source" rev-parse HEAD
}
pipeline(){
  local revision=$1 build version tag arch digest
  [[ $(<"$tmp/source/.git/pending-revision") == "$revision" && $(git -C "$tmp/source" rev-parse HEAD) == "$revision" ]] || return 1
  build="$tmp/source-build/$revision"
  mkdir "$build"
  git -C "$tmp/source" archive "$revision" | tar -xf - -C "$build" || return 1
  version=$(<"$build/version")
  [[ $version == v1 || $version == v2 ]] || return 1
  tag="portfolio-platform:$revision"
  docker build --build-arg VERSION="$version" -t "$tag" "$build" >&2 || return 1
  docker run --rm --network none -v "$build/smoke.mjs:/app/smoke.mjs:ro" "$tag" node smoke.mjs >&2 || return 1
  arch=$(docker image inspect "$tag" --format '{{.Architecture}}')
  docker image save --platform "linux/$arch" -o "$tmp/image.tar" "$tag" || return 1
  skopeo copy --dest-cert-dir /certs --dest-creds "lab:$password" --digestfile /scratch/image.digest docker-archive:/scratch/image.tar "docker://$repo/lab/node:$revision" >&2 || return 1
  digest=$(<"$tmp/image.digest")
  [[ $digest =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s/lab/node@%s' "$repo" "$digest"
}
first=$(source_commit v1)
first_image=$(pipeline "$first")
second=$(source_commit v2)
second_image=$(pipeline "$second")
[[ $first_image != "$second_image" ]]
git -C "$tmp/manifests" init -q -b candidate
git -C "$tmp/manifests" config user.name 'Synthetic CI'
git -C "$tmp/manifests" config user.email ci@example.invalid
python3 "$root/platform/manifest.py" "$tmp/manifests" "$first" "$first_image" v1
git -C "$tmp/manifests" add .
git -C "$tmp/manifests" commit -qm 'tested source v1'
base=$(git -C "$tmp/manifests" rev-parse HEAD)
git -C "$tmp/manifests" branch qa "$base"
python3 "$root/platform/manifest.py" "$tmp/manifests" "$second" "$second_image" v2
git -C "$tmp/manifests" commit -qam 'tested source v2'
candidate=$(git -C "$tmp/manifests" rev-parse HEAD)
# A deliberately invalid synthetic build must stop before publishing or changing release refs.
printf '\ninvalid JavaScript syntax @\n' >> "$tmp/source/server.mjs"
bad=$(source_commit v2)
if pipeline "$bad" >/dev/null 2>&1; then echo 'Invalid build unexpectedly published' >&2; exit 1; fi
test "$(git -C "$tmp/manifests" rev-parse qa)" = "$base"
test "$(git -C "$tmp/manifests" rev-parse candidate)" = "$candidate"
if skopeo inspect --cert-dir /certs --creds "lab:$password" "docker://$repo/lab/node:$bad" >/dev/null 2>&1; then echo 'Failed build tag unexpectedly present' >&2; exit 1; fi
mkdir "$tmp/git-build" "$tmp/evidence"
git clone -q --bare "$tmp/manifests" "$tmp/git-build/repo.git"
cp "$root/gitops-multi/"{git_server.py,Dockerfile} "$tmp/git-build/"
docker build -t platform-git-source:local "$tmp/git-build"
arch=$(docker image inspect platform-git-source:local --format '{{.Architecture}}')
docker image save --platform "linux/$arch" -o "$tmp/git.tar" platform-git-source:local
kind load image-archive --name "$cluster" "$tmp/git.tar"
helm --kubeconfig "$cfg" upgrade --install argocd argo-cd --repo https://argoproj.github.io/argo-helm --version 10.20.0 --namespace argocd --create-namespace --wait --timeout 5m
k create namespace source
k -n source apply -f - <<YAML
apiVersion: apps/v1
kind: Deployment
metadata: {name: git}
spec:
  replicas: 1
  selector: {matchLabels: {app: git}}
  template:
    metadata: {labels: {app: git}}
    spec:
      automountServiceAccountToken: false
      containers:
        - name: git
          image: platform-git-source:local
          imagePullPolicy: Never
          ports: [{containerPort: 8080}]
          readinessProbe: {tcpSocket: {port: 8080}}
---
apiVersion: v1
kind: Service
metadata: {name: git}
spec:
  selector: {app: git}
  ports: [{port: 8080, targetPort: 8080}]
YAML
k -n source rollout status deployment/git --timeout=180s
k -n source run probe --image=busybox:1.37 --restart=Never --command -- sleep 1800
k -n source wait --for=condition=Ready pod/probe --timeout=120s
k create namespace no-credentials
k -n no-credentials run private-image --image="$first_image" --image-pull-policy=Always --restart=Never
for _ in $(seq 1 60); do
  reason=$(k -n no-credentials get pod private-image -o jsonpath='{.status.containerStatuses[0].state.waiting.reason}' 2>/dev/null || true)
  [[ $reason == ErrImagePull || $reason == ImagePullBackOff ]] && break
  sleep 2
done
[[ $reason == ErrImagePull || $reason == ImagePullBackOff ]]
k -n no-credentials describe pod private-image | grep -Ei '401|unauthorized|authentication required|no basic auth credentials'
for env in candidate qa; do
  k create namespace "$env"
  k label namespace "$env" pod-security.kubernetes.io/enforce=restricted
  k -n "$env" create secret docker-registry registry-read --docker-server="$repo" --docker-username=lab --docker-password="$password"
  k apply -f - <<YAML
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata: {name: $env, namespace: argocd}
spec:
  project: default
  source: {repoURL: 'http://git.source.svc.cluster.local:8080/repo.git', targetRevision: $env, path: release}
  destination: {server: 'https://kubernetes.default.svc', namespace: $env}
  syncPolicy: {automated: {prune: true, selfHeal: true}}
YAML
done
refresh(){ k -n argocd annotate application "$1" argocd.argoproj.io/refresh=hard --overwrite >/dev/null; }
wait_release(){
  local env=$1 revision=$2 version=$3 image=$4 source_sha=$5 response status
  for _ in $(seq 1 100); do
    response=$(k -n source exec probe -- wget -qO- -T 3 "http://node.$env.svc.cluster.local:8080/version" 2>/dev/null || true)
    status=$(k -n argocd get application "$env" -o jsonpath='{.status.sync.status}:{.status.health.status}:{.status.sync.revision}' 2>/dev/null || true)
    [[ $response == "node:$version" && $status == "Synced:Healthy:$revision" ]] && break
    sleep 2
  done
  [[ $response == "node:$version" && $status == "Synced:Healthy:$revision" ]]
  test "$(k -n "$env" get deployment node -o jsonpath='{.spec.template.spec.containers[0].image}')" = "$image"
  test "$(k -n "$env" get deployment node -o jsonpath='{.spec.template.metadata.annotations.lab\.source-revision}')" = "$source_sha"
  test "$(k -n "$env" get resourcequota application-budget -o jsonpath='{.spec.hard.pods}')" = 4
}
refresh candidate; refresh qa
wait_release candidate "$candidate" v2 "$second_image" "$second"
wait_release qa "$base" v1 "$first_image" "$first"
# Reuse the repository's signed QA release gate following actual candidate health and inference.
python3 "$root/gitops-apps/gate.py" "$tmp/evidence" "$tmp/manifests" qa "$candidate"
k -n source exec deployment/git -- git --git-dir=/git/repo.git update-ref refs/heads/qa "$candidate" "$base"
refresh qa
wait_release qa "$candidate" v2 "$second_image" "$second"
k -n qa scale deployment/node --replicas=0
refresh qa
wait_release qa "$candidate" v2 "$second_image" "$second"
echo 'PASS: source commit event, image test, TLS/auth registry digest, denied no-secret pull, actual Argo CD candidate and signed QA release, failed build held, quota and drift repair'
