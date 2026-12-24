#!/usr/bin/env bash
# Use the hosted ARM runner's JDK without contacting the Adoptium API.
# The Ubuntu ARM image also lists JAVA_HOME_21_X64. Check the actual JVM.
set -euo pipefail

for home in "${JAVA_HOME_21_arm64:-}" "${JAVA_HOME_21_ARM64:-}" "${JAVA_HOME_21_X64:-}" "${JAVA_HOME:-}"; do
    [[ -n "$home" && -f "$home/include/jni.h" && -x "$home/bin/javac" ]] || continue
    version=$("$home/bin/javac" -version) || continue
    [[ "$version" == "javac 21."* ]] || continue
    settings=$("$home/bin/java" -XshowSettings:properties -version 2>&1) || continue
    grep -Eq 'os\.arch = (aarch64|arm64)$' <<<"$settings" || continue
    echo "Using $version at $home"
    echo "JAVA_HOME=$home" >> "$GITHUB_ENV"
    echo "$home/bin" >> "$GITHUB_PATH"
    exit 0
done

echo "::error::Expected a preinstalled ARM64 JDK 21 with JNI headers"
exit 1
