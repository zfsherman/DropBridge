#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/build-agent.sh"

agent_tools
root="$(cd "$macos_dir/.." && pwd -P)"
output="$root/output/macos"
app="$output/DropBridge.app"
mkdir -p "$output"
work="$(mktemp -d "$output/.package.XXXXXXXX")"
cleanup() {
    if [[ -d "$work/previous.app" && ! -e "$app" ]]; then
        mv "$work/previous.app" "$app"
    fi
    rm -rf "$work"
}
trap cleanup EXIT

bundle="$work/DropBridge.app"
contents="$bundle/Contents"
resources="$contents/Resources"
mkdir -p "$contents/MacOS" "$contents/Helpers" "$resources"
install -m 0644 "$macos_dir/Resources/Info.plist" "$contents/Info.plist"
plutil -lint "$contents/Info.plist"

swift build --package-path "$macos_dir" -c release --product DropBridgeMac
bin="$(swift build --package-path "$macos_dir" -c release --show-bin-path)"
install -m 0755 "$bin/DropBridgeMac" "$contents/MacOS/"
build_agent "$work/agent" "$resources"

# The Swift app and the independent Quick Share helper must have the same
# architecture even when cargo itself is running under Rosetta.
quick="$macos_dir/QuickShare"
case "$(lipo -archs "$contents/MacOS/DropBridgeMac")" in
    arm64) target=aarch64-apple-darwin ;;
    x86_64) target=x86_64-apple-darwin ;;
    *) echo "无法确定快速分享助手的目标架构" >&2; exit 1 ;;
esac
cargo build --locked --release --manifest-path "$quick/Cargo.toml" \
    --target "$target" --target-dir "$quick/target" --bin DropBridgeQuickShare
helper="$contents/Helpers/DropBridgeQuickShare"
install -m 0755 "$quick/target/$target/release/DropBridgeQuickShare" "$helper"
codesign --force --sign - --timestamp=none --identifier local.dropbridge.DropBridgeMac.QuickShare "$helper"
install -m 0644 "$quick/vendor/rqs_lib/LICENSE" "$resources/QuickShare-LICENSE.txt"
COPYFILE_DISABLE=1 tar -czf "$resources/QuickShare-source.tar.gz" -C "$quick" \
    README.md Cargo.toml Cargo.lock src tests vendor/rqs_lib/{Cargo.toml,LICENSE,build.rs,src} \
    vendor/sys_metrics/{Cargo.toml,src} -C "$root" LICENSE-MIT LICENSE-APACHE

iconset="$work/DropBridge.iconset"
mkdir "$iconset"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$root/resources/icon.png" \
        --out "$iconset/icon_${size}x${size}.png" >/dev/null
    sips -z "$((2 * size))" "$((2 * size))" "$root/resources/icon.png" \
        --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$resources/DropBridge.icns"

# Ad-hoc signature for this Mac. Replace the last local build only after all checks pass.
codesign --force --sign - --timestamp=none "$bundle"
codesign --verify --deep --strict --verbose=2 "$bundle"
agent_digest "$resources/ClipboardAgent.jar" | cmp - "$resources/ClipboardAgent.jar.sha256"
if [[ -e "$app" || -L "$app" ]]; then
    mv "$app" "$work/previous.app"
fi
mv "$bundle" "$app"
printf '产物目录 %s\n应用 %s\n助手 %s/Contents/Resources/ClipboardAgent.jar\n摘要 %s/Contents/Resources/ClipboardAgent.jar.sha256\n' \
    "$output" "$app" "$app" "$app"
printf '快速分享助手 %s/Contents/Helpers/DropBridgeQuickShare\n助手源码 %s/Contents/Resources/QuickShare-source.tar.gz\n' "$app" "$app"
