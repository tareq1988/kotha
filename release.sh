#!/bin/bash
# Standardized release — one command cuts a Sparkle auto-update release.
#
#   ./release.sh <version> [release notes]
#   ./release.sh 1.2
#   ./release.sh 1.2 "Fix paste on Sonoma; faster startup"
#
# It bumps the version, builds (Developer ID), notarizes + staples (skip with
# KOTHA_NOTARIZE=0), packages, EdDSA-signs, updates the appcast, commits + tags + pushes, and creates the
# GitHub release with the zip attached.
# See RELEASING.md for details.
set -euo pipefail
cd "$(dirname "$0")"

REPO="tareq1988/kotha"
APP="/Applications/Kotha.app"
DIST="dist"
APPCAST="appcast2.xml"   # appcast.xml is frozen: legacy feed for <= 1.3 (old EdDSA key)
SIGN_TOOL="build/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update"
NOTARIZE="${KOTHA_NOTARIZE:-1}"                          # 0 = skip Apple notarization
NOTARY_PROFILE="${KOTHA_NOTARY_PROFILE:-kotha-notary}"   # xcrun notarytool store-credentials

die() { echo "✗ $1" >&2; exit 1; }

# Build release notes from Conventional Commits since the last tag.
generate_notes() {
    local feats="" fixes="" others="" line type desc
    while IFS= read -r line; do
        type=$(printf '%s' "$line" | sed -E 's/^([a-z]+)(\(.*\))?!?:.*/\1/')
        desc=$(printf '%s' "$line" | sed -E 's/^[a-z]+(\(.*\))?!?: *//')
        case "$type" in
            feat)                 feats="$feats- $desc"$'\n' ;;
            fix)                  fixes="$fixes- $desc"$'\n' ;;
            perf|refactor|revert) others="$others- $desc"$'\n' ;;
        esac
    done < <(git log --pretty=%s "$1")
    [ -n "$feats" ]  && printf '### Features\n%s\n' "$feats"
    [ -n "$fixes" ]  && printf '### Fixes\n%s\n' "$fixes"
    [ -n "$others" ] && printf '### Other\n%s\n' "$others"
    return 0   # a trailing empty section must not fail the function under `set -e`
}

VERSION="${1:-}"
[[ "$VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] \
  || die "Usage: ./release.sh <version> [notes]   e.g. ./release.sh 1.2"
TAG="v$VERSION"

if [ -n "${2:-}" ]; then
    NOTES="$2"
else
    LAST_TAG=$(git describe --tags --abbrev=0 2>/dev/null || true)
    NOTES=$(generate_notes "${LAST_TAG:+$LAST_TAG..}HEAD")
    [ -n "$NOTES" ] || NOTES="Kotha $VERSION."
fi

# ---- pre-flight -------------------------------------------------------------
command -v gh       >/dev/null || die "gh (GitHub CLI) not found."
command -v xcodegen >/dev/null || die "xcodegen not found (brew install xcodegen)."
gh auth status >/dev/null 2>&1 || die "gh not authenticated (gh auth login)."
[ "$(git rev-parse --abbrev-ref HEAD)" = "main" ] || die "Not on the main branch."
git diff --quiet && git diff --cached --quiet || die "Working tree not clean — commit or stash first."
git fetch -q origin main
[ "$(git rev-list --count HEAD..origin/main)" -eq 0 ] || die "Local main is behind origin — pull first."
git rev-parse "$TAG" >/dev/null 2>&1 && die "Tag $TAG already exists."
gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1 && die "Release $TAG already exists."
grep -q ">Kotha $VERSION<" "$APPCAST" && die "$APPCAST already has an entry for $VERSION."
grep -q '"Developer ID Application' <<<"$(security find-identity -v -p codesigning)" \
  || die "No Developer ID Application certificate in the keychain (see RELEASING.md)."
[ "$NOTARIZE" != 1 ] || xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 \
  || die "No notarytool credentials '$NOTARY_PROFILE' — run once:
    xcrun notarytool store-credentials $NOTARY_PROFILE --apple-id <email> --team-id <TEAMID>"

# Revert the version bump if anything fails before we commit, so re-running is clean.
COMMITTED=0
trap '[ "$COMMITTED" -eq 0 ] && git checkout -- project.yml Sources/App/Info.plist "$APPCAST" 2>/dev/null || true' EXIT

# ---- bump versions ----------------------------------------------------------
CUR_BUILD=$(grep -E 'CURRENT_PROJECT_VERSION:' project.yml | grep -oE '[0-9]+' | head -1)
NEXT_BUILD=$((CUR_BUILD + 1))
echo "→ Releasing $VERSION (build $NEXT_BUILD)…"
sed -i '' -E "s/(MARKETING_VERSION: )\"[^\"]*\"/\1\"$VERSION\"/" project.yml
sed -i '' -E "s/(CURRENT_PROJECT_VERSION: )\"[^\"]*\"/\1\"$NEXT_BUILD\"/" project.yml

# ---- build & verify ---------------------------------------------------------
echo "→ Building…"
xcodegen generate >/dev/null
./build.sh >/dev/null
SHORT=$(/usr/libexec/PlistBuddy -c "Print CFBundleShortVersionString" "$APP/Contents/Info.plist")
BUILD=$(/usr/libexec/PlistBuddy -c "Print CFBundleVersion" "$APP/Contents/Info.plist")
[ "$SHORT" = "$VERSION" ]    || die "Built version $SHORT != $VERSION (version keys not wired?)."
[ "$BUILD" = "$NEXT_BUILD" ] || die "Built build $BUILD != $NEXT_BUILD."

SIGNATURE=$(codesign -dv --verbose=2 "$APP" 2>&1)
grep -q "^Authority=Developer ID Application" <<<"$SIGNATURE" \
  || die "$APP is not signed with a Developer ID certificate."

# ---- notarize & staple (opt-in) ---------------------------------------------
mkdir -p "$DIST"; ZIP="$DIST/Kotha-$VERSION.zip"; rm -f "$ZIP"
if [ "$NOTARIZE" = 1 ]; then
    echo "→ Notarizing (first submissions can take a while)…"
    ditto -c -k --keepParent "$APP" "$ZIP"
    RESULT=$(xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait --output-format json)
    STATUS=$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("status",""))' <<<"$RESULT")
    if [ "$STATUS" != "Accepted" ]; then
        ID=$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("id",""))' <<<"$RESULT")
        [ -n "$ID" ] && xcrun notarytool log "$ID" --keychain-profile "$NOTARY_PROFILE" >&2 || true
        die "Notarization failed (status: ${STATUS:-unknown})."
    fi
    xcrun stapler staple -q "$APP"
    spctl --assess --type execute "$APP" || die "Gatekeeper rejected the notarized app."
    rm -f "$ZIP"
fi

# ---- package & sign ---------------------------------------------------------
[ -x "$SIGN_TOOL" ] || die "sign_update not found — run ./build.sh once so SPM fetches Sparkle."
echo "→ Packaging & EdDSA-signing ${ZIP}…"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
SIG=$("$SIGN_TOOL" "$ZIP")   # -> sparkle:edSignature="…" length="…"
URL="https://github.com/$REPO/releases/download/$TAG/Kotha-$VERSION.zip"
DATE=$(LC_ALL=C date "+%a, %d %b %Y %H:%M:%S %z")

ITEM="        <item>
            <title>Kotha $VERSION</title>
            <pubDate>$DATE</pubDate>
            <sparkle:version>$NEXT_BUILD</sparkle:version>
            <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
            <sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>
            <enclosure url=\"$URL\" $SIG type=\"application/octet-stream\"/>
        </item>"
python3 - "$APPCAST" "$ITEM" <<'PY'
import sys
path, item = sys.argv[1], sys.argv[2]
xml = open(path).read()
open(path, "w").write(xml.replace("<!-- ITEMS -->", "<!-- ITEMS -->\n" + item, 1))
PY

# ---- commit, tag, push, release --------------------------------------------
echo "→ Committing, tagging, pushing…"
git add project.yml Sources/App/Info.plist "$APPCAST"
git commit -q -m "chore(release): $VERSION"
COMMITTED=1
git tag -a "$TAG" -m "Kotha $VERSION"
git push -q origin main
git push -q origin "$TAG"

echo "→ Creating GitHub release…"
gh release create "$TAG" "$ZIP" --repo "$REPO" --title "Kotha $VERSION" --notes "$NOTES" --verify-tag \
  || die "Push done, but release upload failed. Finish with:
    gh release create $TAG \"$ZIP\" --title \"Kotha $VERSION\" --notes \"$NOTES\" --verify-tag"

echo "✓ Released $VERSION → https://github.com/$REPO/releases/tag/$TAG"
