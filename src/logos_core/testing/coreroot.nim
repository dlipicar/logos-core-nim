## Core's own directories for its test helpers (`kittree`, `coredocs`, `childbuild`): where they were
## compiled, in a checkout and an installed package alike (DECISIONS G435, G459), and on a phone the
## same place below `LCN_CORE_ROOT` (G901). A directory is named by its compiled place, never by a
## layout: a checkout holds `logos_core/` under `src/`, and an installed core holds it under `src/` or at
## the package's own root (both are made, G459). The helpers depend on neither.

import std/os
import logos_sdk_common/testing/repopaths

const coreSrcBuilt = sourceDir(2)
  ## the directory that holds `logos_core/` as compiled (this file is `logos_core/testing/coreroot.nim`):
  ## a checkout's `src/`; an installed package's `src/` or its own directory

proc coreDirBelow(built, below: string): string =
  let root = getEnv("LCN_CORE_ROOT")
  if root.len == 0:
    built
  else:
    root / "src" / below

template coreDirAt*(built: static string): string =
  ## `built`, one of core's directories as compiled. When `LCN_CORE_ROOT` is set, as a phone's runner
  ## sets it to core's checkout tree, the same directory below that tree's `src/`, by its place below
  ## the directory that holds `logos_core/` as compiled, so either layout maps onto the checkout's.
  ## While compiling, `built` itself, as `repopaths.rootIn` gives.
  when nimvm:
    built
  else:
    coreDirBelow(built, static(relativePath(built, coreSrcBuilt)))
