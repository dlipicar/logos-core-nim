## What the start of a `direct_dynamic` instance whose library is missing fails with.

from ../../src/logos_core/directstatic import DirectStaticOnly

const MissingArtifact* =
  when DirectStaticOnly:
    "loader-unsupported-strategy" # refused before the file is looked for (G900)
  else:
    "loader-artifact-unavailable"
