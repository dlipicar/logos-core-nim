## `logos-module-host`: the Module Host program (Tier 4b step 4b-3; DECISIONS
## G264; plan §2.2; Windows M12). A Module Loader starts it, one process per
## hosted realization; run any other way (or on an unqualified Windows build,
## G333) it exits 2.

from std/cmdline import commandLineParams
import logos_core/coredumps
import logos_core/host/main

guardCoreDumps("logos-module-host", commandLineParams()) # [G795] before any module
runHost()
