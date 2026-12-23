#!/usr/bin/env bash
set -Eeuo pipefail
unset CDPATH
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
for script in scripts/*.sh tools/*/build.sh tools/nginx/upstream-builder.sh; do
  bash -n "$script"
done
for conf in tools/*/tool.conf; do
  SOURCE_URL= SOURCE_REF= TARGETS= DEPS=
  source "$conf"
  [[ -n "$TARGETS" && -r "${conf%tool.conf}build.sh" ]] || {
    echo "Invalid tool recipe: $conf" >&2; exit 1;
  }
  for dep in $DEPS; do
    [[ -r "tools/$dep/tool.conf" ]] || { echo "Missing dependency $dep" >&2; exit 1; }
  done
done
for workflow in .github/workflows/*.yml; do
  awk -v scheduled="$([[ "$workflow" == .github/workflows/scheduled.yml ]] && echo 1 || echo 0)" '
    /^on:/ { in_on=1; next }
    in_on && /^[^[:space:]]/ { in_on=0 }
    in_on && /^  workflow_dispatch:/ { manual=1; next }
    in_on && /^  schedule:/ { cron=1; next }
    in_on && /^  [a-zA-Z_]+:/ { other=1 }
    END { if (!manual || other || (scheduled != cron+0)) exit 1 }
  ' "$workflow" || { echo "Unexpected triggers: $workflow" >&2; exit 1; }
done
[[ -f .github/workflows/scheduled.yml ]]
for dir in tools/*; do
  [[ ! -d "$dir/patches" ]] || {
    echo "Legacy multi-patch directory exists: $dir/patches" >&2; exit 1;
  }
done
# The three manually published GHCR builders: two Entware targets and Android.
[[ -f images/entware-aarch64/Dockerfile && -f images/entware-armv7/Dockerfile && -f images/android/Dockerfile ]] || {
  echo "Missing reusable builder Dockerfile" >&2; exit 1;
}
[[ -f scripts/run.sh ]] || { echo "Missing builder selection runner" >&2; exit 1; }
[[ ! -e .github/workflows/toolchain-image.yml && ! -e tools/nginx/Dockerfile ]] || {
  echo "Legacy single-purpose image workflow or Dockerfile still present" >&2; exit 1;
}
[[ ! -d tools/keys && ! -d tools/launcher ]] || {
  echo "Unsupported local-only helpers or key folder still present" >&2; exit 1;
}
grep -q '^run-name:' .github/workflows/build.yml || {
  echo "Workflow run names must display the selected tool and target" >&2; exit 1;
}
[[ ! -d tools/rsync ]] && ! grep -Fq 'rsync' .github/workflows/build.yml || {
  echo "Removed rsync recipe must not appear in the workflow" >&2; exit 1;
}
# The workflow dropdown is a configurable shortlist. Every visible choice
# must be valid, but supported tool/target recipes need not all be listed.
declare -A workflow_choices=()
while IFS= read -r selection; do
  [[ "$selection" == *' / '* ]] || { echo "Invalid dropdown choice: $selection" >&2; exit 1; }
  name="${selection%% / *}"
  target="${selection#* / }"
  if [[ "$name" == 'John the Ripper' ]]; then name=john; fi
  [[ "$name" =~ ^[a-z0-9-]+$ && "$target" =~ ^[a-z0-9-]+$ ]] || exit 1
  [[ -f "tools/$name/tool.conf" ]] || { echo "Unknown dropdown tool: $name" >&2; exit 1; }
  TARGETS=
  source "tools/$name/tool.conf"
  [[ " $TARGETS " == *" $target "* ]] || {
    echo "Invalid tool/target choice: $selection" >&2; exit 1;
  }
  [[ -z "${workflow_choices["$name/$target"]+set}" ]] || {
    echo "Duplicate tool/target choice: $selection" >&2; exit 1;
  }
  workflow_choices["$name/$target"]=1
done < <(sed -n '/^      build:/,/^      upstream_ref:/s/^          - //p' .github/workflows/build.yml)
[[ ${#workflow_choices[@]} -gt 0 ]] || { echo "Missing tool/target dropdown choices" >&2; exit 1; }
default_choice="$(sed -n '/^      build:/,/^      upstream_ref:/s/^        default: //p' .github/workflows/build.yml)"
[[ -n "$default_choice" && "$default_choice" == *' / '* ]] || {
  echo "Invalid default workflow choice" >&2; exit 1;
}
default_tool="${default_choice%% / *}"
default_target="${default_choice#* / }"
[[ "$default_tool" != 'John the Ripper' ]] || default_tool=john
[[ -n "${workflow_choices["$default_tool/$default_target"]+set}" ]] || {
  echo "Default workflow choice must be present in the dropdown" >&2; exit 1;
}
grep -Fq 'tool=john' .github/workflows/build.yml || {
  echo "John the Ripper must map to the internal john recipe" >&2; exit 1;
}
# The user-facing build form has only one upstream ref and no image tag override.
! grep -Eq 'nginx_version|builder_image_tag|TOOLBOX_NGINX_VERSION|TOOLBOX_BUILDER_TAG' \
    .github/workflows/build.yml scripts/run.sh tools/nginx/build.sh || {
  echo "Redundant nginx release or builder tag override remains" >&2; exit 1;
}
grep -Fq 'export TOOLBOX_UPSTREAM_REF="$REQUESTED_REF"' scripts/build.sh &&
  grep -Fq -- '--version "$TOOLBOX_UPSTREAM_REF"' tools/nginx/build.sh || {
  echo "Nginx release must be selected via the upstream ref" >&2; exit 1;
}
# Build jobs may use signing secrets, but must not appear as deployments.
grep -Fq 'deployment: false' .github/workflows/build.yml || {
  echo "Tool builds must not create GitHub Deployments" >&2; exit 1;
}
grep -Fq "'android-signing' || 'build'" .github/workflows/build.yml || {
  echo "Android signing environment routing must be preserved" >&2; exit 1;
}
old_target="router""-aarch64"
! grep -R -l -F "$old_target" scripts tools .github/workflows README.md docs || {
  echo "Legacy Entware target label still referenced" >&2; exit 1;
}
# Smoke-test the opkg Architecture field for both Entware targets without building binaries.
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
# Exercise the actual scheduler shell without dispatching real workflows.
scheduler=.github/workflows/scheduled.yml
grep -Fqx "    - cron: '15 3 * * 0'" "$scheduler"
grep -Fqx "    - cron: '45 3 1 1,4,7,10 *'" "$scheduler"
[[ "$(grep -Fc '    - cron:' "$scheduler")" == 2 ]]
[[ "$(grep -Fc "      timezone: 'America/Los_Angeles'" "$scheduler")" == 2 ]]
sed -n '/^        run: |$/,$s/^          //p' "$scheduler" > "$tmp/scheduled.sh"
bash -n "$tmp/scheduled.sh"
mkdir -p "$tmp/scheduler-bin"
cat > "$tmp/scheduler-bin/gh" <<'MOCK_GH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$TOOLBOX_TEST_DISPATCH_LOG"
if [[ -n "${TOOLBOX_TEST_FAIL_BUILD:-}" && "$*" == *"$TOOLBOX_TEST_FAIL_BUILD"* ]]; then exit 1; fi
MOCK_GH
chmod +x "$tmp/scheduler-bin/gh"
check_scheduled() {
  local event="$1" cron="$2" group="$3" first="$4" second="$5" log="$tmp/dispatch-log"
  : > "$log"
  PATH="$tmp/scheduler-bin:$PATH" TOOLBOX_TEST_DISPATCH_LOG="$log" \
    GITHUB_EVENT_NAME="$event" SCHEDULE="$cron" GROUP="$group" \
    GITHUB_REPOSITORY=vm75/toolbox GITHUB_REF_NAME=main bash "$tmp/scheduled.sh"
  diff -u <(printf 'workflow run build.yml --repo vm75/toolbox --ref main -f build=%s -f prepare_only=false -f publish_release=true\n' "$first" "$second") "$log"
}
check_scheduled schedule '15 3 * * 0' '' 'nginx / entware-aarch64' 'vaultwarden / entware-aarch64'
check_scheduled schedule '45 3 1 1,4,7,10 *' '' 'librera / android-arm64' 'cryptomator / android-arm64'
check_scheduled workflow_dispatch '' weekly 'nginx / entware-aarch64' 'vaultwarden / entware-aarch64'
check_scheduled workflow_dispatch '' quarterly 'librera / android-arm64' 'cryptomator / android-arm64'
: > "$tmp/dispatch-log"
if PATH="$tmp/scheduler-bin:$PATH" TOOLBOX_TEST_DISPATCH_LOG="$tmp/dispatch-log" \
    TOOLBOX_TEST_FAIL_BUILD=nginx GITHUB_EVENT_NAME=schedule SCHEDULE='15 3 * * 0' GROUP='' \
    GITHUB_REPOSITORY=vm75/toolbox GITHUB_REF_NAME=main bash "$tmp/scheduled.sh"; then
  echo "Scheduler failed to report dispatch failure" >&2; exit 1
fi
[[ "$(wc -l < "$tmp/dispatch-log")" == 2 ]]
: > "$tmp/dispatch-log"
if PATH="$tmp/scheduler-bin:$PATH" TOOLBOX_TEST_DISPATCH_LOG="$tmp/dispatch-log" \
    GITHUB_EVENT_NAME=schedule SCHEDULE=unexpected GROUP='' \
    GITHUB_REPOSITORY=vm75/toolbox GITHUB_REF_NAME=main bash "$tmp/scheduled.sh"; then
  echo "Scheduler accepted an unknown schedule" >&2; exit 1
fi
[[ ! -s "$tmp/dispatch-log" ]]
# Exercise release selection with a local upstream and no network access.
mkdir -p "$tmp/release-root/scripts" "$tmp/release-root/tools/"{librera,cryptomator} "$tmp/release-bin"
cp scripts/{build,release-version}.sh "$tmp/release-root/scripts/"
git init -q "$tmp/release-upstream"
git -C "$tmp/release-upstream" -c user.name=Test -c user.email=test@example.invalid \
  commit -qm fixture --allow-empty
git -C "$tmp/release-upstream" tag stable-fixture
git -C "$tmp/release-upstream" tag explicit-fixture
cat > "$tmp/release-root/tools/librera/tool.conf" <<CONF
SOURCE_URL="$tmp/release-upstream"
SOURCE_REF="latest-stable"
TARGETS="android-arm64"
DEPS=""
CONF
cp "$tmp/release-root/tools/librera/tool.conf" "$tmp/release-root/tools/cryptomator/tool.conf"
for tool in librera cryptomator; do
  cat > "$tmp/release-root/tools/$tool/build.sh" <<'MOCK_ANDROID'
#!/usr/bin/env bash
set -euo pipefail
touch "$OUT/$TOOL-$APK_VERSION.apk"
MOCK_ANDROID
done
cat > "$tmp/release-bin/curl" <<'MOCK_RELEASE'
#!/usr/bin/env bash
if [[ -n "${TOOLBOX_TEST_CURL_FAIL:-}" ]]; then
  echo "curl: (22) The requested URL returned error: 403" >&2
  exit 22
fi
cat "$TOOLBOX_TEST_RELEASE_JSON"
MOCK_RELEASE
chmod +x "$tmp/release-bin/curl"
printf '%s\n' '{"tag_name":"stable-fixture","draft":false,"prerelease":false}' > "$tmp/release.json"
for tool in librera cryptomator; do
  for ref in '' explicit-fixture; do
    run="$tool-${ref:-default}"
    PATH="$tmp/release-bin:$PATH" TOOLBOX_TEST_RELEASE_JSON="$tmp/release.json" \
      TOOLBOX_WORKDIR="$tmp/release-$run" \
      TOOLBOX_OUTPUT="$tmp/release-out-$run" \
      bash "$tmp/release-root/scripts/build.sh" "$tool" android-arm64 "$ref" >/dev/null
    expected="${ref:-refs/tags/stable-fixture}"
    grep -Fqx "$tool source_ref $expected" "$tmp/release-out-$run/build-info.txt"
    [[ -f "$tmp/release-out-$run/$tool-${expected#refs/tags/}.apk" ]]
    grep -Fqx "release_version ${expected#refs/tags/}" "$tmp/release-out-$run/build-info.txt"
  done
done
# Test fallback to git remote tags when GitHub API returns HTTP 403 or fails.
git -C "$tmp/release-upstream" tag 10.1.14
PATH="$tmp/release-bin:$PATH" TOOLBOX_TEST_CURL_FAIL=1 \
  TOOLBOX_PREPARE_ONLY=1 TOOLBOX_WORKDIR="$tmp/release-fallback" \
  TOOLBOX_OUTPUT="$tmp/release-out-fallback" \
  bash "$tmp/release-root/scripts/build.sh" librera android-arm64 >/dev/null
grep -Fqx "librera source_ref refs/tags/10.1.14" "$tmp/release-out-fallback/build-info.txt"
printf '%s\n' '{"tag_name":"preview","prerelease":true}' > "$tmp/release.json"
if PATH="$tmp/release-bin:$PATH" TOOLBOX_TEST_RELEASE_JSON="$tmp/release.json" \
    TOOLBOX_PREPARE_ONLY=1 TOOLBOX_WORKDIR="$tmp/release-preview" \
    TOOLBOX_OUTPUT="$tmp/release-out-preview" \
    bash "$tmp/release-root/scripts/build.sh" librera android-arm64 >/dev/null 2>&1; then
  echo "Librera accepted a prerelease as latest stable" >&2; exit 1
fi
# Vaultwarden's real package version is the release tag, not Cargo's 1.0.0.
grep -Fqx 'SOURCE_REF="latest-stable"' tools/vaultwarden/tool.conf
mkdir -p "$tmp/release-root/tools/vaultwarden"
cp scripts/ipk.sh "$tmp/release-root/scripts/"
cat > "$tmp/release-root/tools/vaultwarden/tool.conf" <<CONF
SOURCE_URL="$tmp/release-upstream"
SOURCE_REF="latest-stable"
TARGETS="entware-aarch64 entware-armv7 linux-amd64"
DEPS=""
CONF
printf '%s\n' '[package]' 'version = "1.0.0"' > "$tmp/release-upstream/Cargo.toml"
git -C "$tmp/release-upstream" add Cargo.toml
git -C "$tmp/release-upstream" -c user.name=Test -c user.email=test@example.invalid commit -qm vaultwarden
git -C "$tmp/release-upstream" tag 1.37.5
git -C "$tmp/release-upstream" -c user.name=Test -c user.email=test@example.invalid tag -a 1.37.4 -m annotated
git -C "$tmp/release-upstream" -c user.name=Test -c user.email=test@example.invalid commit -qm snapshot --allow-empty
git -C "$tmp/release-upstream" branch snapshot
snapshot="$(git -C "$tmp/release-upstream" rev-parse --short=12 HEAD)"
cat > "$tmp/release-root/tools/vaultwarden/build.sh" <<'MOCK_VAULTWARDEN'
#!/usr/bin/env bash
set -euo pipefail
version="${VW_VERSION:?}"
mkdir -p "$WORKSPACE/stage/opt/bin"
touch "$WORKSPACE/stage/opt/bin/vaultwarden"
if [[ "$TARGET" == entware-* ]]; then
  bash "$ROOT/scripts/ipk.sh" vaultwarden "$version-1" "$WORKSPACE/stage" "$OUT" fixture
else
  tar -C "$WORKSPACE/stage" -czf "$OUT/vaultwarden-$version-$TARGET.tgz" opt
fi
MOCK_VAULTWARDEN
printf '%s\n' '{"tag_name":"1.37.5","draft":false,"prerelease":false}' > "$tmp/release.json"
for target in entware-aarch64 entware-armv7 linux-amd64; do
  for ref in '' 1.37.4 refs/tags/1.37.5 snapshot; do
    run="vw-$target-${ref//\//-}"
    case "$ref" in
      ''|refs/tags/1.37.5) expected=1.37.5 ;;
      1.37.4) expected=1.37.4 ;;
      snapshot) expected="0.0.0-g$snapshot" ;;
    esac
    out="$tmp/$run-out"
    PATH="$tmp/release-bin:$PATH" TOOLBOX_TEST_RELEASE_JSON="$tmp/release.json" \
      TOOLBOX_WORKDIR="$tmp/$run" TOOLBOX_OUTPUT="$out" \
      bash "$tmp/release-root/scripts/build.sh" vaultwarden "$target" "$ref" >/dev/null
    case "$target" in
      entware-aarch64) asset="vaultwarden_${expected}-1_aarch64-3.10.ipk" ;;
      entware-armv7) asset="vaultwarden_${expected}-1_armv7-3.2.ipk" ;;
      linux-amd64) asset="vaultwarden-$expected-$target.tgz" ;;
    esac
    [[ -f "$out/$asset" ]]
    if [[ "$target" == entware-* ]]; then
      grep -Fqx "release_version $expected-1" "$out/build-info.txt"
      tar -xOzf "$out/$asset" control.tar.gz | tar -xOzf - ./control | grep -Fqx "Version: $expected-1"
    else
      grep -Fqx "release_version $expected" "$out/build-info.txt"
    fi
  done
done
grep -Fq 'version="${VW_VERSION:?' tools/vaultwarden/build.sh
grep -Fq -- '--build-arg "VW_VERSION=$version"' tools/vaultwarden/build.sh
# Exercise both publication gates without a token or a live repository.
(
  mkdir -p "$tmp/publish/dist"
  cd "$tmp/publish"
  export GITHUB_REPOSITORY=test/toolbox GITHUB_RUN_ID=1 GITHUB_RUN_ATTEMPT=1
  export GITHUB_SHA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa SOURCE_BRANCH=toolbox-builds/r1-a1
  export RUNNER_TEMP="$PWD" GITHUB_OUTPUT="$PWD/output"
  gh() {
    case "$*" in
      "api repos/test/toolbox/git/ref/heads/"*) echo "$GITHUB_SHA" ;;
      "api repos/test/toolbox/git/commits/"*) echo bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb ;;
      "api --paginate repos/test/toolbox/releases?per_page=100")
        [[ -z "${FAIL_LIST:-}" ]] || return 1
        echo '[{"draft":true,"tag_name":"toolbox-nginx-entware-1.30.10-99_aarch64"}]'
        echo '[{"draft":false,"tag_name":"toolbox-nginx-entware-1.30.9-99_aarch64-r3"},
               {"draft":false,"tag_name":"toolbox-librera-android-10.1.14_arm64"}]'
        ;;
      "api --method DELETE repos/test/toolbox/git/refs/heads/$SOURCE_BRANCH --silent") touch cleaned ;;
      *) echo "Unexpected GitHub call: $*" >&2; return 1 ;;
    esac
  }
  export -f gh
  check_version() {
    export SELECTED_TOOL="$1" SELECTED_TARGET="$2"
    printf 'tool %s\ntarget %s\nrelease_version %s\n' "$1" "$2" "$3" > dist/build-info.txt
    : > "$GITHUB_OUTPUT"
    bash "$root/scripts/publish-release.sh" --check
    [[ "$(cat "$GITHUB_OUTPUT")" == "$4" ]]
  }
  check_version nginx entware-aarch64 1.30.9-99 result=existing-release-verified
  check_version nginx entware-aarch64 1.30.9-100 result=existing-release-verified
  bash "$root/scripts/publish-release.sh"
  [[ -f cleaned ]]
  check_version nginx entware-armv7 1.30.9-99 ''
  check_version nginx entware-aarch64 1.30.10-99 ''
  check_version vaultwarden entware-aarch64 1.30.9-99 ''
  check_version librera android-arm64 10.1.14 result=existing-release-verified
  check_version librera android-arm64 10.1.14-gabc123 ''
  if FAIL_LIST=1 bash "$root/scripts/publish-release.sh" --check; then
    echo "Failed release lookup treated as an unpublished version" >&2; exit 1
  fi
)

# nginx is not a Git checkout: validate the shared ref as X.Y.Z even when
# prepare_only avoids downloading source or building packages.
TOOLBOX_PREPARE_ONLY=1 TOOLBOX_WORKDIR="$tmp/nginx-prepare" \
  TOOLBOX_OUTPUT="$tmp/nginx-prepare-out" \
  bash scripts/build.sh nginx entware-aarch64 1.28.0 >/dev/null
if TOOLBOX_PREPARE_ONLY=1 TOOLBOX_WORKDIR="$tmp/nginx-invalid" \
   TOOLBOX_OUTPUT="$tmp/nginx-invalid-out" \
   bash scripts/build.sh nginx entware-aarch64 not-a-release >/dev/null 2>&1; then
  echo "Invalid nginx upstream version was accepted" >&2; exit 1
fi
# Mock the expensive Entware package builder and check both version routes.
mkdir -p "$tmp/mock-root/tools/nginx" "$tmp/mock-root/scripts" "$tmp/mock-out"
cat > "$tmp/mock-root/tools/nginx/upstream-builder.sh" <<'MOCK_NGINX'
#!/usr/bin/env bash
set -Eeuo pipefail
unset CDPATH
printf '%s\n' "$@" > "$TOOLBOX_TEST_NGINX_ARGS"
out=
while (( $# )); do
  if [[ "$1" == --output ]]; then out="$2"; shift 2; else shift; fi
done
mkdir -p "$out"
touch "$out"/{nginx-ssl,nginx-mod-brotli,nginx-mod-stream,nginx-mod-headers-more}.ipk
MOCK_NGINX
printf 'exit 0\n' > "$tmp/mock-root/scripts/check-router-elf.sh"
for ref in '' '1.28.0'; do
  ROOT="$tmp/mock-root" WORKSPACE="$tmp/mock-work" OUT="$tmp/mock-out" \
    TARGET=entware-aarch64 TOOLBOX_UPSTREAM_REF="$ref" \
    TOOLBOX_TEST_NGINX_ARGS="$tmp/nginx-args" \
    bash tools/nginx/build.sh
  if [[ -n "$ref" ]]; then
    grep -Fqx -- '--version' "$tmp/nginx-args" &&
      grep -Fqx -- "$ref" "$tmp/nginx-args" || {
      echo "Nginx did not receive the exact upstream release" >&2; exit 1;
    }
  else
    grep -Fqx -- '--channel' "$tmp/nginx-args" &&
      grep -Fqx -- 'stable' "$tmp/nginx-args" || {
      echo "Nginx default did not select the stable channel" >&2; exit 1;
    }
  fi
done
mkdir -p "$tmp/stage/opt/bin"
printf 'smoke-test\n' > "$tmp/stage/opt/bin/example"
for target in entware-aarch64 entware-armv7; do
  case "$target" in
    entware-aarch64) arch=aarch64-3.10 ;;
    entware-armv7) arch=armv7-3.2 ;;
  esac
  TARGET="$target" bash scripts/ipk.sh sample 0.0.0-1 "$tmp/stage" "$tmp/out" "Smoke-test package"
  package="$tmp/out/sample_0.0.0-1_$arch.ipk"
  [[ -s "$package" ]] || { echo "Missing $arch test IPK" >&2; exit 1; }
  tar -xOf "$package" control.tar.gz | tar -xzOf - ./control | grep -qx "Architecture: $arch" || {
    echo "Wrong opkg Architecture for $target" >&2; exit 1;
  }
done
# Versioned release metadata must use the actual IPK package version for both ABIs.
for target in entware-aarch64 entware-armv7; do
  case "$target" in entware-aarch64) arch=aarch64-3.10 ;; *) arch=armv7-3.2 ;; esac
  for tool in nginx btop vaultwarden; do
    package="$tool"; [[ "$tool" != nginx ]] || package=nginx-ssl
    mkdir -p "$tmp/version-$tool-$target"
    out="$tmp/version-$tool-$target"
    touch "$out/${package}_1.30.8-99_${arch}.ipk"
    : > "$out/build-info.txt"
    TOOL="$tool" TARGET="$target" OUT="$out" SRC="$tmp" bash scripts/release-version.sh
    grep -Fxq 'release_version 1.30.8-99' "$out/build-info.txt"
  done
done
# All three tools must advertise the supported Entware ARMv7 *soft-float* target.
for tool in nginx vaultwarden btop; do
  TARGETS=
  source "tools/$tool/tool.conf"
  [[ " $TARGETS " == *" entware-armv7 "* ]] || {
    echo "$tool is missing Entware ARMv7 support" >&2; exit 1;
  }
done
grep -Fq -- '--target armv7-3.2' images/entware-armv7/Dockerfile || {
  echo "ARMv7 builder must use its own Entware buildroot configuration" >&2; exit 1;
}
grep -Fq 'arm-unknown-linux-gnueabi' tools/vaultwarden/build.sh || {
  echo "Vaultwarden ARMv7 must use the Linux 3.2-compatible GNU soft-float Rust target" >&2; exit 1;
}
grep -Fq 'rustup target add "$rust_target"' tools/vaultwarden/build.sh || {
  echo "Vaultwarden must install rust-std after selecting upstream rust-toolchain.toml" >&2; exit 1;
}
grep -Fq 'STATIC=true GPU_SUPPORT=false' tools/btop/build.sh || {
  echo "Entware btop must be statically linked" >&2; exit 1;
}
# Router optimization policy: retain speed and security, not size-first builds.
grep -Fq 'features+=,enable_mimalloc' tools/vaultwarden/build.sh
grep -Fq -- '--no-default-features --features "$features"' tools/vaultwarden/build.sh
grep -Fq 'CARGO_PROFILE_RELEASE_OPT_LEVEL=3' tools/vaultwarden/build.sh
grep -Fq 'CARGO_PROFILE_RELEASE_LTO=fat' tools/vaultwarden/build.sh
grep -Fq 'CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1' tools/vaultwarden/build.sh
grep -Fq 'CARGO_PROFILE_RELEASE_STRIP=symbols' tools/vaultwarden/build.sh
grep -Fq 'STRIP=true' tools/btop/build.sh
grep -Fq 'OPTFLAGS=-O2 -flto=auto -ffunction-sections -fdata-sections' tools/btop/build.sh
grep -Fq 'LDFLAGS=-Wl,--gc-sections' tools/btop/build.sh
grep -Fq -- '-O2 -pipe -mcpu=cortex-a53' tools/nginx/upstream-builder.sh
grep -Fq 'gc-sections[[:space:]]+lto' tools/nginx/upstream-builder.sh
# Route smoke tests: stub docker so ARMv7 cannot accidentally ask for an Android
# signing key or rebuild the Entware toolchain from scratch.
mkdir -p "$tmp/fake-bin"
cat > "$tmp/fake-bin/docker" <<'FAKE_DOCKER'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$TOOLBOX_TEST_DOCKER_CALLS"
FAKE_DOCKER
chmod +x "$tmp/fake-bin/docker"
for target in entware-aarch64 entware-armv7; do
  case "$target" in
    entware-aarch64) builder=entware-aarch64; tag=v3 ;;
    entware-armv7) builder=entware-armv7; tag=v2 ;;
  esac
  for tool in nginx btop; do
    : > "$tmp/docker-calls"
    GITHUB_REPOSITORY=vm75/toolbox TOOLBOX_TEST_DOCKER_CALLS="$tmp/docker-calls" \
      PATH="$tmp/fake-bin:$PATH" bash scripts/run.sh "$tool" "$target" >/dev/null
    grep -Fqx "pull ghcr.io/vm75/toolbox/$builder:$tag" "$tmp/docker-calls" || {
      echo "Wrong builder image for $tool/$target" >&2; exit 1;
    }
    grep -Fq -- '--env TOOLBOX_NGINX_CACHE=/opt/nginx-entware' "$tmp/docker-calls" || {
      echo "Missing prebuilt Entware nginx toolchain cache for $tool/$target" >&2; exit 1;
    }
    grep -Fq "bash scripts/build.sh $tool $target" "$tmp/docker-calls" || {
      echo "Wrong build command for $tool/$target" >&2; exit 1;
    }
    ! grep -Fq 'ANDROID_KEYSTORE_FILE' "$tmp/docker-calls" || {
      echo "Router build incorrectly requested Android signing for $tool/$target" >&2; exit 1;
    }
  done
done
echo "Toolbox structural checks passed"
