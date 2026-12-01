"""Generate a small, restricted local release manifest from tested source and image digests."""
import json
import re
import sys
from pathlib import Path

root, source, image, version = Path(sys.argv[1]), *sys.argv[2:]
if not re.fullmatch(r"[a-f0-9]{40}", source) or not re.fullmatch(r"registry-[a-z0-9-]+:5000/lab/node@sha256:[a-f0-9]{64}", image):
    raise SystemExit("immutable source and local registry digest required")
if version not in ("v1", "v2"):
    raise SystemExit("unexpected synthetic release")
release = root / "release"
release.mkdir(parents=True, exist_ok=True)
items = {
    "quota": {"apiVersion": "v1", "kind": "ResourceQuota", "metadata": {"name": "application-budget"},
              "spec": {"hard": {"pods": "4", "requests.cpu": "400m", "requests.memory": "512Mi",
                                "limits.cpu": "1", "limits.memory": "1Gi"}}},
    "deployment": {"apiVersion": "apps/v1", "kind": "Deployment", "metadata": {"name": "node"},
                   "spec": {"replicas": 1, "selector": {"matchLabels": {"app": "node"}},
                            "template": {"metadata": {"labels": {"app": "node"}, "annotations": {"lab.source-revision": source}},
                                         "spec": {"automountServiceAccountToken": False,
                                                  "imagePullSecrets": [{"name": "registry-read"}],
                                                  "securityContext": {"runAsNonRoot": True, "runAsUser": 1000,
                                                                      "seccompProfile": {"type": "RuntimeDefault"}},
                                                  "containers": [{"name": "api", "image": image, "imagePullPolicy": "Always",
                                                                  "ports": [{"containerPort": 8080}],
                                                                  "readinessProbe": {"httpGet": {"path": "/healthz", "port": 8080}},
                                                                  "resources": {"requests": {"cpu": "50m", "memory": "32Mi"},
                                                                                "limits": {"cpu": "250m", "memory": "128Mi"}},
                                                                  "securityContext": {"allowPrivilegeEscalation": False,
                                                                                      "readOnlyRootFilesystem": True, "capabilities": {"drop": ["ALL"]}}}]}}}},
    "service": {"apiVersion": "v1", "kind": "Service", "metadata": {"name": "node"},
                "spec": {"selector": {"app": "node"}, "ports": [{"port": 8080, "targetPort": 8080}]}}
}
for name, value in items.items():
    (release / f"{name}.json").write_text(json.dumps(value, indent=2) + "\n")
(root / "release.json").write_text(json.dumps({"source": source, "image": image, "version": version}, sort_keys=True) + "\n")
