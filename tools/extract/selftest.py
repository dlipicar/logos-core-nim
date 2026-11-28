#!/usr/bin/env python3
"""The self-test of tools/extract/'s lift tools: lift.py, compare.py and apply.py (X0.9).

  python3 -I tools/extract/selftest.py [--tree DIR] [--no-real] [-v]

[IMPL; stepW2-X-plan §5] Two parts, each run as the tools' command lines are:

  synthetic  a monorepo made with `git init` in a temporary directory, with one planted case per
             rule: placement (option (c), core's `src/`), `drop` over `take`, shared files, the
             spec data's split, a pending place, the imports (relative, package path, bracket
             group, `include`, `from`), `{.compile.}` and `staticRead`, root-relative, joined and
             file-relative literals, a literal that names no file, C includes, Markdown links,
             citations, the edits of `config.nims` and the nimble files, the flake and the commit
             message. Each package is lifted from a commit and checked line by line; lift's
             refusals are checked too. compare passes every clean lift, then fails each planted
             defect on a copy.
  real       the three packages lifted from `--tree` (the flake's source, or this checkout) with
             `--dry-run`, and compared: the map is total, and compare has no finding.

They stay with core, which keeps the history and the map they read; bump.py and overrides.py go
to the SDK with their own self-test, bump_selftest.py (planning, 2026-11-27, on Fable's review §5).

Exits 1 with one line per failed case.
"""

import argparse
import os
import shutil
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.normpath(os.path.join(HERE, "..", ".."))
OWNER = "dlipi" + "car"  # lint-packaging's account, assembled as its own is
SDK_URL = f"https://github.com/{OWNER}/logos-sdk-nim"
CORE_URL = f"https://github.com/{OWNER}/logos-core-nim"
GIT_ENV = {
    "GIT_CONFIG_NOSYSTEM": "1",
    "GIT_CONFIG_GLOBAL": os.devnull,
    "GIT_AUTHOR_NAME": "selftest",
    "GIT_AUTHOR_EMAIL": "selftest@invalid",
    "GIT_COMMITTER_NAME": "selftest",
    "GIT_COMMITTER_EMAIL": "selftest@invalid",
}

FAILED = []
VERBOSE = False


def check(name, ok, detail=""):
    if not ok:
        FAILED.append(f"{name}: {detail}" if detail else name)
    if VERBOSE or not ok:
        print(f"  {'ok  ' if ok else 'FAIL'} {name}" + (f": {detail}" if detail and not ok else ""))


def env():
    e = dict(os.environ)
    e.update(GIT_ENV)
    return e


def git(repo, *args):
    r = subprocess.run(["git", "-C", repo, *args], env=env(), capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit(f"selftest: git {' '.join(args)} in {repo}: {r.stderr.strip()}")
    return r.stdout.strip()


def tool(name, *args, extra_env=None):
    e = env()
    e.update(extra_env or {})
    r = subprocess.run([sys.executable, "-I", os.path.join(HERE, name), *args], env=e, capture_output=True, text=True)
    return r.returncode, r.stdout + r.stderr


def plant(root, files):
    for path, content in files.items():
        full = os.path.join(root, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        if isinstance(content, tuple) and content[0] == "link":
            if os.path.lexists(full):
                os.remove(full)
            os.symlink(content[1], full)
            continue
        mode = 0o644
        if isinstance(content, tuple):
            mode, content = content
        data = content if isinstance(content, bytes) else content.encode()
        with open(full, "wb") as fh:
            fh.write(data)
        os.chmod(full, mode)


def read(path):
    with open(path, encoding="utf-8") as fh:
        return fh.read()


def edit(path, old, new):
    text = read(path)
    if old not in text:
        raise SystemExit(f"selftest: {path} has no {old!r} to plant a defect in")
    with open(path, "w", encoding="utf-8") as fh:
        fh.write(text.replace(old, new, 1))


# -- the synthetic monorepo ---------------------------------------------------------------------------

CONFIG = """\
# begin Nimble config (version 2)
when withDir(thisDir(), system.fileExists("nimble.paths")):
  include "nimble.paths"
# end Nimble config

# The search paths.
switch("path", thisDir() & "/src")
switch("path", thisDir() & "/sdk/src")
switch("hint", "XDeclaredButNotUsed:off")
"""

FLAKE = """\
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/0000000000000000000000000000000000000001";
    nixpkgs-nph.url = "github:NixOS/nixpkgs/0000000000000000000000000000000000000002";
    logos-lips = {
      url = "git+https://example.invalid/logos-lips?rev=0000000000000000000000000000000000000003";
      flake = false;
    };
  };
  outputs = { self, ... }: { };
}
"""

MAP = """\
[shared]
files = [".gitignore", "config.nims", "LICENSE"]

[sdk]
take = ["sdk/", "spec/mirrors.toml", "spec/pins.toml"]
drop = ["sdk/internal/"]

[core]
take = ["src/", "tests/", "docs/", "logos_core.nimble", "flake.nix", "tools/", "sdk/internal/", "spec/mirrors.toml", "spec/pins.toml"]

[daemon]
take = ["daemon/"]
@PENDING@
[[selflocating]]
file = "sdk/tests/support/where.nim"
text = "const here* = currentSourcePath().parentDir"
verdict = "sound"
reason = "its own directory, which moves with it"

[sdk.lift]
repository = "logos-sdk-nim"
package = "logos_sdk"
bases = []
install_added = ["spec/"]
search = [""]
message = "tools/extract/templates/import-commit.txt"
generated = [{ path = "flake.nix", template = "tools/extract/templates/sdk.flake.nix" }]
root = [
  { path = ".gitignore", by = "lift" },
  { path = "LICENSE", by = "lift" },
  { path = "config.nims", by = "lift" },
  { path = "flake.nix", by = "lift" },
  { path = "logos_sdk.nimble", by = "lift" },
  { path = "logos_sdk.nim", by = "lift" },
  { path = "lcn_gen.nim", by = "lift" },
  { path = "GUIDE.md", by = "lift" },
  { path = "nimble.lock", by = "nimble lock, offline" },
]

[[sdk.lift.place]]
from = "sdk/src/"
to = ""

[[sdk.lift.place]]
from = "sdk/"
to = ""

[[sdk.lift.edit]]
file = "config.nims"
old = '''
switch("path", thisDir() & "/src")
switch("path", thisDir() & "/sdk/src")
'''
new = '''
switch("path", thisDir())
'''

[[sdk.lift.edit]]
file = "sdk/logos_sdk.nimble"
old = '''
srcDir = "src"
installExt = @["nim", "c", "h"]
'''
new = '''
installDirs = @["logos_sdk", "spec"]
installFiles = @["logos_sdk.nim", "lcn_gen.nim"]
'''

[core.lift]
repository = "logos-core-nim"
package = "logos_core"
bases = ["sdk"]
search = ["src"]
message = "tools/extract/templates/core-commit.txt"
root = [
  { path = ".gitignore", by = "lift" },
  { path = "LICENSE", by = "lift" },
  { path = "config.nims", by = "lift" },
  { path = "flake.nix", by = "lift" },
  { path = "logos_core.nimble", by = "lift" },
  { path = "nimble.lock", by = "tools/extract/bump.py" },
]
generated = [{ path = "flake.nix", template = "tools/extract/templates/core.flake.nix", replace = true }]

[[core.lift.edit]]
file = "config.nims"
old = '''
switch("path", thisDir() & "/sdk/src")
'''
new = ""

[[core.lift.edit]]
file = "logos_core.nimble"
old = '''
requires "chronos == 4.4.1"
'''
new = '''
requires "chronos == 4.4.1"
requires "@SDK_URL@ >= 0.1.0 & < 0.2.0"
'''

[daemon.lift]
repository = "logosd-nim"
package = "logos_daemon"
bases = ["sdk", "core"]
search = [""]
message = "tools/extract/templates/import-commit.txt"
generated = [{ path = "flake.nix", template = "tools/extract/templates/daemon.flake.nix" }]
root = [
  { path = ".gitignore", by = "lift" },
  { path = "LICENSE", by = "lift" },
  { path = "config.nims", by = "lift" },
  { path = "flake.nix", by = "lift" },
  { path = "logos_daemon.nimble", by = "lift" },
  { path = "logosd.nim", by = "lift" },
  { path = "README.md", by = "overlay" },
  { path = "nimble.lock", by = "nimble lock, offline" },
]
overlay = "tools/restructure/overlay/daemon"

[[daemon.lift.place]]
from = "daemon/src/"
to = ""

[[daemon.lift.place]]
from = "daemon/"
to = ""

[[daemon.lift.edit]]
file = "config.nims"
old = '''
switch("path", thisDir() & "/src")
switch("path", thisDir() & "/sdk/src")
'''
new = '''
switch("path", thisDir())
'''

[[daemon.lift.edit]]
file = "daemon/logos_daemon.nimble"
old = '''
srcDir = "src"
installExt = @["nim"]
'''
new = '''
installDirs = @["logos_daemon"]
installFiles = @["logosd.nim"]
'''

[[daemon.lift.edit]]
file = "daemon/logos_daemon.nimble"
old = '''
requires "nim >= 2.2.14 & < 2.3.0"
'''
new = '''
requires "nim >= 2.2.14 & < 2.3.0"
requires "@SDK_URL@ >= 0.1.0 & < 0.2.0"
requires "@CORE_URL@ >= 0.1.0 & < 0.2.0"
'''
"""

PENDING = """
[[pending]]
file = "tests/support/probe.nim"
package = "sdk"
to = "sdk/tests/support/probe.nim"
step = "X0.8"
"""

TEST_A = """\
## Tests for sdk/src/logos_sdk/a.nim and the data in sdk/tests/data/.
import std/os
import logos_sdk/a
import ../src/logos_sdk/b
import ../src/logos_sdk/[a, b]
from ../src/logos_sdk/b import cText
include ./support/inc
{.compile: "../src/logos_sdk/c.c".}
const guide = staticRead("../docs/GUIDE.md")
let data = "sdk/tests/data"
let gen = "sdk" / "src" / "lcn_gen.nim"
let rel = "../src/logos_sdk/h.h"
let notAPath = "daemon/daemon_config.cddl"
let nimble = readFile("sdk/logos_sdk.nimble")
"""


def monorepo(root):
    """The synthetic monorepo: commit 1 with a pending place, commit 2 after its step."""
    folder = os.path.join(HERE, "templates")
    templates = {f"tools/extract/templates/{n}": read(os.path.join(folder, n)) for n in os.listdir(folder)}
    files = {
        ".gitignore": "nimbledeps/\n",
        "LICENSE": "MIT\n",
        "config.nims": CONFIG,
        "flake.nix": FLAKE,
        "tools/restructure/liftmap.toml": MAP.replace("@PENDING@", PENDING),
        **templates,
        "spec/mirrors.toml": (
            "# Mirrors; read through sdk/src/logos_sdk/a.nim.\n\n"
            '[[mirror]]\nout = "A/x.cddl"\npackage = "sdk"\n\n'
            '[[mirror]]\nout = "B/y.cddl"\npackage = "core"\n'
        ),
        "spec/mirrors/A/x.cddl": "x = uint\n",
        "spec/mirrors/B/y.cddl": "y = tstr\n",
        "spec/pins.toml": (
            "# Pins.\n\n"
            '[p1]\npackage = "sdk"\nvalue = "a"\n\n'
            '[p2]\npackage = "core"\nvalue = "b"\n\n'
            '[p3]\npackage = "sdk"\nvalue = "c"\n'
        ),
        "sdk/logos_sdk.nimble": (
            'version = "0.1.0"\nsrcDir = "src"\ninstallExt = @["nim", "c", "h"]\nbin = @["lcn_gen"]\n\n'
            'requires "nim >= 2.2.14 & < 2.3.0"\n'
        ),
        "sdk/src/logos_sdk.nim": "import logos_sdk/a\nexport a\n",
        "sdk/src/lcn_gen.nim": "## The generator (sdk/src/lcn_gen.nim).\nimport logos_sdk/b\n",
        "sdk/src/logos_sdk/a.nim": "## a: see sdk/docs/GUIDE.md.\nproc a*(): int = 1\n",
        "sdk/src/logos_sdk/b.nim": 'import ./a\n{.compile: "c.c".}\nconst cText* = staticRead("c.c")\nproc b*(): int = a() + 1\n',
        "sdk/src/logos_sdk/c.c": '#include "h.h"\nint c(void) { return 3; }\n',
        "sdk/src/logos_sdk/h.h": "/* h.h, cited as sdk/src/logos_sdk/h.h */\nint c(void);\n",
        "sdk/tests/test_a.nim": TEST_A,
        "sdk/tests/support/inc.nim": 'discard "included"\n',
        "sdk/tests/support/where.nim": "import std/os\nconst here* = currentSourcePath().parentDir\n",
        "sdk/tests/data/v.json": '{"v": 1}\n',
        "sdk/tests/vectors/blob.bin": b"\x00\x01binary\xff",
        "sdk/tests/kit/h.c": '#include "../../src/logos_sdk/h.h"\n',
        "sdk/docs/GUIDE.md": (
            "# Guide\n\nSee [a](../src/logos_sdk/a.nim) and sdk/tests/test_a.nim; the tool is sdk/src/lcn_gen.nim.\n"
            "The proc is at sdk/src/logos_sdk/a.nim:2.\n"
            "Not a path: sdk/src/logos_sdk/nothere.nim. The directory sdk/ and the word sdk; the sources in sdk/src/.\n"
            "Online: https://example.org/tree/master/sdk/src/logos_sdk/a.nim, and [decisions](../../docs/DECISIONS.md).\n"
        ),
        "sdk/tests/test_flags.nim": '{.passC: "-Isdk/src/logos_sdk".}\nconst parts = "sdk" & "/src"\n',
        "sdk/conformance/claims.toml": 'reason = "tested in sdk/tests/test_a.nim"\n',
        "sdk/tools/run.sh": (0o755, "#!/bin/sh\nexec nim r sdk/src/lcn_gen.nim\n"),
        "sdk/GUIDE.md": ("link", "docs/GUIDE.md"),
        "sdk/internal/x.nim": "discard\n",
        "logos_core.nimble": (
            'version = "0.1.0"\nsrcDir = "src"\ninstallExt = @["nim"]\n\n'
            'requires "nim >= 2.2.14 & < 2.3.0"\nrequires "chronos == 4.4.1"\n'
        ),
        "src/logos_core.nim": "import logos_core/x\n",
        "src/logos_core/x.nim": "import logos_sdk/a\n## Uses sdk/src/logos_sdk/a.nim.\n",
        "tests/test_x.nim": "import ../src/logos_core/x\nconst unmoved = currentSourcePath()\n",
        "tests/support/probe.nim": "discard\n",
        "docs/DECISIONS.md": "# Decisions\n\nG1: sdk/src/logos_sdk/a.nim and daemon/src/logos_daemon/d.nim.\n",
        "daemon/logos_daemon.nimble": (
            'version = "0.1.0"\nsrcDir = "src"\ninstallExt = @["nim"]\nbin = @["logosd"]\n\n'
            'requires "nim >= 2.2.14 & < 2.3.0"\n'
        ),
        "daemon/src/logosd.nim": "import logos_daemon/d\n",
        "daemon/src/logos_daemon/d.nim": "import logos_core/x\n## See daemon/docs/D.md.\n",
        "daemon/tests/test_d.nim": 'import ../src/logos_daemon/d\nlet p = "daemon/src/logosd.nim"\n',
        "daemon/docs/D.md": "# D\n\nThe daemon is daemon/src/logosd.nim; tests in daemon/tests/.\n",
        "tools/restructure/overlay/daemon/README.md": "# logosd-nim\n",
    }
    os.makedirs(root)
    git(root, "init", "-q", "-b", "master")
    plant(root, files)
    git(root, "add", "-A")
    git(root, "commit", "-q", "-m", "commit 1: a pending place")
    c1 = git(root, "rev-parse", "HEAD")
    git(root, "mv", "tests/support/probe.nim", "sdk/tests/support/probe.nim")
    plant(root, {"tools/restructure/liftmap.toml": MAP.replace("@PENDING@", "")})
    git(root, "add", "-A")
    git(root, "commit", "-q", "-m", "commit 2: the pending place's step")
    return c1, git(root, "rev-parse", "HEAD")


def lifted_has(name, base, path, wants=(), lacks=()):
    full = os.path.join(base, path)
    if not os.path.lexists(full):
        check(f"{name}: {path} lifted", False, "missing")
        return
    text = read(full) if not os.path.islink(full) else os.readlink(full)
    for w in wants:
        check(f"{name}: {path} has {w!r}", w in text)
    for w in lacks:
        check(f"{name}: {path} lacks {w!r}", w not in text)


def synthetic(tmp):
    print("synthetic monorepo")
    repo = os.path.join(tmp, "mono")
    c1, c2 = monorepo(repo)
    out = os.path.join(tmp, "out")
    os.makedirs(out)
    L = lambda n: os.path.join(out, n)  # noqa: E731

    # -- lift's refusals
    rc, log = tool("lift.py", "sdk", c1, L("p"), "--src", repo)
    check("lift refuses a pending place", rc == 2 and "pending" in log, log.strip())
    rc, log = tool("lift.py", "sdk", c1, L("p-dry"), "--src", repo, "--dry-run")
    check("lift --dry-run places a pending file as its step will", rc == 0 and os.path.exists(L("p-dry/tests/support/probe.nim")), log.strip())
    rc, log = tool("lift.py", "core", c1, L("p-core"), "--src", repo, "--dry-run")
    check("core's dry run leaves the pending file to the SDK", rc == 0 and not os.path.exists(L("p-core/tests/support/probe.nim")), log.strip())
    os.makedirs(L("full"))
    plant(L("full"), {"x": "x"})
    rc, log = tool("lift.py", "sdk", c2, L("full"), "--src", repo)
    check("lift refuses an out that is not empty", rc == 2 and "not an empty directory" in log, log.strip())
    rc, log = tool("lift.py", "sdk", c2, os.path.join(repo, "lifted"), "--src", repo)
    check("lift refuses an out under a checkout", rc == 2 and "sits under" in log, log.strip())
    bad_maps = {
        "an unassigned file": ("[daemon]\ntake = [\"daemon/\"]\n", "[daemon]\ntake = [\"daemon/src/\", \"daemon/tests/\", \"daemon/logos_daemon.nimble\"]\n", "no package takes"),
        "a file taken twice": ("[daemon]\ntake = [\"daemon/\"]\n", "[daemon]\ntake = [\"daemon/\", \"src/logos_core.nim\"]\n", "taken by two packages"),
        "an edit whose text is not there": ("installExt = @[\"nim\", \"c\", \"h\"]\n'''", "installExt = @[\"nim\", \"c\"]\n'''", "occurs 0 times"),
    }
    for case, (old, new, says) in bad_maps.items():
        path = os.path.join(tmp, "map-" + case.replace(" ", "-") + ".toml")
        text = MAP.replace("@PENDING@", "")
        assert old in text, case
        with open(path, "w") as fh:
            fh.write(text.replace(old, new, 1))
        rc, log = tool("lift.py", "sdk", c2, L("m-" + case.replace(" ", "-")), "--src", repo, "--map", path)
        check(f"lift refuses {case}", rc == 2 and says in log, log.strip())

    # -- self-locating sites (Fable's review §1): a moved file's site needs a reviewed entry;
    #    core's tests/test_x.nim does not move, so its site needs none
    site = 'file = "sdk/tests/support/where.nim"\ntext = "const here* = currentSourcePath().parentDir"\nverdict = "sound"\n'
    stale = '\n[[selflocating]]\nfile = "sdk/src/logos_sdk/a.nim"\ntext = "const gone = currentSourcePath()"\nverdict = "sound"\nreason = "x"\n'
    site_maps = {
        "unlisted": MAP.replace("@PENDING@", "").replace("[[selflocating]]\n" + site + 'reason = "its own directory, which moves with it"\n', ""),
        "unsound": MAP.replace("@PENDING@", "").replace(site, site.replace('"sound"', '"unsound"\nstep = "X0.8"')),
        "stale": MAP.replace("@PENDING@", stale),
        "unsound-no-step": MAP.replace("@PENDING@", "").replace(site, site.replace('"sound"', '"unsound"')),
    }
    for case, text in site_maps.items():
        assert text != MAP.replace("@PENDING@", ""), case
        with open(os.path.join(tmp, f"map-site-{case}.toml"), "w") as fh:
            fh.write(text)
    M = lambda case: os.path.join(tmp, f"map-site-{case}.toml")  # noqa: E731
    where = "sdk/tests/support/where.nim:2"
    rc, log = tool("lift.py", "sdk", c2, L("s-unlisted"), "--src", repo, "--map", M("unlisted"))
    check("lift refuses an unlisted self-locating site", rc == 2 and f"unlisted {where}" in log, log.strip())
    rc, log = tool("lift.py", "sdk", c2, L("s-unlisted-dry"), "--src", repo, "--map", M("unlisted"), "--dry-run")
    check("lift --dry-run warns of an unlisted site", rc == 0 and f"{where}: a self-locating site no" in log, log.strip())
    rc, log = tool("compare.py", "sdk", c2, L("s-unlisted-dry"), "--src", repo, "--map", M("unlisted"), "--dry-run")
    check("compare fails an unlisted site", rc == 1 and ": self-locating:" in log and "no [[selflocating]] entry" in log, log.strip()[-400:])
    rc, log = tool("lift.py", "sdk", c2, L("s-unsound"), "--src", repo, "--map", M("unsound"))
    check("lift refuses an unsound site", rc == 2 and f"unsound {where} (X0.8)" in log, log.strip())
    rc, log = tool("lift.py", "sdk", c2, L("s-unsound-dry"), "--src", repo, "--map", M("unsound"), "--dry-run")
    check("lift --dry-run warns of an unsound site", rc == 0 and f"{where} (X0.8): an unsound" in log, log.strip())
    rc, log = tool("compare.py", "sdk", c2, L("s-unsound-dry"), "--src", repo, "--map", M("unsound"))
    check("compare fails an unsound site", rc == 1 and "unsound until X0.8" in log, log.strip()[-400:])
    rc, log = tool("compare.py", "sdk", c2, L("s-unsound-dry"), "--src", repo, "--map", M("unsound"), "--dry-run")
    check("compare --dry-run notes an unsound site", rc == 0 and "1 self-locating" in log, log.strip()[-400:])
    rc, log = tool("lift.py", "sdk", c2, L("s-stale"), "--src", repo, "--map", M("stale"))
    check("lift warns of a stale [[selflocating]] entry", rc == 0 and "matches no site" in log, log.strip())
    rc, log = tool("compare.py", "sdk", c2, L("s-stale"), "--src", repo, "--map", M("stale"))
    check("compare fails a stale [[selflocating]] entry", rc == 1 and "matches no site" in log, log.strip()[-400:])
    rc, log = tool("lift.py", "sdk", c2, L("s-nostep"), "--src", repo, "--map", M("unsound-no-step"))
    check("the map refuses an unsound entry without its step", rc == 2 and "names the step" in log, log.strip())

    # -- the clean lifts, from a commit
    lifts = {"sdk": [], "core": [], "core1": ["--keep-daemon"], "daemon": []}
    logs = {}
    for name, flags in lifts.items():
        package = "core" if name == "core1" else name
        rc, logs[name] = tool("lift.py", package, c2, L(name), "--src", repo, "--message", L(name + ".msg"), *flags)
        check(f"lift {name}", rc == 0, logs[name].strip())
    sdk, core, core1, daemon = L("sdk"), L("core"), L("core1"), L("daemon")
    lifted_has("sdk", sdk, "tests/test_a.nim", wants=[
        "## Tests for logos_sdk/a.nim and the data in tests/data/.",
        "import logos_sdk/a\n",
        "import ../logos_sdk/b\n",
        "import ../logos_sdk/[a, b]\n",
        "from ../logos_sdk/b import cText\n",
        "include ./support/inc\n",
        '{.compile: "../logos_sdk/c.c".}',
        'staticRead("../docs/GUIDE.md")',
        'let data = "tests/data"',
        'let gen = "lcn_gen.nim"',
        'let rel = "../logos_sdk/h.h"',
        'let notAPath = "daemon/daemon_config.cddl"',
        'readFile("logos_sdk.nimble")',
    ])
    lifted_has("sdk", sdk, "logos_sdk/b.nim", wants=['import ./a\n{.compile: "c.c".}'])
    lifted_has("sdk", sdk, "logos_sdk/h.h", wants=["cited as logos_sdk/h.h"])
    lifted_has("sdk", sdk, "tests/kit/h.c", wants=['#include "../../logos_sdk/h.h"'])
    lifted_has("sdk", sdk, "docs/GUIDE.md", wants=["[a](../logos_sdk/a.nim)", " tests/test_a.nim;", "tool is lcn_gen.nim."])
    lifted_has("sdk", sdk, "conformance/claims.toml", wants=['"tested in tests/test_a.nim"'])
    lifted_has("sdk", sdk, "lcn_gen.nim", wants=["(lcn_gen.nim)"])
    lifted_has("sdk", sdk, "config.nims", wants=['switch("path", thisDir())\n', 'include "nimble.paths"'], lacks=["/src"])
    lifted_has("sdk", sdk, "logos_sdk.nimble", wants=['installDirs = @["logos_sdk", "spec"]'], lacks=["srcDir"])
    lifted_has("sdk", sdk, "spec/mirrors.toml", wants=["read through logos_sdk/a.nim", "A/x.cddl"], lacks=["B/y.cddl"])
    lifted_has("sdk", sdk, "spec/pins.toml", wants=["[p1]", "[p3]"], lacks=["[p2]"])
    lifted_has("sdk", sdk, "flake.nix", wants=["0000000000000000000000000000000000000002", "nimble = \"logos_sdk.nimble\""], lacks=["@"])
    lifted_has("sdk", sdk, "tools/run.sh", wants=["sdk/src/lcn_gen.nim"])
    lifted_has("sdk", sdk, "GUIDE.md", wants=["docs/GUIDE.md"])
    check("sdk: tools/run.sh keeps its mode", os.access(os.path.join(sdk, "tools/run.sh"), os.X_OK))
    check("sdk: GUIDE.md is still a link", os.path.islink(os.path.join(sdk, "GUIDE.md")))
    check("sdk: the binary file is copied", open(os.path.join(sdk, "tests/vectors/blob.bin"), "rb").read() == b"\x00\x01binary\xff")
    check("sdk: spec/mirrors holds its mirrors only", os.path.exists(os.path.join(sdk, "spec/mirrors/A/x.cddl")) and not os.path.exists(os.path.join(sdk, "spec/mirrors/B")))
    check("sdk: drop over take", not os.path.exists(os.path.join(sdk, "internal/x.nim")) and os.path.exists(os.path.join(core, "sdk/internal/x.nim")))
    check("sdk: the moved probe", os.path.exists(os.path.join(sdk, "tests/support/probe.nim")))
    for name, base in (("sdk", sdk), ("core", core), ("daemon", daemon)):
        check(f"{name}: shared files copied", all(os.path.exists(os.path.join(base, p)) for p in (".gitignore", "LICENSE", "config.nims")))
    # Fable's review §3, change 6: what the citation rule leaves, and what no rule can see
    lifted_has("sdk", sdk, "docs/GUIDE.md", wants=[
        "The proc is at logos_sdk/a.nim:2.",
        "Not a path: sdk/src/logos_sdk/nothere.nim. The directory sdk/ and the word sdk; the sources in sdk/src/.",
        "https://example.org/tree/master/sdk/src/logos_sdk/a.nim,",
        "[decisions](../../docs/DECISIONS.md)",
    ])
    check("lift leaves and reports a token naming a directory it puts at the root", "`sdk/src/` names a directory the lift puts at the root: left" in logs["sdk"], logs["sdk"].strip())
    check("lift leaves the bare directory name in prose unreported", "`sdk/`" not in logs["sdk"], logs["sdk"].strip())
    lifted_has("sdk", sdk, "tests/test_flags.nim", wants=['"-Isdk/src/logos_sdk"', '"sdk" & "/src"'])
    lifted_has("core", core, "src/logos_core/x.nim", wants=["## Uses sdk/src/logos_sdk/a.nim."])
    lifted_has("core", core, "logos_core.nimble", wants=[f'requires "{SDK_URL} >= 0.1.0 & < 0.2.0"', 'srcDir = "src"'])
    lifted_has("core", core, "config.nims", wants=['thisDir() & "/src")'], lacks=["/sdk/src"])
    lifted_has("core", core, "flake.nix", wants=[f"github:{OWNER}/logos-sdk-nim", 'nimble = "logos_core.nimble"'])
    lifted_has("core", core, "spec/pins.toml", wants=["[p2]"], lacks=["[p1]", "[p3]"])
    lifted_has("core", core, "docs/DECISIONS.md", wants=["sdk/src/logos_sdk/a.nim and daemon/src/logos_daemon/d.nim"])
    check("core: no daemon file", not os.path.exists(os.path.join(core, "daemon")))
    lifted_has("core1", core1, "daemon/src/logosd.nim", wants=["import logos_daemon/d"])
    lifted_has("core1", core1, "daemon/tests/test_d.nim", wants=["import ../src/logos_daemon/d", '"daemon/src/logosd.nim"'])
    lifted_has("core1", core1, "config.nims", lacks=["/sdk/src"])
    lifted_has("daemon", daemon, "tests/test_d.nim", wants=["import ../logos_daemon/d\n", 'let p = "logosd.nim"'])
    lifted_has("daemon", daemon, "docs/D.md", wants=["The daemon is logosd.nim; tests in tests/."])
    lifted_has("daemon", daemon, "logos_daemon.nimble", wants=[f'requires "{SDK_URL} >=', f'requires "{CORE_URL} >=', 'installFiles = @["logosd.nim"]'])
    lifted_has("daemon", daemon, "flake.nix", wants=[f"github:{OWNER}/logos-core-nim", 'tools = "tools"'])
    lifted_has("sdk", out, "sdk.msg", wants=[f"Import logos_sdk from logos-core-nim {c2[:12]}\n", c2])
    check("sdk.msg quotes the source commit's subject", "(\"commit 2: the pending place's step\")" in " ".join(read(L("sdk.msg")).split()))
    lifted_has("core1", out, "core1.msg", wants=["Lift the SDK out of logos-core-nim", "Commit 1 of 2"])
    lifted_has("core", out, "core.msg", wants=["Lift the daemon out of logos-core-nim", "Commit 2 of 2"])

    # -- compare passes each clean lift
    for name, flags in lifts.items():
        package = "core" if name == "core1" else name
        rc, log = tool("compare.py", package, c2, L(name), "--src", repo, *flags)
        check(f"compare {name}: clean", rc == 0 and " 0 findings" in log, log.strip())
    rc, log = tool("compare.py", "sdk", c1, L("p-dry"), "--src", repo, "--dry-run")
    check("compare a dry run's lift", rc == 0, log.strip())
    rc, log = tool("compare.py", "sdk", c2, sdk, "--src", repo, "--tsv", L("sdk.tsv"))
    rows = [line.split("\t") for line in read(L("sdk.tsv")).splitlines()[1:]]
    noted = lambda path, kind: [r[2] for r in rows if r[0] == path and r[1] == "note " + kind]  # noqa: E731
    check("compare reports a link to another package's document", any("docs/DECISIONS.md" in d for d in noted("docs/GUIDE.md", "foreign")), str(rows))
    check("compare reports a moved path after a compiler flag", any("-Isdk/src/logos_sdk" in d for d in noted("tests/test_flags.nim", "embedded")), str(rows))
    check(
        "compare cannot see a path built from parts that are not adjacent (documented; the rehearsal's build catches it)",
        [r[1] for r in rows if r[0] == "tests/test_flags.nim"] == ["note embedded", "same"],
        str([r for r in rows if r[0] == "tests/test_flags.nim"]),
    )
    check("compare leaves a URL's path alone", not [r for r in rows if r[0] == "docs/GUIDE.md" and "example.org" in r[2]], str(rows))

    # -- compare fails each planted defect
    defects = {
        "a missing file": ("sdk", lambda d: os.remove(f"{d}/logos_sdk/a.nim"), "missing"),
        "an extra file": ("sdk", lambda d: plant(d, {"stray.nim": "discard\n"}), "extra"),
        "a changed mode": ("sdk", lambda d: os.chmod(f"{d}/logos_sdk/a.nim", 0o755), "mode"),
        "one word changed outside a path": ("sdk", lambda d: edit(f"{d}/logos_sdk/a.nim", "## a: see", "## a: read"), "path"),
        "a token naming another file": ("sdk", lambda d: edit(f"{d}/tests/test_a.nim", '"tests/data"', '"tests/kit"'), "path"),
        "an import naming another module": ("sdk", lambda d: edit(f"{d}/tests/test_a.nim", "import ../logos_sdk/b\n", "import ../logos_sdk/a\n"), "path"),
        "a path left as it was": ("sdk", lambda d: edit(f"{d}/conformance/claims.toml", "tested in tests/test_a.nim", "tested in sdk/tests/test_a.nim"), "stale"),
        "a C include naming another file": ("sdk", lambda d: edit(f"{d}/tests/kit/h.c", "logos_sdk/h.h", "logos_sdk/c.c"), "path"),
        "a dropped mirror entry": ("sdk", lambda d: edit(f"{d}/spec/mirrors.toml", '[[mirror]]\nout = "A/x.cddl"\npackage = "sdk"\n', ""), "split"),
        "a pin of the wrong package": ("sdk", lambda d: edit(f"{d}/spec/pins.toml", '[p3]\npackage = "sdk"', '[p3]\npackage = "core"'), "split"),
        "a mirror's bytes": ("sdk", lambda d: edit(f"{d}/spec/mirrors/A/x.cddl", "uint", "int"), "changed"),
        "an install list one file short": ("sdk", lambda d: edit(f"{d}/logos_sdk.nimble", '"logos_sdk.nim", "lcn_gen.nim"', '"logos_sdk.nim"'), "nimble"),
        "a requirement out of the map's bases": ("core", lambda d: edit(f"{d}/logos_core.nimble", f'requires "{SDK_URL} >= 0.1.0 & < 0.2.0"\n', ""), "nimble"),
        "a base's range": ("daemon", lambda d: edit(f"{d}/logos_daemon.nimble", f"{CORE_URL} >= 0.1.0 & < 0.2.0", f"{CORE_URL} >= 0.1.0 & < 0.3.0"), "nimble"),
        "a search path": ("daemon", lambda d: edit(f"{d}/config.nims", 'switch("path", thisDir())', 'switch("path", thisDir() & "/logos_daemon")'), "config"),
        "a broken template": ("sdk", lambda d: edit(f"{d}/flake.nix", "inputs", "input"), "generated"),
        "a template's value": ("core", lambda d: edit(f"{d}/flake.nix", f"github:{OWNER}/logos-sdk-nim", f"github:{OWNER}/logos-sdk-nim2"), "generated"),
        "a binary file's bytes": ("sdk", lambda d: open(f"{d}/tests/vectors/blob.bin", "ab").write(b"\x00"), "changed"),
        "a kept daemon file": ("core1", lambda d: edit(f"{d}/daemon/src/logosd.nim", "import logos_daemon/d", "import ./logos_daemon/d"), "changed"),
        "a line number beside a path": ("sdk", lambda d: edit(f"{d}/docs/GUIDE.md", "logos_sdk/a.nim:2.", "logos_sdk/a.nim:3."), "path"),
    }
    for case, (name, plant_defect, kind) in defects.items():
        d = L("defect-" + case.replace(" ", "-").replace("'", ""))
        shutil.copytree(L(name), d, symlinks=True)
        plant_defect(d)
        package = "core" if name == "core1" else name
        rc, log = tool("compare.py", package, c2, d, "--src", repo, *lifts[name])
        check(f"compare fails {case}", rc == 1 and f": {kind}:" in log, log.strip()[-400:])
    readings(tmp, repo, c2, L)
    roots(tmp, repo, c2, L)
    commits(tmp, repo, c2, L)
    exemptions(tmp, repo, c2, L)
    return repo, c2, out


def roots(tmp, repo, c2, L):
    """Fable's review §6.1: each root file and who writes it."""
    base = MAP.replace("@PENDING@", "")
    sdk_list = '  { path = "GUIDE.md", by = "lift" },\n'
    cases = {
        "an overlay file the overlay lacks": (base.replace(sdk_list, sdk_list + '  { path = "NOTES.md", by = "overlay" },\n'), 1, "the overlay writes it (X0.9's rest): absent"),
        "a root file the list does not name": (base.replace('  { path = "LICENSE", by = "lift" },\n', "", 1), 1, "LICENSE: root: a root file the map's `root` list does not name"),
        "a `lift` root file nothing gives": (base.replace(sdk_list, sdk_list + '  { path = "MISSING.md", by = "lift" },\n'), 1, "nothing the lift reads gives it"),
        "a package with no root list": (base.replace(sdk_list, "").replace("root = [\n", "rooted = [\n", 1), 2, "no `root` list"),
    }
    for case, (text, want, says) in cases.items():
        path = os.path.join(tmp, "map-root-" + case.replace(" ", "-").replace("`", "") + ".toml")
        assert text != base, case
        with open(path, "w") as fh:
            fh.write(text)
        rc, log = tool("compare.py", "sdk", c2, L("sdk"), "--src", repo, "--map", path)
        check(f"compare fails {case}" if want == 1 else f"the map refuses {case}", rc == want and says in log, log.strip()[-500:])
    rc, log = tool("compare.py", "sdk", c2, L("sdk"), "--src", repo, "--map", os.path.join(tmp, "map-root-an-overlay-file-the-overlay-lacks.toml"), "--dry-run")
    check("... a note in a dry run", rc == 0 and "1 root" in log, log.strip()[-500:])
    rc, log = tool("compare.py", "daemon", c2, L("daemon"), "--src", repo, "--tsv", L("daemon.tsv"))
    check("compare: the daemon's README from its overlay", rc == 0 and "README.md\toverlay\t" in read(L("daemon.tsv")), log.strip()[-500:])
    msg = read(L("sdk.msg"))
    flat = " ".join(msg.split())
    check("the message names the tool's commit", "tools/extract/lift.py (tools/extract at " in flat or "tools/extract/lift.py (run from " in flat, msg)
    check("the message names what the commit holds beyond the lift", "Beyond lift.py's output, the commit holds nimble.lock, written by nimble lock, offline." in " ".join(msg.split()), msg)


def exemptions(tmp, repo, c2, L):
    """Planning's rulings on Fable's review (2026-11-27): a climb to `src` refused until listed
    (§1); the re-pin's records in the monorepo's form (X0.7); the daemon without the shared Windows
    script; core's commit 1 with its own overlay; and a CDDL document, lcn-gen's output and a Markdown
    ```cddl block copied as they are (the rehearsal's findings: a document's bytes are a contract's,
    which the kits embed and the documentation shows)."""
    base = MAP.replace("@PENDING@", "")
    climb_line = 'const srcDir* = currentSourcePath().parentDir.parentDir.parentDir / "src"'
    form_map = base.replace(
        'message = "tools/extract/templates/core-commit.txt"\n',
        'message = "tools/extract/templates/core-commit.txt"\nmonorepo_form = ["docs/repin.toml"]\n',
        1,
    )
    v = variant(repo, c2, {
        "sdk/tests/support/climb.nim": "import std/os\n" + climb_line + "\n",
        # climbs from a path constant (planning, after the rehearsal's test_kit_dylib.nim:972): from
        # where.nim's `here` in a moved file and in core's, which stays; and from core's own local
        "sdk/tests/support/up.nim": "import std/os\nimport where\nconst upDir* = here.parentDir.parentDir\n",
        "tests/test_up.nim": (
            "import std/os\nconst mine = currentSourcePath().parentDir\nlet localUp = mine.parentDir\n"
            "let sdkUp = parentDir(here) / \"..\"\n"
        ),
        "docs/repin.toml": '[a]\ntest = "sdk/tests/test_a.nim"\nsite = "daemon/tests/test_d.nim"\n',
        "sdk/tests/kit/k.cddl": "; The kit's contract, beside sdk/src/logos_sdk/a.nim\nk = uint\n",
        # lcn-gen's output embeds the document's bytes; a hand-written file with the same text does not
        "sdk/tests/generated/k_types.nim": (
            "## k_types.nim: generated by lcn-gen. PROVISIONAL (spec 6cac8335).\n"
            'const primaryDocument* = "; The kit\'s contract, beside sdk/src/logos_sdk/a.nim\\x0Ak = uint\\x0A"\n'
        ),
        "sdk/tests/support/kdoc.nim": '## The kit\'s document, as k_types.nim embeds it.\nconst doc* = "beside sdk/src/logos_sdk/a.nim"\n',
        # a Markdown ```cddl block shows the document verbatim; the text around it is rewritten
        "sdk/docs/K.md": (
            "# The kit\n\nIts code is sdk/src/logos_sdk/a.nim.\n\n```cddl k.cddl\n"
            "; The kit's contract, beside sdk/src/logos_sdk/a.nim\nk = uint\n```\n\nAgain: sdk/src/logos_sdk/a.nim.\n"
        ),
        "tools/ci/win.ps1": "# the Windows suites\n",
        "tools/restructure/overlay/core/README.md": "# core\n",
        "tools/restructure/overlay/core1/README.md": "# core, with the daemon still here\n",
        "tools/restructure/liftmap.toml": base,
    }, "the exemptions")
    M = lambda case: os.path.join(tmp, f"map-exempt-{case}.toml")  # noqa: E731

    def write(case, text):
        with open(M(case), "w") as fh:
            fh.write(text)

    climb_entry = (
        '\n[[selflocating]]\nfile = "sdk/tests/support/climb.nim"\ntext = "' + climb_line.replace('"', '\\"')
        + '"\nverdict = "unsound"\nstep = "X0.8"\nreason = "three up and `src`: sdk/src here, nothing at the lifted root"\n'
    )
    up_entries = (
        '\n[[selflocating]]\nfile = "sdk/tests/support/up.nim"\ntext = "const upDir* = here.parentDir.parentDir"'
        '\nverdict = "sound"\nreason = "two up from where.nim\'s directory"\n'
        '\n[[selflocating]]\nfile = "tests/test_up.nim"\ntext = "let sdkUp = parentDir(here) / \\"..\\""'
        '\nverdict = "harmless"\nreason = "the SDK\'s place, installed after the lift"\n'
    )
    with_climb = base.replace("\n[sdk.lift]\n", climb_entry + up_entries + "\n[sdk.lift]\n", 1)
    write("climb", with_climb)
    write("climb-ok", with_climb.replace('verdict = "unsound"\nstep = "X0.8"', 'verdict = "sound"', 1))
    shared = with_climb.replace('files = [".gitignore", "config.nims", "LICENSE"]', 'files = [".gitignore", "config.nims", "LICENSE", "tools/ci/win.ps1"]', 1)
    shared = shared.replace('[daemon]\ntake = ["daemon/"]\n', '[daemon]\ntake = ["daemon/"]\ndrop = ["tools/ci/win.ps1"]\n', 1)
    write("shared", shared)
    overlays = shared.replace(
        'message = "tools/extract/templates/core-commit.txt"\n',
        'message = "tools/extract/templates/core-commit.txt"\noverlay = "tools/restructure/overlay/core"\n'
        'overlay_keep_daemon = "tools/restructure/overlay/core1"\n',
        1,
    ).replace('  { path = "logos_core.nimble", by = "lift" },\n', '  { path = "logos_core.nimble", by = "lift" },\n  { path = "README.md", by = "overlay" },\n', 1)
    write("overlays", overlays)
    form = overlays.replace(
        'message = "tools/extract/templates/core-commit.txt"\n',
        'message = "tools/extract/templates/core-commit.txt"\nmonorepo_form = ["docs/repin.toml"]\n',
        1,
    )
    write("form", form)
    write("form-stale", form.replace('monorepo_form = ["docs/repin.toml"]', 'monorepo_form = ["docs/gone.toml"]'))
    assert form_map != base

    # Fable's §1: a climb followed by `src`, refused until listed
    rc, log = tool("lift.py", "sdk", v, L("x-climb"), "--src", repo)
    check("lift refuses a climb to `src` that no entry lists", rc == 2 and "unlisted sdk/tests/support/climb.nim:2" in log, log.strip()[-400:])
    rc, log = tool("lift.py", "sdk", v, L("x-climb-listed"), "--src", repo, "--map", M("climb"))
    check("... and listed unsound, until its step", rc == 2 and "unsound sdk/tests/support/climb.nim:2 (X0.8)" in log, log.strip()[-400:])
    # a climb from a path constant, refused until listed
    rc, log = tool("lift.py", "sdk", v, L("x-up"), "--src", repo)
    check("lift refuses a climb from a path constant that no entry lists", rc == 2 and "unlisted sdk/tests/support/up.nim:3" in log, log.strip()[-400:])
    rc, log = tool("lift.py", "sdk", v, L("x-up-listed"), "--src", repo, "--map", M("climb-ok"))
    check("... and lifts it listed", rc == 0, log.strip()[-400:])
    rc, log = tool("lift.py", "core", v, L("x-up-core"), "--src", repo)
    check(
        "core's file that stays: a climb from the SDK's constant is refused, one from its own is not",
        rc == 2 and "unlisted tests/test_up.nim:4" in log and "tests/test_up.nim:3" not in log and "tests/test_up.nim:2" not in log,
        log.strip()[-400:],
    )
    rc, log = tool("lift.py", "sdk", v, L("x-sdk"), "--src", repo, "--map", M("form"), "--dry-run")
    check("lift --dry-run of the exemptions", rc == 0, log.strip()[-400:])
    # A CDDL document is copied as it is; its path is a note
    lifted_has("x-sdk", L("x-sdk"), "tests/kit/k.cddl", wants=["beside sdk/src/logos_sdk/a.nim"])
    rc, log = tool("compare.py", "sdk", v, L("x-sdk"), "--src", repo, "--map", M("form"), "--dry-run", "--tsv", L("x-sdk.tsv"))
    rows = [line.split("\t") for line in read(L("x-sdk.tsv")).splitlines()[1:]]
    check("compare: a CDDL document is the same bytes", rc == 0 and ["tests/kit/k.cddl", "same"] in [r[:2] for r in rows], log.strip()[-400:])
    check("... with its moved path a note", any(r[0] == "tests/kit/k.cddl" and r[1] == "note stale-copied" for r in rows), str([r for r in rows if r[0] == "tests/kit/k.cddl"]))
    check("the SDK keeps the shared script", os.path.exists(os.path.join(L("x-sdk"), "tools/ci/win.ps1")))
    d = L("x-cddl")
    shutil.copytree(L("x-sdk"), d, symlinks=True)
    edit(f"{d}/tests/kit/k.cddl", "beside sdk/src/logos_sdk/a.nim", "beside logos_sdk/a.nim")
    rc, log = tool("compare.py", "sdk", v, d, "--src", repo, "--map", M("form"), "--dry-run")
    check("compare fails a CDDL document whose path was respelled", rc == 1 and "k.cddl: changed:" in log, log.strip()[-400:])
    # lcn-gen's output is copied as it is too; a hand-written file's path is rewritten
    lifted_has("x-sdk", L("x-sdk"), "tests/generated/k_types.nim", wants=["beside sdk/src/logos_sdk/a.nim"])
    lifted_has("x-sdk", L("x-sdk"), "tests/support/kdoc.nim", wants=['"beside logos_sdk/a.nim"'], lacks=["sdk/src/"])
    check("compare: lcn-gen's output is the same bytes", ["tests/generated/k_types.nim", "same"] in [r[:2] for r in rows], str([r for r in rows if r[0] == "tests/generated/k_types.nim"]))
    check("... with its moved path a note", any(r[0] == "tests/generated/k_types.nim" and r[1] == "note stale-copied" for r in rows), str([r for r in rows if r[0] == "tests/generated/k_types.nim"]))
    d = L("x-gen")
    shutil.copytree(L("x-sdk"), d, symlinks=True)
    edit(f"{d}/tests/generated/k_types.nim", "beside sdk/src/logos_sdk/a.nim", "beside logos_sdk/a.nim")
    rc, log = tool("compare.py", "sdk", v, d, "--src", repo, "--map", M("form"), "--dry-run")
    check("compare fails lcn-gen's output whose path was respelled", rc == 1 and "k_types.nim: changed:" in log, log.strip()[-400:])
    # a ```cddl block in Markdown is copied as it is; the lines around it are rewritten
    lifted_has("x-sdk", L("x-sdk"), "docs/K.md", wants=["Its code is logos_sdk/a.nim.", "; The kit's contract, beside sdk/src/logos_sdk/a.nim\n", "Again: logos_sdk/a.nim."])
    check("compare: a ```cddl block's path is a note", any(r[0] == "docs/K.md" and r[1] == "note stale-copied" for r in rows), str([r for r in rows if r[0] == "docs/K.md"]))
    check("... and the file has no finding", not any(r[0] == "docs/K.md" and r[1].startswith("FINDING") for r in rows), str([r for r in rows if r[0] == "docs/K.md"]))
    d = L("x-fence")
    shutil.copytree(L("x-sdk"), d, symlinks=True)
    edit(f"{d}/docs/K.md", "; The kit's contract, beside sdk/src/logos_sdk/a.nim", "; The kit's contract, beside logos_sdk/a.nim")
    rc, log = tool("compare.py", "sdk", v, d, "--src", repo, "--map", M("form"), "--dry-run")
    check("compare fails a ```cddl block whose path was respelled", rc == 1 and "K.md: changed: line 6 is in a ```cddl block" in log, log.strip()[-400:])
    # The daemon drops the shared Windows script
    rc, log = tool("lift.py", "daemon", v, L("x-daemon"), "--src", repo, "--map", M("shared"))
    check("the daemon drops a shared file", rc == 0 and not os.path.exists(os.path.join(L("x-daemon"), "tools/ci/win.ps1")), log.strip()[-400:])
    rc, log = tool("compare.py", "daemon", v, L("x-daemon"), "--src", repo, "--map", M("shared"))
    check("compare: the daemon without the shared file", rc == 0 and " 0 findings" in log, log.strip()[-400:])
    # Core's two commits, each with its overlay
    for name, flags, want in (("x-core", [], "# core\n"), ("x-core1", ["--keep-daemon"], "# core, with the daemon still here\n")):
        rc, log = tool("lift.py", "core", v, L(name), "--src", repo, "--map", M("form"), *flags)
        check(f"lift {name} with its overlay", rc == 0 and read(os.path.join(L(name), "README.md")) == want, log.strip()[-400:])
        rc, log = tool("compare.py", "core", v, L(name), "--src", repo, "--map", M("form"), "--tsv", L(name + ".tsv"), *flags)
        check(f"compare {name}: clean", rc == 0 and " 0 findings" in log, log.strip()[-400:])
    rows = [line.split("\t") for line in read(L("x-core.tsv")).splitlines()[1:]]
    form_rows = [r[1] for r in rows if r[0] == "docs/repin.toml"]
    check("compare: a monorepo-form file is the same bytes, its paths unreported", form_rows == ["same", "note monorepo-form"], str(form_rows))
    rc, log = tool("compare.py", "core", v, L("x-core"), "--src", repo, "--map", M("overlays"), "--tsv", L("x-core-plain.tsv"))
    rows = [line.split("\t") for line in read(L("x-core-plain.tsv")).splitlines()[1:]]
    check("... unlisted, its cross-package paths are reported", rc == 0 and sum(r[0] == "docs/repin.toml" and r[1] == "note foreign" for r in rows) == 2, str([r for r in rows if r[0] == "docs/repin.toml"]))
    d = L("x-form")
    shutil.copytree(L("x-core"), d, symlinks=True)
    edit(f"{d}/docs/repin.toml", "sdk/tests/test_a.nim", "tests/test_a.nim")
    rc, log = tool("compare.py", "core", v, d, "--src", repo, "--map", M("form"))
    check("compare fails a monorepo-form file whose path was respelled", rc == 1 and "repin.toml: changed:" in log, log.strip()[-400:])
    rc, log = tool("compare.py", "core", v, L("x-core"), "--src", repo, "--map", M("form-stale"))
    check("the map refuses a monorepo_form entry naming no file of the package", rc == 2 and "not a file of the package" in log, log.strip()[-400:])


def commits(tmp, repo, c2, L):
    """Fable's review §6.2: apply.py makes the index the lifted tree; compare checks the commit."""
    new = os.path.join(tmp, "logos-sdk-nim")
    os.makedirs(new)
    git(new, "init", "-q", "-b", "master")
    rc, log = tool("apply.py", L("sdk"), new)
    check("apply makes a new repository's index the lifted tree", rc == 0 and "a first commit" in log, log)
    check("apply keeps a link a link and the executable bit", os.path.islink(os.path.join(new, "GUIDE.md")) and os.access(os.path.join(new, "tools/run.sh"), os.X_OK))
    git(new, "commit", "-q", "-F", L("sdk.msg"))
    rc, log = tool("compare.py", "sdk", c2, new, "--src", repo, "--lifted-rev", "HEAD")
    check("compare fails an import commit without the lock its tool writes", rc == 1 and "nimble lock, offline writes it into the import commit: absent" in log, log.strip()[-500:])
    plant(new, {"nimble.lock": '{"version": 2, "packages": {}}\n'})
    git(new, "add", "nimble.lock")
    git(new, "commit", "-q", "--amend", "--no-edit")
    rc, log = tool("compare.py", "sdk", c2, new, "--src", repo, "--lifted-rev", "HEAD", "--tsv", L("sdk-commit.tsv"))
    check("compare passes the import commit", rc == 0 and " 0 findings" in log, log.strip()[-500:])
    check("... with the lock as `added`", "nimble.lock\tadded\tby nimble lock, offline" in read(L("sdk-commit.tsv")))

    # core's commit 1, made in a clone of the monorepo, which keeps its history
    core = os.path.join(tmp, "core-repo")
    git(tmp, "clone", "-q", repo, core)
    git(core, "checkout", "-q", "-b", "lift", c2)
    plant(core, {"sdk/notes.txt": "untracked\n"})
    plant(core, {"README.local": "x\n"})
    git(core, "add", "README.local")
    rc, log = tool("apply.py", L("core1"), core)
    check("apply refuses a checkout with tracked changes", rc == 2 and "tracked changes" in log, log)
    git(core, "reset", "-q", "--hard")
    rc, log = tool("apply.py", L("core1"), core)
    check("apply makes core's index commit 1's tree", rc == 0 and "deletion" in log, log)
    check("apply removes the files the tree does not have", not os.path.exists(os.path.join(core, "sdk/logos_sdk.nimble")))
    check("apply leaves an untracked file", os.path.exists(os.path.join(core, "sdk/notes.txt")))
    plant(core, {"nimble.lock": '{"version": 2, "packages": {}}\n'})
    git(core, "add", "nimble.lock")
    git(core, "commit", "-q", "-F", L("core1.msg"))
    rc, log = tool("compare.py", "core", c2, core, "--src", repo, "--lifted-rev", "HEAD", "--keep-daemon")
    check("compare passes core's commit 1", rc == 0 and " 0 findings" in log, log.strip()[-500:])
    check("core's commit 1 keeps the history", git(core, "rev-parse", "HEAD~1") == c2)

    # a copy by hand leaves the SDK's files behind; compare against the commit sees them
    hand = os.path.join(tmp, "core-hand")
    git(tmp, "clone", "-q", repo, hand)
    git(hand, "checkout", "-q", "-b", "lift", c2)
    shutil.copytree(L("core1"), hand, symlinks=True, dirs_exist_ok=True)
    plant(hand, {"nimble.lock": '{"version": 2, "packages": {}}\n'})
    git(hand, "add", "-A")
    git(hand, "commit", "-q", "-m", "by hand")
    rc, log = tool("compare.py", "core", c2, hand, "--src", repo, "--lifted-rev", "HEAD", "--keep-daemon")
    check("compare fails a commit copied by hand that left files behind", rc == 1 and "sdk/logos_sdk.nimble: extra:" in log, log.strip()[-500:])


def variant(repo, base, files, message):
    """A commit on top of `base`, off every branch; the checkout goes back to master."""
    git(repo, "checkout", "-q", "--detach", base)
    plant(repo, files)
    git(repo, "add", "-A")
    git(repo, "commit", "-q", "-m", message)
    sha = git(repo, "rev-parse", "HEAD")
    git(repo, "checkout", "-q", "master")
    return sha


README_MAP = MAP.replace("@PENDING@", "").replace('  { path = "GUIDE.md", by = "lift" },\n', '  { path = "GUIDE.md", by = "lift" },\n  { path = "README.md", by = "lift" },\n')


def readings(tmp, repo, c2, L):
    """Fable's review §2: an ambiguous token and a shadowed citation, each a finding until an
    [[ambiguous]] entry says how it reads."""
    v = variant(repo, c2, {
        "docs/NOTES.md": "# Core's notes\n",
        "sdk/docs/NOTES.md": "# The SDK's notes\n",
        "sdk/tests/test_shadow.nim": "## Core's notes: docs/NOTES.md\n",
        "sdk/README.md": "See tests/test_x.nim.\n",
        "sdk/tests/test_x.nim": "discard\n",
        "tools/restructure/liftmap.toml": README_MAP,
    }, "a shadow and an ambiguous token")
    base = README_MAP
    amb = '[[ambiguous]]\nfile = "sdk/README.md"\ntoken = "tests/test_x.nim"\nreads = "dir"\nreason = "the SDK\'s own test"\n'
    shadow = '[[ambiguous]]\nfile = "sdk/tests/test_shadow.nim"\ntoken = "docs/NOTES.md"\nreads = "@READS@"\nreason = "core\'s notes, and the text says so"\n'
    maps = {
        "settled": amb + shadow.replace("@READS@", "root"),
        "package": amb + shadow.replace("@READS@", "package"),
        "pending": amb + shadow.replace("@READS@", "root") + 'step = "X0.8"\n',
        "stale": amb + shadow.replace("@READS@", "root") + '\n[[ambiguous]]\nfile = "sdk/src/logos_sdk/a.nim"\ntoken = "tests/x"\nreads = "root"\nreason = "x"\n',
        "bad": amb.replace('"dir"', '"cwd"'),
    }
    for case, extra in maps.items():
        with open(os.path.join(tmp, f"map-reading-{case}.toml"), "w") as fh:
            fh.write(base.replace("\n[sdk.lift]\n", "\n" + extra + "\n[sdk.lift]\n", 1))
    M = lambda case: os.path.join(tmp, f"map-reading-{case}.toml")  # noqa: E731
    rc, log = tool("lift.py", "sdk", v, L("r"), "--src", repo)
    check("lift reports an ambiguous token", rc == 0 and "sdk/README.md: `tests/test_x.nim` (the root's tests/test_x.nim, the directory's sdk/tests/test_x.nim)" in log, log.strip())
    lifted_has("r", L("r"), "README.md", wants=["See tests/test_x.nim."])
    lifted_has("r", L("r"), "tests/test_shadow.nim", wants=["docs/NOTES.md"])
    rc, log = tool("compare.py", "sdk", v, L("r"), "--src", repo)
    check("compare fails an ambiguous token", rc == 1 and ": ambiguous:" in log and "names tests/test_x.nim from the root and sdk/tests/test_x.nim" in log, log.strip()[-600:])
    check("compare fails a shadowed citation", rc == 1 and "test_shadow.nim: shadow:" in log, log.strip()[-600:])
    rc, log = tool("compare.py", "sdk", v, L("r"), "--src", repo, "--map", M("settled"))
    check("[[ambiguous]] entries settle both", rc == 0 and " 0 findings" in log, log.strip()[-600:])
    rc, log = tool("compare.py", "sdk", v, L("r"), "--src", repo, "--map", M("package"))
    check("a `package` reading names the SDK's own file, which the lift keeps at its path", rc == 0 and " 0 findings" in log, log.strip()[-600:])
    rc, log = tool("compare.py", "sdk", v, L("r"), "--src", repo, "--map", M("pending"))
    check("a shadow pending its step is a finding", rc == 1 and "reworded by X0.8" in log, log.strip()[-600:])
    rc, log = tool("compare.py", "sdk", v, L("r"), "--src", repo, "--map", M("pending"), "--dry-run")
    check("... and a note in a dry run", rc == 0, log.strip()[-600:])
    rc, log = tool("compare.py", "sdk", v, L("r"), "--src", repo, "--map", M("stale"))
    check("compare fails an [[ambiguous]] entry that matches nothing", rc == 1 and "matches no ambiguous run" in log, log.strip()[-600:])
    rc, log = tool("compare.py", "sdk", v, L("r"), "--src", repo, "--map", M("bad"))
    check("the map refuses a reading that is not root, dir or package", rc == 2 and "not root, dir or package" in log, log.strip()[-600:])
    rc, log = tool("lift.py", "sdk", v, L("r-settled"), "--src", repo, "--map", M("settled"))
    check("lift reads a settled token as its entry says", rc == 0 and "two readings" not in log, log.strip())


# -- the real tree ------------------------------------------------------------------------------------


def real(tmp, tree):
    print(f"the real tree ({tree})")
    for name, package, flags in (("sdk", "sdk", []), ("core", "core", []), ("core1", "core", ["--keep-daemon"]), ("daemon", "daemon", [])):
        out = os.path.join(tmp, "real-" + name)
        rc, log = tool("lift.py", package, "--tree", tree, out, "--dry-run", *flags)
        check(f"lift {name} from the tree", rc == 0, log.strip()[-600:])
        if rc != 0:
            continue
        rc, log = tool("compare.py", package, "--tree", tree, out, "--dry-run", *flags)
        check(f"compare {name}: no finding", rc == 0 and " 0 findings" in log, log.strip()[-1500:])
        if VERBOSE:
            print("    " + log.strip().splitlines()[-1])


def main():
    global VERBOSE
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--tree", default=ROOT, help="the monorepo tree for the real part (default: this checkout)")
    ap.add_argument("--no-real", action="store_true", help="skip the real tree")
    ap.add_argument("-v", "--verbose", action="store_true")
    a = ap.parse_args()
    VERBOSE = a.verbose
    tmp = tempfile.mkdtemp(prefix="extract-selftest-")
    try:
        synthetic(tmp)
        if not a.no_real:
            real(tmp, a.tree)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    if FAILED:
        print(f"selftest: {len(FAILED)} failed")
        return 1
    print("selftest: every case passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
