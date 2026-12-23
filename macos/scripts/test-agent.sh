#!/bin/bash
set -euo pipefail
source "$(dirname "$0")/build-agent.sh"

agent_tools
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
build_agent "$work" "$work/resources"

# Compile tests only after packaging, outside the DEX input directory.
javac --release 11 -encoding UTF-8 -Xlint:all -Werror -cp "$work/classes:$android_jar" \
    -d "$work/tests" "$macos_dir/Android/tests/FrameCodecTest.java"
java -cp "$work/tests:$work/classes:$android_jar" FrameCodecTest
# The SDK stub cannot create an Android context. The real entry point must fail closed.
status=0
java -cp "$work/classes:$android_jar" ClipboardAgent </dev/null \
    > "$work/stdout" 2> "$work/stderr" || status=$?
[[ "$status" == 1 && ! -s "$work/stderr" ]]
printf 'ERROR INCOMPATIBLE\n' | cmp - "$work/stdout"
printf 'DEX 入口与摘要校验通过，SHA-256 %s\n' "$(cat "$work/resources/ClipboardAgent.jar.sha256")"
