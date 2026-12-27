#!/usr/bin/env bash
# Sets the engine's version, CerebryteVersion.current, for a release commit and for the -dev commit after it
# (CONTRIBUTING.md, "Releasing").
#
# Usage:
#   scripts/set-engine-version.sh X.Y.Z    # any SemVer 2.0.0 version, such as 0.2.0 or 0.2.1-dev
#   scripts/set-engine-version.sh --show   # print the version, which CI checks
set -euo pipefail
# Bracket ranges are ASCII only in the C locale.
export LC_ALL=C

file="$(dirname "$0")/../Sources/CerebryteCore/CerebryteVersion.swift"
declaration='^  public static let current = "(.*)"$'

# The grammar of https://semver.org/spec/v2.0.0.html.
number='(0|[1-9][0-9]*)'
pre_release="($number|[0-9]*[a-zA-Z-][0-9a-zA-Z-]*)"
build='[0-9a-zA-Z-]+'
semver="^$number\.$number\.$number(-$pre_release(\.$pre_release)*)?(\+$build(\.$build)*)?$"

fail() {
  printf 'set-engine-version: %s\n' "$*" >&2
  exit 1
}

# 255 bytes is the most a roster's minimum_engine_version may be (docs/spec/roster.md, "Engine version").
require_version() {
  [[ $1 =~ $semver ]] || fail "'$1' is not a SemVer 2.0.0 version"
  ((${#1} <= 255)) || fail "the version is longer than 255 bytes"
}

[[ $# -eq 1 ]] || fail "usage: set-engine-version.sh X.Y.Z | --show"
[[ $(grep -cE "$declaration" "$file") == 1 ]] || fail "$file must declare the version exactly one time"

if [[ $1 == --show ]]; then
  version="$(sed -nE "s/$declaration/\1/p" "$file")"
  require_version "$version"
  printf '%s\n' "$version"
  exit
fi

require_version "$1"
# Through a copy, as BSD and GNU sed disagree on editing in place; written back into the file to keep its mode.
updated="$(mktemp)"
trap 'rm -f "$updated"' EXIT
sed -E "s/$declaration/  public static let current = \"$1\"/" "$file" >"$updated"
cat "$updated" >"$file"
