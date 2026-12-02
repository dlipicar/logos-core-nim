## A child of `test_coredumps` (DECISIONS G795): it calls the steps of
## `logos_core/coredumps.nim` its arguments name, in order, and writes its own
## settings after each, one line `<soft> <hard> <filter>` (`-` without a filter;
## a limit of RLIM_INFINITY is `unlimited`), or `error <text>` first if the step
## failed. `raise` tries to raise the hard limit and writes `raised` or `kept`.

import std/[os, posix, strutils]
import ../../src/logos_core/coredumps

var RLIMIT_CORE {.importc, header: "<sys/resource.h>".}: cint
var RLIM_INFINITY {.importc, header: "<sys/resource.h>".}: int

proc show(l: int): string =
  if l == RLIM_INFINITY:
    "unlimited"
  else:
    $l

proc report(r: Result[void, string]) =
  if r.isErr:
    echo "error ", r.error
  var l: RLimit
  doAssert getrlimit(RLIMIT_CORE, l) == 0
  let filter =
    when defined(linux):
      readFile("/proc/self/coredump_filter").strip
    else:
      "-"
  echo show(l.rlim_cur), " ", show(l.rlim_max), " ", filter

for step in commandLineParams():
  case step
  of "found":
    report(Result[void, string].ok())
  of "hold":
    report(holdCoreDumps())
  of "settle-off":
    report(settleCoreDumps(allow = false))
  of "settle-on":
    report(settleCoreDumps(allow = true))
  of "off":
    report(coreDumpsOff())
  of "raise":
    var l: RLimit
    doAssert getrlimit(RLIMIT_CORE, l) == 0
    l.rlim_max = RLIM_INFINITY
    echo if setrlimit(RLIMIT_CORE, l) == 0: "raised" else: "kept"
  else:
    quit("unknown step " & step, 64)
