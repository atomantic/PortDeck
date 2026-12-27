"""Exercise real git diff classification and every required-gate result."""
import contextlib
import io
import itertools
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

from ci_gate import app_changed, docs_only, gate_passes, main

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
        self.assertIn("needs: [preflight, ci]", deploy)
        self.assertIn("!cancelled() && needs.ci.result == 'success' && "
                      "((github.event_name == 'push' && "
                      "needs.preflight.outputs.app_changed == 'true' &&", deploy)

    def test_invalid_pr_event_commit_ids_fail(self):
        with self.assertRaises(ValueError):
            app_changed("pull_request", "bad", "bad")


class DiffTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        original = Path.cwd()
        self.addCleanup(os.chdir, original)
        os.chdir(self.root)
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
                contextlib.redirect_stdout(output):
            main()
        return output.getvalue().splitlines()

    def merge(self):
        head = self.commit()
        self.git("checkout", "main")
        self.git("merge", "--no-ff", "--no-edit", "change")
        return app_changed("pull_request", self.base, head)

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
