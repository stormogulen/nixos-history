# Changelog

## 0.3.1 - unreleased

- `bisect` only takes an answer while the commit under test is running. Before,
  an answer could be about another system. After a crash, `broke` and `skip`
  still work.
- `check` throws its result away if another system was put in use meanwhile, and
  an update is no longer offered after a failed switch that changed the system,
  or after a rebuild that ended during the check. With `--dir`, which can hold
  the history of another machine, only the history decides.
- What is saved survives a power cut right afterwards.

## 0.3.0 - 2027-01-01

The first public version.

- `switch`, `boot`, `test`, `build` and `rollback` rebuild and record how it
  went: also failed builds, which NixOS itself forgets.
- An interface to browse the history, mark what worked and what broke, and see
  which packages changed.
- `check` builds the newest versions without using them, and tells what would
  change.
- `bisect` finds the commit that broke something.
- Works with `nh` and `nixos-rebuild`, and with your own commands.
