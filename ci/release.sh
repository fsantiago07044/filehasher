#!/usr/bin/env bash
#
# ci/release.sh: runs in the `release` job on the Linux signer.
#
# Creates the Gitea release for ${CI_COMMIT_TAG}, with notes taken from
# CHANGELOG.md, and attaches the six signed files. It then downloads each one
# back and compares hashes. Safe to re-run: an existing release is reused and a
# file of the same name is replaced.
#
# Inputs:
#   VERSION            - e.g. 0.1.2 (output of the build job)
#   CI_COMMIT_TAG      - e.g. v0.1.2 (this job only runs for release tags)
#   SIGNED_DIR         - where sign.sh and sign-msi.sh left the signed files
#   RELEASE_TOKEN      - the job's GITEA_TOKEN, contents: write
#   GITHUB_API_URL     - set by the runner, the Gitea API base
#   GITHUB_SERVER_URL  - set by the runner
#   GITHUB_REPOSITORY  - set by the runner, owner/name

set -euo pipefail

require() {
  local name="$1"
  if [[ -z "${!name:-}" ]]; then
    echo "ci/release.sh: required variable $name is not set" >&2
    exit 1
  fi
}

require VERSION
require CI_COMMIT_TAG
require SIGNED_DIR
require RELEASE_TOKEN
require GITHUB_API_URL
require GITHUB_SERVER_URL
require GITHUB_REPOSITORY

FILES=()
for ext in zip exe msi; do
  FILES+=("FileHasher-${VERSION}.${ext}" "FileHasher-${VERSION}.${ext}.sha256")
done
for f in "${FILES[@]}"; do
  [[ -f "${SIGNED_DIR}/${f}" ]] || { echo "Missing release input: ${SIGNED_DIR}/${f}" >&2; exit 1; }
done

API="${GITHUB_API_URL}/repos/${GITHUB_REPOSITORY}/releases"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
chmod 700 "$WORK"
# The token goes to curl through a file so it never appears in `ps` output.
printf 'header = "Authorization: token %s"\n' "$RELEASE_TOKEN" > "$WORK/auth"
api() { curl --config "$WORK/auth" --silent --show-error "$@"; }

# Extract the [VERSION] section from CHANGELOG.md.
awk -v ver="$VERSION" '
  $0 ~ "^## \\["ver"\\]" { found=1; print; next }
  found && /^## \[/      { exit }
  found                  { print }
' CHANGELOG.md > "$WORK/notes"
if [[ ! -s "$WORK/notes" ]]; then
  echo "No CHANGELOG.md section found for [$VERSION]; using a generic description."
  printf 'Release **%s**.\n\nSee [CHANGELOG.md](%s/%s/src/tag/%s/CHANGELOG.md) for details.\n' \
         "$VERSION" "$GITHUB_SERVER_URL" "$GITHUB_REPOSITORY" "$CI_COMMIT_TAG" > "$WORK/notes"
fi

code=$(api -o "$WORK/release.json" -w '%{http_code}' "${API}/tags/${CI_COMMIT_TAG}")
case "$code" in
  200) echo "Release ${CI_COMMIT_TAG} already exists; refreshing its files." ;;
  404)
    jq -n --arg tag "$CI_COMMIT_TAG" --arg name "FileHasher ${CI_COMMIT_TAG}" --rawfile body "$WORK/notes" \
       '{tag_name: $tag, name: $name, body: $body, draft: false, prerelease: false}' > "$WORK/new.json"
    api --fail -H 'Content-Type: application/json' --data-binary "@$WORK/new.json" -o "$WORK/release.json" "$API"
    ;;
  *) echo "Looking up release ${CI_COMMIT_TAG} failed (http ${code})." >&2; exit 1 ;;
esac
ID=$(jq -er .id "$WORK/release.json")

for f in "${FILES[@]}"; do
  for old in $(jq -r --arg n "$f" '.assets[]? | select(.name == $n) | .id' "$WORK/release.json"); do
    api --fail -X DELETE "${API}/${ID}/assets/${old}"
  done
  echo "Uploading ${f}"
  url=$(api --fail -F "attachment=@${SIGNED_DIR}/${f}" "${API}/${ID}/assets?name=${f}" | jq -er .browser_download_url)
  want=$(sha256sum < "${SIGNED_DIR}/${f}")
  got=$(api --fail --location "$url" | sha256sum)
  [[ "$want" == "$got" ]] || { echo "VERIFY FAILED for ${f}: the served file differs from the signed one." >&2; exit 1; }
done

echo "Release ${CI_COMMIT_TAG} published with ${#FILES[@]} verified files."
