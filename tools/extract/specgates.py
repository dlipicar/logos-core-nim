#!/usr/bin/env python3
"""Runs each package's spec checks in the monorepo and in the lifted trees, and compares them (X0.9).

  python3 -I tools/extract/specgates.py --monorepo DIR --sdk DIR --core DIR --daemon DIR
                                        [--package P]... [--spectrace FILE] [-v]
  python3 -I tools/extract/specgates.py --self-test [--monorepo DIR --sdk DIR --core DIR --daemon DIR]

[IMPL; stepW2-X-plan §4 row X0.9; restructure's and planning's rulings, 2026-11-27; DECISIONS G670, G684]
The hook the rehearsal uses for the spec gates across the lift. Each package's checks run twice, with
the command lines of its own flake checks (nix/{sdk,core,daemon}.nix, X0.7), each in a copy of the
package's spec tree (`specTreeOf`: the paths that function names, relative to the package's
directory):

  monorepo  `spectrace --package <p> --root .`, its upstreams' trees as `--sdk-root` and
            `--core-root`, and the one spec/ as `--spec-dir` and, for core's mirror and pins,
            `--base-spec`: so G459's overlap check cannot bite here
  lifted    the same in each lifted repository: `--root .` in its tree, its upstreams' lifted trees,
            its own spec/, and the lifted SDK's spec/ as core's `--base-spec`

The checks are each package's: the SDK's mirror, pins, check, owners and gate; core's mirror, pins,
check, owners, gate, extract (the SDK's extract of core's ledgers, G671) and pending; the daemon's
owners, gate, deploydoc, implementation and pending. `gate` and `implementation` take the closed
tiers (1 to 5). Each run's output is normalized: each tree's directory becomes `<sdk>`, `<core>`
or `<daemon>`, the spec data `<spec>`, and a monorepo path that names one of a package's files or
directories is spelled where the lift map puts it.
A check fails when the two runs differ in exit status or in any line, and the tool exits 1, with a
diff. `--package` narrows the run.

`--self-test` runs planted cases against a stub spectrace: equal runs pass, a path the lift moves is
mapped, a changed line or exit status fails, and a lifted run without the declared source
directories differs. Given the four trees too, it plants an overlap of the SDK's mirrors in a copy
of the lifted core's spec/ and shows that core's mirror check differs (the lifted run's base is the
SDK's own spec/); and, with a spectrace that takes `--src-dir` (G676), it shows that without the
three flags the SDK's pins and both pending checks differ, and with them they do not.
"""

import argparse
import difflib
import io
import os
import posixpath
import re
import shutil
import subprocess
import sys
import tempfile
import tomllib

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import liftlib  # noqa: E402
from liftlib import LiftError, norm  # noqa: E402

CLOSED = ["--closed-tier", "1", "--closed-tier", "2", "--closed-tier", "3", "--closed-tier", "4", "--closed-tier", "4b", "--closed-tier", "5"]
BASE = object()  # core's mirror and pins: `--base-spec <the SDK's spec data>`
CHECKS = {
    "sdk": [("mirror", []), ("pins", []), ("check", []), ("owners", []), ("gate", CLOSED)],
    "core": [("mirror", [BASE]), ("pins", [BASE]), ("check", []), ("owners", []), ("gate", CLOSED), ("extract", []), ("pending", [])],
    "daemon": [("owners", []), ("gate", CLOSED), ("deploydoc", []), ("implementation", CLOSED), ("pending", [])],
}
PACKAGES = ("sdk", "core", "daemon")
REPIN = ["repin-pending.toml", "repin-baseline.toml", "repin-text-cleared.toml"]
# Each side's `tree` (the root flake's at X0.6 for the monorepo; tools/extract/templates for the
# lifted repositories): the package's directory, its sources and suites, and its spec data.
MONOREPO = {
    "sdk": {"dir": "sdk", "src": "sdk/src", "tests": "sdk/tests", "spec": "spec"},
    "core": {"dir": ".", "src": "src", "tests": "tests", "spec": "spec"},
    "daemon": {"dir": "daemon", "src": "daemon/src", "tests": "daemon/tests", "spec": None},
}
LIFTED = {
    "sdk": {"dir": ".", "src": ".", "tests": "tests", "spec": "spec"},
    "core": {"dir": ".", "src": "src", "tests": "tests", "spec": "spec"},
    "daemon": {"dir": ".", "src": ".", "tests": "tests", "spec": None},
}
TEMPLATES = os.path.join(HERE, "templates")
SRC_PATHS = re.compile(r"srcPaths\s*=\s*\[([^\]]*)\]")


def template_src_paths(name):
    """The `srcPaths` a package's flake template gives its `tree`, or None."""
    with open(os.path.join(TEMPLATES, f"{name}.flake.nix")) as fh:
        m = SRC_PATHS.search(fh.read())
    return re.findall(r'"([^"]+)"', m.group(1)) if m else None


for _name, _tree in LIFTED.items():
    _paths = template_src_paths(_name)
    if _paths:
        _tree["srcPaths"] = _paths
PATH = re.compile(r"(<(?:sdk|core|daemon)>/)?((?:\.?[\w-][\w.-]*)(?:/[\w.-]+)*/?)")


class GateError(Exception):
    pass


def spec_paths(name, tree):
    """specTreeOf's paths for a package (nix/sdk.nix, core.nix, daemon.nix at X0.7), from the root.
    The sources are `srcPaths` where the tree gives them (planning's ruling on this tool's first
    run: with `src = "."`, `tree.src` is the whole repository, its `spec/` included)."""
    d = tree["dir"]
    paths = [posixpath.join(d, "conformance") if d != "." else "conformance", tree["tests"]]
    paths += tree.get("srcPaths") or [tree["src"]]
    if name in ("core", "daemon"):
        paths.append(posixpath.join(d, "docs") if d != "." else "docs")
    if name == "core":
        paths += [f"{tree['spec']}/{f}" for f in REPIN]
    return paths


def src_dir_of(tree):
    """A package's source directory relative to its own (nix/sdk.nix's `srcDirOf`, X0.7)."""
    if tree["src"] == tree["dir"]:
        return "."
    if tree["dir"] == ".":
        return tree["src"]
    if not tree["src"].startswith(tree["dir"] + "/"):
        raise GateError(f"{tree['src']} is not under {tree['dir']}")
    return tree["src"][len(tree["dir"]) + 1 :]


def declares_src_dir(spectrace):
    """Whether `spectrace` takes `--src-dir` (G676)."""
    with open(spectrace) as fh:
        return "--src-dir" in fh.read()


def copy_tree(root, name, tree, out):
    """The package's spec tree: `spec_paths` copied under `out`, relative to the package's directory."""
    base = os.path.normpath(os.path.join(root, tree["dir"]))
    os.makedirs(out)
    for p in spec_paths(name, tree):
        src = os.path.normpath(os.path.join(root, p))
        if not os.path.exists(src):
            raise GateError(f"{name}: {src} is missing (the spec tree takes {p})")
        rel = os.path.relpath(src, base)
        dst = out if rel == "." else os.path.join(out, rel)
        if os.path.isdir(src):
            ignore = shutil.ignore_patterns(".git", "build", "nimbledeps", "nimble.paths")
            shutil.copytree(src, dst, symlinks=True, ignore=ignore, dirs_exist_ok=True)
        else:
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            shutil.copy2(src, dst)
    return out


class Side:
    """One side's three spec trees and spec data, laid out in `work`."""

    def __init__(self, label, roots, trees, work):
        self.label = label
        self.src_dir = {name: src_dir_of(trees[name]) for name in PACKAGES}
        self.declare = True  # the self-test turns it off to show what the flags change
        self.trees = {}
        self.spec = {}
        for name in PACKAGES:
            self.trees[name] = copy_tree(roots[name], name, trees[name], os.path.join(work, label, name))
            spec = trees[name]["spec"]
            self.spec[name] = os.path.join(roots[name], spec) if spec else None
        self.placeholders = sorted(
            [(self.trees[n], f"<{n}>") for n in PACKAGES]
            + [(os.path.normpath(self.spec[n]), "<spec>") for n in PACKAGES if self.spec[n]],
            key=lambda x: -len(x[0]),
        )

    def argv(self, spectrace, name, check, extra):
        a = [sys.executable, "-I", spectrace, "--package", name, "--root", "."]
        # [DECISIONS G676] Each tree's source directory, declared (X0.7's `srcDirOf`), when this
        # spectrace takes it; one before G676 finds it by probing.
        dirs = self.declare and declares_src_dir(spectrace)
        if dirs:
            a += ["--src-dir", self.src_dir[name]]
        if name in ("core", "daemon"):
            a += ["--sdk-root", self.trees["sdk"]] + (["--sdk-src-dir", self.src_dir["sdk"]] if dirs else [])
        if name == "daemon":
            a += ["--core-root", self.trees["core"]] + (["--core-src-dir", self.src_dir["core"]] if dirs else [])
        if self.spec[name]:
            a += ["--spec-dir", self.spec[name]]
        a.append(check)
        for e in extra:
            a += ["--base-spec", self.spec["sdk"]] if e is BASE else [e]
        return a

    def run(self, spectrace, name, check, extra):
        r = subprocess.run(self.argv(spectrace, name, check, extra), cwd=self.trees[name], capture_output=True, text=True)
        text = r.stdout + r.stderr
        for path, mark in self.placeholders:
            text = text.replace(path, mark)
        return r.returncode, text.splitlines()


class Mapper:
    """Spells a monorepo run's paths where the lift puts them, package by package."""

    def __init__(self, lmap):
        self.m = lmap
        self.files = {n: lmap.files_of(n, dry_run=True)[0] for n in PACKAGES}
        self.dirs = {n: {posixpath.dirname(p) for p in self.files[n]} for n in PACKAGES}
        for n in PACKAGES:
            for p in list(self.dirs[n]):
                while p:
                    p = posixpath.dirname(p)
                    self.dirs[n].add(p)

    def spell(self, name, rel):
        """A path relative to `name`'s monorepo directory, spelled for its lifted repository."""
        d = MONOREPO[name]["dir"]
        trail = rel.endswith("/")
        path = norm(posixpath.join(d, rel.rstrip("/")) if d != "." else rel.rstrip("/"))
        if path in self.files[name]:
            return self.files[name][path]
        if path in self.dirs[name]:
            placed = self.m.place_dir(name, path)
            return (placed or ".") + ("/" if trail else "")
        return None

    def line(self, own, line):
        def repl(match):
            prefix, rel = match.group(1) or "", match.group(2)
            name = prefix[1:-2] if prefix else own
            # A token that runs into what is beside the path (`:12`, `,`) keeps it as is.
            spelled = self.spell(name, rel)
            if spelled is None and rel.endswith("."):
                spelled = self.spell(name, rel[:-1])
                if spelled is not None:
                    spelled += "."
            return prefix + spelled if spelled is not None else match.group(0)

        return PATH.sub(repl, line)


def compare(spectrace, mono, lifted, mapper, packages, verbose=False, only=None):
    failed = []
    for name in packages:
        for check, extra in CHECKS[name]:
            if only is not None and f"{name} {check}" not in only:
                continue
            rc_a, a = mono.run(spectrace, name, check, extra)
            rc_b, b = lifted.run(spectrace, name, check, extra)
            a = [mapper.line(name, line) for line in a]
            label = f"{name} {check}"
            if rc_a != rc_b or a != b:
                failed.append(label)
                print(f"specgates: {label}: the monorepo's run (rc {rc_a}) and the lifted one's (rc {rc_b}) differ")
                for d in difflib.unified_diff(a, b, "monorepo (mapped)", "lifted", lineterm="", n=1):
                    print("  " + d)
            elif verbose:
                print(f"  {label}: the same ({len(a)} lines, rc {rc_a})")
    return failed


def load_mapper(monorepo):
    source = liftlib.Source(tree=monorepo)
    return Mapper(liftlib.load_map(source))


def sides(a, work):
    mono = Side("monorepo", {n: a.monorepo for n in PACKAGES}, MONOREPO, work)
    lifted = Side("lifted", {"sdk": a.sdk, "core": a.core, "daemon": a.daemon}, LIFTED, work)
    return mono, lifted


# -- the self-test ----------------------------------------------------------------------------------------

STUB = r'''
import os, sys
args = sys.argv[1:]
check = next(a for a in args if a in ("mirror", "pins", "check", "owners", "gate", "extract", "pending", "deploydoc", "implementation"))
plant = os.environ.get("STUB_PLANT", "")
own = args[args.index("--package") + 1]
lifted = os.sep + "lifted" + os.sep in os.getcwd()
given = lambda flag: args[args.index(flag) + 1] if flag in args else None
# like spectrace after G676, it takes --src-dir: each declared directory must be there
for flag, root in (("--src-dir", "."), ("--sdk-src-dir", given("--sdk-root")), ("--core-src-dir", given("--core-root"))):
    if given(flag) is not None and not os.path.isdir(os.path.join(root, given(flag))):
        print(f"{flag} {given(flag)}: not a directory")
        sys.exit(3)
lines = [f"{own} {check}: ok"]
# without the flags each source directory is `src`, as spectrace's default
for label, root, flag in ((own, ".", "--src-dir"), ("sdk", given("--sdk-root"), "--sdk-src-dir"), ("core", given("--core-root"), "--core-src-dir")):
    if root is not None and not os.path.isdir(os.path.join(root, given(flag) or "src")):
        lines.append(f"{label}: no sources under {given(flag) or 'src'}/")
if own == "sdk" and check == "check":
    # the SDK's source as each layout spells it, from the tree it runs in
    lines.append("src/logos_sdk/a.nim:12: read" if os.path.isdir("src") else "logos_sdk/a.nim:12: read")
if plant == "line" and lifted and own == "core":
    lines.append("one more line")
print("\n".join(lines))
sys.exit(1 if plant == "rc" and own == "daemon" and lifted else 0)
'''


def synthetic(tmp, check):
    """Stub runs over a small monorepo and its lifted trees."""
    mono = os.path.join(tmp, "mono")
    files = {
        "sdk/conformance/x.toml": "", "sdk/tests/test_a.nim": "", "sdk/src/logos_sdk/a.nim": "",
        "conformance/x.toml": "", "tests/test_c.nim": "", "src/logos_core/c.nim": "", "docs/D.md": "",
        "daemon/conformance/x.toml": "", "daemon/tests/test_d.nim": "", "daemon/src/logos_daemon/d.nim": "",
        "daemon/docs/X.md": "", "spec/mirrors.toml": "", "spec/pins.toml": "",
        **{f"spec/{f}": "" for f in REPIN},
    }
    lifted = {
        "sdk": ["conformance/x.toml", "tests/test_a.nim", "logos_sdk/a.nim", "spec/mirrors.toml"],
        "core": ["conformance/x.toml", "tests/test_c.nim", "src/logos_core/c.nim", "docs/D.md", "spec/mirrors.toml"] + [f"spec/{f}" for f in REPIN],
        "daemon": ["conformance/x.toml", "tests/test_d.nim", "logos_daemon/d.nim", "docs/X.md"],
    }
    # the sources the templates name, beside the ones above
    for n in ("sdk", "daemon"):
        lifted[n] += [p for p in LIFTED[n].get("srcPaths", []) if p.endswith(".nim")]
    for p, text in files.items():
        os.makedirs(os.path.dirname(os.path.join(mono, p)), exist_ok=True)
        open(os.path.join(mono, p), "w").write(text)
    roots = {}
    for n, ps in lifted.items():
        roots[n] = os.path.join(tmp, "lifted-" + n)
        for p in ps:
            os.makedirs(os.path.dirname(os.path.join(roots[n], p)), exist_ok=True)
            open(os.path.join(roots[n], p), "w").write("")
    stub = os.path.join(tmp, "stub.py")
    open(stub, "w").write(STUB)

    class FakeMap:
        def files_of(self, name, dry_run=False):
            return ({
                "sdk": {"sdk/src/logos_sdk/a.nim": "logos_sdk/a.nim", "sdk/tests/test_a.nim": "tests/test_a.nim"},
                "core": {"src/logos_core/c.nim": "src/logos_core/c.nim"},
                "daemon": {"daemon/src/logos_daemon/d.nim": "logos_daemon/d.nim"},
            }[name], [])

        def place_dir(self, name, path):
            for a, b in (("sdk/src", ""), ("sdk", ""), ("daemon/src", ""), ("daemon", "")):
                if path == a or path.startswith(a + "/"):
                    return (b + path[len(a):]).strip("/") or None
            return path

    mapper = Mapper(FakeMap())
    check("a moved path is spelled for its lift", mapper.line("sdk", "src/logos_sdk/a.nim:12: read") == "logos_sdk/a.nim:12: read")
    check("an upstream's path behind its placeholder", mapper.line("daemon", "<sdk>/src/logos_sdk/a.nim") == "<sdk>/logos_sdk/a.nim")
    check("a word that names no file is left", mapper.line("sdk", "IFC: 3/3 claimed units tested") == "IFC: 3/3 claimed units tested")
    check("a path ending a sentence", mapper.line("daemon", "see src/logos_daemon/d.nim.") == "see logos_daemon/d.nim.")
    work = os.path.join(tmp, "work")
    os.makedirs(work)
    args = argparse.Namespace(monorepo=mono, sdk=roots["sdk"], core=roots["core"], daemon=roots["daemon"])
    m, lf = sides(args, work)
    for plant, want in (("", 0), ("line", 1), ("rc", 1)):
        os.environ["STUB_PLANT"] = plant
        out = os.path.join(tmp, f"out-{plant or 'clean'}.txt")
        saved = sys.stdout
        with open(out, "w") as fh:
            sys.stdout = fh
            try:
                failed = compare(stub, m, lf, mapper, PACKAGES)
            finally:
                sys.stdout = saved
        log = open(out).read()
        if plant == "":
            check("equal runs pass, the moved path mapped", failed == [], log)
        elif plant == "line":
            check("a changed line fails, with its diff", failed == ["core mirror", "core pins", "core check", "core owners", "core gate", "core extract", "core pending"] and "+one more line" in log, log)
        else:
            check("a changed exit status fails", len(failed) == 5 and all(f.startswith("daemon ") for f in failed) and "(rc 0)" in log and "(rc 1)" in log, log)
    os.environ.pop("STUB_PLANT", None)
    lf.declare = False
    failed, log = quiet(lambda: compare(stub, m, lf, mapper, PACKAGES))
    lf.declare = True
    check(
        "a lifted run without the declared source directories differs (G676: `src` by default)",
        len(failed) == sum(len(c) for c in CHECKS.values()) and "sdk: no sources under src/" in log,
        log[-400:],
    )
    argv = {side.label: side.argv(stub, "daemon", "owners", []) for side in (m, lf)}
    flag = lambda a, f: a[a.index(f) + 1]  # noqa: E731
    check(
        "each tree's declared source directory (G676): src in the monorepo, the lifted SDK's and daemon's root",
        [flag(argv["monorepo"], f) for f in ("--src-dir", "--sdk-src-dir", "--core-src-dir")] == ["src", "src", "src"]
        and [flag(argv["lifted"], f) for f in ("--src-dir", "--sdk-src-dir", "--core-src-dir")] == [".", ".", "src"],
        str(argv),
    )
    check("the lifted SDK's spec tree is its srcPaths, without spec/", not os.path.exists(os.path.join(lf.trees["sdk"], "spec")) and os.path.isfile(os.path.join(lf.trees["sdk"], "logos_sdk", "a.nim")))
    check("a missing spec tree path is refused", refused(lambda: copy_tree(mono, "core", dict(MONOREPO["core"], tests="nope"), os.path.join(tmp, "x"))))


def refused(fn):
    try:
        fn()
    except GateError:
        return True
    return False


def overlap(tmp, a, spectrace, check):
    """Fable's G459 overlap, which only the lifted run can see: one of the SDK's mirrors in core's set."""
    with open(os.path.join(a.sdk, "spec", "mirrors.toml"), "rb") as fh:
        sdk_mirrors = tomllib.load(fh).get("mirror", [])
    if not sdk_mirrors:
        check("the lifted SDK has a mirror to plant", False)
        return
    entry = sdk_mirrors[0]
    core = os.path.join(tmp, "core-overlap")
    shutil.copytree(a.core, core, symlinks=True, ignore=shutil.ignore_patterns(".git", "build", "nimbledeps"))
    with open(os.path.join(core, "spec", "mirrors.toml"), "a") as fh:
        fh.write("\n[[mirror]]\n" + "".join(f"{k} = {toml_value(v)}\n" for k, v in entry.items() if k != "package") + 'package = "core"\n')
    src = os.path.join(a.sdk, "spec", "mirrors", entry["out"])
    dst = os.path.join(core, "spec", "mirrors", entry["out"])
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    shutil.copy2(src, dst)
    work = os.path.join(tmp, "work-overlap")
    os.makedirs(work)
    planted = argparse.Namespace(monorepo=a.monorepo, sdk=a.sdk, core=core, daemon=a.daemon)
    m, lf = sides(planted, work)
    rc_a, _ = m.run(spectrace, "core", "mirror", [BASE])
    rc_b, out = lf.run(spectrace, "core", "mirror", [BASE])
    said = any(line.startswith(f"mirror {entry['out']}: ") and "core's" in line for line in out)
    check("a planted overlap: the monorepo's run passes, the lifted one fails on it (G459)", rc_a == 0 and rc_b != 0 and said, "\n".join(out[-10:]))


UNDECLARED = {"sdk pins", "core pending", "daemon pending"}


def undeclared(tmp, a, spectrace, check):
    """X0.7's unpatched rerun (stepX0-7 8a8283b): a lifted run without `--src-dir`, `--sdk-src-dir`
    and `--core-src-dir` reads its sources as `src/` and differs in three checks; with them, none."""
    if not declares_src_dir(spectrace):
        return
    work = os.path.join(tmp, "work-undeclared")
    os.makedirs(work)
    m, lf = sides(a, work)
    mapper = load_mapper(a.monorepo)
    same, _ = quiet(lambda: compare(spectrace, m, lf, mapper, PACKAGES, only=UNDECLARED))
    lf.declare = False
    differ, log = quiet(lambda: compare(spectrace, m, lf, mapper, PACKAGES, only=UNDECLARED))
    check("the real trees: with the source directories, sdk pins and both pending checks are the same", same == [], str(same))
    check("... and without them each differs (X0.7's 3 of 17)", sorted(differ) == sorted(UNDECLARED), log[-600:])


def quiet(fn):
    """`fn()`'s result and what it printed."""
    saved, buf = sys.stdout, io.StringIO()
    sys.stdout = buf
    try:
        result = fn()
    finally:
        sys.stdout = saved
    return result, buf.getvalue()


def toml_value(v):
    if isinstance(v, str):
        return '"' + v.replace("\\", "\\\\").replace('"', '\\"') + '"'
    if isinstance(v, bool):
        return "true" if v else "false"
    if isinstance(v, (int, float)):
        return str(v)
    if isinstance(v, list):
        return "[" + ", ".join(toml_value(x) for x in v) + "]"
    raise GateError(f"a mirror entry value {v!r} the plant cannot write")


def self_test(a, spectrace):
    failed = []

    def check(name, ok, detail=""):
        if not ok:
            failed.append(name)
            print(f"  FAIL {name}" + (f": {detail}" if detail else ""))
        elif a.verbose:
            print(f"  ok   {name}")

    tmp = tempfile.mkdtemp(prefix="specgates-selftest-")
    try:
        synthetic(tmp, check)
        if a.monorepo and a.sdk and a.core and a.daemon:
            overlap(tmp, a, spectrace, check)
            undeclared(tmp, a, spectrace, check)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    print(f"specgates self-test: {'every case passed' if not failed else str(len(failed)) + ' failed'}")
    return 1 if failed else 0


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--monorepo", help="the monorepo tree the three were lifted from")
    ap.add_argument("--sdk", help="the lifted SDK")
    ap.add_argument("--core", help="the lifted core (commit 2)")
    ap.add_argument("--daemon", help="the lifted daemon")
    ap.add_argument("--package", action="append", choices=PACKAGES, help="only this package's checks (repeatable)")
    ap.add_argument("--spectrace", help="spectrace.py (default: the monorepo's tools/spectrace/spectrace.py)")
    ap.add_argument("--self-test", action="store_true")
    ap.add_argument("-v", "--verbose", action="store_true")
    a = ap.parse_args()
    spectrace = a.spectrace or (os.path.join(a.monorepo, "tools", "spectrace", "spectrace.py") if a.monorepo else None)
    try:
        if a.self_test:
            return self_test(a, spectrace)
        if not (a.monorepo and a.sdk and a.core and a.daemon):
            ap.error("--monorepo, --sdk, --core and --daemon are all needed")
        work = tempfile.mkdtemp(prefix="specgates-")
        try:
            mono, lifted = sides(a, work)
            failed = compare(spectrace, mono, lifted, load_mapper(a.monorepo), a.package or PACKAGES, a.verbose)
        finally:
            shutil.rmtree(work, ignore_errors=True)
    except (GateError, LiftError, OSError) as e:
        print(f"specgates: {e}", file=sys.stderr)
        return 2
    n = sum(len(CHECKS[p]) for p in (a.package or PACKAGES))
    if failed:
        print(f"specgates: {len(failed)} of {n} checks differ: {', '.join(failed)}")
        return 1
    print(f"specgates: {n} checks, each the same in the monorepo and in the lifted trees")
    return 0


if __name__ == "__main__":
    sys.exit(main())
