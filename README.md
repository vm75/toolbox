# toolbox

Build personal tools from **clean upstream source** on demand. This repo stores
small target-specific build recipes and at most one `custom.patch` per tool;
it does **not** mirror or rebase upstream repositories. The router nginx
cross-builder is maintained directly in `tools/nginx/upstream-builder.sh`.

## Quick start

Use **Actions → Build toolbox tool → Run workflow**. Pick a supported
**tool / target** combination from the single dropdown. GitHub Actions cannot
filter a second dropdown dynamically, so only valid combinations are listed.
The workflow downloads upstream, applies
`tools/<tool>/custom.patch` when present, and builds the tool. It uploads
an Actions artifact unless the build already has a matching published release
and publishing was requested.
**No Actions build or release runs on push, PR, tag or release.**
[Scheduled toolbox builds](.github/workflows/scheduled.yml) dispatches only:

- Every Sunday at 03:15 Pacific: nginx and Vaultwarden (`entware-aarch64`).
- January, April, July and October 1 at 03:45 Pacific: Librera and Cryptomator (`android-arm64`).

Each scheduled run requests the latest stable upstream, builds even if the upstream
version is unchanged, and publishes only after success (identical releases may be
reused). The scheduler reports dispatch success; check each child build for its
actual result. The scheduler can also be run manually for either group. Android
signing environment requirements remain in force; no new token or signing secret
is needed.
The `publish_release` checkbox defaults to **true**; uncheck it to skip publishing.
Publishing is a separate job inside each dispatched build after success.
Release titles and Git tags use `toolbox-<tool>-<platform>-<version>_<architecture>`,
for example `toolbox-nginx-entware-1.30.8-99_aarch64`. Entware uses the primary
IPK version, including its package revision; Android apps use the upstream tag.
Native branch builds use a source version plus `-g<commit>` (or `g<commit>` when
no version is available). Rebuilding the same recorded source, dependency, patch
and toolbox commit reuses an existing published release; changed inputs use
`-r2`, `-r3`, etc. without overwriting prior releases. A temporary source branch
pins the exact toolbox commit while the build runs and is removed after publication.
New release tags point to an empty child commit created at publishing time. The
child has the same files as the build commit and gives GitHub a fresh date for
ordering releases published on different days. Release notes record the build commit.
Run IDs remain in release notes, not release names.
Use `upstream_ref` to select a tool revision; for nginx enter an exact release
such as `1.28.0`, or leave blank for the latest stable release. `mupdf_ref`
selects the MuPDF dependency independently when building Librera. Cryptomator, Librera and Vaultwarden
default to GitHub's latest stable release; an explicit `upstream_ref` overrides it.
Vaultwarden uses the resolved release tag for its binary, archive and IPK version;
untagged branch/commit builds use `0.0.0-g<commit>`.
APK names include the resolved upstream tag/ref, for example `cryptomator-3.0.0.apk`,
`librera-10.1.14-arm64.apk` and `librera-10.1.14-universal.apk`.
If the release API is unavailable, the resolver warns and uses the highest numeric
upstream tag (which may not have a published GitHub Release). Tool builds
use the versioned builder image tags configured in `scripts/run.sh`.

Before the first full nginx, btop or Android build, manually publish its builder
image using **Actions → Build toolbox images → Run workflow**. Select
`entware-aarch64`, `entware-armv7` or `android` as required. The images are
stored in GHCR and reused across
tool builds; no image is built automatically. See [builder images](docs/build-images.md).
A `prepare_only=true` patch check works without any builder image.

To run locally (requires the target's compiler/SDK):

```sh
bash scripts/build.sh btop entware-aarch64
bash scripts/build.sh nginx entware-aarch64 1.28.0
bash scripts/build.sh librera android-arm64
TOOLBOX_MUPDF_REF=1.28.5 bash scripts/build.sh librera android-arm64 10.0.7
TOOLBOX_PREPARE_ONLY=1 bash scripts/build.sh mupdf android-arm64
```

Delete `.work/` between runs; source trees must be fresh. Set
`TOOLBOX_WORKDIR` and `TOOLBOX_OUTPUT` to move working files and outputs.


### Customize the build dropdown

To show only your frequently used combinations, edit the `options:` list under
`on.workflow_dispatch.inputs.build` in
[`.github/workflows/build.yml`](.github/workflows/build.yml). Remove any
unwanted `- tool / target` lines and keep `default:` set to a listed option.
For example, you could show only:

```yaml
        default: btop / entware-aarch64
        type: choice
        options:
          - btop / entware-aarch64
          - nginx / entware-aarch64
          - vaultwarden / entware-armv7
          - librera / android-arm64
```

The dropdown updates after committing the workflow file to `main`.
This only changes the **visible choices**, not which targets the build scripts
support. `scripts/test.sh` verifies the shortlist contains no invalid or
duplicate combinations and that its default is listed. Only the four allowlisted
scheduled tool/target combinations run automatically.

## Supported targets

Only the following combinations are supported by the build recipes; the
Actions dropdown may show a smaller user-selected shortlist. The build runner
rejects unsupported combinations.

| Tool | Target(s) | Source / special handling |
| --- | --- | --- |
| nginx | entware-aarch64, entware-armv7 | Entware GCC/glibc toolchain; nginx and matching module IPKs |
| btop | entware-aarch64, entware-armv7 | Latest upstream + GCC 15.2 musl static cross-build; IPK for either Entware ABI |
| vaultwarden | entware-aarch64, entware-armv7, linux-amd64, linux-arm64, linux-armv7 | Zig/Rust glibc 2.27 IPK for both Entware targets; ARMv7 uses ARMv6-compatible soft-float Rust target |
| mupdf | linux-amd64, android-arm64 | Patched MuPDF; Android source prepared for dependent Librera native build |
| librera | android-arm64 | Depends on patched MuPDF checkout; signed F-Droid APK |
| busybox | windows-amd64 | MinGW BusyBox-w32 |
| cryptomator | android-arm64 | Signed APK; local customization patch |
| John the Ripper (`john`) | linux-amd64 | Jumbo source build |
| wireguard | linux-amd64, linux-arm64, linux-armv7 | wireguard-go plus wg-util |
| wg-util | linux-amd64, linux-arm64, linux-armv7 | Key utility from vm75/wg-util |

`entware-aarch64` means **Entware aarch64-k3.10** (not generic Linux ARM64);
`entware-armv7` means **Entware armv7sf-k3.2**, with the 32-bit soft-float
ABI (not hard-float). Both have glibc 2.27 for dynamically linked programs.
IPKs are generated for nginx, btop and Vaultwarden on both Entware targets.
Nginx uses an Entware GCC/glibc toolchain; btop uses a fully static GCC 15.2
musl binary because GCC 8.4 cannot compile its C++23 sources. Vaultwarden
uses Zig/Rust targeting glibc 2.27; on ARMv7 the ARMv6 soft-float Rust target
supports the Linux 3.2 kernel baseline, unlike Rust's newer ARMv7 target.
**Cross-compile configurations still need successful CI and device validation.**
Do not deploy untested IPKs.
The Actions run table displays the selected tool and target as its run name.

## Upstream updates and patch failures

A tool with no `custom.patch` builds upstream unmodified. MuPDF and Librera
each have **one** independently versioned patch extracted from their respective
forks. When the new upstream revision cannot accept a patch,
`git apply --check` exits nonzero and no build
or release is published. Update that one patch locally; **no upstream fork
push, rebase of published history, or automatic conflict resolution** is needed.
See [patch maintenance](docs/patches.md).

The patch stacks were extracted from the last published custom fork code.
**Compatibility with November 2026 upstream tips and successful full builds
have not yet been verified**. Until each target is validated, use explicit
upstream revisions for repeatability and expect patch or upstream API changes
to require code work.

## Documentation

- [Architecture and dependency flow](docs/architecture.md)
- [GHCR builder images and manual setup](docs/build-images.md)
- [Maintaining one patch per tool](docs/patches.md)
- [Android signing keys and GitHub setup](docs/android-signing.md)
- [Licenses and upstream notices](docs/licenses.md)
- [AGENTS.md](AGENTS.md) for contributors and coding assistants

## Security and release policy

Tool builds are manual or allowlisted scheduled dispatches. Source pins are recorded in `dist/build-info.txt`,
along with patch hashes, checksums and any packaged IPKs/APKs. A second
manual-only workflow publishes **three versioned builder images**:
`entware-aarch64:v3`, `entware-armv7:v2` and `android:ndk-r27d`.
Nginx/btop and Librera/Cryptomator use these images without rebuilding their
toolchains on each run. Vaultwarden, Go tools and native Linux/Windows builds remain on
GitHub-hosted Ubuntu; no self-hosted runners or external caches are used.
Missing builder images fail clearly: run the manual image workflow first.
**Warning: Never commit private keys, Android signing keystores, passwords,
tokens or Google API credentials to this repository.** Toolbox has no
`tools/keys` directory and does not store signing files. Signed Android builds
use app-specific GitHub Actions **environment secrets**, configured under
**Settings → Environments → android-signing → Environment secrets**. The workflow temporarily
provides those secrets to the Android build; they are not baked into GHCR
builder images. See [Android signing](docs/android-signing.md). If you don't
configure signing secrets, signed APK builds will fail rather than publish an
unsigned or incorrectly signed release.
