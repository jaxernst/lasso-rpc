"""Publication guards for immutable versions and verified platform identities."""
import base64
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import release


class PromotionTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.directory = Path(self.temp.name)
        self.digest = "sha256:" + "a" * 64
        self.meta = {"tag": "v0.3.4", "version": "0.3.4", "revision": "b" * 40, "image": "ghcr.io/jaxernst/lasso-rpc", "source": "https://github.com/jaxernst/lasso-rpc"}
        self.saved = dict(self.meta, digest=self.digest, workflow_revision="c" * 40, workflow_run="https://github.com/jaxernst/lasso-rpc/actions/runs/1")
        (self.directory / "container-release.json").write_text(json.dumps(self.saved))
        for arch in ["amd64", "arm64"]:
            result = {"result": "pass", "image": self.meta["image"] + "@" + self.digest, "revision": self.meta["revision"], "architecture": arch}
            (self.directory / f"verification-{arch}.json").write_text(json.dumps(result))
        self.addCleanup(patch.stopall)
        patch.dict(os.environ, {"GITHUB_REPOSITORY": "jaxernst/lasso-rpc"}).start()
        patch("sys.argv", ["release.py", "promote", "--tag", "v0.3.4", "--directory", str(self.directory)]).start()
        patch.object(release, "identity", return_value=self.meta).start()
        patch.object(release, "descriptor", return_value={"digest": self.digest}).start()
        self.kept_digest = self.digest
        self.commands = patch.object(release, "command", side_effect=self.fake_command).start()
        self.latest = "v0.3.4"
        self.attached = []
        self.broken = []
        self.api = patch.object(release, "api", side_effect=self.fake_api).start()
        self.probe = patch.object(release.subprocess, "run", return_value=subprocess.CompletedProcess([], 1, "", "manifest unknown")).start()

    def fake_api(self, path):
        if path.endswith("/releases/latest"):
            return {"tag_name": self.latest}
        return {"assets": [{"name": name, "state": "uploaded"} for name in self.attached] + [{"name": name, "state": "open"} for name in self.broken]}

    def fake_command(self, *args):
        if args[:3] == ("gh", "release", "download"):
            return json.dumps(dict(self.saved, digest=self.kept_digest))
        return ""

    def uploads(self):
        return [call.args for call in self.commands.call_args_list if call.args[:3] == ("gh", "release", "upload")]

    def test_refuses_replacing_an_existing_version_with_different_content(self):
        self.probe.return_value = subprocess.CompletedProcess([], 0, json.dumps({"digest": "sha256:" + "d" * 64}), "")
        with self.assertRaisesRegex(ValueError, "already exists"):
            release.main()
        self.commands.assert_not_called()

    def test_registry_permission_failure_is_not_treated_as_an_absent_version(self):
        self.probe.return_value = subprocess.CompletedProcess([], 1, "", "403 Forbidden")
        with self.assertRaisesRegex(RuntimeError, "Cannot establish"):
            release.main()
        self.commands.assert_not_called()

    def test_failed_platform_cannot_be_promoted(self):
        file = self.directory / "verification-arm64.json"
        data = json.loads(file.read_text())
        data["result"] = "fail"
        file.write_text(json.dumps(data))
        with self.assertRaisesRegex(ValueError, "Both native"):
            release.main()
        self.commands.assert_not_called()

    def test_verification_of_another_digest_does_not_authorize_publication(self):
        file = self.directory / "verification-amd64.json"
        data = json.loads(file.read_text())
        data["image"] = self.meta["image"] + "@sha256:" + "d" * 64
        file.write_text(json.dumps(data))
        with self.assertRaisesRegex(ValueError, "Both native"):
            release.main()
        self.commands.assert_not_called()

    def test_older_release_rerun_does_not_move_latest_backwards(self):
        self.latest = "v0.3.5"
        release.main()
        self.assertFalse(any(self.meta["image"] + ":latest" in call.args for call in self.commands.call_args_list))
        self.assertTrue(any(self.meta["image"] + ":v0.3.4" in call.args for call in self.commands.call_args_list))

    def test_same_digest_retry_preserves_the_version_tag(self):
        self.probe.return_value = subprocess.CompletedProcess([], 0, json.dumps({"digest": self.digest}), "")
        release.main()
        self.assertFalse(any(self.meta["image"] + ":v0.3.4" in call.args for call in self.commands.call_args_list))
        self.assertTrue(self.uploads())

    def test_first_publication_attaches_every_file_without_replacing(self):
        release.main()
        [upload] = self.uploads()
        self.assertNotIn("--clobber", upload)
        self.assertEqual(
            sorted(Path(arg).name for arg in upload[6:]),
            ["compose.yml", "container-release.json", "container-verification.md", "verification-amd64.json", "verification-arm64.json"],
        )

    def test_retry_keeps_files_already_attached(self):
        self.attached = ["compose.yml", "container-verification.md", "verification-amd64.json"]
        release.main()
        [upload] = self.uploads()
        self.assertNotIn("--clobber", upload)
        self.assertEqual(sorted(Path(arg).name for arg in upload[6:]), ["container-release.json", "verification-arm64.json"])

    def test_an_unfinished_upload_is_not_kept(self):
        self.attached = ["container-verification.md"]
        self.broken = ["compose.yml"]
        with self.assertRaisesRegex(ValueError, "compose.yml .* did not finish"):
            release.main()
        self.assertEqual(self.uploads(), [])

    def test_kept_files_naming_another_digest_stop_the_retry(self):
        self.attached = ["container-release.json", "container-verification.md"]
        self.kept_digest = "sha256:" + "d" * 64
        with self.assertRaisesRegex(ValueError, "names sha256:d+, not the published"):
            release.main()
        self.assertEqual(self.uploads(), [])

    def test_retry_with_every_file_attached_uploads_nothing(self):
        self.attached = ["compose.yml", "container-release.json", "container-verification.md", "verification-amd64.json", "verification-arm64.json"]
        release.main()
        self.assertEqual(self.uploads(), [])


class SourceCiTest(unittest.TestCase):
    def setUp(self):
        self.sha = "b" * 40
        self.addCleanup(patch.stopall)
        patch.dict(os.environ, {"GITHUB_REPOSITORY": "jaxernst/lasso-rpc"}).start()
        self.branch = "main"
        self.event = "push"
        patch.object(release, "api", side_effect=self.answer).start()

    def answer(self, path):
        if "/releases/tags/" in path:
            return {"draft": False, "prerelease": False}
        if "/commits/" in path:
            return {"sha": self.sha}
        if "/contents/mix.exs" in path:
            return {"content": base64.b64encode(b'version: "0.15.1",').decode()}
        run = {"head_sha": self.sha, "event": self.event, "head_branch": self.branch, "conclusion": "success"}
        return {"workflow_runs": [run]}

    def test_main_and_the_matching_release_branch_are_accepted(self):
        for branch in ["main", "release/v0.15.x"]:
            self.branch = branch
            self.assertEqual(release.identity("v0.15.1")["revision"], self.sha)

    def test_another_release_branch_or_a_feature_branch_is_refused(self):
        for branch in ["release/v0.14.x", "release/anything", "feature/wide-logs", "v0.15.1"]:
            self.branch = branch
            with self.assertRaisesRegex(ValueError, "push to main or release/v0.15.x"):
                release.identity("v0.15.1")

    def test_a_pull_request_run_on_the_release_branch_is_refused(self):
        self.branch, self.event = "release/v0.15.x", "pull_request"
        with self.assertRaisesRegex(ValueError, "push to main or release/v0.15.x"):
            release.identity("v0.15.1")


if __name__ == "__main__":
    unittest.main()
