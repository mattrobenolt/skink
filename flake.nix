{
  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    flake-parts.follows = "baskingspot/flake-parts";
    baskingspot = {
      url = "github:baskingspot/nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    mattware = {
      url = "github:mattrobenolt/nixpkgs";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{
      self,
      flake-parts,
      nixpkgs,
      ...
    }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      # The Zig toolchain comes from build.zig.zon: minimum_zig_version names
      # the release line, and the newest patch in it is the compiler.
      imports = with inputs.baskingspot.flakeModules; [
        base
        (zig.fromBuildZon ./build.zig.zon)
      ];

      perSystem =
        { system, config, ... }:
        let
          pkgs = import nixpkgs {
            inherit system;
            overlays = [
              inputs.baskingspot.overlays.default
              inputs.mattware.overlays.default
            ];
          };
          gitRev =
            if self ? shortRev then
              self.shortRev
            else if self ? dirtyShortRev then
              pkgs.lib.removeSuffix "-dirty" self.dirtyShortRev
            else
              null;
          gitDirty = self ? dirtyShortRev;
        in
        {
          formatter = pkgs.nixfmt-tree;

          packages = rec {
            skink = pkgs.callPackage ./nix/package.nix {
              inherit gitRev gitDirty;
            };
            default = skink;
          };

          devShells.default = pkgs.mkShell {
            inputsFrom = with config.devShells; [
              base
              zig
            ];

            packages = with pkgs; [
              hyperfine
              glow
              leaf
            ];
          };

          devShells.demo = pkgs.mkShell {
            name = "skink-demo";
            inputsFrom = with config.devShells; [
              base
              zig
            ];

            packages = with pkgs; [
              ffmpeg
              jetbrains-mono
              vhs
            ];

            env = {
              SKINK_DEMO_FONT_DIR = "${pkgs.jetbrains-mono}/share/fonts";
            };
          };
        };
    };
}
