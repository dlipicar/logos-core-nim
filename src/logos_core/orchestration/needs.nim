## What the reference orchestration module calls, for the grants a host gives
## its instance (DECISIONS I94, P5; RUNTIME l.182-184, l.2553-2560).
##
## The module calls `get_self` (which needs no grant, l.2555), `list_modules`
## and `get_readiness` over the whole scope (TF-09, G161), `recover_module`
## on any instance with requested intent, and subscribes to five Runtime
## Control events. It is the origin of what it starts: the authority and the
## `start` defaults (`start_module`), and the `stop` defaults (`stop_module`).
## Those instances' execution and ambient permissions are what 4b-6 grants
## with them, under the scope names 4b-4 defines.
##
## [IMPL-DECISION G562] A deployment's preparations (`prepare.nim`) add, for
## each entry, on the contract it names (else the instance's primary one):
## `discover`, for `describe_provider`, which asks with no provider; and
## `establish_route` and `call` on that module's providers, for the named
## method and its undo method when there is one (`preparationNeeds`). With
## any entry, the module also calls the Runtime Control methods
## `PreparationRcMethods`: `describe_provider` and `establish_route` for each
## call's route, and `close_route` after it (W3-S.3). Under `allow-all` nothing
## more is needed.

{.push raises: [], gcsafe.}

import results
import ./[prepare, settings]

const
  EveryInstanceMethods* =
    ["get_self", "list_modules", "get_readiness", "recover_module"]
  PreparationRcMethods* = ["describe_provider", "establish_route", "close_route"]
    ## [IMPL-DECISION G562] the Runtime Control methods a preparation's call
    ## makes (`prepare.nim`), with any entry
  SubscribedEvents* = [
    "logos.runtime_control.module_state_changed_event",
    "logos.runtime_control.execution_state_changed_event",
    "logos.runtime_control.inventory_changed_event",
    "logos.runtime_control.configuration_state_changed_event",
    "logos.runtime_control.permission_settings_changed_event",
  ]

type
  OriginNeed* = object ## One instance the module requests a lifecycle change of.
    module*, instance*: string
    methodName*: string ## `start_module` or `stop_module`

  OrchestratorNeeds* = object
    everyInstance*: seq[string] ## methods called on any instance
    events*: seq[string] ## events subscribed to
    origins*: seq[OriginNeed] ## the authority first, then the defaults

type PreparationNeed* = object
  ## [IMPL-DECISION G562] One preparation entry's grants: `discover` on the
  ## contract, and `establish_route` and `call` for these methods of it.
  module*, instance*: string ## exactly one, as the entry names it
  contract*: seq[byte] ## empty: the instance's primary contract
  methodName*: string
  undoMethod*: string ## empty: none

proc preparationNeeds*(entries: openArray[Preparation]): seq[PreparationNeed] =
  ## [IMPL-DECISION G562] P5's preparations.
  for e in entries:
    result.add(
      PreparationNeed(
        module: e.module,
        instance: e.instance,
        contract: e.contract,
        methodName: e.methodName,
        undoMethod: (if e.undo.isSome: e.undo.get.methodName else: ""),
      )
    )

proc orchestratorNeeds*(c: OrchestratorSettings): Result[OrchestratorNeeds, string] =
  ## [I94] P5: what a value makes the module call.
  let s = ?settingsOf(c)
  var n =
    OrchestratorNeeds(everyInstance: @EveryInstanceMethods, events: @SubscribedEvents)
  for d in s.defaults:
    n.origins.add(
      OriginNeed(
        module: d.module,
        instance: d.instance,
        methodName: (if d.kind == defaultStop: "stop_module" else: "start_module"),
      )
    )
  ok(n)

{.pop.}
