# macOS 13+ release build: notes

How to build a QLog DMG that runs on macOS 13 and newer, using a macOS 15 VM
for the build and your own Mac for signing.

The script is `devtools/deployment/build-macos-compat.sh`. It does the same
steps as `.github/workflows/macOSCompatibility.yml`, so you can use either one.

## Why not just build on my Mac?

Homebrew's libraries (libusb, hamlib, openssl, ...) are built for the macOS
version of the machine they're installed on. When you bundle them from a newer
Mac, the app crashes at launch on any older Mac. That was the original
`Symbol not found: _pipe2` crash from libusb on macOS 26.

The script builds every library from source for macOS 13, so the app never
contains a Homebrew library.

## Every release

### 1. Build in the VM (macOS 15)

```bash
cd ~/qlog/qlog            # your clone in the VM
git pull
./devtools/deployment/build-macos-compat.sh build
```

- If it worked, the last line is `== Unsigned bundle ready: .../qlog.app`.
- It must also print `Checked NN Mach-O files for ARM64 and macOS 13.0 compatibility`.
- The libraries are built only once and reused after that. To rebuild them
  (for example after changing a library version in the script):
  `REBUILD_DEPS=1 ./devtools/deployment/build-macos-compat.sh build`

### 2. Copy the app to your Mac

Use `ditto`, not Finder copy or `zip`. Those can break the symbolic links
inside the Qt frameworks, and signing then fails.

In the VM:

```bash
ditto -c -k --keepParent build/macos-compatibility/qlog-build/qlog.app ~/qlog-unsigned.zip
```

Move the zip to your Mac (a Parallels shared folder, or drag it across). Then
on your Mac:

```bash
rm -rf ~/qlog-signing && ditto -x -k ~/qlog-unsigned.zip ~/qlog-signing
```

### 3. Sign, notarize and build the DMG (on your Mac)

From an up-to-date checkout of the repo:

```bash
SIGN_IDENTITY="Developer ID Application: Your Name (QMAS7T7E4L)" ./devtools/deployment/build-macos-compat.sh sign ~/qlog-signing/qlog.app
```

The sign step:

- signs the app
- runs a quick launch test (`qlog --help`)
- notarizes and staples the app
- builds `QLog.v<version>.macos13-arm64.dmg`
- signs and notarizes the DMG

The DMG is saved next to the app, in `~/qlog-signing/`.

### 4. Test before release

Install the DMG on a macOS 13 machine or VM (or at least an older macOS than
your Mac) and open QLog once. The build check only proves the libraries
*claim* to support macOS 13. Launching the app is the only real test.

### 5. Optional: double-check a bundle

Every number printed must be 13.0 or lower:

```bash
for f in qlog.app/Contents/Frameworks/*.dylib qlog.app/Contents/Frameworks/*.framework/Versions/A/*[!.]; do [ -f "$f" ] && echo "$(vtool -show-build "$f" 2>/dev/null | awk '/minos/{print $2; exit}') $f"; done | sort -V | tail
```

This must print nothing:

```bash
nm -u qlog.app/Contents/Frameworks/libusb-1.0.0.dylib | grep pipe2
```

## One-time setup

### Build VM (Parallels, macOS 15)

1. Create a macOS 15 VM from an installer image (IPSW).
2. Install the full Xcode 16.x, not just the Command Line Tools. Then:
   ```bash
   sudo xcode-select -s /Applications/Xcode.app/Contents/Developer
   sudo xcodebuild -license accept
   xcodebuild -version      # must print a version, not an error
   ```
3. Install Homebrew. Then run `brew install cmake pkgconf python`. These are
   build tools only; nothing from Homebrew ends up in the app.
4. Install Qt 6.11.3 and its qtbase sources:
   ```bash
   python3 -m pip install --user aqtinstall
   python3 -m aqt install-qt mac desktop 6.11.3 clang_64 -O ~/Qt -m qtcharts qtwebengine qtwebchannel qtpositioning qtserialport qtwebsockets qtshadertools qtmultimedia
   python3 -m aqt install-src mac 6.11.3 -O ~/Qt --archives qtbase
   ```
5. Clone the repo onto the VM's own disk, not a shared folder, and switch to
   your branch.
6. Take a Parallels snapshot ("clean build env").

### Signing Mac

- Your Developer ID Application certificate must be in the login keychain.
- Save the notarization login once. It prompts for an app-specific password,
  which you create at appleid.apple.com:
  ```bash
  xcrun notarytool store-credentials notarytool-profile --apple-id YOUR_APPLE_ID --team-id QMAS7T7E4L
  ```

## Messages you can ignore

- `ERROR: no file at ... libmimerapi / libiodbc / libpq`: macdeployqt bundles
  Qt's Mimer, ODBC and PostgreSQL database drivers. Their libraries aren't
  installed, but QLog only uses SQLite.
- `search path '/opt/local/lib' not found`: a MacPorts path in QLog.pro.
- `install_name_tool: warning: changes being made to the file will invalidate
  the code signature`: the sign step signs everything again.
- `The officially supported CMake generator ... is Ninja`: harmless.

## Problems already fixed (if they come back)

| Symptom | Cause | Fix |
| --- | --- | --- |
| `Symbol not found: _pipe2` on older macOS | libusb uses `pipe2` when the build machine has it | The script passes `ac_cv_func_pipe2=no` to libusb; the bundle check fails if any file uses `pipe2` |
| `Can't determine Xcode version` | Only the Command Line Tools are installed | Install Xcode and run `xcode-select -s` (see setup) |
| `<cstddef> tried including <stddef.h> ...` | A SQLite driver build folder left over from another toolchain | The script now deletes `sqlite-build` before each build |
| `Info.plist requires macOS 14.0` | `res/macos/Info.plist` hard-coded 14.0 | It now uses `${MACOSX_DEPLOYMENT_TARGET}` |
| `Entry Already Exists` at the end of build | The local-network text was already in Info.plist | The step adds it only when missing |
| Smoke test `Abort trap: 6` / `offscreen` plugin not found | The app bundles only the cocoa display plugin | The sign step's test uses cocoa |

## When versions change

- **Qt:** update `QT_ROOT_DIR` (or the default in the script) and the
  `aqt install` commands. Newer Qt versions may not support macOS 13: Qt 6.12
  needs macOS 14.4. Check the minimum with
  `vtool -show-build ~/Qt/<ver>/macos/lib/QtCore.framework/QtCore`.
- **Libraries (libusb, OpenSSL, hamlib, qtkeychain):** update the version,
  URL and SHA-256 in both the script and the workflow, then build with
  `REBUILD_DEPS=1`.
- **Minimum macOS:** set `MACOSX_DEPLOYMENT_TARGET`, for example
  `MACOSX_DEPLOYMENT_TARGET=14.0 ./devtools/deployment/build-macos-compat.sh build`.
  The DMG name follows it.
