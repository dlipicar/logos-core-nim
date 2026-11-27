#!/usr/bin/env python3
"""Relocks the dependents of one of our packages against its checkout's commit, bottom-up (X0.9).

  python3 -I tools/extract/bump.py <base checkout> [--workspace DIR] [--address URL] [--only DIR]...
                                   [--online] [--dry-run] [--nimble PROG] [--nim PROG]

[IMPL; stepW2-X-plan §6; DECISIONS G434, G436, G457, I128] The base is a lifted repository's
checkout (`logos-sdk-nim`, `logos-core-nim`): its root nimble file names the package, and its
address is `https://github.com/<account>/<checkout's name>` unless `--address` says otherwise.
Its dependents are the checkouts beside it (or in `--workspace`) whose root nimble file requires
that address. A dependent is relocked by the bump of the highest of our packages it requires: the
daemon requires the SDK and core, and core the SDK, so `bump.py logos-sdk-nim` relocks core (and
the module repositories), and `bump.py logos-core-nim`, after core's lock commit, the daemon. That
is the order of runs (O2: one SDK revision per Nimble directory, the one core locks).

For each dependent, offline unless `--online`:
  1. a clean clone of the base's commit, its `origin` set to the address and never fetched;
  2. the base package's old installs moved out of the dependent's `nimbledeps/pkgs2`;
  3. `nimble install` from the clone into the dependent's `nimbledeps`, then `nimble lock`. A
     dependent that pins a package by commit (`requires "x#<sha>"`) is relocked by its own gated
     script, `tools/lock-with-sdk.sh` (I128 §6a), which a plain lock cannot replace; `--online`
     instead lets Nimble take the pushed address: the old install out, then `nimble lock`.
Then the gates, each of which stops the dependent's bump and puts its lock and installs back:
  - each lock entry of our packages names its address in the one spelling, and the base's names
    the clone's commit (offline);
  - D-5: no third-party entry moved (version, revision, address, method, checksums, dependencies),
    none added and none dropped;
  - O2: an entry of ours that another of ours in the new lock also locks names the revision that
    package's own lock names at its locked commit, read from its checkout here (the daemon's
    `logos_sdk` is the one its `logos_core` locks; L-2's rule 5);
  - `nix/nimble-deps.json` is current with the new lock, as the Nix reader checks it: each lock
    entry but ours (X0.6: our packages come from flake inputs) at the lock's url and revision,
    and nothing else (Fable's review §6.3). bump.py prefetches nothing: a list that is not
    current stops the bump, and `nix/update-nimble-deps.sh` writes it;
  - `nimble setup -l`, then the dependent's `tools/check_installs.nim` (G436).
It never commits: it prints the commit message for the lock Nimble wrote, which no tool edits.

It refuses: a base or dependent with tracked changes; a base whose `nimble.lock` is not committed
(its own bump's lock commit comes first); a commit-pinning dependent without its gated script; a
dependent that requires one of ours with no checkout here, since which bump relocks it is then
unknown (O2: the daemon's SDK moves only with core's bump).
`--dry-run` prints what it would do and changes nothing.
"""

import argparse
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
# [planning, 2026-11-27, on Fable's review §5] The SDK's tool, which every dependent runs: it reads
# nothing of lift.py's and compare.py's, which stay with core, only lint-packaging's address rule.
LINT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "lint")


class BumpError(Exception):
    """A bump that stops; the dependent's lock and installs are put back."""


def load_packaging():
    spec = importlib.util.spec_from_file_location("packaging", os.path.join(LINT, "packaging.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def git(repo, *args):
    run = subprocess.run(["git", "-C", repo, *args], capture_output=True)
    if run.returncode != 0:
        raise BumpError(f"git {' '.join(args)}: {run.stderr.decode(errors='replace').strip()}")
    return run.stdout


packaging = load_packaging()
LOCK = "nimble.lock"
GATED = "tools/lock-with-sdk.sh"
CHECK_INSTALLS = "tools/check_installs.nim"
DEPS_LIST = "nix/nimble-deps.json"
PIN_FIELDS = ("version", "vcsRevision", "url", "downloadMethod", "checksums")
REQUIRES = re.compile(r"^[ \t]*requires\s+(.*)$", re.M)
QUOTED = re.compile(r'"([^"]*)"')
COMMIT_PIN = re.compile(r"#[0-9a-f]{40}$")
# A dead proxy and git's file protocol only: an offline bump cannot fetch (the spike's harness).
OFFLINE = {
    "GIT_ALLOW_PROTOCOL": "file",
    **{k: "http://127.0.0.1:9" for k in ("http_proxy", "https_proxy", "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY")},
}


class Checkout:
    """A git checkout with one nimble file at its root."""

    def __init__(self, path):
        self.path = os.path.abspath(path)
        self.name = os.path.basename(self.path.rstrip("/"))
        if not os.path.isdir(os.path.join(self.path, ".git")) and not os.path.isfile(os.path.join(self.path, ".git")):
            raise BumpError(f"{path} is not a git checkout")
        nimbles = sorted(f for f in os.listdir(self.path) if f.endswith(".nimble"))
        if len(nimbles) != 1:
            raise BumpError(f"{path}: {len(nimbles)} nimble files at the root, not one")
        self.nimble = nimbles[0]
        self.package = nimbles[0][: -len(".nimble")]
        with open(os.path.join(self.path, self.nimble)) as fh:
            self.nimble_text = fh.read()

    def requires(self):
        text = "\n".join(line for line in self.nimble_text.splitlines() if not line.lstrip().startswith("#"))
        return [q for m in REQUIRES.finditer(text) for q in QUOTED.findall(m.group(1))]

    def ours(self):
        """{address: requirement} of every one of our repositories this one requires."""
        prefix = f"https://github.com/{packaging.OWNER}/"
        return {r.split()[0]: r for r in self.requires() if r.startswith(prefix)}

    def commit_pins(self):
        return [r for r in self.requires() if COMMIT_PIN.search(r.split()[0])]

    def head(self):
        return git(self.path, "rev-parse", "HEAD").decode().strip()

    def dirty(self):
        return git(self.path, "status", "--porcelain", "--untracked-files=no").decode().strip()

    def lock(self):
        with open(os.path.join(self.path, LOCK)) as fh:
            return json.load(fh)


def address_of(checkout):
    return f"https://github.com/{packaging.OWNER}/{checkout.name}"


def workspace_checkouts(base, workspace):
    """{address: checkout} of the checkouts in `workspace`, the base's own excluded."""
    checkouts = {}
    for entry in sorted(os.listdir(workspace)):
        full = os.path.join(workspace, entry)
        if not os.path.isdir(full) or os.path.realpath(full) == os.path.realpath(base.path):
            continue
        try:
            checkouts[address_of_dir(full)] = Checkout(full)
        except BumpError:
            continue
    return checkouts


def dependents(base, address, checkouts, workspace, only):
    """The checkouts to relock, and those skipped with the reason."""
    found, skipped = [], []
    for c in checkouts.values():
        if only and c.name not in only:
            continue
        ours = c.ours()
        if address not in ours:
            continue
        # [O2; L-2 rule 5] Fail closed: with one of ours absent, whether another bump relocks this
        # one is unknown, and relocking it here could move its SDK ahead of its core's.
        closure = set()
        for a in ours:
            closure |= reach(a, checkouts, set())
        missing = sorted(a.rsplit("/", 1)[1] for a in closure if a != address and a not in checkouts)
        if missing:
            raise BumpError(
                f"{c.name} requires {', '.join(missing)}, with no checkout in {workspace}: which bump "
                "relocks it is unknown (O2); put the checkout beside the others"
            )
        # The highest of our packages it requires: one no other requirement of it reaches.
        reached = set()
        for a in ours:
            reached |= reach(a, checkouts, set()) - {a}
        if address in reached:
            above = sorted(a.rsplit("/", 1)[1] for a in ours if a != address and address in reach(a, checkouts, set()))
            skipped.append((c, f"it requires {', '.join(above)}, which requires {base.name}: relocked by that bump"))
            continue
        found.append(c)
    return found, skipped


def address_of_dir(path):
    return f"https://github.com/{packaging.OWNER}/{os.path.basename(path.rstrip('/'))}"


def reach(address, checkouts, seen):
    """Every address `address` requires, itself included, through the checkouts here."""
    if address in seen:
        return seen
    seen.add(address)
    c = checkouts.get(address)
    if c is not None:
        for a in c.ours():
            reach(a, checkouts, seen)
    return seen


class Bump:
    def __init__(self, base, address, args, checkouts):
        self.base = base
        self.address = address
        self.a = args
        self.checkouts = {**checkouts, address: base}  # [O2] where each one of ours has its lock read
        self.env = dict(os.environ)
        if not args.online:
            self.env.update(OFFLINE)

    def run(self, argv, cwd, log):
        with open(log, "ab") as fh:
            fh.write(("$ " + " ".join(argv) + f"   (in {cwd})\n").encode())
            fh.flush()
            r = subprocess.run(argv, cwd=cwd, env=self.env, stdout=fh, stderr=subprocess.STDOUT)
        return r.returncode

    def one(self, dep, work):
        """Relocks one dependent; returns the commit message, or raises BumpError (put back)."""
        log = os.path.join(work, dep.name + ".log")
        pkgs2 = os.path.join(dep.path, "nimbledeps", "pkgs2")
        os.makedirs(pkgs2, exist_ok=True)
        old_lock = dep.lock()
        lock_path = os.path.join(dep.path, LOCK)
        with open(lock_path, "rb") as fh:
            old_lock_bytes = fh.read()
        before = set(os.listdir(pkgs2))
        moved = os.path.join(work, dep.name + "-old-installs")
        os.makedirs(moved)
        olds = [d for d in before if d.startswith(self.base.package + "-")]
        for d in olds:
            shutil.move(os.path.join(pkgs2, d), os.path.join(moved, d))
        nimble = [self.a.nimble, "--useSystemNim"]
        try:
            if not self.a.online:
                clone = os.path.join(work, dep.name + "-" + self.base.name)
                git(work, "clone", "-q", "--no-hardlinks", self.base.path, clone)
                git(clone, "checkout", "-q", "--detach", self.base.head())
                git(clone, "remote", "set-url", "origin", self.address)
                rc = self.run(nimble + ["--nimbleDir:" + os.path.join(dep.path, "nimbledeps"), "-y", "install"], clone, log)
                if rc != 0:
                    raise BumpError(f"{dep.name}: nimble install of {self.base.name} failed (rc {rc}); see {log}")
            if dep.commit_pins():
                requirement = dep.ours()[self.address]
                env_name = {"SDK_NAME": self.base.package}
                self.env.update(env_name)
                rc = self.run(["sh", os.path.join(dep.path, GATED), dep.path, requirement], dep.path, log)
                if rc != 0:
                    raise BumpError(f"{dep.name}: its gated script refused (rc {rc}); see {log}")
            else:
                os.remove(lock_path)
                rc = self.run(nimble + ["-y", "lock"], dep.path, log)
                if rc != 0 or not os.path.exists(lock_path):
                    raise BumpError(f"{dep.name}: nimble lock failed (rc {rc}); see {log}")
            new_lock = dep.lock()
            self.gate_addresses(dep, new_lock)
            self.gate_shared(dep, new_lock)
            self.gate_third_party(dep, old_lock, new_lock)
            self.gate_deps_list(dep, new_lock)
            rc = self.run(nimble + ["setup", "-l"], dep.path, log)
            if rc != 0:
                raise BumpError(f"{dep.name}: nimble setup -l failed (rc {rc}); see {log}")
            if not os.path.exists(os.path.join(dep.path, CHECK_INSTALLS)):
                raise BumpError(f"{dep.name}: no {CHECK_INSTALLS} to check its installs with (G436)")
            rc = self.run([self.a.nim, "r", "--hints:off", CHECK_INSTALLS], dep.path, log)
            if rc != 0:
                raise BumpError(f"{dep.name}: check_installs failed (rc {rc}); see {log}")
        except (BumpError, OSError) as e:
            with open(lock_path, "wb") as fh:
                fh.write(old_lock_bytes)
            # Every install the bump added: the base's, and those Nimble installed with it (its lock's).
            for d in set(os.listdir(pkgs2)) - before:
                shutil.rmtree(os.path.join(pkgs2, d))
            for d in olds:
                if not os.path.exists(os.path.join(pkgs2, d)):
                    shutil.move(os.path.join(moved, d), os.path.join(pkgs2, d))
            raise BumpError(f"{e} (its lock and the {self.base.package} installs are put back)") from None
        entry = new_lock["packages"][self.base.package]
        was = old_lock["packages"].get(self.base.package, {}).get("vcsRevision", "none")
        how = (
            f"from a clone of {self.base.name} at that commit whose origin is its address, never fetched"
            if not self.a.online
            else "against its pushed address, online"
        )
        return (
            f"Relock against {self.base.package} {entry['vcsRevision'][:12]}\n\n"
            f"nimble.lock as Nimble wrote it, {how}: {self.base.package} moves from {was[:12]} to\n"
            f"{entry['vcsRevision']}; every third-party pin is unchanged (D-5), so\n"
            f"nix/nimble-deps.json is current as it is, and check_installs passes.\n"
            f"Written by tools/extract/bump.py; nothing edited the lock.\n\n"
            "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>\n"
        )

    def gate_addresses(self, dep, lock):
        problems = []
        packages = lock.get("packages", {})
        if self.base.package not in packages:
            problems.append(f"no {self.base.package} entry")
        for name, entry in packages.items():
            url = entry.get("url", "")
            if packaging.ADDRESS.search(url) and not packaging.CANONICAL_NIMBLE.match(url):
                problems.append(f"{name}: {url!r} is not the one spelling of an address")
        entry = packages.get(self.base.package, {})
        if entry and entry.get("url") != self.address:
            problems.append(f"{self.base.package}: {entry.get('url')!r}, not its address {self.address}")
        if entry and not self.a.online and entry.get("vcsRevision") != self.base.head():
            problems.append(f"{self.base.package}: revision {entry.get('vcsRevision')}, not the clone's {self.base.head()}")
        for name in ("logos_sdk", "logos_core", "logos_daemon"):
            if name in packages and not packaging.CANONICAL_NIMBLE.match(packages[name].get("url", "")):
                problems.append(f"{name}: {packages[name].get('url')!r} names no address")
        if problems:
            raise BumpError(f"{dep.name}: the address gate: " + "; ".join(problems))

    def gate_shared(self, dep, lock):
        """[O2; L-2 rule 5] One revision of each of our packages per Nimble directory: an entry of ours
        that another of ours in this lock also locks names the revision that package's own lock names
        at its locked commit. So the daemon's SDK never runs ahead of (or behind) the one its core
        locks, and its `spectrace owners` sees the SDK and core as core's CI did."""
        ours = {n: e for n, e in lock.get("packages", {}).items() if packaging.ADDRESS.search(e.get("url", ""))}
        problems = []
        for upper, ue in sorted(ours.items()):
            rev = ue.get("vcsRevision", "")
            holder = self.checkouts.get(ue.get("url"))
            if holder is None:
                problems.append(f"{upper}: no checkout of {ue.get('url')} here to read its lock from")
                continue
            # The ones of ours in this lock that `upper` requires (its checkout's nimble file): only
            # those can its own lock name. The SDK requires none, so its lock is never read.
            lowers = [n for n, e in sorted(ours.items()) if n != upper and e.get("url") in holder.ours()]
            if not lowers:
                continue
            try:
                theirs = json.loads(git(holder.path, "show", f"{rev}:{LOCK}")).get("packages", {})
            except (BumpError, ValueError):
                problems.append(f"{upper}: no {LOCK} readable at {rev[:12]} in {holder.name}")
                continue
            for lower in lowers:
                le = ours[lower]
                if lower not in theirs:
                    continue
                want = theirs[lower].get("vcsRevision")
                if le.get("vcsRevision") != want:
                    problems.append(
                        f"{lower} at {le.get('vcsRevision')}, but {upper} {rev[:12]}'s lock names {want} (O2); "
                        f"an older {lower} install in nimbledeps/pkgs2 may be the one Nimble took"
                    )
        if problems:
            raise BumpError(f"{dep.name}: the O2 gate: " + "; ".join(problems))

    def gate_deps_list(self, dep, lock):
        path = os.path.join(dep.path, DEPS_LIST)
        if not os.path.exists(path):
            raise BumpError(f"{dep.name}: no {DEPS_LIST}, which Nix builds from beside the lock")
        with open(path, encoding="utf-8") as fh:
            pinned = json.load(fh)
        want = {
            n: (e.get("url"), e.get("vcsRevision"))
            for n, e in lock.get("packages", {}).items()
            if not packaging.ADDRESS.search(e.get("url", ""))
        }
        have = {n: (e.get("url"), e.get("rev")) for n, e in pinned.items()}
        problems = [f"{n}: missing" for n in sorted(set(want) - set(have))]
        problems += [f"{n}: not a third-party lock entry" for n in sorted(set(have) - set(want))]
        problems += [f"{n}: {have[n][1]} at {have[n][0]}, the lock {want[n][1]} at {want[n][0]}" for n in sorted(set(want) & set(have)) if want[n] != have[n]]
        if problems:
            raise BumpError(
                f"{dep.name}: {DEPS_LIST} is not current with the new lock (Fable §6.3): "
                + "; ".join(problems)
                + "; nix/update-nimble-deps.sh writes it"
            )

    def gate_third_party(self, dep, old, new):
        ours = {"nim", self.base.package} | {
            n for n, e in new.get("packages", {}).items() if packaging.ADDRESS.search(e.get("url", ""))
        } | {n for n, e in old.get("packages", {}).items() if packaging.ADDRESS.search(e.get("url", ""))}
        a = {n: e for n, e in old.get("packages", {}).items() if n not in ours}
        b = {n: e for n, e in new.get("packages", {}).items() if n not in ours}
        problems = [f"{n}: dropped" for n in sorted(set(a) - set(b))]
        problems += [f"{n}: added" for n in sorted(set(b) - set(a))]
        for n in sorted(set(a) & set(b)):
            for field in PIN_FIELDS:
                if a[n].get(field) != b[n].get(field):
                    problems.append(f"{n}.{field}: {a[n].get(field)} -> {b[n].get(field)}")
            if sorted(a[n].get("dependencies", [])) != sorted(b[n].get("dependencies", [])):
                problems.append(f"{n}.dependencies changed")
        if problems:
            raise BumpError(f"{dep.name}: a third-party pin moved (D-5): " + "; ".join(problems))


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("base", help="the base's checkout (logos-sdk-nim, logos-core-nim)")
    ap.add_argument("--workspace", help="where its dependents' checkouts are (default: beside it)")
    ap.add_argument("--address", help="the base's address (default: from the checkout's name)")
    ap.add_argument("--only", action="append", default=[], help="relock only this dependent (its directory name)")
    ap.add_argument("--online", action="store_true", help="let Nimble take the pushed address")
    ap.add_argument("--dry-run", action="store_true", help="say what would be done; change nothing")
    ap.add_argument("--nimble", default="nimble")
    ap.add_argument("--nim", default="nim")
    a = ap.parse_args()
    try:
        base = Checkout(a.base)
        address = a.address or address_of(base)
        if not packaging.CANONICAL_NIMBLE.match(address):
            raise BumpError(f"{address} is not an address in the one spelling")
        workspace = a.workspace or os.path.dirname(base.path)
        if base.dirty():
            raise BumpError(f"{base.name} has tracked changes: bump from a commit")
        if not os.path.exists(os.path.join(base.path, LOCK)) or git(base.path, "ls-files", LOCK).strip() == b"":
            raise BumpError(f"{base.name} has no committed {LOCK}: its own lock commit comes first")
        checkouts = workspace_checkouts(base, workspace)
        deps, skipped = dependents(base, address, checkouts, workspace, a.only)
        for c, why in skipped:
            print(f"bump: skip {c.name}: {why}")
        if not deps:
            raise BumpError(f"no checkout in {workspace} requires {address}" + (f" among {a.only}" if a.only else ""))
        for d in deps:
            if d.dirty():
                raise BumpError(f"{d.name} has tracked changes: bump onto a clean checkout")
            if d.commit_pins() and not os.path.exists(os.path.join(d.path, GATED)):
                raise BumpError(f"{d.name} pins {', '.join(d.commit_pins())} by commit and has no {GATED} (I128 §6a)")
            if not os.path.exists(os.path.join(d.path, LOCK)):
                raise BumpError(f"{d.name} has no {LOCK} to relock")
        print(f"bump: {base.package} at {base.head()[:12]} ({address}), {'online' if a.online else 'offline'}")
        for d in deps:
            how = "its gated script" if d.commit_pins() else "nimble lock"
            print(f"bump: {d.name}: install {base.package} from a clean clone, then {how}" if not a.online else f"bump: {d.name}: {how}, online")
        if a.dry_run:
            return 0
        work = tempfile.mkdtemp(prefix="bump-")
        failed = 0
        bump = Bump(base, address, a, checkouts)
        for d in deps:
            try:
                message = bump.one(d, work)
            except BumpError as e:
                failed += 1
                print(f"bump: {e}", file=sys.stderr)
                continue
            print(f"bump: {d.name}: relocked. Commit nimble.lock with:\n")
            print("\n".join("    " + line if line else "" for line in message.splitlines()))
        print(f"bump: logs and clones in {work}")
        return 1 if failed else 0
    except BumpError as e:
        print(f"bump: {e}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
