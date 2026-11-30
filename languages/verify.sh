#!/usr/bin/env bash
set -euo pipefail
[[ $# == 1 ]] || { echo 'Usage: verify.sh LOCAL_KIND_KUBECONFIG' >&2; exit 2; }
cfg=$1
root=$(cd "$(dirname "$0")" && pwd)
context=$(kubectl --kubeconfig "$cfg" config current-context)
server=$(kubectl --kubeconfig "$cfg" config view --minify -o jsonpath='{.clusters[0].cluster.server}')
[[ $context == kind-* && $server == https://127.0.0.1:* ]] || { echo 'Use disposable local Kind only' >&2; exit 2; }
[[ -z ${DOCKER_HOST:-} || $DOCKER_HOST == unix://* ]]
[[ $(docker context inspect --format '{{.Endpoints.docker.Host}}') == unix://* ]]
ns="language-rollouts-$(date +%s)-$$"
k(){ kubectl --kubeconfig "$cfg" -n "$ns" "$@"; }
archive=$(mktemp)
created=false
trap 'rm -f "$archive"; if $created; then kubectl --kubeconfig "$cfg" delete namespace "$ns" --wait=false >/dev/null 2>&1 || true; fi' EXIT
images=()
for service in node go spring; do
  for version in v1 v2; do
    image="portfolio/rollout-$service:$version"
    docker build --build-arg VERSION="$version" -t "$image" "$root/$service"
    images+=("$image")
  done
done
arch=$(docker image inspect "${images[0]}" --format '{{.Architecture}}')
docker image save --platform "linux/$arch" -o "$archive" "${images[@]}"
kind load image-archive --name "${context#kind-}" "$archive"
kubectl --kubeconfig "$cfg" create namespace "$ns"
created=true
for service in node go spring; do
  k apply -f - <<YAML
apiVersion: v1
kind: Service
metadata: {name: $service-active}
spec:
  selector: {app: $service}
  ports: [{port: 8080, targetPort: 8080}]
---
apiVersion: v1
kind: Service
metadata: {name: $service-preview}
spec:
  selector: {app: $service}
  ports: [{port: 8080, targetPort: 8080}]
---
apiVersion: argoproj.io/v1alpha1
kind: Rollout
metadata: {name: $service}
spec:
  replicas: 1
  selector: {matchLabels: {app: $service}}
  strategy:
    blueGreen: {activeService: $service-active, previewService: $service-preview, autoPromotionEnabled: false, scaleDownDelaySeconds: 5}
  template:
    metadata: {labels: {app: $service}}
    spec:
      automountServiceAccountToken: false
      securityContext: {runAsNonRoot: true, seccompProfile: {type: RuntimeDefault}}
      containers:
        - name: api
          image: portfolio/rollout-$service:v1
          imagePullPolicy: Never
          ports: [{containerPort: 8080}]
          readinessProbe: {httpGet: {path: /healthz, port: 8080}, periodSeconds: 2}
          startupProbe: {httpGet: {path: /healthz, port: 8080}, periodSeconds: 2, failureThreshold: 60}
          securityContext: {allowPrivilegeEscalation: false, readOnlyRootFilesystem: true, capabilities: {drop: [ALL]}}
          volumeMounts: [{name: tmp, mountPath: /tmp}]
          resources:
            requests: {cpu: 25m, memory: 32Mi}
            limits: {cpu: '1', memory: 512Mi}
      volumes: [{name: tmp, emptyDir: {sizeLimit: 64Mi}}]
YAML
done
k run probe --image=busybox:1.37 --restart=Never --command -- sleep 900
k wait --for=condition=Ready pod/probe --timeout=120s
fetch(){ k exec probe -- wget -qO- -T 3 "http://$1:8080/version"; }
expect(){ for _ in $(seq 1 90); do if [[ $(fetch "$1" 2>/dev/null || true) == "$2" ]]; then return; fi; sleep 2; done; echo "Expected $1 to return $2" >&2; return 1; }
phase(){ k wait --for=jsonpath='{.status.phase}'="$2" "rollout/$1" --timeout=180s; }
change(){ k patch rollout "$1" --type=json -p="[{\"op\":\"replace\",\"path\":\"/spec/template/spec/containers/0/image\",\"value\":\"portfolio/rollout-$1:$2\"}]"; }
for service in node go spring; do phase "$service" Healthy; expect "$service-active" "$service:v1"; expect "$service-preview" "$service:v1"; done
for service in node go spring; do change "$service" v2; done
for service in node go spring; do
  phase "$service" Paused; expect "$service-active" "$service:v1"; expect "$service-preview" "$service:v2"
  old_hash=$(k get service "$service-active" -o jsonpath='{.spec.selector.rollouts-pod-template-hash}')
  kubectl argo rollouts promote "$service" --kubeconfig "$cfg" -n "$ns"
  phase "$service" Healthy; expect "$service-active" "$service:v2"
  k wait --for=jsonpath='{.spec.replicas}'=0 "rs/$service-$old_hash" --timeout=90s
done
for service in node go spring; do change "$service" v1; done
for service in node go spring; do
  phase "$service" Paused; expect "$service-active" "$service:v2"; expect "$service-preview" "$service:v1"
  kubectl argo rollouts promote "$service" --kubeconfig "$cfg" -n "$ns"
  phase "$service" Healthy; expect "$service-active" "$service:v1"
  echo "PASS: $service v1 → v2 → v1; active and preview verified at each pause"
done
