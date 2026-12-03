"""Checks oracle/slhdsa.py, the independent SLH-DSA-SHA2-192s (G17, FIPS 205), against the NIST ACVP
cases in tests/vectors/slhdsa, which the Nim wrapper's own suite (tests/test_slhdsa.nim) also runs.

Run from the repository root: python3 oracle/selftest.py. The CBOR, cdCDDLe and hash oracles are
logos-sdk-common's, with their own self-test.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import slhdsa  # noqa: E402

failures: list[str] = []


def check(name: str, ok: bool) -> None:
    print(("ok   " if ok else "FAIL ") + name)
    if not ok:
        failures.append(name)


acvp = json.loads(Path("tests/vectors/slhdsa/acvp-sha2-192s.json").read_text(encoding="utf-8"))
hx = bytes.fromhex
check("the ACVP file is SLH-DSA-SHA2-192s", acvp["parameterSet"] == slhdsa.NAME)
for c in acvp["keyGen"][:2]:
    check(f"SLH-DSA keyGen tcId {c['tcId']}",
          slhdsa.keygen_internal(hx(c["skSeed"]), hx(c["skPrf"]), hx(c["pkSeed"])) == (hx(c["sk"]), hx(c["pk"])))
wrong = []
for c in acvp["sigVer"]:
    if c["interface"] == "internal":
        got = slhdsa.verify_internal(hx(c["message"]), hx(c["signature"]), hx(c["pk"]))
    else:
        got = slhdsa.verify(hx(c["message"]), hx(c["signature"]), hx(c["context"]), hx(c["pk"]))
    if got != c["testPassed"]:
        wrong.append(f"{c['tcId']} ({c['reason']})")
check(f"SLH-DSA sigVer: all {len(acvp['sigVer'])} verdicts match", not wrong)
for w in wrong:
    print("     disagrees on", w)
for iface, det in (("internal", True), ("external", False)):
    c = next(c for c in acvp["sigGen"] if c["interface"] == iface and c["deterministic"] == det)
    rnd = None if det else hx(c["additionalRandomness"])
    sig = (slhdsa.sign_internal(hx(c["message"]), hx(c["sk"]), rnd) if iface == "internal"
           else slhdsa.sign(hx(c["message"]), hx(c["context"]), hx(c["sk"]), rnd))
    check(f"SLH-DSA sigGen tcId {c['tcId']} ({iface}, {'deterministic' if det else 'hedged'})",
          sig == hx(c["signature"]))
a = slhdsa.Adrs()
a.set_layer(3)
a.set_tree(5)
ctx = slhdsa.Ctx(bytes(range(24)))
levels = slhdsa._xmss_levels(ctx, bytes(24), a)
check("SLH-DSA xmss_node (Algorithm 9) equals the one-pass tree at height 2",
      [slhdsa.xmss_node(ctx, bytes(24), i, 2, a.copy()) for i in range(3)] == levels[2][:3])

print(f"{len(failures)} failures" if failures else "oracle selftest passed")
sys.exit(1 if failures else 0)
