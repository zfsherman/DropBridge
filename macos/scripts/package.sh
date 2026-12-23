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
mkdir -p "$contents/MacOS" "$resources"
install -m 0644 "$macos_dir/Resources/Info.plist" "$contents/Info.plist"
plutil -lint "$contents/Info.plist"

swift build --package-path "$macos_dir" -c release --product DropBridgeMac
bin="$(swift build --package-path "$macos_dir" -c release --show-bin-path)"
install -m 0755 "$bin/DropBridgeMac" "$contents/MacOS/"
build_agent "$work/agent" "$resources"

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
