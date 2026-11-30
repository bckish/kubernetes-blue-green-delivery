"""Local Git-only release promotion and synthetic approval gate exercise."""
import hashlib
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

STAGES = {"dev": "candidate", "qa": "dev", "prod": "qa"}


def git(repo, *args, check=True):
    return subprocess.run(["git", "-C", str(repo), *args], check=check, text=True, capture_output=True)


def revision(repo, branch):
    return git(repo, "rev-parse", f"refs/heads/{branch}").stdout.strip()


def artifact_digest(repo, commit):
    payload = subprocess.run(["git", "-C", str(repo), "show", f"{commit}:release.json"], check=True, capture_output=True).stdout
    return hashlib.sha256(payload).hexdigest()


def promote(repo, target, candidate, evidence, stages=STAGES):
    if target not in stages or not re.fullmatch(r"[a-f0-9]{40}", candidate):
        raise ValueError("invalid stage or immutable commit")
    if revision(repo, stages[target]) != candidate:
        raise ValueError("candidate has not reached the prerequisite stage")
    if evidence.get("revision") != candidate or evidence.get("digest") != artifact_digest(repo, candidate) or evidence.get("tests") != "passed":
        raise ValueError("revision-aligned test evidence is required")
    if target == "prod" and (evidence.get("qa_tests") != "passed" or evidence.get("approved") is not True or evidence.get("reviewer") != "synthetic-reviewer"):
        raise ValueError("synthetic QA and approval gates are required")
    previous = revision(repo, target)
    if git(repo, "merge-base", "--is-ancestor", previous, candidate, check=False).returncode != 0:
        raise ValueError("non-fast-forward release refused")
    git(repo, "update-ref", f"refs/heads/{target}", candidate, previous)


class PromotionTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="local-promotion-")
        self.addCleanup(self.temp.cleanup)
        self.repo = Path(self.temp.name)
        git(self.repo, "init", "-q", "-b", "candidate")
        git(self.repo, "config", "user.name", "Synthetic Lab")
        git(self.repo, "config", "user.email", "local@example.invalid")
        self.commit('{"version":"v1"}')
        self.base = revision(self.repo, "candidate")
        for stage in STAGES:
            git(self.repo, "branch", stage, self.base)
        self.commit('{"version":"v2"}')
        self.candidate = revision(self.repo, "candidate")
        self.evidence = {"revision": self.candidate, "digest": artifact_digest(self.repo, self.candidate), "tests": "passed"}

    def commit(self, contents):
        (self.repo / "release.json").write_text(contents)
        git(self.repo, "add", "release.json")
        git(self.repo, "commit", "-q", "-m", "synthetic release")

    def test_ordered_promotion_with_approval(self):
        promote(self.repo, "dev", self.candidate, self.evidence)
        promote(self.repo, "qa", self.candidate, self.evidence)
        promote(self.repo, "prod", self.candidate, dict(self.evidence, qa_tests="passed", approved=True, reviewer="synthetic-reviewer"))
        self.assertEqual({revision(self.repo, stage) for stage in STAGES}, {self.candidate})
        self.assertEqual(artifact_digest(self.repo, revision(self.repo, "prod")), self.evidence["digest"])

    def test_skip_and_missing_approval_refused(self):
        self.assertRaises(ValueError, promote, self.repo, "qa", self.candidate, self.evidence)
        promote(self.repo, "dev", self.candidate, self.evidence)
        promote(self.repo, "qa", self.candidate, self.evidence)
        self.assertRaises(ValueError, promote, self.repo, "prod", self.candidate, self.evidence)
        self.assertEqual(revision(self.repo, "prod"), self.base)

    def test_stale_or_failed_evidence_refused(self):
        for evidence in (dict(self.evidence, tests="failed"), dict(self.evidence, digest="0" * 64), dict(self.evidence, revision=self.base)):
            self.assertRaises(ValueError, promote, self.repo, "dev", self.candidate, evidence)
        self.assertEqual(revision(self.repo, "dev"), self.base)


if __name__ == "__main__":
    unittest.main(verbosity=2)
