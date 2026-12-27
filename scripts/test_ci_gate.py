"""Exercise real git diff classification and every required-gate result."""
import itertools
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

from ci_gate import docs_only, gate_passes, native_required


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

    def test_non_pr_always_requires_native(self):
        for event in ("push", "workflow_dispatch", "unknown"):
            self.assertTrue(native_required(event, "", ""))

    def test_invalid_pr_event_commit_ids_fail(self):
        with self.assertRaises(ValueError):
            native_required("pull_request", "bad", "bad")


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
        for name in ("README.md", "docs/guide.md", "PortDeck/View.swift"):
            p = Path(name)
            p.parent.mkdir(exist_ok=True)
            p.write_text(name)
        self.git("add", ".")
        self.git("commit", "-m", "base")
        self.base = self.git("rev-parse", "HEAD")
        self.git("checkout", "-b", "change")

    def git(self, *args):
        return subprocess.check_output(["git", *args], stderr=subprocess.DEVNULL).decode().strip()

    def merge(self):
        self.git("add", "-A")
        self.git("commit", "-m", "change")
        head = self.git("rev-parse", "HEAD")
        self.git("checkout", "main")
        self.git("merge", "--no-ff", "--no-edit", "change")
        return native_required("pull_request", self.base, head)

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
            native_required("pull_request", self.base, self.base)
