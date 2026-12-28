"""Exercise real git diff classification and every required-gate result."""
import contextlib
import io
import itertools
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

from ci_gate import app_changed, docs_only, gate_passes, main, trusted_marker

WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/ci.yml"


class GateTests(unittest.TestCase):
    def test_gate_fails_closed_for_failed_skipped_cancelled_or_missing_results(self):
        for preflight, required, native in itertools.product(
            ("success", "failure", "skipped", "cancelled", ""),
            ("true", "false", ""),
            ("success", "failure", "skipped", "cancelled", ""),
        ):
            expected = preflight == "success" and (
                (required == "true" and native == "success")
                or (required == "false" and native == "skipped")
            )
            self.assertEqual(gate_passes(preflight, required, native), expected,
                             (preflight, required, native))

    def test_malformed_or_unknown_diff_is_not_docs_only(self):
        for raw in (b"", b"bad\0README.md\0", b":100644 100644 f g M\0README.md",
                    b":100644 100644 f g R100\0README.md\0docs/new.md\0"):
            self.assertFalse(docs_only(raw))

    def test_manual_and_unknown_events_are_app_changes(self):
        for event in ("workflow_dispatch", "unknown"):
            self.assertTrue(app_changed(event, "", ""))

    def test_deploy_job_requires_a_passing_gate_and_app_changes_on_push(self):
        deploy = WORKFLOW.read_text().split("\n  cd:\n")[1].split("\n    steps:")[0]
        deploy = " ".join(deploy.split())
        self.assertIn("needs: [preflight, native, ci]", deploy)
        self.assertIn("!cancelled() && needs.ci.result == 'success' && "
                      "((github.event_name == 'push' && "
                      "needs.preflight.outputs.app_changed == 'true' &&", deploy)

    def test_deploy_saves_the_framework_only_when_native_was_skipped(self):
        deploy = WORKFLOW.read_text().split("\n  cd:\n")[1]
        save = [step for step in deploy.split("\n      - ") if "actions/cache/save@" in step]
        self.assertEqual(len(save), 1)
        self.assertIn("if: needs.native.result == 'skipped' && "
                      "steps.tailcat-framework.outputs.cache-hit != 'true'", save[0])

    def test_marker_is_uploaded_last_and_only_after_success(self):
        native = WORKFLOW.read_text().split("\n  native:\n")[1].split("\n  ci:\n")[0]
        steps = native.split("\n      - ")[1:]
        record, upload = steps[-2], steps[-1]
        self.assertIn("git rev-parse 'HEAD^{tree}'", record)
        self.assertIn("name: native-ok-${{ steps.tested.outputs.tree }}", upload)
        for step in (record, upload):
            # An `if` without a status function keeps the implicit success().
            self.assertIn("\n        if: github.event_name == 'pull_request'\n", step)
        # A tolerated earlier failure would still count as success().
        self.assertEqual(native.count("continue-on-error:"), 1)

    def test_preflight_can_read_artifacts(self):
        preflight = WORKFLOW.read_text().split("\n  preflight:\n")[1].split("\n  native:\n")[0]
        for line in ("      actions: read", "      contents: read",
                     "GH_TOKEN: ${{ github.token }}"):
            self.assertIn(line, preflight)

    def test_invalid_pr_event_commit_ids_fail(self):
        with self.assertRaises(ValueError):
            app_changed("pull_request", "bad", "bad")


class DiffFixture(unittest.TestCase):
    """A throwaway repository on a `change` branch; defines no tests itself."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        original = Path.cwd()
        self.addCleanup(os.chdir, original)
        os.chdir(self.root)
        # No marker unless a test provides one; never call the real API.
        patcher = mock.patch("ci_gate.gh_api", return_value=b'{"artifacts": []}')
        self.gh_api = patcher.start()
        self.addCleanup(patcher.stop)
        environment = mock.patch.dict(os.environ, {"GITHUB_REPOSITORY": "owner/repo"})
        environment.start()
        self.addCleanup(environment.stop)
        self.git("init", "-b", "main")
        self.git("config", "user.name", "Fixture")
        self.git("config", "user.email", "fixture@example.invalid")
        self.git("config", "commit.gpgsign", "false")
        for name in ("README.md", "docs/guide.md", "PortDeck/View.swift", ".quality.json"):
            p = Path(name)
            p.parent.mkdir(exist_ok=True)
            p.write_text(name)
        self.git("add", ".")
        self.git("commit", "-m", "base")
        self.base = self.git("rev-parse", "HEAD")
        self.git("checkout", "-b", "change")

    def git(self, *args):
        return subprocess.check_output(["git", *args], stderr=subprocess.DEVNULL).decode().strip()

    def commit(self):
        self.git("add", "-A")
        self.git("commit", "-m", "change")
        return self.git("rev-parse", "HEAD")

    def write(self, *names):
        for name in names:
            path = Path(name)
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text("new")

    def classify(self, *args):
        output = io.StringIO()
        with mock.patch.object(sys, "argv", ["ci_gate.py", "classify", *args]), \
                contextlib.redirect_stdout(output), \
                contextlib.redirect_stderr(io.StringIO()):
            main()
        return output.getvalue().splitlines()

    def merge(self):
        head = self.commit()
        self.git("checkout", "main")
        self.git("merge", "--no-ff", "--no-edit", "change")
        return app_changed("pull_request", self.base, head)


class DiffTests(DiffFixture):

    def test_document_only_add_edit_delete(self):
        Path("README.md").write_text("new")
        Path("docs/guide.md").unlink()
        Path("docs/new.md").write_text("new")
        self.assertFalse(self.merge())

    def test_document_rename_stays_docs_only(self):
        Path("docs/guide.md").rename("docs/renamed.md")
        self.assertFalse(self.merge())

    def test_mixed_pr_requires_native(self):
        Path("README.md").write_text("new")
        Path("PortDeck/View.swift").write_text("new")
        self.assertTrue(self.merge())

    def test_native_to_document_rename_requires_native(self):
        Path("PortDeck/View.swift").rename("docs/old.md")
        self.assertTrue(self.merge())

    def test_document_to_native_rename_requires_native(self):
        Path("docs/guide.md").rename("PortDeck/new.swift")
        self.assertTrue(self.merge())

    def test_native_deletion_requires_native(self):
        Path("PortDeck/View.swift").unlink()
        self.assertTrue(self.merge())

    def test_non_markdown_file_under_docs_requires_native(self):
        Path("docs/helper.py").write_text("new")
        self.assertTrue(self.merge())

    def test_symlink_named_markdown_requires_native(self):
        Path("docs/linked.md").symlink_to("../PortDeck/View.swift")
        self.assertTrue(self.merge())

    def test_workflow_change_requires_native(self):
        p = Path(".github/workflows/ci.yml")
        p.parent.mkdir(parents=True)
        p.write_text("new")
        self.assertTrue(self.merge())

    def test_checkout_without_exact_merge_parents_fails(self):
        with self.assertRaises(ValueError):
            app_changed("pull_request", self.base, self.base)

    def test_each_listed_non_app_file_skips_native(self):
        self.write(".quality.json", "AGENTS.md", "CLAUDE.md", "PLAN.md", "PRIVACY.md",
                   "CHANGELOG.md", ".claude/commands/release.md")
        self.assertFalse(self.merge())
        self.assertTrue(gate_passes("success", "false", "skipped"))

    def test_unlisted_neighbors_require_native(self):
        for name in ("APP_STORE_METADATA.md", ".claude/settings.json",
                     "PortDeck/AGENTS.md", "nested/.quality.json"):
            with self.subTest(name=name):
                self.git("checkout", "-B", "change", self.base)
                self.write(name)
                self.assertTrue(app_changed("push", self.base, self.commit()))

    def test_quality_only_merge_push_skips_native_and_deploy(self):
        self.write(".quality.json")
        self.commit()
        self.git("checkout", "main")
        self.git("merge", "--no-ff", "--no-edit", "change")
        self.assertEqual(self.classify("push", self.base, self.git("rev-parse", "HEAD")),
                         ["native_required=false", "app_changed=false"])

    def test_push_with_app_change_runs_both(self):
        self.write(".quality.json", "PortDeck/View.swift")
        self.assertEqual(self.classify("push", self.base, self.commit()),
                         ["native_required=true", "app_changed=true"])

    def test_push_covers_every_commit_since_before(self):
        self.write("PortDeck/View.swift")
        self.commit()
        self.write(".quality.json")
        self.assertTrue(app_changed("push", self.base, self.commit()))

    def test_push_without_usable_before_runs_both(self):
        self.write(".quality.json")
        head = self.commit()
        blob = self.git("rev-parse", "HEAD:.quality.json")
        for before in ("", "0" * 40, "1" * 40, "HEAD~1", blob):
            with self.subTest(before=before):
                self.assertEqual(self.classify("push", before, head),
                                 ["native_required=true", "app_changed=true"])

    def test_push_with_unexpected_checkout_or_no_changes_is_an_app_change(self):
        self.write(".quality.json")
        head = self.commit()
        self.assertTrue(app_changed("push", head, head))
        self.git("checkout", "main")
        self.assertTrue(app_changed("push", self.base, head))


class MarkerTests(DiffFixture):
    def setUp(self):
        super().setUp()
        self.write("PortDeck/View.swift")
        self.head = self.commit()
        self.name = "native-ok-" + self.git("rev-parse", "HEAD^{tree}")

    def marker(self, **changes):
        artifact = {"name": self.name, "expired": False,
                    "workflow_run": {"id": 7, "repository_id": 1,
                                     "head_repository_id": 1}}
        artifact.update(changes)
        return artifact

    def respond(self, *artifacts, path=".github/workflows/ci.yml",
                event="pull_request", conclusion="success"):
        listing = {"total_count": len(artifacts), "artifacts": list(artifacts)}
        run = {"path": path, "event": event}
        jobs = {"jobs": [{"name": "Native iOS build and tests",
                          "conclusion": conclusion}]}

        def api(url):
            if "/artifacts?" in url:
                return json.dumps(listing).encode()
            return json.dumps(jobs if "/jobs?" in url else run).encode()

        self.gh_api.side_effect = api

    def assert_native_runs(self):
        self.assertEqual(self.classify("push", self.base, self.head),
                         ["native_required=true", "app_changed=true"])

    def test_marker_for_the_pushed_tree_skips_native_but_still_deploys(self):
        self.respond(self.marker(expired=True), self.marker())
        self.assertEqual(self.classify("push", self.base, self.head),
                         ["native_required=false", "app_changed=true"])
        self.assertEqual([call.args[0] for call in self.gh_api.call_args_list], [
            f"repos/owner/repo/actions/artifacts?name={self.name}&per_page=100",
            "repos/owner/repo/actions/runs/7",
            "repos/owner/repo/actions/runs/7/jobs?filter=latest&per_page=100",
        ])

    def test_marker_without_a_successful_ci_run_runs_native(self):
        for changes in ({"path": ".github/workflows/other.yml"}, {"event": "push"},
                        {"conclusion": None}, {"conclusion": "cancelled"},
                        {"conclusion": "failure"}):
            with self.subTest(changes=changes):
                self.respond(self.marker(), **changes)
                self.assert_native_runs()

    def test_job_name_and_workflow_path_match_the_workflow(self):
        self.assertIn("\n    name: Native iOS build and tests\n", WORKFLOW.read_text())
        self.assertEqual(WORKFLOW.name, "ci.yml")

    def test_marker_follows_the_tree_not_the_commit(self):
        self.git("commit", "--amend", "-m", "merged")
        self.head = self.git("rev-parse", "HEAD")
        self.respond(self.marker())
        self.assertEqual(self.classify("push", self.base, self.head)[0],
                         "native_required=false")

    def test_untrusted_markers_run_native(self):
        fork = {"repository_id": 1, "head_repository_id": 2}
        for artifact in (
            self.marker(expired=True),
            self.marker(expired=None),
            self.marker(name="native-ok-" + "0" * 40),
            self.marker(workflow_run=fork),
            self.marker(workflow_run={"repository_id": 1, "head_repository_id": None}),
            self.marker(workflow_run={}),
            self.marker(workflow_run=None),
            {},
        ):
            with self.subTest(artifact=artifact):
                self.assertFalse(trusted_marker(artifact, self.name))
                self.respond(artifact)
                self.assert_native_runs()

    def test_empty_or_malformed_responses_run_native(self):
        for body in (b"", b"not json", b"null", b"[]", b"{}",
                     b'{"artifacts": null}', b'{"artifacts": []}',
                     b'{"artifacts": ["native-ok"]}', b'{"message": "Not Found"}'):
            with self.subTest(body=body):
                self.gh_api.return_value = body
                self.assert_native_runs()

    def test_failed_lookup_runs_native(self):
        for error in (subprocess.CalledProcessError(1, "gh"),
                      subprocess.TimeoutExpired("gh", 60), FileNotFoundError("gh")):
            with self.subTest(error=error):
                self.gh_api.side_effect = error
                self.assert_native_runs()

    def test_missing_repository_runs_native(self):
        self.respond(self.marker())
        del os.environ["GITHUB_REPOSITORY"]
        self.assert_native_runs()

    def test_unexpected_checkout_runs_native(self):
        self.respond(self.marker())
        self.git("commit", "--allow-empty", "-m", "moved")
        self.assert_native_runs()

    def test_manual_runs_never_look_for_a_marker(self):
        self.respond(self.marker())
        self.assertEqual(self.classify("workflow_dispatch", "", ""),
                         ["native_required=true", "app_changed=true"])
        self.gh_api.assert_not_called()
