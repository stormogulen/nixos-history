# nixos-history

[![CI](https://github.com/stormogulen/nixos-history/actions/workflows/main.yml/badge.svg)](https://github.com/stormogulen/nixos-history/actions/workflows/main.yml)
[![Zig](https://img.shields.io/badge/zig-0.17.1-orange)](https://ziglang.org/)

A history of what you did to a NixOS machine: what worked, what broke, and
what changed in between.

![The history on the left, and on the right an update that broke the sound, with the packages it changed](assets/screenshot.png)

NixOS keeps generations, but it forgets the builds that failed, does not know
that the sound broke, and deletes old generations. nixos-history remembers. It
can also find the commit that broke something, and tell what an update would
change before you make it.

It works with flakes, channels, tack or anything else, as long as you rebuild
with a command. The history stays on your machine.

## Install

Add it to your NixOS config. No flakes needed:

```nix
{ pkgs, ... }:
{
  environment.systemPackages = [
    (import (fetchTarball "https://github.com/stormogulen/nixos-history/archive/v0.3.1.tar.gz") {
      inherit pkgs;
    })
  ];
}
```

With flakes, add this repository as an input with `flake = false`, and use
`(import inputs.nixos-history { inherit pkgs; })`. The same goes for tack and
npins. It is built with `zig_0_17` from your nixpkgs, which has to have it.

To look around first, open the sample history. Marking an attempt there changes
the sample:

```sh
git clone https://github.com/stormogulen/nixos-history
cd nixos-history
nix-build
result/bin/nixos-history --dir testdata/state
```

## Use

Use it instead of `nh os` or `nixos-rebuild`:

```sh
nixos-history switch      # also: test, boot, build, rollback
nixos-history             # browse the history
nixos-history log         # print it
nixos-history check       # what would an update change?
nixos-history bisect      # which commit broke it?
```

What follows the command goes to the rebuild tool: `nixos-history switch --ask`.
Dry runs are not recorded. The history is in `~/.local/state/nixos-history`.
`build` leaves no `result` link behind. If you need one, use your own tool.

It is a long name to type, so give it a short one:
`programs.zsh.shellAliases.nhi = "nixos-history";`

| Key | Action |
|---|---|
| j / k or arrows | Move |
| g / G | First / last |
| Tab | Switch pane |
| w / b | Mark as worked / broke, with a note |
| u | Show the update that is ready |
| r | Read the files again |
| q | Quit |

Times are in UTC. A narrow window shows one pane at a time.

## Checking for updates

`nixos-history check` updates and builds a **copy** of your config. It changes
neither your repository nor the running system. It then prints what would
change, shows it in the interface and sends a notification, once per update.
The build is kept, so most of a real update is done already.

It also builds what you have not committed yet, so a half-finished edit can make
it fail. If your kernel is not in a binary cache, the check compiles it.

It knows tack (`.tack/pins.toml`) and flakes (`flake.nix`). For anything else,
set both commands in the config file. They run in the copy, `{dir}`. `bisect`
uses the same `build` command:

```json
{
  "check": {
    "update": ["npins", "update"],
    "build": ["nix-build", "{dir}", "--attr", "system", "--out-link", "{link}"]
  },
  "highlight": ["firefox", "linux", "mesa"]
}
```

`highlight` lists the packages to name in the notification. Without it, common
ones such as the kernel, the desktop and the browser are named, if you have them.
The interface always shows every change.

To run it every week, with Home Manager (if you use `NH_FILE` and `NH_ATTRP`, put
those in place of `NH_FLAKE`):

```nix
{
  systemd.user.services.nixos-history-check = {
    Unit.Description = "Look for NixOS updates";
    Service = {
      Type = "oneshot";
      ExecStart = "/run/current-system/sw/bin/nixos-history check";
      Environment = [
        "PATH=/run/current-system/sw/bin:/etc/profiles/per-user/%u/bin"
        "NH_FLAKE=/home/me/nixos" # where your config is
      ];
    };
  };

  systemd.user.timers.nixos-history-check = {
    Unit.Description = "Look for NixOS updates every week";
    Timer = {
      OnCalendar = "weekly";
      Persistent = true; # catches up if the computer was off
      RandomizedDelaySec = "1h";
    };
    Install.WantedBy = [ "timers.target" ];
  };
}
```

## Finding what broke

Mark the attempt that broke something with `b`, and an earlier one that worked
with `w`. Then:

```sh
nixos-history bisect
```

It takes the commit halfway between the two, builds it and switches to it. Try
whether the problem is there, and say so:

```sh
nixos-history bisect worked   # or: broke, skip
```

After a few rounds it names the commit. 100 commits take at most 7. You can also
name the two ends yourself: `nixos-history bisect HEAD~20 HEAD`.

- Your repository is not touched: each commit is built in a clone.
- It asks for your password, since switching takes `sudo`.
- NixOS only gets it as a `test`. A restart brings the usual system back, and so
  does the end of the search. Use `bisect again` to go on after a restart, and
  `bisect stop` to give up.
- An answer only counts if the commit under test is the system that is running.
  After a crash you can say `broke` right away, but not `worked`.
- A commit that does not build is skipped. If the culprit is next to it, both
  are named.
- It needs a config in Git, with commits that were made before the switch. Small
  commits give better answers.
- A `test` does not load another kernel, so this does not find kernel problems.
- If the culprit is a commit that updated the pins, the history shows which
  packages it changed, but not which of them is to blame.

## Other setups

nixos-history never looks inside your NixOS config, so flakes, channels, tack
or den make no difference. It only needs to know how you rebuild. By default it
uses `nh` if that is installed, and `nixos-rebuild` if not.
`nixos-history config` shows what it found.

To run something else, create `~/.config/nixos-history/config.json`. Everything
in it is optional:

```json
{
  "commands": {
    "rebuild": ["just", "{action}"],
    "rollback": ["nixos-rebuild", "switch", "--rollback", "--sudo"]
  },
  "repository": "/home/me/nixos"
}
```

- `{action}` becomes `switch`, `boot`, `test` or `build`. It is required.
- `{link}` becomes a path where the tool should put a link to the finished
  build, as with `--out-link`. Without it, a failed build cannot always be
  told from a wrong password, and the history says so.
- `repository` is where the Git commit is read. The default is
  what `NH_OS_FLAKE`, `NH_FILE` or `NH_FLAKE` says, or else `/etc/nixos`.

Not supported: rebuilding another machine (`--target-host`), and Home Manager
on its own.

## Design

nixos-history keeps its own log. **Events are facts and never change; the
state of an attempt is computed from them.**

```
bytes -> log.decode -> []Event -> history.attempts -> []Attempt -> tui
```

The core (`root.zig`) is pure: no clock, files or terminal.

| File | What it does |
|---|---|
| `event.zig` | The types: `started`, `finished`, `marked` |
| `log.zig` | One JSON object per line, encode and decode |
| `history.zig` | Folds events into one record per attempt |
| `config.zig` | The config file, and the built-in commands |
| `bisect.zig` | The search for a broken commit |
| `template.zig` | Commands with placeholders |
| `available.zig` | The result of a check, and what to say about it |
| `verdict.zig` | Decides from the evidence how an attempt ended |
| `journal.zig` | Reads what NixOS itself logs about switches |
| `package.zig` | Turns store paths into a sorted package set |
| `diff.zig` | Compares two package sets |
| `store_path.zig` | A checked `/nix/store` path |

Around it:

| File | What it does |
|---|---|
| `store.zig` | Reads and appends the files in `DIR` |
| `recorder.zig` | Runs the rebuild and collects the evidence |
| `setup.zig` | Finds the rebuild tool and the repository |
| `checker.zig` | Updates and builds a copy |
| `bisector.zig` | Builds and tries the commits of a search |
| `programs.zig` | Runs other programs |
| `ids.zig` | Event ids from the clock and system randomness |
| `tui.zig` | The interface, on libvaxis `vxfw` |
| `main.zig` | The command line |

## How an attempt is judged

The tools exit with the same code for every kind of failure, so the recorder
looks at the system instead:

| Evidence | Result |
|---|---|
| The tool reports success | succeeded |
| No build link appeared | build failed |
| NixOS logged that the switch failed | activation failed, with NixOS's own status |
| NixOS logged a clean switch, but the tool failed after it | running now, gone after a restart |
| NixOS never began to switch | not applied |
| Ctrl-C before the switch | cancelled |

Nix answers Ctrl-C with the same code as a failed build, so the recorder listens
for it as well.

## Zig and Nix

Both want the same input to give the same result, which makes them a good match:

- The libraries are pinned by hash in `build.zig.zon`. Nix fetches them first and
  then builds without a network.
- Code that Zig runs at compile time cannot read the clock, the environment or the
  network. Here it writes the code that reads and checks the JSON, straight from
  the types, so there is no generator to run and nothing to keep in step.
- The result is one program that needs no libraries when it runs.
- By default, Zig makes a program for the exact processor it is built on. The Nix
  package does not, so it runs on every machine of the same kind.

## Development

`devenv shell` gives you the right Zig and its language server.

`zig build test` runs the tests. They need `git`, but not NixOS: shell scripts
play the part of the rebuild tool, `nix-store`, the journal and `sudo`.

The rules it follows:

1. Recording never stands in the way of a rebuild. If the history cannot be
   written, that is a warning, and the rebuild runs all the same. So does a
   second rebuild at the same time, but only one is recorded. Only a mistake
   in the config file stops it, because that file says what to run.
2. `started` is written before the rebuild runs and `finished` after. If the
   machine dies in between, the attempt shows as "no result".
3. Append only through `Store.append`. It locks the file and removes a line
   that was cut short.
4. The package list of each system is saved, so that comparing still works
   after the generation has been deleted.

## License

MIT
