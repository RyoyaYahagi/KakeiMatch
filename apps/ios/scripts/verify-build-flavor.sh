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
# Both flavors must carry the three custom Info.plist keys: KMBuildFlavor, KMNativeAPIHost, KMStoreKitSandboxUI.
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

# The other custom keys the app reads at run time. They are merged into the generated plist from
# Config/Info-*.plist (see project.yml); a build that lacks one has silently lost it, e.g. the app then
# cannot reach its API at all (KMNativeAPIHost) or shows the StoreKit sandbox UI (KMStoreKitSandboxUI).
expected_host="$(sed -nE 's/^[[:space:]]+KM_NATIVE_HOST:[[:space:]]*([^[:space:]#]+).*/\1/p' "$(dirname "${BASH_SOURCE[0]}")/../project.yml" | head -1)"
if [[ -z "$expected_host" ]]; then
  fail "KM_NATIVE_HOST is not found in project.yml, so KMNativeAPIHost cannot be checked"
else
  actual_host="$(plist_value KMNativeAPIHost)"
  if [[ "$actual_host" == "$expected_host" ]]; then
    pass "Info.plist KMNativeAPIHost is $expected_host"
  else
    fail "Info.plist KMNativeAPIHost is '${actual_host:-<missing>}', expected $expected_host"
  fi
fi
# `plutil -p` prints a Boolean as `=> false` and a string as `=> "false"`, so this also checks the type.
sandbox_line="$(plutil -p "$plist" 2>/dev/null | LC_ALL=C grep -E '"KMStoreKitSandboxUI" =>' || true)"
case "$sandbox_line" in
  *"=> false") sandbox_ui=false ;;
  *"=> true") sandbox_ui=true ;;
  *) sandbox_ui="" ;;
esac
if [[ -z "$sandbox_ui" ]]; then
  fail "Info.plist KMStoreKitSandboxUI is missing or not a Boolean"
elif [[ "$flavor" == release && "$sandbox_ui" != false ]]; then
  fail "Info.plist KMStoreKitSandboxUI is $sandbox_ui; the release build must not show the StoreKit sandbox UI"
else
  pass "Info.plist KMStoreKitSandboxUI is the Boolean $sandbox_ui"
fi

plist_dump_all="$(plutil -p "$plist" 2>/dev/null || true)"
if LC_ALL=C grep -q '"CFBundleURLSchemes"' <<<"$plist_dump_all" && LC_ALL=C grep -q '"kakeimatch"' <<<"$plist_dump_all"; then
  pass "Info.plist CFBundleURLTypes includes kakeimatch scheme"
else
  fail "Info.plist CFBundleURLTypes is missing kakeimatch URL scheme"
fi
if LC_ALL=C grep -q '"UIBackgroundModes"' <<<"$plist_dump_all" && LC_ALL=C grep -q '"remote-notification"' <<<"$plist_dump_all"; then
  pass "Info.plist UIBackgroundModes includes remote-notification"
else
  fail "Info.plist UIBackgroundModes is missing remote-notification"
fi

muse_hits="$(LC_ALL=C grep -a -o -E 'KMMuse(Export|Snapshot)[A-Za-z0-9_]*' "$dump" | sort -u | head -5 || true)"
# Check both the extracted symbol/string dump and the raw binaries so UTF-8 Japanese literals
# are found reliably (macOS `strings` only prints ASCII).
binary_contains_literal() {
  LC_ALL=C grep -a -q -F -- "$1" "$dump" "${binaries[@]}"
}
recon_analytics_needles=(
  'KMReconciliationAnalytics'
  'KMStatementCardCount'
  'カード別の件数'
  '照合の分析'
  'テスト再照合'
  '匿名化版を書き出す'
  '分析用データ'
)

if [[ "$flavor" == release ]]; then
  # (2) Google sign-in is gone: no client ID and no Google URL scheme.
  if plist_has GIDClientID; then fail "Info.plist has GIDClientID"; else pass "Info.plist has no GIDClientID"; fi
  plist_text="$(plutil -p "$plist" 2>/dev/null || true)"
  if LC_ALL=C grep -qi googleusercontent <<<"$plist_text"; then
    fail "Info.plist mentions googleusercontent (CFBundleURLTypes)"
  else
    pass "Info.plist has no googleusercontent URL scheme"
  fi
  # (3) Muse and reconciliation analytics are compiled out, so no symbol or string of them may remain.
  if [[ -n "$muse_hits" ]]; then
    fail "the binary contains Muse symbols or strings: $(printf '%s' "$muse_hits" | tr '\n' ' ')"
  else
    pass "the binary has no KMMuseExport / KMMuseSnapshot symbols or strings"
  fi
  for needle in "${recon_analytics_needles[@]}"; do
    if binary_contains_literal "$needle"; then
      fail "the binary contains personal-only reconciliation analytics symbol/string: $needle"
    else
      pass "the binary has no '$needle'"
    fi
  done
  # (4) No Google framework or bundle ships in the app.
  google_bundles="$(find "$app" \( -iname '*google*' -o -iname '*gtm*' -o -iname '*appauth*' \) 2>/dev/null | head -5 || true)"
  if [[ -n "$google_bundles" ]]; then
    fail "Google-related files are bundled: $(printf '%s' "$google_bundles" | tr '\n' ' ')"
  else
    pass "no Google-related bundle or framework"
  fi
  # (5) The privacy manifest ships with the app and is the one in the repository (the data types declared
  #     there are what apps/ios/docs/APP_PRIVACY.md and App Store Connect say). Compared as `plutil -p`
  #     text, which does not depend on whether the build wrote the plist as XML or binary.
  bundled_manifest="$app/PrivacyInfo.xcprivacy"
  source_manifest="$(dirname "${BASH_SOURCE[0]}")/../KakeiMatch/PrivacyInfo.xcprivacy"
  if [[ ! -f "$bundled_manifest" ]]; then
    fail "PrivacyInfo.xcprivacy is not bundled"
  elif [[ ! -f "$source_manifest" ]]; then
    fail "the repository PrivacyInfo.xcprivacy is not found at $source_manifest"
  else
    bundled_text="$(plutil -p "$bundled_manifest" 2>/dev/null || true)"
    source_text="$(plutil -p "$source_manifest" 2>/dev/null || true)"
    if [[ -z "$source_text" ]]; then
      fail "the repository PrivacyInfo.xcprivacy cannot be read with plutil"
    elif [[ "$bundled_text" == "$source_text" ]]; then
      pass "the bundled PrivacyInfo.xcprivacy matches the repository manifest"
    else
      fail "the bundled PrivacyInfo.xcprivacy differs from the repository manifest"
    fi
  fi
else
  # The personal build must really contain the Muse export and reconciliation analytics; otherwise the flavor switch is empty.
  if [[ -n "$muse_hits" ]]; then
    pass "the binary contains the Muse export ($(printf '%s' "$muse_hits" | head -1))"
  else
    fail "the binary has no Muse symbols or strings"
  fi
  for needle in "${recon_analytics_needles[@]}"; do
    if binary_contains_literal "$needle"; then
      pass "the binary contains '$needle'"
    else
      fail "the binary is missing personal-only reconciliation analytics symbol/string: $needle"
    fi
  done
fi

if (( failures > 0 )); then
  printf 'verify-build-flavor: %d check(s) failed for %s (%s)\n' "$failures" "$app" "$flavor" >&2
  exit 1
fi
printf 'verify-build-flavor: all checks passed for %s (%s)\n' "$app" "$flavor"
