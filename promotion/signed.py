"""Independent trust-anchor and revision-bound approval exercise for temporary Git repos."""
import json
import re
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

from verify import STAGES, artifact_digest, git, promote, revision


def openssl(*args):
    return subprocess.run(["openssl", *map(str, args)], capture_output=True)


def verify_statement(path, signature, key):
    # Verify an immutable in-memory snapshot, not a second read of a mutable evidence path.
    data = Path(path).read_bytes()
    if len(data) > 16384:
        raise ValueError("evidence exceeds lab size bound")
    result = subprocess.run(["openssl", "dgst", "-sha256", "-verify", str(key), "-signature", str(signature)], input=data, capture_output=True)
    if result.returncode:
        raise ValueError("untrusted or modified statement")
    value = json.loads(data)
    if not isinstance(value, dict):
        raise ValueError("evidence must be an object")
    return value


def fingerprint(key):
    result = openssl("pkey", "-pubin", "-in", key, "-outform", "DER")
    if result.returncode:
        raise ValueError("invalid trust anchor")
    return result.stdout


def valid_window(value, now):
    issued, expiry = value.get("issued_at"), value.get("expires_at")
    return type(issued) is int and type(expiry) is int and issued <= now < expiry and 0 < expiry - issued <= 3600


def promote_signed(repo, target, candidate, test, test_signature, test_key,
                   approval=None, approval_signature=None, reviewer_key=None, now=None, stages=STAGES):
    if target not in stages or not re.fullmatch(r"[a-f0-9]{40}", candidate):
        raise ValueError("invalid stage or immutable commit")
    now = int(time.time()) if now is None else now
    value = verify_statement(test, test_signature, test_key)
    if (value.get("kind") != "test" or value.get("stage") != target or not valid_window(value, now)
            or value.get("revision") != candidate or value.get("digest") != artifact_digest(repo, candidate)
            or value.get("tests") != "passed"):
        raise ValueError("signed tests must match the target, revision, digest and time window")
    evidence = {"revision": candidate, "digest": value["digest"], "tests": "passed"}
    if target == "prod":
        if not all((approval, approval_signature, reviewer_key)) or fingerprint(test_key) == fingerprint(reviewer_key):
            raise ValueError("independent reviewer trust anchor required")
        decision = verify_statement(approval, approval_signature, reviewer_key)
        if (decision.get("kind") != "approval" or decision.get("stage") != "prod" or not valid_window(decision, now)
                or decision.get("revision") != candidate or decision.get("digest") != value["digest"]
                or decision.get("decision") != "approved" or value.get("qa_tests") != "passed"):
            raise ValueError("signed QA evidence and independent approval required")
        evidence.update(qa_tests="passed", approved=True, reviewer="synthetic-reviewer")
    promote(repo, target, candidate, evidence, stages=stages)


class SignedPromotionTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="signed-promotion-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.repo = self.root / "repo"
        self.repo.mkdir()
        git(self.repo, "init", "-q", "-b", "candidate")
        git(self.repo, "config", "user.name", "Local Lab")
        git(self.repo, "config", "user.email", "local@example.invalid")
        self.commit('v1')
        self.base = revision(self.repo, "candidate")
        for stage in STAGES:
            git(self.repo, "branch", stage, self.base)
        self.commit('v2')
        self.candidate = revision(self.repo, "candidate")
        self.digest = artifact_digest(self.repo, self.candidate)
        for name in ("test", "reviewer", "unrelated"):
            self.assertEqual(openssl("genpkey", "-algorithm", "EC", "-pkeyopt", "ec_paramgen_curve:P-256", "-out", self.root / f"{name}.key").returncode, 0)
            self.assertEqual(openssl("pkey", "-in", self.root / f"{name}.key", "-pubout", "-out", self.root / f"{name}.pub").returncode, 0)

    def commit(self, version):
        (self.repo / "release.json").write_text(json.dumps({"version": version}))
        git(self.repo, "add", "release.json")
        git(self.repo, "commit", "-q", "-m", version)

    def statement(self, kind, stage, signer, **changes):
        value = {"kind": kind, "stage": stage, "revision": self.candidate, "digest": self.digest,
                 "issued_at": 100, "expires_at": 200}
        value.update({"tests": "passed", "qa_tests": "passed"} if kind == "test" else {"decision": "approved"})
        value.update(changes)
        path = self.root / f"{kind}.json"
        signature = self.root / f"{kind}.sig"
        path.write_text(json.dumps(value))
        self.assertEqual(openssl("dgst", "-sha256", "-sign", self.root / f"{signer}.key", "-out", signature, path).returncode, 0)
        return path, signature

    def promote(self, stage, tests, approval=None, reviewer="reviewer"):
        args = (*approval, self.root / f"{reviewer}.pub") if approval else (None, None, None)
        promote_signed(self.repo, stage, self.candidate, *tests, self.root / "test.pub", *args, now=150)

    def prepare(self):
        for stage in ("dev", "qa"):
            self.promote(stage, self.statement("test", stage, "test"))

    def test_order_and_independent_approval(self):
        self.prepare()
        self.promote("prod", self.statement("test", "prod", "test"), self.statement("approval", "prod", "reviewer"))
        self.assertEqual({revision(self.repo, stage) for stage in STAGES}, {self.candidate})

    def test_tampered_wrong_key_and_wrong_stage(self):
        tests = self.statement("test", "dev", "test")
        tests[0].write_text(tests[0].read_text() + " ")
        with self.assertRaises(ValueError): self.promote("dev", tests)
        with self.assertRaises(ValueError): self.promote("dev", self.statement("test", "dev", "unrelated"))
        with self.assertRaises(ValueError): self.promote("dev", self.statement("test", "qa", "test"))
        self.assertEqual(revision(self.repo, "dev"), self.base)

    def test_stale_cross_revision_and_same_key(self):
        self.prepare()
        tests = self.statement("test", "prod", "test")
        for overrides in ({"expires_at": 149}, {"revision": self.base}, {"digest": "0" * 64}, {"decision": "denied"}):
            with self.assertRaises(ValueError): self.promote("prod", tests, self.statement("approval", "prod", "reviewer", **overrides))
        with self.assertRaises(ValueError): self.promote("prod", tests, self.statement("approval", "prod", "test"), reviewer="test")
        with self.assertRaises(ValueError): self.promote("prod", tests)
        self.assertEqual(revision(self.repo, "prod"), self.base)


if __name__ == "__main__":
    unittest.main(verbosity=2)
