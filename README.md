# automatic-journey

Gentoo ebuild overlay providing hardened LLVM/Clang desktop profiles, a shared
optimization layer, and custom packages.

> **Warning:** Every profile in this overlay inherits
> `profiles/features/optimize/make.defaults`, which enforces two high-impact
> Portage defaults:
>
> - `EMERGE_DEFAULT_OPTS="--getbinpkgonly --quiet-build --with-bdeps=n"`
>   blocks source builds unless you override it in `/etc/portage/make.conf` or
>   on the command line (for example, `emerge --getbinpkg=n`).
> - `ACCEPT_LICENSE="*"` accepts all package licenses automatically, including
>   proprietary licenses.
>
> The same file also sets `FEATURES="binpkg-request-signature parallel-install"`
> and configures `/usr/bin/aria2c` for `FETCHCOMMAND` and `RESUMECOMMAND`. Make
> sure your binary package host, GPG trust, and `net-misc/aria2` setup are ready
> before switching a live system to one of these profiles.

## Stack Integration

This overlay is one part of a three-repository Gentoo stack:

- **[`compact-orb/fluffy-couscous`][fluffy-couscous]**: Builds `stage3`
  archives, signed binary package repositories, UEFI Secure Boot live installer
  ISOs, and GCE, OCI, and PlayStation 4 disk images using profiles from this
  overlay.
- **[`compact-orb/automatic-journey`][automatic-journey]** (this repository):
  Supplies the target profiles, optimization hooks, patches, and custom ebuilds.
- **[`compact-orb/potential-memory`][potential-memory]**: Ansible playbook run
  during installation and image builds to configure Portage, networking,
  bootloader updates, AppArmor, and host security.

[fluffy-couscous]: https://github.com/compact-orb/fluffy-couscous
[automatic-journey]: https://github.com/compact-orb/automatic-journey
[potential-memory]: https://github.com/compact-orb/potential-memory

## Overlay Setup

Configure Portage to sync the repository in
`/etc/portage/repos.conf/automatic-journey.conf`:

```ini
[automatic-journey]
location = /var/db/repos/automatic-journey
sync-type = git
sync-uri = https://github.com/compact-orb/automatic-journey.git
```

If you want Portage to verify signed Git commits, also set
`sync-git-verify-commit-signature = yes` and point `sync-openpgp-key-path` at
the repository signing key (as configured by `potential-memory`).

Sync the overlay and select a profile:

```bash
sudo emaint sync -r automatic-journey
sudo eselect profile set automatic-journey:amd64/x86-64-v3/gnome
```

`metadata/layout.conf` declares `masters = gentoo`, `thin-manifests = true`,
`sign-manifests = false`, and
`profile-formats = portage-2 profile-default-eapi profile-repo-deps`.

## Profiles

`profiles/profiles.desc` defines four experimental (`exp`) profiles. All four
inherit `gentoo:default/linux/<arch>/23.0/llvm`, `features/llvm-libstdc++`,
`gentoo:features/hardened/<arch>`, `targets/gnome`
(`gentoo:targets/desktop/gnome/systemd`), and `features/optimize`:

- **`amd64/goldmont-plus/gnome`** (`amd64`): Targets `-march=goldmont-plus`,
  `GOAMD64="v2"`, and `VIDEO_CARDS="-* intel"`.
- **`amd64/ps4/gnome`** (`amd64`): Targets PlayStation 4 / PS4 Pro with
  `-march=btver2 -mno-sse4a`, `GOAMD64="v2"`, `VIDEO_CARDS="amdgpu radeonsi"`,
  `USE="-dist-kernel -modules-sign -secureboot -tpm"`, and
  `PROFILE_PATCH_NAMESPACE="ps4"`.
- **`amd64/x86-64-v3/gnome`** (`amd64`): Targets `-march=x86-64-v3 -maes
  -mpclmul`, `GOAMD64="v3"`, `USE="cuda vdpau"`, and a broad `VIDEO_CARDS` set
  covering AMD, Intel, Nouveau/NVK, and virtual GPUs.
- **`arm64/armv8.2-a/gnome`** (`arm64`): Targets
  `-march=armv8.2-a+crypto+dotprod+fp16+rcpc`, `GOARM64="v8.2,crypto"`, and
  software/virtual `VIDEO_CARDS`.

## Optimization Layer

`profiles/features/optimize/` applies shared compiler flags, Portage behavior,
and build hooks across all profiles:

- **`make.defaults`**: Enables `-O3`, Clang Polly flags, ThinLTO (`-flto=thin`),
  `lld` (`-fuse-ld=lld`), `RUSTFLAGS` linker-plugin LTO with `clang`, and
  default `USE` flags (`apparmor`, `dist-kernel`, `dracut`, `jemalloc`, `jit`,
  `ktls`, `lto`, `modules-sign`, `mtp`, `networkmanager`, `orc`, `pgo`,
  `policykit`, `profile`, `secureboot`, `tpm`, `vaapi`, `zeroconf`, `-sysprof`).
  Also sets `--getbinpkgonly`, `ACCEPT_LICENSE="*"`, `binpkg-request-signature`,
  `PORTAGE_CHECKSUM_FILTER="* -md5"`, `CHECKCONFIG_DONOTHING="1"`, `aria2c`
  fetch commands, and plain `http://` `GENTOO_MIRRORS`
  (`http://mirrors.edge.kernel.org/gentoo` and `http://distfiles.gentoo.org`).
- **`package.unmask`**: Unmasks `dev-python/orjson` despite Gentoo Bug #988247
  (masked upstream for an unaddressed RCE vulnerability) while
  `games-util/bottles` still depends on it.
- **`package.accept_keywords`**: Accepts `~amd64`/`~arm64` for selected
  packages and accepts the `**` keyword for `<sys-auth/pam_ssh_agent_auth-9999`
  (bypassing standard keyword stability checks for non-live versions).
- **`profile.bashrc`**: Runs custom hooks during Portage phases:
  - `_source_profile_package_env`: Sources
    `profiles/features/optimize/lib-package-env.sh` to parse `package.env` and
    load per-package overrides from `env/*.conf` (for example `gcc.conf`,
    `no-polly.conf`, `full-lto.conf`, `j1.conf`). Pinning packages to
    `gcc.conf` is a last resort; Clang-compatible profile patches or
    targeted env overrides are strongly preferred. Accepts `cp`, `cp:slot`,
    `=cpv`, and `=cpf` atoms; rejects `>=`, `<=`, `~`, `<`, `>` operators and
    malformed atoms.
  - `sanitize_flags`: Runs at source time and in `pre_src_prepare`,
    `pre_src_configure`, and `pre_src_compile`. When a package builds with GCC,
    it strips Clang/Polly flags (`-Xclang=-mllvm`, `-Xclang=-polly*`,
    `-mllvm` paired with `-polly*`, standalone `-polly*`, `-Wl,--lto-O3`,
    `-Wl,--undefined-version`) and translates `-flto=thin` to `-flto=auto` and
    `-fuse-ld=lld` to `-fuse-ld=bfd`.
  - `_apply_profile_patches` (in `post_src_prepare`): Applies patches under
    `profiles/features/optimize/patches/<category>/<pn|p|pf>/`. When
    `PROFILE_PATCH_NAMESPACE` is set (such as `ps4`), it also applies patches
    from `patches/${PROFILE_PATCH_NAMESPACE}/<category>/<pn|p|pf>/`.
  - Kernel config merging (in `post_src_prepare`): For
    `sys-kernel/gentoo-kernel`, merges all `kernel-config.d/*.config` snippets
    via `./scripts/kconfig/merge_config.sh -m -r .config`.

For the full list of PlayStation 4 graphics patches and their origins, see
[`profiles/features/optimize/patches/ps4/README.md`][ps4-patches].

[ps4-patches]: profiles/features/optimize/patches/ps4/README.md

## Packages

The overlay maintains 17 packages across 11 categories:

- **`acct-group`**:
  - `acct-group/gcm-control`: Group for `net-vpn/glowing-computing-machine`.
  - `acct-group/windscribe`: Group for `net-vpn/windscribe-bin`.
- **`acct-user`**:
  - `acct-user/gcm-control`: User for `net-vpn/glowing-computing-machine`
    control server.
  - `acct-user/windscribe`: User for `net-vpn/windscribe-bin` helper service.
- **`app-admin`**:
  - `app-admin/vaultwarden`: Unofficial Bitwarden compatible password manager.
- **`games-util`**:
  - `games-util/mcpelauncher`: Minecraft Bedrock Launcher for Linux.
  - `games-util/mcpelauncher-ui-qt`: Minecraft Bedrock Launcher for Linux (UI).
  - `games-util/nightcap`: Android x86-64 Roblox compatibility runtime.
- **`net-mail`**:
  - `net-mail/mail-mcp`: IMAP/SMTP/EWS/Graph API MCP server in Rust (with
    `mail-mcp.service` loading `/etc/mail-mcp/config.toml` via
    `LoadCredential=` and non-secret transport vars from `mail-mcp.env`).
- **`net-misc`**:
  - `net-misc/laughing-octo-spork`: Single-user Python MCP broker for Google
    Colab, short-lived GCP/GitHub token injection, S3-compatible presigning,
    and scrubbed audit logging (with `laughing-octo-spork.service` loading
    `/etc/laughing-octo-spork` via `LoadCredential=`, reading optional
    non-secret settings from `/etc/laughing-octo-spork.env`, and guarding
    startup with `ConditionPathExists=/etc/laughing-octo-spork/colab_adc.json`).
    On profiles using `--getbinpkgonly`, pass `emerge --getbinpkg=n` until
    binary packages are built.
- **`net-proxy`**:
  - `net-proxy/mcp-auth-proxy`: OAuth/auth reverse proxy for MCP servers
    (pre-vendored Go module deps release tarball, base
    `mcp-auth-proxy.service` guarded by `ConditionPathExists=` on
    `secrets.env`, and templated `mcp-auth-proxy@.service` using
    `<instance>.env` with a unique per-instance `LISTEN` address plus
    `<instance>.secrets.env`).
- **`net-vpn`**:
  - `net-vpn/amneziawg-modules`: AmneziaWG Linux kernel module.
  - `net-vpn/glowing-computing-machine`: Windscribe WireGuard split-tunneler,
    P2P mesh, Unbound DoT DNS, and control server.
  - `net-vpn/windscribe-bin`: Windscribe VPN desktop client (prebuilt binary).
- **`sec-policy`**:
  - `sec-policy/apparmor-d`: AppArmor profiles and abstractions from
    `apparmor.d` (pre-vendored Go module deps release tarball).
- **`www-apps`**:
  - `www-apps/vaultwarden-web`: Prebuilt web vault frontend for Vaultwarden.
- **`www-client`**:
  - `www-client/google-chrome`: Google Chrome browser ebuilds synced from
    `gentoo-mirror/gentoo` with Widevine support and the ChromeOS UA Client
    Hints binary patcher (`files/patch-chrome-uach.py`).

## Validation and Testing

Run `EBUILD_REVISION_BASE_REF=origin/main ./lint.sh` locally before opening a
pull request (bare `./lint.sh` skips ebuild revision checks locally). It
requires `flake8`, `mypy`, `shellcheck`, `python3-yaml` (`PyYAML`),
`systemd-analyze` (`systemd`), `jq`, `gpg`, and `gpgconf` (GnuPG).
`.github/workflows/ci.yml` runs the same script on pull requests and pushes to
`main`, installing missing tools via `.github/actions/install-validation-tools`.

`./lint.sh` performs these offline checks:

- Shell syntax (`bash -n`), `shellcheck --external-sources --severity=warning`
  (run in parallel across up to `LINT_JOBS` workers, defaulting to `nproc`,
  with deterministic output order), and 80-column limits across `lint.sh`,
  `.scripts/*.sh`, `env/*.conf`, `lib-package-env.sh`, `profile.bashrc`, and
  `tests/`, plus `BASH_SOURCE[0]` source-guard checks and a runtime subshell
  probe (`_probe_script_source_safety`) on executable `.scripts/*.sh` files
  verifying that sourcing them in an isolated subshell does not exit early,
  write to `TMPDIR`, or mutate shell flags (`$-`), `pipefail`, `nullglob`,
  `EXIT` traps, `SCRIPT_DIR`, `REPO_ROOT`, or `PWD`.
- Python syntax (`py_compile`), 80-column limits, `flake8`, and
  `mypy --strict` across `.scripts/*.py`, `tests/*.py`, and
  `www-client/google-chrome/files/*.py`.
- Profile `package.env` atom syntax and target resolution under
  `profiles/features/optimize/` via `lib-package-env.sh` (`check_profile_env`),
  plus `package.accept_keywords` coverage for testing-keyworded overlay ebuilds
  (`check_profile_accept_keywords`).
- Workflow YAML hardening via `.scripts/check-workflow-yaml.py`.
- Ebuild syntax (`bash -n`) across all `*.ebuild` files.
- Package `metadata.xml` XML well-formedness (`check_metadata_xml`).
- Manifest integrity (`SRC_URI`, `GIT_CRATES`, `CRATES`, missing `Manifest`,
  and orphaned `DIST` entries) via `.scripts/check-manifests.py`.
- Ebuild revision bump guard via `.scripts/check-ebuild-revisions.py` when
  `EBUILD_REVISION_BASE_REF` is set (`.github/workflows/ci.yml` sets it on pull
  requests and pushes to `main`, `.github/workflows/reusable-package-update.yml`
  sets `EBUILD_REVISION_BASE_REF: HEAD`, and `.scripts/check-workflow-yaml.py`
  enforces that workflow `./lint.sh` steps set a non-empty value; `lint.sh`
  fails when `CI=true` with no base ref, resolves all-zero refs and unreachable
  CI push base SHAs to `HEAD^`, and skips locally).
- Systemd unit verification via `systemd-analyze verify`
  (`check_systemd_units`).
- Offline unit test suites (`tests/test-*.sh` and `tests/test_*.py`),
  auto-discovered and run in parallel across up to `LINT_JOBS` workers
  (defaulting to `nproc`) with deterministic `LC_ALL=C` sorted output:
  - `tests/test-amneziawg-modules-ebuild.sh`: `net-vpn/amneziawg-modules`
    ebuild hook tests.
  - `tests/test-apparmor-d-ebuild.sh`: `sec-policy/apparmor-d` ebuild hook
    tests.
  - `tests/test-check-chrome-upstream-helpers.sh`: direct unit tests for
    `.scripts/check-chrome-upstream.sh` helpers.
  - `tests/test-check-chrome-upstream.sh`: `.scripts/check-chrome-upstream.sh`.
  - `tests/test-doc-consistency.sh`: `README.md` test inventory parity and
    package version checks.
  - `tests/test-ebuild-common.sh`: `ebuild-common.sh` helpers.
  - `tests/test-ebuild-helpers.sh`: `tests/lib/ebuild-helpers.sh` shared ebuild
    test helpers.
  - `tests/test-fetch-chrome-tree-helpers.sh`: direct unit tests for
    `.scripts/fetch-chrome-tree.sh` helpers.
  - `tests/test-fetch-chrome-tree.sh`: `.scripts/fetch-chrome-tree.sh`.
  - `tests/test-github-pr-body.sh`: `.scripts/github-pr.sh` PR body rendering
    and size limits.
  - `tests/test-github-pr-helpers.sh`: direct unit tests for
    `.scripts/github-pr.sh` helpers.
  - `tests/test-github-pr-lifecycle.sh`: `.scripts/github-pr.sh` PR creation,
    updates, and branch lifecycle.
  - `tests/test-github-pr-retries.sh`: `.scripts/github-pr.sh` transient retry
    and timeout handling.
  - `tests/test-glowing-computing-machine-ebuild.sh`:
    `net-vpn/glowing-computing-machine` ebuild hook tests.
  - `tests/test-laughing-octo-spork-ebuild.sh`: `net-misc/laughing-octo-spork`
    ebuild metadata and hook tests.
  - `tests/test-lib-net.sh`: `.scripts/lib-net.sh` retry and timeout helpers.
  - `tests/test-lint-validators.sh`: workflow YAML and Manifest validators.
  - `tests/test-lint.sh`: `lint.sh` CLI flags, `find_yaml_python`, Python
    static analysis, `check_profile_env`, `check_profile_accept_keywords`,
    `check_ebuild_revisions`, `check_systemd_units`, `check_metadata_xml`,
    `_run_shellcheck_parallel`, offline test scheduling, and source guard
    checks.
  - `tests/test-mail-mcp-ebuild.sh`: `net-mail/mail-mcp` ebuild metadata and
    hook tests.
  - `tests/test-mcp-auth-proxy-ebuild.sh`: `net-proxy/mcp-auth-proxy` ebuild
    metadata and hook tests.
  - `tests/test-mcpelauncher-ebuilds.sh`: `games-util/mcpelauncher` and
    `games-util/mcpelauncher-ui-qt` ebuild dependency tests.
  - `tests/test-nightcap-ebuild.sh`: `games-util/nightcap` ebuild metadata and
    hook tests.
  - `tests/test-pr-branch.sh`: `.scripts/lib-pr-branch.sh` helpers.
  - `tests/test-profile-bashrc.sh`: `profiles/features/optimize/profile.bashrc`
    and `lib-package-env.sh`.
  - `tests/test-publish-release.sh`: `.scripts/publish-release.sh`.
  - `tests/test-sync-chrome.sh`: `.scripts/sync-chrome.sh`.
  - `tests/test-update-amneziawg-modules.sh`:
    `.scripts/update-amneziawg-modules.sh`.
  - `tests/test-update-chrome.sh`: `.scripts/update-chrome.sh`.
  - `tests/test-update-laughing-octo-spork.sh`:
    `.scripts/update-laughing-octo-spork.sh`.
  - `tests/test-update-mail-mcp.sh`: `.scripts/update-mail-mcp.sh`.
  - `tests/test-update-mcp-auth-proxy.sh`: `.scripts/update-mcp-auth-proxy.sh`.
  - `tests/test-update-mcpelauncher.sh`: `.scripts/update-mcpelauncher.sh`.
  - `tests/test-update-nightcap.sh`: `.scripts/update-nightcap.sh`.
  - `tests/test-update-vaultwarden-web.sh`:
    `.scripts/update-vaultwarden-web.sh`.
  - `tests/test-update-vaultwarden.sh`: `.scripts/update-vaultwarden.sh`.
  - `tests/test-update-windscribe.sh`: `.scripts/update-windscribe.sh`.
  - `tests/test-updaters-common.sh`: cross-updater CLI, PR-branch skip,
    template selection, and validation contract tests.
  - `tests/test-vaultwarden-ebuild.sh`: `app-admin/vaultwarden` ebuild metadata
    and hook tests.
  - `tests/test-windscribe-bin-ebuild.sh`: `net-vpn/windscribe-bin` ebuild
    metadata tests.
  - `tests/test-workflow-scripts.sh`: `.scripts/reusable-package-update.sh` and
    `.scripts/install-validation-tools.sh`.
  - `tests/test-workflows.sh`: GitHub Actions workflows and composite actions.
  - `tests/test_cargo_crates.py`: unit tests for `.scripts/cargo_crates.py`.
  - `tests/test_check_ebuild_revisions.py`: unit tests for
    `.scripts/check-ebuild-revisions.py`.
  - `tests/test_check_manifests.py`: unit tests for
    `.scripts/check-manifests.py`.
  - `tests/test_check_workflow_yaml.py`: unit tests for
    `.scripts/check-workflow-yaml.py`.
  - `tests/test_git_crates.py`: unit tests for `.scripts/git_crates.py`.
  - `tests/test_patch_chrome_uach.py`: unit tests for
    `www-client/google-chrome/files/patch-chrome-uach.py`.
  - `tests/test_release_asset_digest.py`: unit tests for
    `.scripts/release_asset_digest.py`.

## Automated Update Workflows

Ten workflows under `.github/workflows/` run daily at `20:00 UTC` and
support manual `workflow_dispatch`. All ten delegate to
`reusable-package-update.yml`, which splits execution into two jobs:

- **`update`** (read-only permissions): Optionally installs Go (`go-version`),
  runs the updater script, checks for changes in the target package directory
  (and optional staged release assets under `RELEASE_ASSETS_DIR`), runs
  `./lint.sh` with `EBUILD_REVISION_BASE_REF: HEAD` (enforced by
  `.scripts/check-workflow-yaml.py`) only when changes exist, and uploads the
  updated directory (plus any `-release` artifact) as workflow artifacts.
- **`open-pr`** (write permissions): Downloads and restores the artifact,
  idempotently creates/uploads any staged `deps/<pn>-<pv>` GitHub Release asset
  via `publish-release`, then opens or updates a pull request on
  `auto-update/<pkg>` via `.scripts/github-pr.sh`.

Repository settings under **Settings -> Actions -> General -> Workflow
permissions** must enable **Allow GitHub Actions to create and approve pull
requests** so `open-pr` can create pull requests with `GITHUB_TOKEN`. Pull
requests opened by `GITHUB_TOKEN` do not trigger `pull_request` workflows (such
as `ci.yml`), which is why the `update` job runs `./lint.sh` before `open-pr`.

Workflows:

- **`update-amneziawg-modules.yml`**: Updates `net-vpn/amneziawg-modules` via
  `.scripts/update-amneziawg-modules.sh` and `reusable-package-update.yml`.
- **`update-chrome.yml`**: Syncs `www-client/google-chrome` via
  `.scripts/sync-chrome.sh` and `reusable-package-update.yml`, gating runs with
  `.scripts/check-chrome-upstream.sh`, verifying the `gentoo-mirror/gentoo`
  commit PGP signature, fetching and verifying the tree with
  `.scripts/fetch-chrome-tree.sh`, and rendering ebuilds via
  `.scripts/update-chrome.sh`. Scheduled runs also verify `libwidevinecdm.so`
  when ebuild filenames match, while manual `workflow_dispatch` runs skip the
  upstream pre-check to force a full sync.
- **`update-laughing-octo-spork.yml`**: Updates `net-misc/laughing-octo-spork`
  via `.scripts/update-laughing-octo-spork.sh` and
  `reusable-package-update.yml`.
- **`update-mail-mcp.yml`**: Updates `net-mail/mail-mcp` via
  `.scripts/update-mail-mcp.sh` and `reusable-package-update.yml`.
- **`update-mcp-auth-proxy.yml`**: Updates `net-proxy/mcp-auth-proxy` via
  `.scripts/update-mcp-auth-proxy.sh` and `reusable-package-update.yml`
  (with `go-version: '1.26'` and `deps/mcp-auth-proxy-<pv>` release assets).
- **`update-mcpelauncher.yml`**: Updates `games-util/mcpelauncher` and
  `games-util/mcpelauncher-ui-qt` via `.scripts/update-mcpelauncher.sh` and
  `reusable-package-update.yml`.
- **`update-nightcap.yml`**: Updates `games-util/nightcap` via
  `.scripts/update-nightcap.sh` and `reusable-package-update.yml`.
- **`update-vaultwarden-web.yml`**: Updates `www-apps/vaultwarden-web` via
  `.scripts/update-vaultwarden-web.sh` and `reusable-package-update.yml`.
- **`update-vaultwarden.yml`**: Updates `app-admin/vaultwarden` via
  `.scripts/update-vaultwarden.sh` and `reusable-package-update.yml`.
- **`update-windscribe.yml`**: Updates `net-vpn/windscribe-bin` via
  `.scripts/update-windscribe.sh` and `reusable-package-update.yml`.

## License

Repository files are dedicated to the public domain under [LICENSE](LICENSE)
(The Unlicense), except where individual ebuilds or third-party patches carry
their own license headers.
