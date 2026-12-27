# FLNix

FL Studio and Windows VST plugins on NixOS, through one command called `fl`.

It uses a patched Wine made for FL ([wine-fl](https://github.com/Bungeetaco/wine-fl)), sends audio straight to PipeWire with [PipeASIO](https://github.com/M0n7y5/pipeasio), and keeps FL in a sandbox where it can't read the rest of your home folder.

FL Studio is not included. You need your own copy from [Image-Line](https://www.image-line.com/fl-studio/download), which doesn't support Linux.

So far this has been tested on one laptop: NixOS unstable, niri, a 2x scaled screen, Intel graphics. FL Studio 2025 came over from an existing Wine prefix with `fl adopt`. `fl setup` was tested too, but running Image-Line's installer in the new prefix wasn't. Reports from other setups are welcome.

## Using an AI agent

If you want an AI coding agent to set this up or fix it for you, point it at this repo and tell it to read [`AGENTS.md`](AGENTS.md) first. That file has the install steps, what to ask you before doing, how to check that each step worked, and how to diagnose the common problems. Something like:

> Set up FL Studio on my machine with https://github.com/nunera/FLNix. Read AGENTS.md first and follow it.

## Install

Try it without installing:

```sh
nix run github:nunera/FLNix -- --help
```

With Home Manager, in your flake:

```nix
{
  inputs.flnix.url = "github:nunera/FLNix";

  # in your Home Manager configuration
  imports = [ inputs.flnix.homeManagerModules.default ];
}
```

There is also `overlays.default`, if you want the packages built against your own nixpkgs.

On niri, add the rules from [`niri/fl-studio.kdl`](niri/fl-studio.kdl). Menus and the plugin picker misbehave without them.

## Set up FL

Starting fresh:

```sh
fl setup
fl add ~/Downloads/flstudio_installer.exe
fl
```

If FL already works in a Wine prefix or a Bottles bottle, copy that instead. The original is only read:

```sh
fl adopt ~/.local/share/bottles/bottles/YourBottle
```

Sign-in needs network access, so use `fl --online` the first time. After that `fl` starts FL offline.

In FL's audio settings, turn off "Mix in buffer switch". PipeASIO's docs say it causes crackling.

## Plugins

```sh
fl add ~/Downloads/some-plugin.exe   # also .msi .vst3 .clap .dll .zip
fl scan                              # press "Find installed plugins"
fl restore                           # undo, if it went badly
```

`fl add` saves a snapshot first, then lists the new plugins and any DLLs they are missing. Star a plugin in FL to get it into the ADD menu. Until then it is under ADD > More plugins.

Use the Windows build of a plugin. Linux VSTs don't load in FL.

What was tested here:

| Plugin | Result |
|---|---|
| Dexed (VST3 and CLAP) | Installs, scans and opens |
| Kilohearts Phase Plant | Works, menus included |
| Other Kilohearts effects | All pass FL's scan |
| imagiro piano 2.2 | Broken: no text, and closing it crashes FL |

[fl-studio-linux](https://github.com/y-essine/fl-studio-linux/blob/main/docs/PLUGINS.md) keeps a longer list of reports. Native Access and iZotope's installer often fail under Wine whatever you do.

## Where things live

| Path | Contents |
|---|---|
| `~/Music/FL Studio` | Projects, presets, and sample packs in `Packs/` |
| `~/.local/share/fl-studio/prefix` | Wine prefix with FL and its plugins |
| `~/.local/share/fl-studio/snapshots` | The last five snapshots |
| `~/.local/share/fl-studio/config/pipeasio/config.ini` | Audio buffer size |

The buffer defaults to 512 samples, about 11 ms at 48 kHz. 256 dropped out on the test laptop.

The first snapshot is a full copy of the prefix, so leave some disk space for it. Later ones only store what changed.

## Bugs this works around

These may save you some time even if you never use this repo.

### Menus select the wrong item on niri

FL's main window asks for fullscreen. If niri tiles it under a bar, FL still thinks it starts at the top left of the screen. When a menu would run off the bottom, niri slides it up, and Wine keeps testing the pointer against the old position.

In both pictures the pointer is on "Windows shell menu". Left is tiled, right is fullscreen:

![Tiled: the wrong item is highlighted](docs/img/tiled.png) ![Fullscreen: the right item is highlighted](docs/img/fullscreen.png)

Menus with enough room below them work either way, which makes it look random.

### Wine prefixes never upgrade on NixOS

Wine decides whether to upgrade a prefix by comparing the timestamp of its `wine.inf` with one saved in the prefix. Every file in the Nix store has the same timestamp, so the upgrade never runs. An old prefix ends up missing DLLs that newer Wine expects, and some installers crash.

Forcing it with `wineboot -u` helps, but files Wine once copied from the store are read-only, so parts of the upgrade fail. `fl` compares store paths instead and makes the files writable first. For your other prefixes:

```sh
chmod -R u+w "$WINEPREFIX/drive_c/windows"
wineboot -u
```

### Plugins with web interfaces are blank

They need Microsoft's WebView2, whose installer crashed on a stale prefix like the one above. `fl` installs it from the offline package and tells it that it runs on Windows 8, which stops it from requiring DirectComposition. The Windows 8 setting comes from [this guide](https://pr1v8.ca/posts/fl-studio-wine-plugins-ilok/).

If you sandbox Wine yourself, keep the whole session in one sandbox. With a separate bubblewrap call per command, WebView2 died.

### "The driver was not enabled" at startup

FL tries to open two of PipeWire's internal MIDI ports and fails. The error boxes stack up and block every click behind them. `fl` disables those two ports.

### Black box around the splash, oversized pointer

Both come from running through XWayland, and [`pkgs/xfixups.c`](pkgs/xfixups.c) handles them. Wine cuts transparent areas out of a window in a way that ends up black. FL also draws its pointers at double size for a 2x screen, and [xwayland-satellite doesn't scale them back down](https://github.com/Supreeeme/xwayland-satellite/issues/194).

![FL's splash with a transparent background](docs/img/splash.png)

### Sideways scrolling moves the wrong panel

Swipe sideways over the playlist and FL may switch patterns, scroll the browser, or do nothing. For vertical scrolling Wine passes on where the pointer is on the screen. For sideways scrolling it passes the position inside the window, so FL looks for the panel in the wrong place. [`pkgs/patch-hwheel.py`](pkgs/patch-hwheel.py) corrects that check in the prebuilt Wine.

### The pointer disappears after dragging a slider

FL hides the pointer during a drag and moves it to the opposite edge when it reaches the end of the screen. If you let go right after that jump on an audio clip's volume slider, FL doesn't show the pointer again. The same shim brings it back when you move the mouse with no button held.

### Dropdowns sometimes ignore the pointer

Wine locks the pointer into a fullscreen window, which suits games. FL's menus are windows of their own, so while that lock holds the pointer can't get onto them. Closing the plugin picker sets the lock. `fl` turns it off with Wine's `GrabPointer` setting.

### Dragging out of the plugin picker drops the plugin at once

FL closes the picker as soon as a drag starts. On Wayland a drag belongs to the window it started in, so closing that window releases the button. The shim keeps the picker as a single pixel until you let go. niri also puts the picker next to FL, which hides the place you want to drop on. One of the window rules floats it on top.

### Windows run away while you drag them

Drag FL's Welcome or Settings window and it shoots off, several times further than the pointer. niri measures the pointer from where it last placed the window, and XWayland adds where the window is now, so every move counts twice until niri catches up. During such a drag the shim follows XWayland's raw pointer motion instead, which doesn't depend on any window.

### The pointer flickers in FL Studio 2026

FL 2026 sets the standard arrow and then its own pointer every time the mouse moves. XWayland changes the pointer once per frame, so the arrow can stay up for a whole frame. The shim notices when a pointer keeps getting replaced right away and leaves it out.

## Sandbox limits

FL sees its prefix, `~/Music/FL Studio`, and your display, GPU, sound and MIDI devices. X11 programs can still watch other X11 windows, and access to PipeWire includes the microphone.

## Credits

- [wine-fl](https://github.com/Bungeetaco/wine-fl) by Bungeetaco. FLNix downloads the prebuilt release and pins its hash.
- [PipeASIO](https://github.com/M0n7y5/pipeasio) by M0n7y5.
- [fl-studio-linux](https://github.com/y-essine/fl-studio-linux) by y-essine, whose write-up explained the MIDI ports, the font FL loads by name, and the black boxes.

The code in this repo is MIT licensed. Wine, PipeASIO and FL Studio have their own licenses. This project isn't affiliated with Image-Line.
