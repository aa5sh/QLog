#!/usr/bin/env bash
#
# Local equivalent of .github/workflows/macOSCompatibility.yml.
#
# Builds an Apple Silicon QLog bundle whose every Mach-O file targets
# MACOSX_DEPLOYMENT_TARGET (default 13.0). All shipped libraries are built from
# source here; Homebrew bottles are built for the build machine's macOS and must
# never be bundled.
#
# Usage:
#   build-macos-compat.sh build              # dependencies, QLog, bundle, checks
#   build-macos-compat.sh sign [APP]         # codesign, smoke test, notarize, DMG
#
# The build phase is meant for a macOS 15 VM with Xcode 16 (same as the GitHub
# runner). The sign phase can run on any Mac holding the Developer ID identity.
#
# Build requirements: Xcode, cmake, pkgconf, python3, and Qt installed with:
#   python3 -m aqt install-qt mac desktop 6.11.3 clang_64 -O ~/Qt -m qtcharts \
#     qtwebengine qtwebchannel qtpositioning qtserialport qtwebsockets \
#     qtshadertools qtmultimedia
#   python3 -m aqt install-src mac 6.11.3 -O ~/Qt --archives qtbase
#
# Sign requirements (one-time setup):
#   - Developer ID Application identity in the login keychain
#   - xcrun notarytool store-credentials notarytool-profile \
#       --apple-id <id> --team-id <team> --password <app-specific password>
#
# Environment overrides:
#   MACOSX_DEPLOYMENT_TARGET  default 13.0
#   QT_ROOT_DIR               default ~/Qt/6.11.3/macos
#   REBUILD_DEPS=1            rebuild dependencies even if already built
#   SIGN_IDENTITY             required for sign, e.g. "Developer ID Application: Name (TEAMID)"
#   NOTARY_PROFILE            default notarytool-profile

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
APP_NAME=qlog
BUNDLE_BIN=qlog
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}"
QT_ROOT_DIR="${QT_ROOT_DIR:-$HOME/Qt/6.11.3/macos}"
WORK="$ROOT/build/macos-compatibility"
BUILD_DIR="$WORK/qlog-build"
export DEPS_PREFIX="$WORK/deps"
export CMAKE_PREFIX_PATH="$DEPS_PREFIX"
export PKG_CONFIG_LIBDIR="$DEPS_PREFIX/lib/pkgconfig"
export PKG_CONFIG_PATH=''
export PATH="$QT_ROOT_DIR/bin:$PATH"
JOBS="$(sysctl -n hw.ncpu)"
APP="$BUILD_DIR/$APP_NAME.app"
ENT="$ROOT/entitlements.xml"

download()
{
    local url="$1" archive="$2" checksum="$3"
    if ! echo "$checksum  $archive" | shasum -a 256 --check --status 2>/dev/null; then
        curl --fail --location --retry 3 "$url" -o "$archive"
        echo "$checksum  $archive" | shasum -a 256 --check
    fi
}

build_deps()
{
    local marker="$DEPS_PREFIX/.built-for-$MACOSX_DEPLOYMENT_TARGET"
    if [ -f "$marker" ] && [ "${REBUILD_DEPS:-0}" != 1 ]; then
        echo "== Dependencies already built for macOS $MACOSX_DEPLOYMENT_TARGET (REBUILD_DEPS=1 to redo)"
        return
    fi

    echo "== Building dependencies for macOS $MACOSX_DEPLOYMENT_TARGET"
    rm -rf "$DEPS_PREFIX" "$WORK/sources" "$WORK/qtkeychain-build"
    mkdir -p "$WORK/sources" "$DEPS_PREFIX"
    (
        cd "$WORK/sources"
        export CC=clang CXX=clang++
        export CFLAGS="-arch arm64 -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET"
        export CXXFLAGS="$CFLAGS"
        export CPPFLAGS="-I$DEPS_PREFIX/include"
        # Reserve load-command space for install_name_tool during bundling.
        export LDFLAGS="-arch arm64 -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET -Wl,-headerpad_max_install_names -L$DEPS_PREFIX/lib"

        download https://github.com/libusb/libusb/releases/download/v1.0.29/libusb-1.0.29.tar.bz2 \
            libusb.tar.bz2 5977fc950f8d1395ccea9bd48c06b3f808fd3c2c961b44b0c2e6e29fc3a70a85
        tar -xjf libusb.tar.bz2
        (
            cd libusb-1.0.29
            # configure detects pipe2 with a plain link test, which passes against a
            # macOS 27+ SDK regardless of the deployment target. Force the
            # pipe()+fcntl() fallback so the library still loads on older macOS.
            ./configure --prefix="$DEPS_PREFIX" --enable-shared --disable-static ac_cv_func_pipe2=no
            make -j"$JOBS"
            make install
        )

        download https://github.com/openssl/openssl/releases/download/openssl-3.5.9/openssl-3.5.9.tar.gz \
            openssl.tar.gz 603f5602e2eef00d77fbd429d34dcd5822bb301757a1bc9cdb24c670f1eb859a
        tar -xzf openssl.tar.gz
        (
            cd openssl-3.5.9
            ./Configure darwin64-arm64-cc --prefix="$DEPS_PREFIX" --libdir=lib shared no-tests
            make -j"$JOBS"
            make install_sw
        )

        download https://github.com/Hamlib/Hamlib/releases/download/4.7.2/hamlib-4.7.2.tar.gz \
            hamlib.tar.gz ae1fcf2dbc80ea0786ea8f047b09399c3f7737d1930442f61a031708ed33e88f
        tar -xzf hamlib.tar.gz
        (
            cd hamlib-4.7.2
            # rigctld does not need readline; retain USB rig support through our libusb.
            ./configure --prefix="$DEPS_PREFIX" --enable-shared --disable-static --without-readline
            make -j"$JOBS"
            make install
        )
        pkg-config --exists libusb-1.0 hamlib
        test -x "$DEPS_PREFIX/bin/rigctld"

        download https://github.com/frankosterfeld/qtkeychain/archive/refs/tags/0.17.0.tar.gz \
            qtkeychain.tar.gz 3b85c3929034b0a99da777130c34d99f006fcd3a9d56564159399a33fee0e504
        tar -xzf qtkeychain.tar.gz
        cmake -S qtkeychain-0.17.0 -B "$WORK/qtkeychain-build" \
            -DCMAKE_BUILD_TYPE=Release \
            -DCMAKE_PREFIX_PATH="$QT_ROOT_DIR" \
            -DCMAKE_INSTALL_PREFIX="$DEPS_PREFIX" \
            -DCMAKE_INSTALL_LIBDIR=lib \
            -DCMAKE_OSX_ARCHITECTURES=arm64 \
            -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOSX_DEPLOYMENT_TARGET" \
            -DBUILD_WITH_QT5=OFF -DBUILD_SHARED_LIBS=ON \
            -DBUILD_TRANSLATIONS=ON -DBUILD_TRANSLATIONS_AS_RESOURCES=ON \
            -DBUILD_TESTING=OFF -DBUILD_TEST_APPLICATION=OFF -DBUILD_QTQUICK_DEMO=OFF
        cmake --build "$WORK/qtkeychain-build" --parallel "$JOBS"
        cmake --install "$WORK/qtkeychain-build"
    )
    touch "$marker"
}

build_sqlite_driver()
{
    echo "== Building Qt SQLite driver against the system SQLite"
    local sdk
    sdk="$(xcrun --show-sdk-path)"
    # Configure from scratch: a cache left by another toolchain keeps its own
    # implicit include dirs, so the SDK include dir below is no longer filtered
    # out and lands ahead of libc++'s headers. The plugin is three files.
    rm -rf "$WORK/sqlite-build"
    # QLog passes Qt's native SQLite handles to sqlite3_* directly. Both must
    # use the same SQLite library, rather than Qt's bundled SQLite copy.
    "$QT_ROOT_DIR/bin/qt-cmake" \
        -S "$QT_ROOT_DIR/../Src/qtbase/src/plugins/sqldrivers" \
        -B "$WORK/sqlite-build" \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_OSX_ARCHITECTURES=arm64 \
        -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOSX_DEPLOYMENT_TARGET" \
        -DQT_FORCE_MACOS_ALL_ARCHES_QSQLiteDriverPlugin=ON \
        -DFEATURE_sql_sqlite=ON -DFEATURE_system_sqlite=ON \
        -DFEATURE_sql_mysql=OFF -DFEATURE_sql_psql=OFF -DFEATURE_sql_odbc=OFF \
        -DFEATURE_sql_oci=OFF -DFEATURE_sql_db2=OFF -DFEATURE_sql_ibase=OFF \
        -DFEATURE_sql_mimer=OFF \
        -DSQLite3_INCLUDE_DIR="$sdk/usr/include" \
        -DSQLite3_LIBRARY="$sdk/usr/lib/libsqlite3.tbd"
    cmake --build "$WORK/sqlite-build" --target QSQLiteDriverPlugin --parallel "$JOBS"
    cp "$WORK/sqlite-build/plugins/sqldrivers/libqsqlite.dylib" \
        "$QT_ROOT_DIR/plugins/sqldrivers/libqsqlite.dylib"
    otool -L "$QT_ROOT_DIR/plugins/sqldrivers/libqsqlite.dylib" | grep -q '/usr/lib/libsqlite3'
}

build_qlog()
{
    echo "== Configuring and compiling QLog"
    mkdir -p "$BUILD_DIR"
    cd "$BUILD_DIR"
    # A fresh bundle is required: the bundling steps below rewrite it in place.
    rm -rf "$APP"
    qmake "$ROOT/QLog.pro" CONFIG+=release QT+=svg \
        QMAKE_APPLE_DEVICE_ARCHS=arm64 \
        QMAKE_MACOSX_DEPLOYMENT_TARGET="$MACOSX_DEPLOYMENT_TARGET" \
        HAMLIBINCLUDEPATH="$DEPS_PREFIX/include" HAMLIBLIBPATH="$DEPS_PREFIX/lib" \
        QTKEYCHAININCLUDEPATH="$DEPS_PREFIX/include" QTKEYCHAINLIBPATH="$DEPS_PREFIX/lib" \
        OPENSSLINCLUDEPATH="$DEPS_PREFIX/include" OPENSSLLIBPATH="$DEPS_PREFIX/lib" \
        "QMAKE_RPATHDIR+=$DEPS_PREFIX/lib"
    make -j"$JOBS"
}

bundle_deps()
{
    local target="$1" dep base
    local frameworks_dir="$APP/Contents/Frameworks"
    while IFS= read -r dep; do
        case "$dep" in
            "$DEPS_PREFIX"/*)
                base="$(basename "$dep")"
                if [ ! -f "$frameworks_dir/$base" ]; then
                    cp "$dep" "$frameworks_dir/$base"
                    chmod u+w "$frameworks_dir/$base"
                    install_name_tool -id "@rpath/$base" "$frameworks_dir/$base"
                    bundle_deps "$frameworks_dir/$base"
                fi
                install_name_tool -change "$dep" "@rpath/$base" "$target"
                ;;
        esac
    done < <(otool -L "$target" | awk 'NR>1 {print $1}')
}

bundle_app()
{
    echo "== Bundling dependencies"
    local macos_dir="$APP/Contents/MacOS"
    local frameworks_dir="$APP/Contents/Frameworks"
    mkdir -p "$frameworks_dir"
    cp "$DEPS_PREFIX/bin/rigctld" "$macos_dir/rigctld"
    install_name_tool -add_rpath '@executable_path/../Frameworks' "$macos_dir/rigctld"
    macdeployqt "$APP" -always-overwrite -verbose=1 \
        -executable="$macos_dir/$BUNDLE_BIN" \
        -executable="$macos_dir/rigctld" -libpath="$DEPS_PREFIX/lib"

    # macdeployqt copies unused SQL drivers with external database dependencies.
    # QLog only opens QSQLITE connections.
    test -f "$APP/Contents/PlugIns/sqldrivers/libqsqlite.dylib"
    find "$APP/Contents/PlugIns/sqldrivers" -type f ! -name libqsqlite.dylib -delete

    # Qt's TLS backend loads OpenSSL at runtime, so retain both libraries
    # even if the linker omits an unused direct dependency from QLog.
    local name binary rpath
    for name in libssl.3.dylib libcrypto.3.dylib; do
        cp "$DEPS_PREFIX/lib/$name" "$frameworks_dir/$name"
        chmod u+w "$frameworks_dir/$name"
        install_name_tool -id "@rpath/$name" "$frameworks_dir/$name"
    done
    while IFS= read -r -d '' binary; do
        if file -b "$binary" | grep -q 'Mach-O'; then
            bundle_deps "$binary"
        fi
    done < <(find "$APP" -type f -print0)

    # Prevent the bundle from loading libraries from the build machine.
    while IFS= read -r -d '' binary; do
        if file -b "$binary" | grep -q 'Mach-O'; then
            while IFS= read -r rpath; do
                case "$rpath" in
                    /*) install_name_tool -delete_rpath "$rpath" "$binary" ;;
                esac
            done < <(otool -arch arm64 -l "$binary" | awk '
                $1 == "cmd" { is_rpath = ($2 == "LC_RPATH") }
                is_rpath && $1 == "path" { print $2 }
            ')
        fi
    done < <(find "$APP" -type f -print0)
}

check_bundle()
{
    echo "== Checking architecture, minimum OS, and linkage"
    APP="$APP" python3 - <<'PY'
import os
import pathlib
import plistlib
import re
import subprocess

app = pathlib.Path(os.environ['APP'])
target = tuple(map(int, os.environ['MACOSX_DEPLOYMENT_TARGET'].split('.')))

def check_version(version, path):
    actual = tuple(map(int, version.split('.')))
    if actual + (0,) * (3 - len(actual)) > target + (0,) * (3 - len(target)):
        raise SystemExit(f'{path} requires macOS {version}, above the requested target')

count = 0
for path in app.rglob('*'):
    if not path.is_file() or path.is_symlink():
        continue
    if path.name == 'Info.plist':
        with path.open('rb') as stream:
            info = plistlib.load(stream)
        for version in (info.get('LSMinimumSystemVersion'),
                        info.get('LSMinimumSystemVersionByArchitecture', {}).get('arm64')):
            if version:
                check_version(version, path)
    kind = subprocess.check_output(['file', '-b', str(path)], text=True)
    if 'Mach-O' not in kind:
        continue
    subprocess.run(['lipo', str(path), '-verify_arch', 'arm64'], check=True)
    load = subprocess.check_output(['otool', '-arch', 'arm64', '-l', str(path)], text=True)
    versions = re.findall(r'\bminos\s+(\d+(?:\.\d+)+)', load)
    versions += re.findall(r'LC_VERSION_MIN_MACOSX\s+cmdsize\s+\d+\s+version\s+(\d+(?:\.\d+)+)', load)
    if not versions:
        raise SystemExit(f'No macOS deployment target found in {path}')
    for version in versions:
        check_version(version, path)
    for rpath in re.findall(r'LC_RPATH\s+cmdsize\s+\d+\s+path\s+(\S+)', load):
        if rpath.startswith('/'):
            raise SystemExit(f'Absolute runtime search path in {path}: {rpath}')
    links = subprocess.check_output(['otool', '-arch', 'arm64', '-L', str(path)], text=True)
    for line in links.splitlines()[1:]:
        dependency = line.strip().split(' (compatibility version', 1)[0]
        if not dependency.startswith(('@rpath/', '@loader_path/', '@executable_path/',
                                      '/System/Library/', '/usr/lib/')):
            raise SystemExit(f'Unbundled dependency in {path}: {dependency}')
    # The minos check above cannot see system symbols that only exist on newer
    # macOS. pipe2 is the known case (libSystem, macOS 27+).
    imports = subprocess.check_output(['nm', '-u', str(path)], text=True, stderr=subprocess.DEVNULL)
    if re.search(r'^_pipe2$', imports, re.MULTILINE):
        raise SystemExit(f'{path} imports pipe2, which is missing before macOS 27')
    count += 1
if not count:
    raise SystemExit('No Mach-O binaries found')
print(f'Checked {count} Mach-O files for ARM64 and macOS {os.environ["MACOSX_DEPLOYMENT_TARGET"]} compatibility')
PY
}

add_plist_keys()
{
    # res/macos/Info.plist already declares the key; only add it when missing.
    /usr/libexec/PlistBuddy -c "Print :NSLocalNetworkUsageDescription" "$APP/Contents/Info.plist" >/dev/null 2>&1 \
        || /usr/libexec/PlistBuddy \
        -c "Add :NSLocalNetworkUsageDescription string QLog needs local network access to communicate with radios, rotators, and other station devices." \
        "$APP/Contents/Info.plist"
}

phase_build()
{
    test "$(uname -m)" = arm64
    test -x "$QT_ROOT_DIR/bin/qmake" || { echo "Qt not found at $QT_ROOT_DIR"; exit 1; }
    test -d "$QT_ROOT_DIR/../Src/qtbase" || { echo "Qt qtbase sources not found next to $QT_ROOT_DIR"; exit 1; }
    echo "== SDK: $(xcrun --show-sdk-version), deployment target: $MACOSX_DEPLOYMENT_TARGET"

    build_deps
    build_sqlite_driver
    build_qlog
    bundle_app
    check_bundle
    add_plist_keys
    echo "== Unsigned bundle ready: $APP"
}

notarize()
{
    local file="$1" log="$2" id status
    xcrun notarytool submit "$file" --keychain-profile "$NOTARY_PROFILE" \
        --wait --output-format json > "$log"
    cat "$log"
    id=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["id"])' "$log")
    status=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["status"])' "$log")
    xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" || true
    if [ "$status" != "Accepted" ]; then
        echo "Notarization of $file failed: $status"
        exit 1
    fi
    xcrun stapler staple "$file"
    xcrun stapler validate "$file"
}

phase_sign()
{
    APP="$(cd "$(dirname "${1:-$APP}")" && pwd)/$(basename "${1:-$APP}")"
    : "${SIGN_IDENTITY:?Set SIGN_IDENTITY to your Developer ID Application identity}"
    NOTARY_PROFILE="${NOTARY_PROFILE:-notarytool-profile}"
    test -d "$APP" || { echo "No app bundle at $APP"; exit 1; }
    test -f "$ENT" || { echo "Missing entitlements.xml at $ENT"; exit 1; }
    local out_dir f
    out_dir="$(dirname "$APP")"

    echo "== Signing $APP"
    # 1) Every Mach-O except QtWebEngineProcess, which needs entitlements.
    while IFS= read -r -d '' f; do
        if file "$f" | grep -q "Mach-O"; then
            case "$f" in
                */QtWebEngineProcess.app/Contents/MacOS/QtWebEngineProcess) continue ;;
            esac
            codesign --force --timestamp --options runtime -s "$SIGN_IDENTITY" "$f"
        fi
    done < <(find "$APP" -type f -print0)

    # 2) QtWebEngineProcess binaries and helper apps WITH entitlements.
    while IFS= read -r -d '' f; do
        codesign --force --timestamp --options runtime --entitlements "$ENT" -s "$SIGN_IDENTITY" "$f"
    done < <(find "$APP" -path "*QtWebEngineProcess.app/Contents/MacOS/QtWebEngineProcess" -type f -print0)
    while IFS= read -r -d '' f; do
        codesign --force --timestamp --options runtime --entitlements "$ENT" -s "$SIGN_IDENTITY" "$f"
    done < <(find "$APP" -path "*QtWebEngineProcess.app" -type d -print0)

    # 3) Re-seal frameworks so their seal includes the re-signed nested helper
    #    apps; otherwise the outer app fails with "nested code is modified".
    while IFS= read -r -d '' f; do
        codesign --force --timestamp --options runtime -s "$SIGN_IDENTITY" "$f"
    done < <(find "$APP/Contents/Frameworks" -maxdepth 1 -type d -name "*.framework" -print0)

    # 4) Outer app bundle WITH entitlements.
    codesign --force --timestamp --options runtime --entitlements "$ENT" -s "$SIGN_IDENTITY" "$APP"
    codesign --verify --deep --strict --verbose=2 "$APP"

    echo "== Smoke test"
    "$APP/Contents/MacOS/rigctld" --version
    # Use the bundled cocoa plugin: the bundle has no offscreen plugin, and the
    # Qt install that could supply one is not present on the signing Mac.
    "$APP/Contents/MacOS/$BUNDLE_BIN" --help > "$out_dir/compatibility-help.txt" 2>&1
    grep -q 'QLog Help' "$out_dir/compatibility-help.txt"

    echo "== Notarizing app"
    ditto -c -k --sequesterRsrc --keepParent "$APP" "$out_dir/notarization.zip"
    xcrun notarytool submit "$out_dir/notarization.zip" --keychain-profile "$NOTARY_PROFILE" \
        --wait --output-format json > "$out_dir/notarization_log.json"
    cat "$out_dir/notarization_log.json"
    local status
    status=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["status"])' "$out_dir/notarization_log.json")
    if [ "$status" != "Accepted" ]; then
        echo "App notarization failed: $status"
        exit 1
    fi
    xcrun stapler staple "$APP"
    xcrun stapler validate "$APP"

    echo "== Building DMG"
    local version major dmg staging
    version="$(sed -n 's/^VERSION[[:space:]]*=[[:space:]]*//p' "$ROOT/QLog.pro")"
    version="${version%%-*}"
    major="${MACOSX_DEPLOYMENT_TARGET%%.*}"
    dmg="$out_dir/QLog.v${version}.macos${major}-arm64.dmg"
    staging="$out_dir/compatibility-dmg-staging"
    rm -rf "$staging"
    mkdir -p "$staging"
    ditto "$APP" "$staging/$APP_NAME.app"
    ln -s /Applications "$staging/Applications"
    hdiutil create -volname "QLog macOS ${major}+ (Apple Silicon)" \
        -srcfolder "$staging" -ov -format UDZO "$dmg"
    rm -rf "$staging"
    codesign --force --timestamp -s "$SIGN_IDENTITY" "$dmg"
    codesign --verify --verbose=2 "$dmg"

    echo "== Notarizing DMG"
    notarize "$dmg" "$out_dir/notarization_dmg.json"
    echo "== Done: $dmg"
}

case "${1:-}" in
    build) phase_build ;;
    sign)  shift; phase_sign "${1:-}" ;;
    *)     sed -n '3,33p' "$0"; exit 1 ;;
esac
