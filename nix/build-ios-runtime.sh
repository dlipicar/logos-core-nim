# The body of `nix run .#build-ios-runtime` (nix/mobile.nix sets sources, api, version, nimFlags,
# refuse and deps). Needs Xcode. Builds the Host Embedding C library as a framework for arm64 iOS
# devices and for the arm64 iOS simulator, and audits both. Neither carries a signature of its own
# beyond what the linker adds: the app that embeds one signs it.
#
# Usage: build-ios-runtime [DIR]   writes DIR/iphoneos/LogosRuntime.framework and
#                                  DIR/iphonesimulator/LogosRuntime.framework (default build/ios).

minIos=15.0 # [IMPL] the oldest iOS the binaries target, as test-ios

mkdir -p "${1:-build/ios}"
out=$(cd "${1:-build/ios}" && pwd)

if ! toolchain=$(dirname "$(xcrun --sdk iphoneos -f clang 2>/dev/null)") ||
  ! xcrun --sdk iphonesimulator --show-sdk-path >/dev/null 2>&1; then
  echo "build-ios-runtime: no iOS SDK; install Xcode and select it with xcode-select" >&2
  exit 1
fi
# Xcode's compilers only, as test-ios.
export PATH="$toolchain:$PATH"
export CC="$toolchain/clang" CXX="$toolchain/clang++"
unset SDKROOT MACOSX_DEPLOYMENT_TARGET

work=$(mktemp -d "${TMPDIR:-/tmp}/lcn-ios-runtime-XXXXXX")
trap 'rm -rf "$work"' EXIT

# The sources, with nimble.paths naming the locked dependencies the way `nimble setup -l` would.
cp -R "$sources" "$work/repo"
chmod -R u+w "$work/repo"
echo '--noNimblePath' >"$work/repo/nimble.paths"
while read -r src; do
  srcDir=$(sed -nE 's/^[[:space:]]*srcDir[[:space:]]*=[[:space:]]*"([^"]*)".*/\1/p' \
    "$src"/*.nimble | head -1)
  echo "--path:\"$src${srcDir:+/$srcDir}\"" >>"$work/repo/nimble.paths"
done <<<"$deps"

build() { # build SDK TARGET PLATFORM SUPPORTED
  local sdk target=$2 framework=$out/$1/LogosRuntime.framework
  sdk=$(xcrun --sdk "$1" --show-sdk-path)
  rm -rf "$framework"
  mkdir -p "$framework/Headers" "$framework/Modules"
  (cd "$work/repo" && nim c "${nimFlags[@]}" --os:ios --cpu:arm64 --cc:clang --hints:off \
    --nimcache:"$work/nimcache-$1" \
    --passC:"-target $target -isysroot $sdk" --passL:"-target $target -isysroot $sdk" \
    --passL:-Wl,-install_name,@rpath/LogosRuntime.framework/LogosRuntime \
    --passL:-Wl,-exported_symbols_list,"$api/link/logos_runtime.exports" \
    -o:"$framework/LogosRuntime" src/liblogos_runtime.nim </dev/null)
  "$toolchain/strip" -x "$framework/LogosRuntime"
  install -m644 "$api"/include/*.h "$framework/Headers/"
  cat >"$framework/Modules/module.modulemap" <<'EOF'
framework module LogosRuntime {
  header "logos_runtime.h"
  header "logos_types.h"
  export *
}
EOF
  cat >"$framework/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleExecutable</key><string>LogosRuntime</string>
  <key>CFBundleIdentifier</key><string>co.logos.LogosRuntime</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>LogosRuntime</string>
  <key>CFBundlePackageType</key><string>FMWK</string>
  <key>CFBundleShortVersionString</key><string>$version</string>
  <key>CFBundleSupportedPlatforms</key><array><string>$4</string></array>
  <key>CFBundleVersion</key><string>$version</string>
  <key>MinimumOSVersion</key><string>$minIos</string>
</dict>
</plist>
EOF
  # Nim's random bytes come from the Security framework.
  mobile-audit --platform "$3" "${refuse[@]}" --exports "$api/logos_runtime.exports" \
    --allow-needed /System/Library/Frameworks/Security.framework/Security \
    "$framework/LogosRuntime"
}

build iphoneos "arm64-apple-ios$minIos" ios iPhoneOS
build iphonesimulator "arm64-apple-ios$minIos-simulator" ios-simulator iPhoneSimulator
