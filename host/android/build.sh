#!/bin/sh
# Development APK of a browser build. Needs a JDK 17+ and Android SDK 36.
#
#     host/android/build.sh SITE_DIRECTORY [NAME]
set -eu
if [ "$#" -lt 1 ] || [ ! -f "$1/index.html" ]; then echo "usage: $0 SITE_DIRECTORY [NAME]" >&2; exit 2; fi
site=$(cd "$1" && pwd)
name=${2:-viewport-app}
cd "$(dirname "$0")"
here=$(pwd)
sdk=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Android/Sdk}}
tools=$sdk/build-tools/${BUILD_TOOLS:-36.0.0}
android=$sdk/platforms/android-36/android.jar
out=${CARGO_TARGET_DIR:-$here/../../target}/android
test -f "$android" && test -x "$tools/aapt2" || { echo "Set ANDROID_HOME and BUILD_TOOLS for SDK 36" >&2; exit 1; }
mkdir -p "$out"
out=$(cd "$out" && pwd)
build=$(mktemp -d "$out/build.XXXXXXXX")
trap 'rm -rf "$build"' EXIT
mkdir -p "$build/classes"
manifest=$here/AndroidManifest.xml
if [ "${DEBUG_WEBVIEW:-0}" = 1 ]; then
    sed 's/<application /<application android:debuggable="true" /' "$manifest" > "$build/AndroidManifest.xml"
    manifest=$build/AndroidManifest.xml
fi
"$tools/aapt2" link -I "$android" --manifest "$manifest" -A "$site" -o "$build/base.apk"
javac -source 8 -target 8 -bootclasspath "$tools/core-lambda-stubs.jar:$android" -d "$build/classes" App.java
"$tools/d8" --min-api 29 --lib "$android" --output "$build" "$build"/classes/org/viewport/app/*.class
(cd "$build" && "$tools/aapt" add base.apk classes.dex >/dev/null)
"$tools/zipalign" -f 4 "$build/base.apk" "$build/aligned.apk"
key=$out/debug.p12
if [ ! -f "$key" ]; then
    (umask 077; keytool -genkeypair -alias viewport -dname 'CN=Viewport Local Development' \
        -keyalg RSA -keysize 2048 -validity 3650 -storetype PKCS12 -keystore "$key" -storepass android)
fi
"$tools/apksigner" sign --ks "$key" --ks-pass pass:android --out "$out/$name.apk" "$build/aligned.apk"
"$tools/apksigner" verify "$out/$name.apk"
echo "$out/$name.apk"
