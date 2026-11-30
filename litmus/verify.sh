#!/usr/bin/env bash
# Only a newly created synthetic namespace in a disposable local cluster is eligible.
set -euo pipefail
[[ $# == 1 ]] || { echo 'Usage: verify.sh LOCAL_KIND_KUBECONFIG' >&2; exit 2; }
cfg=$1
cd "$(dirname "$0")"
k(){ kubectl --kubeconfig "$cfg" "$@"; }
[[ $(k config current-context) == kind-* ]]
[[ $(k config view --minify -o jsonpath='{.clusters[0].cluster.server}') == https://127.0.0.1:* ]]
ns="chaos-lab-$(date +%s)-$$"
cleanup(){ local result=$?; if [[ $result != 0 ]]; then k -n "$ns" get chaosengine,chaosresult,pods >&2 || true; fi; k delete namespace "$ns" --ignore-not-found --wait=false >/dev/null 2>&1 || true; }
trap cleanup EXIT
k create namespace "$ns"
helm --kubeconfig "$cfg" upgrade --install chaos-core litmus-core --repo https://litmuschaos.github.io/litmus-helm/ --version 3.31.1 --namespace "$ns" --set operatorMode=namespaced --set policies.monitoring.disabled=true --set operator.image.repository=litmuschaos/chaos-operator --set runner.image.repository=litmuschaos/chaos-runner --wait --timeout 5m
k -n "$ns" apply -f fixture.yaml
k -n "$ns" rollout status deployment/synthetic-web --timeout=180s
identity="system:serviceaccount:$ns:chaos-test"
[[ $(k auth can-i delete pods --as="$identity" -n "$ns") == yes ]]
[[ $(k auth can-i delete pods --as="$identity" -n default) == no ]]
before=$(k -n "$ns" get pods -l app=synthetic-web -o jsonpath='{range .items[*]}{.metadata.uid}{"\n"}{end}' | sort)
test "$(printf '%s\n' "$before" | wc -l | tr -d ' ')" = 2
k -n "$ns" apply -f experiment.yaml
k -n "$ns" apply -f - <<YAML
apiVersion: litmuschaos.io/v1alpha1
kind: ChaosEngine
metadata: {name: local-recovery}
spec:
  appinfo: {appns: $ns, applabel: 'app=synthetic-web', appkind: deployment}
  annotationCheck: "false"
  engineState: active
  chaosServiceAccount: chaos-test
  jobCleanUpPolicy: retain
  experiments:
    - name: pod-delete
      spec:
        components:
          env:
            - {name: TOTAL_CHAOS_DURATION, value: "10"}
            - {name: CHAOS_INTERVAL, value: "5"}
            - {name: FORCE, value: "false"}
            - {name: PODS_AFFECTED_PERC, value: "50"}
YAML
for _ in $(seq 1 150); do
  verdict=$(k -n "$ns" get chaosresult local-recovery-pod-delete -o jsonpath='{.status.experimentStatus.verdict}' 2>/dev/null || true)
  [[ $verdict == Pass || $verdict == Fail || $verdict == Error ]] && break
  sleep 2
done
[[ $verdict == Pass ]]
k -n "$ns" rollout status deployment/synthetic-web --timeout=120s
after=$(k -n "$ns" get pods -l app=synthetic-web -o jsonpath='{range .items[*]}{.metadata.uid}{"\n"}{end}' | sort)
test "$before" != "$after"
test "$(k -n "$ns" get deployment synthetic-web -o jsonpath='{.status.readyReplicas}')" = 2
k -n "$ns" exec deployment/synthetic-web -- wget -qO- -T 5 http://synthetic-web:8080/ | grep -qx synthetic-ready
echo 'PASS: actual namespaced Litmus controller reported Pass; synthetic pod replacement observed, both replicas Ready and HTTP recovered; no cross-namespace permission'
