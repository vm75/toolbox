#!/usr/bin/env bash
# Publish a versioned tag on a freshly dated commit with the build's exact tree.
set -Eeuo pipefail
unset CDPATH
mode="${1:-publish}"
case "$mode" in
  publish|--check|--cleanup) ;;
  *) exit 2 ;;
esac
: "${GITHUB_REPOSITORY:?}" "${GITHUB_SHA:?}" "${GITHUB_RUN_ID:?}" "${GITHUB_RUN_ATTEMPT:?}" "${RUNNER_TEMP:?}"
: "${SELECTED_TOOL:?}" "${SELECTED_TARGET:?}" "${SOURCE_BRANCH:?}"
tool="$SELECTED_TOOL" target="$SELECTED_TARGET"
[[ "$tool" =~ ^[a-z0-9-]+$ && "$target" =~ ^[a-z0-9-]+$ ]] || exit 2
api="repos/$GITHUB_REPOSITORY"
[[ "$SOURCE_BRANCH" == "toolbox-builds/r$GITHUB_RUN_ID-a"* ]] || exit 2
reserved_commit="$(gh api "$api/git/ref/heads/$SOURCE_BRANCH" --jq .object.sha)"
source_tree="$(gh api "$api/git/commits/$GITHUB_SHA" --jq .tree.sha)"
[[ "$source_tree" =~ ^[0-9a-f]{40}$ ]] || { echo "Missing build commit tree" >&2; exit 1; }
is_release_commit() {
  gh api "$api/git/commits/$1" | jq -e --arg source "$GITHUB_SHA" --arg tree "$source_tree" \
    '.tree.sha == $tree and [.parents[].sha] == [$source]' >/dev/null
}
release_commit=""
if [[ "$reserved_commit" != "$GITHUB_SHA" ]]; then
  # A release-only rerun can resume after the temporary branch was advanced.
  is_release_commit "$reserved_commit" || { echo "Source reservation has unexpected commit" >&2; exit 1; }
  release_commit="$reserved_commit"
fi
cleanup() {
  # Keep the source anchor on failure so a release-only rerun can recover.
  gh api --method DELETE "$api/git/refs/heads/$SOURCE_BRANCH" --silent ||
    echo "::warning::Could not remove temporary source branch $SOURCE_BRANCH" >&2
}
if [[ "$mode" == --cleanup ]]; then
  cleanup
  exit 0
fi
info=dist/build-info.txt
grep -Fxq "tool $tool" "$info"
grep -Fxq "target $target" "$info"
mapfile -t versions < <(sed -n 's/^release_version //p' "$info")
(( ${#versions[@]} == 1 )) || { echo "Missing or ambiguous release version" >&2; exit 1; }
version="${versions[0]}"
[[ "$version" =~ ^[A-Za-z0-9._+-]+$ ]] || exit 1
platform="${target%-*}" arch="${target##*-}"
base="toolbox-$tool-$platform-${version}_$arch"
git check-ref-format "refs/tags/$base"
# Match published versions across old -rN tags and Entware package revisions.
# Keep the version literal, including any snapshot commit or prerelease suffix.
upstream="$version"
suffix="^${arch}(-r[0-9]+)?$"
if [[ "$platform" == entware ]]; then
  [[ "$version" =~ ^(.+)-[0-9]+$ ]] || { echo "Missing IPK revision" >&2; exit 1; }
  upstream="${BASH_REMATCH[1]}"
  suffix="^[0-9]+_${arch}(-r[0-9]+)?$"
  prefix="toolbox-$tool-$platform-$upstream-"
else
  prefix="toolbox-$tool-$platform-${upstream}_"
fi
published="$(gh api --paginate "$api/releases?per_page=100" |
  jq -r '.[] | select(.draft == false) | .tag_name')"
while IFS= read -r existing; do
  [[ "$existing" == "$prefix"* && "${existing#"$prefix"}" =~ $suffix ]] || continue
  echo "Skipping publication of $tool $upstream for $target (already released as $existing)"
  if [[ "$mode" == --check ]]; then
    echo 'result=existing-release-verified' >> "$GITHUB_OUTPUT"
  else
    cleanup
  fi
  exit 0
done <<< "$published"
[[ "$mode" != --check ]] || exit 0

# Source/patch/dependency identity, including the exact toolbox recipe commit.
# Ignore how an identical upstream commit was selected (branch vs tag).
identity="$(
  {
    printf 'toolbox_commit %s\n' "$GITHUB_SHA"
    grep -v ' source_ref ' "$info"
    if [[ "$tool" == nginx ]]; then
      grep -E '^(nginx_source_sha256|entware_commit|entware_packages_commit)=' dist/nginx/build-info.txt
    fi
  } | sha256sum | cut -d' ' -f1
)"
marker="Build identity: $identity"
# Distinguish missing refs/releases from authentication or service failures.
lookup() {
  local output
  if output="$(gh api "$1" 2>"$RUNNER_TEMP/toolbox-api-error")"; then
    printf '%s\n' "$output"
  elif grep -Fq 'HTTP 404' "$RUNNER_TEMP/toolbox-api-error"; then
    return 1
  else
    cat "$RUNNER_TEMP/toolbox-api-error" >&2
    return 2
  fi
}
# Validate deliverables before creating a public tag. Flat release asset names.
case "$target:$tool" in
  entware-aarch64:*|entware-armv7:*)
    mapfile -d '' -t assets < <(find dist -type f -name '*.ipk' -print0 | sort -z)
    (( ${#assets[@]} > 0 )) || { echo "No IPKs found" >&2; exit 1; }
    if [[ "$tool" == nginx ]]; then
      cp dist/nginx/build-info.txt "$RUNNER_TEMP/nginx-build-info.txt"
      assets+=("$RUNNER_TEMP/nginx-build-info.txt")
    fi
    assets+=("$info")
    ;;
  android-arm64:cryptomator|android-arm64:librera)
    mapfile -d '' -t assets < <(find dist -type f -name '*.apk' -print0 | sort -z)
    (( ${#assets[@]} > 0 )) || { echo "No APKs found" >&2; exit 1; }
    assets+=("$info")
    ;;
  *) assets=() ;;
esac
if (( ${#assets[@]} )); then
  for asset in "${assets[@]}"; do
    (cd "$(dirname "$asset")" && sha256sum -- "$(basename "$asset")")
  done > "$RUNNER_TEMP/SHA256SUMS"
  assets+=("$RUNNER_TEMP/SHA256SUMS")
fi
# Atomic ref creation prevents overwrites even when two builds finish together.
# A tag without a complete matching release is left intact and not reused.
for ((revision=1; revision<=1000; revision++)); do
  tag="$base"
  (( revision == 1 )) || tag="$base-r$revision"
  if lookup "$api/git/ref/tags/$tag" >/dev/null; then
    continue
  else
    [[ $? == 1 ]] || exit 1
  fi
  if [[ -z "$release_commit" ]]; then
    release_commit="$(gh api --method POST "$api/git/commits" \
      -f "message=Publish $base (run $GITHUB_RUN_ID, attempt $GITHUB_RUN_ATTEMPT)" \
      -f "tree=$source_tree" -F "parents[]=$GITHUB_SHA" --jq .sha)"
    [[ "$release_commit" =~ ^[0-9a-f]{40}$ ]] || { echo "Missing release commit SHA" >&2; exit 1; }
    # Keep the release commit at a branch tip while the workflow token tags it.
    gh api --method PATCH "$api/git/refs/heads/$SOURCE_BRANCH" -f "sha=$release_commit" --silent
  fi
  if gh api --method POST "$api/git/refs" -f "ref=refs/tags/$tag" -f "sha=$release_commit" --silent; then
    break
  fi
  # A competing build may have just claimed this name. Never force-update.
  if lookup "$api/git/ref/tags/$tag" >/dev/null; then continue; fi
  echo "Unable to create release tag $tag at $release_commit" >&2
  exit 1
done
(( revision <= 1000 )) || { echo "No free release revision" >&2; exit 1; }
actual="$(gh api "$api/git/ref/tags/$tag" --jq .object.sha)"
[[ "$actual" == "$release_commit" ]] || { echo "Release tag points to unexpected commit" >&2; exit 1; }
if (( ${#assets[@]} == 0 )); then
  tar -C dist -czf "$RUNNER_TEMP/$tag.tar.gz" .
  assets=("$RUNNER_TEMP/$tag.tar.gz")
fi
{
  printf 'Requested upstream build. Validate on target before deploying.\n\n'
  printf 'Version: %s\nToolbox commit: %s\n%s\n' "$version" "$GITHUB_SHA" "$marker"
  printf 'Workflow run: %s/%s/actions/runs/%s (attempt %s)\n\n' "${GITHUB_SERVER_URL:-https://github.com}" "$GITHUB_REPOSITORY" "$GITHUB_RUN_ID" "$GITHUB_RUN_ATTEMPT"
  printf 'Source and patch metadata:\n'
  printf '\x60\x60\x60text\n'
  cat "$info"
  printf '\x60\x60\x60\n'
} > "$RUNNER_TEMP/release-notes.md"
gh release create "$tag" "${assets[@]}" --repo "$GITHUB_REPOSITORY" \
  --title "$tag" --notes-file "$RUNNER_TEMP/release-notes.md" --latest --verify-tag
cleanup
