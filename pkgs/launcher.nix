# `fl` command, desktop entry and .flp file type for FL Studio under wine-fl.
# FL itself and its plugins live in ~/.local/share/fl-studio, not the store.
{
  lib,
  runCommandCC,
  writeShellApplication,
  symlinkJoin,
  makeDesktopItem,
  writeTextDir,
  wine-fl,
  bubblewrap,
  cabextract,
  coreutils,
  curl,
  file,
  findutils,
  gawk,
  gnugrep,
  gnused,
  icoutils,
  libx11,
  libxcursor,
  libxext,
  libxi,
  noto-fonts-cjk-sans-static,
  pipewire,
  procps,
  rsync,
  unzip,
  util-linux,
  winetricks,
}:

let
  xfixups =
    runCommandCC "fl-xfixups"
      {
        buildInputs = [
          libx11
          libxcursor
          libxext
          libxi
        ];
      }
      ''
        mkdir -p "$out/lib"
        $CC -shared -fPIC -O2 -Wall -Werror -o "$out/lib/xfixups.so" ${./xfixups.c} -lX11 -lXext -lXi
      '';

  fl = writeShellApplication {
    name = "fl";
    runtimeInputs = [
      bubblewrap
      cabextract # winetricks
      coreutils
      curl
      file
      findutils
      gawk # winetricks
      gnugrep
      gnused
      icoutils
      pipewire
      procps
      rsync
      unzip
      util-linux
      winetricks
    ];
    runtimeEnv = {
      WINE_FL = "${wine-fl}";
      XFIXUPS = "${xfixups}/lib/xfixups.so";
      CJK_FONT = "${noto-fonts-cjk-sans-static}/share/fonts/opentype/noto-cjk/NotoSansCJK-Regular.ttc";
    };
    text = builtins.readFile ./fl.sh;
  };

  desktop = makeDesktopItem {
    name = "fl-studio";
    desktopName = "FL Studio";
    comment = "Digital audio workstation";
    exec = "fl %f";
    icon = "fl-studio";
    startupWMClass = "fl64.exe";
    mimeTypes = [ "application/x-flstudio-project" ];
    categories = [
      "AudioVideo"
      "Audio"
      "Sequencer"
    ];
  };

  mime = writeTextDir "share/mime/packages/fl-studio.xml" ''
    <?xml version="1.0" encoding="UTF-8"?>
    <mime-info xmlns="http://www.freedesktop.org/standards/shared-mime-info">
      <mime-type type="application/x-flstudio-project">
        <comment>FL Studio project</comment>
        <magic><match type="string" offset="0" value="FLhd"/></magic>
        <glob pattern="*.flp"/>
      </mime-type>
    </mime-info>
  '';
in
symlinkJoin {
  name = "fl-studio-launcher";
  paths = [
    fl
    desktop
    mime
  ];
  meta = {
    description = "Runs FL Studio and Windows plugins in a sandboxed Wine prefix";
    platforms = [ "x86_64-linux" ];
    mainProgram = "fl";
    license = lib.licenses.mit;
  };
}
