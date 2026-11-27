"""The lift's shared part: the path map and a tree to read (stepW2-X-plan §3, §5; X0.9).

[IMPL] `lift.py` and `compare.py` share only this module and `tools/lint/layers.py`'s Nim tokenizer:
the map's reading (which package takes a file, and where the file sits in the lifted repository)
and the source tree's reading (a git commit, or a directory for the flake check). Everything a lift
does to a file's content is lift.py's; compare.py checks it on its own.

A file's package comes from `tools/lint/xpkg.py`'s own rule over the same map, so the lint and the
lift cannot disagree on it: a planned `[[move]]` first, then each package's `take` and `drop`, a
`spec/mirrors/` file by its `spec/mirrors.toml` entry, and the `[shared]` files to every package. A
file two packages take goes to both (the two spec data files, which the lift splits by tag).

Then its place in the lifted repository: the package's `place` entry whose `from` covers it (the
longest wins; a `from` ending in `/` covers a directory), else the path it has. A `[[pending]]`
entry gives a file a package and a monorepo path a later step makes; a lift refuses while one is
left, and a dry run places the file as the step will.
"""

import fnmatch
import importlib.util
import os
import posixpath
import re
import subprocess
import sys
import tomllib

sys.dont_write_bytecode = True

HERE = os.path.dirname(os.path.abspath(__file__))
LINT = os.path.normpath(os.path.join(HERE, "..", "lint"))
MAP = "tools/restructure/liftmap.toml"
PACKAGES = ("sdk", "core", "daemon")
# The monorepo's search paths (its root `config.nims`); a lifted repository's are its map's.
SOURCE_SEARCH = ("src", "sdk/src")
# A directory walk of a tree that is not a checkout leaves these out, as xpkg's does.
SKIPPED_DIRS = {".git", "build", "nimbledeps", "nimcache", "node_modules", "__pycache__"}
SKIPPED_FILES = {".DS_Store", "nimble.paths", "nimble.develop"}
# The spec data the lift splits by each entry's `package` tag.
SPLIT = ("spec/mirrors.toml", "spec/pins.toml")
MIRRORS = "spec/mirrors/"
# The names by which Nim code finds its own source's place (Fable's review of X0.9-tools §1): a
# moved file that uses one must be a reviewed `[[selflocating]]` entry.
SELF_LOCATING = {"currentSourcePath", "instantiationInfo", "thisDir", "projectDir", "projectPath", "getProjectPath"}
# A climb from a path constant (planning, 2026-11-27, after the rehearsal's test_kit_dylib.nim:972):
# `C.parentDir` (and its chains), `parentDir(C)`, `C / ".."`, `C & "/.."`, and `splitPath`'s head
# or `parentDirs` over C, where C is a name defined from a self-locating name or from another
# such name (`sdkTestingDir`, `coreSrcDir`, G459's helpers, a suite's `repo`). An exported name
# counts in every file, any other in its own file only.
CLIMBS = {"parentDir", "parentDirs", "splitPath"}
DEFINITION = re.compile(r"^\s*(?:(?:const|let|var)\s+)?([A-Za-z_]\w*)(\*)?\s*(?::[^=]*)?=(?!=)(.*)$")


class LiftError(Exception):
    """A lift or a check that cannot go on; the message says why."""


def load_lint(name):
    """`tools/lint/<name>.py` as a module (layers, xpkg)."""
    spec = importlib.util.spec_from_file_location(name, os.path.join(LINT, name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


layers = load_lint("layers")
xpkg = load_lint("xpkg")
# [G434; W2-P §3.6] An address is typed only in a `requires` line and a flake input, which the lift
# writes: the map and the templates say `@SDK_URL@`, `@SDK_FLAKE@` and so on, and the account comes
# from lint-packaging's own constant, the one place that names it.
OWNER = load_lint("packaging").OWNER
SOURCE_REPOSITORY = "logos-core-nim"


def addresses(lmap):
    """The placeholders for our repositories' addresses: `<P>_URL` (a `requires` line's) and
    `<P>_FLAKE` (a flake input's) for each package, and `SOURCE_ADDRESS`, the monorepo's."""
    out = {"SOURCE_ADDRESS": f"https://github.com/{OWNER}/{SOURCE_REPOSITORY}"}
    for name in PACKAGES:
        repository = lmap.conf(name).get("repository")
        if repository:
            out[name.upper() + "_URL"] = f"https://github.com/{OWNER}/{repository}"
            out[name.upper() + "_FLAKE"] = f"github:{OWNER}/{repository}"
    return out


def covers(entry, path):
    """A map entry covers `path`: a directory entry (ending in `/`, or "") or the path itself."""
    return entry == "" or (entry.endswith("/") and path.startswith(entry)) or path == entry


def git(repo, *args, data=None):
    run = subprocess.run(["git", "-C", repo, *args], input=data, capture_output=True)
    if run.returncode != 0:
        raise LiftError(f"git {' '.join(args)}: {run.stderr.decode(errors='replace').strip()}")
    return run.stdout


class Source:
    """A tree's files, each with its git mode: a commit's (`--src` and a commit) or a directory's.

    A directory that is a checkout lists its tracked files (`git ls-files`); any other directory is
    walked, without build outputs, as the flake's `self` is.
    """

    def __init__(self, repo=None, commit=None, tree=None):
        self.files = {}
        self._data = {}
        if tree is not None:
            self.root = os.path.abspath(tree)
            self.commit = None
            self.label = "tree " + self.root
            self._read_tree()
        else:
            self.root = os.path.abspath(repo)
            self.commit = git(self.root, "rev-parse", "--verify", commit + "^{commit}").decode().strip()
            self.label = self.commit
            self._read_commit()
        self.dirs = set()
        for path in self.files:
            parts = path.split("/")[:-1]
            for i in range(1, len(parts) + 1):
                self.dirs.add("/".join(parts[:i]))

    def _read_commit(self):
        listing = git(self.root, "ls-tree", "-r", "-z", "--full-tree", self.commit)
        blobs = []
        for entry in listing.split(b"\0"):
            if not entry:
                continue
            meta, path = entry.split(b"\t", 1)
            mode, kind, sha = meta.decode().split()
            if kind != "blob":
                raise LiftError(f"{path.decode()}: a {kind} entry; the lift takes files only")
            self.files[path.decode()] = mode
            blobs.append(sha)
        out = git(self.root, "cat-file", "--batch", data="\n".join(blobs).encode() + b"\n")
        i = 0
        for path in self.files:
            header_end = out.index(b"\n", i)
            size = int(out[i:header_end].split()[2])
            self._data[path] = out[header_end + 1 : header_end + 1 + size]
            i = header_end + 1 + size + 1

    def _read_tree(self):
        if os.path.isdir(os.path.join(self.root, ".git")) or os.path.isfile(os.path.join(self.root, ".git")):
            listed = git(self.root, "ls-files", "-z").decode().split("\0")
            paths = [p for p in listed if p and os.path.lexists(os.path.join(self.root, p))]
        else:
            paths = []
            for directory, subdirs, names in os.walk(self.root):
                subdirs[:] = sorted(d for d in subdirs if d not in SKIPPED_DIRS and not d.startswith("result"))
                for name in sorted(names):
                    if name.startswith("._") or name in SKIPPED_FILES:
                        continue
                    paths.append(os.path.relpath(os.path.join(directory, name), self.root).replace(os.sep, "/"))
        for path in sorted(paths):
            full = os.path.join(self.root, path)
            if os.path.islink(full):
                self.files[path] = "120000"
            else:
                self.files[path] = "100755" if os.access(full, os.X_OK) else "100644"

    def read(self, path):
        if path not in self.files:
            raise LiftError(f"{path}: not in {self.label}")
        if path not in self._data:
            full = os.path.join(self.root, path)
            if self.files[path] == "120000":
                self._data[path] = os.readlink(full).encode()
            else:
                with open(full, "rb") as fh:
                    self._data[path] = fh.read()
        return self._data[path]

    def text(self, path):
        return self.read(path).decode("utf-8")

    def exists(self, path):
        """A file, or a directory that holds one."""
        path = path.rstrip("/")
        return path in self.files or path in self.dirs or path == ""


def is_text(data):
    if b"\0" in data:
        return False
    try:
        data.decode("utf-8")
    except UnicodeDecodeError:
        return False
    return True


class LiftMap:
    """The path map at one tree: each file's packages, and each package's files at their places."""

    def __init__(self, data, source):
        self.data = data
        self.source = source
        mirrors = {}
        if "spec/mirrors.toml" in source.files:
            for m in tomllib.loads(source.text("spec/mirrors.toml")).get("mirror", []):
                mirrors[m["out"]] = m.get("package", "none")
        self.mirror_package = mirrors
        self.owner = xpkg.packages_of(sorted(source.files), data, mirrors)
        self.shared = set(data.get("shared", {}).get("files", []))
        self.pending = list(data.get("pending", []))
        self.moves = list(data.get("move", []))
        self.selflocating = list(data.get("selflocating", []))
        for entry in self.selflocating:
            for key in ("file", "text", "verdict", "reason"):
                if key not in entry:
                    raise LiftError(f"a [[selflocating]] entry has no `{key}`: {entry}")
            if entry["verdict"] not in ("sound", "harmless", "unsound"):
                raise LiftError(f"[[selflocating]] {entry['file']}: verdict {entry['verdict']!r}")
            if entry["verdict"] == "unsound" and "step" not in entry:
                raise LiftError(f"[[selflocating]] {entry['file']}: an unsound site names the step that fixes it")
        self.ambiguous = {}
        for entry in data.get("ambiguous", []):
            for key in ("file", "token", "reads", "reason"):
                if key not in entry:
                    raise LiftError(f"an [[ambiguous]] entry has no `{key}`: {entry}")
            if entry["reads"] not in ("root", "dir", "package"):
                raise LiftError(f"[[ambiguous]] {entry['file']}: reads {entry['reads']!r}, not root, dir or package")
            self.ambiguous[(entry["file"], entry["token"])] = entry
        for entry in self.pending:
            for key in ("file", "package", "to", "step"):
                if key not in entry:
                    raise LiftError(f"a [[pending]] entry has no `{key}`: {entry}")
            if entry["package"] not in PACKAGES:
                raise LiftError(f"[[pending]] {entry['file']}: no package {entry['package']!r}")

    def package(self, name):
        """The package's table: `take` and `drop`, which xpkg reads too."""
        if name not in PACKAGES:
            raise LiftError(f"no package {name!r}: one of {', '.join(PACKAGES)}")
        return self.data.get(name, {})

    def conf(self, name):
        """The package's `[<package>.lift]` table: what only the lift reads."""
        return self.package(name).get("lift", {})

    def takers(self, path):
        """The packages a file goes to, before any pending entry."""
        if path.startswith(MIRRORS):
            tag = self.mirror_package.get(path[len(MIRRORS) :])
            return [tag] if tag in PACKAGES else []
        if path in self.shared:
            # A shared file goes to every package but one whose `drop` names it (the daemon has
            # no Windows script).
            return [p for p in PACKAGES if not any(covers(d, path) for d in self.package(p).get("drop", []))]
        after = xpkg.moved(self.moves, path)
        return [
            p
            for p in PACKAGES
            if any(covers(t, after) for t in self.package(p).get("take", []))
            and not any(covers(d, after) for d in self.package(p).get("drop", []))
        ]

    def unassigned(self):
        return sorted(p for p in self.source.files if not self.takers(p))

    def taken_twice(self):
        """Files two packages take that are neither shared nor split by tag."""
        return sorted(
            p
            for p in self.source.files
            if len(self.takers(p)) > 1 and p not in self.shared and p not in SPLIT
        )

    def place(self, name, path):
        """Where `path` (a monorepo path of package `name`) sits in the lifted repository."""
        best = None
        for rule in self.conf(name).get("place", []):
            if covers(rule["from"], path) and (best is None or len(rule["from"]) > len(best["from"])):
                best = rule
        return path if best is None else best["to"] + path[len(best["from"]) :]

    def roots(self, name):
        """{path: writer} of the package's root files (Fable's review §6.1): `lift`, `overlay`, or
        the tool that writes the file into the import commit beyond the lift."""
        entries = self.conf(name).get("root")
        if not entries:
            raise LiftError(f"[{name}.lift] has no `root` list: each root file and who writes it")
        out = {}
        for e in entries:
            if not e.get("path") or not e.get("by"):
                raise LiftError(f"[{name}.lift] root entry {e}: needs `path` and `by`")
            if e["path"] in out:
                raise LiftError(f"[{name}.lift] root lists {e['path']} twice")
            out[e["path"]] = e["by"]
        return out

    def package_dir(self, name):
        """The monorepo directory a package's own paths are read from: its nimble file's."""
        nimble = self.conf(name)["package"] + ".nimble"
        found = [p for p in self.source.files if posixpath.basename(p) == nimble and name in self.takers(p)]
        if len(found) != 1:
            raise LiftError(f"{name}: {len(found)} files named {nimble} in the package, not 1")
        return posixpath.dirname(found[0])

    def place_dir(self, name, path):
        """Where directory `path` sits, or None when the lift puts it at the root (no name)."""
        placed = self.place(name, path.rstrip("/") + "/")
        return placed.rstrip("/") or None

    def files_of(self, name, dry_run=False, keep_daemon=False):
        """{monorepo path: lifted path} for package `name`, and the pending entries it used.

        `dry_run` places a pending file as its step will; otherwise a pending entry refuses the
        lift. `keep_daemon` (core only) keeps the daemon's files where they are: core's commit 1.
        """
        pending = {e["file"]: e for e in self.pending}
        moved = {m["from"]: m for m in self.moves if not m["from"].endswith("/")}
        used = []
        out = {}
        for path in sorted(self.source.files):
            if path in pending:
                entry = pending[path]
                used.append(entry)
                if entry["package"] == name:
                    out[path] = self.place(name, entry["to"])
                continue
            takers = self.takers(path)
            if self.moves and xpkg.moved(self.moves, path) != path:
                used.append({"file": path, "step": "a planned [[move]]", **moved.get(path, {})})
                if name in takers:
                    out[path] = self.place(name, xpkg.moved(self.moves, path))
                continue
            if name in takers:
                out[path] = self.place(name, path)
            elif keep_daemon and name == "core" and "daemon" in takers:
                out[path] = path
        if used and not dry_run:
            listed = ", ".join(f"{e['file']} ({e['step']})" for e in used)
            raise LiftError(f"the map still has pending places: {listed}; lift after the step, or --dry-run")
        return out, used

    def path_constants(self):
        """The names that hold a path found from a source's own place: ({exported name: anchors},
        {file: {name: anchors}}), over every Nim file of the tree. A name's anchors are the files
        whose places its value follows: its own file when it is defined from a self-locating name,
        and the anchors of each such name it is defined from."""
        if getattr(self, "_constants", None) is not None:
            return self._constants
        texts = {}
        for path in sorted(self.source.files):
            if path.endswith((".nim", ".nims")) and self.source.files[path] != "120000":
                data = self.source.read(path)
                if is_text(data):
                    texts[path] = data.decode("utf-8")
        exported, local = {}, {p: {} for p in texts}
        changed = True
        while changed:
            changed = False
            for path, text in texts.items():
                for line in text.splitlines():
                    m = DEFINITION.match(line)
                    if not m:
                        continue
                    name, star, rhs = m.groups()
                    anchors = set()
                    for word in names_in(layers.tokenize(rhs)):
                        if word in SELF_LOCATING:
                            anchors.add(path)
                        anchors |= local[path].get(word, set()) | exported.get(word, set())
                    if not anchors:
                        continue
                    into = exported if star else local[path]
                    if not anchors <= into.get(name, set()):
                        into[name] = into.get(name, set()) | anchors
                        changed = True
        self._constants = (exported, local)
        return self._constants

    def sites(self, mapping):
        """The self-locating sites of the files `mapping` holds: ([(file, line, text, entry)], the
        entries of those files that match no site). `entry` is None for an unlisted site.

        A self-locating name is a site in a file the lift moves. A climb from a path constant is a
        site in a file the lift moves, and in any of the package's files when one of the constant's
        anchors moves or is another package's (installed after the lift, with its own layout)."""
        listed = {}
        for e in self.selflocating:
            listed.setdefault((e["file"], e["text"]), e)
        exported, local = self.path_constants()
        moved = {s for s, d in mapping.items() if s != d}
        used, found = set(), []
        for src in sorted(mapping):
            if not src.endswith((".nim", ".nims")) or self.source.files[src] == "120000":
                continue
            data = self.source.read(src)
            if not is_text(data):
                continue
            text = data.decode("utf-8")
            constants = {**exported, **local.get(src, {})}
            if not any(name in text for name in SELF_LOCATING) and not any(c in text for c in constants):
                continue
            lines = text.splitlines()
            tokens = [t for t in layers.tokenize(text) if t[0] != "nl"]
            seen = set()

            def site(line):
                if line not in seen:
                    seen.add(line)
                    key = (src, lines[line - 1].strip())
                    used.add(key)
                    found.append((src, line, key[1], listed.get(key)))

            for j, (kind, word, line, _, _) in enumerate(tokens):
                if kind != "id" or (j and tokens[j - 1][1] == "."):
                    continue
                if word in SELF_LOCATING and src in moved:
                    site(line)
                elif word in constants and climbs(tokens, j):
                    if src in moved or any(a in moved or a not in mapping for a in constants[word]):
                        site(line)
        stale = [e for (f, t), e in listed.items() if f in mapping and (f, t) not in used]
        return found, stale

    def search(self, name):
        """The lifted repository's own search paths (its `config.nims`), from the map."""
        return list(self.conf(name).get("search", []))

    def edits(self, name, path):
        """The map's exact edits of one monorepo file, in order."""
        return [e for e in self.conf(name).get("edit", []) if e["file"] == path]

    def monorepo_form(self, name):
        """The package's files whose paths stay in the monorepo's form (`monorepo_form`): a reader
        resolves them through each package's root, as `spectrace pending` does for the re-pin's
        records (X0.7). The lift copies them as they are, and compare reports none of their
        paths. Each must be a text file the package takes, neither split nor edited."""
        files = list(self.conf(name).get("monorepo_form", []))
        for f in files:
            if f not in self.source.files or name not in self.takers(f):
                raise LiftError(f"[{name}.lift] monorepo_form names {f}, which is not a file of the package")
            if f in SPLIT or self.edits(name, f):
                raise LiftError(f"[{name}.lift] monorepo_form names {f}, which the lift splits or edits")
        return set(files)

    def generated(self, name):
        return list(self.conf(name).get("generated", []))

    def overlay(self, name, keep_daemon=False):
        """{lifted path: monorepo path} of the package's overlay files, copied as they are. Core's
        commit 1 (`--keep-daemon`) reads `overlay_keep_daemon` when the map gives one: its files
        must hold with the daemon still in the tree."""
        conf = self.conf(name)
        root = conf.get("overlay_keep_daemon") if keep_daemon and conf.get("overlay_keep_daemon") else conf.get("overlay")
        if not root:
            return {}
        root = root.rstrip("/") + "/"
        return {p[len(root) :]: p for p in self.source.files if p.startswith(root)}

    def nimble(self, name):
        return self.conf(name).get("nimble", {})

    def matches(self, patterns, path):
        return any(fnmatch.fnmatchcase(path, p) for p in patterns)


def load_map(source, map_path=None):
    """The path map: `map_path` if given, else the tree's own `tools/restructure/liftmap.toml`."""
    if map_path:
        with open(map_path, "rb") as fh:
            return LiftMap(tomllib.load(fh), source)
    if MAP not in source.files:
        raise LiftError(f"{source.label} has no {MAP}")
    return LiftMap(tomllib.loads(source.text(MAP)), source)


def under_checkout(path):
    """The nearest directory at or above `path` that a lifted tree must not sit under: a checkout,
    or one holding a `config.nims` or a `nimble.paths`, which Nim and Nimble read from every parent
    (stepW2-X-spike §0). None when there is none."""
    here = os.path.abspath(path)
    while True:
        for marker in (".git", "config.nims", "nimble.paths"):
            if os.path.lexists(os.path.join(here, marker)):
                return os.path.join(here, marker)
        parent = os.path.dirname(here)
        if parent == here:
            return None
        here = parent


def names_in(tokens):
    """The identifiers of `tokens` that are not a field (after a `.`)."""
    return [w for n, (k, w, *_) in enumerate(tokens) if k == "id" and not (n and tokens[n - 1][1] == ".")]


def climbs(tokens, j):
    """Whether the name at `tokens[j]` is climbed: `.parentDir` (`.parentDirs`, `.splitPath`), an
    argument of `parentDir(`, `parentDirs(` or `splitPath(`, or joined with a `..` string."""
    after, before = tokens[j + 1 : j + 3], tokens[max(0, j - 2) : j]
    if len(after) == 2 and after[0][1] == "." and after[1][1] in CLIMBS:
        return True
    if len(after) == 2 and after[0][1] in ("/", "&") and after[1][0] == "str":
        if after[1][1].strip('"').lstrip("/").startswith(".."):
            return True
    return len(before) == 2 and before[0][1] in CLIMBS and before[1][1] == "("


def norm(path):
    path = posixpath.normpath(path)
    return "" if path == "." else path
