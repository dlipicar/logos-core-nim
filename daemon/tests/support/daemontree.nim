## The daemon's source tree, for the daemon's suites that scan it (stepW2-X-plan §4 X0.3) [IMPL].
## Until X0.5 moves it to its own directory, it is coretree's `DaemonSources` under core's src/;
## X0.5 makes `daemonSources` a walk of that directory.

import std/[os, strutils]
import ../../src/logos_core/testing/childbuild
import ./coretree

proc daemonSources*(): seq[string] =
  ## Every file of the daemon's, as `walkDirRec` gives it.
  checkDaemonSources()
  for f in walkDirRec(coreSrcDir):
    if f.relativePath(coreSrcDir).replace('\\', '/').isDaemonSource:
      result.add f
