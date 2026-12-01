# Reproducible LGX staging and Nix bundler (PM §3, §4, §4.3, §7.1).
#
# Private signing keys NEVER enter the Nix store. Every derivation produced here
# contains only:
# - `$out/share/lgx-stage/manifest.cbor` (canonical manifest with BLAKE3 hashes)
# - `$out/share/lgx-stage/variants/<variant-id>/...` (regular files, no symlinks)
# - `$out/bin/sign-lgx` (a wrapper that signs outside the store with a caller-
#   supplied SLH-DSA-SHA2-192s key and packs a verified `.lgx` archive)
{
  lib,
  defaultLcnPkgFor ? null,
}:
let
  defaultLcnPkg =
    pkgs:
    if defaultLcnPkgFor != null then
      defaultLcnPkgFor pkgs.stdenv.hostPlatform.system
    else
      throw "nix/lgx.nix: lcnPkg is required";

  sanitizePkgName =
    raw:
    let
      lower = lib.toLower raw;
      chars = lib.stringToCharacters lower;
      clean = lib.concatMapStrings (
        c: if builtins.match "[a-z0-9._-]" c != null then c else "-"
      ) chars;
    in
    if clean == "" then "logos-module" else clean;

  isSemVer = v: builtins.match "[0-9]+\\.[0-9]+\\.[0-9]+(-[0-9A-Za-z.-]+)?" v != null;

  platformOf =
    pkgs:
    let
      hp = pkgs.stdenv.hostPlatform;
      os =
        if hp.isDarwin then
          "darwin"
        else if hp.isLinux then
          "linux"
        else if hp.isWindows then
          "windows"
        else
          hp.parsed.kernel.name;
      arch =
        if hp.isx86_64 then
          "x86_64"
        else if hp.isAarch64 then
          "aarch64"
        else
          hp.parsed.cpu.name;
    in
    "${os}/${arch}";

  # Shell snippet that writes `$out/bin/sign-lgx` targeting `$out/share/lgx-stage`.
  writeSignLgxScript =
    { pkgs, lcnPkgExe }:
    ''
      mkdir -p "$out/bin"
      cat > "$out/bin/sign-lgx" <<EOF
      #!${pkgs.runtimeShell}
      set -euo pipefail
      export PATH="${pkgs.coreutils}/bin:\$PATH"
      STAGE="$out/share/lgx-stage"
      LCN_PKG="${lcnPkgExe}"
      EOF
      cat >> "$out/bin/sign-lgx" <<'EOF'

      usage() {
        cat <<'USAGE' >&2
      Usage: sign-lgx --kid <KID> --key <KEY_FILE> --out <OUT.lgx> [--trust <TRUST.json>] [--platform <OS/ARCH[/ABI]>]

      Signs the staged LGX manifest outside the Nix store using KEY_FILE and writes a
      verified LGX archive to OUT.lgx. Private keys are never copied to the Nix store.
      USAGE
      }

      kid=""
      key=""
      out=""
      trust=""
      platform=""

      while [ "$#" -gt 0 ]; do
        case "$1" in
          --kid)
            [ "$#" -ge 2 ] || { echo "sign-lgx: --kid requires a value" >&2; exit 1; }
            kid="$2"
            shift 2
            ;;
          --kid=*|--kid:*)
            kid="''${1#--kid?}"
            shift
            ;;
          --key)
            [ "$#" -ge 2 ] || { echo "sign-lgx: --key requires a value" >&2; exit 1; }
            key="$2"
            shift 2
            ;;
          --key=*|--key:*)
            key="''${1#--key?}"
            shift
            ;;
          --out)
            [ "$#" -ge 2 ] || { echo "sign-lgx: --out requires a value" >&2; exit 1; }
            out="$2"
            shift 2
            ;;
          --out=*|--out:*)
            out="''${1#--out?}"
            shift
            ;;
          --trust)
            [ "$#" -ge 2 ] || { echo "sign-lgx: --trust requires a value" >&2; exit 1; }
            trust="$2"
            shift 2
            ;;
          --trust=*|--trust:*)
            trust="''${1#--trust?}"
            shift
            ;;
          --platform)
            [ "$#" -ge 2 ] || { echo "sign-lgx: --platform requires a value" >&2; exit 1; }
            platform="$2"
            shift 2
            ;;
          --platform=*|--platform:*)
            platform="''${1#--platform?}"
            shift
            ;;
          -h|--help)
            usage
            exit 0
            ;;
          *)
            echo "sign-lgx: unknown option: $1" >&2
            usage
            exit 1
            ;;
        esac
      done

      if [ -z "$kid" ] || [ -z "$key" ] || [ -z "$out" ]; then
        echo "sign-lgx: --kid, --key, and --out are required" >&2
        usage
        exit 1
      fi

      tmpdir="$(mktemp -d)"
      trap 'rm -rf "$tmpdir"' EXIT

      cose="$tmpdir/manifest.cose"
      "$LCN_PKG" sign "$STAGE/manifest.cbor" "--kid:$kid" "--key:$key" "--out:$cose" >/dev/null
      "$LCN_PKG" lgx pack "--manifest:$STAGE/manifest.cbor" "--cose:$cose" "--variants:$STAGE/variants" "--out:$out"

      if [ -n "$trust" ]; then
        if [ -n "$platform" ]; then
          "$LCN_PKG" verify "$out" "--trust:$trust" "--platform:$platform"
        else
          "$LCN_PKG" verify "$out" "--trust:$trust"
        fi
      fi
      EOF
      chmod 0755 "$out/bin/sign-lgx"
    '';

  # Build an unsigned, reproducible single-platform LGX stage derivation.
  # Accepts explicit attributes and/or a module derivation `drv` for auto-discovery.
  mkLgxStage =
    {
      pkgs,
      lcnPkg ? defaultLcnPkg pkgs,
      drv ? null,
      package ? null,
      version ? null,
      module ? null,
      binary ? null,
      contract ? null,
      supports ? null,
      implements ? null,
      extends ? null,
      configDecl ? null,
      configDefault ? null,
      permissions ? null,
      reason ? null,
      platform ? null,
    }:
    let
      pkgMeta = if drv != null then (drv.passthru.logosPackage or { }) else { };
      parsedDrv =
        if drv != null then
          builtins.parseDrvName (drv.name or "logos-module")
        else
          {
            name = "logos-module";
            version = "";
          };

      resolvedPackage =
        if package != null then
          package
        else
          pkgMeta.package or (sanitizePkgName (if drv != null then (drv.pname or parsedDrv.name) else "logos-module"));

      drvVer = if drv != null then (drv.version or parsedDrv.version) else "";
      resolvedVersion =
        if version != null then
          version
        else
          pkgMeta.version or (if drvVer != "" && isSemVer drvVer then drvVer else "0.1.0");

      resolvedModule =
        if module != null then
          module
        else if drv != null && (drv.passthru.logosModule or null) != null then
          drv.passthru.logosModule
        else
          pkgMeta.module or null;

      resolvedBinary = if binary != null then binary else (pkgMeta.binary or null);
      resolvedContract = if contract != null then contract else (pkgMeta.contract or null);
      resolvedSupports = if supports != null then supports else (pkgMeta.supports or [ ]);
      resolvedImplements = if implements != null then implements else (pkgMeta.implements or [ ]);
      resolvedExtends = if extends != null then extends else (pkgMeta.extends or [ ]);
      resolvedConfigDecl = if configDecl != null then configDecl else (pkgMeta.configDecl or null);
      resolvedConfigDefault =
        if configDefault != null then configDefault else (pkgMeta.configDefault or null);
      resolvedPermissions =
        if permissions != null then permissions else (pkgMeta.permissions or [ "host-ambient" ]);
      resolvedReason = if reason != null then reason else (pkgMeta.reason or null);
      resolvedPlatform = if platform != null then platform else (platformOf pkgs);

      lcnPkgExe = lib.getExe lcnPkg;
      stageName = "${sanitizePkgName resolvedPackage}-${resolvedVersion}-lgx-stage";
    in
    assert lib.assertMsg (drv != null || (resolvedModule != null && resolvedBinary != null && (resolvedContract != null || resolvedImplements != [ ])))
      "mkLgxStage: pass either `drv` or explicit `module`, `binary`, and `contract` (or `implements`)";
    pkgs.runCommand stageName
      {
        passthru = {
          package = resolvedPackage;
          version = resolvedVersion;
          platform = resolvedPlatform;
        };
        meta.mainProgram = "sign-lgx";
      }
      ''
        set -euo pipefail
        shopt -s nullglob

        drv_dir=${lib.escapeShellArg (if drv != null then "${drv}" else "")}
        bin_path=${lib.escapeShellArg (if resolvedBinary != null then "${resolvedBinary}" else "")}
        mod_name=${lib.escapeShellArg (if resolvedModule != null then "${resolvedModule}" else "")}
        contract_path=${lib.escapeShellArg (if resolvedContract != null then "${resolvedContract}" else "")}
        cfg_decl=${lib.escapeShellArg (if resolvedConfigDecl != null then "${resolvedConfigDecl}" else "")}
        cfg_default=${lib.escapeShellArg (if resolvedConfigDefault != null then "${resolvedConfigDefault}" else "")}

        if [ -z "$bin_path" ]; then
          if [ -z "$drv_dir" ]; then
            echo "mkLgxStage: binary is required when drv is not set" >&2
            exit 1
          fi
          bins=("$drv_dir"/lib/lib*.so "$drv_dir"/lib/lib*.dylib)
          if [ "''${#bins[@]}" -eq 0 ]; then
            echo "mkLgxStage: no lib/lib*.{so,dylib} found in $drv_dir" >&2
            exit 1
          fi
          if [ "''${#bins[@]}" -gt 1 ]; then
            echo "mkLgxStage: multiple module libraries found in $drv_dir/lib; specify binary explicitly" >&2
            printf '  %s\n' "''${bins[@]}" >&2
            exit 1
          fi
          bin_path="''${bins[0]}"
        fi

        if [ -z "$contract_path" ] && [ -n "$drv_dir" ]; then
          if [ -n "$mod_name" ]; then
            for cand in "$drv_dir/$mod_name.cddl" "$drv_dir/share/logos-core/$mod_name.cddl"; do
              if [ -f "$cand" ]; then
                contract_path="$cand"
                break
              fi
            done
          fi
          if [ -z "$contract_path" ]; then
            mod_cddls=()
            iface_cddls=()
            all_cddls=("$drv_dir"/*.cddl "$drv_dir"/share/logos-core/*.cddl)
            for f in "''${all_cddls[@]}"; do
              if grep -Eq '^[[:space:]]*_module[[:space:]]*=' "$f"; then
                mod_cddls+=("$f")
              elif grep -Eq '^[[:space:]]*_interface[[:space:]]*=' "$f"; then
                iface_cddls+=("$f")
              fi
            done
            if [ "''${#mod_cddls[@]}" -eq 1 ]; then
              contract_path="''${mod_cddls[0]}"
            elif [ "''${#mod_cddls[@]}" -gt 1 ]; then
              echo "mkLgxStage: multiple _module CDDL files found in $drv_dir; specify contract explicitly" >&2
              printf '  %s\n' "''${mod_cddls[@]}" >&2
              exit 1
            elif [ "''${#iface_cddls[@]}" -eq 1 ]; then
              contract_path="''${iface_cddls[0]}"
            elif [ "''${#all_cddls[@]}" -eq 1 ]; then
              contract_path="''${all_cddls[0]}"
            fi
          fi
        fi

        if [ -z "$mod_name" ]; then
          if [ -n "$contract_path" ] && [ -f "$contract_path" ]; then
            extracted="$(sed -nE 's/^[[:space:]]*_module[[:space:]]*=[[:space:]]*"([^"]+)".*/\1/p' "$contract_path" | head -n 1 || true)"
            if [ -n "$extracted" ]; then
              mod_name="$extracted"
            fi
          fi
          if [ -z "$mod_name" ]; then
            base="$(basename "$bin_path")"
            base="''${base#lib}"
            base="''${base%.so}"
            base="''${base%.dylib}"
            mod_name="$base"
          fi
        fi

        if [ -z "$cfg_decl" ] && [ -n "$drv_dir" ]; then
          for cand in "$drv_dir/configuration-declaration.cbor" "$drv_dir/share/logos-core/configuration-declaration.cbor"; do
            if [ -f "$cand" ]; then
              cfg_decl="$cand"
              break
            fi
          done
        fi

        if [ -z "$cfg_default" ] && [ -n "$cfg_decl" ] && [ -n "$drv_dir" ]; then
          for cand in "$drv_dir/configuration-default.cbor" "$drv_dir/share/logos-core/configuration-default.cbor"; do
            if [ -f "$cand" ]; then
              cfg_default="$cand"
              break
            fi
          done
        fi

        args=(
          pack
          "--package:"${lib.escapeShellArg resolvedPackage}
          "--version:"${lib.escapeShellArg resolvedVersion}
          "--module:$mod_name"
          "--binary:$bin_path"
          "--platform:"${lib.escapeShellArg resolvedPlatform}
          "--stage-only:$out/share/lgx-stage"
        )
        if [ -n "$contract_path" ]; then
          args+=("--contract:$contract_path")
        fi
        ${lib.concatMapStringsSep "\n" (
          p: ''args+=("--support:"${lib.escapeShellArg "${p}"})''
        ) resolvedSupports}
        ${lib.concatMapStringsSep "\n" (
          p: ''args+=("--implements:"${lib.escapeShellArg "${p}"})''
        ) resolvedImplements}
        ${lib.concatMapStringsSep "\n" (
          p: ''args+=("--extends:"${lib.escapeShellArg "${p}"})''
        ) resolvedExtends}
        if [ -n "$cfg_decl" ]; then
          args+=("--config-decl:$cfg_decl")
        fi
        if [ -n "$cfg_default" ]; then
          args+=("--config-default:$cfg_default")
        fi
        ${lib.concatMapStringsSep "\n" (
          p: ''args+=("--permission:"${lib.escapeShellArg p})''
        ) resolvedPermissions}
        ${lib.optionalString (resolvedReason != null) ''
          args+=("--reason:"${lib.escapeShellArg resolvedReason})
        ''}

        mkdir -p "$out/share/lgx-stage"
        ${lib.escapeShellArg lcnPkgExe} "''${args[@]}"

        ${writeSignLgxScript { inherit pkgs lcnPkgExe; }}
      '';

  # Combine multiple single-platform `mkLgxStage` derivations into one canonical
  # multi-variant stage derivation with a single `bin/sign-lgx` wrapper.
  mkMultiPlatformLgxStage =
    {
      pkgs,
      lcnPkg ? defaultLcnPkg pkgs,
      stages,
      name ? null,
    }:
    let
      lcnPkgExe = lib.getExe lcnPkg;
      first = builtins.head stages;
      stageName =
        if name != null then
          name
        else
          let
            p = first.package or first.passthru.package or "logos-module";
            v = first.version or first.passthru.version or "0.1.0";
          in
          "${sanitizePkgName p}-${v}-multi-lgx-stage";
    in
    assert lib.assertMsg (stages != [ ]) "mkMultiPlatformLgxStage: stages must be non-empty";
    pkgs.runCommand stageName
      {
        passthru = {
          package = first.passthru.package or null;
          version = first.passthru.version or null;
        };
        meta.mainProgram = "sign-lgx";
      }
      ''
        set -euo pipefail
        mkdir -p "$out/share/lgx-stage"
        args=(merge-stages "--out:$out/share/lgx-stage")
        ${lib.concatMapStringsSep "\n" (
          s: ''args+=("--stage:"${lib.escapeShellArg "${s}/share/lgx-stage"})''
        ) stages}
        ${lib.escapeShellArg lcnPkgExe} "''${args[@]}"

        ${writeSignLgxScript { inherit pkgs lcnPkgExe; }}
      '';

  mkBundler =
    { pkgs, lcnPkg }:
    drv:
    mkLgxStage {
      inherit pkgs lcnPkg drv;
    };
in
{
  inherit
    mkLgxStage
    mkMultiPlatformLgxStage
    mkBundler
    ;
}
