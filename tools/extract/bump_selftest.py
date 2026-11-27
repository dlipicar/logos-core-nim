#!/usr/bin/env python3
"""The self-test of the SDK's relock tools: bump.py and overrides.py (X0.9).

  python3 -I tools/extract/bump_selftest.py [-v]

[IMPL; stepW2-X-plan §6; planning, 2026-11-27, on Fable's review §5] The tools every dependent
runs go with the SDK, so their self-test does too (lift.py's and compare.py's, selftest.py, stays
with core). Lifted repositories side by side, with a stub `nimble` and `nim` (real git):

  bump       the order of runs, the refusals, the D-5 stop, the address gate, the O2 gate (the
             daemon's SDK is the one its core locks; L-2's rule 5), the deps-list gate and
             check_installs, each failure putting the lock and the installs back
  overrides  the flags for the sibling checkouts at each lock's revision, and the refusals

Exits 1 with one line per failed case.
"""

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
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



# -- bump ---------------------------------------------------------------------------------------------

STUB_NIMBLE = r'''#!@PYTHON@
"""A stub Nimble for bump.py's self-test: install, lock and setup, over real git checkouts."""
import hashlib, json, os, re, subprocess, sys

args = [a for a in sys.argv[1:] if a != "--useSystemNim" and a != "-y"]
nimble_dir = next((a.split(":", 1)[1] for a in args if a.startswith("--nimbleDir:")), os.path.join(os.getcwd(), "nimbledeps"))
args = [a for a in args if not a.startswith("--")]
log = os.environ.get("STUB_LOG")
if log:
    open(log, "a").write(" ".join(["nimble"] + sys.argv[1:]) + f"  (in {os.getcwd()})\n")

def nimble_file(d):
    (f,) = [x for x in os.listdir(d) if x.endswith(".nimble")]
    return f[:-7], open(os.path.join(d, f)).read()

def git(*a):
    return subprocess.run(["git", *a], capture_output=True, text=True).stdout.strip()

if args[0] == "install":
    if os.environ.get("STUB_INSTALL_RC"):
        sys.exit(int(os.environ["STUB_INSTALL_RC"]))
    name, text = nimble_file(os.getcwd())
    version = re.search(r'version = "([^"]+)"', text).group(1)
    rev = git("rev-parse", "HEAD")
    url = git("remote", "get-url", "origin")
    sha = hashlib.sha1(rev.encode()).hexdigest()
    d = os.path.join(nimble_dir, "pkgs2", f"{name}-{version}-{sha}")
    os.makedirs(d, exist_ok=True)
    json.dump({"url": url, "vcsRevision": rev, "version": version}, open(os.path.join(d, "nimblemeta.json"), "w"))
    # As Nimble does, the package's locked dependencies of ours too (core's SDK into the daemon's).
    if os.path.exists("nimble.lock"):
        for n, e in json.load(open("nimble.lock"))["packages"].items():
            if e["url"].startswith("https://github.com/"):
                dep = os.path.join(nimble_dir, "pkgs2", f"{n}-{e['version']}-{hashlib.sha1(e['vcsRevision'].encode()).hexdigest()}")
                os.makedirs(dep, exist_ok=True)
                json.dump({"url": e["url"], "vcsRevision": e["vcsRevision"], "version": e["version"]}, open(os.path.join(dep, "nimblemeta.json"), "w"))
elif args[0] == "lock":
    name, text = nimble_file(os.getcwd())
    third = json.load(open(os.path.join(nimble_dir, "third.json")))
    packages = dict(third)
    if os.environ.get("STUB_MOVE_THIRD"):
        first = sorted(packages)[0]
        packages[first] = dict(packages[first], vcsRevision="f" * 40)
    pkgs2 = os.path.join(nimble_dir, "pkgs2")
    for req in re.findall(r'^requires "(https://[^ "]+)', text, re.M):
        for d in sorted(os.listdir(pkgs2)):
            meta = json.load(open(os.path.join(pkgs2, d, "nimblemeta.json")))
            if meta["url"] == req:
                n, v, s = d.rsplit("-", 2)
                packages[n] = {"version": v, "vcsRevision": meta["vcsRevision"], "url": "" if os.environ.get("STUB_BAD_URL") else req,
                               "downloadMethod": "git", "dependencies": [], "checksums": {"sha1": s}}
    json.dump({"version": 2, "packages": dict(sorted(packages.items()))}, open("nimble.lock", "w"), indent=2)
elif args[0] == "setup":
    open("nimble.paths", "w").write("")
sys.exit(0)
'''

STUB_NIM = "#!/bin/sh\nexit ${STUB_CHECK_RC:-0}\n"

THIRD = {
    "results": {"version": "0.5.1", "vcsRevision": "a" * 40, "url": "https://example.invalid/results", "downloadMethod": "git", "dependencies": [], "checksums": {"sha1": "b" * 40}},
    "chronos": {"version": "4.4.1", "vcsRevision": "c" * 40, "url": "https://example.invalid/chronos", "downloadMethod": "git", "dependencies": ["results"], "checksums": {"sha1": "d" * 40}},
}


def deps_list(packages):
    return json.dumps({n: {"hash": "sha256-x", "rev": e["vcsRevision"], "url": e["url"]} for n, e in sorted(packages.items())}, indent=2) + "\n"


def repository(ws, name, nimble_name, nimble, extra=None):
    d = os.path.join(ws, name)
    os.makedirs(os.path.join(d, "nimbledeps", "pkgs2"))
    with open(os.path.join(d, "nimbledeps", "third.json"), "w") as fh:
        json.dump(THIRD, fh)
    git(ws, "init", "-q", "-b", "master", name)
    plant(d, {
        ".gitignore": "nimbledeps/\nnimble.paths\n",
        nimble_name: nimble,
        "nimble.lock": json.dumps({"version": 2, "packages": dict(sorted(THIRD.items()))}, indent=2),
        "tools/check_installs.nim": "discard\n",
        "nix/nimble-deps.json": deps_list(THIRD),
        **(extra or {}),
    })
    git(d, "add", "-A")
    git(d, "commit", "-q", "-m", "import")
    return d


def bump_part(tmp):
    print("bump.py")
    ws = os.path.join(tmp, "ws")
    os.makedirs(ws)
    bin_dir = os.path.join(tmp, "stubs")
    os.makedirs(bin_dir)
    stub_nimble, stub_nim = os.path.join(bin_dir, "nimble"), os.path.join(bin_dir, "nim")
    plant(bin_dir, {"nimble": (0o755, STUB_NIMBLE.replace("@PYTHON@", sys.executable)), "nim": (0o755, STUB_NIM)})
    stubs = ["--nimble", stub_nimble, "--nim", stub_nim]
    sdk = repository(ws, "logos-sdk-nim", "logos_sdk.nimble", 'version = "0.1.0"\nrequires "nim >= 2.2.14 & < 2.3.0"\n')
    core = repository(ws, "logos-core-nim", "logos_core.nimble", f'version = "0.1.0"\nrequires "chronos == 4.4.1"\nrequires "{SDK_URL} >= 0.1.0 & < 0.2.0"\n')
    daemon = repository(ws, "logosd-nim", "logos_daemon.nimble", f'version = "0.1.0"\nrequires "{SDK_URL} >= 0.1.0 & < 0.2.0"\nrequires "{CORE_URL} >= 0.1.0 & < 0.2.0"\n')
    lock = lambda d: read(os.path.join(d, "nimble.lock"))  # noqa: E731
    installs = lambda d: sorted(os.listdir(os.path.join(d, "nimbledeps", "pkgs2")))  # noqa: E731

    rc, log = tool("bump.py", sdk, "--dry-run", *stubs)
    check("bump --dry-run: core relocked, the daemon left to core's bump", rc == 0 and "logos-core-nim: install logos_sdk" in log and "skip logosd-nim" in log, log)
    daemon_lock = lock(daemon)
    rc, log = tool("bump.py", sdk, *stubs)
    entry = json.loads(lock(core))["packages"].get("logos_sdk", {})
    check("bump sdk relocks core", rc == 0 and entry.get("url") == SDK_URL and entry.get("vcsRevision") == git(sdk, "rev-parse", "HEAD"), log)
    check("bump sdk prints the commit message", "Relock against logos_sdk" in log and "Co-Authored-By" in log, log)
    check("bump sdk leaves the daemon", lock(daemon) == daemon_lock)
    rc, log = tool("bump.py", core, *stubs)
    check("bump refuses a base with tracked changes (core's lock not committed)", rc == 2 and "tracked changes" in log, log)
    git(core, "commit", "-q", "-am", "relock")
    rc, log = tool("bump.py", core, *stubs)
    entry = json.loads(lock(daemon))["packages"].get("logos_core", {})
    check("bump core relocks the daemon", rc == 0 and entry.get("url") == CORE_URL and entry.get("vcsRevision") == git(core, "rev-parse", "HEAD"), log)
    sdk_locked = json.loads(lock(core))["packages"]["logos_sdk"]["vcsRevision"]
    have = json.loads(lock(daemon))["packages"].get("logos_sdk", {}).get("vcsRevision")
    check("the O2 gate passes a daemon whose logos_sdk is the one core locks", rc == 0 and have == sdk_locked, f"{have} vs {sdk_locked}: {log}")
    git(daemon, "commit", "-q", "-am", "relock")

    # [O2] a leftover SDK install the daemon's lock takes (its directory sorts last)
    stale = os.path.join(daemon, "nimbledeps", "pkgs2", "logos_sdk-0.1.0-" + "f" * 40)
    os.makedirs(stale)
    with open(os.path.join(stale, "nimblemeta.json"), "w") as fh:
        json.dump({"url": SDK_URL, "vcsRevision": "1" * 40, "version": "0.1.0"}, fh)
    before, before_installs = lock(daemon), installs(daemon)
    rc, log = tool("bump.py", core, *stubs)
    check(
        "the O2 gate stops a daemon whose logos_sdk is not the one core locks",
        rc == 1 and f"logos_sdk at {'1' * 40}, but logos_core " in log and f"lock names {sdk_locked} (O2)" in log,
        log,
    )
    check("the O2 gate: the lock and the installs are put back", lock(daemon) == before and installs(daemon) == before_installs, f"{installs(daemon)} vs {before_installs}")
    check("the O2 gate: the daemon stays clean", git(daemon, "status", "--porcelain", "--untracked-files=no") == "")
    shutil.rmtree(stale)

    # a new SDK commit, then each gate's failure puts everything back
    plant(sdk, {"README.md": "x\n"})
    git(sdk, "add", "README.md")
    git(sdk, "commit", "-q", "-m", "a README")
    for case, var, says in (
        ("D-5 stops a moved third-party pin", "STUB_MOVE_THIRD", "D-5"),
        ("the address gate stops a lock entry with no address", "STUB_BAD_URL", "address gate"),
        ("check_installs stops the bump", "STUB_CHECK_RC", "check_installs failed"),
        ("a failed install stops the bump", "STUB_INSTALL_RC", "install"),
    ):
        before, before_installs = lock(core), installs(core)
        rc, log = tool("bump.py", sdk, *stubs, extra_env={var: "1"})
        check(case, rc == 1 and says in log, log)
        check(f"{case}: the lock and the installs are put back", lock(core) == before and installs(core) == before_installs, f"{installs(core)} vs {before_installs}")
        check(f"{case}: core stays clean", git(core, "status", "--porcelain", "--untracked-files=no") == "")
    deps = os.path.join(core, "nix", "nimble-deps.json")
    stale = json.loads(read(deps))
    stale["chronos"]["rev"] = "f" * 40
    for case, text, says in (
        ("the deps-list gate stops a list that is not current", json.dumps(stale), "chronos: " + "f" * 40),
        ("the deps-list gate stops a list holding one of our packages", deps_list({**THIRD, "logos_sdk": {"url": SDK_URL, "vcsRevision": "0" * 40}}), "logos_sdk: not a third-party lock entry"),
        ("the deps-list gate stops a missing list", None, "no nix/nimble-deps.json"),
    ):
        if text is None:
            git(core, "rm", "-q", "nix/nimble-deps.json")
        else:
            plant(core, {"nix/nimble-deps.json": text})
        git(core, "commit", "-q", "-am", case)
        before = lock(core)
        rc, log = tool("bump.py", sdk, *stubs)
        check(case, rc == 1 and "is not current" in log and says in log if text is not None else rc == 1 and says in log, log)
        check(f"{case}: the lock is put back", lock(core) == before)
        git(core, "reset", "-q", "--hard", "HEAD~1")
    rc, log = tool("bump.py", sdk, *stubs)
    check("bump sdk after its gates pass", rc == 0 and json.loads(lock(core))["packages"]["logos_sdk"]["vcsRevision"] == git(sdk, "rev-parse", "HEAD"), log)
    git(core, "commit", "-q", "-am", "relock")

    # the refusals
    plant(sdk, {"logos_sdk.nimble": 'version = "0.1.0"\nrequires "nim >= 2.2.14 & < 2.4.0"\n'})
    rc, log = tool("bump.py", sdk, *stubs)
    check("bump refuses a base with tracked changes", rc == 2 and "tracked changes" in log, log)
    git(sdk, "checkout", "-q", "--", "logos_sdk.nimble")
    plant(core, {"README.md": "x\n"})
    git(core, "add", "README.md")
    rc, log = tool("bump.py", sdk, *stubs)
    check("bump refuses a dependent with tracked changes", rc == 2 and "logos-core-nim has tracked changes" in log, log)
    git(core, "reset", "-q", "--hard")
    lone = os.path.join(tmp, "lone")
    os.makedirs(lone)
    nolock = repository(lone, "logos-sdk-nim", "logos_sdk.nimble", 'version = "0.1.0"\n')
    git(nolock, "rm", "-q", "--cached", "nimble.lock")
    git(nolock, "commit", "-q", "-m", "no lock")
    rc, log = tool("bump.py", nolock, *stubs)
    check("bump refuses a base whose lock is not committed", rc == 2 and "no committed nimble.lock" in log, log)
    repository(ws, "logos-x-module-nim", "x_module.nimble", f'version = "0.1.0"\nrequires "chronos#{"e" * 40}"\nrequires "{SDK_URL} >= 0.1.0 & < 0.2.0"\n')
    rc, log = tool("bump.py", sdk, *stubs)
    check("bump refuses a commit-pinning dependent without its gated script", rc == 2 and "pins chronos#" in log, log)
    rc, log = tool("bump.py", sdk, "--only", "logos-core-nim", *stubs)
    check("bump --only takes one dependent", rc == 0 and "logos-x-module-nim" not in log, log)

    # [O2] fail closed: without core's checkout, the daemon would be relocked against the SDK alone
    nocore = os.path.join(tmp, "nocore")
    os.makedirs(nocore)
    for d in (sdk, daemon):
        shutil.copytree(d, os.path.join(nocore, os.path.basename(d)), symlinks=True)
    alone_daemon = os.path.join(nocore, "logosd-nim")
    before = lock(alone_daemon)
    rc, log = tool("bump.py", os.path.join(nocore, "logos-sdk-nim"), *stubs)
    check(
        "bump refuses a dependent that requires one of ours with no checkout here (O2)",
        rc == 2 and "logosd-nim requires logos-core-nim, with no checkout in" in log,
        log,
    )
    check("the refusal leaves the daemon's lock", lock(alone_daemon) == before)


# -- overrides -----------------------------------------------------------------------------------------


def overrides_part(tmp):
    print("overrides.py")
    ws = os.path.join(tmp, "ows")
    os.makedirs(ws)
    sdk = repository(ws, "logos-sdk-nim", "logos_sdk.nimble", 'version = "0.1.0"\n')
    core = repository(ws, "logos-core-nim", "logos_core.nimble", f'version = "0.1.0"\nrequires "{SDK_URL} >= 0.1.0 & < 0.2.0"\n')
    daemon = repository(ws, "logosd-nim", "logos_daemon.nimble", 'version = "0.1.0"\n')
    sdk_rev, core_rev = git(sdk, "rev-parse", "HEAD"), git(core, "rev-parse", "HEAD")
    entry = lambda url, rev: {"version": "0.1.0", "vcsRevision": rev, "url": url, "downloadMethod": "git", "dependencies": [], "checksums": {"sha1": "0" * 40}}  # noqa: E731
    lock = lambda packages: json.dumps({"version": 2, "packages": {**THIRD, **packages}}, indent=2)  # noqa: E731
    core_flake = '{\n  inputs = {\n    logos-sdk-nim.url = "github:x/logos-sdk-nim";\n    nixpkgs.follows = "logos-sdk-nim/nixpkgs";\n  };\n}\n'
    daemon_flake = '{\n  inputs = {\n    logos-sdk-nim.url = "github:x/logos-sdk-nim";\n    logos-core-nim = {\n      url = "github:x/logos-core-nim";\n    };\n  };\n}\n'
    plant(core, {"nimble.lock": lock({"logos_sdk": entry(SDK_URL, sdk_rev)}), "flake.nix": core_flake})
    plant(daemon, {"nimble.lock": lock({"logos_sdk": entry(SDK_URL, sdk_rev), "logos_core": entry(CORE_URL, core_rev)}), "flake.nix": daemon_flake})
    rc, log = tool("overrides.py", core)
    want = f"--override-input logos-sdk-nim git+file://{sdk}?rev={sdk_rev} --no-write-lock-file"
    check("overrides: core's SDK at its lock's revision", rc == 0 and log.strip() == want, log)
    rc, log = tool("overrides.py", daemon)
    want = f"--override-input logos-core-nim git+file://{core}?rev={core_rev} --override-input logos-sdk-nim git+file://{sdk}?rev={sdk_rev} --no-write-lock-file"
    check("overrides: the daemon's two inputs", rc == 0 and log.strip() == want, log)
    plant(daemon, {"flake.nix": core_flake})
    rc, log = tool("overrides.py", daemon)
    check("overrides: only the inputs the flake takes", rc == 0 and "logos-core-nim" not in log, log)
    plant(core, {"nimble.lock": lock({"logos_sdk": entry(SDK_URL, "e" * 40)})})
    rc, log = tool("overrides.py", core)
    check("overrides refuses a revision the sibling lacks", rc == 2 and "has no commit " + "e" * 40 in log, log)
    plant(core, {"nimble.lock": lock({})})
    rc, log = tool("overrides.py", core)
    check("overrides refuses a lock naming none of our packages", rc == 2 and "bump.py" in log, log)
    plant(core, {"nimble.lock": lock({"logos_sdk": entry(SDK_URL + ".git", sdk_rev)})})
    rc, log = tool("overrides.py", core)
    check("overrides refuses an address not in the one spelling", rc == 2 and "one spelling" in log, log)
    alone = os.path.join(tmp, "alone")
    os.makedirs(alone)
    shutil.copytree(core, os.path.join(alone, "logos-core-nim"), symlinks=True)
    plant(os.path.join(alone, "logos-core-nim"), {"nimble.lock": lock({"logos_sdk": entry(SDK_URL, sdk_rev)})})
    rc, log = tool("overrides.py", os.path.join(alone, "logos-core-nim"))
    check("overrides refuses a missing sibling", rc == 2 and "no checkout" in log, log)
    rc, log = tool("overrides.py", os.path.join(alone, "logos-core-nim"), "--workspace", ws)
    check("overrides --workspace", rc == 0 and f"git+file://{sdk}?rev={sdk_rev}" in log, log)


def main():
    global VERBOSE
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("-v", "--verbose", action="store_true")
    a = ap.parse_args()
    VERBOSE = a.verbose
    tmp = tempfile.mkdtemp(prefix="bump-selftest-")
    # bump.py keeps its clones and logs for the operator: here they go with the self-test's own.
    os.environ["TMPDIR"] = os.path.join(tmp, "work")
    os.makedirs(os.environ["TMPDIR"])
    try:
        bump_part(tmp)
        overrides_part(tmp)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
    if FAILED:
        print(f"bump_selftest: {len(FAILED)} failed")
        return 1
    print("bump_selftest: every case passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
