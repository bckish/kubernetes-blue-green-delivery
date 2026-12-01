# Kubernetes Blue-Green Delivery

An original Kubernetes delivery pattern that keeps a stable Service endpoint while switching traffic between blue and green application versions.

## How it works

- `blue.yaml` and `green.yaml` deploy two independently versioned workloads.
- `service.yaml` selects the active color with `release: blue` or `release: green`.
- Each version returns its own color, making the traffic switch observable.
- `scripts/promote.sh` validates target readiness, switches the stable Service, verifies ready EndpointSlices and reverts the selector if endpoint verification times out.

## Local test with kind

```bash
kind create cluster --name blue-green --image kindest/node:v1.34.3 --kubeconfig ./blue-green.kubeconfig
kubectl --kubeconfig ./blue-green.kubeconfig create namespace blue-green-lab
kubectl --kubeconfig ./blue-green.kubeconfig -n blue-green-lab apply -k k8s/
kubectl --kubeconfig ./blue-green.kubeconfig -n blue-green-lab rollout status deployment/demo-api-blue
kubectl --kubeconfig ./blue-green.kubeconfig -n blue-green-lab exec deployment/demo-api-blue -- wget -qO- http://demo-api
bash scripts/promote.sh ./blue-green.kubeconfig green
kubectl --kubeconfig ./blue-green.kubeconfig -n blue-green-lab exec deployment/demo-api-blue -- wget -qO- http://demo-api
bash scripts/promote.sh ./blue-green.kubeconfig blue
kind delete cluster --name blue-green --kubeconfig ./blue-green.kubeconfig
```

Requires Docker, Kind, kubectl and Python 3. The workloads use `nginx:1.27-alpine` and run locally. The script deliberately rejects remote contexts; it is not an Argo Rollouts controller or a production zero-downtime guarantee. For production, add traffic metrics, synthetic gates, approval controls and a validated rollout controller.

## Verified results — 26 November 2026

Kind Kubernetes v1.34.3: both deployments reached two Ready replicas; the stable Service returned `blue`, then `green` after promotion, and `blue` after rollback. Bash syntax and Kustomize rendering passed. The test did not measure continuous traffic loss or provision any cloud infrastructure.

A second safety test scaled the inactive green deployment to zero; promotion was refused, the Service selector remained blue, and live HTTP traffic still returned blue. The inactive deployment was then restored.

## Argo Rollouts progressive delivery

The separate controller-owned lab uses a Rollout, active and preview ClusterIP Services, readiness probes and manual promotion. Install the matching v1.8.5 `kubectl-argo-rollouts` plugin on PATH, then use an isolated Kind cluster:

```bash
kind create cluster --name rollout-controller --image kindest/node:v1.34.3 --kubeconfig ./rollout-controller.kubeconfig
kubectl --kubeconfig ./rollout-controller.kubeconfig create namespace argo-rollouts
kubectl --kubeconfig ./rollout-controller.kubeconfig apply -n argo-rollouts -f https://github.com/argoproj/argo-rollouts/releases/download/v1.8.5/install.yaml
kubectl --kubeconfig ./rollout-controller.kubeconfig -n argo-rollouts rollout status deployment/argo-rollouts
bash scripts/verify-rollouts.sh ./rollout-controller.kubeconfig
kind delete cluster --name rollout-controller --kubeconfig ./rollout-controller.kubeconfig
```

Verified 29 November 2026: the actual controller reached Healthy for blue, Paused with green preview while the active endpoint still returned blue, and Healthy with green after manual promotion. After the old ReplicaSet scaled down, the inverse transition also paused with blue preview while active stayed green, then returned blue after promotion. Initial tests revealed that traffic alone is insufficient to establish controller reconciliation and that plugin flags must follow the plugin name; the repeatable script explicitly waits for controller status and uses the corrected invocation. This is an observed local traffic switch, not a zero-loss or production SLA measurement. See the [Argo Rollouts blue-green documentation](https://argo-rollouts.readthedocs.io/en/stable/features/bluegreen/).

## Scoped pod-replacement resilience drill

```bash
bash scripts/verify-resilience.sh ./rollout-controller.kubeconfig
```

This separate lab uses the original two-replica blue deployment and stable Service in a newly created disposable Kind namespace. It sends 45 once-per-second HTTP samples from an internal probe and removes exactly one active pod after the first two successful samples. The script verifies that the old pod is gone, the deployment replaces it with two Ready replicas, and every sampled request returned blue. Verified 29 November 2026: 45/45 samples succeeded and the Deployment restored readiness. This limited controlled disturbance is not comprehensive chaos engineering, a zero-downtime guarantee or a production SLA measurement.

## Local immutable release promotion gate

```bash
python3 -W error promotion/verify.py
```

The exercise creates a temporary Git repository with candidate, dev, QA and prod refs. It requires the exact immutable candidate SHA and SHA-256 of the release artifact, test evidence matching both, and the prior environment at the same revision. Prod additionally requires synthetic QA and reviewer approval evidence. Promotion uses a fast-forward check and expected-old-value ref update in the temporary repository; no GitHub or deployment refs are changed.

Verified 30 November 2026: all three tests passed: ordered dev→QA→prod preserved the exact commit/artifact, skipped/missing approval was refused, and stale or failed evidence left the environment unchanged. The approval is intentionally fixture data, not a real identity/signature, GitHub protected environment or production release authorization mechanism.

## Multi-environment Argo CD and Flux reconciliation

Use a fresh local Kind cluster with Argo CD and Flux installed. The lab uses mutually exclusive controller namespaces and a synthetic internal Git source, not a remote writable repository.

```bash
kind create cluster --name promotion-lab --image kindest/node:v1.34.3 --kubeconfig ./promotion.kubeconfig
helm --kubeconfig ./promotion.kubeconfig upgrade --install argocd argo-cd --repo https://argoproj.github.io/argo-helm --version 10.20.0 --namespace argocd --create-namespace --wait
kubectl --kubeconfig ./promotion.kubeconfig apply -f https://github.com/fluxcd/flux2/releases/download/v2.10.1/install.yaml
kubectl --kubeconfig ./promotion.kubeconfig -n flux-system rollout status deployment/source-controller --timeout=180s
kubectl --kubeconfig ./promotion.kubeconfig -n flux-system rollout status deployment/kustomize-controller --timeout=180s
bash gitops-multi/verify.sh ./promotion.kubeconfig
kind delete cluster --name promotion-lab --kubeconfig ./promotion.kubeconfig
```

Verified 30 November 2026: both real controllers applied the initial v1 ConfigMap in their own dev, QA and prod namespaces, then sequentially applied the exact same candidate Git revision as v2. Later environments remained at v1 until promoted; both production fixtures repaired deliberate drift. The script checks the revision recorded by each controller. It demonstrates reconciliation and ordered Git refs, not protected environment approvals, signed artifacts, automated production authorization or workloads on paid infrastructure.

## Signed release approval gate

```bash
python3 -W error promotion/verify.py
python3 -W error promotion/signed.py
```

The second exercise uses two distinct ephemeral ECDSA P-256 signing keys to model independent test and reviewer trust anchors. The verifier checks the exact signed bytes, target environment, immutable Git SHA, artifact SHA-256 and bounded validity window before calling the existing fast-forward promotion gate. Production additionally requires signed QA evidence and a separate signed approval. Untrusted evidence cannot advance the temporary environment ref. No real GitHub branch, credentials or release environment is touched.

Verified 30 November 2026: the three original promotion tests and three signed-gate tests passed. Ordered promotion succeeded with independent signatures; modified evidence, unrelated key, wrong stage, expired approval, cross-revision and digest mismatches, denied or missing approval and the same signer used for both roles were refused. This is a local trust fixture, not actual GitHub protected environments, real organizational identity, durable key custody, revocation or production approval automation.

## Independent Node.js, Go and Spring Boot releases with Argo Rollouts

```bash
kind create cluster --name language-rollouts --image kindest/node:v1.34.3 --kubeconfig ./languages.kubeconfig
kubectl --kubeconfig ./languages.kubeconfig create namespace argo-rollouts
kubectl --kubeconfig ./languages.kubeconfig apply -n argo-rollouts -f https://github.com/argoproj/argo-rollouts/releases/download/v1.8.5/install.yaml
kubectl --kubeconfig ./languages.kubeconfig -n argo-rollouts rollout status deployment/argo-rollouts --timeout=180s
bash languages/verify.sh ./languages.kubeconfig
kind delete cluster --name language-rollouts --kubeconfig ./languages.kubeconfig
```

Install the matching v1.8.5 `kubectl-argo-rollouts` plugin, Docker and Kind first. The lab builds six independent non-root release images (v1/v2 for each language), imports them into local Kind, and creates three actual Rollout resources with separate active and preview Services. Version identity is baked into each image rather than injected through a live mutable ConfigMap. The script waits for each controller to report Paused, checks real version responses from both Services, manually promotes, waits for Healthy and scales down the old ReplicaSet before switching back. The workflow repeats the test in a runner-local Kind cluster.

Verified 30 November 2026: each of Node.js, Go and Spring Boot independently returned v1 active/v2 preview before first promotion, v2 after promotion, v2 active/v1 preview on reverse release, and v1 after rollback. These are minimal original HTTP release fixtures rather than production business services; no external traffic, registry push, zero-loss SLA or paid Kubernetes service is claimed.

## Application GitOps: candidate → QA → stage → production

```bash
kind create cluster --name application-gitops --image kindest/node:v1.34.3 --kubeconfig ./apps.kubeconfig
helm --kubeconfig ./apps.kubeconfig upgrade --install argocd argo-cd --repo https://argoproj.github.io/argo-helm --version 10.20.0 --namespace argocd --create-namespace --wait
bash gitops-apps/verify.sh ./apps.kubeconfig
kind delete cluster --name application-gitops --kubeconfig ./apps.kubeconfig
```

This lab builds the six language release images, creates a temporary Git source containing separate Kustomize paths for Node.js, Go and Spring Boot and a release manifest with local image IDs, and exposes only read-only Git HTTP inside Kind. Twelve independently reconciled Argo CD Applications target candidate, QA, stage and production namespaces under Restricted Pod Security. Workloads run non-root without service-account tokens, capabilities or mutable root filesystems. Images are local-only version tags, not remote signed image digests.

The candidate must serve the correct v2 responses before a new test statement is signed. The existing signed promotion gate then requires the exact revision, artifact digest, prior stage and bounded validity; production additionally requires an independent ephemeral reviewer signature. A successful gate updates the matching local fixture branch using an expected old revision. Argo CD reconciles only that stage; later environments stay at v1 until released. All signatures are synthetic local test evidence, not real GitHub approval or identity.

Verified 30 November 2026: all twelve actual Applications reached Synced/Healthy with the expected Git revision and HTTP response; skipped QA and missing production approval were refused; QA, stage and prod promoted the same candidate commit and the controller repaired a deliberately scaled-down production fixture. The six previous signed/unsigned gate tests also passed after adding configurable stage order. CI repeats the actual local Argo CD exercise. Real GitHub environment protection, signed registry artifacts, supply-chain scanning for each image, actual business endpoints and paid deployments are not established.
## Commit-to-registry-to-GitOps local platform

```bash
bash platform/verify.sh
```

The script creates a fresh disposable Kind cluster and a TLS-protected Distribution 3.0.0 registry on a dedicated internal Docker network, with a generated one-day trust anchor and bcrypt basic credentials. Skopeo publishes two actual Node.js images by exact source SHA only after their HTTP tests pass. A local Git post-commit hook records each source revision. The pipeline builds the exact archived commit, records the registry manifest digest, and emits a Git release manifest with Restricted workload settings, explicit resource requests/limits, quota and a namespace-local image pull secret reference. The secret itself is never committed.

Actual Argo CD (Helm chart 10.20.0) reconciles independent candidate and QA Applications. A pod without the registry secret must fail with an authorization-specific image pull error; authenticated digest-pinned deployments serve the expected HTTP versions. A deliberately broken synthetic source commit fails its build and never publishes its tag or changes release refs. The QA release advances only after actual candidate health and the existing signed QA gate; Argo CD repairs a replica-count drift.

Verified 30 November 2026: the full local end-to-end pipeline passed on rerun, including the denied no-secret pull, exact source and image manifest annotations, both versions, failed-build hold, quota and drift repair. This is a disposable local equivalent of ECR integration and zero-touch platform/CI/CD. The basic lab credential is shared for publication and pull; production needs scoped short-lived identity, protected branches, signed image provenance and a separately approved release policy. No real ECR authentication, AWS infrastructure, externally accessible registry or production release was used.

## Namespaced Litmus resilience rehearsal

```bash
kind create cluster --name litmus-lab --image kindest/node:v1.34.3 --kubeconfig ./litmus.kubeconfig
bash litmus/verify.sh ./litmus.kubeconfig
kind delete cluster --name litmus-lab --kubeconfig ./litmus.kubeconfig
```

The official Litmus core chart 3.31.1 (operator and runner 3.31.0) is installed in namespaced mode with usage monitoring disabled. The verifier creates two synthetic HTTP replicas and a namespace-only experiment identity, confirms that it cannot delete pods in the unrelated default namespace, then starts only the official pod-replacement experiment against its own fixture. A successful test requires the actual ChaosResult verdict to be Pass, a changed replica UID set, two Ready replicas and a successful HTTP response.

Verified 30 November 2026: the corrected experiment labels resolved the runner startup failure; an actual Litmus experiment completed with Pass, a synthetic pod was replaced, both replicas recovered and HTTP responded. This is a bounded local resilience test, not a production fault injection, zero-downtime guarantee or multi-node availability measurement. Do not use the test identity or fixture against existing workloads. See [Litmus execution plane](https://docs.litmuschaos.io/docs/user-guides/install-without-chaoscenter).
