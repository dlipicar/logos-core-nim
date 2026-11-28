#!/usr/bin/env python3
"""Writes one package's repository tree from a monorepo commit and the path map (X0.9).

  python3 -I tools/extract/lift.py <sdk|core|daemon> <commit> <out> [--src REPO] [--map FILE]
                                   [--dry-run] [--keep-daemon] [--message FILE] [--report FILE]
  python3 -I tools/extract/lift.py <package> --tree DIR <out> ...

[IMPL; stepW2-X-plan §3, §5; DECISIONS G458] The files are the package's by the path map
(`tools/restructure/liftmap.toml` at `<commit>`, `liftlib.py`), each at its place: option (c)'s
root layout for the SDK and the daemon, core's own paths for core. Each file is then, in order:

  split      `spec/mirrors.toml` and `spec/pins.toml` keep their preamble and the entries whose
             `package` is this one; `spec/mirrors/` holds those entries' files only
  edited     the map's `[[<package>.edit]]` entries for the file, each an exact text whose one
             occurrence is replaced (the nimble file's install lists and URL-form requirements,
             `config.nims`'s search paths); an edit's new text is final, never a monorepo path
  rewritten  every path that names one of the package's files where the lift moved it is
             spelled for its new place:
               - a Nim `import`, `include` or `from`, re-resolved as Nim does (the importer's
                 directory, then the search paths) and respelled relatively, or left as written
                 when it still resolves to the same file (package paths do);
               - a Nim string, or a run of strings joined by `/` (`"sdk" / "tests"`), that is a
                 repository-relative path or one relative to the file (`./`, `../`): `"sdk/tests/kit"`
                 becomes `"tests/kit"`. Only a string that names a real file or directory of the
                 package at <commit> changes (`"daemon/daemon_config.cddl"`, relative to the
                 sources, stays; stepW2-X-spike §1.2);
               - a C `#include "..."`, relative to the file;
               - a Markdown link target, relative to the file;
               - a citation: a whole path token in a comment, a string, Markdown, TOML or the
                 nimble file, never part of a URL or of a longer path; it changes only when it
                 names a tracked file or directory of the package (Fable's review §3)
             A plain path (no `./` or `../`) is read from the root unless the map's
             `[[ambiguous]]` entry says `dir` or `package` (the package's directory in the
             monorepo); one that names a file from the root and another from its directory,
             unlisted, is reported, and compare fails it
  generated  the map's `generated` files from their templates (`flake.nix`, around the package's
             unchanged `nix/<package>.nix`), and the `overlay` directory's files as they are

A directory the lift puts at the repository root has no name there: a repository-relative path
naming it is left and reported. So is every path of another package, which xpkg's lists and the
rehearsal judge; the lift does not change what a file reads, only how it spells it. `.py`, `.sh`,
`.nix`, `.json`, `.yml` and `.ps1` files are copied unchanged, as are the mirrors, the CDDL documents
(a contract's bytes, which the generated kits and descriptors embed), lcn-gen's output (a file whose
first line says it is; `liftlib.LCN_GEN`) and a Markdown file's ```cddl blocks (`liftlib.CDDL_FENCE`).

It refuses: an `<out>` that exists and is not empty, or that sits under a checkout or a directory
holding a `config.nims` or `nimble.paths` (Nim and Nimble read every parent's; stepW2-X-spike §0);
a file no package takes, or that two take outside `[shared]` and the spec data; a pending place
(`[[pending]]`, a planned `[[move]]`) or a self-locating site, or a climb from a path constant
defined at one, that is unlisted or unsound (`[[selflocating]]`) unless `--dry-run`; two files at one place; an edit whose text
is not there exactly once; an import it cannot respell. `--keep-daemon` (core only) keeps the
daemon's files where and as they are: core's commit 1 (§5 step 2). `--message` writes the import
commit's message from the package's template. `compare.py` checks the result.
"""

import argparse
import json
import os
import posixpath
import re
import sys
import textwrap

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import liftlib  # noqa: E402
from liftlib import LiftError, norm  # noqa: E402

layers = liftlib.layers

NIM = (".nim", ".nims")
C = (".c", ".h", ".S")
# A CDDL document is not among them: its bytes are a contract's, embedded in the generated kits
# and descriptors, so an edited comment makes those stale (the rehearsal's test_nimgen and
# test_kit). Its paths are reworded in the monorepo to hold in both layouts instead. For the same
# reason `rewrite` leaves lcn-gen's output (liftlib.LCN_GEN) and a Markdown ```cddl block
# (liftlib.CDDL_FENCE) as they are.
CITED = (".md", ".toml", ".txt", ".exports", ".map", ".nimble", ".cfg")
# A path token where it starts: a name, then at least one `/name` (an optional leading `.`, as in
# `.github/`); not inside a longer path, a URL or a relative path (`../x`).
TOKEN = re.compile(r"(?<![\w./:-])(\.?[\w-][\w.-]*(?:/[\w.-]+)+/?)")
CINCLUDE = re.compile(r'^(\s*#\s*include\s*")([^"]+)(")', re.M)
MDLINK = re.compile(r"\]\(([^)\s#]+)")


def split_blocks(text, header):
    """(preamble, [block]) of a TOML file split at each line matching `header`."""
    pre, blocks, current = [], [], None
    for line in text.splitlines(keepends=True):
        if re.match(header, line):
            if current is not None:
                blocks.append("".join(current))
            current = [line]
        elif current is None:
            pre.append(line)
        else:
            current.append(line)
    if current is not None:
        blocks.append("".join(current))
    return "".join(pre), blocks


def split_spec(path, text, name):
    """`spec/mirrors.toml` or `spec/pins.toml` with only package `name`'s entries."""
    header = r"^\[\[mirror\]\]\s*$" if path.endswith("mirrors.toml") else r"^\[[\w.-]+\]\s*$"
    pre, blocks = split_blocks(text, header)
    kept = []
    for block in blocks:
        tag = re.search(r'^package\s*=\s*"([\w-]+)"', block, re.M)
        if tag is None:
            raise LiftError(f"{path}: an entry with no `package` tag:\n{block.strip()}")
        if tag.group(1) == name:
            kept.append(block)
    out = pre + "".join(kept)
    # A dropped last block leaves the kept one with the blank lines the next began with.
    return out.rstrip("\n") + "\n" if out.endswith("\n") else out


class Lifter:
    def __init__(self, lmap, name, mapping):
        self.m = lmap
        self.name = name
        self.src = lmap.source
        self.mapping = mapping
        self.lifted = set(mapping.values())
        self.lifted_dirs = set()
        for p in self.lifted:
            parts = p.split("/")[:-1]
            for i in range(1, len(parts) + 1):
                self.lifted_dirs.add("/".join(parts[:i]))
        self.search = [norm(s) for s in lmap.search(name)]
        self.pkgdir = lmap.package_dir(name)
        self.warnings = []
        self.unlisted = []  # ambiguous tokens no [[ambiguous]] entry reads

    # -- where a path goes --------------------------------------------------------------------

    def owns_dir(self, d):
        prefix = d + "/"
        return any(p.startswith(prefix) for p in self.mapping)

    def placed(self, path):
        """The lifted place of a monorepo file or directory of this package, "" for the root,
        None when the path is not the package's."""
        path = path.rstrip("/")
        if path in self.mapping:
            return self.mapping[path]
        if path in self.src.dirs and self.owns_dir(path):
            return self.m.place_dir(self.name, path) or ""
        return None

    def respell_root(self, token):
        """A repository-relative token spelled for the lifted tree, or None to leave it."""
        trail = "/" if token.endswith("/") else ""
        path = token.rstrip("/")
        new = self.placed(path)
        if new is None or new == path:
            return None
        if new == "":
            self.warnings.append(f"`{token}` names a directory the lift puts at the root: left")
            return None
        return new + trail

    def respell_relative(self, importer, token):
        """A token relative to `importer`'s directory, spelled for the lifted tree, or None."""
        trail = "/" if token.endswith("/") and token not in ("./", "../") else ""
        target = norm(posixpath.join(posixpath.dirname(importer), token))
        if target.startswith(".."):
            return None
        new_target = self.placed(target)
        if new_target is None:
            return None
        new = posixpath.relpath(new_target or ".", posixpath.dirname(self.mapping[importer]) or ".")
        if token.startswith("./") and not new.startswith("."):
            new = "./" + new
        if new == ".":
            new = "./" if token.startswith("./") else "."
        if norm(new) == norm(token):
            return None
        return new + trail

    def reading(self, path, token):
        """How a plain token (no `./` or `../`) in `path` is read: from the root, unless an
        [[ambiguous]] entry says `dir` (the file's directory) or `package` (the package's
        directory in the monorepo, the lifted root). An unlisted token that names one path from
        the root and another from the file's directory is noted (Fable's review §2)."""
        entry = self.m.ambiguous.get((path, token))
        if entry is not None:
            return entry["reads"]
        root, local = token.rstrip("/"), norm(posixpath.join(posixpath.dirname(path), token.rstrip("/")))
        if root and not token.startswith("/") and root != local and self.src.exists(root) and self.src.exists(local):
            self.unlisted.append(f"{path}: `{token}` (the root's {root}, the directory's {local})")
        return "root"

    def target(self, path, token, reads):
        """The monorepo path a plain token names under a reading, or None."""
        if posixpath.basename(token.rstrip("/")) in (".", ".."):
            return None  # `x/.`: the citation is `x/`, then a full stop
        base = {"root": "", "dir": posixpath.dirname(path), "package": self.pkgdir}[reads]
        target = norm(posixpath.join(base, token.rstrip("/")))
        return target if self.src.exists(target) else None

    def respell_plain(self, path, token):
        """A plain token spelled for the lifted tree under its reading, or None to leave it."""
        reads = self.reading(path, token)
        if reads == "root":
            return self.respell_root(token)
        if reads == "dir":
            new = self.respell_relative(path, "./" + token)
            return new[2:] if new is not None and new.startswith("./") else new
        target = self.target(path, token, reads)
        new = None if target is None else self.placed(target)
        if new is None or new == token.rstrip("/"):
            return None
        if new == "":
            self.warnings.append(f"`{token}` names a directory the lift puts at the root: left")
            return None
        return new + ("/" if token.endswith("/") else "")

    # -- Nim imports ----------------------------------------------------------------------------

    def resolve(self, files, search, importer, module):
        """(file, how) a module path names in a tree: `dir` from the importer's directory, `search`
        through a search path; (None, None) when it names no file there."""
        name = module if module.endswith(".nim") else module + ".nim"
        bases = [("dir", posixpath.dirname(importer))]
        if not module.startswith("."):
            bases += [("search", s) for s in search]
        for how, base in bases:
            candidate = norm(posixpath.join(base, name))
            if candidate in files:
                return candidate, how
        return None, None

    def respell_module(self, importer, module):
        if module.startswith(("std/", "pkg/")):
            return module
        target, how = self.resolve(self.src.files, liftlib.SOURCE_SEARCH, importer, module)
        if target is None or target not in self.mapping:
            return module  # a package's module, or another package's file: as written
        new_importer, new_target = self.mapping[importer], self.mapping[target]
        if self.resolve(self.lifted, self.search, new_importer, module)[0] == new_target:
            return module
        if how == "dir":
            rel = posixpath.relpath(new_target, posixpath.dirname(new_importer) or ".")
            if not module.endswith(".nim"):
                rel = rel[: -len(".nim")]
            if module.startswith("./") and not rel.startswith("."):
                rel = "./" + rel
            return rel
        for base in self.search:
            if base == "" or new_target.startswith(base + "/"):
                rel = new_target[len(base) + 1 :] if base else new_target
                if not module.endswith(".nim"):
                    rel = rel[: -len(".nim")]
                if self.resolve(self.lifted, self.search, new_importer, rel)[0] == new_target:
                    return rel
        raise LiftError(f"{importer}: `{module}` names {target}, which no search path of the lift finds at {new_target}")

    def import_edits(self, path, text):
        edits = []
        for statement in layers.statements(text):
            for entry in statement["items"]:
                quoted = text[entry["start"]] == '"'
                if "members" not in entry:
                    written = entry["path"]
                    new = self.respell_module(path, written)
                    if new != written:
                        edits.append((entry["start"], entry["end"], f'"{new}"' if quoted else new))
                    continue
                members = entry["members"]
                news = [self.respell_module(path, entry["path"] + m[0]) for m in members]
                if all(n == entry["path"] + m[0] for n, m in zip(news, members)):
                    continue
                prefixes = {n[: -len(m[0])] if n.endswith(m[0]) else None for n, m in zip(news, members)}
                if None in prefixes or len(prefixes) != 1:
                    raise LiftError(f"{path}:{entry['line']}: the group's members go to different places; split it by hand")
                edits.append((entry["start"], entry["prefix_end"], prefixes.pop()))
        return edits

    # -- Nim strings ----------------------------------------------------------------------------

    def string_runs(self, text, guarded):
        """Runs of plain one-line strings joined by `/`: [(start, end, [(cstart, cend)])]."""
        toks = [t for t in layers.tokenize(text) if t[0] != "nl"]
        runs, i = [], 0
        while i < len(toks):
            kind, _, _, start, end = toks[i]
            if kind != "str" or not self.plain(text, start, end) or any(a <= start < b for a, b in guarded):
                i += 1
                continue
            parts = [(start + 1, end - 1)]
            j = i
            while (
                j + 2 < len(toks)
                and toks[j + 1][0] == "op"
                and toks[j + 1][1] == "/"
                and toks[j + 2][0] == "str"
                and self.plain(text, toks[j + 2][3], toks[j + 2][4])
            ):
                parts.append((toks[j + 2][3] + 1, toks[j + 2][4] - 1))
                j += 2
            runs.append((start, toks[j][4], parts))
            i = j + 1
        return runs

    @staticmethod
    def plain(text, start, end):
        """A `"..."` literal: not raw, not triple-quoted, no escape."""
        if text[start] != '"' or text.startswith('"""', start):
            return False
        if start > 0 and (text[start - 1].isalnum() or text[start - 1] == "_"):
            return False
        return "\\" not in text[start + 1 : end - 1]

    def string_edits(self, path, text, guarded):
        edits = []
        for start, end, parts in self.string_runs(text, guarded):
            contents = [text[a:b] for a, b in parts]
            joined = "/".join(c.strip("/") if k else c.rstrip("/") for k, c in enumerate(contents))
            if contents[-1].endswith("/"):
                joined += "/"
            if not joined or " " in joined or not ("/" in joined or len(parts) > 1 or joined.startswith(".")):
                continue
            if joined.startswith(("./", "../")):
                new = self.respell_relative(path, joined)
            else:
                new = self.respell_plain(path, joined)
            if new is None:
                continue
            if len(parts) == 1:
                edits.append((parts[0][0], parts[0][1], new))
            else:
                pieces = new.rstrip("/").split("/")
                if new.endswith("/"):
                    pieces[-1] += "/"
                edits.append((start, end, " / ".join(f'"{p}"' for p in pieces)))
        return edits

    # -- citations --------------------------------------------------------------------------------

    def token_edits(self, path, text, guarded):
        """Citations: a whole path token, rewritten only when it names a real path (Fable §3)."""
        edits = []
        for m in TOKEN.finditer(text):
            start = m.start(1)
            if any(a <= start < b for a, b in guarded):
                continue
            token = m.group(1)
            for candidate in dict.fromkeys((token, token.rstrip("."))):
                entry = self.m.ambiguous.get((path, candidate))
                if not candidate or self.target(path, candidate, entry["reads"] if entry else "root") is None:
                    continue
                new = self.respell_plain(path, candidate)
                if new is not None:
                    edits.append((start, start + len(candidate), new))
                break
        return edits

    def link_edits(self, path, text):
        edits = []
        for m in MDLINK.finditer(text):
            target = m.group(1)
            if "://" in target or target.startswith(("#", "mailto:")):
                continue
            new = self.respell_relative(path, target if target.startswith(".") else "./" + target)
            if new is not None:
                if not target.startswith(".") and new.startswith("./"):
                    new = new[2:]
                edits.append((m.start(1), m.end(1), new))
        return edits

    def include_edits(self, path, text):
        edits = []
        for m in CINCLUDE.finditer(text):
            target = m.group(2)
            new = self.respell_relative(path, target if target.startswith(".") else "./" + target)
            if new is not None:
                if not target.startswith(".") and new.startswith("./"):
                    new = new[2:]
                edits.append((m.start(2), m.end(2), new))
        return edits

    def rewrite(self, path, text):
        """The text with its paths spelled for the lift, and how many changed."""
        edits = []
        if liftlib.lcn_generated(text):
            # lcn-gen's output, copied as it is like the documents it embeds (liftlib.LCN_GEN)
            return text, 0
        if path.endswith(NIM):
            edits += self.import_edits(path, text)
            guarded = [(a, b) for a, b, _ in edits]
            for statement in layers.statements(text):
                guarded += [(e["start"], e["end"]) for e in statement["items"]]
            edits += self.string_edits(path, text, guarded)
            guarded += [(a, b) for a, b, _ in edits]
            edits += self.token_edits(path, text, guarded)
        elif path.endswith(C):
            edits += self.include_edits(path, text)
            edits += self.token_edits(path, text, [(a, b) for a, b, _ in edits])
        elif path.endswith(".md"):
            # a ```cddl block's lines are a document's, copied as they are (liftlib.CDDL_FENCE)
            lines = text.splitlines(keepends=True)
            starts = [0]
            for line in lines:
                starts.append(starts[-1] + len(line))
            blocks = [(starts[i], starts[i + 1]) for i in sorted(liftlib.cddl_block_lines(lines))]
            edits += [e for e in self.link_edits(path, text) if not any(a <= e[0] < b for a, b in blocks)]
            edits += self.token_edits(path, text, blocks + [(a, b) for a, b, _ in edits])
        elif path.endswith(CITED):
            edits += self.token_edits(path, text, [])
        else:
            return text, 0
        edits.sort()
        for (a, b, _), (c, _, _) in zip(edits, edits[1:]):
            if c < b:
                raise LiftError(f"{path}: two rewrites overlap at {a}..{b}")
        for a, b, new in reversed(edits):
            text = text[:a] + new + text[b:]
        return text, len(edits)


def apply_edits(path, text, edits, values):
    """The map's exact edits; an edit's new text may hold the address placeholders."""
    for e in edits:
        count = text.count(e["old"])
        if count != 1:
            raise LiftError(f"{path}: an edit's text occurs {count} times, not once: {e['old'][:60]!r}")
        text = text.replace(e["old"], render(e["new"], values))
    return text


def flake_inputs(source):
    """The monorepo's input URLs, which the SDK's flake keeps (stepW2-X-plan §6)."""
    text = source.text("flake.nix")
    found = {}
    for key, pattern in (
        ("NIXPKGS_URL", r'^\s*nixpkgs\.url\s*=\s*"([^"]+)"'),
        ("NIXPKGS_NPH_URL", r'^\s*nixpkgs-nph\.url\s*=\s*"([^"]+)"'),
        ("LOGOS_LIPS_URL", r'^\s*logos-lips\s*=\s*\{\s*\n\s*url\s*=\s*"([^"]+)"'),
    ):
        m = re.search(pattern, text, re.M)
        if m is None:
            raise LiftError(f"flake.nix: no {key.lower()} to carry into the lifted flake")
        found[key] = m.group(1)
    return found


def render(template, values):
    out = template
    for key, value in values.items():
        out = out.replace("@" + key + "@", value)
    left = sorted(set(re.findall(r"@([A-Z][A-Z0-9_]*)@", out)))
    if left:
        raise LiftError(f"a template placeholder has no value: {', '.join(left)}")
    return out


def values_of(lmap, name, source):
    pkg = lmap.conf(name)
    values = {
        "PACKAGE": name,
        "PACKAGE_NAME": pkg.get("package", ""),
        "REPOSITORY": pkg.get("repository", ""),
        **liftlib.addresses(lmap),
    }
    if "flake.nix" in source.files:
        values.update(flake_inputs(source))
    return values


def lift(source, lmap, name, dry_run=False, keep_daemon=False):
    """{lifted path: (mode, bytes)}, the per-file report, and the warnings."""
    if keep_daemon and name != "core":
        raise LiftError("--keep-daemon is core's commit 1 only")
    unassigned = lmap.unassigned()
    if unassigned:
        raise LiftError("no package takes: " + ", ".join(unassigned[:20]) + (" ..." if len(unassigned) > 20 else ""))
    twice = lmap.taken_twice()
    if twice:
        raise LiftError("taken by two packages outside [shared]: " + ", ".join(twice))
    mapping, pending = lmap.files_of(name, dry_run=dry_run, keep_daemon=keep_daemon)
    for e in lmap.conf(name).get("edit", []):
        if e["file"] not in mapping:
            raise LiftError(f"an edit names {e['file']}, which is not the package's")
    sites, stale = lmap.sites({s: d for s, d in mapping.items() if not (keep_daemon and "core" not in lmap.takers(s))})
    unlisted = [f"{f}:{n}" for f, n, _, e in sites if e is None]
    unsound = [f"{f}:{n} ({e['step']})" for f, n, _, e in sites if e is not None and e["verdict"] == "unsound"]
    if (unlisted or unsound) and not dry_run:
        raise LiftError(
            "self-locating sites the lift cannot keep true (Fable's review §1): "
            + ", ".join([f"unlisted {x}" for x in unlisted] + [f"unsound {x}" for x in unsound])
            + "; review them into [[selflocating]], or --dry-run"
        )
    values = values_of(lmap, name, source)
    # Core's commit 1 keeps the daemon's own files as they are; the shared ones are core's.
    own = {s: d for s, d in mapping.items() if not (keep_daemon and "core" not in lmap.takers(s))}
    lifter = Lifter(lmap, name, own)
    form = lmap.monorepo_form(name)
    out, report = {}, {}
    seen = {}
    for src, dst in sorted(mapping.items()):
        if dst in seen:
            raise LiftError(f"{src} and {seen[dst]} both go to {dst}")
        seen[dst] = src
        data, mode = source.read(src), source.files[src]
        kinds = ["same", "monorepo-form"] if src in form else []
        if src in own and src not in form and mode != "120000" and liftlib.is_text(data) and not src.startswith(liftlib.MIRRORS):
            text = data.decode("utf-8")
            if src in liftlib.SPLIT:
                text = split_spec(src, text, name)
                kinds.append("split")
            edits = lmap.edits(name, src)
            if edits:
                text = apply_edits(src, text, edits, values)
                kinds.append("edited")
            text, n = lifter.rewrite(src, text)
            if n:
                kinds.append(f"rewritten {n}")
            data = text.encode("utf-8")
        out[dst] = (mode, data)
        report[dst] = {"from": src, "kind": kinds or ["same"]}
    for entry in lmap.generated(name):
        template = entry["template"]
        replaced = report.get(entry["path"], {}).get("from")
        if replaced and not entry.get("replace", False):
            raise LiftError(f"generated {entry['path']} is also the lifted {replaced}; say `replace = true`")
        out[entry["path"]] = ("100644", render(source.text(template), values).encode("utf-8"))
        report[entry["path"]] = {"from": template, "kind": ["generated"] + ([f"replaces {replaced}"] if replaced else [])}
    for dst, src in sorted(lmap.overlay(name, keep_daemon).items()):
        replaced = report.get(dst, {}).get("from")
        out[dst] = (source.files[src], source.read(src))
        report[dst] = {"from": src, "kind": ["overlay"] + ([f"replaces {replaced}"] if replaced else [])}
    for x in unlisted:
        lifter.warnings.append(f"{x}: a self-locating site no [[selflocating]] entry reviews (dry run)")
    for x in unsound:
        lifter.warnings.append(f"{x}: an unsound self-locating site (dry run)")
    for e in stale:
        lifter.warnings.append(f"[[selflocating]] {e['file']}: `{e['text'][:60]}` matches no site")
    for x in dict.fromkeys(lifter.unlisted):
        lifter.warnings.append(f"{x}: two readings and no [[ambiguous]] entry says which; read from the root")
    return out, report, lifter.warnings, pending


def write_tree(out_dir, files):
    for dst, (mode, data) in sorted(files.items()):
        full = os.path.join(out_dir, dst)
        os.makedirs(os.path.dirname(full) or out_dir, exist_ok=True)
        if mode == "120000":
            os.symlink(data.decode(), full)
            continue
        with open(full, "wb") as fh:
            fh.write(data)
        os.chmod(full, 0o755 if mode == "100755" else 0o644)


STAGES = {
    "sdk": (
        "the SDK",
        "Commit 1 of 2: the SDK and the shared tooling leave, for logos-sdk-nim,\n"
        "which core now requires by its address. The daemon stays until\n"
        "logosd-nim imports it from this commit.",
    ),
    "daemon": (
        "the daemon",
        "Commit 2 of 2: the daemon and its shell leave; logosd-nim imported them\n"
        "from commit 1.",
    ),
}


def tool_commit(source):
    """Which lift.py wrote the tree (Fable's review §6.4): the map is read from the lifted commit,
    the tool from the checkout it runs in, so the message records that checkout's commit."""
    here = os.path.dirname(os.path.abspath(__file__))
    try:
        top = liftlib.git(here, "rev-parse", "--show-toplevel").decode().strip()
        head = liftlib.git(here, "rev-parse", "HEAD").decode().strip()
        changed = liftlib.git(top, "status", "--porcelain", "--untracked-files=all", "--", "tools/extract").decode().strip()
    except LiftError:
        return f"run from {here}, not a checkout"
    if changed:
        return f"tools/extract at {head[:12]} with changes not committed"
    if head == source.commit:
        return "the lifted commit's own tools/extract"
    return f"tools/extract at {head[:12]}"


def added(lmap, name):
    """What the import commit holds beyond lift.py's output: the `root` files a tool writes."""
    tools = [(p, by) for p, by in lmap.roots(name).items() if by not in ("lift", "overlay")]
    if not tools:
        return "The commit holds lift.py's output and nothing else."
    return "Beyond lift.py's output, the commit holds " + "; ".join(f"{p}, written by {by}" for p, by in tools) + "."


def message(source, lmap, name, report, keep_daemon=False):
    pkg = lmap.conf(name)
    template = pkg.get("message")
    if not template:
        raise LiftError(f"[{name}] has no message template")
    counts = {}
    for entry in report.values():
        kind = entry["kind"][0].split()[0]
        counts[kind] = counts.get(kind, 0) + 1
    values = values_of(lmap, name, source)
    commit = source.commit or "(a tree, not a commit: a dry run)"
    subject = ""
    if source.commit:
        subject = liftlib.git(source.root, "log", "-1", "--format=%s", source.commit).decode().strip()
    values.update(
        {
            "COMMIT": commit,
            "COMMIT12": commit[:12] if source.commit else "(a tree)",
            "SUBJECT": subject,
            "FILES": str(len(report)),
            "COUNTS": ", ".join(f"{v} {k}" for k, v in sorted(counts.items())),
            "TOOL": tool_commit(source),
            "ADDED": added(lmap, name),
        }
    )
    if name == "core":
        title, stage = STAGES["sdk" if keep_daemon else "daemon"]
        values.update({"STAGE_TITLE": title, "STAGE": stage})
    text = render(source.text(template), values)
    # Each body paragraph is filled again to 72 columns, around what the placeholders hold.
    paragraphs = text.rstrip("\n").split("\n\n")
    body = [
        p if p.startswith("Co-Authored-By") else textwrap.fill(" ".join(p.split()), 72, break_long_words=False, break_on_hyphens=False)
        for p in paragraphs[1:]
    ]
    return "\n\n".join([paragraphs[0]] + body) + "\n"


def main():
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("package", choices=liftlib.PACKAGES)
    ap.add_argument("commit", nargs="?", help="the monorepo commit (or give --tree)")
    ap.add_argument("out")
    ap.add_argument("--src", default=".", help="the monorepo checkout (default: .)")
    ap.add_argument("--tree", help="lift a directory's files instead of a commit (the flake check)")
    ap.add_argument("--map", help="a path map other than the commit's own")
    ap.add_argument("--dry-run", action="store_true", help="place pending files as their steps will")
    ap.add_argument("--keep-daemon", action="store_true", help="core's commit 1: the daemon stays")
    ap.add_argument("--message", help="write the commit message here")
    ap.add_argument("--report", help="write each lifted file's source and kind here, as JSON")
    a = ap.parse_args()
    try:
        if (a.commit is None) == (a.tree is None):
            raise LiftError("give a commit or --tree, not both")
        if os.path.lexists(a.out) and (not os.path.isdir(a.out) or os.listdir(a.out)):
            raise LiftError(f"{a.out} exists and is not an empty directory")
        marker = liftlib.under_checkout(os.path.dirname(os.path.abspath(a.out)))
        if marker:
            raise LiftError(f"{a.out} sits under {marker}: lift beside the checkouts, never under one")
        source = liftlib.Source(repo=a.src, commit=a.commit) if a.tree is None else liftlib.Source(tree=a.tree)
        lmap = liftlib.load_map(source, a.map)
        files, report, warnings, pending = lift(source, lmap, a.package, a.dry_run, a.keep_daemon)
        os.makedirs(a.out, exist_ok=True)
        write_tree(a.out, files)
        if a.message:
            with open(a.message, "w") as fh:
                fh.write(message(source, lmap, a.package, report, a.keep_daemon))
    except LiftError as e:
        print(f"lift: {e}", file=sys.stderr)
        return 2
    if a.report:
        with open(a.report, "w") as fh:
            json.dump({"package": a.package, "source": source.label, "files": report}, fh, indent=1, sort_keys=True)
    kinds = {}
    for entry in report.values():
        for k in entry["kind"]:
            k = k.split()[0]
            kinds[k] = kinds.get(k, 0) + 1
    for dst, entry in sorted(report.items()):
        if entry["kind"] != ["same"]:
            print(f"  {dst}: {', '.join(entry['kind'])} (from {entry['from']})")
    for w in sorted(set(warnings)):
        print(f"  note: {w}")
    for e in pending:
        print(f"  pending: {e['file']} placed as {e.get('step')} will ({'dry run' if a.dry_run else ''})")
    summary = ", ".join(f"{v} {k}" for k, v in sorted(kinds.items()))
    print(f"lift {a.package}: {len(files)} files from {source.label} into {a.out} ({summary})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
