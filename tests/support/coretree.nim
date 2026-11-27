## Core's source tree, for core's suites that scan it (stepW2-X-plan §4 X0.3) [IMPL]. Until X0.5
## moves the daemon out of src/, its files are there too: `coreSources` leaves them out, so a scan
## of core covers core alone. X0.5 drops `DaemonSources`, and `coreSources` becomes a walk of
## `coreSrcDir`.

import std/[os, sequtils, strutils]
import ../../src/logos_core/testing/childbuild

const DaemonSources* = [
  "logos_core/daemon/", "logos_core/cli/", "logosd.nim", "logosctl.nim", "lcn_call.nim",
  "logos_keyholder.nim",
]
  ## The daemon's files under `coreSrcDir`, `/`-separated, a directory ending in `/`:
  ## tools/restructure/liftmap.toml's X0.5 moves out of src/.

func isDaemonSource*(rel: string): bool =
  ## Whether `rel`, a `/`-separated path under `coreSrcDir`, is one of the daemon's.
  DaemonSources.anyIt(
    if it.endsWith("/"):
      rel.startsWith(it)
    else:
      rel == it
  )

proc checkDaemonSources*() =
  ## Each entry names a file or directory that exists, so a renamed daemon file cannot be
  ## scanned as core's.
  for p in DaemonSources:
    let path = coreSrcDir / p
    doAssert (if p.endsWith("/"): dirExists(path) else: fileExists(path)), path

proc coreSources*(): seq[string] =
  ## Every file under `coreSrcDir` but the daemon's, as `walkDirRec` gives it.
  checkDaemonSources()
  for f in walkDirRec(coreSrcDir):
    if not f.relativePath(coreSrcDir).replace('\\', '/').isDaemonSource:
      result.add f
