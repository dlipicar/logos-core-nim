## Rewrites core's committed lcn-gen outputs, from tests/support/genfixtures_core.nim. `nimble
## regen` runs it after the SDK's (sdk/tools/regen_sdk.nim) and before the daemon's
## (daemon/tools/regen_daemon.nim; stepW2-X-plan §4 X0.3).

import results
import logos_sdk/codegen/kitgen
import ../tests/support/genfixtures_core

proc main() =
  writeFile(hostConfigTypesPath, generatedHostConfigTypes().get)
  echo hostConfigTypesPath
  writeFile(trustdocTypesPath, generatedTrustdocTypes().get)
  echo trustdocTypesPath
  writeFile(pmInputTypesPath, generatedPmInputTypes().get)
  echo pmInputTypesPath
  writeFile(storeTypesPath, generatedStoreTypes().get)
  echo storeTypesPath
  writeFile(carrierTypesPath, generatedCarrierTypes().get)
  echo carrierTypesPath
  writeFile(remoteCarrierTypesPath, generatedRemoteCarrierTypes().get)
  echo remoteCarrierTypesPath
  writeFile(caTypesPath, generatedCaTypes().get)
  echo caTypesPath
  writeFile(caKitPath, generatedCaKit().get)
  echo caKitPath
  writeFile(ldrTypesPath, generatedLdrTypes().get)
  echo ldrTypesPath
  writeFile(ldrKitPath, generatedLdrKit().get)
  echo ldrKitPath
  writeFile(policyTypesPath, generatedPolicyTypes().get)
  echo policyTypesPath
  writeFile(stateTypesPath, generatedStateTypes().get)
  echo stateTypesPath
  writeFile(orchTypesPath, generatedOrchTypes().get)
  echo orchTypesPath
  writeFile(orchConfigTypesPath, generatedOrchConfigTypes().get)
  echo orchConfigTypesPath
  writeFile(orchKitPath, generatedOrchKit().get)
  echo orchKitPath
  writeFile(orchStateTypesPath, generatedOrchStateTypes().get)
  echo orchStateTypesPath
  writeFile(pmTypesPath, generatedPmTypes().get)
  echo pmTypesPath
  writeFile(pmKitPath, generatedPmKit().get)
  echo pmKitPath
  for kind in ExportListKind:
    writeFile(pmExportsPath(kind), generatedPmExports(kind).get)
    echo pmExportsPath(kind)
  for f in coreNimFixtures:
    writeFile(f.fixturePath, f.generated.get)
    echo f.fixturePath
  for f in coreHeaderFixtures:
    writeFile(f.fixturePath, f.generated.get)
    echo f.fixturePath

main()
