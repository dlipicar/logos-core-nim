## G569's pins on core's side (DECISIONS G569, G685; stepW2-X-plan §11 step 3, X0.9; Fable's check
## of X0.9-tools §4, change 7): how core encodes the declaration facts that a retained logosd store
## compares at each start, and the inputs core owns that enter logosd's system records. The
## daemon's `test_daemon_facts` pins the five records themselves, as compose builds them.
##
## - **The encoding:** `factBytes` and `adoptionBytes` of fixed records, one with every field and
##   one with none of the optional ones, for each strategy. A change to how core encodes a record
##   changes the facts of every retained instance with no declaration touched, so it fails here
##   before a release and not at the daemon's next pin.
## - **Core's inputs:** the orchestrator's module, binding and configuration digest, the Capability
##   Authority's module and binding, and the Package Manager's module and primary contract.
##
## The table is `tests/facts/core.tsv`, written only by this suite's `--write` (`factpins`).

import std/[os, strutils]
import unittest2
import logos_sdk_common/testing/repopaths
import results
import logos_sdk_common/cbor
from logos_sdk_common/pins import HashSuiteId
import ../src/logos_core/runtime/[records, store]
from ../src/logos_core/runtime/artifact import ArtifactRecord
from ../src/logos_core/runtime/configcheck import acceptConfiguration, digest
from ../src/logos_core/runtime/authscopes import AuthorityModule
from ../src/logos_core/runtime/host_config import PackageManagerModule
from ../src/logos_core/orchestration/settings import
  OrchestratorModule, OrchestratorBinding, orchestratorDeclaration
from ../src/logos_core/pm/contractset import pmContractSet
import ../src/logos_core/testing/factpins

let tablePath = repoRoot(1) / "tests" / "facts" / "core.tsv"

const
  Command = "nim c -r tests/test_system_facts.nim --write"
  Title = [
    "G569's pins on core's side (DECISIONS G569, G685): how core encodes the declaration facts,",
    "and the inputs core owns that enter logosd's system records. Written only by `" &
      Command & "`;",
    "rewriting it is a decision, whose commit says what happens to retained sessions and cites G569.",
  ]

func d(n: byte): Digest =
  ## A fixed digest: `n`, then `n + 1`, and so on.
  for i in 0 ..< result.len:
    result[i] = n + byte(i)

func constraints(scope: string): seq[byte] =
  encodeCbor(cborMap((cbor("scope"), cbor(scope))))

func full(strategy: Strategy): ModuleRecord =
  ## Every field a record of `strategy` has, each one set.
  result = ModuleRecord(
    module: "pin_module",
    strategy: strategy,
    primaryContract: Opt.some(d(0x10)),
    implements: @[d(0x20)],
    extends: @[d(0x30)],
    requires: @[
      ProviderRequirement(contract: d(0x40), cardinality: cardSingle),
      ProviderRequirement(contract: d(0x50), cardinality: cardAllVisible),
    ],
    requestedPermissions: @[
      RequestedPermission(
        permission: "pin.read",
        constraints: constraints("pins"),
        reason: Opt.some("to read"),
      )
    ],
    stateAssignment: Opt.some("pin_state"),
    configuration: Opt.some(d(0x60)),
  )
  if strategy == stDirectStatic:
    result.binding = "pin_binding"
  else:
    result.artifact = ArtifactRecord(
      id: "pin_artifact",
      localPath: "/opt/pin/libpin.so",
      hash: d(0x70),
      hashSuite: HashSuiteId,
    )
    if strategy == stHostedDynamic:
      result.placement = "process"

func bare(strategy: Strategy): ModuleRecord =
  ## A record of `strategy` with none of the optional fields, as logosctl's and lcn_call's are.
  result = ModuleRecord(module: "pin_module", strategy: strategy)
  if strategy == stDirectStatic:
    result.binding = "pin_binding"
  else:
    result.artifact = ArtifactRecord(
      id: "pin_artifact",
      localPath: "/opt/pin/libpin.so",
      hash: d(0x70),
      hashSuite: HashSuiteId,
    )
    if strategy == stHostedDynamic:
      result.placement = "process"

const Strategies = [
  (stDirectStatic, "direct_static"),
  (stDirectDynamic, "direct_dynamic"),
  (stHostedDynamic, "hosted_dynamic"),
]

proc encodingPins(): seq[FactPin] =
  ## [G685] A static record's facts; a dynamic one's facts and its adoption bytes.
  for (s, name) in Strategies:
    for (shape, r) in [("full", full(s)), ("bare", bare(s))]:
      let pinName = "encoding." & name & "." & shape
      result.add(FactPin(name: pinName, kind: fkFacts, bytes: factBytes(r)))
      if s != stDirectStatic:
        result.add(FactPin(name: pinName, kind: fkAdoption, bytes: adoptionBytes(r)))

proc inputPins(): Result[seq[FactPin], string] =
  ## [G685] What core decides of logosd's system records: the orchestrator's and the authority's
  ## static bindings (each registration must supply them, l.1319), the orchestrator's
  ## configuration digest (`bindingDigest` of its declaration's schema binding), and the Package
  ## Manager's module and primary contract (PM App A).
  let declaration = ?orchestratorDeclaration()
  let accepted = ?acceptConfiguration(declaration)
  let pm = ?pmContractSet()
  ok(
    @[
      FactPin(
        name: "input.orchestrator",
        kind: fkInput,
        bytes: encodeCbor(
          cborMap(
            (cbor("module"), cbor(OrchestratorModule)),
            (cbor("binding"), cbor(OrchestratorBinding)),
            (cbor("configuration"), cbor(accepted.digest)),
          )
        ),
      ),
      FactPin(
        name: "input.authority",
        kind: fkInput,
        bytes: encodeCbor(
          cborMap(
            (cbor("module"), cbor(AuthorityModule)),
            (cbor("binding"), cbor(AuthorityModule)),
          )
        ),
      ),
      FactPin(
        name: "input.package_manager",
        kind: fkInput,
        bytes: encodeCbor(
          cborMap(
            (cbor("module"), cbor(PackageManagerModule)),
            (cbor("primary_contract"), cbor(pm.primary.root)),
          )
        ),
      ),
    ]
  )

proc allPins(): seq[FactPin] =
  encodingPins() & inputPins().expect("core's inputs")

if writeRequested():
  # [G685] Before any suite: unittest2 would take the flag for a test-name filter.
  writeTable(tablePath, Title, allPins())
  echo "wrote ", tablePath
  quit 0

suite "G569's pins on core's side [IMPL-DECISION G569] [IMPL-DECISION G685]":
  test "the table holds exactly the facts core computes":
    let found = problems(readFile(tablePath), Title, allPins(), Command)
    for p in found:
      checkpoint(p)
    check found.len == 0

  test "each fixed record is a well-formed record":
    for (s, _) in Strategies:
      check checkRecord(full(s)).isOk
      check checkRecord(bare(s)).isOk

  test "where an artifact is found and why a permission is asked are not facts; the hash is not an adoption fact":
    for (s, _) in Strategies:
      var r = full(s)
      r.requestedPermissions[0].reason = Opt.none(string)
      if s != stDirectStatic:
        r.artifact.localPath = "/elsewhere/libpin.so"
      check factBytes(r) == factBytes(full(s))
      if s != stDirectStatic:
        var h = full(s)
        h.artifact.hash = d(0x71)
        check factBytes(h) != factBytes(full(s))
        check adoptionBytes(h) == adoptionBytes(full(s))

  test "every other field is a fact, the artifact's id an adoption fact too":
    # The negative control of the pins: each field this suite sets changes the bytes, so the
    # table covers the whole record. Two fields cannot change them: the hosted placement (the
    # record keeps the selection, and `process` is the only one this Runtime realizes, 4b-3) and
    # the artifact's hash suite, which the persisted form writes as the one suite
    # `lcn.rs_artifact` allows (store.cddl) and `checkRecord` refuses any other of.
    for (s, _) in Strategies:
      let base = full(s)
      var changes: seq[(string, ModuleRecord)]
      var r = base
      r.module = "pin_other"
      changes.add(("module", r))
      r = base
      r.primaryContract = Opt.none(Digest)
      changes.add(("primary_contract", r))
      r = base
      r.implements = @[d(0x21)]
      changes.add(("implements", r))
      r = base
      r.extends = @[]
      changes.add(("extends", r))
      r = base
      r.requires[1].cardinality = cardSingle
      changes.add(("requires", r))
      r = base
      r.requestedPermissions[0].constraints = constraints("other")
      changes.add(("requested_permissions", r))
      r = base
      r.stateAssignment = Opt.none(string)
      changes.add(("state_assignment", r))
      r = base
      r.configuration = Opt.some(d(0x61))
      changes.add(("configuration", r))
      if s == stDirectStatic:
        r = base
        r.binding = "pin_other_binding"
        changes.add(("binding", r))
      else:
        r = base
        r.artifact.id = "pin_other_artifact"
        changes.add(("artifact.id", r))
        r = base
        r.artifact.hashSuite = "pin.other-suite"
        check checkRecord(r).error == "unknown artifact hash suite"
      for (field, changed) in changes:
        checkpoint($s & " " & field)
        check factBytes(changed) != factBytes(base)
        if s != stDirectStatic:
          check adoptionBytes(changed) != adoptionBytes(base)

  test "a changed pin is named by its key, with G569's consequence":
    var pins = allPins()
    let table = tableText(Title, pins)
    var r = full(stDirectStatic)
    r.binding = "pin_renamed"
    pins[0].bytes = factBytes(r)
    let found = problems(table, Title, pins, Command)
    check found.len == 2
    if found.len == 2:
      check found[0] ==
        "encoding.direct_static.full (facts) changed: implementation.binding: " &
        "\"pin_binding\" -> \"pin_renamed\""
      check found[1] == consequence(Command)
      check "cites G569" in found[1]

  test "a missing row, an extra row, a wrong digest and a reordered table each fail":
    let pins = allPins()
    let table = tableText(Title, pins)
    check problems(table, Title, pins[1 ..^ 1], Command)[0] ==
      "encoding.direct_static.full (facts): a row that nothing computes now"
    check problems(tableText(Title, pins[1 ..^ 1]), Title, pins, Command)[0] ==
      "encoding.direct_static.full (facts): no row in the table"
    let reordered = @[pins[1], pins[0]] & pins[2 ..^ 1]
    check problems(tableText(Title, reordered), Title, pins, Command)[0] ==
      "the table is not as `" & Command & "` writes it (its title or its row order)"
    let lines = table.splitLines
    var forged = ""
    for line in lines:
      if line.startsWith("encoding.direct_static.full\t"):
        let f = line.split('\t')
        forged.add(f[0] & "\t" & f[1] & "\t" & f[2] & "\t" & f[3] & "00\n")
      elif line.len > 0:
        forged.add(line & "\n")
    check "the digest is not the bytes' BLAKE3-256" in
      problems(forged, Title, pins, Command)[0]
