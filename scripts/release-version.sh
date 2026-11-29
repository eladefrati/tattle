# Prints the version a release is made under, read from Resources/Info.plist or the file given,
# after checking both of the release's numbers: CFBundleShortVersionString, the version, is
# YYYY.M.N (the year, the month without a leading zero, and N from 1), and CFBundleVersion, the
# build number, is the version as YYYYMMNN, the month and N padded to two digits (2026.12.1 is
# 20261201). With --tag, the tag must be v<version> too. Fails, printing nothing, when any of
# them is not.
#   sh scripts/release-version.sh [--tag <tag>] [<Info.plist>]
tag= check_tag=
if [ "${1-}" = --tag ]; then
  [ $# -ge 2 ] || { echo "usage: sh scripts/release-version.sh [--tag <tag>] [<Info.plist>]" >&2; exit 2; }
  tag=$2 check_tag=1
  shift 2
fi
plist=${1:-Resources/Info.plist}
# Each value whole: -n leaves out the newline plutil adds, and the dot keeps the shell from
# dropping a newline the value ends with.
version=$(plutil -extract CFBundleShortVersionString raw -n "$plist" 2>/dev/null && echo .) || version=
version=${version%.}
build=$(plutil -extract CFBundleVersion raw -n "$plist" 2>/dev/null && echo .) || build=
build=${build%.}
# One line each: grep matches line by line, and a value split over lines could hold one that fits.
lines() { printf '%s\n' "$1" | wc -l | tr -d ' '; }
if [ "$(lines "$version")" != 1 ] || ! printf '%s\n' "$version" | grep -qxE '[0-9]{4}\.([1-9]|1[0-2])\.[1-9][0-9]*'; then
  echo "error: $plist holds no release's version (YYYY.M.N) in CFBundleShortVersionString" >&2
  exit 1
fi
year=${version%%.*} rest=${version#*.}
expected=$(printf '%s%02d%02d' "$year" "${rest%%.*}" "${rest#*.}")
if [ "$build" != "$expected" ]; then
  echo "error: $plist holds no release's build number in CFBundleVersion: for $version it is $expected" >&2
  exit 1
fi
if [ -n "$check_tag" ] && [ "$tag" != "v$version" ]; then
  echo "error: the tag $tag is not v$version, the version $plist holds" >&2
  exit 1
fi
echo "$version"
