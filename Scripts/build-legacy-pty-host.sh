#!/bin/zsh

# Builds the PTY host once more for macOS 15, for remote session sites that cannot run macOS 26
# (light-host, ADR 0063). The bundled host stays the one Xcode builds; this copy is only provisioned to a
# site that names it (`RemoteHostSite.helperName`). Same sources, same Swift 6 checks, static modules.
#
# usage: build-legacy-pty-host.sh <repository root> <output file> [architecture ...]

set -euo pipefail

repository_root="${1:?repository root}"
output="${2:?output file}"
shift 2
architectures=("$@")
(( ${#architectures} )) || architectures=(arm64 x86_64)
deployment_target="15.0"
# The flags SwiftPM gives these targets: Swift 6, one package, warnings fail the build.
flags=(-O -swift-version 6 -package-name TerminalCockpitKit -warnings-as-errors -parse-as-library)

sources=("$repository_root/Sources"/{TerminalHostProtocol,PerformanceSupport,TerminalCockpitPTYHost}/*.swift "$0")
# Xcode runs this on every build: an existing helper with every slice, newer than its sources, stays.
if [[ -x "$output" && -z "$(/usr/bin/find "${sources[@]}" -newer "$output" -print -quit)" ]]; then
    present=(${="$(/usr/bin/xcrun lipo -archs "$output" 2>/dev/null || true)"})
    missing=(${architectures:|present})
    (( ${#missing} )) || exit 0
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/legacy-pty-host.XXXXXX")"
trap '/bin/rm -R -- "$work"' EXIT

slices=()
for architecture in "${architectures[@]}"; do
    target="$architecture-apple-macos$deployment_target"
    slice_root="$work/$architecture"
    mkdir -p "$slice_root"
    for module in TerminalHostProtocol PerformanceSupport; do
        /usr/bin/xcrun swiftc -target "$target" "${flags[@]}" \
            -module-name "$module" -emit-module -emit-module-path "$slice_root/$module.swiftmodule" \
            -emit-library -static -o "$slice_root/lib$module.a" \
            "$repository_root/Sources/$module"/*.swift
    done
    /usr/bin/xcrun swiftc -target "$target" "${flags[@]}" \
        -module-name TerminalCockpitPTYHost -I "$slice_root" -L "$slice_root" \
        -lTerminalHostProtocol -lPerformanceSupport \
        -o "$slice_root/TerminalCockpitPTYHost" \
        "$repository_root/Sources/TerminalCockpitPTYHost"/*.swift
    slices+=("$slice_root/TerminalCockpitPTYHost")
done

mkdir -p "${output:h}"
/usr/bin/xcrun lipo -create "${slices[@]}" -output "$output.next"
/bin/chmod 755 "$output.next"
/bin/mv -f "$output.next" "$output"
