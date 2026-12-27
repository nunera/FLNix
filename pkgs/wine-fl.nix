# Wine 11.23 with the FL Studio and VST plugin fixes from Bungeetaco/wine-fl.
# Upstream's prebuilt tarball, so nobody has to compile Wine. Only `fl` uses
# it; any other Wine on the system is left alone.
{
  lib,
  stdenv,
  fetchurl,
  autoPatchelfHook,
  pipeasio,
  python3Minimal,
  alsa-lib,
  cups,
  dbus,
  fontconfig,
  freetype,
  glib,
  gnutls,
  gst_all_1,
  krb5,
  libGL,
  libgcc,
  libpulseaudio,
  libusb1,
  libv4l,
  libx11,
  libxcomposite,
  libxcursor,
  libxext,
  libxfixes,
  libxi,
  libxinerama,
  libxkbcommon,
  libxrandr,
  libxrender,
  libxxf86vm,
  pipewire,
  SDL2,
  udev,
  vulkan-loader,
  wayland,
}:

let
  libs = [
    alsa-lib
    cups
    dbus
    fontconfig
    freetype
    glib
    gnutls
    gst_all_1.gstreamer
    gst_all_1.gst-plugins-base
    krb5
    libGL
    libgcc
    libpulseaudio
    libusb1
    libv4l
    libx11
    libxcomposite
    libxcursor
    libxext
    libxfixes
    libxi
    libxinerama
    libxkbcommon
    libxrandr
    libxrender
    libxxf86vm
    pipewire
    SDL2
    udev
    vulkan-loader
    wayland
  ];
  # The version Wine 11.23 asks for (dlls/appwiz.cpl/addons.c).
  mono = fetchurl {
    url = "https://dl.winehq.org/wine/wine-mono/11.3.0/wine-mono-11.3.0-x86.msi";
    hash = "sha256-3y38FmXCURiC58q9Vur9DAo9lOWn6G+Wknf2wYnUGNM=";
  };
in
stdenv.mkDerivation (finalAttrs: {
  pname = "wine-fl";
  version = "11.23-1";

  src = fetchurl {
    url = "https://github.com/Bungeetaco/wine-fl/releases/download/fl-studio-${finalAttrs.version}/wine-fl-${finalAttrs.version}-x86_64.tar.xz";
    hash = "sha256-c9E9CAWHb+5a6Wb/OmUfc3QnYl95JV2N+aik9S0sKuw=";
  };

  nativeBuildInputs = [
    autoPatchelfHook
    python3Minimal
  ];
  buildInputs = libs;

  # Wine opens most of these with dlopen from its own modules, where only the
  # calling module's RUNPATH counts, so every module carries the full list.
  appendRunpaths = [ (lib.makeLibraryPath libs) ];

  dontConfigure = true;
  dontBuild = true;
  # Most files are Windows binaries.
  dontStrip = true;

  # The bundled PipeASIO 1.7.0 is replaced by ours.
  installPhase = ''
    runHook preInstall
    mkdir -p "$out"
    cp -r bin lib share "$out/"
    rm "$out/bin/pipeasio-register"
    for half in x86_64-unix/pipeasio64.so x86_64-windows/pipeasio64.dll; do
      install -m644 "${pipeasio}/lib/wine/$half" "$out/lib/wine/$half"
    done
    # Sideways scrolling reaches whatever lies at the wrong spot without this.
    python3 ${./patch-hwheel.py} "$out/lib/wine/x86_64-unix/win32u.so"
    # wineboot installs it into prefixes; .NET plugin installers need it.
    install -Dm644 ${mono} "$out/share/wine/mono/${mono.name}"
    runHook postInstall
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck
    "$out/bin/wine" --version | grep -F "wine-11.23"
    runHook postInstallCheck
  '';

  meta = {
    description = "Wine with fixes for FL Studio and Windows audio plugins";
    homepage = "https://github.com/Bungeetaco/wine-fl";
    license = lib.licenses.lgpl21Plus;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    platforms = [ "x86_64-linux" ];
  };
})
