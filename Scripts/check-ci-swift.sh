#!/bin/zsh
#
# Scripts/check-ci-swift.sh: build the package with the Swift the CI runner
# compiles with, so a break that only the runner sees is found before a push.
#
#   Scripts/check-ci-swift.sh            # every target but the tests, in its own build folder
#   Scripts/check-ci-swift.sh --tests    # the tests too, as the runner builds them
#
# The desk and the runner run different compilers (6.4 here, the macos-26
# image's 6.3 there), and the two disagree about which expressions are too
# hard to type-check. An expression the newer solver settles at once fails on
# the runner with "unable to type-check this expression in reasonable time",
# often reported against a different file: Wavetable.basic (2026-09-02), a sum
# of vector products in Noise.swift (2026-09-16), two map closures in
# GestureMark.swift (2026-10-21). The newer compiler's long-expression warning
# flagged none of them, so the reliable check is the older compiler itself.
# The runner compiles the tests too, and test code is open to the same
# failure, so `--tests` builds them as well: six to eight minutes cold against
# three.
#
# Needs a swift.org toolchain of the runner's minor under
# ~/Library/Developer/Toolchains or /Library/Developer/Toolchains (or the one
# OLLIN_CI_TOOLCHAIN names), and a macOS 26 SDK, because a compiler cannot
# read an SDK built by a newer Swift: this desk's macOS 27 SDK stops 6.3 at
# Accelerate. The SDK is the one OLLIN_CI_SDK names, else a MacOSX26 SDK in an
# installed Xcode, else the one the Swift Playground app carries. Missing
# either, it says so and exits 77: the runner still checks, so that is not a
# failure, and it is not a pass either. Preflight reads 77 as a gate that did
# not run and says so in its table and on its last line, since a line reading
# "ok" for ten days is how a missing toolchain went unnoticed (2026-11-10).
#
# When the runner moves to a new Swift, move `runner_swift` with it.

cd "$(dirname "$0")/.." || exit 1
emulate -L zsh
setopt null_glob

runner_swift=6.3

typeset -a build_flags
[[ "$1" == "--tests" ]] && build_flags=(--build-tests)

toolchain=${OLLIN_CI_TOOLCHAIN:-}
if [[ -z "$toolchain" ]]; then
    for dir in ~/Library/Developer/Toolchains /Library/Developer/Toolchains; do
        for candidate in $dir/swift-${runner_swift}*-RELEASE.xctoolchain(On); do
            toolchain=$candidate
            break 2
        done
    done
fi
if [[ -z "$toolchain" || ! -x "$toolchain/usr/bin/swift" ]]; then
    echo "ci-swift: no Swift $runner_swift toolchain from swift.org installed, so the runner's compiler is not checked here (set OLLIN_CI_TOOLCHAIN to use one)"
    exit 77
fi

sdk=${OLLIN_CI_SDK:-}
if [[ -z "$sdk" ]]; then
    for candidate in /Applications/Xcode*.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX26*.sdk(On) \
                     "/Applications/Swift Playground.app/Contents/Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk"; do
        [[ -d "$candidate" ]] || continue
        version=$(/usr/libexec/PlistBuddy -c 'Print :Version' "$candidate/SDKSettings.plist" 2>/dev/null)
        if [[ "$version" == 26.* ]]; then
            sdk=$candidate
            break
        fi
    done
fi
if [[ -z "$sdk" ]]; then
    echo "ci-swift: no macOS 26 SDK found (Swift $runner_swift cannot read a newer one), so the runner's compiler is not checked here; an Xcode 26 install or the Swift Playground app carries one, or set OLLIN_CI_SDK to a MacOSX26 SDK"
    exit 77
fi

swift="$toolchain/usr/bin/swift"
echo "ci-swift: $("$swift" --version 2>&1 | head -1), against $sdk"

# Discard what a changed target invalidates, as the Build workflow does before
# it compiles (its step of the same name has the cases). The runner's driver
# keeps a target's objects while that target's own sources stand, so a call
# that leans on a default argument, or a subclass of an open class, goes on
# pointing at a signature another target has since changed, and the link fails
# on a symbol no source names: `strokeDash` gaining `in:` left three test
# targets' sketches asking for the two old symbols (2026-11-30). Each target's
# files are read as they are on disk, since a change is checked here before
# it is committed; a target whose own files changed keeps its objects, which
# the compiler replaces anyway, and every other Swift target's are removed,
# with the Clang module cache. A change under Tests/ alone removes nothing.
# A target's folder also holds what SwiftPM writes only while it plans the
# build (a resource bundle's accessor among it), and a source edited in place
# reuses the last plan, so the build stopped on a missing input (2026-12-04).
# When anything is discarded, the build manifest goes too, and the next build
# plans again.
{ git ls-files -z Sources Tests External Package.swift Package.resolved
  git ls-files -z --others --exclude-standard Sources Tests External } | python3 -c '
import glob, hashlib, os, shutil, sys

digests, tests = {}, set()
for path in sorted(set(sys.stdin.buffer.read().split(b"\0"))):
    if not path or not os.path.isfile(path):
        continue
    parts = path.split(b"/")
    name = parts[1].decode() if len(parts) > 1 else "the manifest"
    if parts[0] == b"Tests":
        tests.add(name)
    with open(path, "rb") as file:
        digests.setdefault(name, hashlib.sha1()).update(path + b"\0" + hashlib.sha1(file.read()).digest())
now = {name: digest.hexdigest() for name, digest in digests.items()}

marker = ".build/ci-swift/ollin-target-sources"
before = {}
if os.path.exists(marker):
    with open(marker) as file:
        before = dict(line.rsplit(None, 1) for line in file)

changed = {name for name, digest in now.items() if before.get(name) != digest}
everything = not before or "the manifest" in changed
discarding = everything or bool(changed - tests)
discarded = []
for built in sorted(glob.glob(".build/ci-swift/*/*/*.build")):
    target = os.path.basename(built)[: -len(".build")]
    if not discarding or (not everything and target in changed):
        continue
    if any(name.endswith(".swift.o") for name in os.listdir(built)):
        shutil.rmtree(built)
        discarded.append(target)
if discarding:
    for cache in sorted(glob.glob(".build/ci-swift/*/*/ModuleCache*")):
        shutil.rmtree(cache)
        discarded.append(os.path.basename(cache))
if discarded:
    for manifest in glob.glob(".build/ci-swift/*.yaml"):
        os.remove(manifest)

os.makedirs(".build/ci-swift", exist_ok=True)
with open(marker, "w") as file:
    for name in sorted(now):
        file.write(f"{name} {now[name]}\n")
if not before:
    print("ci-swift: no record of what the build folder was compiled from, so every Swift target compiles again")
elif discarded:
    print("ci-swift: changed since the last build here: " + ", ".join(sorted(changed)))
    print("ci-swift: discarded " + str(len(discarded)) + " stale: " + ", ".join(discarded))
'

SDKROOT="$sdk" "$swift" build $build_flags --scratch-path .build/ci-swift --sdk "$sdk" -j 4
