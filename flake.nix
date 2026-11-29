{
  description = "logos-core-nim: the Logos Core module specs in Nim";

  inputs = {
    # [stepW2-X-plan §6] The SDK by its address, never fetched before its push: every local command
    # overrides it. Its nixpkgs is the one core builds with.
    logos-sdk-nim.url = "github:dlipicar/logos-sdk-nim";
    nixpkgs.follows = "logos-sdk-nim/nixpkgs";
  };

  # [stepW2-X-plan §3.2, §5, §7; DECISIONS G462] Written at the lift by tools/extract/lift.py:
  # nix/core.nix is core's flake body, unchanged from the monorepo, called with this repository's
  # tree and the SDK input. The input's outputs are the SDK body's, and it stands in for the SDK's
  # Nimble fetch (`overrides`; the reader asserts its `rev` against the lock). This file adds what
  # the monorepo's root flake did for core: the mobile runners over core's suites, through the
  # SDK's, CI's groups and shards, and the SDK's shells and formatter.
  outputs =
    {
      self,
      nixpkgs,
      logos-sdk-nim,
    }:
    let
      inherit (nixpkgs) lib;
      sdk = logos-sdk-nim;
      overrides = {
        logos_sdk = logos-sdk-nim;
      };
      nimSources = lib.fileset.toSource {
        root = ./.;
        fileset = lib.fileset.difference ./. (
          lib.fileset.unions (
            map lib.fileset.maybeMissing [
              ./.github
              ./flake.nix
              ./flake.lock
            ]
          )
        );
      };
      core = import ./nix/core.nix {
        inherit nixpkgs sdk overrides;
        tree = {
          root = ./.;
          inherit nimSources;
          dir = ".";
          src = "src";
          tests = "tests";
          nimble = "logos_core.nimble";
          spec = "spec";
        };
      };

      perSystem =
        system:
        let
          t = sdk.lib.forSystem system;
          deps = sdk.lib.mkDeps {
            inherit (t) pkgs;
            lockFile = ./nimble.lock;
            hashesFile = ./nix/nimble-deps.json;
            inherit overrides;
          };
          nimDerivation = t.mkNimDerivation {
            inherit (t) nim;
            inherit deps;
          };
        in
        {
          inherit (t) pkgs;
          android = t.android {
            inherit nimDerivation nimSources;
            inherit (core) testFiles;
          };
          ios = t.ios {
            inherit (t) nim;
            inherit deps nimSources;
            inherit (core) testFiles;
          };
        };
      bySystem = sdk.lib.forAllSystems perSystem;
    in
    core
    // {
      packages = sdk.lib.forAllSystems (
        system:
        let
          s = bySystem.${system};
        in
        core.packages.${system}
        // lib.optionalAttrs (s.android != null) {
          android-suites-x86_64 = s.android.suites-x86_64;
          android-suites-arm64 = s.android.suites-arm64;
        }
      );

      apps = sdk.lib.forAllSystems (
        system:
        let
          s = bySystem.${system};
        in
        core.apps.${system}
        // lib.optionalAttrs (s.android != null) {
          test-android = {
            type = "app";
            program = lib.getExe s.android.testAndroid;
          };
        }
        // lib.optionalAttrs (s.ios != null) {
          test-ios = {
            type = "app";
            program = lib.getExe s.ios.testIos;
          };
        }
      );

      checks = sdk.lib.forAllSystems (
        system:
        core.checks.${system}
        // sdk.lib.repoChecks {
          inherit system;
          package = "core";
          inherit (core) tree;
          baseNimbles = [ (sdk.tree.root + "/${sdk.tree.nimble}") ];
        }
      );

      # CI's groups and shards (the SDK's nix/ci-layout.nix). The counts are the monorepo's at the
      # lift until tools/ci_weights.py recomputes them for core's own checks (stepW2-X-plan §7);
      # they match .github/workflows/ci.yml's `shard` lists.
      legacyPackages = sdk.lib.forAllSystems (
        system:
        let
          s = bySystem.${system};
          isLinux = s.pkgs.stdenv.hostPlatform.isLinux;
        in
        sdk.lib.ciLayout {
          inherit (s) pkgs;
          checks = self.checks.${system};
          shardCount =
            group:
            if isLinux then
              {
                orc-spec = 4;
                refc = 3;
                orc-release = 3;
                asan = 4;
                tsan = 4;
                msan = 5;
              }
              .${group} or 2
            else if group == "orc-spec" then
              3
            else
              2;
          headMinutes = if isLinux then 25 else null;
          weights =
            if builtins.pathExists ./nix/ci-weights.json then lib.importJSON ./nix/ci-weights.json else { };
        }
      );

      inherit (sdk) devShells formatter;
    };
}
