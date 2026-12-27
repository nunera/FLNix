# PipeASIO: ASIO driver for Wine that talks to PipeWire directly. wine-fl
# ships no SDK, so this builds against nixpkgs' Wine; wine-fl.nix copies the
# result into its own driver directories. Not in nixpkgs yet
# (NixOS/nixpkgs#531377).
{
  lib,
  stdenv,
  fetchFromGitHub,
  cmake,
  ninja,
  pkg-config,
  pipewire,
  pkgsCross,
  wineWow64Packages,
}:

let
  wine = wineWow64Packages.stagingFull;
in
stdenv.mkDerivation (finalAttrs: {
  pname = "pipeasio";
  version = "1.10.1";

  src = fetchFromGitHub {
    owner = "M0n7y5";
    repo = "pipeasio";
    tag = "v${finalAttrs.version}";
    hash = "sha256-d6vfHoScOEZxYbBUw+7XNeFm8lKX9FCY14nBxuE41jk=";
  };

  nativeBuildInputs = [
    cmake
    ninja
    pkg-config
    wine
    pkgsCross.mingwW64.buildPackages.gcc
  ];
  buildInputs = [ pipewire ];

  cmakeFlags = [
    (lib.cmakeBool "BUILD_SETTINGS_PANEL" false)
    (lib.cmakeBool "BUILD_MANAGER" false)
    (lib.cmakeBool "BUILD_ARM64" false)
    (lib.cmakeBool "BUILD_TESTS" false)
    (lib.cmakeFeature "WINEBUILD" "${wine}/bin/winebuild")
    (lib.cmakeFeature "WINEGCC" "${wine}/bin/winegcc")
    (lib.cmakeFeature "WINE_INCLUDE_DIRS" "${wine}/include;${wine}/include/wine;${wine}/include/wine/windows")
    (lib.cmakeFeature "WINE_LIB_ROOT" "${wine}/lib/wine")
  ];

  meta = {
    description = "ASIO driver for Wine on top of PipeWire";
    homepage = "https://github.com/M0n7y5/pipeasio";
    license = lib.licenses.gpl3Plus;
    platforms = [ "x86_64-linux" ];
  };
})
