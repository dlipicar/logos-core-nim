{
  description = "logos-core-nim: the Logos Core module specs in Nim";

  inputs = {
    # The release-25.11 commit logos-storage-nim pins, so the Nim 2.2.14
    # overlay builds the same compiler derivation.
    nixpkgs.url = "github:NixOS/nixpkgs/cd648d6ea62bc0ffba91e61fcfe5e33c1e2004b1";
    # Only for nph 0.7.0 (release-25.11 has 0.6.1, which formats differently).
    nixpkgs-nph.url = "github:NixOS/nixpkgs/f4a03c008967841f2a0b3cb7c436fc6fc31671f6";
    # The specs under implementation.
    logos-lips = {
      url = "git+https://github.com/logos-co/logos-lips?ref=draft/logos-core-module-specs&rev=6cac8335af8cea0e5d4e2f9ccb2e584c5b27a7c2";
      flake = false;
    };
  };

  # [DECISIONS G462; stepW2-X-plan §4 X0.6] The monorepo's flake wires the three packages' flake
  # bodies, each a function of its upstream's outputs: nix/sdk.nix, nix/core.nix (the SDK's) and
  # nix/daemon.nix (the SDK's and core's). At the lift each becomes its repository's flake body
  # unchanged, called with its own tree. This file adds what only the monorepo has: the one source
  # tree, the checks that read all three packages' trees, the mobile runners over every suite, and
  # CI's groups and shards.
  outputs =
    {
      self,
      nixpkgs,
      nixpkgs-nph,
      logos-lips,
    }:
    let
      inherit (nixpkgs) lib;

      # Every package builds from the one tree: inside the monorepo the daemon and core require
      # none of ours (G434's fallback), and config.nims's search paths find them.
      nimSources = lib.fileset.toSource {
        root = ./.;
        fileset = lib.fileset.unions [
          ./logos_core.nimble
          # test_lockcheck checks the helper against the real lock (DECISIONS G436).
          ./nimble.lock
          ./config.nims
          ./.nph.toml
          ./src
          ./sdk
          # The daemon and its shell: sources, suites, documents, service units and tools
          # (stepW2-X-plan §4 X0.5). test_daemon_config checks the documented CDDL is the
          # one in src, test_deployment the deployment document's facts block, and the
          # logosd package compiles in liblcn_call's digest by daemon/tools/artifact_hash.nim
          # (G343).
          ./daemon
          ./tests
          ./spec
          # test_host checks the documented schema is the one in src.
          ./docs/HOST-CONFIG.md
          # test_authority loads the documented example policy and format.
          ./docs/AUTHORITY-POLICY.md
          # test_resolver checks the documented resolver maxima are the ones in src (G361).
          ./docs/CONFORMANCE.md
        ];
      };
      # Where each package's parts are in it (nix/sdk.nix's `tree`).
      treeOf =
        layout:
        {
          root = ./.;
          inherit nimSources;
        }
        // layout;

      sdk = import ./nix/sdk.nix {
        inherit nixpkgs nixpkgs-nph logos-lips;
        tree = treeOf {
          dir = "sdk";
          src = "sdk/src";
          tests = "sdk/tests";
          nimble = "sdk/logos_sdk.nimble";
        };
      };
      core = import ./nix/core.nix {
        inherit nixpkgs sdk;
        tree = treeOf {
          dir = ".";
          src = "src";
          tests = "tests";
          nimble = "logos_core.nimble";
        };
      };
      daemon = import ./nix/daemon.nix {
        inherit nixpkgs sdk core;
        tree = treeOf {
          dir = "daemon";
          src = "daemon/src";
          tests = "daemon/tests";
          tools = "daemon/tools";
          nimble = "daemon/logos_daemon.nimble";
        };
      };

      inherit (sdk.lib) forAllSystems;

      # The packages' outputs in one set, refused when two packages give one name different
      # outputs. A re-export is the same output under the same name (core's `lcn-gen`, the
      # daemon's `logos-module-host`; stepW2-X-plan §3.2, §3.3), so it is taken once.
      disjoint =
        what: parts:
        let
          names = lib.concatMap builtins.attrNames parts;
          twice = lib.unique (lib.filter (n: lib.count (m: m == n) names > 1) names);
          idOf = v: v.drvPath or v.program or null;
          ids = n: map (p: idOf p.${n}) (lib.filter (p: p ? ${n}) parts);
          clashes = lib.filter (
            n: builtins.elem null (ids n) || lib.length (lib.unique (ids n)) > 1
          ) twice;
        in
        assert lib.assertMsg (clashes == [ ])
          "${what}: more than one package has ${lib.concatStringsSep ", " clashes}";
        lib.foldl' (a: b: a // b) { } parts;
      # [IMPL] A check of the SDK or the daemon whose name core's checks have too (the lints and
      # no-test-hooks, which every package runs over its own tree) gets its package's name in
      # front: `sdk-nph`, `daemon-nph`. Suites and every other check keep their names.
      prefixed =
        pkg: system: checks:
        lib.mapAttrs' (
          n: v: lib.nameValuePair (if core.checks.${system} ? ${n} then "${pkg}-${n}" else n) v
        ) checks;

      perSystem =
        system:
        let
          t = sdk.lib.forSystem system;
          inherit (t) pkgs python spectrace;
          # Core's suites first, as the runners have always listed them.
          testFiles = core.testFiles ++ sdk.testFiles ++ daemon.testFiles;

          # The mobile runners (the SDK's), over every suite. Android: x86_64 Linux hosts only,
          # where the emulator has KVM. iOS: Apple silicon hosts with Xcode. Not part of `checks`.
          deps = sdk.lib.mkDeps {
            inherit pkgs;
            lockFile = ./nimble.lock;
            hashesFile = ./nix/nimble-deps.json;
          };
          nimDerivation = t.mkNimDerivation {
            inherit (t) nim;
            inherit deps;
          };
          android = t.android { inherit nimDerivation nimSources testFiles; };
          ios = t.ios {
            inherit (t) nim;
            inherit deps nimSources testFiles;
          };

          # The checks that read every package's tree.
          specSources = lib.fileset.toSource {
            root = ./.;
            fileset = lib.fileset.unions [
              ./spec
              ./conformance
              ./tests
              ./sdk/tests
              ./sdk/conformance
              # The daemon's suites, claims and inspection items (stepW2-X-plan §4 X0.4, X0.5),
              # and the lift map, which spectrace's package_tests reads.
              ./daemon/tests
              ./daemon/conformance
              ./tools/restructure/liftmap.toml
              ./oracle
              ./sdk/src/logos_sdk/pins.nim
              ./src/logos_core/pins.nim
              # spec-pins checks each package's mirrored names module against its mirrors
              # (spectrace NAMES_NIM; stepW2-X-plan §4 X0.3).
              ./sdk/src/logos_sdk/testing/sdk_mirrored_names.nim
              ./src/logos_core/testing/core_mirrored_names.nim
              ./sdk/src/logos_sdk/base/nfc_tables.nim
              # spec-deploydoc checks the deployment document against the claims (G309).
              ./daemon/docs/DEPLOYMENT.md
            ];
          };
          # `spectrace pending` also reads the code a reading names and the decision rows (DECISIONS I104).
          pendingSources = lib.fileset.toSource {
            root = ./.;
            fileset = lib.fileset.unions [
              ./spec
              ./conformance
              ./tests
              ./sdk/tests
              ./sdk/conformance
              ./daemon/tests
              ./daemon/conformance
              ./src
              ./sdk/src
              ./daemon/src
              ./docs/DECISIONS.md
              ./daemon/docs/DEPLOYMENT.md
            ];
          };
          specCheckIn =
            sources: name: command:
            pkgs.runCommand name { nativeBuildInputs = [ spectrace python ]; } ''
              cd ${sources}
              # A subshell: under `set -e` a failure before the last step of an
              # `a && b` list would not stop the script, and the check would pass.
              ( ${command} ) || exit 1
              touch $out
            '';
          specCheck = specCheckIn specSources;
          # [stepW2-X-plan §4 X0.7] The spec checks over all three trees, until X0.7 gives each
          # package its own, with the upstream ledgers through `--sdk-root` and `--core-root`.
          specChecks = {
            spec-mirrors = specCheck "spec-mirrors" "spectrace mirror --self-test && spectrace mirror";
            spec-pins = specCheck "spec-pins" "spectrace pins --self-test && spectrace pins";
            spec-ledger = specCheck "spec-ledger" "spectrace check";
            spec-owners = specCheck "spec-owners" "spectrace owners --self-test && spectrace owners";
            spec-gate = specCheck "spec-gate" "spectrace gate --closed-tier 1 --closed-tier 2 --closed-tier 3 --closed-tier 4 --closed-tier 4b";
            spec-deploydoc = specCheck "spec-deploydoc" "spectrace deploydoc";
            spec-pending = specCheckIn pendingSources "spec-pending" "spectrace pending --self-test && spectrace pending";
            oracle-selftest = specCheck "oracle-selftest" "python3 oracle/selftest.py && python3 oracle/gen_cddl_vectors.py --check && python3 oracle/gen_hash_vectors.py --check && python3 oracle/gen_cose_vectors.py --check && python3 oracle/gen_nfc_tables.py --check";
          };
          # The whole tree but build outputs: lint-packaging's address rule and lint-xpkg read
          # every file.
          wholeTree = lib.cleanSourceWith {
            src = ./.;
            filter =
              path: _:
              let
                name = baseNameOf path;
              in
              !(lib.elem name [ ".git" "build" "nimbledeps" "nimcache" ] || lib.hasPrefix "result" name);
          };
          monorepoChecks = specChecks // {
            # [DECISIONS I147] One `importc` of each function our C sources define: a second copy
            # of its prototype falls behind when its parameters change, and still compiles. Over
            # every package's tree, since a function one package defines may be imported in another.
            lint-cimports = pkgs.runCommand "lint-cimports" { nativeBuildInputs = [ pkgs.python3 ]; } ''
              cd ${nimSources}
              python3 ${./tools/lint/cimports.py} --self-test
              python3 ${./tools/lint/cimports.py} src sdk/src sdk/tests tests daemon/src daemon/tests
              touch $out
            '';
            # [DECISIONS G442] Every environment a test gives a Module Host names the sanitizer
            # variables (src/logos_core/testing/sanitizerenv.nim), so a sanitizer check sees its hosts'
            # reports. Over every package's tests, against the one list.
            lint-sanitizer-env = pkgs.runCommand "lint-sanitizer-env" { nativeBuildInputs = [ pkgs.python3 ]; } ''
              cd ${nimSources}
              python3 -I ${./tools/lint/sanitizerenv.py} --self-test
              python3 -I ${./tools/lint/sanitizerenv.py} tests sdk/tests daemon/tests src/logos_core/testing
              touch $out
            '';
            # [DECISIONS G433-G436] The SDK's, core's and the daemon's Nimble packages: install lists,
            # requirements, the lock against the SDK's ranges, the Nimble 0.26 guard, and no
            # hand-typed URL of our repositories (tools/lint/packaging.py).
            lint-packaging = pkgs.runCommand "lint-packaging" { nativeBuildInputs = [ pkgs.python3 ]; } ''
              cd ${wholeTree}
              python3 ${./tools/lint/packaging.py} --self-test
              python3 ${./tools/lint/packaging.py}
              touch $out
            '';
            # [DECISIONS G506] No read leaves its file's package, by the lift's path map
            # (tools/restructure/liftmap.toml): every finding is allowed, or pending a named step
            # (tools/lint/xpkg.toml). xpkg.py reads layers.py beside it, so it runs from the copied
            # tree.
            lint-xpkg = pkgs.runCommand "lint-xpkg" { nativeBuildInputs = [ pkgs.python3 ]; } ''
              cd ${wholeTree}
              python3 -I tools/lint/xpkg.py --self-test
              python3 -I tools/lint/xpkg.py
              touch $out
            '';
            # The import direction between the SDK, core, the daemon and the CLI.
            lint-layers = pkgs.runCommand "lint-layers" { nativeBuildInputs = [ pkgs.python3 ]; } ''
              cd ${nimSources}
              python3 ${./tools/lint/layers.py} --self-test
              python3 ${./tools/lint/layers.py} --config ${./tools/lint/layers.toml}
              touch $out
            '';
            # The suites a change can reach (tools/affected_suites.py, wave 2's merge rule 1): its
            # planted cases, and on this tree the suites the rule names for genfixtures.nim,
            # DAEMON.md and commitment/choice.nim.
            affected-suites =
              let
                tool = lib.fileset.toSource {
                  root = ./tools;
                  fileset = lib.fileset.unions [
                    ./tools/affected_suites.py
                    ./tools/lint/layers.py
                    ./tools/sanitizer/dlopen_suites.py
                  ];
                };
              in
              pkgs.runCommand "affected-suites" { nativeBuildInputs = [ pkgs.python3 ]; } ''
                cd ${nimSources}
                python3 -I ${tool}/affected_suites.py --self-test --root .
                # [DECISIONS I77 (8)] The aarch64 -msan skip list is this tree's library loaders.
                python3 -I ${tool}/sanitizer/dlopen_suites.py --self-test --root .
                python3 -I ${tool}/sanitizer/dlopen_suites.py --root . --check ${./nix/msan-dlopen-suites.json}
                touch $out
              '';
          };
        in
        {
          inherit
            pkgs
            android
            ios
            monorepoChecks
            ;
        };

      bySystem = forAllSystems perSystem;
    in
    {
      inherit (sdk) lib overlays;

      packages = forAllSystems (
        system:
        let
          s = bySystem.${system};
        in
        disjoint "packages" [
          sdk.packages.${system}
          core.packages.${system}
          daemon.packages.${system}
          (lib.optionalAttrs (s.android != null) {
            android-sdk = s.android.sdk.androidsdk;
            android-suites-x86_64 = s.android.suites-x86_64;
            android-suites-arm64 = s.android.suites-arm64;
          })
        ]
      );

      apps = forAllSystems (
        system:
        let
          s = bySystem.${system};
        in
        disjoint "apps" [
          sdk.apps.${system}
          core.apps.${system}
          daemon.apps.${system}
          (lib.optionalAttrs (s.android != null) {
            test-android = {
              type = "app";
              program = lib.getExe s.android.testAndroid;
            };
          })
          (lib.optionalAttrs (s.ios != null) {
            test-ios = {
              type = "app";
              program = lib.getExe s.ios.testIos;
            };
          })
        ]
      );

      checks = forAllSystems (
        system:
        disjoint "checks" [
          (prefixed "sdk" system sdk.checks.${system})
          core.checks.${system}
          (prefixed "daemon" system daemon.checks.${system})
          bySystem.${system}.monorepoChecks
        ]
      );

      # CI's groups and shards (nix/ci-layout.nix), with this repository's counts: they must
      # match the `shard` lists in .github/workflows/ci.yml. On Linux a part whose heaviest check
      # weighs at least 25 minutes builds it as its head. macOS builds orc-spec as three parts and
      # refc and orc-release as two, without heads (its runners have three cores, and the weights
      # are x86_64 Linux times): on b823baa (run 45616293974) refc and orc-release, each whole,
      # reached the 90-minute limit, and orc-spec's two parts took 88 and 83 minutes. There too
      # the two x86_64 orc-release shards reached it, with the Package Manager's and the remote
      # suites at 11 to 37 minutes each; they are three on Linux since.
      legacyPackages = forAllSystems (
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

      devShells = forAllSystems (
        system:
        let
          s = bySystem.${system};
          t = sdk.lib.forSystem system;
        in
        sdk.devShells.${system}
        // lib.optionalAttrs (s.android != null) {
          # adb, the emulator and the NDK, for working on a device by hand.
          android = s.pkgs.mkShell {
            packages = [
              t.nim
              s.pkgs.nimble
              s.android.sdk.androidsdk
            ];
            ANDROID_SDK_ROOT = "${s.android.sdk.androidsdk}/libexec/android-sdk";
            ANDROID_NDK_ROOT = "${s.android.sdk.ndk-bundle}/libexec/android-sdk/ndk-bundle";
          };
        }
      );

      inherit (sdk) formatter;
    };
}
