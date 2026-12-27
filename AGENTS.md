# Instructions for AI agents

Read this whole file before you run anything. It covers two jobs:

- **Setting up or repairing FL Studio on someone's machine:** sections 1 to 6.
- **Changing this repo:** section 7.

FLNix provides one command, `fl`, which runs FL Studio and Windows plugins in a sandboxed Wine prefix on NixOS. FL Studio itself is not included.

## 1. Rules

1. Ask the user before you: change their NixOS or Home Manager config, run a system switch, run `fl restore` or `fl kill`, turn on network access for a copy of FL they don't trust, or delete anything.
2. `fl kill` closes FL without saving. `fl restore` replaces the whole prefix, including plugins and settings added since that snapshot. Say so when you ask.
3. Never delete or modify the user's original prefix or bottle. `fl adopt` only reads it. Leave it as their backup until they tell you otherwise.
4. Never delete anything under `~/Music/FL Studio`. Those are the user's projects and samples.
5. Don't run plain `wine` against the prefix. Use `fl wine ARGS`, so it runs in the right sandbox with the right Wine version.
6. Don't run Wine as root or with `sudo`.
7. Report what you saw. "The command exited 0" is not "the plugin works". If you couldn't check something, say that.

## 2. Check the machine first

All of these are read-only:

```sh
uname -m                                   # must be x86_64
grep ^ID= /etc/os-release                  # nixos is the tested system
echo "$XDG_CURRENT_DESKTOP / $DISPLAY"     # DISPLAY must be set
pw-metadata -n settings 0 clock.rate       # PipeWire must be running
df -h ~                                    # see the disk note below
command -v fl && fl doctor                 # already installed?
ls -d ~/.local/share/fl-studio ~/.local/share/bottles/bottles/* ~/.wine 2>/dev/null
```

- **Disk:** `fl adopt` copies the whole source prefix and needs its size plus 5 GB free. The first snapshot is another full copy, without the sample packs.
- **No `DISPLAY`:** you are probably in a TTY or over SSH. Setup, installers and FL need the user's desktop session.
- **Not NixOS:** untested. Tell the user before going on.
- **Not niri:** `fl` should still run, but nobody has tested it. Other tiling compositors may need their own rule to make FL's main window fullscreen.

Then find out from the user, if you can't tell from the machine:

- Do they have a working FL in a Wine prefix or Bottles that they want to keep? That decides between `adopt` and `setup`.
- If not, where is their FL installer?

## 3. Install

1. Find out how their config is organised, and read any instructions in it (`AGENTS.md`, `CLAUDE.md`, `README.md`).
2. Add the flake input and the Home Manager module. Follow their existing layout and naming:

   ```nix
   inputs.flnix.url = "github:nunera/FLNix";
   ```

   ```nix
   imports = [ inputs.flnix.homeManagerModules.default ];
   ```

   Without Home Manager, add `inputs.flnix.packages.x86_64-linux.default` to `environment.systemPackages`.

   Don't set `inputs.flnix.inputs.nixpkgs.follows` unless the user wants it. It means building against a nixpkgs nobody tested.
3. On niri, copy all the rules from `niri/fl-studio.kdl` into their niri config, after any rules that apply blur, shadow or corner radius to all windows. If their bar is at the bottom, change the picker rule to `relative-to="top-left"`. Run `niri validate -c FILE`. If it rejects `background-effect`, remove that line. The fullscreen rule and the picker rule are required.
4. Build before you switch. Then ask the user to run or approve the switch, since it needs their password.
5. Check: `command -v fl` prints a path.

To try it without touching their config, use `nix run github:nunera/FLNix -- COMMAND` in place of `fl`. The niri rules still have to be added.

## 4. Set up FL

Close Bottles, Wine and FL first. `fl adopt` refuses to run while a wineserver is running.

**Existing prefix or bottle.** The source is the folder that contains `system.reg`:

```sh
fl adopt ~/.local/share/bottles/bottles/NAME
```

This takes a few minutes. It copies the prefix, upgrades it to the bundled Wine, downloads WebView2 from Microsoft, sets up audio, and moves projects and user-added sample packs to `~/Music/FL Studio` with links left at the old paths.

**From scratch:**

```sh
fl setup
fl add /path/to/flstudio_installer.exe
```

The FL installer is graphical, so the user clicks through it.

If either one stops halfway, don't just run it again: `fl` refuses when `~/.local/share/fl-studio/prefix` exists. Read the error, look at what is there, and ask before you remove the partial prefix. Check first that no projects were moved out of it into `~/Music/FL Studio`.

**Then:**

1. `fl doctor` must exit 0, with every line `ok`. Before FL is installed, a `fail` for "FL Studio" is expected.
2. Ask the user to start FL with `fl`, or `fl --online` if they need to sign in. Don't launch it while they are busy with something else, because it goes fullscreen.
3. Ask them to turn off "Mix in buffer switch" in FL under Options > Audio settings.
4. Ask them to confirm the things you can't see:
   - a project opens and plays with sound
   - right-clicking the lowest item in FL's browser highlights the menu item under the pointer

These lines in the output are harmless: `winemenubuilder.exe -a -r" (126)`, `failed to create driver ... winebth`, and a single `[pipeasio] WARN: xrun` at startup.

What has been tested: `fl adopt` with FL Studio 2025, and `fl setup` up to an empty working prefix. Installing FL from Image-Line's installer into that prefix hasn't been. If you do it, tell the user it's new ground and watch closely.

## 5. Plugins and packs

```sh
fl add FILE [INSTALLER ARGS]    # .exe .msi .vst3 .clap .dll .zip
fl scan                         # opens FL's plugin manager
fl plugins                      # list plugins, bitness, missing DLLs
fl add-pack FOLDER_OR_ZIP
```

1. FL must be closed for `fl add`.
2. Use the 64-bit Windows build, VST3 if there is one. Linux VSTs can't load.
3. `fl add` snapshots the prefix, installs, and lists what appeared. Installers are graphical unless you pass their silent flags (Inno Setup: `/VERYSILENT /SUPPRESSMSGBOXES`, NSIS: `/S`).
4. A zip that contains an installer has to be unzipped first. `fl add` says so.
5. For `fl scan`, the user presses "Find installed plugins". It loads every plugin, so it can take a minute or more. They star plugins to put them in FL's ADD menu.
6. If the plugin activates online, the user needs `fl --online`.
7. The plugin works when its window opens, draws, responds to clicks and closes without an error. Only the user can confirm that, unless you can see their screen.

If a plugin fails, work through this in order:

| Symptom | Try |
|---|---|
| `fl plugins` says `missing: ...` | `fl runtime vcrun2022`, or the winetricks verb that provides that DLL |
| "Problem opening the plugin", nothing missing | `fl runtime d3dcompiler_47` |
| `needs WebView2`, or a blank window | `fl runtime webview2` |
| Installer needs .NET | Wine Mono is included; if that isn't enough, `fl runtime dotnet48` |
| Flickers, or freezes or crashes FL | In FL's plugin wrapper settings, under Processing: "Make bridged" and "External window" |
| Asks for its serial every time | It may be saving to a place that isn't kept. Check for errors in the log, below |
| Still broken | `fl restore`, after asking. Tell the user it doesn't work here |

`fl runtime` takes any winetricks verb and turns on network access for that run.

Known broken: imagiro piano 2.2 shows no text and crashes FL when closed. Native Access 2 and iZotope Product Portal are widely reported to fail under Wine. Don't spend long on those unless the user asks.

## 6. Diagnose problems

Start with `fl doctor`, then the log of the last run:

```sh
~/.local/share/fl-studio/log/fl.log          # .old is the run before
~/Music/FL Studio/Support/Logs/Crash/        # FL's own crash reports
```

For more detail, start FL with `WINEDEBUG='fixme-all,+loaddll' fl`.

| Symptom | Likely cause | Fix |
|---|---|---|
| Wrong menu item reacts, or part of a menu ignores the mouse | FL's main window is tiled | Check that the niri fullscreen rule is loaded and matches the window title (`niri msg windows`) |
| Pink, blue or black box around FL's splash | Missing splash rule, or it comes before a general rule | Move it after the general rules |
| Sideways scrolling moves the wrong panel | Wine without the `patch-hwheel.py` fix | Check that `.fl-wine` in the prefix names the current wine-fl, then restart FL |
| Pointer is gone after a drag | FL hid it and didn't show it again; the shim should bring it back on the next move | Drag the same slider again. To see the hide and show calls, start FL with `WINEDEBUG=fixme-all,+cursor` and look for `NtUserShowCursor` |
| Pointer can't get onto a dropdown | Wine locked the pointer into FL's window | `fl` sets `GrabPointer` to `N` under `HKCU\Software\Wine\X11 Driver`. Check it with `fl wine reg query`, then restart FL. Switching to another window and back clears the lock for now |
| Picker (F8) opens beside FL, or a dragged plugin lands at once | Missing `PlugList` rule, or the shim isn't loaded | Add the rule. `fl.log` must not say that `xfixups.so` could not be preloaded |
| A window runs away while dragged | The shim isn't loaded, or XWayland reports no raw motion | Check `fl.log` as above. The code is `begin_drag` to `end_drag` in `xfixups.c` |
| The pointer flickers between two shapes | FL sets two pointers on every move | The shim drops the first (`pointer_wanted` in `xfixups.c`). Count changes with XFixes cursor events; screenshots don't show it |
| No sound, or FL lists no PipeASIO | Driver not selected | FL: Options > Audio settings > Device: PipeASIO, 48000 Hz |
| Crackling | Buffer too small, or "Mix in buffer switch" is on | Turn that off, then raise `buffer_size` to 1024 in `~/.local/share/fl-studio/config/pipeasio/config.ini` |
| Too much delay | Buffer too large | Try 256. Watch the ERR column for FL64 in `pw-top` while a real project plays |
| "The driver was not enabled" | PipeWire's internal MIDI ports | In FL's MIDI settings, disable the `PipeWire-System` and `PipeWire-RT-Event` inputs |
| `fl` prints nothing and no window appears | An earlier session is still running | Ask, then `fl kill`, then `fl` |
| "The validity of the program could not be verified" | FL failed its own signature check | Use an unmodified installer from Image-Line. Don't try to bypass it |
| Project says samples are missing | Pack isn't in `~/Music/FL Studio/Packs`, or its name changed | `fl add-pack`, keeping the original folder name |

How it fits together:

- One bubblewrap sandbox holds a whole Wine session. While FL runs, other `fl` commands join that sandbox and hold `session.lock`, so the session's cleanup waits for them. Network access is fixed when the session starts, so close FL before you use `--online`.
- A session outlives FL by up to 10 seconds. When FL is reopened in that time, `fl` waits up to 15 seconds for the old session to end, because upgrades and settings are only applied to a new one.
- The prefix records the Wine store path it was upgraded with, in `.fl-wine`. When that path changes, the next start takes a snapshot and upgrades the prefix.
- Settings such as the audio device are written once per FL version. The markers are in `~/.local/share/fl-studio/seeded`.

Snapshots are in `~/.local/share/fl-studio/snapshots`. The newest five are kept. `fl restore` uses the newest, and `fl restore NAME` matches part of a name. Projects are outside the prefix, so restoring doesn't touch them.

## 7. Change this repo

| File | Contents |
|---|---|
| `flake.nix` | Packages, app, overlay, Home Manager module |
| `pkgs/fl.sh` | The `fl` command, built with `writeShellApplication` |
| `pkgs/launcher.nix` | Packages `fl.sh`, the menu entry, the `.flp` file type and the shim |
| `pkgs/wine-fl.nix` | Prebuilt wine-fl, pinned by hash, pointed at Nix libraries |
| `pkgs/pipeasio.nix` | PipeASIO, built against nixpkgs' Wine, then copied into wine-fl |
| `pkgs/patch-hwheel.py` | Corrects the pointer position for sideways scrolling in Wine's `win32u.so` |
| `pkgs/xfixups.c` | `LD_PRELOAD` shim for transparency, pointer size and flicker, a pointer FL forgot to show, drags out of windows that close, and windows that run away while dragged |
| `niri/fl-studio.kdl` | Window rules |

Keep these true:

- One sandbox per Wine session. With one per command, WebView2 stopped working.
- FL and plugins stay out of the Nix store. Their installers write to the prefix and registry.
- Never compare timestamps to decide on a prefix upgrade. Every Nix store file has the same one.
- Snapshots hard-link to each other, never to the live prefix.
- `xfixups.c` divides pointer sizes by the scale. If xwayland-satellite starts scaling pointers itself ([#194](https://github.com/Supreeeme/xwayland-satellite/issues/194)), remove that part or they will be too small.
- Leave PipeASIO's `realtime` option off. Its author measured far more dropouts with FL when it was on.
- `fl.sh` runs under Nix's minimal bash, which has no `compgen`.

To update wine-fl, change `version` and `hash` in `pkgs/wine-fl.nix`, the version string in its install check, and the Wine Mono version if the new Wine asks for another one (`dlls/appwiz.cpl/addons.c` in the Wine source). `patch-hwheel.py` stops the build if it doesn't recognize the new `win32u.so`. Check `process_mouse_message` in `dlls/win32u/message.c`: if it now treats `WM_MOUSEHWHEEL` like `WM_MOUSEWHEEL`, delete the patch. Otherwise update the byte patterns.

Before you commit:

```sh
nix fmt
nix build .#fl-studio      # also runs ShellCheck on fl.sh
nix flake check
./result/bin/fl --help
```

A build doesn't prove that FL works. For changes to the sandbox, prefix upgrades, audio or the shim, start FL and check it. Don't test against the user's real prefix without asking. A separate one needs both of these set, and a copy of a prefix at `$XDG_DATA_HOME/fl-studio/prefix`:

```sh
XDG_DATA_HOME=/path/to/test/data XDG_RUNTIME_DIR=/path/to/test/run ./result/bin/fl
```

It still shares `~/Music/FL Studio` with the real one.

Don't commit FL Studio files, plugins, samples, prefixes, logs or personal paths. When you add a workaround, write down the symptom, the cause and how you checked it.
