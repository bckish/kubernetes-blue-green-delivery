"""Create an original local Git release fixture from six built language images."""
import json
from pathlib import Path
import subprocess
import sys

SERVICES = ("node", "go", "spring")
STAGES = ("qa", "stage", "prod")


def git(repo, *args):
    return subprocess.check_output(["git", "-C", str(repo), *args], text=True).strip()


def write_release(repo, version):
    images = {}
    for service in SERVICES:
        image = f"portfolio/rollout-{service}:{version}"
        images[service] = {"tag": image, "localImageId": subprocess.check_output(["docker", "image", "inspect", image, "--format", "{{.Id}}"], text=True).strip()}
        directory = repo / "release" / service
        directory.mkdir(parents=True, exist_ok=True)
        deployment = {"apiVersion":"apps/v1", "kind":"Deployment", "metadata":{"name":service}, "spec":{"replicas":1, "selector":{"matchLabels":{"app":service}}, "template":{"metadata":{"labels":{"app":service}}, "spec":{"automountServiceAccountToken":False, "securityContext":{"runAsNonRoot":True,"seccompProfile":{"type":"RuntimeDefault"}}, "containers":[{"name":"api","image":image,"imagePullPolicy":"Never","ports":[{"containerPort":8080}],"readinessProbe":{"httpGet":{"path":"/healthz","port":8080},"periodSeconds":2},"startupProbe":{"httpGet":{"path":"/healthz","port":8080},"periodSeconds":2,"failureThreshold":60},"securityContext":{"allowPrivilegeEscalation":False,"readOnlyRootFilesystem":True,"capabilities":{"drop":["ALL"]}},"volumeMounts":[{"name":"tmp","mountPath":"/tmp"}],"resources":{"requests":{"cpu":"25m","memory":"32Mi"},"limits":{"cpu":"1","memory":"512Mi"}}}],"volumes":[{"name":"tmp","emptyDir":{"sizeLimit":"64Mi"}}]}}}}
        svc = {"apiVersion":"v1","kind":"Service","metadata":{"name":service},"spec":{"selector":{"app":service},"ports":[{"port":8080,"targetPort":8080}]}}
        (directory / "deployment.json").write_text(json.dumps(deployment, indent=2) + "\n")
        (directory / "service.json").write_text(json.dumps(svc, indent=2) + "\n")
        (directory / "kustomization.yaml").write_text("apiVersion: kustomize.config.k8s.io/v1beta1\nkind: Kustomization\nresources: [deployment.json, service.json]\n")
    (repo / "release.json").write_text(json.dumps({"version":version,"images":images},sort_keys=True,indent=2)+"\n")
    git(repo,"add","release","release.json")
    git(repo,"-c","user.name=Local Lab","-c","user.email=local@example.invalid","commit","-qm",f"Release {version}")


repo = Path(sys.argv[1]); repo.mkdir()
git(repo,"init","-q","-b","candidate")
write_release(repo,"v1")
for stage in STAGES:
    git(repo,"branch",stage)
write_release(repo,"v2")
