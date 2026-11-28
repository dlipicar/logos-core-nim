# logos-core-nim

The Logos Core Runtime engine, Module Loader, Capability Authority, reference orchestrator, Module Host (`logos-module-host`), remote transport (`logos_remote`), Package Manager (`lcn-pkg`, `liblogos_package_manager`), and Host Embedding API (`liblogos_runtime`) in Nim.

Companion repositories:
- `logos-sdk-nim`: layer-1 primitives, `lcn-gen`, module kit, `spectrace`, and shared Nix/lint tooling.
- `logosd-nim`: the `logosd` daemon, `logosctl` CLI, `lcn_call`, and `logos_keyholder` (transitional commit 1: `daemon/` remains here until `logosd-nim` is lifted in commit 2).

## Building and testing

### With Nix

```bash
nix flake check
nix build .#logos-module-host .#logos-remote .#lcn-pkg
nix run .#lcn-gen -- --help
```

### With Nimble

Every Nimble command passes `--useSystemNim` so Nimble uses the pinned Nim 2.2.14 compiler on `PATH` and never writes a `nim` entry into `nimble.lock`:

```bash
nimble --useSystemNim setup -l
nimble --useSystemNim test
nimble --useSystemNim test_refc
nimble --useSystemNim test_release
nimble --useSystemNim build_runtime_lib
```
