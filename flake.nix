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
        shed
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
            self.shortRev
              or (if self ? dirtyShortRev then pkgs.lib.removeSuffix "-dirty" self.dirtyShortRev else null);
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
              shed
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

            packages =
              with pkgs;
              [
                ffmpeg
                kitty
                vhs
              ]
              ++ lib.optionals stdenv.hostPlatform.isLinux [ xvfb-run ];

            env = {
              FONTCONFIG_FILE = pkgs.makeFontsConf {
                fontDirectories = [ pkgs.jetbrains-mono ];
                impureFontDirectories = [ ];
                includes = [ ];
              };
              SKINK_DEMO_THEMES = "${pkgs.kitty-themes}/share/kitty-themes/themes";
            }
            // pkgs.lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
              SKINK_DEMO_MESA = "${pkgs.mesa}";
            };
          };
        };
    };
}
