## Core's source tree, for core's suites that scan it (stepW2-X-plan §4 X0.3, X0.5) [IMPL]:
## every file under `coreSrcDir`. X0.5 moved the daemon out of src/, so a scan of it covers core
## alone.

import std/os
import ../../src/logos_core/testing/childbuild

proc coreSources*(): seq[string] =
  ## Every file under `coreSrcDir`, as `walkDirRec` gives it.
  doAssert not dirExists(coreSrcDir / "logos_core" / "daemon"),
    "the daemon is under daemon/"
  for f in walkDirRec(coreSrcDir):
    result.add f
