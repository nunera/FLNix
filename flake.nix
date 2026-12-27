{
  description = "FL Studio and Windows VST plugins on NixOS, in a sandboxed Wine prefix";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      system = "x86_64-linux";
      pkgs = nixpkgs.legacyPackages.${system};
      packagesFor = pkgs: rec {
        pipeasio = pkgs.callPackage ./pkgs/pipeasio.nix { };
        wine-fl = pkgs.callPackage ./pkgs/wine-fl.nix { inherit pipeasio; };
        fl-studio = pkgs.callPackage ./pkgs/launcher.nix { inherit wine-fl; };
      };
      packages = packagesFor pkgs;
    in
    {
      packages.${system} = packages // {
        default = packages.fl-studio;
      };

      apps.${system}.default = {
        type = "app";
        program = "${packages.fl-studio}/bin/fl";
        meta.description = "Run FL Studio";
      };

      # Builds against your own nixpkgs.
      overlays.default = final: _prev: packagesFor final;

      homeManagerModules.default =
        { pkgs, ... }:
        {
          home.packages = [ self.packages.${pkgs.stdenv.hostPlatform.system}.fl-studio ];
        };

      formatter.${system} = pkgs.nixfmt-tree;
    };
}
