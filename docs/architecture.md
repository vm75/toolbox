# Architecture

```text
workflow_dispatch (manual or allowlisted scheduler; tool + target + optional refs)
       |
  scripts/run.sh -> choose existing GHCR builder or GitHub Ubuntu runner
       |
  scripts/build.sh
       |
  tool.conf -> prepare dependencies recursively -> fresh upstream fetch
       |                (librera -> mupdf)
  git apply --check custom.patch, then git apply --index (if present)
       |
  initialize submodules pinned by patched sources
       |
  per-tool build.sh (no universal target matrix)
       |
  verify artifact / router ELF compatibility
       |
  .ipk / .apk / .tgz + build-info.txt + SHA256SUMS
       |
  Actions artifact
       |
  optional GitHub Release (default on; versioned tag)
```

## Target isolation

- **Entware AArch64**: `entware-aarch64` uses aarch64-k3.10, glibc 2.27.
  Nginx uses the bundled Entware GCC toolchain and native IPK recipes. Btop instead uses
  GCC 15.2/musl to generate a fully static C++23 binary, packaged as
  `aarch64-3.10` IPK.
- **Entware ARMv7**: `entware-armv7` is armv7sf-k3.2, **soft-float**,
  glibc 2.27. Nginx uses a separate Entware `armv7-3.2` GCC8 toolchain
  and its matching native IPK recipes. Btop uses static GCC 15.2
  `armv7-unknown-linux-musleabi`. Vaultwarden uses `arm-unknown-linux-gnueabi`
  (ARMv6/soft-float, Linux 3.2+, compatible with ARMv7), Zig and glibc
  2.27; do **not** use `armv7-unknown-linux-gnueabi` as it requires Linux
  4.15+. All three produce `armv7-3.2` IPKs.
  None of the newly enabled ARMv7 builds has passed device testing.
- **ABI checks**: Verify architecture, ARMv7 soft-float calling convention,
  loader path (for dynamic programs), and glibc <= 2.27. A static musl
  binary must have neither an ELF interpreter nor shared dependencies.
- **Android**: Librera and MuPDF native build share a workspace. The
  patched MuPDF provides WebP, JPEG XL and reflow support to the patched
  Librera Gradle/NDK integration. APKs are signed using GitHub environment secrets.
- **Windows**: BusyBox-w32 only, using MinGW.
- **Linux**: independent native/cross tool recipes, no unsupported targets.

## Simple recipe contract

`tool.conf` defines `SOURCE_URL`, `SOURCE_REF`, space-delimited `TARGETS`,
and `DEPS`. The runner exports `ROOT`, `WORKSPACE`, `SRC`, `OUT`,
`TARGET`, and `TOOL` to `build.sh`. `TOOLBOX_MUPDF_REF` overrides only
Librera's dependency ref. The common upstream ref is exported as
`TOOLBOX_UPSTREAM_REF`; for nginx it selects an exact signed X.Y.Z source
release, while an empty ref selects the latest stable release. Other tools
accept Git branches, tags or commits. For Cryptomator, Librera and Vaultwarden, the
`latest-stable` default resolves GitHub's latest non-prerelease release tag at build time; explicit
refs override it. If the API is unavailable, the resolver warns and falls back to
the highest numeric Git tag. The resolved ref and commit are recorded in
`build-info.txt`. Android recipes receive `APK_VERSION`, the filename-safe selected
tag/ref, and include it in each APK name; Librera also preserves the APK variant.
Vaultwarden receives `VW_VERSION` from the verified upstream tag (or a commit-based
snapshot version), uses it for its binary and deliverables, and never uses Cargo's
placeholder version.
Use exact refs for reproducibility. After successful compilation the common
version resolver records `release_version` in `build-info.txt`. The release job
uses that value and the target to name the release and tag. It pins the exact
build commit via a temporary source branch and tags a newly dated child commit
with the same Git tree. The workflow records the build commit in the release notes.
Published tags are never moved.
The build checks published releases before artifact upload. The release job
serializes publication per tool and target and repeats the check before tagging.
Matching ignores legacy `-rN` suffixes and numeric IPK revisions. Build identity
is recorded for provenance. A tag without a published release remains reserved.

There is one optional `custom.patch` for each project. It is applied once
to fresh source and never committed back to the upstream repository.
Submodules are synchronized after applying patches.

## IPK format and installation

`scripts/ipk.sh` creates an opkg-style gzip/tar IPK with `debian-binary`,
`control.tar.gz` and `data.tar.gz`. The payload is staged under `/opt`;
no package installs to `/usr` or writes to the router during CI. Existing
nginx IPKs continue to use the Entware package build system directly.
Deployment, init configuration and router runtime smoke testing are manual.

## Failure boundaries

- Fetch/tag failure -> stop
- Patch mismatch -> stop, update custom.patch
- Missing SDK/toolchain -> stop
- Missing expected binary or invalid ABI -> stop
- Build/validation failure -> stop
- No successful artifact -> no release

A successful source preparation is **not** evidence of successful native
compilation or runtime compatibility. Keep the latest verified upstream commit
pair for Librera/MuPDF when debugging new upstream changes.

## Build environments (GitHub only)

`scripts/run.sh` selects a builder for the requested tool/target. It runs the
unchanged source preparation and `build.sh` inside the selected environment:

| Build environment | Tools | Image |
| --- | --- | --- |
| Entware aarch64-k3.10 | nginx, btop | `ghcr.io/vm75/toolbox/entware-aarch64:v3` |
| Entware armv7sf-k3.2 | nginx, btop | `ghcr.io/vm75/toolbox/entware-armv7:v2` |
| Android SDK/NDK | Librera, Cryptomator, Android MuPDF | `ghcr.io/vm75/toolbox/android:ndk-r27d` |
| GitHub Ubuntu 24.04 | Everything else, including router Vaultwarden for both Entware targets (Rust/Zig) | No custom image |

The image name describes the *cross-compilation target*, not the container
architecture. All three builders run as `linux/amd64` on a GitHub-hosted Ubuntu
runner and produce the requested target output.

The `Build toolbox images` workflow builds **only the selected image** and
publishes it to GHCR on manual dispatch. `Build toolbox tool` pulls that image,
bind-mounts the checkout, and runs `scripts/build.sh`. It never implicitly
builds or updates a missing image. Android signing secrets are mounted read-only
at build time, never included in the image. `prepare_only=true` skips images,
SDK installation and signing entirely.

No self-hosted runner, separate external cache service, automatic image
publication, or all-target build matrix is used. The image itself contains
the expensive fixed toolchain; upstream tool sources remain ephemeral.
See [build-images.md](build-images.md) for manual setup and versioning.

## Entware AArch64 optimization policy

Favor runtime memory efficiency and execution speed over executable size.
Carry forward the useful shenv optimizations without depending on shenv:

- Vaultwarden: SQLite-only, vendored OpenSSL, upstream secure mimalloc,
  release optimization level 3, fat LTO, one codegen unit, full symbol
  stripping. Keep the existing glibc 2.27 ABI and panic behavior.
- nginx: retain the pinned Entware Cortex-A53 `-O2` target, package-level
  LTO and section GC, stripping, broad reverse-proxy features and security
  hardening. Do not replace speed optimization with `-Os`.
- btop: retain static musl/GCC 15.2 and disable GPU support. Explicitly
  request `-O2`, LTO, section GC and symbol stripping.

Record these settings and executable byte sizes in build-info.txt (nginx
uses its own build-info.txt in the nginx output directory). Smaller files
are not proof of lower runtime RAM. Compare idle and peak PSS/RSS, CPU time,
and request latency on the router before introducing additional compiler
or allocator tuning. These settings do not change deployed configurations,
ARMv7 build flags, or scheduled build policy.
