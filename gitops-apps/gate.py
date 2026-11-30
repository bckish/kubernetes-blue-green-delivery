"""Issue disposable test/approval evidence after the caller has checked real local endpoints."""
import json
from pathlib import Path
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "promotion"))
from signed import promote_signed  # noqa: E402
from verify import artifact_digest  # noqa: E402

STAGES = {"qa":"candidate", "stage":"qa", "prod":"stage"}


def key(root, name):
    private, public = root / f"{name}.key", root / f"{name}.pub"
    if not private.exists():
        subprocess.run(["openssl","genpkey","-algorithm","EC","-pkeyopt","ec_paramgen_curve:P-256","-out",str(private)],check=True,capture_output=True)
        subprocess.run(["openssl","pkey","-in",str(private),"-pubout","-out",str(public)],check=True,capture_output=True)
    return private, public


def statement(root, name, key_path, values):
    path, signature = root / f"{name}.json", root / f"{name}.sig"
    path.write_text(json.dumps(values, sort_keys=True))
    subprocess.run(["openssl","dgst","-sha256","-sign",str(key_path),"-out",str(signature),str(path)],check=True,capture_output=True)
    return path, signature


root, repo, stage, candidate = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3], sys.argv[4]
now = int(time.time())
test_private, test_public = key(root, "test")
common = {"stage":stage,"revision":candidate,"digest":artifact_digest(repo,candidate),"issued_at":now,"expires_at":now+600}
test = statement(root,"test",test_private,{**common,"kind":"test","tests":"passed","qa_tests":"passed"})
approval = (None,None,None)
if stage == "prod" and len(sys.argv) == 6 and sys.argv[5] == "approve":
    reviewer_private, reviewer_public = key(root,"reviewer")
    approval = (*statement(root,"approval",reviewer_private,{**common,"kind":"approval","decision":"approved"}),reviewer_public)
promote_signed(repo,stage,candidate,*test,test_public,*approval,stages=STAGES)
print(f"PASS: signed local gate accepted {stage} at exact candidate revision")
