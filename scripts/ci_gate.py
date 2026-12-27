"""Fail-closed native CI path classification and stable required gate.

Only ordinary Markdown files outside the app's build/resource trees may skip
native validation, and only on pull requests. Pushes and manual runs always
validate the native build before deploying.
"""
import argparse
import re
import subprocess

SHA = re.compile(r"[0-9a-f]{40}")
REGULAR = {b"100644", b"000000"}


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
        if not (path in (b"README.md", b"CHANGELOG.md")
                or (path.startswith(b"docs/") and path.endswith(b".md"))):
            return False
    return True


def native_required(event, base, head):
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
    flags = ("diff", "--raw", "--no-renames", "-z")
    return not (docs_only(git(*flags, base + "..." + head))
                and docs_only(git(*flags, base, "HEAD")))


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
        print(str(native_required(args.event, args.base, args.head)).lower())
    elif not gate_passes(args.preflight, args.native_required, args.native):
        raise SystemExit(
            f"Required CI failed: preflight={args.preflight}, "
            f"native_required={args.native_required}, native={args.native}"
        )


if __name__ == "__main__":
    main()
