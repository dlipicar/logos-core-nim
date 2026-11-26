## [BCP-0104] for core's sources (stepW2-X-plan §4 X0.3): every `logos.` identifier they name is one
## a Logos specification assigns, a name in core's mirrors or the SDK's, or its namespace, or one
## listed with its line. The SDK's sources and the daemon's are their own packages' cases.

import std/[sequtils, strutils]
import unittest2
import logos_sdk/testing/[namescan, sdk_mirrored_names, specdata]
import ../src/logos_core/testing/core_mirrored_names as core_names
import ./support/coretree

const Assigned =
  [("logos.route-ticket.random-256", "TRANSPORT l.1004, outside a CDDL block")]
  ## Names a specification assigns outside any mirrored block, with where.

suite "core.names: the `logos.` identifiers of core's sources (BCP §5.5)":
  test "the mirrored names are core's mirrors' names, as this tokenizer reads them (run `spectrace pins --write` if not)":
    check mirroredTokens(core_names.MirroredFiles.mapIt(mirror(it))) ==
      @(core_names.MirroredNames)

  test "[BCP-0104] [TXT-0351] [TXT-0349] [TXT-0368] [TXT-0369] every `logos.` identifier core names is one a Logos specification assigns: a mirrored name or its namespace, or one listed with its line; none names a provenance profile":
    let names = @(core_names.MirroredNames) & @(sdk_mirrored_names.MirroredNames)
    var scanned, seen = 0
    for f in coreSources():
      inc scanned
      for t in codeTokens(f):
        checkpoint f & ": " & t
        check t.isAssigned(names) or Assigned.anyIt(it[0] == t)
        check not t.startsWith("logos.package-provenance")
        inc seen
    check scanned > 100
    check seen > 0
