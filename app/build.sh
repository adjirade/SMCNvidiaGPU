#!/bin/bash
# Build the menu bar app. Needs only the Command Line Tools (swiftc).
#
#     app/build.sh          → app/build/SMCNvidiaGPUStatus.app
#
# -target keeps the deployment target at macOS 13 so the binary also runs on Big Sur and later;
# without it swiftc stamps the current SDK version into LC_BUILD_VERSION and older systems refuse it.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
APP="$HERE/build/SMCNvidiaGPUStatus.app"
FACECORE="$HERE/../facecore"
SYSCORE="$HERE/../syscore"
# The Rust libraries (libfacecore.a, libsyscore.a) must exist before swiftc links them.
if [ -x "$FACECORE/build.sh" ] && [ -x "$HOME/.cargo/bin/cargo" ]; then
    "$FACECORE/build.sh" >/dev/null
fi
if [ ! -f "$FACECORE/target/release/libfacecore.a" ]; then
    echo "missing $FACECORE/target/release/libfacecore.a (run $FACECORE/build.sh)" >&2
    exit 1
fi
if [ -x "$SYSCORE/build.sh" ] && [ -x "$HOME/.cargo/bin/cargo" ]; then
    "$SYSCORE/build.sh" >/dev/null
fi
if [ ! -f "$SYSCORE/target/release/libsyscore.a" ]; then
    echo "missing $SYSCORE/target/release/libsyscore.a (run $SYSCORE/build.sh)" >&2
    exit 1
fi
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
swiftc -O -target x86_64-apple-macos13.0 -o "$APP/Contents/MacOS/SMCNvidiaGPUStatus" \
    -import-objc-header "$HERE/facecore_bridge.h" \
    "$HERE/main.swift" "$HERE/SMCNvidiaGPUStatus.swift" "$HERE/SMCFans.swift" "$HERE/LoginItem.swift" "$HERE/InstanceLock.swift" "$HERE/GPUInfo.swift" "$HERE/Machine.swift" "$HERE/GPUProcess.swift" "$HERE/CPUStatus.swift" \
    "$HERE/SystemStats.swift" "$HERE/Cleaner.swift" "$HERE/ToolWindow.swift" "$HERE/CleanMenu.swift" \
    "$HERE/MysticLight.swift" "$HERE/Dashboard.swift" "$HERE/PanelController.swift" "$HERE/DesktopWidget.swift" "$HERE/NTFS.swift" \
    "$HERE/NvidiaSmiTool.swift" "$HERE/FaceUnlock.swift" "$HERE/NotchOverlay.swift" "$HERE/InputCore.swift" \
    "$HERE/TCCWatcher.swift" \
    "$FACECORE/target/release/libfacecore.a" "$SYSCORE/target/release/libsyscore.a" \
    -lc++ -framework Cocoa -framework IOKit -framework CoreFoundation -framework SwiftUI -framework Metal \
    -framework AVFoundation -framework CoreMedia -framework CoreVideo -framework Security -framework Accelerate \
    -framework Carbon -framework ApplicationServices
cp "$HERE/Info.plist" "$APP/Contents/Info.plist"
if [ -d "$HERE/Resources" ]; then mkdir -p "$APP/Contents/Resources" && cp -R "$HERE/Resources/." "$APP/Contents/Resources/"; fi
# Face models and the ONNX Runtime dylib travel inside the bundle, under Resources/facecore.
mkdir -p "$APP/Contents/Resources/facecore"
cp "$FACECORE/models/det_500m.onnx" "$FACECORE/models/w600k_mbf.onnx" \
   "$FACECORE/vendor/onnxruntime/libonnxruntime.1.22.0.dylib" "$APP/Contents/Resources/facecore/"
# Ship the nvidia-smi compatible command inside the bundle (no separate download,
# no Python at runtime: it is a native binary built from tools/nvidia-smi.c).
for candidate in "$HERE/../tools/nvidia-smi/nvidia-smi.c" "$HERE/../tools/nvidia-smi.c"; do
    if [ -f "$candidate" ]; then
        clang -O2 -o "$APP/Contents/Resources/nvidia-smi" "$candidate" \
            -framework IOKit -framework CoreFoundation -framework CoreGraphics
        break
    fi
done
# Root helper that records a TCC camera/microphone grant for the requesting app (see TCCWatcher.swift).
if [ -f "$HERE/tcc_helper.c" ]; then
    clang -O2 -target x86_64-apple-macos13.0 -o "$APP/Contents/Resources/tcc-grant-helper" "$HERE/tcc_helper.c" \
        -framework CoreFoundation
    chmod 755 "$APP/Contents/Resources/tcc-grant-helper"
    codesign --force --sign - --entitlements "$HERE/tcc_helper.entitlements" \
        "$APP/Contents/Resources/tcc-grant-helper" >/dev/null 2>&1 || true
fi
chmod 755 "$APP/Contents/MacOS/SMCNvidiaGPUStatus"
# Sign with the local "SMCNvidiaGPUStatus Local Signing" certificate when it exists, so the TCC
# permissions (camera, Accessibility) survive rebuilds; otherwise fall back to an ad-hoc signature.
# An ad-hoc signature ties TCC to the binary hash, and every rebuild asks for the permissions again.
SIGN_KC="$HOME/Library/Keychains/facesign.keychain-db"
if [ -f "$SIGN_KC" ]; then
    security unlock-keychain -p localpass "$SIGN_KC" >/dev/null 2>&1 || true
    codesign --force --keychain "$SIGN_KC" --sign "SMCNvidiaGPUStatus Local Signing" "$APP" >/dev/null 2>&1 \
        || codesign --force --sign - "$APP" >/dev/null 2>&1 || true
else
    codesign --force --sign - "$APP" >/dev/null 2>&1 || true
fi
echo "built: $APP"
# The build output must not appear in Launchpad next to the installed copy: drop its LaunchServices record.
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister \
    -u "$APP" >/dev/null 2>&1 || true
