#!/usr/bin/env python3
"""Checks a lifted package tree against the monorepo commit it came from (X0.9).

  python3 -I tools/extract/compare.py <sdk|core|daemon> <commit> <lifted> [--src REPO] [--map FILE]
                                      [--dry-run] [--keep-daemon] [--tsv FILE]
  python3 -I tools/extract/compare.py <package> --tree DIR <lifted> ...
  python3 -I tools/extract/compare.py <package> <commit> <checkout> --lifted-rev REV ...

[IMPL; stepW2-X-plan §5; X0.9] A check of lift.py, not a second run of it: it shares only the path
map's reading (`liftlib.py`) and `layers.py`'s Nim tokenizer, and decides on its own what a lifted
file may differ in. Each file the map gives the package gets a verdict:

  same       its bytes and its mode are the monorepo file's
  rewritten  as many lines, and each line that differs differs only in path tokens: a run of
             path characters, or in Nim a run of strings joined by `/` (`"sdk" / "tests"`). Each
             token pair must name the same file: the monorepo token resolves at <commit> to P, the
             lifted token in the lifted tree to Q, each by its own side's rule (an import: the
             file's directory, then that side's search paths; `./`, `../`, a Markdown link and a
             C include: the file's directory; any other: the root, then the file's directory),
             and the map places P at Q
  edited     the map's edits applied to the monorepo text, then as `rewritten`; then what the
             edit is for. A nimble file installs, under Nimble's rules, the files the monorepo's
             installs at their places (plus the map's `install_added`), each at the same path in
             the install; its version, `bin`, `namedBin` and third-party requirements are the
             monorepo's, and our packages' requirements are exactly the map's `bases`, by
             address, one minor version each. `config.nims`'s search paths are the map's `search`
  split      `spec/mirrors.toml` and `spec/pins.toml`: lines kept in order, the preamble whole, and
             the entries exactly the monorepo's whose `package` is this one; `spec/mirrors/` holds
             those entries' files, byte for byte
  generated  the map's template, each placeholder filled with its value: an address, the
             package's names, or one of the monorepo flake's input URLs
  overlay    the overlay file's bytes
  added, written  (against the import commit, `--lifted-rev`) a root file the map's `root` list
             says a tool writes into the commit beyond the lift (a lock, `nix/nimble-deps.json`):
             it must be there, and it is the one file that may differ from the lift's output

Findings fail the check (exit 1): a file missing or extra; a mode changed; a line that differs
outside path tokens; a token pair naming different files; a split, edit or template that does not
hold; and a path naming one of the package's moved files, left as it was in a file the lift keeps
true (Nim, C, Markdown, TOML, the nimble file...). Reported, not failing (notes): such a path
in a file the lift copies unchanged (`.py`, `.sh`, `.nix`, `.yml`...); a path naming a directory
the lift puts at the root, which has no name there; a relative path or a citation naming another
package's file, which xpkg's lists and the rehearsal judge; and one that names a different file in
the lifted tree than it did in the monorepo. `--tsv` writes every verdict and note.

Fable's review of X0.9-tools: equal bytes are not the same file where a moved file finds paths
from its own place, so each such site must be a reviewed `[[selflocating]]` entry (§1), and so
must a climb (`.parentDir`, `/ ".."`, `splitPath`) from a name defined from one, in a moved file or
wherever that name's own place moves or is another package's (planning, after the rehearsal); a token
that names one file from the root and another from its directory, or another package's file in the
monorepo and one of this package's after the lift (a shadow), is a finding until an
`[[ambiguous]]` entry says how it reads (§2); what is beside a path (`:42`, `#anchor`) is a
separator or a run of its own and must be equal. Not visible to any rule, and so left to the
rehearsal's build and suites: a path built from parts that are not adjacent (`"sdk" & "/src"`, a
variable between them), and a moved path after a compiler flag (`-Isdk/src/...`), which is
reported as `embedded` and not judged. A generated file that holds its own path is judged by the
rehearsal's currency suites, not here.
"""

import argparse
import os
import posixpath
import re
import sys
import tomllib

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import liftlib  # noqa: E402
from liftlib import LiftError, norm  # noqa: E402

layers = liftlib.layers

# The files whose paths the lift keeps true; any other text file is copied as it is.
# A CDDL document is copied as it is (lift.py's CITED): its bytes are a contract's. So is lcn-gen's
# output (liftlib.LCN_GEN), which embeds them.
KEPT_TRUE = (".nim", ".nims", ".c", ".h", ".S", ".md", ".toml", ".txt", ".exports", ".map", ".nimble", ".cfg")
NIM = (".nim", ".nims")
C = (".c", ".h", ".S")
RUN = re.compile(r"[\w./-]+")
CINCLUDE = re.compile(r'\s*#\s*include\s*"$')
PLACEHOLDER = re.compile(r"@([A-Z][A-Z0-9_]*)@")
NIMBLE_FIELD = re.compile(
    r'^[ \t]*(srcDir|installDirs|installFiles|installExt|skipDirs|skipFiles|skipExt|bin|version)\s*=\s*(@\[.*?\]|"[^"]*")',
    re.M | re.S,
)
NAMED_BIN = re.compile(r'^[ \t]*namedBin\[\s*"([^"]+)"\s*\]\s*=\s*"([^"]*)"', re.M)
BIN_ADD = re.compile(r"^[ \t]*bin\.add\s*(.*)$", re.M)
REQUIRES = re.compile(r"^[ \t]*requires\s+(.*)$", re.M)
QUOTED = re.compile(r'"([^"]*)"')
RANGE = re.compile(r"^>=\s*(\d+)\.(\d+)\.0\s*&\s*<\s*(\d+)\.(\d+)\.0$")
PATH_SWITCH = re.compile(r'^[ \t]*switch\(\s*"path"\s*,\s*thisDir\(\)\s*(?:&\s*"([^"]*)"\s*)?\)', re.M)
THISDIR_PATH = re.compile(r'thisDir\(\)\s*&\s*"/([^"]+)"')
FLAG = re.compile(r"^(?:-[A-Za-z]|--?[A-Za-z][\w-]*[:=])(?=[\w.])")


class Lifted:
    """Every file of a lifted tree, as git would record it: nothing is left out but `.git`."""

    def __init__(self, root):
        self.root = os.path.abspath(root)
        self.files = {}
        if not os.path.isdir(self.root):
            raise LiftError(f"{root} is not a directory")
        for directory, subdirs, names in os.walk(self.root):
            subdirs[:] = sorted(d for d in subdirs if d != ".git" and not os.path.islink(os.path.join(directory, d)))
            linked = [d for d in os.listdir(directory) if os.path.islink(os.path.join(directory, d))]
            for name in sorted(set(names) | set(linked)):
                full = os.path.join(directory, name)
                path = os.path.relpath(full, self.root).replace(os.sep, "/")
                if os.path.islink(full):
                    self.files[path] = "120000"
                else:
                    self.files[path] = "100755" if os.access(full, os.X_OK) else "100644"
        self.dirs = dirs_of(self.files)

    def read(self, path):
        full = os.path.join(self.root, path)
        if self.files[path] == "120000":
            return os.readlink(full).encode()
        with open(full, "rb") as fh:
            return fh.read()


def dirs_of(files):
    out = set()
    for path in files:
        parts = path.split("/")[:-1]
        for i in range(1, len(parts) + 1):
            out.add("/".join(parts[:i]))
    return out


# -- a line's tokens ------------------------------------------------------------------------------


class Segmenter:
    """A file's lines as separators and runs (`(value, context)`), so two lines can be told apart
    only where a run differs. A run is a stretch of path characters; in Nim, a plain string, or
    strings joined by `/` on one line, is one run whose value is the joined path. The context
    says how the run is read: `import`, `dir` (relative to the file) or `plain`."""

    def __init__(self, path, text):
        self.path = path
        self.text = text
        self.lines = text.splitlines(keepends=True)
        self.starts = []
        at = 0
        for line in self.lines:
            self.starts.append(at)
            at += len(line)
        self.imports = []
        self.strings = {}
        if path.endswith(NIM):
            self._nim()

    def _nim(self):
        for statement in layers.statements(self.text):
            self.imports += [(e["start"], e["end"]) for e in statement["items"]]
        toks = layers.tokenize(self.text)
        i = 0
        while i < len(toks):
            if not self._pathlike(toks[i]):
                i += 1
                continue
            pieces, j = [toks[i]], i
            while (
                j + 2 < len(toks)
                and toks[j + 1][0] == "op"
                and toks[j + 1][1] == "/"
                and self._pathlike(toks[j + 2])
                and toks[j + 2][2] == toks[i][2]
            ):
                pieces.append(toks[j + 2])
                j += 2
            texts = [self.text[t[3] + 1 : t[4] - 1] for t in pieces]
            value = "/".join(t.strip("/") if k else t.rstrip("/") for k, t in enumerate(texts))
            if texts[-1].endswith("/") and value:
                value += "/"
            self.strings[pieces[0][3]] = (pieces[-1][4], value)
            i = j + 1

    def _pathlike(self, tok):
        """A one-line `"..."` with no blank and no escape: a string that can be a path."""
        kind, _, _, start, end = tok
        if kind != "str" or self.text[start] != '"' or self.text.startswith('"""', start):
            return False
        if start > 0 and (self.text[start - 1].isalnum() or self.text[start - 1] == "_"):
            return False
        inner = self.text[start + 1 : end - 1]
        return end - start >= 2 and self.text[end - 1] == '"' and not re.search(r"[\s\\]", inner)

    def in_import(self, offset):
        return any(a <= offset < b for a, b in self.imports)

    def context(self, line, col, value):
        if self.in_import(self.starts[line] + col):
            return "import"
        if value.startswith(("./", "../")):
            return "dir"
        before = self.lines[line][:col]
        if self.path.endswith(".md") and before.endswith("]("):
            return "dir"
        if self.path.endswith(C) and CINCLUDE.fullmatch(before):
            return "dir"
        return "plain"

    def segments(self, line):
        """[("sep", text) | ("run", value, context, text)] of line `line` (0-based)."""
        text = self.lines[line]
        base = self.starts[line]
        out, col = [], 0
        while col < len(text):
            joined = self.strings.get(base + col)
            if joined is not None and joined[0] <= base + len(text):
                end, value = joined
                out.append(("sep", '"'))
                ctx = "import" if self.in_import(base + col) else ("dir" if value.startswith(("./", "../")) else "plain")
                out.append(("run", value, ctx, text[col : end - base]))
                out.append(("sep", '"'))
                col = end - base
                continue
            m = RUN.match(text, col)
            if m:
                out.append(("run", m.group(0), self.context(line, col, m.group(0)), m.group(0)))
                col = m.end()
                continue
            nxt = col + 1
            while nxt < len(text) and not RUN.match(text, nxt) and (base + nxt) not in self.strings:
                nxt += 1
            out.append(("sep", text[col:nxt]))
            col = nxt
        return out


# -- the check --------------------------------------------------------------------------------------


class Compare:
    def __init__(self, source, lmap, name, lifted, dry_run=False, keep_daemon=False, commit=False):
        self.commit = commit  # `lifted` is the import commit's tree, not lift.py's output
        self.src = source
        self.m = lmap
        self.name = name
        self.out = lifted
        self.mapping, self.pending = lmap.files_of(name, dry_run=dry_run, keep_daemon=keep_daemon)
        self.keep_daemon = keep_daemon
        # Core's commit 1: the daemon's own files stay as they are; the shared ones are core's.
        self.kept = {s for s in self.mapping if keep_daemon and "core" not in lmap.takers(s)}
        self.own = {s: d for s, d in self.mapping.items() if s not in self.kept}
        self.own_dirs = dirs_of(self.own)
        self.kept_dirs = dirs_of(self.kept) - self.own_dirs
        self.src_search = list(liftlib.SOURCE_SEARCH)
        self.out_search = [norm(s) for s in lmap.search(name)]
        self.pkgdir = lmap.package_dir(name)
        self.form = lmap.monorepo_form(name)
        self.dry_run = dry_run
        self.ambiguous_used, self.ambiguous_seen = set(), set()
        self.rows = []  # (path, verdict, detail)
        self.findings = 0
        self.notes = 0

    # -- reporting

    def finding(self, path, kind, detail):
        self.findings += 1
        self.rows.append((path, "FINDING " + kind, detail))

    def note(self, path, kind, detail):
        self.notes += 1
        self.rows.append((path, "note " + kind, detail))

    def verdict(self, path, kind, detail=""):
        self.rows.append((path, kind, detail))

    # -- names

    def resolve(self, tree, search, here, value, ctx):
        """("f" | "d", path) that `value`, read in file `here`, names in `tree`; None if nothing."""
        if not value or value.startswith("/") or value.startswith(("std/", "pkg/")):
            return None
        directory = posixpath.dirname(here)
        if ctx == "import":
            bases = [directory] + ([] if value.startswith(".") else search)
            names = [value] if value.endswith("/") else [value if value.endswith(".nim") else value + ".nim"]
        elif ctx == "dir":
            bases, names = [directory], [value]
        elif ctx == "root":
            bases, names = [""], [value]
        else:
            bases, names = ["", directory], [value]
        for base in bases:
            for name in names:
                p = posixpath.normpath(posixpath.join(base, name))
                if p == ".":
                    p = ""
                if p == ".." or p.startswith("../"):
                    continue
                if p in tree.files:
                    return ("f", p)
                if p in tree.dirs or (p == "" and value.endswith("/")):
                    return ("d", p)
        return None

    def placed(self, named):
        """Where the lift puts a monorepo file or directory of this package; None if not its."""
        kind, p = named
        if kind == "f":
            return self.own.get(p)
        if p == "" or p in self.own_dirs:
            return self.m.place_dir(self.name, p) or ""
        return None

    def names(self, value, ctx, here, side, key):
        """(what `value` names, the trailing dots left over); `key` is (source file, source
        token, lifted file), which an [[ambiguous]] entry is looked up by."""
        tree, search = (self.src, self.src_search) if side == "src" else (self.out, self.out_search)
        tries = (value, value.rstrip(".")) if value.endswith(".") and ctx != "import" else (value,)
        for v in dict.fromkeys(tries):
            entry = self.m.ambiguous.get((key[0], v)) if ctx == "plain" else None
            if entry is not None:
                found = self.read_as(tree, search, here, v, entry["reads"], side)
                if found is not None:
                    self.ambiguous_used.add((key[0], v))
                    return found, value[len(v) :]
                continue
            found = self.resolve(tree, search, here, v, ctx)
            if found is not None:
                if ctx == "plain":
                    found = self.settle(tree, search, here, v, found, side, key)
                return found, value[len(v) :]
        return None, ""

    def read_as(self, tree, search, here, value, reads, side):
        """A plain run read as its [[ambiguous]] entry says. `package` is the package's directory
        in the monorepo; in the lifted tree that directory is the root."""
        if reads == "package":
            if side == "out":
                return self.resolve(tree, search, here, value, "root")
            return self.resolve(tree, search, posixpath.join(self.pkgdir, "-"), value, "dir")
        return self.resolve(tree, search, here, value, reads)

    def settle(self, tree, search, here, value, found, side, key):
        """Fable's review §2: a plain run that names one file from the root and another from its
        file's directory is read as its [[ambiguous]] entry says; unlisted, it is a finding."""
        root = self.resolve(tree, search, here, value, "root")
        local = self.resolve(tree, search, here, value, "dir")
        if root is None or local is None or root == local:
            return found
        if (key, side) not in self.ambiguous_seen:
            self.ambiguous_seen.add((key, side))
            where = "the monorepo" if side == "src" else "the lifted tree"
            self.finding(key[2], "ambiguous", f"`{value}` in {where} names {root[1] or '/'} from the root and {local[1]} from {here}'s directory; no [[ambiguous]] entry says which")
        return found

    def same_file(self, a, b, src_path, dst_path):
        """None when run `a` (monorepo) and run `b` (lifted) name the same file, else why not."""
        key = (src_path, a[1], dst_path)
        pa, sa = self.names(a[1], a[2], src_path, "src", key)
        pb, sb = self.names(b[1], b[2], dst_path, "out", key)
        if pa is None:
            return f"`{a[1]}` -> `{b[1]}`: the source's names no file, so the text changed"
        if pb is None:
            return f"`{b[1]}` names nothing in the lifted tree"
        if sa != sb:
            return f"`{a[1]}` and `{b[1]}` end differently"
        want = self.placed(pa)
        if want is None:
            return f"`{a[1]}` names {pa[1]}, not the package's, and was respelled to `{b[1]}`"
        if pb[0] != pa[0] or pb[1] != want:
            return f"`{a[1]}` names {pa[1]} (placed at {want or '/'}), `{b[1]}` names {pb[1] or '/'}"
        return None

    def unchanged(self, run, src_path, dst_path, kept_true):
        """A run the lift left as it was: does it still name what it named?"""
        value, ctx = run[1], run[2]
        if "/" not in value.rstrip("/").rstrip("."):
            return
        key = (src_path, value, dst_path)
        pa, _ = self.names(value, ctx, src_path, "src", key)
        if pa is None:
            self.embedded(value, src_path, dst_path)
            return
        want = self.placed(pa)
        pb, _ = self.names(value, ctx, dst_path, "out", key)
        if want is not None:
            if pb is not None and pb[0] == pa[0] and pb[1] == want:
                return
            if want == "":
                self.note(dst_path, "root-dir", f"`{value}` names {pa[1]}/, which the lift puts at the root")
            elif kept_true:
                self.finding(dst_path, "stale", f"`{value}` names {pa[1]}, now at {want}; left as it was")
            else:
                self.note(dst_path, "stale-copied", f"`{value}` names {pa[1]}, now at {want} (a file the lift copies)")
            return
        if pa[1] in self.kept or (pa[0] == "d" and pa[1] in self.kept_dirs):
            return
        if ctx == "import" and not value.startswith("."):
            return  # another package's module by its package path: its install provides it
        if pb is None:
            self.note(dst_path, "foreign", f"`{value}` names {pa[1]}, another package's")
            return
        # Fable's review §2: the same text names another package's file in the monorepo and
        # one of this package's after the lift, even at the same path. An [[ambiguous]] entry
        # that reads it from the root says the text names its owner (a note), or names the
        # step that rewords it.
        entry = self.m.ambiguous.get((src_path, value)) if ctx == "plain" else None
        said = f"`{value}` names {pa[1]}, another package's, in the monorepo, and the lifted tree's {pb[1] or '/'}"
        if entry is not None and "step" in entry:
            (self.note if self.dry_run else self.finding)(dst_path, "shadow", f"{said}; reworded by {entry['step']}")
        elif entry is not None:
            self.note(dst_path, "foreign", f"`{value}` names {pa[1]}, another package's, and says so: {entry['reason'][:100]}")
        elif kept_true:
            self.finding(dst_path, "shadow", f"{said}; an [[ambiguous]] entry says how it reads")
        else:
            self.note(dst_path, "shadow-copied", f"{said} (a file the lift copies)")

    def embedded(self, value, src_path, dst_path):
        """A moved path after a compiler flag (`-Isdk/src/x`, `--path:sdk/src`): no rule rewrites
        it, so it is reported; the rehearsal's build is what checks it (Fable's review §3)."""
        m = FLAG.match(value)
        if not m:
            return
        found = self.resolve(self.src, self.src_search, src_path, value[m.end() :], "root")
        want = None if found is None else self.placed(found)
        if want is not None and want != found[1]:
            self.note(dst_path, "embedded", f"`{value}`: {found[1]} after a flag, placed at {want or '/'} and not rewritten; the rehearsal's build checks it")

    # -- text

    def lines(self, src_path, dst_path, a_text, b_text, check_unchanged=True):
        """Compares two texts line by line; returns the number of runs respelled, or None."""
        sa, sb = Segmenter(src_path, a_text), Segmenter(dst_path, b_text)
        if len(sa.lines) != len(sb.lines):
            self.finding(dst_path, "lines", f"{len(sa.lines)} lines at the source, {len(sb.lines)} lifted")
            return None
        # lcn-gen's output is copied as it is: a path left in it is a note, as in any copied file
        kept_true = dst_path.endswith(KEPT_TRUE) and not liftlib.lcn_generated(a_text)
        # a Markdown ```cddl block's lines are a document's, copied as they are (liftlib.CDDL_FENCE)
        copied = liftlib.cddl_block_lines(sa.lines) if dst_path.endswith(".md") else set()
        respelled = 0
        for i in range(len(sa.lines)):
            if i in copied:
                if sa.lines[i] != sb.lines[i]:
                    self.finding(dst_path, "changed", f"line {i + 1} is in a ```cddl block, copied as it is, and differs: {sb.lines[i].strip()[:120]!r}")
                else:
                    self.line(sa, sb, i, i, src_path, dst_path, False, check_unchanged)
                continue
            respelled += self.line(sa, sb, i, i, src_path, dst_path, kept_true, check_unchanged) or 0
        return respelled

    def line(self, sa, sb, i, j, src_path, dst_path, kept_true, check_unchanged=True):
        if sa.lines[i] == sb.lines[j] and not check_unchanged:
            return 0
        ga, gb = sa.segments(i), sb.segments(j)
        if sa.lines[i] == sb.lines[j]:
            for g in ga:
                if g[0] == "run":
                    self.unchanged(g, src_path, dst_path, kept_true)
            return 0
        shape_a = [g[1] if g[0] == "sep" else None for g in ga]
        shape_b = [g[1] if g[0] == "sep" else None for g in gb]
        if shape_a != shape_b:
            self.finding(dst_path, "text", f"line {j + 1} differs outside its paths: {sb.lines[j].strip()[:160]!r}")
            return None
        n = 0
        for x, y in zip(ga, gb):
            if x[0] != "run":
                continue
            if x[1] == y[1] and x[3] == y[3]:
                self.unchanged(x, src_path, dst_path, kept_true)
                continue
            why = self.same_file(x, y, src_path, dst_path)
            if why:
                self.finding(dst_path, "path", f"line {j + 1}: {why}")
            n += 1
        return n

    # -- the spec data's split

    def split(self, src_path, dst_path, a_text, b_text):
        try:
            a, b = tomllib.loads(a_text), tomllib.loads(b_text)
        except tomllib.TOMLDecodeError as e:
            self.finding(dst_path, "split", f"not TOML: {e}")
            return None
        ok = True
        if src_path.endswith("mirrors.toml"):
            want = {**{k: v for k, v in a.items() if k != "mirror"}, "mirror": [e for e in a.get("mirror", []) if e.get("package") == self.name]}
        else:
            want = {k: v for k, v in a.items() if not isinstance(v, dict) or v.get("package") == self.name}
        if b != want or list(b) != list(want):
            ok = False
            self.finding(dst_path, "split", "its entries are not exactly the source's tagged `" + self.name + "`, in order")
        sa, sb = Segmenter(src_path, a_text), Segmenter(dst_path, b_text)
        i, respelled = 0, 0
        kept_true = dst_path.endswith(KEPT_TRUE)
        matched = []
        for j, line in enumerate(sb.lines):
            while i < len(sa.lines) and not self.equivalent(sa, sb, i, j, src_path, dst_path):
                i += 1
            if i == len(sa.lines):
                ok = False
                self.finding(dst_path, "split", f"line {j + 1} is not a source line in order: {line.strip()[:120]!r}")
                break
            matched.append(i)
            respelled += self.line(sa, sb, i, j, src_path, dst_path, kept_true) or 0
            i += 1
        preamble = next((k for k, line in enumerate(sa.lines) if line.startswith("[")), len(sa.lines))
        if matched[:preamble] != list(range(preamble)):
            ok = False
            self.finding(dst_path, "split", "the preamble is not kept whole")
        return respelled if ok else None

    def equivalent(self, sa, sb, i, j, src_path, dst_path):
        if sa.lines[i] == sb.lines[j]:
            return True
        ga, gb = sa.segments(i), sb.segments(j)
        if [g[1] if g[0] == "sep" else None for g in ga] != [g[1] if g[0] == "sep" else None for g in gb]:
            return False
        return all(
            x[0] != "run" or x[1] == y[1] or self.same_file(x, y, src_path, dst_path) is None for x, y in zip(ga, gb)
        )

    def mirrors(self):
        path = "spec/mirrors.toml"
        if path not in self.out.files:
            return
        entries = tomllib.loads(self.out.read(path).decode()).get("mirror", [])
        want = {liftlib.MIRRORS + e["out"] for e in entries}
        have = {p for p in self.out.files if p.startswith(liftlib.MIRRORS)}
        for p in sorted(want - have):
            self.finding(p, "missing", "a mirror its spec/mirrors.toml lists")
        for p in sorted(have - want):
            self.finding(p, "extra", "a mirror its spec/mirrors.toml does not list")

    # -- the nimble file and config.nims

    def nimble_fields(self, text):
        text = "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))
        fields = {}
        for m in NIMBLE_FIELD.finditer(text):
            fields.setdefault(m.group(1), []).append(QUOTED.findall(m.group(2)))
        fields["namedBin"] = [sorted(NAMED_BIN.findall(text))]
        fields["bin.add"] = [QUOTED.findall(m.group(1)) for m in BIN_ADD.finditer(text)]
        fields["requires"] = [q for m in REQUIRES.finditer(text) for q in QUOTED.findall(m.group(1))]
        return fields

    @staticmethod
    def one(fields, key):
        """Every value a field is given, in order (an assignment in each `when` branch)."""
        return [v for vs in fields.get(key, []) for v in vs]

    def installs(self, tree, nimble_path, fields):
        """(installed files, the install's root, missing names): Nimble 0.26's install list."""
        real = norm(posixpath.join(posixpath.dirname(nimble_path), (self.one(fields, "srcDir") or [""])[0]))
        files = sorted(tree.files)
        under = [f for f in files if real == "" or f.startswith(real + "/")]
        dirs, names, exts = self.one(fields, "installDirs"), self.one(fields, "installFiles"), self.one(fields, "installExt")
        if not (dirs or names or exts):
            raise LiftError(f"{nimble_path}: no install list; compare models only Nimble's whitelist mode")
        out, missing = set(), []
        for name in names:
            p = norm(posixpath.join(real, name))
            (out.add(p) if p in tree.files else missing.append(p))
        for name in dirs:
            p = norm(posixpath.join(real, name))
            if p not in tree.dirs:
                missing.append(p + "/")
            out |= {f for f in files if f.startswith(p + "/")}
        out |= {f for f in under if posixpath.splitext(f)[1][1:] in exts}
        return out, real, missing

    def nimble(self, src_path, dst_path, a_text, b_text):
        fa, fb = self.nimble_fields(a_text), self.nimble_fields(b_text)
        for key in ("version", "bin", "namedBin", "bin.add"):
            if fa.get(key, []) != fb.get(key, []):
                self.finding(dst_path, "nimble", f"`{key}` changed: {fa.get(key)} -> {fb.get(key)}")
        try:
            src_set, src_real, src_missing = self.installs(self.src, src_path, fa)
            out_set, out_real, out_missing = self.installs(self.out, dst_path, fb)
        except LiftError as e:
            self.finding(dst_path, "nimble", str(e))
            return
        for p in out_missing:
            self.finding(dst_path, "nimble", f"installs {p}, which is not in the lifted tree")
        for p in src_missing:
            self.note(src_path, "nimble", f"the source's install list names {p}, which is not there")
        want = set()
        for f in src_set:
            if f not in self.own:
                self.finding(dst_path, "nimble", f"the source installs {f}, which the package does not take")
                continue
            want.add(self.own[f])
            if posixpath.relpath(f, src_real or ".") != posixpath.relpath(self.own[f], out_real or "."):
                self.finding(dst_path, "nimble", f"{f} is installed as {posixpath.relpath(f, src_real or '.')} at the source, as {posixpath.relpath(self.own[f], out_real or '.')} lifted")
        for d in self.m.conf(self.name).get("install_added", []):
            want |= {f for f in self.out.files if f.startswith(d.rstrip("/") + "/")}
        for p in sorted(out_set - want)[:20]:
            self.finding(dst_path, "nimble", f"installs {p}, which the source's does not")
        for p in sorted(want - out_set)[:20]:
            self.finding(dst_path, "nimble", f"does not install {p}, which the source's does")
        bins = self.one(fa, "bin") + self.one(fa, "bin.add")
        for b in bins:
            if norm(posixpath.join(out_real, b + ".nim")) not in self.out.files:
                self.finding(dst_path, "nimble", f"bin {b}: no {b}.nim in the install's root")
        self.requirements(dst_path, fa["requires"], fb["requires"])
        return len(out_set)

    def requirements(self, dst_path, src_req, out_req):
        prefix = f"https://github.com/{liftlib.OWNER}/"
        ours = [r for r in out_req if r.startswith(prefix)]
        theirs = [r for r in out_req if not r.startswith(prefix)]
        if theirs != src_req:
            self.finding(dst_path, "nimble", f"third-party requirements changed: {src_req} -> {theirs}")
        addresses = liftlib.addresses(self.m)
        want = {}
        for base in self.m.conf(self.name).get("bases", []):
            want[addresses[base.upper() + "_URL"]] = self.version_of(base)
        got = {}
        for r in ours:
            address, _, spec = r.partition(" ")
            got[address] = spec.strip()
        if set(got) != set(want):
            self.finding(dst_path, "nimble", f"our packages required: {sorted(got)}, the map's bases: {sorted(want)}")
        for address, spec in got.items():
            version = want.get(address)
            m = RANGE.match(spec)
            if version is None:
                continue
            major, minor = (int(x) for x in version.split(".")[:2])
            if not m or (int(m[1]), int(m[2]), int(m[3]), int(m[4])) != (major, minor, major, minor + 1):
                self.finding(dst_path, "nimble", f"{address} {spec}: not `>= {major}.{minor}.0 & < {major}.{minor + 1}.0` (its version {version})")

    def version_of(self, base):
        mapping, _ = self.m.files_of(base, dry_run=True)
        nimbles = [s for s, d in mapping.items() if d.endswith(".nimble") and "/" not in d]
        if len(nimbles) != 1:
            raise LiftError(f"package {base}: {len(nimbles)} nimble files at its root, not one")
        fields = self.nimble_fields(self.src.read(nimbles[0]).decode())
        return (self.one(fields, "version") or ["?"])[0]

    def config(self, dst_path, b_text):
        got = [norm(m.group(1).lstrip("/")) if m.group(1) else "" for m in PATH_SWITCH.finditer(b_text)]
        want = self.out_search
        if got != want:
            self.finding(dst_path, "config", f"search paths {got}, the map's {want}")
        for d in got:
            if d and d not in self.out.dirs:
                self.finding(dst_path, "config", f"search path {d} is not a directory of the lifted tree")
        for m in THISDIR_PATH.finditer(b_text):
            p = norm(m.group(1))
            if p.split("/")[0] in liftlib.SKIPPED_DIRS:
                continue  # a build output's place
            if p not in self.out.files and p not in self.out.dirs:
                self.note(dst_path, "config", f"names {p}, not in the lifted tree")

    # -- generated files

    def generated(self, entry):
        path, template = entry["path"], entry["template"]
        if path not in self.out.files:
            self.finding(path, "missing", f"generated from {template}")
            return
        parts = PLACEHOLDER.split(self.src.read(template).decode())
        pattern, seen = [], set()
        for k, part in enumerate(parts):
            if k % 2 == 0:
                pattern.append(re.escape(part))
            elif part in seen:
                pattern.append(f"(?P={part})")
            else:
                seen.add(part)
                pattern.append(f"(?P<{part}>[^\\n]*?)")
        m = re.fullmatch("".join(pattern), self.out.read(path).decode(), re.S)
        if m is None:
            self.finding(path, "generated", f"not {template}'s rendering")
            return
        known = {
            **liftlib.addresses(self.m),
            "PACKAGE": self.name,
            "PACKAGE_NAME": self.m.conf(self.name).get("package", ""),
            "REPOSITORY": self.m.conf(self.name).get("repository", ""),
        }
        flake = self.src.read("flake.nix").decode() if "flake.nix" in self.src.files else ""
        for key, value in m.groupdict().items():
            if key in known:
                if value != known[key]:
                    self.finding(path, "generated", f"@{key}@ is {value!r}, not {known[key]!r}")
            elif key.endswith("_URL") and re.search(r'url\s*=\s*"' + re.escape(value) + '"', flake):
                continue
            else:
                self.finding(path, "generated", f"@{key}@ = {value!r}: no such value at the source")
        self.verdict(path, "generated", template)

    # -- the whole tree

    def run(self):
        expected = set(self.mapping.values())
        for entry in self.m.generated(self.name):
            expected.add(entry["path"])
        overlay = self.m.overlay(self.name, self.keep_daemon)
        expected |= set(overlay)
        roots = self.m.roots(self.name)
        tools = {p: by for p, by in roots.items() if by not in ("lift", "overlay")}
        for p in sorted(set(self.out.files) - expected):
            if self.commit and p in tools:
                self.verdict(p, "added", f"by {tools[p]}")
            elif not p.startswith(liftlib.MIRRORS):
                self.finding(p, "extra", "no source file, template or overlay gives it")
        generated = {e["path"] for e in self.m.generated(self.name)} | set(overlay)
        for src, dst in sorted(self.mapping.items()):
            if dst in generated:
                self.verdict(dst, "replaced", src)
                continue
            if dst not in self.out.files:
                self.finding(dst, "missing", f"from {src}")
                continue
            if self.commit and dst in tools and self.out.read(dst) != self.src.read(src):
                self.verdict(dst, "written", f"by {tools[dst]}, over {src}")
                continue
            self.file(src, dst)
        self.roots(roots, overlay, expected)
        for entry in self.m.generated(self.name):
            self.generated(entry)
        for dst, src in sorted(overlay.items()):
            if dst in self.out.files and self.out.read(dst) != self.src.read(src):
                self.finding(dst, "overlay", f"not {src}'s bytes")
            elif dst in self.out.files:
                self.verdict(dst, "overlay", src)
        self.mirrors()
        self.self_locating()
        for (f, token), e in sorted(self.m.ambiguous.items()):
            if f in self.own and (f, token) not in self.ambiguous_used:
                self.finding(self.own[f], "ambiguous", f"the [[ambiguous]] entry `{token}` matches no ambiguous run of {f}")

    def roots(self, roots, overlay, lifted):
        """Fable's review §6.1: each root file and who writes it, as the map lists them."""
        for p, by in sorted(roots.items()):
            if by == "lift" and (p not in lifted or p in overlay):
                self.finding(p, "root", "the map says the lift writes it, and " + ("the overlay does" if p in overlay else "nothing the lift reads gives it"))
            elif by == "overlay" and p not in overlay:
                said = "the lift copies the monorepo's" if p in lifted else "absent"
                (self.note if self.dry_run else self.finding)(p, "root", f"the overlay writes it (X0.9's rest): {said}")
            elif by not in ("lift", "overlay") and p not in self.out.files:
                if self.commit:
                    self.finding(p, "root", f"{by} writes it into the import commit: absent")
                else:
                    self.note(p, "commit-adds", f"{by} writes it into the import commit")
        for p in sorted(self.out.files):
            if "/" not in p and p not in roots:
                self.finding(p, "root", "a root file the map's `root` list does not name")

    def self_locating(self):
        """Fable's review §1: equal bytes are not the same file where a moved file finds paths
        from its own place. Each such site must be reviewed in the map; an unsound one is
        pending its step (a note in a dry run)."""
        sites, stale = self.m.sites(self.own)
        for f, n, text, entry in sites:
            dst = self.own[f]
            if entry is None:
                self.finding(dst, "self-locating", f"{f}:{n} `{text[:80]}`: no [[selflocating]] entry reviews it")
            elif entry["verdict"] == "unsound":
                (self.note if self.dry_run else self.finding)(dst, "self-locating", f"{f}:{n}: unsound until {entry['step']}: {entry['reason'][:100]}")
        for e in stale:
            self.finding(e["file"], "self-locating", f"the [[selflocating]] entry `{e['text'][:60]}` matches no site")

    def file(self, src, dst):
        mode_a, mode_b = self.src.files[src], self.out.files[dst]
        if mode_a != mode_b:
            self.finding(dst, "mode", f"{mode_a} at the source, {mode_b} lifted")
        a, b = self.src.read(src), self.out.read(dst)
        if src in self.form:
            # Its paths stay in the monorepo's form, read through each package's root (X0.7's
            # `spectrace pending`): copied as it is, its paths not reported one by one.
            if a != b:
                self.finding(dst, "changed", f"{src}'s paths stay in the monorepo's form (`monorepo_form`), and these bytes differ")
            else:
                self.verdict(dst, "same", src)
                self.note(dst, "monorepo-form", "its paths are the monorepo's, read through each package's root")
            return
        # A file of a type the lift does not rewrite (KEPT_TRUE), or lcn-gen's output (liftlib.LCN_GEN),
        # and no edit names, is copied as it is: it may not differ at all, not even by a respelled path.
        copied = (not src.endswith(KEPT_TRUE) or liftlib.lcn_generated(a)) and not self.m.edits(self.name, src)
        verbatim = src in self.kept or src.startswith(liftlib.MIRRORS) or mode_a == "120000" or not liftlib.is_text(a) or copied
        if verbatim:
            if a != b:
                self.finding(dst, "changed", f"{src} is copied as it is, and these bytes differ")
                return
            if copied and src not in self.kept and not src.startswith(liftlib.MIRRORS) and mode_a != "120000" and liftlib.is_text(a):
                # The leftover report scans every text file (Fable's review §3): its paths are notes.
                self.lines(src, dst, a.decode(), b.decode())
            self.verdict(dst, "same", src)
            return
        if not liftlib.is_text(b):
            self.finding(dst, "changed", "not text, as the source is")
            return
        a_text, b_text = a.decode(), b.decode()
        if src in liftlib.SPLIT:
            n = self.split(src, dst, a_text, b_text)
            if n is not None:
                self.verdict(dst, f"split, rewritten {n}" if n else "split", src)
            return
        edits = self.m.edits(self.name, src)
        kind = "same"
        if edits:
            values = liftlib.addresses(self.m)
            for e in edits:
                if a_text.count(e["old"]) != 1:
                    self.finding(dst, "edit", f"the map's edit text occurs {a_text.count(e['old'])} times at the source")
                    return
                new = e["new"]
                for key, value in values.items():
                    new = new.replace("@" + key + "@", value)
                a_text = a_text.replace(e["old"], new)
            kind = "edited"
        n = self.lines(src, dst, a_text, b_text)
        if edits and dst.endswith(".nimble"):
            self.nimble(src, dst, a.decode(), b_text)
        if edits and posixpath.basename(dst) == "config.nims":
            self.config(dst, b_text)
        if n is None:
            return
        if n:
            kind = f"rewritten {n}" if kind == "same" else f"{kind}, rewritten {n}"
        self.verdict(dst, kind, src)


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("package", choices=liftlib.PACKAGES)
    ap.add_argument("commit", nargs="?", help="the monorepo commit (or give --tree)")
    ap.add_argument("lifted", help="the lifted tree")
    ap.add_argument("--src", default=".", help="the monorepo checkout (default: .)")
    ap.add_argument("--tree", help="the monorepo as a directory instead of a commit (the flake check)")
    ap.add_argument("--map", help="a path map other than the commit's own")
    ap.add_argument("--dry-run", action="store_true", help="pending files placed as their steps will")
    ap.add_argument("--keep-daemon", action="store_true", help="core's commit 1: the daemon stays as it is")
    ap.add_argument("--tsv", help="write every verdict and note here")
    ap.add_argument("--lifted-rev", help="`lifted` is a checkout: compare this commit's tree, the import commit's (Fable's review §6.2)")
    a = ap.parse_args()
    try:
        if (a.commit is None) == (a.tree is None):
            raise LiftError("give a commit or --tree, not both")
        source = liftlib.Source(repo=a.src, commit=a.commit) if a.tree is None else liftlib.Source(tree=a.tree)
        lmap = liftlib.load_map(source, a.map)
        lifted = Lifted(a.lifted) if a.lifted_rev is None else liftlib.Source(repo=a.lifted, commit=a.lifted_rev)
        c = Compare(source, lmap, a.package, lifted, a.dry_run, a.keep_daemon, commit=a.lifted_rev is not None)
        c.run()
    except LiftError as e:
        print(f"compare: {e}", file=sys.stderr)
        return 2
    if a.tsv:
        with open(a.tsv, "w") as fh:
            fh.write("path\tverdict\tdetail\n")
            for row in c.rows:
                fh.write("\t".join(x.replace("\t", " ").replace("\n", " ") for x in row) + "\n")
    counts = {}
    for _, verdict, _ in c.rows:
        if not verdict.startswith(("FINDING", "note")):
            key = verdict.split()[0].rstrip(",")
            counts[key] = counts.get(key, 0) + 1
    notes = {}
    for path, verdict, detail in c.rows:
        if verdict.startswith("FINDING"):
            print(f"  {path}: {verdict[8:]}: {detail}")
        elif verdict.startswith("note"):
            notes[verdict[5:]] = notes.get(verdict[5:], 0) + 1
    summary = ", ".join(f"{v} {k}" for k, v in sorted(counts.items()))
    note_summary = ", ".join(f"{v} {k}" for k, v in sorted(notes.items())) or "none"
    print(f"compare {a.package}: {sum(counts.values())} files ({summary}); {c.findings} findings; notes: {note_summary}")
    return 1 if c.findings else 0


if __name__ == "__main__":
    sys.exit(main())
