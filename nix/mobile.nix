# The Host Embedding C library for phones, and the audit of any library for one (DECISIONS G910):
# `logos-runtime-android-{x86_64,arm64}`, built here with the pinned NDK, and `build-ios-runtime`,
# which builds the frameworks with the host's Xcode when it runs (I47). Both are liblogos-runtime's
# build (nix/core.nix) for another target, so `direct_static` alone is realized
# (src/logos_core/directstatic.nim), and both are linked with the list of `logos_runtime.h`'s
# functions: an app's linker sees the Host Embedding API and nothing else. [IMPL]
{
  lib,
  pkgs,
  version,
  nimSources,
  nim,
  deps,
  nimDerivation,
  lcnGen,
  # The `noTestHooks` of the SDK's toolchain.
  noTestHooks,
  # The SDK's `android` outputs (common's nix/android.nix), null on hosts without them.
  android,
}:
let
  audit = pkgs.writeShellApplication {
    name = "mobile-audit";
    runtimeInputs = [ pkgs.python3 ];
    text = ''
      exec python3 -I ${../tools/mobile/libaudit.py} "$@"
    '';
  };

  # What a library that maps no library and starts no program has no use for (G900).
  refuse = lib.escapeShellArgs (
    map (s: "--refuse=${s}") [
      "dlopen"
      "android_dlopen_ext"
      "dlsym"
      "dlvsym"
      "posix_spawn*"
      "fork"
      "vfork"
      "exec*"
      "fexecve"
      "system"
      "popen"
    ]
  );

  # The C headers, and the export list twice, each from its own source: `link/` from the library's
  # exported procedures, which the linkers take, and `logos_runtime.exports` from the generated
  # header, which the audit holds the result against. A function only one of them has is a fault.
  api = pkgs.runCommand "logos-runtime-api" { nativeBuildInputs = [ lcnGen ]; } ''
    mkdir -p $out/include $out/link
    lcn-gen logos-types --out:$out/include
    lcn-gen logos-runtime --out:$out/include
    sed -nE 's/.*\{\.exportc: "([a-z_]+)", dynlib, cdecl\.\}.*/\1/p' \
      ${nimSources}/src/liblogos_runtime.nim > names
    [ -s names ]
    sed 's/^/_/' names > $out/link/logos_runtime.exports
    { echo "{ global:"; sed 's/$/;/' names; echo "local: *; };"; } > $out/link/logos_runtime.map
    sed -nE 's/^logos_result_t (logos_runtime_[a-z_]+)\($/_\1/p;
             s/^logos_result_t (logos_runtime_[a-z_]+)\(.*\);$/_\1/p' \
      $out/include/logos_runtime.h > $out/logos_runtime.exports
  '';

  # liblogos-runtime's own switches.
  nimFlags = "--mm:orc --app:lib --nimMainPrefix:liblogos_runtime -d:noSignalHandler -d:release";

  # Android, as nix/android.nix of the common SDK builds the suites (I46): API 33 and the NDK's clang.
  minApi = "33";
  ndk = "${android.sdk.ndk-bundle}/libexec/android-sdk/ndk-bundle/toolchains/llvm/prebuilt/linux-x86_64";
  abis = {
    x86_64 = {
      cpu = "amd64";
      triple = "x86_64-linux-android";
    };
    arm64 = {
      cpu = "arm64";
      triple = "aarch64-linux-android";
    };
  };
  target = abi: "--target=${abis.${abi}.triple}${minApi}";
  auditAndroid =
    abi:
    "${lib.getExe audit} --platform android-${abi} --platform-libs ${ndk}/sysroot/usr/lib/${abis.${abi}.triple}/${minApi}";

  androidRuntime =
    abi:
    nimDerivation {
      pname = "logos-runtime-android-${abi}";
      inherit version;
      src = nimSources;
      buildPhase = ''
        runHook preBuild
        export CC=${ndk}/bin/clang CXX=${ndk}/bin/clang++
        mkdir -p build/lib
        nim c ${nimFlags} --os:android --cpu:${abis.${abi}.cpu} --cc:clang \
          --passC:${target abi} --passL:${target abi} \
          --passL:-Wl,-soname,liblogos_runtime.so --passL:-Wl,-z,max-page-size=16384 \
          --passL:-Wl,--version-script=${api}/link/logos_runtime.map \
          -o:build/lib/liblogos_runtime.so src/liblogos_runtime.nim
        ${ndk}/bin/llvm-strip --strip-unneeded build/lib/liblogos_runtime.so
        runHook postBuild
      '';
      installPhase = ''
        runHook preInstall
        ${auditAndroid abi} ${refuse} --exports ${api}/logos_runtime.exports \
          build/lib/liblogos_runtime.so
        install -Dm755 -t $out/lib build/lib/liblogos_runtime.so
        cp -r ${api}/include $out/include
        runHook postInstall
      '';
      # The host's strip and patchelf have no business with Android binaries.
      dontFixup = true;
    };
  androidPackages = lib.mapAttrs' (
    abi: _: lib.nameValuePair "logos-runtime-android-${abi}" (androidRuntime abi)
  ) abis;

  # The audit's own check: a library it takes, and planted faults it names.
  auditPlanted = pkgs.runCommand "mobile-audit-planted" { } (
    ''
      echo 'int planted_call(void) { return 1; }' > good.c
      echo 'int planted_gone(void); int planted_call(void) { return planted_gone(); }' > undefined.c
      echo 'int planted_call(void) { return 1; } int planted_more(void) { return 2; }' > more.c
      printf '%s\n' '#include <dlfcn.h>' \
        'int planted_call(void) { return dlopen("x", RTLD_NOW) != 0; }' > mapping.c
      echo '_planted_call' > planted.exports
      refused() { # refused FAULT [ARG...]
        if audit "''${@:2}" 2> faults; then
          echo "not refused: $1"
          exit 1
        fi
        cat faults
        grep -qF -- "$1" faults
      }
    ''
    + lib.concatMapStrings (abi: ''
      audit() {
        ${auditAndroid abi} --exports planted.exports "$@" libplanted.so
      }
      build() {
        ${ndk}/bin/clang ${target abi} -shared -fPIC -Wl,-soname,libplanted.so \
          -Wl,-z,max-page-size=16384 -o libplanted.so "$@"
      }
      build good.c
      audit
      build undefined.c
      refused 'undefined symbol planted_gone: in no platform library it needs'
      build more.c
      refused 'exports planted_more, which is not on the list'
      build mapping.c -ldl
      refused 'refused symbol dlopen' --refuse=dlopen
      build good.c -Wl,--no-as-needed -lc++_shared
      refused 'needs libc++_shared.so'
      build good.c -Wl,-z,max-page-size=4096
      refused 'not 16 KiB'
    '') (lib.attrNames abis)
    + ''
      touch $out
    ''
  );

  buildIosRuntime = pkgs.writeShellApplication {
    name = "build-ios-runtime";
    runtimeInputs = [
      nim
      audit
      pkgs.coreutils
      pkgs.gnused
    ];
    text = ''
      sources=${nimSources}
      api=${api}
      version=${version}
      nimFlags=(${nimFlags})
      refuse=(${refuse})
      # The locked dependencies, one store path per line.
      deps=${lib.escapeShellArg (lib.concatMapStringsSep "\n" (d: "${d.src}") (lib.attrValues deps))}
      ${builtins.readFile ./build-ios-runtime.sh}
    '';
  };
in
{
  packages = {
    mobile-audit = audit;
  }
  // lib.optionalAttrs (android != null) androidPackages;
  checks = lib.optionalAttrs (android != null) (
    androidPackages
    // {
      mobile-audit-planted = auditPlanted;
      # The test-hook rule (D27) over these deployment outputs.
      no-test-hooks-android = noTestHooks (lib.attrValues androidPackages);
    }
  );
  apps = lib.optionalAttrs (pkgs.stdenv.hostPlatform.system == "aarch64-darwin") {
    build-ios-runtime = {
      type = "app";
      program = lib.getExe buildIosRuntime;
    };
  };
}
