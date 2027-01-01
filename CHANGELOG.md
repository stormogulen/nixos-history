# Changelog

## 0.3.0 - unreleased

The first public version.

- `switch`, `boot`, `test`, `build` and `rollback` rebuild and record how it
  went: also failed builds, which NixOS itself forgets.
- An interface to browse the history, mark what worked and what broke, and see
  which packages changed.
- `check` builds the newest versions without using them, and tells what would
  change.
- `bisect` finds the commit that broke something.
- Works with `nh` and `nixos-rebuild`, and with your own commands.
