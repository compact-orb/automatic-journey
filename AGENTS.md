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
- Run `./lint.sh` before opening or updating any pull request.
