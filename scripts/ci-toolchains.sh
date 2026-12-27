#!/usr/bin/env bash
# Builds and tests with the Swift versions CI uses, run through swiftly, each in a scratch path of its own under
# .build-ci/. Installs nothing, changes no shell profile, and leaves the default `swift` alone. The versions come
# from .github/workflows/swift.yml (see scripts/ci_toolchains.py). See CONTRIBUTING.md, "Matching CI's
# toolchains".
#
# macos_test mirrors the steps of the macos-build and macos-shard jobs in .github/workflows/swift.yml: change them
# together. linux_build mirrors the compile of the linux-build job. The Linux shards have no mirror: their tests run
# only on Linux.
# default-build mirrors no job: it shows whether your own, perhaps newer, `swift` still compiles the tests.
# scripts/ci_toolchains_test.py fails when the commands this relies on leave those jobs.
#
# Usage:
#   scripts/ci-toolchains.sh check                     # are swiftly, CI's two toolchains and their SDK installed?
#   scripts/ci-toolchains.sh macos-test [--shard N/M]  # the macOS shard job: build and test, or test shard N of M
#   scripts/ci-toolchains.sh linux-build               # build each target the Linux build job has, one at a time
#   scripts/ci-toolchains.sh default-build             # optional: compile everything with your `swift`
set -euo pipefail

repo_root="$(git -C "$(dirname "$0")" rev-parse --show-toplevel)"
cd "$repo_root"
workflow=.github/workflows/swift.yml
helper=(python3 scripts/ci_toolchains.py)
scratch_root=.build-ci

say() { printf 'ci-toolchains: %s\n' "$*"; }
fail() {
  printf 'ci-toolchains: %s\n' "$*" >&2
  exit 1
}
usage() {
  sed -n 's/^#   //p' "$0" >&2
  exit 2
}

# swiftly on the PATH, or where its installer puts it, which is on no PATH until its profile change is made.
swiftly_home="${SWIFTLY_HOME_DIR:-$HOME/.swiftly}"
swiftly_path() {
  if command -v swiftly >/dev/null 2>&1; then
    command -v swiftly
  elif [[ -x "$swiftly_home/bin/swiftly" ]]; then
    echo "$swiftly_home/bin/swiftly"
  else
    return 1
  fi
}

# Where macOS SDKs are: beside the one xcrun finds, and in the active developer directory and the Command Line Tools.
sdk_directories() {
  local found developer
  if found="$(xcrun --show-sdk-path 2>/dev/null)" && [[ -n $found ]]; then dirname "$found"; fi
  if developer="$(xcode-select -p 2>/dev/null)"; then
    echo "$developer/Platforms/MacOSX.platform/Developer/SDKs"
    echo "$developer/SDKs"
  fi
  echo /Library/Developer/CommandLineTools/SDKs
}

# The SDK both toolchains build against: the newest of the macOS version CI's runner has. A newer SDK passes
# options these compilers do not know.
find_sdk() {
  local major directories=()
  major="$("${helper[@]}" sdk-major "$workflow")"
  while IFS= read -r directory; do directories+=("$directory"); done < <(sdk_directories)
  "${helper[@]}" sdk "$major" "${directories[@]}"
}

# Sets swiftly, sdk and version: the installed Swift CI's `job` (macos or linux) uses.
resolve() {
  local wanted list
  swiftly="$(swiftly_path)" || fail "swiftly is not installed; '$0 check' says how to install it"
  wanted="$("${helper[@]}" "$1-swift" "$workflow")"
  list="$("$swiftly" list)" || fail "'$swiftly list' failed, so the installed toolchains are unknown"
  version="$("${helper[@]}" installed "$wanted" <<<"$list")" ||
    fail "CI's Swift $wanted is not installed; '$0 check' says how to install it"
  sdk="$(find_sdk)" || exit 1
  say "Swift $version, SDK $sdk, scratch path $scratch_root/swift-$version"
}

# `swift` with the resolved toolchain and SDK, on its own scratch path where the subcommand takes one.
ci_swift() {
  SDKROOT="$sdk" "$swiftly" run swift "$@" "+$version"
}

# Resolving fetches the dependencies, so a transient network failure is retried, as in CI.
resolve_dependencies() {
  local i
  for i in 1 2 3; do
    ci_swift package resolve --scratch-path "$scratch" && return 0
    [[ $i -lt 3 ]] && sleep $((i * 15))
  done
  fail "the dependencies could not be resolved"
}

check() {
  local missing=0 path wanted found major macos linux list="" installer="$swiftly_home/bin/swiftly"
  macos="$("${helper[@]}" macos-swift "$workflow")" || missing=1
  linux="$("${helper[@]}" linux-swift "$workflow")" || missing=1
  major="$("${helper[@]}" sdk-major "$workflow")" || missing=1
  ((missing == 0)) || exit 1
  say "CI runs Swift $macos on macOS and the Swift $linux image on Linux, with the macOS $major SDK"
  if path="$(swiftly_path)"; then
    installer=$path
    say "swiftly: $path ($("$path" --version))"
    list="$("$path" list)"
  else
    missing=1
    say "swiftly: not installed. To install it without changing your shell profile or installing a toolchain:"
    say "  curl -O https://download.swift.org/swiftly/darwin/swiftly.pkg"
    say "  installer -pkg swiftly.pkg -target CurrentUserHomeDirectory"
    say "  $installer init --no-modify-profile --skip-install"
  fi
  for wanted in "$macos" "$linux"; do
    if [[ -n $list ]] && found="$("${helper[@]}" installed "$wanted" <<<"$list" 2>/dev/null)"; then
      say "Swift $wanted: installed, as $found"
    else
      missing=1
      say "Swift $wanted: not installed. Install it with: $installer install $wanted"
    fi
  done
  if found="$(find_sdk 2>&1)"; then
    say "macOS $major SDK: $found"
  else
    missing=1
    say "macOS $major SDK: ${found#ci-toolchains: }"
  fi
  if ((missing)); then
    say "--no-modify-profile keeps $swiftly_home/bin off your PATH, so the default swift is untouched; this script"
    say "runs the toolchains through swiftly itself."
    exit 1
  fi
  say "ready"
}

macos_test() {
  local shard="" index total list filter expected ran target_info usr triple testing_helper platform bundle
  while [[ $# -gt 0 ]]; do
    case $1 in
      --shard)
        [[ $# -ge 2 && $2 =~ ^([1-9][0-9]*)/([1-9][0-9]*)$ ]] || fail "--shard takes N/M, such as 4/4"
        index=${BASH_REMATCH[1]} total=${BASH_REMATCH[2]} shard=$2
        ((index <= total)) || fail "--shard $2: N is past M"
        shift 2
        ;;
      *) usage ;;
    esac
  done
  resolve macos
  scratch="$scratch_root/swift-$version"
  # The last shard also does the format check (CI does it in the build job) and runs the partitioner's tests.
  if [[ -z $shard || $index == "$total" ]]; then
    say "format check"
    ci_swift format lint --strict --recursive Sources Tests Package.swift Plugins
    say "partitioner tests"
    python3 -m unittest discover -s scripts -p '*_test.py'
  fi
  resolve_dependencies
  ci_swift build --build-tests --scratch-path "$scratch"
  if [[ -z $shard ]]; then
    ci_swift test --skip-build --scratch-path "$scratch"
    return
  fi
  list="$scratch/tests.txt"
  ci_swift test list --skip-build --scratch-path "$scratch" >"$list"
  python3 scripts/test_shard.py --total "$total" --check "$list"
  filter="$(python3 scripts/test_shard.py --total "$total" --index "$index" "$list")"
  expected="$(python3 scripts/test_shard.py --total "$total" --members "$index" "$list" | wc -l | tr -d ' ')"
  # As the shard job does: the test bundle through the toolchain's testing helper, not `swift test`.
  target_info="$(ci_swift -print-target-info)"
  usr="$(python3 -c 'import json, os, sys; print(os.path.dirname(os.path.dirname(json.load(sys.stdin)["paths"]["runtimeResourcePath"])))' <<<"$target_info")"
  triple="$(python3 -c 'import json, sys; print(json.load(sys.stdin)["target"]["unversionedTriple"])' <<<"$target_info")"
  testing_helper="$usr/libexec/swift/pm/swiftpm-testing-helper"
  [[ -x $testing_helper ]] || fail "the toolchain has no testing helper at $testing_helper"
  platform="$(xcrun --sdk macosx --show-sdk-platform-path)"
  bundle="$PWD/$scratch/$triple/debug/cerebrytePackageTests.xctest/Contents/MacOS/cerebrytePackageTests"
  [[ -x $bundle ]] || fail "there is no test bundle at $bundle"
  SECONDS=0
  NO_COLOR=1 \
    DYLD_FRAMEWORK_PATH="$platform/Developer/Library/Frameworks:$platform/Developer/Library/PrivateFrameworks" \
    DYLD_LIBRARY_PATH="$usr/lib/swift/macosx/testing:$platform/Developer/usr/lib" \
    "$testing_helper" --test-bundle-path "$bundle" "$bundle" --testing-library swift-testing --filter "$filter" 2>&1 | tee "$scratch/test.log"
  say "shard $shard: the test process took ${SECONDS}s for $expected tests"
  ran="$(sed -n 's/.*Test run with \([0-9][0-9]*\) tests.*/\1/p' "$scratch/test.log" | tail -1)"
  [[ $ran == "$expected" ]] || fail "shard $shard ran ${ran:-no} tests, but the partition gives it $expected"
}

# Package.swift declares only these targets on Linux. Built one at a time, as `swift build` here would build the
# macOS targets too; with the C flags of the Linux build job, so the build matches it.
linux_build() {
  local target targets=()
  [[ $# -eq 0 ]] || usage
  resolve linux
  scratch="$scratch_root/swift-$version"
  while IFS= read -r target; do targets+=("$target"); done < <("${helper[@]}" portable-targets Package.swift)
  resolve_dependencies
  for target in "${targets[@]}"; do
    say "building $target"
    ci_swift build -Xcc -O2 --scratch-path "$scratch" --target "$target"
  done
  say "built ${#targets[@]} targets"
}

# Not one of CI's toolchains, so it needs neither swiftly nor the pinned SDK.
default_build() {
  swift --version
  swift build --build-tests --scratch-path "$scratch_root/default"
}

[[ $# -ge 1 ]] || usage
command=$1
shift
case $command in
  check) [[ $# -eq 0 ]] || usage; check ;;
  macos-test) macos_test "$@" ;;
  linux-build) linux_build "$@" ;;
  default-build) [[ $# -eq 0 ]] || usage; default_build ;;
  *) usage ;;
esac
