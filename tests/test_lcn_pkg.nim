## lcn-pkg, the package-producer tools (PM §4, §4.3, §7.1): each command as the
## CLI runs it, on files under build/scratch/test_lcn_pkg.

import std/[json, os, strutils]
import unittest2
import logos_sdk_common/base/hex
import logos_sdk_common/crypto/blake3
import logos_sdk_common/pins
import ../src/logos_core/package/lgx
import ../src/logos_core/pm/catalog
import ../src/lcn_pkg

const work = "build" / "scratch" / "test_lcn_pkg"

proc b(s: string): seq[byte] =
  @(s.toOpenArrayByte(0, s.high))

proc str(data: openArray[byte]): string =
  result = newString(data.len)
  for i, x in data:
    result[i] = char(x)

proc put(path, content: string) =
  createDir(path.parentDir)
  writeFile(path, content)

proc keyOf(path: string): SecretKey =
  let raw = hex.fromHex(readFile(path).strip).get
  doAssert raw.len == SecretKeyBytes
  copyMem(addr result[0], unsafeAddr raw[0], SecretKeyBytes)

proc trustFile(path: string, key: PublicKey, packages: seq[string]) =
  put(
    path,
    $ %*{"anchors": [{"kid": "dev-1", "public_key": key.toHex, "packages": packages}]},
  )

# The artifacts' hashes are left empty: `manifest build` fills them in.
const source = """
{
  "package": "logos.example",
  "version": "0.1.0",
  "modules": [{"module": "alpha_module", "artifact": "alpha"}],
  "variants": [
    {"id": "linux-x86_64", "platform": {"os": "linux", "architecture": "x86_64", "abi": "gnu"},
     "artifacts": [{"id": "alpha", "kind": "module-binary", "path": "lib/libalpha.so", "hash": h''}]},
    {"id": "darwin-aarch64", "platform": {"os": "darwin", "architecture": "aarch64"},
     "artifacts": [{"id": "alpha", "kind": "module-binary", "path": "lib/libalpha.dylib", "hash": h''}]},
  ],
}
"""

let
  keyPath = work / "dev.key"
  edn = work / "manifest.edn"
  variants = work / "variants"
  manifestPath = work / "manifest.cbor"
  cosePath = work / "manifest.cose"
  packagePath = work / "example.lgx"
  trustPath = work / "trust.json"

removeDir(work)
put(edn, source)
put(variants / "linux-x86_64" / "lib" / "libalpha.so", "ALPHA for linux")
put(variants / "darwin-aarch64" / "lib" / "libalpha.dylib", "ALPHA for darwin")

suite "pkg.cli: lcn-pkg producer commands":
  test "[PKG-0442] [IMPL-DECISION I41] keygen makes a fresh FIPS 205 key pair, readable only by its owner, and never overwrites one":
    let other = work / "other.key"
    check:
      keygen(keyPath) == 0
      keygen(other) == 0
      keyOf(keyPath) != keyOf(other)
    when defined(posix):
      check getFilePermissions(keyPath) == {fpUserRead, fpUserWrite}
    # The file is the FIPS 205 secret key SK.seed || SK.prf || PK.seed || PK.root:
    # its key pair signs and verifies.
    let k = keyOf(keyPath)
    let sig = sign(k, b("m")).get
    check verify(publicKey(k), b("m"), sig)
    let before = readFile(keyPath)
    check:
      keygen(keyPath) == 1
      readFile(keyPath) == before

  test "[PKG-0020] manifest build generates the manifest from a source and the variant files":
    check manifestBuild(edn, variants, manifestPath) == 0
    let m = decodeManifest(b(readFile(manifestPath))).get
    check:
      m.package == "logos.example"
      m.variants.len == 2
    for v in m.variants:
      for a in v.artifacts:
        check a.hash == blake3(b(readFile(variants / v.id / a.path)))
    # A missing variant file and a path outside the variant are refused.
    let missing = work / "missing.edn"
    put(missing, source.replace("libalpha.so", "libgone.so"))
    let escaping = work / "escaping.edn"
    put(escaping, source.replace("lib/libalpha.so", "../libalpha.so"))
    check:
      manifestBuild(missing, variants, work / "missing.cbor") == 1
      manifestBuild(escaping, variants, work / "escaping.cbor") == 1
      not fileExists(work / "missing.cbor")

  test "[PKG-0020] [TXT-0456] manifest build writes extends, a dependency's contracts and the contract documents in commitment order":
    proc commitment(fill: int): string =
      "{\"commitment_model\": \"" & CommitmentModelId & "\", \"schema_root\": h'" &
        toHex(fill, 2).repeat(32) & "', \"hash_profile\": \"" & HashProfileId &
        "\", \"hash_suite\": \"" & HashSuiteId & "\"}"

    let ordered = work / "ordered"
    put(ordered / "linux-x86_64" / "lib" / "libalpha.so", "ALPHA for linux")
    put(ordered / "linux-x86_64" / "schema" / "alpha.cddl", "alpha = uint\n")
    put(ordered / "linux-x86_64" / "schema" / "beta.cddl", "beta = uint\n")
    put(ordered / "linux-x86_64" / "schema" / "gamma.cddl", "gamma = uint\n")
    let src = work / "ordered.edn"
    put(
      src,
      "{\"package\": \"logos.example\", \"version\": \"0.1.0\", " &
        "\"modules\": [{\"module\": \"alpha_module\", \"artifact\": \"alpha\", " &
        "\"primary_contract\": " & commitment(7) & ", " & "\"extends\": [" &
        commitment(2) & ", " & commitment(1) & "]}], " &
        "\"variants\": [{\"id\": \"linux-x86_64\", \"platform\": {\"os\": \"linux\"}, " &
        "\"artifacts\": [{\"id\": \"alpha\", \"kind\": \"module-binary\", " &
        "\"path\": \"lib/libalpha.so\", \"hash\": h''}, {\"id\": \"alpha-schema\", " &
        "\"kind\": \"schema\", \"path\": \"schema/alpha.cddl\", \"hash\": h''}, " &
        "{\"id\": \"beta-schema\", \"kind\": \"schema\", \"path\": \"schema/beta.cddl\", " &
        "\"hash\": h''}, {\"id\": \"gamma-schema\", \"kind\": \"schema\", " &
        "\"path\": \"schema/gamma.cddl\", \"hash\": h''}]}], " &
        "\"dependencies\": [{\"package\": \"logos.base\", \"requirement\": " &
        "{\"kind\": \"compatible\", \"version\": \"1.0.0\"}, \"contracts\": [" &
        commitment(4) & ", " & commitment(3) & "]}], " & "\"contract_documents\": [" &
        "{\"commitment\": " & commitment(6) &
        ", \"schema_artifact\": \"alpha-schema\", \"input_artifacts\": [\"gamma-schema\", \"beta-schema\"]}, " &
        "{\"commitment\": " & commitment(5) &
        ", \"schema_artifact\": \"alpha-schema\"}]}",
    )
    check manifestBuild(src, ordered, work / "ordered.cbor") == 0
    # decodeManifest refuses any of these arrays out of order
    let m = decodeManifest(b(readFile(work / "ordered.cbor"))).get
    check:
      m.modules[0].extends.len == 2
      m.dependencies[0].contracts.len == 2
      m.contractDocuments.len == 2
      m.contractDocuments[1].inputArtifacts == @["gamma-schema", "beta-schema"]

  test "sign: a local key and an external signer (--emit-tbs, --attach-sig) differ only in the hedged signature":
    let tbs = work / "tbs.bin"
    let sig = work / "sig.hex"
    let external = work / "external.cose"
    check:
      signCmd(manifestPath, "dev-1", keyPath, "", "", cosePath) == 0
      signCmd(manifestPath, "dev-1", "", tbs, "", "") == 0
    # Signing is hedged, so the two objects differ only in their signatures.
    let externalSig = sign(keyOf(keyPath), b(readFile(tbs))).get
    put(sig, externalSig.toHex & "\n")
    check:
      signCmd(manifestPath, "dev-1", "", "", sig, external) == 0
      readFile(external).len == readFile(cosePath).len
      readFile(external)[0 ..< ^SignatureBytes] ==
        readFile(cosePath)[0 ..< ^SignatureBytes]
      readFile(external)[^SignatureBytes .. ^1] == str(externalSig)
      # A signature of the wrong length is refused.
    put(work / "short.sig", externalSig[0 ..< 64].toHex)
    check:
      signCmd(manifestPath, "dev-1", "", "", work / "short.sig", work / "short.cose") ==
        1
      # Exactly one of the three modes.
      signCmd(manifestPath, "dev-1", keyPath, tbs, "", "") == 1
      signCmd(manifestPath, "dev-1", "", "", "", "") == 1

  test "lgx pack, then verify against a trust file, per platform":
    let key = publicKey(keyOf(keyPath))
    trustFile(trustPath, key, @["logos.example"])
    check:
      lgxPack(manifestPath, cosePath, variants, packagePath) == 0
      verifyCmd(packagePath, trustPath, "linux/x86_64/gnu") == 0
      verifyCmd(packagePath, trustPath, "darwin/aarch64") == 0
      verifyCmd(packagePath, trustPath, "windows/x86_64") == 1
    var trust: TrustInput
    check trust.addAnchor(b("dev-1"), @key, @["logos.example"]).isOk
    let pkg = openLgx(
      b(readFile(packagePath)),
      trust,
      Platform(os: "linux", architecture: "x86_64", abi: Opt.some("gnu")),
    )
    check:
      pkg.isOk
      pkg.get.variant.id == "linux-x86_64"
    # A signer not authorized for this exact name.
    let narrow = work / "narrow.json"
    trustFile(narrow, key, @["logos.example2"])
    var narrowTrust: TrustInput
    check:
      verifyCmd(packagePath, narrow, "linux/x86_64/gnu") == 1
      narrowTrust.addAnchor(b("dev-1"), @key, @["logos.example2"]).isOk
      openLgx(
        b(readFile(packagePath)),
        narrowTrust,
        Platform(os: "linux", architecture: "x86_64", abi: Opt.some("gnu")),
      ).error.code == pecSignature

  test "lgx pack refuses modified, missing, or undeclared variant files (end-list item 5)":
    let
      badPkg = work / "tampered.lgx"
      badVariants = work / "tampered-variants"
    removeDir(badVariants)
    copyDir(variants, badVariants)
    # 1. Modified artifact bytes after signing: refused, no archive written.
    let target = badVariants / "linux-x86_64" / "lib" / "libalpha.so"
    let orig = readFile(target)
    put(target, orig & "!")
    check:
      lgxPack(manifestPath, cosePath, badVariants, badPkg) == 1
      not fileExists(badPkg)
    put(target, orig)
    # 2. Missing declared artifact: refused, no archive written.
    removeFile(target)
    check:
      lgxPack(manifestPath, cosePath, badVariants, badPkg) == 1
      not fileExists(badPkg)
    put(target, orig)
    # 3. Extra undeclared file in a variant directory: refused, no archive written.
    let extra = badVariants / "linux-x86_64" / "extra.tmp"
    put(extra, "stray")
    check:
      lgxPack(manifestPath, cosePath, badVariants, badPkg) == 1
      not fileExists(badPkg)
    removeFile(extra)
    # Restored directory packs cleanly again.
    check:
      lgxPack(manifestPath, cosePath, badVariants, badPkg) == 0
      fileExists(badPkg)

suite "pkg.cli: lcn-pkg catalog (G401)":
  test "[PKG-0472] catalog writes the canonical document of its entries and prints the digest":
    let src = work / "catalog.edn"
    put(
      src,
      """
[
  {"identity": {"package": "logos.wallet", "version": "1.0.0"},
   "source": {"kind": "lgx", "storage": "main", "object": h'0102'}},
  {"identity": {"package": "logos.example", "version": "1.0.0"},
   "source": {"kind": "lgx", "storage": "main", "object": h'0a0b'}},
  {"identity": {"package": "logos.example", "version": "1.10.0"},
   "source": {"kind": "lgx", "storage": "main", "object": h'0c0d'}},
]
""",
    )
    let output = work / "catalog.cbor"
    check catalogCmd(src, "7", output) == 0
    let bytes = b(readFile(output))
    let c = decodeCatalog(bytes)
    check c.isOk
    check c.get.sequence == 7
    var order: seq[string]
    for e in c.get.entries:
      order.add($e.identity)
    check order == @[
      "logos.example@1.10.0", "logos.example@1.0.0", "logos.wallet@1.0.0"
    ]
    check c.get.digest == blake3(bytes)

  test "catalog refuses a repeated entry, an entry the PM §6 rule refuses, and a bad sequence":
    let dup = work / "dup.edn"
    put(
      dup,
      """
[
  {"identity": {"package": "logos.example", "version": "1.0.0"},
   "source": {"kind": "lgx", "storage": "main", "object": h'01'}},
  {"identity": {"package": "logos.example", "version": "1.0.0"},
   "source": {"kind": "lgx", "storage": "main", "object": h'01'}},
]
""",
    )
    check catalogCmd(dup, "1", work / "dup.cbor") == 1
    check not fileExists(work / "dup.cbor")
    let bad = work / "bad.edn"
    put(
      bad,
      """
[{"identity": {"package": "logos.example", "version": "1.0"},
  "source": {"kind": "lgx", "storage": "main", "object": h'01'}}]
""",
    )
    check catalogCmd(bad, "1", work / "bad.cbor") == 1
    let extra = work / "extra.edn"
    put(
      extra,
      """
[{"identity": {"package": "logos.example", "version": "1.0.0"},
  "source": {"kind": "lgx", "storage": "main", "object": h'01'}, "signer": h'00'}]
""",
    )
    check catalogCmd(extra, "1", work / "extra.cbor") == 1
    check catalogCmd(dup, "-1", work / "neg.cbor") == 1
    check catalogCmd(dup, "", work / "none.cbor") == 1
    check catalogCmd(work / "absent.edn", "1", work / "absent.cbor") == 1
