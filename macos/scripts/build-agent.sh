#!/bin/bash
set -euo pipefail

macos_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"

# Shared by the standalone build, host tests and app packaging. No SDK downloads.
agent_tools() {
    local studio="/Applications/Android Studio.app/Contents/jbr/Contents/Home"
    if [[ -z "${JAVA_HOME:-}" ]]; then
        if [[ -x "$studio/bin/javac" ]]; then
            JAVA_HOME="$studio"
        else
            JAVA_HOME="$(/usr/libexec/java_home -v '17+')"
        fi
    fi
    export JAVA_HOME
    export PATH="$JAVA_HOME/bin:$PATH" # d8 invokes java by name.
    local sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Library/Android/sdk}}"
    android_jar="$sdk/platforms/${ANDROID_PLATFORM:-android-36}/android.jar"
    build_tools="$sdk/build-tools/${ANDROID_BUILD_TOOLS:-36.0.0}"
    local tool
    for tool in "$JAVA_HOME/bin/java" "$JAVA_HOME/bin/javac" "$build_tools/d8" "$build_tools/dexdump"; do
        if [[ ! -x "$tool" ]]; then
            printf '缺少可执行工具 %s\n' "$tool" >&2
            return 1
        fi
    done
    if [[ ! -r "$android_jar" ]]; then
        printf '无法读取 Android SDK %s\n' "$android_jar" >&2
        return 1
    fi
}

agent_digest() {
    shasum -a 256 < "$1" | awk '{ print $1 }'
}

build_agent() {
    local work="$1" destination="$2" jar="$1/ClipboardAgent.jar"
    mkdir -p "$work/classes" "$destination"
    javac --release 11 -encoding UTF-8 -Xlint:all -Werror -cp "$android_jar" \
        -d "$work/classes" "$macos_dir/Android/"{ClipboardAgent,ShellContext,FrameCodec}.java
    "$build_tools/d8" --release --min-api 29 --lib "$android_jar" \
        --output "$jar" "$work/classes/"*.class
    [[ "$(unzip -Z1 "$jar")" == classes.dex ]]
    "$build_tools/dexdump" -l xml "$jar" > "$work/dex.xml"
    local entry='/api/package[@name=""]/class[@name="ClipboardAgent" and @visibility="public"]
        /method[@name="main" and @static="true" and @visibility="public" and @return="void"
        and count(parameter)=1 and parameter/@type="java.lang.String[]"]'
    if [[ "$(/usr/bin/xmllint --xpath "boolean($entry)" "$work/dex.xml")" != true ]]; then
        printf 'DEX 缺少 ClipboardAgent.main 入口\n' >&2
        return 1
    fi

    agent_digest "$jar" > "$jar.sha256"
    grep -Eq '^[0-9a-f]{64}$' "$jar.sha256"
    install -m 0444 "$jar" "$jar.sha256" "$destination/"
    agent_digest "$destination/ClipboardAgent.jar" | cmp - "$destination/ClipboardAgent.jar.sha256"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    agent_tools
    work="$(mktemp -d)"
    trap 'rm -rf "$work"' EXIT
    destination="$macos_dir/../output/macos/agent"
    build_agent "$work" "$destination"
    destination="$(cd "$destination" && pwd -P)"
    printf '产物目录 %s\n助手 %s/ClipboardAgent.jar\n摘要 %s/ClipboardAgent.jar.sha256\n' \
        "$destination" "$destination" "$destination"
fi
