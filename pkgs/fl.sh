# fl: run FL Studio and its Windows plugins in one sandboxed Wine prefix.
# Built by launcher.nix, which provides WINE_FL, CJK_FONT and PATH.

root="${XDG_DATA_HOME:-$HOME/.local/share}/fl-studio"
prefix="$root/prefix"
drive="$prefix/drive_c"
snapshots="$root/snapshots"
cache="$root/cache"
music="$HOME/Music/FL Studio"
run="${XDG_RUNTIME_DIR:?}/fl-studio"
winuser=steamuser
webview_url="https://go.microsoft.com/fwlink/?linkid=2124701"

online=0
extra=()

say() { printf '\033[1m%s\033[0m\n' "$*"; }
warn() { printf '\033[33m%s\033[0m\n' "$*" >&2; }
die() {
  printf '\033[31m%s\033[0m\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
fl [SONG.flp]         start FL Studio (offline)
fl --online ...       any command below, or FL itself, with network access
fl adopt PREFIX       clone an existing Wine prefix and repair it
fl setup              create an empty prefix
fl add FILE           install FL or a plugin (.exe .msi .vst3 .dll .clap .zip)
fl add-pack PATH      add a sample pack (folder or .zip)
fl plugins            list plugins and anything they are missing
fl scan               open FL's plugin manager to find new plugins
fl runtime VERB       install a Windows component (vcrun2022, d3dcompiler_47, dotnet48, webview2)
fl snapshot [NAME]    save the prefix
fl restore [NAME]     go back to a snapshot (the newest one by default)
fl doctor             check the setup
fl wine ARGS          run any Wine command in the prefix
fl kill               stop everything in the prefix
EOF
}

# ---------------------------------------------------------------- sandbox

# FL and its plugins see their prefix, the music folder, display, GPU, sound
# and MIDI; the rest of $HOME stays hidden. One sandbox holds a whole Wine
# session, wineserver included: Wine processes in different sandboxes cannot
# reach each other's memory, which kills WebView2 and breaks copy protection.
# While a session runs, further commands join it.
#
# A session ends when its command and every joined one have finished and Wine
# has had $linger seconds to stop; wineserver writes the registry as it does.
# Joined commands hold session.lock shared, so FL reopened right after closing
# is not killed by the first FL's cleanup. session.closed means too late to join.
linger=10

session_pid() {
  local pid
  pid=$(sed -n 's/.*"child-pid": *\([0-9]*\).*/\1/p' "$run/session" 2>/dev/null) || return 1
  [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null && printf '%s' "$pid"
}

sandbox() {
  local uid runtime net=(--unshare-net) binds=() d pid vars env lock status=0
  uid=$(id -u)
  env=$(type -P env)
  runtime="/run/user/$uid"
  vars=(
    HOME="$HOME" USER="$winuser" LOGNAME="$winuser" PATH="$WINE_FL/bin:$PATH"
    LANG="${LANG:-en_US.UTF-8}" DISPLAY="${DISPLAY:-}" XDG_RUNTIME_DIR="$runtime"
    XDG_CONFIG_HOME="$root/config" XDG_CACHE_HOME="$cache" XCURSOR_SIZE="${XCURSOR_SIZE:-24}"
    WINEPREFIX="$prefix" WINEDEBUG="${WINEDEBUG:-fixme-all}"
    WINEDLLOVERRIDES="${FL_DLLOVERRIDES:-winemenubuilder.exe=d}" LD_PRELOAD="$XFIXUPS"
  )
  if pid=$(session_pid); then
    exec {lock}>>"$root/session.lock"
    flock -s "$lock"
    if [[ ! -e "$root/session.closed" ]] && kill -0 "$pid" 2>/dev/null; then
      nsenter --target "$pid" --user --mount --pid --net --ipc --uts --preserve-credentials \
        --wdns="$prefix" -- "$env" -i "${vars[@]}" "$@" {lock}>&- || status=$?
      exec {lock}>&-
      return "$status"
    fi
    exec {lock}>&-
    while kill -0 "$pid" 2>/dev/null; do sleep 0.1; done
  fi

  mkdir -p "$run" "$root/config" "$cache" "$music"
  chmod 700 "$run"
  rm -f "$root/session.closed"
  if ((online)); then
    net=()
    binds+=(--ro-bind-try /run/systemd/resolve /run/systemd/resolve)
  fi
  for d in /dev/dri /dev/snd; do binds+=(--dev-bind-try "$d" "$d"); done
  for d in pipewire-0 pulse; do binds+=(--bind-try "$runtime/$d" "$runtime/$d"); done

  # shellcheck disable=SC2016 # expanded inside the sandbox
  bwrap \
    --unshare-user --unshare-pid --unshare-ipc --unshare-uts --unshare-cgroup-try "${net[@]}" \
    --die-with-parent --new-session --info-fd 8 \
    --ro-bind /nix /nix --ro-bind /etc /etc --ro-bind /sys /sys \
    --ro-bind-try /bin /bin --ro-bind-try /usr /usr \
    --ro-bind-try /run/opengl-driver /run/opengl-driver \
    --ro-bind-try /run/current-system /run/current-system \
    --proc /proc --dev /dev \
    --tmpfs /tmp --ro-bind-try /tmp/.X11-unix /tmp/.X11-unix \
    --tmpfs "$HOME" --dir "$runtime" \
    --bind "$root" "$root" --bind "$music" "$music" \
    "${binds[@]}" "${extra[@]}" --chdir "$prefix" \
    "$env" -i "${vars[@]}" "$BASH" -c '
      linger=$1 root=$2
      shift 2
      "$@"
      status=$?
      while :; do
        flock "$root/session.lock" true
        timeout "$linger" wineserver -w
        stopped=$?
        exec 9>>"$root/session.lock"
        flock -n 9 && break
        exec 9>&-
      done
      touch "$root/session.closed"
      ((stopped == 0)) || wineserver -k 9>&-
      exit "$status"
    ' fl-session "$linger" "$root" "$@" 8>"$run/session"
}

wine_() { sandbox wine "$@"; }

# Applies registry settings from stdin (.reg syntax without the header).
reg_import() {
  mkdir -p "$cache"
  {
    printf 'Windows Registry Editor Version 5.00\n\n'
    cat
  } >"$cache/settings.reg"
  wine_ regedit /S "$(winpath "$cache/settings.reg")"
}

need_prefix() { [[ -f "$prefix/system.reg" ]] || die "No FL prefix yet. Run: fl adopt PREFIX, or fl setup"; }
need_display() { [[ -n "${DISPLAY:-}" ]] || die "DISPLAY is not set; run this inside the desktop session."; }
need_stopped() { ! session_pid >/dev/null || die "FL is running. Close it first."; }

# Newest installed FL, as a Unix path.
fl_dir() {
  local d v best=0 newest=
  for d in "$drive/Program Files/Image-Line/FL Studio "*/; do
    [[ -f "${d}FL64.exe" ]] || continue
    v="${d%/}"
    v="${v##* }"
    [[ "$v" =~ ^[0-9]+$ ]] || continue
    # Version numbers went from 21 to 2024.
    ((v = 10#$v, v < 100)) && ((v += 2000))
    ((v > best)) && best=$v newest="${d%/}"
  done
  [[ -n "$newest" ]] && printf '%s\n' "$newest"
}

# Windows spelling of a path, as FL stores it in projects: C: for the prefix,
# and FL's own user folder for ~/Music/FL Studio.
winpath() {
  local p="$1"
  case "$p" in
  "$music"/*) p="C:/users/$winuser/Documents/Image-Line/FL Studio${p#"$music"}" ;;
  "$drive"/*) p="C:${p#"$drive"}" ;;
  *) p="Z:$p" ;;
  esac
  printf '%s' "${p//\//\\}"
}

# -------------------------------------------------------------- snapshots

list_snapshots() { find "$snapshots" -mindepth 1 -maxdepth 1 -type d ! -name '*.partial' 2>/dev/null | sort; }

# Unchanged files are hard links between snapshots, never to the live prefix,
# so nothing FL writes can reach into one.
snapshot() {
  local name last link=()
  name="$(date +%Y%m%d-%H%M%S)${1:+-$1}"
  mkdir -p "$snapshots"
  last=$(list_snapshots | tail -1)
  [[ -n "$last" ]] && link=(--link-dest="$last")
  say "Saving snapshot $name"
  rsync -a "${link[@]}" "$prefix/" "$snapshots/$name.partial/"
  mv "$snapshots/$name.partial" "$snapshots/$name"
  list_snapshots | head -n -5 | while read -r old; do
    find "$old" -type d ! -perm -200 -exec chmod u+w {} +
    rm -rf "$old"
  done
}

restore() {
  local from
  need_stopped
  from=$(list_snapshots | grep -F -- "${1:-}" | tail -1) || true
  [[ -n "$from" ]] || die "No such snapshot. Available: $(list_snapshots | xargs -r -n1 basename | paste -sd' ')"
  say "Restoring $(basename "$from")"
  mkdir -p "$prefix"
  rsync -a --delete "$from/" "$prefix/"
}

# ---------------------------------------------------------------- upkeep

# Wine upgrades a prefix when wine.inf's timestamp changes. Every file in the
# Nix store has the same timestamp, so that never happens on NixOS; compare
# the Wine store path instead. Files Wine copied from the store are read-only
# and block the upgrade, and the upgrade may replace Microsoft's C++ runtime
# with Wine's own.
upgrade_prefix() {
  local stamp="$prefix/.fl-wine" keep="$root/vcrun" d f
  [[ "$(cat "$stamp" 2>/dev/null)" == "$WINE_FL" ]] && return
  need_display
  [[ -f "$stamp" ]] && snapshot before-wine-upgrade
  say "Updating the prefix for $("$WINE_FL/bin/wine" --version)"
  chmod -R u+w "$drive/windows"
  rm -rf "$keep"
  for d in system32 syswow64; do
    mkdir -p "$keep/$d"
    for f in "$drive/windows/$d/"{msvcp140,vcruntime140,concrt140,vccorlib140}*.dll; do
      [[ -f "$f" ]] && ! grep -q 'Wine builtin DLL' "$f" && cp -p "$f" "$keep/$d/"
    done
  done
  linger=180 sandbox wineboot -u
  cp -rp "$keep/." "$drive/windows/"
  rm -rf "$keep"
  chmod -R u+w "$drive/windows"
  # A .NET override left by another launcher, without the .NET files behind
  # it, stops every .NET installer. Wine's own loader uses the bundled Mono.
  if grep -q '^"\*\?mscoree"="native' "$prefix/user.reg" && grep -q 'Wine builtin DLL' "$drive/windows/system32/mscoree.dll"; then
    wine_ reg delete 'HKCU\Software\Wine\DllOverrides' /v mscoree /f >/dev/null || true
    linger=180 sandbox wineboot -u
  fi
  install -m644 "$WINE_FL/lib/wine/x86_64-windows/pipeasio64.dll" "$drive/windows/system32/pipeasio64.dll"
  wine_ regsvr32 /s 'C:\windows\system32\pipeasio64.dll' || warn "PipeASIO did not register."
  printf '%s' "$WINE_FL" >"$stamp"
}

has_webview() {
  [[ -n $(find "$drive/Program Files (x86)/Microsoft/EdgeWebView/Application" \
    -maxdepth 2 -name msedgewebview2.exe -print -quit 2>/dev/null) ]]
}

install_webview() {
  local exe="$cache/webview2.exe"
  if ! has_webview; then
    mkdir -p "$cache"
    if [[ ! -s "$exe" ]]; then
      say "Downloading Microsoft WebView2"
      curl -fL --progress-bar -o "$exe.part" "$webview_url"
      mv "$exe.part" "$exe"
    fi
    say "Installing WebView2 (about a minute)"
    linger=60 sandbox timeout 300 wine "$(winpath "$exe")" /silent /install || true
    has_webview || warn "WebView2 did not install. Plugins with web interfaces will not draw."
  fi
  # Version win8: later ones make Chromium insist on DirectComposition.
  # Software compositing survives being embedded in FL; SwiftShader keeps
  # WebGL for plugins that draw with it. The updater services never exit,
  # which would keep the session running.
  reg_import <<'EOF'
[HKEY_CURRENT_USER\Software\Wine\AppDefaults\msedgewebview2.exe]
"Version"="win8"

[HKEY_LOCAL_MACHINE\Software\Policies\Microsoft\Edge\WebView2\AdditionalBrowserArguments]
"FL64.exe"="--disable-direct-composition --disable-gpu-compositing --use-angle=swiftshader --enable-unsafe-swiftshader"

[HKEY_LOCAL_MACHINE\System\CurrentControlSet\Services\edgeupdate]
"Start"=dword:00000004

[HKEY_LOCAL_MACHINE\System\CurrentControlSet\Services\edgeupdatem]
"Start"=dword:00000004
EOF
}

# Wine locks the pointer into a fullscreen window, as games want. FL's menus
# are windows of their own, so the pointer sometimes could not reach them.
free_pointer() {
  grep -A9 '^\[Software\\\\Wine\\\\X11 Driver\]' "$prefix/user.reg" | grep -q '^"GrabPointer"=' && return
  reg_import <<'EOF'
[HKEY_CURRENT_USER\Software\Wine\X11 Driver]
"GrabPointer"="N"
EOF
}

# Settings FL needs once per installed version; later changes made in FL win.
seed_versions() {
  local d v key icons="${XDG_DATA_HOME:-$HOME/.local/share}/icons/hicolor/256x256/apps"
  for d in "$drive/Program Files/Image-Line/FL Studio "*/; do
    [[ -f "${d}FL64.exe" ]] || continue
    v=$(basename "$d")
    v="${v##* }"
    v="${v: -2}"
    [[ -e "$root/seeded/$v" ]] && continue
    say "Applying settings for FL Studio $v"
    key="HKEY_CURRENT_USER\\Software\\Image-Line\\FL Studio $v\\Devices"
    # PipeWire's internal sequencer ports cannot be opened; FL stacks modal
    # errors over its menus when it tries.
    reg_import <<EOF
[$key\\MIDI input\\PipeWire-System - input]
"Enabled"="0"

[$key\\MIDI input\\PipeWire-RT-Event - input]
"Enabled"="0"

[$key\\Audio output]
"Device name"="1PipeASIO"
"Sample rate"="48000"
EOF
    # FL's own icon for the menu entry.
    mkdir -p "$root/seeded" "$icons"
    if wrestool -x -t14 "${d}FL64.exe" >"$cache/fl.ico" 2>/dev/null; then
      icotool -x -w 256 -o - "$cache/fl.ico" >"$icons/fl-studio.png" 2>/dev/null || rm -f "$icons/fl-studio.png"
    fi
    touch "$root/seeded/$v"
  done
}

# FL's user folder and packs live in ~/Music/FL Studio, linked back to where
# FL and saved projects expect them.
link_music() {
  local docs="$drive/users/$winuser/Documents" home packs p name
  home="$docs/Image-Line/FL Studio"
  mkdir -p "$music/Packs"
  if [[ -L "$docs" ]]; then
    rm "$docs"
  fi
  mkdir -p "$docs/Image-Line"
  if [[ -d "$home" && ! -L "$home" ]]; then
    rsync -a --ignore-existing "$home/" "$music/"
    mv "$home" "$home.moved"
  fi
  [[ -L "$home" ]] || ln -s "$music" "$home"

  for packs in "$drive/Program Files/Image-Line/FL Studio "*/Data/Patches/Packs; do
    [[ -d "$packs" ]] || continue
    for p in "$music/Packs"/*/; do
      [[ -d "$p" ]] || continue
      name=$(basename "$p")
      [[ -e "$packs/$name" || -L "$packs/$name" ]] || ln -s "$music/Packs/$name" "$packs/$name"
    done
  done
}

# Packs the user added inside FL's program folder. Folders FL ships are listed
# so they stay with FL.
move_packs() {
  local packs p name
  for packs in "$drive/Program Files/Image-Line/FL Studio "*/Data/Patches/Packs; do
    [[ -d "$packs" ]] || continue
    for p in "$packs"/*/; do
      p="${p%/}"
      name=$(basename "$p")
      [[ -L "$p" ]] && continue
      case "$name" in
      Drums | "Drums (ModeAudio)" | FLEX | Instruments | Legacy | Loops | Risers | SFX | Shapes | Vocals) continue ;;
      esac
      [[ -e "$music/Packs/$name" ]] && continue
      say "Moving pack: $name"
      mkdir -p "$music/Packs"
      mv "$p" "$music/Packs/$name"
      ln -s "$music/Packs/$name" "$p"
    done
  done
}

finish_prefix() {
  local link fonts="$drive/windows/Fonts"
  # Only C: and the sandbox's own root; Bottles also maps disks and ports.
  for link in "$prefix/dosdevices/"*; do
    case "$(basename "$link")" in c: | z:) ;; *) rm -f "$link" ;; esac
  done
  upgrade_prefix
  mkdir -p "$fonts"
  # FL loads this font by file name for sharps and flats.
  [[ -e "$fonts/msgothic.ttc" ]] || install -m644 "$CJK_FONT" "$fonts/msgothic.ttc"
  move_packs
  link_music
  mkdir -p "$root/config/pipeasio"
  if [[ ! -e "$root/config/pipeasio/config.ini" ]]; then
    # 256 samples dropped out with a real project on the test laptop.
    printf '[pipeasio]\nbuffer_size=512\nfixed_buffer_size=1\n' >"$root/config/pipeasio/config.ini"
  fi
  install_webview
  free_pointer
  seed_versions
}

adopt() {
  local from size free
  [[ -n "${1:-}" && -f "$1/system.reg" ]] || die "Usage: fl adopt PREFIX (a folder containing system.reg)"
  [[ ! -e "$prefix" ]] || die "$prefix already exists."
  need_display
  from=$(realpath "$1")
  ! pgrep -u "$(id -u)" -x wineserver >/dev/null || die "Wine is running. Close Windows programs first."
  size=$(du -s --block-size=1M "$from" | cut -f1)
  free=$(df --output=avail --block-size=1M "$HOME" | tail -1)
  ((free > size + 5000)) || die "Need $((size + 5000)) MB free, have $free MB."
  say "Copying $from ($size MB)"
  mkdir -p "$root"
  rsync -a --info=progress2 "$from/" "$prefix.partial/"
  mv "$prefix.partial" "$prefix"
  finish_prefix
  say "Done. Start it with: fl"
}

setup() {
  [[ ! -e "$prefix" ]] || die "$prefix already exists."
  need_display
  mkdir -p "$prefix"
  say "Creating an empty prefix"
  linger=180 FL_DLLOVERRIDES='mshtml=;winemenubuilder.exe=d' sandbox wineboot -i
  finish_prefix
  say "Done. Install FL with: fl add INSTALLER.exe"
}

# --------------------------------------------------------------- plugins

vst3_dir="$drive/Program Files/Common Files/VST3"
clap_dir="$drive/Program Files/Common Files/CLAP"
# The first one is where `fl add` copies; FL searches it by default.
vst2_dirs=(
  "$drive/Program Files/Common Files/VST2"
  "$drive/Program Files/VSTPlugins"
  "$drive/Program Files/Steinberg/VSTPlugins"
  "$drive/Program Files (x86)/VSTPlugins"
)

plugin_files() {
  local d
  for d in "$vst3_dir" "$clap_dir"; do
    [[ -d "$d" ]] && find "$d" -type f \( -iname '*.vst3' -o -iname '*.clap' \)
  done
  for d in "${vst2_dirs[@]}"; do
    [[ -d "$d" ]] && find "$d" -type f -iname '*.dll'
  done
  true
}

is_32bit() { file -b "$1" | grep -q '80386'; }

# DLLs a plugin links to that neither the prefix nor its own folder has.
missing_dlls() {
  local file="$1" sys=system32 dll
  is_32bit "$file" && sys=syswow64
  "$WINE_FL/bin/winedump" -j import "$file" 2>/dev/null |
    sed -n 's/^ *offset [0-9a-f]* \(.*\.[dD][lL][lL]\).*/\1/p' | sort -fu |
    while read -r dll; do
      case "${dll,,}" in api-ms-* | ext-ms-*) continue ;; esac
      [[ -n $(find "$drive/windows/$sys" "$(dirname "$file")" -maxdepth 1 -iname "$dll" -print -quit) ]] ||
        printf '%s\n' "${dll,,}"
    done
}

describe() {
  local file="$1" bits=64 notes=() missing
  if is_32bit "$file"; then
    bits=32
    notes+=("if it freezes FL, turn on External window")
  fi
  if grep -qa 'CoreWebView2' "$file"; then
    if has_webview; then notes+=("web interface"); else notes+=("needs WebView2: fl runtime webview2"); fi
  fi
  missing=$(missing_dlls "$file" | paste -sd' ')
  [[ -n "$missing" ]] && notes+=("missing: $missing")
  printf '  %-34s %s-bit  %s\n' "$(basename "$file")" "$bits" "$(
    IFS=';'
    echo "${notes[*]}"
  )"
}

list_plugins() {
  need_prefix
  local f
  while read -r f; do describe "$f"; done < <(plugin_files | sort -f)
}

runtime() {
  need_prefix
  need_stopped
  [[ $# -gt 0 ]] || die "Usage: fl runtime VERB (vcrun2022, d3dcompiler_47, dotnet48, corefonts, webview2)"
  if [[ "$1" == webview2 ]]; then
    install_webview
    return
  fi
  online=1
  linger=60
  sandbox env WINE="$WINE_FL/bin/wine" WINESERVER="$WINE_FL/bin/wineserver" winetricks -q "$@"
}

# Installs what new plugins link to but the prefix lacks.
fix_missing() {
  local all verbs=()
  all=$(for f in "$@"; do missing_dlls "$f"; done | sort -u)
  grep -qE '^(msvcp140|vcruntime140|concrt140|mfc140)' <<<"$all" && verbs+=(vcrun2022)
  grep -qE '^(msvcp120|msvcr120|mfc120)' <<<"$all" && verbs+=(vcrun2013)
  grep -qE '^(msvcp100|msvcr100|mfc100)' <<<"$all" && verbs+=(vcrun2010)
  grep -qE '^mfc90' <<<"$all" && verbs+=(vcrun2008)
  grep -qE '^d3dx9' <<<"$all" && verbs+=(d3dx9)
  if ((${#verbs[@]})); then
    say "Installing missing components: ${verbs[*]}"
    (runtime "${verbs[@]}") || warn "Some components failed to install."
  fi
}

copy_plugin() {
  local src="$1" dest
  case "${src,,}" in
  *.vst3) dest="$vst3_dir" ;;
  *.clap) dest="$clap_dir" ;;
  *.dll) dest="${vst2_dirs[0]}" ;;
  *) return 1 ;;
  esac
  mkdir -p "$dest"
  cp -r "$src" "$dest/"
  say "Copied $(basename "$src")"
}

add() {
  local file name before after new=() f tmp found=0
  need_prefix
  need_stopped
  [[ -n "${1:-}" && -e "$1" ]] || die "Usage: fl add FILE [INSTALLER ARGS]"
  file=$(realpath "$1")
  shift
  name=$(basename "$file")
  snapshot "before-$(tr -c '[:alnum:]\n' - <<<"$name" | cut -c1-40)"
  before=$(plugin_files | sort)

  case "${file,,}" in
  *.exe | *.msi)
    need_display
    # The installer can read its own folder, for the data files beside it.
    extra=(--ro-bind "$(dirname "$file")" /installer)
    linger=60
    say "Running $name"
    if [[ "${file,,}" == *.msi ]]; then
      wine_ msiexec /i "Z:\\installer\\$name" "$@" || warn "The installer reported an error."
    else
      wine_ "Z:\\installer\\$name" "$@" || warn "The installer reported an error."
    fi
    linger=10
    extra=()
    ;;
  *.zip)
    tmp=$(mktemp -d)
    unzip -q "$file" -d "$tmp"
    # A .vst3 is a file or a folder; do not descend into the folder kind.
    while IFS= read -r -d '' f; do
      copy_plugin "$f" && found=1
    done < <(find "$tmp" -name __MACOSX -prune -o \( -iname '*.vst3' -prune -o -iname '*.clap' -o -iname '*.dll' \) -print0)
    if ((!found)); then
      find "$tmp" -iname '*.exe' -printf 'Found an installer in the zip: %P\n'
      rm -rf "$tmp"
      die "No plugin files in this zip. Unzip it and run fl add on the installer."
    fi
    rm -rf "$tmp"
    ;;
  *) copy_plugin "$file" || die "Don't know how to add $name" ;;
  esac

  seed_versions
  move_packs
  link_music
  after=$(plugin_files | sort)
  while read -r f; do [[ -n "$f" ]] && new+=("$f"); done < <(comm -13 <(echo "$before") <(echo "$after"))
  if ((${#new[@]})); then
    fix_missing "${new[@]}"
    say "New plugins:"
    for f in "${new[@]}"; do describe "$f"; done
    say "Next: fl scan, then star them in FL to put them in the ADD menu."
  else
    say "No new plugin files appeared."
  fi
  echo "Undo with: fl restore"
}

add_pack() {
  local src name
  [[ -n "${1:-}" && -e "$1" ]] || die "Usage: fl add-pack FOLDER_OR_ZIP"
  src=$(realpath "$1")
  name=$(basename "$src")
  name="${name%.[zZ][iI][pP]}"
  mkdir -p "$music/Packs"
  [[ ! -e "$music/Packs/$name" ]] || die "A pack named $name already exists."
  if [[ -d "$src" ]]; then
    cp -r "$src" "$music/Packs/$name"
  else
    unzip -q "$src" -d "$music/Packs/$name"
  fi
  [[ -d "$drive" ]] && link_music
  say "Added $name"
}

scan() {
  local dir
  need_prefix
  need_display
  dir=$(fl_dir) || die "FL is not installed."
  say "Press \"Find installed plugins\", then close the window."
  wine_ "$(winpath "$dir/System/Tools/Plugin Manager/PluginManager.exe")"
}

# ------------------------------------------------------------------- run

launch() {
  local dir song=() file log pid
  need_prefix
  need_display
  dir=$(fl_dir) || die "FL is not installed. Run: fl add INSTALLER.exe"
  if [[ -n "${1:-}" ]]; then
    [[ -f "$1" ]] || die "No such file: $1"
    file=$(realpath "$1")
    if [[ "$file" != "$music/"* ]]; then
      # The sandbox can't see other folders.
      mkdir -p "$music/Projects/Imported"
      cp --update=none "$file" "$music/Projects/Imported/"
      file="$music/Projects/Imported/$(basename "$file")"
      say "Copied the project to $file"
    fi
    song=("$(winpath "$file")")
  fi

  if pid=$(session_pid) && ! pgrep -x FL64.exe --ns "$pid" --nslist pid >/dev/null; then
    # FL was closed a moment ago. Joining what is left of its session would
    # skip the settings and Wine upgrade below, so let it end.
    for _ in {1..150}; do
      session_pid >/dev/null || break
      sleep 0.1
    done
  fi
  if session_pid >/dev/null; then
    # Hand the file to the running FL.
    wine_ "$(winpath "$dir/FL64.exe")" "${song[@]}"
    return
  fi
  upgrade_prefix
  free_pointer
  seed_versions
  link_music
  mkdir -p "$root/log"
  log="$root/log/fl.log"
  [[ -f "$log" ]] && mv "$log" "$log.old"
  wine_ "$(winpath "$dir/FL64.exe")" "${song[@]}" >"$log" 2>&1 || warn "FL exited with an error; see $log"
}

doctor() {
  local bad=0 dir rate
  check() {
    if eval "$2"; then
      printf '\033[32mok\033[0m    %s\n' "$1"
    else
      printf '\033[31mfail\033[0m  %s\n      %s\n' "$1" "$3"
      bad=1
    fi
  }
  # shellcheck disable=SC2016 # evaluated by check
  {
    check "display" '[[ -n "${DISPLAY:-}" ]]' "Run inside the desktop session."
    check "prefix" '[[ -f "$prefix/system.reg" ]]' "Run fl adopt PREFIX or fl setup."
    check "prefix matches $(basename "$WINE_FL")" '[[ "$(cat "$prefix/.fl-wine" 2>/dev/null)" == "$WINE_FL" ]]' "It updates the next time FL starts."
    check "FL Studio" 'fl_dir >/dev/null' "Run fl add INSTALLER.exe."
    check "PipeASIO driver" 'grep -q "ASIO.*PipeASIO" "$prefix/system.reg"' "Run fl wine regsvr32 pipeasio64.dll."
    check "WebView2" 'has_webview' "Run fl runtime webview2."
    check "projects linked" '[[ -L "$drive/users/$winuser/Documents/Image-Line/FL Studio" ]]' "They relink the next time FL starts."
    check "sandbox hides your home folder" 'sandbox test ! -e "$HOME/.ssh"' "Do not run FL; the sandbox is not working."
    check "sound server" '[[ -S "$XDG_RUNTIME_DIR/pipewire-0" ]]' "PipeWire is not running."
  }
  dir=$(fl_dir) && echo "      $dir"
  rate=$(pw-metadata -n settings 0 clock.rate 2>/dev/null | sed -n "s/.*value:'\([0-9]*\)'.*/\1/p" | head -1) || true
  echo "      PipeWire rate: ${rate:-unknown}; buffer: $(sed -n 's/^buffer_size=//p' "$root/config/pipeasio/config.ini" 2>/dev/null)"
  return "$bad"
}

while [[ "${1:-}" == --online ]]; do
  online=1
  shift
done

cmd="${1:-}"
case "$cmd" in
-h | --help | help) usage ;;
adopt | setup | add | scan | runtime | snapshot | restore | doctor)
  shift
  if [[ "$cmd" == snapshot ]]; then
    need_prefix
    need_stopped
  fi
  "$cmd" "$@"
  ;;
add-pack) add_pack "${2:-}" ;;
plugins) list_plugins ;;
wine)
  shift
  need_prefix
  wine_ "$@"
  ;;
kill)
  if pid=$(session_pid); then
    # The session dies under the joined command; bash would report that.
    { sandbox wineserver -k || true; } 2>/dev/null
    sleep 1
    kill -9 "$pid" 2>/dev/null || true
    # A start right after this must not join the dying session.
    while session_pid >/dev/null; do sleep 0.1; done
    rm -f "$run/session"
  fi
  ;;
-*) die "Unknown option: $cmd (see fl --help)" ;;
*) launch "$cmd" ;;
esac
