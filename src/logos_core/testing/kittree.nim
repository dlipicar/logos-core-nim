## Core's kit fixtures for suites in any repository [DECISIONS G459]: the vault
## and bulk kits (`kit/`) and their generated files (`generated/`), installed
## with core as the SDK's fixtures are with the SDK (`logos_sdk/testing`'s
## `fixtureDir`). Their directories are absolute, under this file's own
## directory, in a checkout and in an installed package alike, so a suite reads
## them through these templates, never by a path from the working directory. On
## a phone they follow `LCN_CORE_ROOT` (`coreroot`; DECISIONS G901).

import std/os
import logos_sdk/testing/kitbuild
import ./coreroot

export kitbuild

const coreTestingBuilt = sourceDir()
  ## `logos_core/testing/` as compiled, in a checkout or an installed package

template coreTestingDir*(): string =
  ## `logos_core/testing/`, wherever the package is
  coreDirAt(coreTestingBuilt)

template coreKitDir*(): string =
  ## the kit sources and their contracts
  coreTestingDir / "kit"

template coreKitGeneratedDir*(): string =
  ## the generated kits, calls and headers of those contracts
  coreTestingDir / "generated"

proc coreKitTreeOf*(suite: string): KitTree =
  ## `kitTreeOf(suite)` with core's kit directories after the suite's own and
  ## before the SDK's fixtures: a suite in core's repository or a dependent's
  ## builds core's kits as its own.
  result = kitTreeOf(suite)
  result.sources.insert(coreKitDir, 1)
  result.generated.insert(coreKitGeneratedDir, 1)

template coreKitTree*(): KitTree =
  ## The calling suite's tree with core's kits: paths follow the suite, not
  ## this helper.
  coreKitTreeOf(instantiationInfo(fullPaths = true).filename)
