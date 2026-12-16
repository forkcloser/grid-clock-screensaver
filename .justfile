# This file is the project's own — add recipes below. Keep the import: it
# mounts every shared limen task under `just do ...`.
import '.limen/just/main.just'

# xcodebuild and clang come from the system toolchain — aqua cannot pin Xcode.

XCODE_PROJECT := 'Grid Clock.xcodeproj'
XCODE_SCHEME := 'Grid Clock'
SAVER := 'Grid Clock.saver'
# The bundle identifier, and the preferences domain. verify-bundle holds the
# build to it.
BUNDLE_ID := 'org.forkcloser.grid-clock'
# What a bundle built outside a release says it is. The project file pins the
# same value; only `just build <config> <version>` (which the release calls
# with the tag) produces anything else.
DEV_VERSION := '0.0.0'

# The FIRST recipe defined here becomes `just`'s default.
lint: do::lint::default
fix: do::fix::default
# The security workflow runs `just security`.
security: do::security::default
test: test-parity test-runtime test-bundle verify-bundle test-installer

# -destination generic/platform=macOS keeps the build independent of the host
# machine. The version is an argument, not a project setting: the release
# passes the tag, everything else gets DEV_VERSION. CFBundleVersion must be an
# integer that only grows; the commit count is one, so a shallow clone (which
# would undercount) is refused rather than shipped. The signature is ad hoc
# (the project's "-") unless APPLE_SIGN_IDENTITY names an identity, the Apple
# release lane's Developer ID Application (limen's book/releasing.md); that
# one is timestamped, as notarization requires, and signed under
# APPLE_SIGN_TEAM, the team manual signing asks for beside the identity (the
# project pins none).
[doc('Build the .saver bundle (configuration: Release or Debug; version: what the bundle claims to be)')]
build configuration='Release' version=DEV_VERSION:
    #!/usr/bin/env bash
    set -euo pipefail
    if [ "$(git rev-parse --is-shallow-repository)" = "true" ]; then
        echo "shallow clone: the build number is the commit count and would be wrong — fetch the full history first" >&2
        exit 1
    fi
    build_number=$(git rev-list --count HEAD)
    identity="${APPLE_SIGN_IDENTITY:--}"
    flags=""
    team=""
    if [ "$identity" != "-" ]; then
        flags="--timestamp"
        team="${APPLE_SIGN_TEAM:?APPLE_SIGN_TEAM is unset: a signing identity needs its team}"
    fi
    xcodebuild -project '{{ XCODE_PROJECT }}' -scheme '{{ XCODE_SCHEME }}' \
        -configuration '{{ configuration }}' -destination 'generic/platform=macOS' \
        -derivedDataPath build \
        MARKETING_VERSION='{{ version }}' CURRENT_PROJECT_VERSION="$build_number" \
        CODE_SIGN_IDENTITY="$identity" OTHER_CODE_SIGN_FLAGS="$flags" DEVELOPMENT_TEAM="$team" \
        build
    echo "built build/Build/Products/{{ configuration }}/{{ SAVER }} ({{ version }}, build $build_number, signed by $identity)"

# What the shipped bundle must be, asserted rather than inspected. Runs on
# every `just test` against the dev build and, from the goreleaser hooks,
# against the tagged one.
[doc('Assert the built .saver is what we ship: version, bundle id, arch, min OS, signature')]
verify-bundle version=DEV_VERSION configuration='Release': (build configuration version)
    #!/usr/bin/env bash
    set -euo pipefail
    saver='build/Build/Products/{{ configuration }}/{{ SAVER }}'
    plist="$saver/Contents/Info.plist"
    binary="$saver/Contents/MacOS/Grid Clock"
    fail() { echo "verify-bundle: $*" >&2; exit 1; }
    expect() {
        actual=$(plutil -extract "$1" raw -o - "$plist")
        [ "$actual" = "$2" ] || fail "$1 is '$actual', expected '$2'"
        echo "  $1 = $actual"
    }
    expect CFBundleShortVersionString '{{ version }}'
    expect CFBundleIdentifier '{{ BUNDLE_ID }}'
    expect LSMinimumSystemVersion 15.0
    expect NSPrincipalClass GridClock
    build_number=$(plutil -extract CFBundleVersion raw -o - "$plist")
    [[ "$build_number" =~ ^[1-9][0-9]*$ ]] || fail "CFBundleVersion is '$build_number', expected a positive integer"
    echo "  CFBundleVersion = $build_number"
    archs=$(lipo -archs "$binary")
    [ "$archs" = "arm64" ] || fail "binary architectures are '$archs', expected exactly arm64"
    echo "  archs = $archs"
    codesign --verify --deep --strict "$saver" || fail "the code signature does not verify"
    details=$(codesign -d --verbose=2 "$saver" 2>&1)
    flags=$(printf '%s\n' "$details" | sed -n 's/^CodeDirectory.*flags=\([^ ]*\).*/\1/p')
    case "$flags" in
        *runtime*) ;;
        *) fail "hardened runtime flag missing (flags=$flags)" ;;
    esac
    echo "  codesign = valid, flags=$flags"
    # The signature's authority is the shared verdict: Developer ID and
    # timestamped on a release run (an identity exported, or a tag), ad hoc
    # accepted elsewhere, the verify lane's build included.
    just do apple-verify-signed "$saver"
    echo "verify-bundle: {{ SAVER }} is {{ version }}, arm64, macOS 15.0+, hardened runtime, signature intact"

# The release assets, as goreleaser publishes them: the notarized bundle in a
# zip and the installer beside it, under .build/assets/, where the Apple
# release lane's sign job picks them up for publish. A bundle a human installs
# through System Settings is evaluated by Gatekeeper, so it is notarized and
# the ticket stapled (`just do apple-notarize`: nothing to do for an ad hoc
# local build); ditto keeps the signature intact in the zip
# (`just do apple-package`).
[doc('Build, verify, notarize and zip the .saver with the installer into .build/assets/')]
package version=DEV_VERSION configuration='Release': (verify-bundle version configuration)
    #!/usr/bin/env bash
    set -euo pipefail
    saver='build/Build/Products/{{ configuration }}/{{ SAVER }}'
    just do apple-notarize "$saver"
    mkdir -p .build/assets
    rm -f .build/assets/*.zip
    just do apple-package "$saver" '.build/assets/grid-clock_{{ version }}_arm64.zip'
    cp install.sh .build/assets/install.sh
    echo "packaged .build/assets/grid-clock_{{ version }}_arm64.zip and .build/assets/install.sh"

# What goreleaser is handed must be the release's bundle: the zip for this
# version, carrying a bundle of this version whose signature verifies
# (`just do apple-verify-signed`: Developer ID and timestamped in GitHub
# Actions, ad hoc accepted for a local dry run) with the notarization ticket
# stapled wherever the signature is Developer ID's.
[doc("Assert .build/assets/ holds this version's installer and a bundle whose signature verifies")]
verify-assets version=DEV_VERSION:
    #!/usr/bin/env bash
    set -euo pipefail
    fail() { echo "verify-assets: $*" >&2; exit 1; }
    archive='.build/assets/grid-clock_{{ version }}_arm64.zip'
    [ -f "$archive" ] || fail "$archive is missing"
    [ -f .build/assets/install.sh ] || fail ".build/assets/install.sh is missing"
    cmp -s install.sh .build/assets/install.sh || fail ".build/assets/install.sh differs from install.sh"
    rm -rf .build/assets-verify
    ditto -x -k "$archive" .build/assets-verify
    saver='.build/assets-verify/{{ SAVER }}'
    [ -d "$saver" ] || fail "$archive does not contain {{ SAVER }}"
    actual=$(plutil -extract CFBundleShortVersionString raw -o - "$saver/Contents/Info.plist")
    [ "$actual" = '{{ version }}' ] || fail "the bundle is version '$actual', expected '{{ version }}'"
    just do apple-verify-signed "$saver"
    details=$(codesign -d --verbose=2 "$saver" 2>&1) || fail "codesign does not describe $saver: $details"
    if grep -q '^Authority=Developer ID Application' <<< "$details"; then
        just do apple-verify-notarized "$saver"
    fi
    echo "verify-assets: $archive holds {{ SAVER }} {{ version }}"

# GridClock.m is compiled into the harness directly: the shipped source is what
# is tested, not a copy of its logic. test/regenerate-golden.js produces the
# golden file.
[doc('Parity test: every minute of the day against upstream 0.0.5')]
test-parity:
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p build/test
    clang -fobjc-arc -O0 -Werror -Wconversion \
        -framework Cocoa -framework CoreText -framework ScreenSaver \
        -o build/test/parity test/parity.m
    build/test/parity > build/test/parity.txt
    if ! diff -u test/golden.txt build/test/parity.txt > build/test/parity.diff; then
        echo "the clock disagrees with upstream — first differing minutes:" >&2
        head -20 build/test/parity.diff >&2
        exit 1
    fi
    echo "parity: 1440/1440 minutes and the letter grid match upstream 0.0.5"

# Process behaviour the parity test cannot see: the timer sleeps between
# transitions instead of spinning at 30 Hz, and a time-zone change is read at
# the next minute. GridClock.m is compiled in directly, as for parity.
[doc('Runtime test: timer cadence and time-zone pickup')]
test-runtime:
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p build/test
    clang -fobjc-arc -O0 -Werror -Wconversion \
        -framework Cocoa -framework CoreText -framework ScreenSaver \
        -o build/test/runtime test/runtime.m
    build/test/runtime

[doc('Bundle test: load the built .saver and render a frame')]
test-bundle configuration='Release': (build configuration DEV_VERSION)
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p build/test
    clang -fobjc-arc -O0 -Werror -Wconversion \
        -framework Cocoa -framework ScreenSaver \
        -o build/test/load test/load.m
    build/test/load "build/Build/Products/{{ configuration }}/{{ SAVER }}" build/test/render.png

# Only what the installer answers without the network: a release is not
# downloaded here.
[doc('Installer test: a version before the first it installs is told so, with nothing fetched')]
test-installer:
    bash test/installer.sh

# System Settings reads the screensaver list once at launch: quit it (⌘Q) first
# or the saver will not appear.
[doc('Install the built .saver into ~/Library/Screen Savers')]
install configuration='Release': (build configuration DEV_VERSION)
    #!/usr/bin/env bash
    set -euo pipefail
    dest="$HOME/Library/Screen Savers"
    mkdir -p "$dest"
    rm -rf "$dest/{{ SAVER }}"
    ditto "build/Build/Products/{{ configuration }}/{{ SAVER }}" "$dest/{{ SAVER }}"
    echo "installed $dest/{{ SAVER }} — quit System Settings (⌘Q) and reopen if it is running"

# Preferences are per-host and are left behind on purpose; the readme documents
# clearing them.
[doc('Remove the .saver from ~/Library/Screen Savers')]
uninstall:
    #!/usr/bin/env bash
    set -euo pipefail
    rm -rf "$HOME/Library/Screen Savers/{{ SAVER }}"
    echo "removed"
