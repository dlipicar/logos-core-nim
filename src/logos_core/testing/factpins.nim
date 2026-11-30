## G569's fact tables (DECISIONS G569, G685; stepW2-X-plan §11 step 3): the bytes a retained
## logosd store compares at each start, committed beside the suite that computes them. Core's
## suite (`tests/test_system_facts.nim`) pins how core encodes the facts and the inputs core owns;
## the daemon's (`daemon/tests/test_daemon_facts.nim`) pins its five system records as compose
## builds them.
##
## [IMPL-DECISION G685] A row is one pin: its name, its kind, the BLAKE3-256 of its bytes and the
## bytes. The kinds:
## - `facts`: `store.factBytes`, what a retained `direct_static` instance's registration must
##   match (RUNTIME l.1319-1322) and what a dynamic one compares without adoption;
## - `adoption`: `store.adoptionBytes`, what an instance logosd lists in `artifact_adoption`
##   compares (G505);
## - `input`: a value core owns that enters one of logosd's system records.
##
## A suite compares what it computes with its table, row by row, and then the table's text with
## what `--write` would write. A table is written only by its own suite's `--write`, never by
## `nimble regen`, so no regeneration rewrites it unnoticed. Rewriting one is a decision: its
## commit says what happens to retained sessions and cites G569.

import std/[os, sets, strutils]
import results
import logos_sdk_common/cbor
import logos_sdk_common/base/hex
import logos_sdk_common/crypto/blake3

type
  FactKind* = enum
    fkFacts = "facts"
    fkAdoption = "adoption"
    fkInput = "input"

  FactPin* = object
    name*: string ## unique with its kind; `[A-Za-z0-9._-]`
    kind*: FactKind
    bytes*: seq[byte]

const
  WriteFlag* = "--write"
  ColumnsLine = "name\tkind\tblake3-256\tbytes"
  ShownChars = 160 ## how much of a value a difference shows

proc writeRequested*(): bool =
  ## The suite runs as `<suite> --write`. unittest2 reads an unknown argument as a test-name
  ## filter, so a suite checks this before its first `suite`, writes its table and quits.
  WriteFlag in commandLineParams()

func key(p: FactPin): string =
  p.name & " (" & $p.kind & ")"

func tableText*(title: openArray[string], pins: openArray[FactPin]): string =
  ## The table `--write` writes: `title` as `#` lines, the columns, one row per pin in order.
  for line in title:
    result.add(
      if line.len > 0:
        "# " & line & "\n"
      else:
        "#\n"
    )
  result.add(ColumnsLine & "\n")
  for p in pins:
    result.add(
      p.name & "\t" & $p.kind & "\t" & hex.toHex(blake3(p.bytes)) & "\t" &
        hex.toHex(p.bytes) & "\n"
    )

func readTable*(text: string): Result[seq[FactPin], string] =
  ## A table's rows. Each row's digest must be its bytes' BLAKE3-256, and a name and kind appear
  ## once.
  var
    rows: seq[FactPin]
    seen = initHashSet[string]()
    columns = false
    n = -1
  for line in text.splitLines:
    inc n
    if line.len == 0 or line.startsWith("#"):
      continue
    if not columns:
      if line != ColumnsLine:
        return
          err("line " & $(n + 1) & " is not the columns line `" & ColumnsLine & "`")
      columns = true
      continue
    let f = line.split('\t')
    if f.len != 4:
      return err("line " & $(n + 1) & " has " & $f.len & " fields, not 4")
    var kind = Opt.none(FactKind)
    for k in FactKind:
      if f[1] == $k:
        kind = Opt.some(k)
    if kind.isNone:
      return err("line " & $(n + 1) & ": unknown kind `" & f[1] & "`")
    let bytes = hex.fromHex(f[3]).valueOr:
      return err("line " & $(n + 1) & ": the bytes are not hex: " & error)
    if hex.toHex(blake3(bytes)) != f[2]:
      return err("line " & $(n + 1) & ": the digest is not the bytes' BLAKE3-256")
    let p = FactPin(name: f[0], kind: kind.get, bytes: bytes)
    if p.key in seen:
      return err("line " & $(n + 1) & ": " & p.key & " appears twice")
    seen.incl(p.key)
    rows.add(p)
  if not columns:
    return err("no columns line")
  ok(rows)

func shown(v: CborValue): string =
  let d = toDiag(v)
  if d.len > ShownChars:
    d[0 ..< ShownChars] & "…"
  else:
    d

func label(k: CborValue): string =
  let t = k.getText
  if t.isSome:
    t.get
  else:
    toDiag(k)

func differences(path: string, a, b: CborValue, found: var seq[string]) =
  ## Where `b` differs from `a`: each map key and array index down to the values that differ.
  let at = if path.len > 0: path else: "the value"
  if a.kind == ckMap and b.kind == ckMap:
    for e in a.entries:
      let other = b.lookup(e.key)
      let inner = (if path.len > 0: path & "." else: "") & label(e.key)
      if other.isNone:
        found.add(inner & ": removed (was " & shown(e.value) & ")")
      elif other.get != e.value:
        differences(inner, e.value, other.get, found)
    for e in b.entries:
      if a.lookup(e.key).isNone:
        let inner = (if path.len > 0: path & "." else: "") & label(e.key)
        found.add(inner & ": added (" & shown(e.value) & ")")
  elif a.kind == ckArray and b.kind == ckArray and a.items.len == b.items.len:
    for i in 0 ..< a.items.len:
      if a.items[i] != b.items[i]:
        differences(at & "[" & $i & "]", a.items[i], b.items[i], found)
  else:
    found.add(at & ": " & shown(a) & " -> " & shown(b))

func difference*(old, new: openArray[byte]): string =
  ## What changed from `old` to `new`, named by key when both are CBOR.
  let
    a = decodeCbor(old)
    b = decodeCbor(new)
  if a.isErr or b.isErr:
    return "the bytes differ (" & $old.len & " bytes, then " & $new.len & ")"
  var found: seq[string]
  differences("", a.get, b.get, found)
  if found.len == 0:
    "the bytes differ, the values are equal"
  else:
    found.join("; ")

func consequence*(command: string): string =
  ## [G569] What a changed pin means, and what rewriting the table takes.
  "[G569] A retained logosd store compares these bytes at each start: a static system " &
    "instance whose facts differ is never realized again (static-binding-mismatch, RUNTIME " &
    "l.1319-1322), and a dynamic one cannot start the existing session (G505). If the change " &
    "is meant, rewriting the table with `" & command &
    "` is a decision: its commit says what " &
    "happens to retained sessions and cites G569."

func problems*(
    table: string, title: openArray[string], pins: openArray[FactPin], command: string
): seq[string] =
  ## Each way the committed `table` differs from `pins`, then `consequence` if any does.
  let rows = readTable(table).valueOr:
    return @["the table: " & error, consequence(command)]
  var computed = initHashSet[string]()
  for p in pins:
    computed.incl(p.key)
    var row = Opt.none(FactPin)
    for r in rows:
      if r.key == p.key:
        row = Opt.some(r)
    if row.isNone:
      result.add(p.key & ": no row in the table")
    elif row.get.bytes != p.bytes:
      result.add(p.key & " changed: " & difference(row.get.bytes, p.bytes))
  for r in rows:
    if r.key notin computed:
      result.add(r.key & ": a row that nothing computes now")
  if result.len == 0 and table != tableText(title, pins):
    result.add(
      "the table is not as `" & command & "` writes it (its title or its row order)"
    )
  if result.len > 0:
    result.add(consequence(command))

proc writeTable*(path: string, title: openArray[string], pins: openArray[FactPin]) =
  ## `--write`: the table at `path`, created with its directory.
  createDir(path.parentDir)
  writeFile(path, tableText(title, pins))
