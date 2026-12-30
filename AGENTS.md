# Agent Guidelines for automatic-journey

## Compiler Policy (Clang-First)

All profiles in this overlay target LLVM/Clang with Polly, ThinLTO, and LLD.

- **Pinning packages to GCC (`gcc.conf`) is strictly a last resort.**
- When a package fails to build under Clang, strongly prefer Clang-compatible
  fixes in this order:
  1. Upstream or minimal profile patches under
     `profiles/features/optimize/patches/<category>/<pn|p|pf>/` (applied
     automatically by `post_src_prepare` in `profile.bashrc`).
  2. Targeted Clang-compatible `env/*.conf` overrides (for example,
     `gnu17.conf`, `no-polly.conf`, `full-lto.conf`, `unwind-tables.conf`,
     `split-lto-unit.conf`, or `j1.conf`).
  3. Only pin to `gcc.conf` in `profiles/features/optimize/package.env` when a
     package fundamentally requires GCC (such as `sys-libs/glibc` or
     `sys-devel/gcc`) or Clang fixes have been genuinely exhausted, and
     document the exact reason in a comment and PR description.

## Style and Validation

- Keep shell scripts, Python scripts, and config files within 80 columns.
- Generate profile patches with `diff -u` rather than hand-writing hunks.
- When editing package `files/` assets, bump every surviving non-live ebuild,
  not only the highest version or revision (CI enforces this via
  `.scripts/check-ebuild-revisions.py`).
- Run `EBUILD_REVISION_BASE_REF=origin/main ./lint.sh` before opening or
  updating any pull request (or substitute another base ref; CI requires
  `EBUILD_REVISION_BASE_REF` and fails when unset, while bare `./lint.sh`
  skips the revision guard locally).

## Gentoo Development Guide

When writing or reviewing ebuilds, eclasses, `metadata.xml`, or Portage
profiles, look up the relevant section in `https://github.com/gentoo/devmanual`
(primarily `ebuild-writing/`, `eclass-reference/`, `eclass-writing/`,
`function-reference/`, `general-concepts/`, and `profiles/`) on demand rather
than guessing EAPI 8 or eclass behavior.

- Follow technical ebuild, eclass, and Portage semantics.
- Ignore `::gentoo` main-tree administrative policies (arch stabilization,
  `KEYWORDS` restrictions, `Signed-off-by`/copyright headers, maintainer-needed
  rules) unless they affect correctness in this personal overlay.
