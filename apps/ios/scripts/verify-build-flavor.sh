#!/usr/bin/env bash
# Verify that a built KakeiMatch.app matches the build flavor it claims.
#
#   verify-build-flavor.sh <path/to/KakeiMatch.app> <release|personal>
#
# release  The build that is submitted to App Review. It must not contain the Muse export, Google
#          sign-in, or anything else that only the personal build has. Muse is compiled out by
#          `#if KM_PERSONAL`, so it has to be absent from the binary, not just hidden.
# personal The build for the owner's own device. It must say so, and must contain the Muse export.
#
# Needs macOS tools (PlistBuddy, plutil, strings, nm). Exits 1 if any check fails, after reporting all.
set -euo pipefail

usage() {
  cat >&2 <<'USAGE'
Usage: verify-build-flavor.sh <path/to/KakeiMatch.app> <release|personal>
USAGE
  exit 2
}

[[ $# -eq 2 ]] || usage
app="${1%/}"
flavor="$2"
[[ -d "$app" ]] || { echo "Error: not an app bundle directory: $app" >&2; exit 2; }
case "$flavor" in release|personal) ;; *) echo "Error: flavor must be release or personal: $flavor" >&2; usage ;; esac

plist="$app/Info.plist"
[[ -f "$plist" ]] || { echo "Error: Info.plist not found in $app" >&2; exit 2; }

failures=0
pass() { printf 'OK: %s\n' "$1"; }
fail() { printf 'NG: %s\n' "$1" >&2; failures=$((failures + 1)); }

plist_value() { /usr/libexec/PlistBuddy -c "Print :$1" "$plist" 2>/dev/null || true; }
plist_has() { /usr/libexec/PlistBuddy -c "Print :$1" "$plist" >/dev/null 2>&1; }

# Every Mach-O in the bundle: the app executable, loose dylibs and framework binaries.
executable="$(plist_value CFBundleExecutable)"
[[ -n "$executable" && -f "$app/$executable" ]] || { echo "Error: CFBundleExecutable is missing or not found" >&2; exit 2; }
binaries=("$app/$executable")
while IFS= read -r file; do binaries+=("$file"); done < <(
  find "$app" -type f \( -name '*.dylib' -o \( -path '*.framework/*' -perm -100 \) \) 2>/dev/null | sort)

# Strings and symbol names of every binary, in one file so each search reads it once.
# (Not a pipe into `grep -q`: with pipefail an early exit of grep would make the pipe fail.)
dump="$(mktemp)"
trap 'rm -f "$dump"' EXIT
for binary in "${binaries[@]}"; do
  strings -a "$binary" >> "$dump" 2>/dev/null || true
  nm -a "$binary" >> "$dump" 2>/dev/null || true
done

actual_flavor="$(plist_value KMBuildFlavor)"
if [[ "$actual_flavor" == "$flavor" ]]; then
  pass "Info.plist KMBuildFlavor is $flavor"
else
  fail "Info.plist KMBuildFlavor is '${actual_flavor:-<missing>}', expected $flavor"
fi

muse_hits="$(LC_ALL=C grep -a -o -E 'KMMuse(Export|Snapshot)[A-Za-z0-9_]*' "$dump" | sort -u | head -5 || true)"

if [[ "$flavor" == release ]]; then
  # (2) Google sign-in is gone: no client ID and no Google URL scheme.
  if plist_has GIDClientID; then fail "Info.plist has GIDClientID"; else pass "Info.plist has no GIDClientID"; fi
  plist_text="$(plutil -p "$plist" 2>/dev/null || true)"
  if LC_ALL=C grep -qi googleusercontent <<<"$plist_text"; then
    fail "Info.plist mentions googleusercontent (CFBundleURLTypes)"
  else
    pass "Info.plist has no googleusercontent URL scheme"
  fi
  # (3) Muse is compiled out, so no symbol or string of it may remain.
  if [[ -n "$muse_hits" ]]; then
    fail "the binary contains Muse symbols or strings: $(printf '%s' "$muse_hits" | tr '\n' ' ')"
  else
    pass "the binary has no KMMuseExport / KMMuseSnapshot symbols or strings"
  fi
  # (4) No Google framework or bundle ships in the app.
  google_bundles="$(find "$app" \( -iname '*google*' -o -iname '*gtm*' -o -iname '*appauth*' \) 2>/dev/null | head -5 || true)"
  if [[ -n "$google_bundles" ]]; then
    fail "Google-related files are bundled: $(printf '%s' "$google_bundles" | tr '\n' ' ')"
  else
    pass "no Google-related bundle or framework"
  fi
  # (5) The privacy manifest ships with the app.
  if [[ -f "$app/PrivacyInfo.xcprivacy" ]]; then pass "PrivacyInfo.xcprivacy is bundled"; else fail "PrivacyInfo.xcprivacy is not bundled"; fi
else
  # The personal build must really contain the Muse export; otherwise the flavor switch is empty.
  if [[ -n "$muse_hits" ]]; then
    pass "the binary contains the Muse export ($(printf '%s' "$muse_hits" | head -1))"
  else
    fail "the binary has no Muse symbols or strings"
  fi
fi

if (( failures > 0 )); then
  printf 'verify-build-flavor: %d check(s) failed for %s (%s)\n' "$failures" "$app" "$flavor" >&2
  exit 1
fi
printf 'verify-build-flavor: all checks passed for %s (%s)\n' "$app" "$flavor"
