#!/usr/bin/env bash
#
# Submit an already-uploaded build for App Store review: wait for Apple to process the build →
# adopt (or create) the platform's editable App Store version → attach the build → fill the
# review prerequisites → submit. API-only (curl + jq + openssl + python3), so it runs on a cheap
# Linux runner as well as locally - the expensive macOS runner is done once `asc` has uploaded.
#
# Usage (environment variables):
#   BUNDLE_ID         the app's bundle identifier (used to look the app up)
#   PLATFORM          macos | ios
#   VERSION           version string, e.g. 1.2.3
#   BUILD_NUMBER      CFBundleVersion of the build to submit (when empty, derived from VERSION as
#                     x*10000 + y*100 + z - the same formula as asc.sh, so both sides agree)
#   RELEASE_NOTES     "What's New". Given → written to every localization. Empty → only empty
#                     localizations get "Bug fixes and improvements." (never on an app's first version)
#   RELEASE           true = really submit; anything else = read-only plan (no writes at all)
#   WAIT_MINUTES      how long to wait for the build to finish processing (default 60)
#   APPLE_API_KEY / APPLE_API_KEY_ID / APPLE_API_ISSUER      ASC API key
#
# The release type is always "release automatically after approval" - deliberately not an input.
#
# There is no reconcile loop behind this script: when it fails, the retry is a human pressing
# "Re-run failed jobs". So every step is idempotent and resumes from whatever a previous, dead
# attempt left behind - a version already submitted is success, an occupied version slot is
# adopted, a draft submission is reused, an already-added item is skipped.
#
# The rules below come from real incidents in extport's Safari adapter (the production path that
# has been submitting to ASC for months); each is tagged where it is enforced:
#   [slot]     ASC has exactly ONE editable version per platform. A leftover from a failed or
#              rejected attempt holds it under an older number, and creating a new version beside
#              it 409s forever. Adopt it by state and rename it, never create around it; never
#              rename downward (a newer editable version is someone's work in progress).
#   [state]    version-level READY_FOR_REVIEW means "prepared, review NOT requested yet". It is
#              an editable state, not "in review".
#   [include]  ASC omits relationships.*.data unless the request passes include=; without it the
#              "already added" check compares against nothing and silently never matches.
#   [409]      "was already added to this reviewSubmission" (409) is the step's success condition.
#   [review]   API-created versions do NOT inherit the previous version's App Review contact
#              info (now required), so it is copied forward. What's New is not inherited either.
#   [catchall] ENTITY_STATE_INVALID / "not in valid state" is ASC's catch-all for EVERY unmet
#              review prerequisite and never names the field. Only the ASC web UI's
#              "Add for Review" preflight lists the actual blockers.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
# Only for decode_base64 (one copy of the padding-repair logic); sourcing defines functions and
# runs nothing, and none of the macOS-only keychain code is touched here.
# shellcheck source=./signing-setup.sh
. "$SCRIPT_DIR/signing-setup.sh"

BUNDLE_ID="${BUNDLE_ID:?BUNDLE_ID is required}"
PLATFORM="${PLATFORM:?PLATFORM is required (macos | ios)}"
VERSION="${VERSION:?VERSION is required}"
RELEASE="${RELEASE:-false}"
RELEASE_NOTES="${RELEASE_NOTES:-}"
WAIT_MINUTES="${WAIT_MINUTES:-60}"
: "${APPLE_API_KEY:?APPLE_API_KEY is required}"
: "${APPLE_API_KEY_ID:?APPLE_API_KEY_ID is required}"
: "${APPLE_API_ISSUER:?APPLE_API_ISSUER is required}"

DEFAULT_WHATS_NEW='Bug fixes and improvements.'
API=https://api.appstoreconnect.apple.com

case "$PLATFORM" in
  macos) ASC_PLATFORM=MAC_OS ;;
  ios) ASC_PLATFORM=IOS ;;
  *) fail "PLATFORM must be macos or ios, got '${PLATFORM}'" ;;
esac

if [ -z "${BUILD_NUMBER:-}" ]; then
  IFS='.' read -r major minor patch <<<"$VERSION"
  BUILD_NUMBER=$((major * 10000 + minor * 100 + patch))
  echo "::notice title=CFBundleVersion::derived ${BUILD_NUMBER} from VERSION=${VERSION}"
fi

DRY=true
[ "$RELEASE" = true ] && DRY=false

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

KEY="$WORK/key.p8"
decode_base64 "$APPLE_API_KEY" >"$KEY"
openssl pkey -in "$KEY" -noout 2>/dev/null \
  || fail "APPLE_API_KEY did not decode to a valid PKCS#8 private key. Store the base64 of the .p8 file, or the PEM text itself."

# ---- JWT (ES256) -----------------------------------------------------------
# A fresh token per request: tokens live at most 20 minutes and the build wait alone can exceed
# that; signing is a millisecond. openssl emits a DER signature, JOSE wants raw r||s (64 bytes).
b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
jwt() {
  local now header payload input
  now="$(date +%s)"
  header="$(printf '{"alg":"ES256","kid":"%s","typ":"JWT"}' "$APPLE_API_KEY_ID" | b64url)"
  payload="$(printf '{"iss":"%s","iat":%d,"exp":%d,"aud":"appstoreconnect-v1"}' "$APPLE_API_ISSUER" "$now" "$((now + 600))" | b64url)"
  input="${header}.${payload}"
  printf '%s' "$input" | openssl dgst -sha256 -sign "$KEY" -binary >"$WORK/sig.der"
  printf '%s.%s' "$input" "$(python3 -I -c '
import sys
d = open(sys.argv[1], "rb").read()
# SEQUENCE { INTEGER r, INTEGER s }; short-form lengths (always true for P-256)
assert d[0] == 0x30
i = 2
out = b""
for _ in range(2):
    assert d[i] == 0x02
    n = d[i + 1]
    v = d[i + 2 : i + 2 + n].lstrip(b"\x00")
    out += v.rjust(32, b"\x00")
    i += 2 + n
sys.stdout.buffer.write(out)
' "$WORK/sig.der" | b64url)"
}

# ---- HTTP ------------------------------------------------------------------
# api METHOD PATH [JSON]  →  $STATUS, and the body in $WORK/body (also echoed by `body`).
# 5xx/429 are retried with backoff - ASC has "500 storms", and a storm is not a verdict.
STATUS=
api() {
  local method="$1" path="$2" data="${3:-}" attempt=1 args
  while :; do
    args=(-sS -o "$WORK/body" -w '%{http_code}' -X "$method" -H "Authorization: Bearer $(jwt)")
    if [ -n "$data" ]; then
      args+=(-H 'Content-Type: application/json' --data-binary "$data")
    fi
    STATUS="$(curl "${args[@]}" "${API}${path}" || echo 000)"
    case "$STATUS" in
      000 | 429 | 5??)
        if [ "$attempt" -ge 5 ]; then return 0; fi
        echo "  ${method} ${path} → ${STATUS}, retrying (${attempt}/4)" >&2
        sleep $((attempt * 5))
        attempt=$((attempt + 1))
        ;;
      *) return 0 ;;
    esac
  done
}
body() { cat "$WORK/body"; }
ok() { [ "${STATUS:0:1}" = 2 ]; }

# Print ASC's errors readably, with the [catchall] hint when it applies, then exit. Everything
# goes to stderr: this also runs inside $(...) (find_build), where stdout is captured.
api_fail() {
  local step="$1" details
  details="$(jq -r '.errors[]? | "  \(.status) \(.code): \(.title) - \(.detail)"' "$WORK/body" 2>/dev/null || true)"
  [ -n "$details" ] || details="  $(head -c 2000 "$WORK/body")"
  echo "$details" >&2
  summary_head
  summary "❌ **Failed** at \`${step}\` (HTTP ${STATUS}):"
  summary ""
  summary "\`\`\`"
  summary "$details"
  summary "\`\`\`"
  if grep -qE 'ENTITY_STATE_INVALID|not in valid state' "$WORK/body"; then
    echo "::error title=${step} (HTTP ${STATUS})::ASC rejected it with its catch-all 'not in valid state' - some review prerequisite is unmet and the API won't say which (age rating questions, an unaccepted agreement, App Review contact info, screenshots, ...). Open the version in App Store Connect and click 'Add for Review': its preflight names the actual blockers. Then re-run this job." >&2
  else
    echo "::error title=${step} (HTTP ${STATUS})::$(printf '%s' "$details" | head -1)" >&2
  fi
  exit 1
}
must() { api "$@"; ok || api_fail "$1 $2"; }

plan() { echo "  [plan] $*"; }

# One line in the job's summary page (GitHub Actions only; a no-op locally). Every way this script
# ends - submitted, skipped, rehearsed, failed - leaves one, so the outcome is visible without
# opening the log.
summary() {
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf '%s\n' "$*" >>"$GITHUB_STEP_SUMMARY"
  fi
}
summary_head() {
  summary "### App Store review · ${PLATFORM} ${VERSION} (build ${BUILD_NUMBER})"
  summary ""
}
# signing-setup.sh's fail, plus a summary line (build timeout, missing compliance, ...)
fail() {
  echo "::error::$*" >&2
  summary_head
  summary "❌ **Failed** — $*"
  exit 1
}

echo "submit: ${BUNDLE_ID} ${PLATFORM} ${VERSION} (build ${BUILD_NUMBER}), $([ "$DRY" = true ] && echo 'READ-ONLY rehearsal' || echo 'RELEASE')"

# ---- 1. the app ------------------------------------------------------------
must GET "/v1/apps?filter%5BbundleId%5D=${BUNDLE_ID}&fields%5Bapps%5D=bundleId,name&limit=50"
# filter[bundleId] is not guaranteed to be exact-match only; pick the exact one
APP_ID="$(jq -r --arg b "$BUNDLE_ID" '[.data[] | select(.attributes.bundleId == $b)][0].id // empty' "$WORK/body")"
[ -n "$APP_ID" ] || fail "no app with bundle id ${BUNDLE_ID} in App Store Connect (or the API key cannot see it)"
echo "app: $(jq -r --arg b "$BUNDLE_ID" '[.data[] | select(.attributes.bundleId == $b)][0].attributes.name' "$WORK/body") (${APP_ID})"

# ---- 2. skip: already done, or something else is under review --------------
# (a) This version already went through: a re-run after a successful submit must be a success,
#     not a "create version" 409.
DONE_STATES=' WAITING_FOR_REVIEW IN_REVIEW WAITING_FOR_EXPORT_COMPLIANCE ACCEPTED PENDING_APPLE_RELEASE PENDING_DEVELOPER_RELEASE PROCESSING_FOR_DISTRIBUTION READY_FOR_DISTRIBUTION REPLACED_WITH_NEW_VERSION '
must GET "/v1/apps/${APP_ID}/appStoreVersions?filter%5Bplatform%5D=${ASC_PLATFORM}&filter%5BversionString%5D=${VERSION}&fields%5BappStoreVersions%5D=versionString,appVersionState&limit=5"
for state in $(jq -r '.data[].attributes.appVersionState' "$WORK/body"); do
  if [[ "$DONE_STATES" == *" $state "* ]]; then
    echo "::notice title=Already submitted::${PLATFORM} ${VERSION} is ${state} in App Store Connect - nothing to do."
    summary_head
    summary "⏭️ **Skipped** — ${VERSION} is already \`${state}\` in App Store Connect; nothing to do."
    exit 0
  fi
done

# (b) Another version is in review (or approved and on its way out). A platform has one version
#     in flight; this one can't be submitted until that finishes. Not an error - the job stays
#     green and says so; ship the next version (or re-run this job) once that review is over.
IN_FLIGHT_STATES=WAITING_FOR_REVIEW,IN_REVIEW,WAITING_FOR_EXPORT_COMPLIANCE,ACCEPTED,PENDING_APPLE_RELEASE,PENDING_DEVELOPER_RELEASE,PROCESSING_FOR_DISTRIBUTION
must GET "/v1/apps/${APP_ID}/appStoreVersions?filter%5Bplatform%5D=${ASC_PLATFORM}&filter%5BappVersionState%5D=${IN_FLIGHT_STATES}&fields%5BappStoreVersions%5D=versionString,appVersionState&limit=5"
IN_FLIGHT="$(jq -r '.data[0] // empty | "\(.attributes.versionString) (\(.attributes.appVersionState))"' "$WORK/body")"
if [ -n "$IN_FLIGHT" ]; then
  echo "::warning title=Submission skipped::${PLATFORM} ${IN_FLIGHT} is already under review in App Store Connect, so ${VERSION} was not submitted. Re-run this job once that review is over."
  summary_head
  summary "⏭️ **Skipped** — ${IN_FLIGHT} is already under review, so ${VERSION} was **not** submitted."
  summary "Re-run this job once that review is over (or let the next release pick it up)."
  exit 0
fi

# ---- 3. the build ----------------------------------------------------------
# Looked up by the exact build number - not "latest build of this version", which can pick up a
# stale upload of the same version.
find_build() {
  must GET "/v1/builds?filter%5Bapp%5D=${APP_ID}&filter%5Bversion%5D=${BUILD_NUMBER}&filter%5BpreReleaseVersion.version%5D=${VERSION}&filter%5BpreReleaseVersion.platform%5D=${ASC_PLATFORM}&fields%5Bbuilds%5D=version,processingState,usesNonExemptEncryption,expired&limit=5"
  jq -c '.data[0] // empty' "$WORK/body"
}

BUILD="$(find_build)"
if [ "$DRY" = true ]; then
  if [ -z "$BUILD" ]; then
    plan "build ${BUILD_NUMBER} is not in App Store Connect yet (expected in a rehearsal: asc did not upload). A release would wait up to ${WAIT_MINUTES} minutes for it."
  else
    plan "build ${BUILD_NUMBER} found, processingState=$(jq -r '.attributes.processingState' <<<"$BUILD")"
  fi
else
  deadline=$(($(date +%s) + WAIT_MINUTES * 60))
  while :; do
    state="$(jq -r '.attributes.processingState // empty' <<<"$BUILD")"
    case "$state" in
      VALID) break ;;
      FAILED | INVALID) fail "build ${BUILD_NUMBER} finished processing as ${state} - check the email Apple sent about it" ;;
    esac
    [ "$(date +%s)" -lt "$deadline" ] \
      || fail "build ${BUILD_NUMBER} still not processed after ${WAIT_MINUTES} minutes (state: ${state:-not visible yet}). Re-run this job later; it picks up where it left off."
    echo "  build ${BUILD_NUMBER}: ${state:-not visible yet}, waiting..."
    sleep 30
    BUILD="$(find_build)"
  done
fi

if [ -n "$BUILD" ]; then
  BUILD_ID="$(jq -r '.id' <<<"$BUILD")"
  [ "$(jq -r '.attributes.expired' <<<"$BUILD")" != true ] || fail "build ${BUILD_NUMBER} has expired in App Store Connect"
  # Export compliance: without ITSAppUsesNonExemptEncryption in Info.plist the build sits at
  # "Missing Compliance" and cannot be submitted. asc.sh already refuses to build without it;
  # this catches builds that were uploaded some other way.
  case "$(jq -r '.attributes.usesNonExemptEncryption' <<<"$BUILD")" in
    false) ;;
    true) echo "::warning title=Export compliance::build ${BUILD_NUMBER} declares non-exempt encryption - App Store Connect needs approved compliance documentation for it, or the submit will be refused." ;;
    *) fail "build ${BUILD_NUMBER} has no export compliance answer (Missing Compliance). Add ITSAppUsesNonExemptEncryption to Info.plist (false for HTTPS-only apps) and ship a new build, or answer it in App Store Connect → TestFlight." ;;
  esac
  echo "build: ${BUILD_NUMBER} (${BUILD_ID}), export compliance ok"
else
  BUILD_ID=
fi

# ---- 4. the version slot [slot] [state] ------------------------------------
EDITABLE_STATES=PREPARE_FOR_SUBMISSION,READY_FOR_REVIEW,REJECTED,METADATA_REJECTED,DEVELOPER_REJECTED,INVALID_BINARY
must GET "/v1/apps/${APP_ID}/appStoreVersions?filter%5Bplatform%5D=${ASC_PLATFORM}&filter%5BappVersionState%5D=${EDITABLE_STATES}&fields%5BappStoreVersions%5D=versionString,appVersionState,releaseType&limit=5"
[ "$(jq '.data | length' "$WORK/body")" -le 1 ] \
  || echo "::warning::more than one editable ${PLATFORM} version: $(jq -r '[.data[].attributes.versionString] | join(", ")' "$WORK/body") - adopting the first"
SLOT_ID="$(jq -r '.data[0].id // empty' "$WORK/body")"
SLOT_VERSION="$(jq -r '.data[0].attributes.versionString // empty' "$WORK/body")"
SLOT_STATE="$(jq -r '.data[0].attributes.appVersionState // empty' "$WORK/body")"

version_attrs="$(jq -nc --arg v "$VERSION" '{versionString: $v, releaseType: "AFTER_APPROVAL"}')"
if [ -n "$SLOT_ID" ]; then
  if [ "$SLOT_VERSION" != "$VERSION" ]; then
    newest="$(printf '%s\n%s\n' "$SLOT_VERSION" "$VERSION" | sort -V | tail -1)"
    [ "$newest" = "$VERSION" ] \
      || fail "App Store Connect already has an editable ${PLATFORM} version ${SLOT_VERSION} (${SLOT_STATE}), newer than ${VERSION}. Not renaming it downward - resolve it in App Store Connect."
    echo "version slot: adopting ${SLOT_VERSION} (${SLOT_STATE}) → renaming to ${VERSION}"
  else
    echo "version slot: ${VERSION} already exists (${SLOT_STATE}), reusing it"
  fi
  if [ "$DRY" = true ]; then
    plan "PATCH version ${SLOT_ID}: versionString=${VERSION}, releaseType=AFTER_APPROVAL"
  else
    must PATCH "/v1/appStoreVersions/${SLOT_ID}" "$(jq -nc --arg id "$SLOT_ID" --argjson a "$version_attrs" '{data: {type: "appStoreVersions", id: $id, attributes: $a}}')"
  fi
  VERSION_ID="$SLOT_ID"
else
  echo "version slot: empty, creating ${VERSION}"
  if [ "$DRY" = true ]; then
    plan "POST appStoreVersions: ${ASC_PLATFORM} ${VERSION}, releaseType=AFTER_APPROVAL"
    VERSION_ID=
  else
    must POST /v1/appStoreVersions "$(jq -nc --arg app "$APP_ID" --arg p "$ASC_PLATFORM" --argjson a "$version_attrs" \
      '{data: {type: "appStoreVersions", attributes: ($a + {platform: $p}), relationships: {app: {data: {type: "apps", id: $app}}}}}')"
    VERSION_ID="$(jq -r '.data.id' "$WORK/body")"
  fi
fi

# ---- 5. attach the build ---------------------------------------------------
if [ "$DRY" = true ]; then
  plan "attach build ${BUILD_NUMBER} to the version"
else
  must PATCH "/v1/appStoreVersions/${VERSION_ID}/relationships/build" "$(jq -nc --arg id "$BUILD_ID" '{data: {type: "builds", id: $id}}')"
  echo "build ${BUILD_NUMBER} attached"
fi

# ---- 6. App Review contact info [review] -----------------------------------
# Every version of the platform with its review detail [include]; the first other version whose
# contact info is filled is the one to copy from. Also tells us whether this is the app's first
# version on this platform (no What's New allowed then).
must GET "/v1/apps/${APP_ID}/appStoreVersions?filter%5Bplatform%5D=${ASC_PLATFORM}&include=appStoreReviewDetail&fields%5BappStoreVersions%5D=versionString,appVersionState,appStoreReviewDetail&limit=50"
cp "$WORK/body" "$WORK/versions.json"
OTHER_VERSIONS="$(jq --arg id "$VERSION_ID" '[.data[] | select(.id != $id)] | length' "$WORK/versions.json")"

REVIEW_FIELDS='["contactFirstName","contactLastName","contactPhone","contactEmail","demoAccountName","demoAccountPassword","demoAccountRequired","notes"]'
detail_of() { # version id → its review detail resource (or empty)
  jq -c --arg id "$1" '
    ([.data[] | select(.id == $id)][0].relationships.appStoreReviewDetail.data.id // null) as $rid
    | if $rid == null then empty else ([.included[]? | select(.type == "appStoreReviewDetails" and .id == $rid)][0] // empty) end
  ' "$WORK/versions.json"
}
has_contact() { jq -e '.attributes | (.contactEmail // "") != "" and (.contactPhone // "") != ""' >/dev/null 2>&1; }

CURRENT_DETAIL=
[ -z "$VERSION_ID" ] || CURRENT_DETAIL="$(detail_of "$VERSION_ID")"
if [ -n "$CURRENT_DETAIL" ] && has_contact <<<"$CURRENT_DETAIL"; then
  echo "App Review contact info: present"
else
  SOURCE_DETAIL="$(jq -c --arg id "$VERSION_ID" '
    . as $root
    | [.data[] | select(.id != $id) | .relationships.appStoreReviewDetail.data.id // empty
       | . as $rid | $root.included[]? | select(.type == "appStoreReviewDetails" and .id == $rid)
       | select((.attributes.contactEmail // "") != "" and (.attributes.contactPhone // "") != "")][0] // empty
  ' "$WORK/versions.json")"
  if [ -z "$SOURCE_DETAIL" ]; then
    echo "::warning title=App Review contact info::no earlier ${PLATFORM} version has App Review contact info to copy - if the submit fails, fill it in App Store Connect (App Review Information) and re-run."
  else
    attrs="$(jq -c --argjson f "$REVIEW_FIELDS" '.attributes | with_entries(select(.key as $k | $f | index($k)))' <<<"$SOURCE_DETAIL")"
    echo "App Review contact info: copying from an earlier version ($(jq -r '.contactEmail' <<<"$attrs"))"
    if [ "$DRY" = true ]; then
      plan "$([ -n "$CURRENT_DETAIL" ] && echo PATCH || echo POST) appStoreReviewDetails with the copied contact info"
    elif [ -n "$CURRENT_DETAIL" ]; then
      rid="$(jq -r '.id' <<<"$CURRENT_DETAIL")"
      must PATCH "/v1/appStoreReviewDetails/${rid}" "$(jq -nc --arg id "$rid" --argjson a "$attrs" '{data: {type: "appStoreReviewDetails", id: $id, attributes: $a}}')"
    else
      must POST /v1/appStoreReviewDetails "$(jq -nc --arg v "$VERSION_ID" --argjson a "$attrs" \
        '{data: {type: "appStoreReviewDetails", attributes: $a, relationships: {appStoreVersion: {data: {type: "appStoreVersions", id: $v}}}}}')"
    fi
  fi
fi

# ---- 7. What's New [review] ------------------------------------------------
if [ "$OTHER_VERSIONS" -eq 0 ]; then
  echo "What's New: skipped (first ${PLATFORM} version of the app - Apple doesn't allow it)"
elif [ -z "$VERSION_ID" ]; then
  plan "set What's New on the new version's localizations to: ${RELEASE_NOTES:-$DEFAULT_WHATS_NEW}"
else
  must GET "/v1/appStoreVersions/${VERSION_ID}/appStoreVersionLocalizations?fields%5BappStoreVersionLocalizations%5D=locale,whatsNew&limit=50"
  cp "$WORK/body" "$WORK/locs.json"
  while IFS=$'\t' read -r lid locale current; do
    if [ -n "$RELEASE_NOTES" ]; then
      [ "$current" != "$RELEASE_NOTES" ] || continue
      text="$RELEASE_NOTES"
    else
      # no notes given: only fill what is empty; text someone wrote by hand in ASC wins
      [ -z "$current" ] || continue
      text="$DEFAULT_WHATS_NEW"
    fi
    if [ "$DRY" = true ]; then
      plan "What's New [${locale}]: ${text}"
    else
      must PATCH "/v1/appStoreVersionLocalizations/${lid}" "$(jq -nc --arg id "$lid" --arg t "$text" '{data: {type: "appStoreVersionLocalizations", id: $id, attributes: {whatsNew: $t}}}')"
      echo "What's New [${locale}] set"
    fi
  done < <(jq -r '.data[] | [.id, .attributes.locale, ((.attributes.whatsNew // "") | gsub("[\t\n]"; " "))] | @tsv' "$WORK/locs.json")
fi

# ---- 8. review submission + item [include] [409] ---------------------------
# Draft submissions are not unique per platform in practice (two failed attempts left two), so
# prefer the draft that already holds our version, then any draft.
must GET "/v1/reviewSubmissions?filter%5Bapp%5D=${APP_ID}&filter%5Bplatform%5D=${ASC_PLATFORM}&filter%5Bstate%5D=READY_FOR_REVIEW&limit=10"
SUBMISSION_ID=
DRAFTS="$(jq -r '.data[].id' "$WORK/body")"
for sid in $DRAFTS; do
  must GET "/v1/reviewSubmissions/${sid}/items?include=appStoreVersion&limit=50"
  if [ -n "$VERSION_ID" ] && jq -e --arg v "$VERSION_ID" 'any(.data[]; .relationships.appStoreVersion.data.id == $v)' "$WORK/body" >/dev/null; then
    SUBMISSION_ID="$sid"
    ITEM_PRESENT=true
    break
  fi
done
if [ -z "$SUBMISSION_ID" ]; then
  ITEM_PRESENT=false
  SUBMISSION_ID="$(printf '%s\n' "$DRAFTS" | head -1)"
fi

if [ "$DRY" = true ]; then
  if [ -n "$SUBMISSION_ID" ]; then
    plan "reuse draft review submission ${SUBMISSION_ID}$([ "$ITEM_PRESENT" = true ] && echo ' (version already added)')"
  else
    plan "create a review submission for ${ASC_PLATFORM}"
  fi
  plan "add the version as an item, then submit for review"
  echo "::notice title=Rehearsal (nothing submitted)::RELEASE != true; the plan above is what a release would do."
  summary_head
  summary "🧪 **Rehearsal** — nothing written; see the job log for the plan."
  exit 0
fi

if [ -z "$SUBMISSION_ID" ]; then
  must POST /v1/reviewSubmissions "$(jq -nc --arg app "$APP_ID" --arg p "$ASC_PLATFORM" \
    '{data: {type: "reviewSubmissions", attributes: {platform: $p}, relationships: {app: {data: {type: "apps", id: $app}}}}}')"
  SUBMISSION_ID="$(jq -r '.data.id' "$WORK/body")"
  echo "review submission created (${SUBMISSION_ID})"
else
  echo "review submission: reusing draft ${SUBMISSION_ID}"
fi

if [ "$ITEM_PRESENT" != true ]; then
  api POST /v1/reviewSubmissionItems "$(jq -nc --arg s "$SUBMISSION_ID" --arg v "$VERSION_ID" \
    '{data: {type: "reviewSubmissionItems", relationships: {reviewSubmission: {data: {type: "reviewSubmissions", id: $s}}, appStoreVersion: {data: {type: "appStoreVersions", id: $v}}}}}')"
  if ! ok && ! { [ "$STATUS" = 409 ] && grep -q 'already added' "$WORK/body"; }; then
    api_fail "add version to review submission"
  fi
  echo "version added to the submission"
fi

# ---- 9. submit -------------------------------------------------------------
must PATCH "/v1/reviewSubmissions/${SUBMISSION_ID}" "$(jq -nc --arg id "$SUBMISSION_ID" '{data: {type: "reviewSubmissions", id: $id, attributes: {submitted: true}}}')"
echo "::notice title=Submitted for review::${PLATFORM} ${VERSION} (build ${BUILD_NUMBER}); releases automatically once approved."
summary_head
summary "✅ **Submitted for review** — releases automatically once approved."
