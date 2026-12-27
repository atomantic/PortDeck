"""Fail-closed native CI path classification and stable required gate.

Only ordinary files that no build, script or test reads may skip native
validation, on pull requests and pushes alike. A push that changes only those
files also skips deployment. Manual runs always validate and deploy.
"""
import argparse
import re
import subprocess

SHA = re.compile(r"[0-9a-f]{40}")
REGULAR = {b"100644", b"000000"}
# APP_STORE_METADATA.md is absent on purpose: update_app_store_listing.py reads it.
NON_APP_FILES = {
    b".quality.json", b"AGENTS.md", b"CHANGELOG.md", b"CLAUDE.md", b"PLAN.md",
    b"PRIVACY.md", b"README.md",
}
NON_APP_MARKDOWN_TREES = (b".claude/", b"docs/")
DIFF = ("diff", "--raw", "--no-renames", "-z")


def git(*args):
    return subprocess.check_output(["git", *args])


def docs_only(raw):
    """Classify raw, NUL-delimited --no-renames diff records (both paths of a
    rename become separate deletion/addition records). Unknown data is unsafe.
    """
    if not raw or not raw.endswith(b"\0"):
        return False
    fields = raw[:-1].split(b"\0")
    if len(fields) % 2:
        return False
    for metadata, path in zip(fields[::2], fields[1::2]):
        parts = metadata.split()
        if (len(parts) != 5 or not parts[0].startswith(b":")
                or parts[0][1:] not in REGULAR or parts[1] not in REGULAR
                or parts[4] not in (b"A", b"M", b"D")):
            return False
        if not (path in NON_APP_FILES
                or (path.startswith(NON_APP_MARKDOWN_TREES) and path.endswith(b".md"))):
            return False
    return True


def push_changes_app(before, head):
    """Compare the pushed trees. Without a usable previous commit (new branch,
    rewritten history, missing data) the push counts as an app change.
    """
    if not SHA.fullmatch(before) or not SHA.fullmatch(head) or before == "0" * 40:
        return True
    if subprocess.run(["git", "cat-file", "-e", before + "^{commit}"],
                      stderr=subprocess.DEVNULL).returncode:
        return True
    if git("rev-parse", "HEAD").decode().strip() != head:
        return True
    return not docs_only(git(*DIFF, before, head))


def app_changed(event, base, head):
    """`base` is the pull request base, or the push's previous commit."""
    if event == "push":
        return push_changes_app(base, head)
    if event != "pull_request":
        return True
    if not SHA.fullmatch(base) or not SHA.fullmatch(head):
        raise ValueError("Missing or invalid pull request commit IDs")
    # actions/checkout's default PR checkout is GitHub's synthetic merge commit.
    # Require the exact event parents rather than trusting a branch name or
    # an API's truncated changed-files list.
    parents = git("rev-list", "--parents", "-n", "1", "HEAD").decode().split()
    if parents[1:] != [base, head]:
        raise ValueError("Checkout does not match the pull request merge parents")
    # Inspect both the full submitted change and its actual integration tree.
    # Never skip if either view includes a native-affecting path.
    return not (docs_only(git(*DIFF, base + "..." + head))
                and docs_only(git(*DIFF, base, "HEAD")))


def gate_passes(preflight, native_required_value, native):
    if preflight != "success":
        return False
    if native_required_value == "true":
        return native == "success"
    if native_required_value == "false":
        return native == "skipped"
    return False


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    classify = sub.add_parser("classify")
    classify.add_argument("event")
    classify.add_argument("base")
    classify.add_argument("head")
    gate = sub.add_parser("gate")
    gate.add_argument("preflight")
    gate.add_argument("native_required")
    gate.add_argument("native")
    args = parser.parse_args()
    if args.command == "classify":
        changed = str(app_changed(args.event, args.base, args.head)).lower()
        # Separate outputs: skipping tests for an already-tested change must
        # not also skip its deployment.
        print(f"native_required={changed}\napp_changed={changed}")
    elif not gate_passes(args.preflight, args.native_required, args.native):
        raise SystemExit(
            f"Required CI failed: preflight={args.preflight}, "
            f"native_required={args.native_required}, native={args.native}"
        )


if __name__ == "__main__":
    main()
