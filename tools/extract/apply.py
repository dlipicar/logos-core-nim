#!/usr/bin/env python3
"""Makes a checkout's index and work tree the lifted tree, for the import commit (X0.9).

  python3 -I tools/extract/apply.py <lifted> <checkout>

[IMPL; stepW2-X-plan §5; Fable's review of X0.9-tools §6.2] lift.py writes a tree in a scratch
directory; a commit is made in a repository: core's own (its two commits keep its history) or a new
one (`git init`, for the SDK and the daemon). A copy by hand can leave a file behind, so this step
records every file of `<lifted>`, with its mode (a link as a link, the executable bit as git
records it), as a git tree, and then switches the checkout to that tree: tracked files the tree
does not have are removed, the others written. Then the tools of the `root` list write their files
(the lock, `nix/nimble-deps.json`), and `git commit -S -F <message>` makes the commit, which
`compare.py <package> <source commit> <checkout> --lifted-rev HEAD` checks.

It refuses a checkout with tracked changes, and an untracked file the tree would overwrite (git's
own refusal; a new repository's work tree must be empty). It never commits and never touches an
ignored or untracked file it does not overwrite. It prints the tree's id and what changed.
"""

import argparse
import os
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from compare import Lifted  # noqa: E402
from liftlib import LiftError  # noqa: E402


def git(repo, *args, data=None, env=None):
    run = subprocess.run(["git", "-C", repo, *args], input=data, capture_output=True, env=env)
    if run.returncode != 0:
        raise LiftError(f"git {' '.join(args[:3])}: {run.stderr.decode(errors='replace').strip()}")
    return run.stdout.decode()


def tree_of(lifted, checkout):
    """The lifted tree as a git tree object in `checkout`'s object store; its id."""
    files = Lifted(lifted).files
    if not files:
        raise LiftError(f"{lifted}: no files")
    regular = [p for p, mode in files.items() if mode != "120000"]
    blobs = {}
    if regular:
        out = git(checkout, "hash-object", "-w", "--no-filters", "--stdin-paths", data="\n".join(os.path.join(lifted, p) for p in regular).encode() + b"\n")
        blobs = dict(zip(regular, out.split()))
    for p, mode in files.items():
        if mode == "120000":
            blobs[p] = git(checkout, "hash-object", "-w", "--stdin", data=os.readlink(os.path.join(lifted, p)).encode()).strip()
    with tempfile.TemporaryDirectory() as tmp:
        env = {**os.environ, "GIT_INDEX_FILE": os.path.join(tmp, "index")}
        info = "".join(f"{files[p]} {blobs[p]}\t{p}\n" for p in sorted(files))
        git(checkout, "update-index", "--add", "--index-info", data=info.encode(), env=env)
        return git(checkout, "write-tree", env=env).strip()


def apply(lifted, checkout):
    if not os.path.isdir(lifted):
        raise LiftError(f"{lifted} is not a directory")
    top = git(checkout, "rev-parse", "--show-toplevel").strip()
    if os.path.realpath(top) != os.path.realpath(checkout):
        raise LiftError(f"{checkout} is not a checkout's top ({top})")
    if git(checkout, "status", "--porcelain", "--untracked-files=no").strip():
        raise LiftError(f"{checkout} has tracked changes; commit or drop them first")
    tree = tree_of(os.path.abspath(lifted), checkout)
    born = subprocess.run(["git", "-C", checkout, "rev-parse", "--verify", "-q", "HEAD"], capture_output=True).returncode == 0
    if born:
        git(checkout, "read-tree", "-m", "-u", "HEAD", tree)
        stat = git(checkout, "diff", "--cached", "--shortstat", "HEAD").strip() or "no change"
    else:
        if any(n != ".git" for n in os.listdir(checkout)):
            raise LiftError(f"{checkout} has no commit and its work tree is not empty")
        git(checkout, "read-tree", "-m", "-u", tree)
        stat = f"{len(git(checkout, 'ls-files').splitlines())} files, a first commit"
    if git(checkout, "write-tree").strip() != tree:
        raise LiftError("the index is not the lifted tree after the switch")
    return tree, stat


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("lifted", help="lift.py's output")
    ap.add_argument("checkout", help="the repository the commit is made in")
    a = ap.parse_args()
    try:
        tree, stat = apply(a.lifted, a.checkout)
    except LiftError as e:
        print(f"apply: {e}", file=sys.stderr)
        return 2
    print(f"apply: {a.checkout}'s index is tree {tree} ({stat}); write the root list's tool files, then commit")
    return 0


if __name__ == "__main__":
    sys.exit(main())
