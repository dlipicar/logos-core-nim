## The daemon's source tree, for the daemon's suites that scan it (stepW2-X-plan §4 X0.3, X0.5)
## [IMPL]: `src/` of the repository this file is in.

import std/os

const daemonSrcDir* = currentSourcePath().parentDir.parentDir.parentDir / "src"
  ## The daemon's sources, wherever its repository is

proc daemonSources*(): seq[string] =
  ## Every file of the daemon's, as `walkDirRec` gives it.
  doAssert dirExists(daemonSrcDir / "logos_daemon"), daemonSrcDir
  for f in walkDirRec(daemonSrcDir):
    result.add f
