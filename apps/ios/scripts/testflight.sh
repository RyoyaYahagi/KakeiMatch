#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: testflight.sh [options]

Archive the current checkout, export it for App Store Connect, and upload it
to TestFlight. Builds whatever is checked out, so a branch can be sent before
its pull request is merged.

Options:
  --flavor <release|personal>
                          release (default) archives the Release configuration, the build that is
                          submitted to App Review, without the Muse export. personal archives the
                          Personal configuration for the owner's own devices, with the Muse export,
                          and appends .9 to the build number (YYYYMMDDHHMM.9).
                          Either way, the archive is checked with scripts/verify-build-flavor.sh
                          before anything is exported or uploaded.
  --build-number <n>      CFBundleVersion to use. Default: Japan time (Asia/Tokyo) as YYYYMMDDHHMM.
  --work-dir <path>       Directory for the archive, ipa and logs.
                          Default: a new directory under ${TMPDIR:-/tmp}.
  --no-upload             Stop after exporting the ipa.
  --no-whats-new          Do not set What to Test on the uploaded build. By default the titles of the
                          pull requests merged since the previous build, tidied for testers (the
                          "type(scope):" prefix and the "(#N)" are dropped, and test, chore, ci, build,
                          docs, style and refactor pull requests are left out), are written to
                          whats-new.txt, printed, and set as the build's What to Test (Japanese) once
                          App Store Connect has the build. A failure there is a warning; the upload
                          still counts. When every pull request is left out, nothing is set.
  -h, --help              Show this help.

Environment:
  KM_DEVELOPMENT_TEAM     Apple Developer Team ID (required).
  ASC_KEY_ID              App Store Connect API key ID (required).
  ASC_ISSUER_ID           App Store Connect API issuer ID (required).
  KM_TESTFLIGHT_STATE     File that remembers the previous build's commit.
                          Default: ~/.appstoreconnect/kakeimatch-testflight-last-commit
  KM_WHATS_NEW_TIMEOUT    Seconds to wait for the build to appear on App Store Connect. Default: 1800.

The .p8 key must be at ~/.appstoreconnect/private_keys/AuthKey_<ASC_KEY_ID>.p8,
where both xcodebuild and altool look for it. The same key signs the App Store Connect API requests that
set What to Test, so its role must allow editing builds (App Manager or Admin).
USAGE
}

fail_usage() {
  printf 'Error: %s\n\n' "$1" >&2
  usage >&2
  exit 2
}

require_env() {
  [[ -n "${!1:-}" ]] || fail_usage "$1 is not set"
}

# What to Test (the build's whatsNew on App Store Connect).
# The text is the titles of the pull requests merged since the previous build, tidied for testers; the previous
# build's commit is remembered in a state file. All of this is best effort: the caller reports a failure as a warning and the
# build still counts as uploaded, so every function here returns non-zero instead of exiting.
whats_new_initial_commit=65b182a # the commit of build 202611292055, used until the state file exists
whats_new_limit=4000             # App Store Connect's limit for whatsNew, in characters
whats_new_api_base="${KM_ASC_API_BASE:-https://api.appstoreconnect.apple.com}"

whats_new_state_file() {
  printf '%s' "${KM_TESTFLIGHT_STATE:-$HOME/.appstoreconnect/kakeimatch-testflight-last-commit}"
}

# The first word of the state file is the commit of the previous build (the second is its build number).
whats_new_last_commit() {
  local file sha=""
  file="$(whats_new_state_file)"
  if [[ -s "$file" ]]; then
    read -r sha _ < "$file" || true
  fi
  printf '%s' "${sha:-$whats_new_initial_commit}"
}

whats_new_record_commit() { # <commit> <build number>
  local file
  file="$(whats_new_state_file)"
  mkdir -p "$(dirname "$file")" && printf '%s %s\n' "$1" "$2" > "$file"
}

# One title per line, newest first, for the pull requests merged into the first-parent history of <to> after
# <from>. A squash merge carries the title and "(#N)" in its subject; an old-style merge commit carries the
# title in the first line of its body.
whats_new_titles() { # <from> <to>
  local squash_re='\(#[0-9]+\)$' merge_re='^Merge pull request #([0-9]+) '
  local commit subject body
  git log --first-parent --format=%H "$1..$2" | while read -r commit; do
    subject="$(git log -1 --format=%s "$commit")"
    if [[ "$subject" =~ $squash_re ]]; then
      printf '%s\n' "$subject"
    elif [[ "$subject" =~ $merge_re ]]; then
      body="$(git log -1 --format=%b "$commit" | sed -n 1p)"
      printf '%s (#%s)\n' "$body" "${BASH_REMATCH[1]}"
    fi
  done
}

# Tidies one pull request title into a line for testers: the trailing "(#N)" and a leading conventional commit
# prefix ("feat:", "fix(ios):", "feat(ios)!:") are dropped. Sets whats_new_line and succeeds, or fails for a
# title that is not for testers: a test, chore, ci, build, docs, style or refactor pull request, or one with
# nothing left. A title without a known prefix is kept as it is.
whats_new_clean_title() { # <title>
  local title="$1" rest type pr_re='[[:space:]]*\(#[0-9]+\)[[:space:]]*$' prefix_re='^([a-z]+)(\([^)]*\))?!?:(.*)$'
  whats_new_line=""
  if [[ "$title" =~ $pr_re ]]; then
    title="${title%"${BASH_REMATCH[0]}"}"
  fi
  title="${title#"${title%%[![:space:]]*}"}"
  if [[ "$title" =~ $prefix_re ]]; then
    type="${BASH_REMATCH[1]}"
    rest="${BASH_REMATCH[3]}"
    case "$type" in
      test|chore|ci|build|docs|style|refactor) return 1 ;;
      feat|fix|perf|revert) title="${rest#"${rest%%[![:space:]]*}"}" ;;
    esac
  fi
  title="${title%"${title##*[![:space:]]}"}"
  [[ -n "$title" ]] || return 1
  whats_new_line="$title"
}

# The What to Test text for the pull requests merged after <from> up to <to>: their tidied titles as a bulleted
# list. The whole text stays within the App Store Connect limit; titles that do not fit are counted on a last line
# instead. The text is empty when every pull request was left out as not for testers.
whats_new_text() { # <from commit> <to commit>
  local titles line lines="" out candidate total shown=0
  if ! git cat-file -e "$1^{commit}" 2>/dev/null; then
    printf 'The previous build commit %s is not in this checkout.\n' "$1" >&2
    return 1
  fi
  titles="$(whats_new_titles "$1" "$2")" || return 1
  if [[ -z "$titles" ]]; then
    printf '前回のビルドからマージされた変更はありません。'
    return 0
  fi
  while IFS= read -r line; do
    if whats_new_clean_title "$line"; then
      lines+="$whats_new_line"$'\n'
    fi
  done <<< "$titles"
  lines="${lines%$'\n'}"
  [[ -n "$lines" ]] || return 0
  total="$(printf '%s\n' "$lines" | wc -l | tr -d ' ')"
  out='今回の変更点：'
  while IFS= read -r line; do
    candidate="$out"$'\n'"- $line"
    # Keep room for the "ほか N 件" line.
    if ((${#candidate} + 20 > whats_new_limit)); then
      break
    fi
    out="$candidate"
    shown=$((shown + 1))
  done <<< "$lines"
  if ((shown < total)); then
    out+=$'\n'"ほか $((total - shown)) 件"
  fi
  printf '%s' "$out"
}

whats_new_json_string() { # <text>: a JSON string literal, quotes included
  local s out="" c i
  s="$(printf '%s' "$1" | LC_ALL=C tr -d '\000-\010\013\014\016-\037')"
  for ((i = 0; i < ${#s}; i++)); do
    c="${s:i:1}"
    case "$c" in
      '\') out+='\\' ;;
      '"') out+='\"' ;;
      $'\n') out+='\n' ;;
      $'\t') out+='\t' ;;
      $'\r') ;;
      *) out+="$c" ;;
    esac
  done
  printf '"%s"' "$out"
}

whats_new_base64url() {
  openssl base64 -A | tr '+/' '-_' | tr -d '='
}

# An App Store Connect API token (ES256 JWT, valid for 15 minutes) signed with the same .p8 key altool uses.
# openssl signs as DER (two INTEGERs); a JWT wants the two 32-byte integers back to back.
whats_new_jwt() { # <key path> <key id> <issuer id>
  local now header payload input ints r s sig hex_re='^[0-9A-Fa-f]{1,64}$'
  now="$(date +%s)"
  header="$(printf '{"alg":"ES256","kid":"%s","typ":"JWT"}' "$2" | whats_new_base64url)" || return 1
  payload="$(printf '{"iss":"%s","iat":%s,"exp":%s,"aud":"appstoreconnect-v1"}' "$3" "$now" "$((now + 900))" | whats_new_base64url)" || return 1
  input="$header.$payload"
  ints="$(printf '%s' "$input" | openssl dgst -sha256 -sign "$1" | openssl asn1parse -inform DER | sed -n 's/.*INTEGER *: *//p')" || return 1
  { read -r r && read -r s; } <<< "$ints" || return 1
  r="${r#"${r%%[!0]*}"}"
  s="${s#"${s%%[!0]*}"}"
  [[ "$r" =~ $hex_re && "$s" =~ $hex_re ]] || return 1
  sig="$(printf '%064s%064s' "$r" "$s" | tr ' ' 0 | xxd -r -p | whats_new_base64url)" || return 1
  printf '%s.%s' "$input" "$sig"
}

# Prints the response body. Fails, saying why on stderr, on a transport error or an HTTP error status.
whats_new_api() { # <token> <method> <path> [json body]
  local token="$1" method="$2" path="$3" body="${4:-}" out status
  out="$(mktemp "${TMPDIR:-/tmp}/kakeimatch-asc.XXXXXX")" || return 1
  local args=(-sS -g --max-time 30 -K - -X "$method" -o "$out" -w '%{http_code}')
  if [[ -n "$body" ]]; then
    args+=(-H 'Content-Type: application/json' --data-binary "$body")
  fi
  # The token goes in on stdin so it does not show up in the process list.
  if ! status="$(printf 'header = "Authorization: Bearer %s"\n' "$token" | curl "${args[@]}" "$whats_new_api_base$path")"; then
    rm -f "$out"
    return 1
  fi
  cat "$out"
  rm -f "$out"
  if [[ ! "$status" =~ ^2 ]]; then
    printf 'App Store Connect API: %s %s returned HTTP %s\n' "$method" "${path%%\?*}" "$status" >&2
    return 1
  fi
}

# The JSON:API responses are pretty printed, and the queries below ask for one resource, so the first "id" is it.
whats_new_first_id() {
  { grep -o '"id" *: *"[^"]*"' || true; } | head -n 1 | sed 's/.*: *"//; s/"$//'
}

whats_new_json_field() { # <name>
  { grep -o "\"$1\" *: *\"[^\"]*\"" || true; } | head -n 1 | sed 's/.*: *"//; s/"$//'
}

# Sets the Japanese What to Test of a build: updates the build's ja localization, or creates it.
whats_new_set() { # <token> <build id> <text>
  local token="$1" build_id="$2" json resp loc_id
  json="$(whats_new_json_string "$3")" || return 1
  resp="$(whats_new_api "$token" GET "/v1/betaBuildLocalizations?filter[build]=$build_id&filter[locale]=ja&limit=1")" || return 1
  loc_id="$(whats_new_first_id <<< "$resp")"
  if [[ -n "$loc_id" ]]; then
    whats_new_api "$token" PATCH "/v1/betaBuildLocalizations/$loc_id" \
      "{\"data\":{\"type\":\"betaBuildLocalizations\",\"id\":\"$loc_id\",\"attributes\":{\"whatsNew\":$json}}}" > /dev/null
  else
    whats_new_api "$token" POST "/v1/betaBuildLocalizations" \
      "{\"data\":{\"type\":\"betaBuildLocalizations\",\"attributes\":{\"locale\":\"ja\",\"whatsNew\":$json},\"relationships\":{\"build\":{\"data\":{\"type\":\"builds\",\"id\":\"$build_id\"}}}}}" > /dev/null
  fi
}

# Waits for the uploaded build to show up on App Store Connect (it takes a few minutes), then sets its What to Test.
# While the build is missing or still processing, any failure is retried until KM_WHATS_NEW_TIMEOUT.
whats_new_publish() { # <key path> <key id> <issuer id> <bundle id> <build number> <text>
  local key="$1" key_id="$2" issuer="$3" bundle_id="$4" build_number="$5" text="$6"
  local deadline interval token resp app_id="" build_id state
  deadline=$((SECONDS + ${KM_WHATS_NEW_TIMEOUT:-1800}))
  interval="${KM_WHATS_NEW_INTERVAL:-30}"
  while :; do
    # A token lasts 15 minutes, shorter than the wait, so each round signs its own.
    if ! token="$(whats_new_jwt "$key" "$key_id" "$issuer")"; then
      printf 'Could not sign an App Store Connect API token with %s.\n' "$key" >&2
      return 1
    fi
    if [[ -z "$app_id" ]]; then
      resp="$(whats_new_api "$token" GET "/v1/apps?filter[bundleId]=$bundle_id&limit=1")" || return 1
      app_id="$(whats_new_first_id <<< "$resp")"
      if [[ -z "$app_id" ]]; then
        printf 'App Store Connect has no app with the bundle ID %s.\n' "$bundle_id" >&2
        return 1
      fi
    fi
    resp="$(whats_new_api "$token" GET "/v1/builds?filter[app]=$app_id&filter[version]=$build_number&limit=1")" || return 1
    build_id="$(whats_new_first_id <<< "$resp")"
    state="missing"
    if [[ -n "$build_id" ]]; then
      state="$(whats_new_json_field processingState <<< "$resp")"
      if whats_new_set "$token" "$build_id" "$text"; then
        printf 'Set What to Test (ja) on build %s.\n' "$build_number"
        return 0
      fi
      if [[ "$state" != PROCESSING ]]; then
        printf 'Build %s is %s and App Store Connect refused What to Test.\n' "$build_number" "${state:-in an unknown state}" >&2
        return 1
      fi
    fi
    if ((SECONDS >= deadline)); then
      printf 'Build %s was still %s on App Store Connect after %ss.\n' "$build_number" "$state" "${KM_WHATS_NEW_TIMEOUT:-1800}" >&2
      return 1
    fi
    printf 'Waiting for build %s on App Store Connect (%s)...\n' "$build_number" "$state"
    sleep "$interval"
  done
}

whats_new_bundle_id() { # <.app path>
  plutil -extract CFBundleIdentifier raw -o - "$1/Info.plist" 2> /dev/null \
    || /usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$1/Info.plist" 2> /dev/null
}

build_number="$(TZ=Asia/Tokyo date +%Y%m%d%H%M)"
work_dir=""
upload=true
whats_new_enabled=true
flavor=release

while (($# > 0)); do
  case "$1" in
    --build-number)
      (($# >= 2)) || fail_usage "--build-number requires a value"
      build_number="$2"
      shift 2
      ;;
    --work-dir)
      (($# >= 2)) || fail_usage "--work-dir requires a path"
      work_dir="$2"
      shift 2
      ;;
    --flavor)
      (($# >= 2)) || fail_usage "--flavor requires release or personal"
      flavor="$2"
      shift 2
      ;;
    --no-upload)
      upload=false
      shift
      ;;
    --no-whats-new)
      whats_new_enabled=false
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      fail_usage "unknown option: $1"
      ;;
  esac
done

case "$flavor" in
  release) configuration=Release ;;
  personal)
    configuration=Personal
    # Personal builds are told apart from submitted ones by the .9 suffix of the build number.
    [[ "$build_number" == *.9 ]] || build_number="${build_number}.9"
    ;;
  *) fail_usage "--flavor must be release or personal: $flavor" ;;
esac

[[ "$build_number" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] || fail_usage "build number must be 1-3 dot-separated integers"
require_env KM_DEVELOPMENT_TEAM
require_env ASC_KEY_ID
require_env ASC_ISSUER_ID
key_path="$HOME/.appstoreconnect/private_keys/AuthKey_${ASC_KEY_ID}.p8"
[[ -f "$key_path" ]] || fail_usage "API key not found: $key_path"

ios_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ -z "$work_dir" ]]; then
  work_dir="$(mktemp -d "${TMPDIR:-/tmp}/kakeimatch-testflight.XXXXXX")"
fi
mkdir -p "$work_dir"
# The script changes directory below, so every path it uses later must not depend on where it was started.
work_dir="$(cd "$work_dir" && pwd)"
archive="$work_dir/KakeiMatch.xcarchive"
export_dir="$work_dir/export"
[[ ! -e "$archive" && ! -e "$export_dir" ]] || fail_usage "work dir already has an archive or export: $work_dir"

auth=(
  -allowProvisioningUpdates
  -authenticationKeyPath "$key_path"
  -authenticationKeyID "$ASC_KEY_ID"
  -authenticationKeyIssuerID "$ASC_ISSUER_ID"
)

cat > "$work_dir/export.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>method</key><string>app-store-connect</string>
<key>teamID</key><string>${KM_DEVELOPMENT_TEAM}</string>
<key>signingStyle</key><string>automatic</string>
<key>uploadSymbols</key><true/>
<key>destination</key><string>export</string>
</dict></plist>
PLIST

cd "$ios_dir"
printf 'Commit %s, %s build %s, logs in %s\n' "$(git rev-parse --short HEAD)" "$flavor" "$build_number" "$work_dir"
if [[ -n "$(git status --porcelain -- .)" ]]; then
  printf 'Warning: apps/ios has uncommitted changes; they are included in this build.\n' >&2
fi

xcodegen generate --quiet

printf 'Archiving...\n'
if ! xcodebuild archive \
  -project KakeiMatch.xcodeproj \
  -scheme KakeiMatch \
  -configuration "$configuration" \
  -destination 'generic/platform=iOS' \
  -archivePath "$archive" \
  CODE_SIGNING_ALLOWED=YES \
  CODE_SIGN_STYLE=Automatic \
  DEVELOPMENT_TEAM="$KM_DEVELOPMENT_TEAM" \
  CURRENT_PROJECT_VERSION="$build_number" \
  "${auth[@]}" > "$work_dir/archive.log" 2>&1; then
  grep -E 'error:' "$work_dir/archive.log" | sort -u | head -20 >&2 || true
  printf 'Archive failed. See %s\n' "$work_dir/archive.log" >&2
  exit 1
fi

# The flavor gate: a build that is not what it claims to be is stopped here, before export and upload.
printf 'Verifying the %s build...\n' "$flavor"
app="$archive/Products/Applications/KakeiMatch.app"
if ! bash "$ios_dir/scripts/verify-build-flavor.sh" "$app" "$flavor" > "$work_dir/verify.log" 2>&1; then
  cat "$work_dir/verify.log" >&2
  printf 'The archive is not a valid %s build. Nothing was exported or uploaded. See %s\n' "$flavor" "$work_dir/verify.log" >&2
  exit 1
fi

printf 'Exporting...\n'
if ! xcodebuild -exportArchive \
  -archivePath "$archive" \
  -exportPath "$export_dir" \
  -exportOptionsPlist "$work_dir/export.plist" \
  "${auth[@]}" > "$work_dir/export.log" 2>&1; then
  grep -E 'error' "$work_dir/export.log" | head -20 >&2 || true
  printf 'Export failed. See %s\n' "$work_dir/export.log" >&2
  exit 1
fi

# The text is made before the upload so that it is on disk and in the log whatever happens after.
head_commit="$(git rev-parse HEAD)"
whats_new=""
if [[ "$whats_new_enabled" == true ]]; then
  last_commit="$(whats_new_last_commit)"
  if whats_new="$(whats_new_text "$last_commit" "$head_commit")"; then
    if [[ -n "$whats_new" ]]; then
      printf '%s\n' "$whats_new" > "$work_dir/whats-new.txt"
      printf 'What to Test (changes since %s, also in %s):\n%s\n' "$last_commit" "$work_dir/whats-new.txt" "$whats_new"
    else
      # Nothing for testers: keep the titles as they are for a human to look at, and set nothing.
      {
        printf '前回のビルドからの変更（内部向けのみのため What to Test には設定していません）:\n'
        whats_new_titles "$last_commit" "$head_commit" | sed 's/^/- /'
      } > "$work_dir/whats-new.txt" || true
      printf 'Warning: every change since %s is for the app'"'"'s internals, so What to Test is not set. The titles are in %s.\n' "$last_commit" "$work_dir/whats-new.txt" >&2
    fi
  else
    whats_new=""
    printf 'Warning: could not make the What to Test text; the build continues without it.\n' >&2
  fi
fi

ipa="$export_dir/KakeiMatch.ipa"
if [[ "$upload" == false ]]; then
  printf 'Exported %s\n' "$ipa"
  exit 0
fi

printf 'Uploading...\n'
if ! xcrun altool --upload-app -f "$ipa" -t ios \
  --apiKey "$ASC_KEY_ID" --apiIssuer "$ASC_ISSUER_ID" > "$work_dir/upload.log" 2>&1 \
  || ! grep -q 'UPLOAD SUCCEEDED' "$work_dir/upload.log"; then
  grep -E 'ERROR' "$work_dir/upload.log" | head -20 >&2 || true
  printf 'Upload failed. See %s\n' "$work_dir/upload.log" >&2
  exit 1
fi
printf 'Uploaded build %s. App Store Connect processing usually takes 5-15 minutes.\n' "$build_number"

# The build is uploaded for good from here on, so What to Test can only warn, never fail the script.
if [[ -n "$whats_new" ]]; then
  if bundle_id="$(whats_new_bundle_id "$app")" && [[ -n "$bundle_id" ]] \
    && whats_new_publish "$key_path" "$ASC_KEY_ID" "$ASC_ISSUER_ID" "$bundle_id" "$build_number" "$whats_new"; then
    :
  else
    printf 'Warning: What to Test was not set on App Store Connect. Paste it by hand from %s.\n' "$work_dir/whats-new.txt" >&2
  fi
fi
whats_new_record_commit "$head_commit" "$build_number" \
  || printf 'Warning: could not record commit %s in %s; the next What to Test will list too much.\n' "$head_commit" "$(whats_new_state_file)" >&2
