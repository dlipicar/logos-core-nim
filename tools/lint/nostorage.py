"""No storage library: the dependency lists and the Package Manager's link inputs name none.

DECISIONS G406; docs/PACKAGE-MANAGER.md §1. The Package Manager reaches Logos Storage only
through `lcn.storage_fetch`, which storage_module provides (owner, 2026-11-20). This check reads:

- every nimble file's `requires`, `nimble.lock`'s package names and URLs, and the generated
  `nix/nimble-deps.json`;
- `flake.nix`'s inputs (comments aside) and every node of `flake.lock`;
- link and build pragmas (`passL`, `passC`, `link`, `compile`, `dynlib`, `header`) in the
  sources under `roots` and their in-repository import closure, and the same switches in every
  nimble file and `config.nims`.

None may name an entry of the deny list (`nostorage.toml`), without case. The layer rule
(`layers.toml`'s `pm_external_allowlist`) catches a storage library under a name this list does
not know. `--self-test` plants one violation of each kind in a clean tree and checks it fails.
"""

import argparse
import importlib.util
import json
import os
import re
import sys
import tempfile
import tomllib

HERE = os.path.dirname(os.path.abspath(__file__))
SKIPPED_DIRS = {"build", "nimbledeps", ".git", "result"}
PRAGMA_KEYS = ("passL", "passC", "link", "compile", "dynlib", "header")
SWITCH = re.compile(r"\b(passL|passC|passl|passc|link|compile|dynlib|clib|clibdir|cincludes)\b")


def load_layers():
    spec = importlib.util.spec_from_file_location("layers", os.path.join(HERE, "layers.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def denied(text, deny):
    low = text.lower()
    return [d for d in deny if d.lower() in low]


def files_named(root, predicate):
    out = []
    for directory, subdirs, files in os.walk(root):
        subdirs[:] = sorted(d for d in subdirs if d not in SKIPPED_DIRS and not d.startswith("."))
        for f in sorted(files):
            # Not exFAT's AppleDouble `._x.nimble` (a TMPDIR or a checkout on
            # /Volumes/macOS_ext), which is no file of the tree.
            if predicate(f) and not f.startswith("._"):
                out.append(os.path.relpath(os.path.join(directory, f), root))
    return out


def read(root, path):
    with open(os.path.join(root, path), encoding="utf-8") as f:
        return f.read()


def strip_comments(text, marker):
    """Text without `marker`-to-end-of-line comments outside double-quoted strings."""
    out = []
    for line in text.splitlines():
        in_string = False
        cut = len(line)
        i = 0
        while i < len(line):
            c = line[i]
            if c == "\\" and in_string:
                i += 2
                continue
            if c == '"':
                in_string = not in_string
            elif c == marker and not in_string:
                cut = i
                break
            i += 1
        out.append(line[:cut])
    return "\n".join(out)


def strings_of(value):
    """Every key and string value of a JSON value."""
    if isinstance(value, str):
        yield value
    elif isinstance(value, dict):
        for k, v in value.items():
            yield k
            yield from strings_of(v)
    elif isinstance(value, list):
        for v in value:
            yield from strings_of(v)


def requires_of(text):
    """The strings of every `requires` statement of a nimble file, comments aside."""
    out = []
    for line in strip_comments(text, "#").splitlines():
        stripped = line.strip()
        if re.match(r"requires\b", stripped):
            out += re.findall(r'"([^"]*)"', stripped)
    return out


def flake_inputs(text):
    """The `inputs` attribute of flake.nix, comments aside."""
    clean = strip_comments(text, "#")
    m = re.search(r"\binputs\b", clean)
    if not m:
        return ""
    end = clean.find("outputs", m.end())
    return clean[m.start() : end if end >= 0 else len(clean)]


def pragmas_of(text):
    """Every `{. ... .}` pragma that names a link or build key, with its line."""
    out = []
    for m in re.finditer(r"\{\.(.*?)\.\}", text, re.S):
        body = m.group(1)
        if any(re.search(r"\b" + k + r"\s*:", body) for k in PRAGMA_KEYS):
            out.append((text.count("\n", 0, m.start()) + 1, body))
    return out


def check(root, config, extra_srcs=(), extra_metas=()):
    deny = config["deny"]
    findings = []

    def flag(path, line, what, text):
        for d in denied(text, deny):
            findings.append((path, line, what, f"names {d!r}: {text.strip()[:120]}"))

    nimbles = files_named(root, lambda f: f.endswith(".nimble"))
    for path in nimbles:
        text = read(root, path)
        for r in requires_of(text):
            flag(path, 0, "requires", r)
        for n, line in enumerate(strip_comments(text, "#").splitlines(), 1):
            if SWITCH.search(line):
                flag(path, n, "switch", line)
    for path in files_named(root, lambda f: f == "config.nims"):
        for n, line in enumerate(strip_comments(read(root, path), "#").splitlines(), 1):
            if SWITCH.search(line):
                flag(path, n, "switch", line)
    seen_meta = set()
    for meta_root in extra_metas:
        real_meta = os.path.realpath(meta_root)
        if real_meta == os.path.realpath(root) or real_meta in seen_meta:
            continue
        seen_meta.add(real_meta)
        for path in files_named(meta_root, lambda f: f.endswith(".nimble")):
            text = read(meta_root, path)
            for r in requires_of(text):
                flag(f"{os.path.basename(meta_root)}/{path}", 0, "requires", r)
            for n, line in enumerate(strip_comments(text, "#").splitlines(), 1):
                if SWITCH.search(line):
                    flag(f"{os.path.basename(meta_root)}/{path}", n, "switch", line)
        for path in files_named(meta_root, lambda f: f == "config.nims"):
            for n, line in enumerate(strip_comments(read(meta_root, path), "#").splitlines(), 1):
                if SWITCH.search(line):
                    flag(f"{os.path.basename(meta_root)}/{path}", n, "switch", line)
    for path in files_named(root, lambda f: f == "nimble.lock"):
        lock = json.loads(read(root, path))
        for name, entry in lock.get("packages", {}).items():
            flag(path, 0, "lock", name)
            for s in strings_of(entry):
                if s.startswith(("http", "git", "file", "ssh")) or "/" in s:
                    flag(path, 0, "lock", s)
    deps = os.path.join("nix", "nimble-deps.json")
    if os.path.isfile(os.path.join(root, deps)):
        for s in strings_of(json.loads(read(root, deps))):
            flag(deps, 0, "nimble-deps", s)
    if os.path.isfile(os.path.join(root, "flake.nix")):
        flag("flake.nix", 0, "flake-input", flake_inputs(read(root, "flake.nix")))
    if os.path.isfile(os.path.join(root, "flake.lock")):
        lock = json.loads(read(root, "flake.lock"))
        for name, node in lock.get("nodes", {}).items():
            flag("flake.lock", 0, "flake-lock", name)
            for s in strings_of(node):
                flag("flake.lock", 0, "flake-lock", s)

    layers = load_layers()
    files = layers.nim_files(root)
    # Build node -> (base_dir, rel_path) map across root and any --extra-src roots.
    node_loc = {p: (root, p) for p in files}
    extra_roots = [os.path.abspath(d) for d in extra_srcs]
    for idx, eroot in enumerate(extra_roots):
        for rel in files_named(eroot, lambda f: f.endswith(".nim")):
            key = f"@extra{idx}/{rel}"
            node_loc[key] = (eroot, rel)

    def resolve_any(node, module):
        base, rel = node_loc[node]
        if base == root:
            target = layers.resolve(root, rel, module)
            if target and target != "?":
                return target
        else:
            # Relative or root-relative import inside an extra source tree (e.g. lifted SDK)
            if not module.startswith(("std/", "pkg/")):
                name = module if module.endswith(".nim") else module + ".nim"
                for cand_base in ([os.path.dirname(rel)] + ([] if module.startswith(".") else [""])):
                    cand = os.path.normpath(os.path.join(cand_base, name))
                    if os.path.isfile(os.path.join(base, cand)):
                        idx = extra_roots.index(base)
                        return f"@extra{idx}/{cand}"
        if not module.startswith(("std/", "pkg/", ".")):
            name = module if module.endswith(".nim") else module + ".nim"
            for idx, eroot in enumerate(extra_roots):
                cand = os.path.normpath(name)
                if os.path.isfile(os.path.join(eroot, cand)):
                    return f"@extra{idx}/{cand}"
        return None

    edges = {}
    for node, (base, rel) in node_loc.items():
        edges[node] = []
        for module, _ in layers.imports_of(read(base, rel)):
            target = resolve_any(node, module)
            if target:
                edges[node].append((target, 0))
    starts = [p for p in files if any(layers.covers(r, p) for r in config["roots"])]
    if not starts:
        findings.append(("tools/lint/nostorage.toml", 0, "roots", "the roots name no source"))
    reached = layers.closure(starts, edges)
    for node in sorted(reached):
        base, rel = node_loc[node]
        full = os.path.join(base, rel)
        if not os.path.isfile(full):
            continue
        for line, body in pragmas_of(read(base, rel)):
            flag(node, line, "pragma", body)
    return sorted(set(findings)), (len(nimbles), len(starts), len(reached))


# The self-test: a clean tree, then one planted violation of each kind.

SELF_CONFIG = {
    "deny": ["libstorage", "logos-storage", "logos_storage", "codex"],
    "roots": ["src/logos_core/pm/"],
}

CLEAN = {
    "logos_core.nimble": 'version = "0.1.0"\nrequires "nim >= 2.2.4"\nrequires "results"\n'
    '# a comment naming libstorage does not count\nswitch("passL", "-lz")\n',
    "config.nims": 'switch("passC", "-O2")\n# libstorage in a comment\n',
    "nimble.lock": json.dumps(
        {"packages": {"results": {"url": "https://github.com/arnetheduck/nim-results"}}}
    ),
    "nix/nimble-deps.json": json.dumps({"results": {"url": "https://github.com/arnetheduck/nim-results"}}),
    "flake.nix": "{\n  inputs = {\n    # the commit logos-storage-nim pins\n"
    '    nixpkgs.url = "github:NixOS/nixpkgs/abc";\n  };\n  outputs = { self }: { };\n}\n',
    "flake.lock": json.dumps(
        {"nodes": {"nixpkgs": {"locked": {"owner": "NixOS", "repo": "nixpkgs"}}, "root": {}}}
    ),
    "src/logos_core/pm/engine.nim": "import ../package/lgx\n",
    "src/logos_core/package/lgx.nim": '{.passL: "-lz".}\n{.compile: "blake3.c".}\n',
    # Outside the closure: not the Package Manager's.
    "src/logos_core/runtime/other.nim": '{.passL: "-L/opt/libstorage".}\n',
}

PLANTS = [
    ("requires", "logos_core.nimble", 'requires "libstorage >= 0.1"\n'),
    ("requires", "sdk/logos_sdk.nimble", 'requires "results", "https://github.com/logos-storage/x"\n'),
    ("lock", "nimble.lock", json.dumps({"packages": {"logos_storage": {"url": "https://example.org/x"}}})),
    (
        "lock",
        "nimble.lock",
        json.dumps({"packages": {"x": {"url": "https://github.com/logos-storage/logos-storage-nim"}}}),
    ),
    ("nimble-deps", "nix/nimble-deps.json", json.dumps({"nim-codex": {"url": "https://example.org"}})),
    (
        "flake-input",
        "flake.nix",
        '{\n  inputs.storage.url = "github:logos-storage/logos-storage-nim";\n  outputs = _: { };\n}\n',
    ),
    ("flake-lock", "flake.lock", json.dumps({"nodes": {"codex": {"locked": {}}, "root": {}}})),
    ("switch", "config.nims", 'switch("passL", "-L/opt/libstorage/lib")\n'),
    ("switch", "logos_core.nimble", 'requires "results"\nswitch("passL", "-lcodex")\n'),
    ("pragma", "src/logos_core/pm/engine.nim", '{.passL: "-L/opt/libstorage/lib".}\n'),
    ("pragma", "src/logos_core/package/lgx.nim", '{.link: "libcodex.a".}\n'),
    ("pragma", "src/logos_core/package/lgx.nim", 'proc f() {.importc, header: "libstorage.h".}\n'),
    ("pragma", "src/logos_core/package/lgx.nim", 'proc f() {.importc, dynlib: "libstorage.so".}\n'),
]


def self_test():
    failures = []

    def run(tree):
        with tempfile.TemporaryDirectory() as root:
            for path, text in tree.items():
                full = os.path.join(root, path)
                os.makedirs(os.path.dirname(full), exist_ok=True)
                with open(full, "w", encoding="utf-8") as f:
                    f.write(text)
            return check(root, SELF_CONFIG)[0]

    clean = run(CLEAN)
    if clean:
        failures.append(f"the clean tree fails: {clean}")
    for what, path, text in PLANTS:
        found = {f[2] for f in run(dict(CLEAN, **{path: text}))}
        if what not in found:
            failures.append(f"{what} did not fire on {path}: {text!r} (found {found})")
    # An AppleDouble file beside the nimble file, with bytes that would be a finding.
    appledouble = run(dict(CLEAN, **{"._logos_core.nimble": '\x00\x05\x16\x07\nrequires "libstorage >= 0.1"\n'}))
    if appledouble:
        failures.append(f"a `._` file beside the clean tree fails it: {appledouble}")
    no_roots = {k: v for k, v in CLEAN.items() if not k.startswith("src/logos_core/pm/")}
    if not any(f[2] == "roots" for f in run(no_roots)):
        failures.append("roots that name no source were accepted")
    # Extra source & metadata trees (lifted core checking its SDK input).
    with tempfile.TemporaryDirectory() as tmp:
        core_dir = os.path.join(tmp, "core")
        sdk_src = os.path.join(tmp, "sdk-src")
        sdk_meta = os.path.join(tmp, "sdk-meta")
        for base, files in (
            (core_dir, {**CLEAN, "src/logos_core/pm/engine.nim": "import ../package/lgx\nimport logos_sdk/helper\n"}),
            (sdk_src, {"logos_sdk/helper.nim": '{.passL: "-L/opt/libstorage".}\n'}),
            (sdk_meta, {"logos_sdk.nimble": 'requires "libstorage >= 0.1"\n'}),
        ):
            for path, text in files.items():
                full = os.path.join(base, path)
                os.makedirs(os.path.dirname(full), exist_ok=True)
                with open(full, "w", encoding="utf-8") as f:
                    f.write(text)
        extra_found = {f[2] for f in check(core_dir, SELF_CONFIG, extra_srcs=[sdk_src], extra_metas=[sdk_meta])[0]}
        if "pragma" not in extra_found:
            failures.append(f"--extra-src did not catch pragma in SDK closure (found {extra_found})")
        if "requires" not in extra_found:
            failures.append(f"--extra-meta did not catch requires in SDK nimble (found {extra_found})")
    for failure in failures:
        print("self-test:", failure)
    if failures:
        return 1
    print(f"nostorage self-test: {len(PLANTS)} planted violations + 2 extra-tree violations caught")
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--config", default=os.path.join(HERE, "nostorage.toml"))
    parser.add_argument("--root", default=".")
    parser.add_argument("--extra-src", action="append", default=[], help="extra source tree for closure (e.g. SDK)")
    parser.add_argument("--extra-meta", action="append", default=[], help="extra metadata tree for .nimble/config.nims")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        return self_test()
    with open(args.config, "rb") as f:
        config = tomllib.load(f)
    findings, (nimbles, starts, closure) = check(args.root, config, extra_srcs=args.extra_src, extra_metas=args.extra_meta)
    for path, line, what, message in findings:
        print(f"{path}:{line}: {what}: {message}")
    print(
        f"nostorage: {nimbles} nimble files, {starts} Package Manager sources, "
        f"{closure} files in their import closure"
    )
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main())
