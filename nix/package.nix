# skink for `nix run github:mattrobenolt/skink`.
#
# The Zig dependencies come from build.zig.zon.nix (`just zon2nix` regenerates
# it after a dependency bump), so the build needs no network. The version is
# read from build.zig.zon for the same reason ziglint does: a Nix build has no
# `.git`, so `git describe` cannot answer.
{
  lib,
  stdenv,
  callPackage,
  zig_0_17,
}:
let
  version = lib.head (
    builtins.match ''[ ]*\.version = "([^"]+)".*'' (
      lib.findFirst (line: lib.hasInfix ".version = " line) "" (
        lib.splitString "\n" (builtins.readFile ../build.zig.zon)
      )
    )
  );
  zigPackages = callPackage ../build.zig.zon.nix { };
in
stdenv.mkDerivation {
  pname = "skink";
  inherit version;
  src = lib.fileset.toSource {
    root = ../.;
    fileset = lib.fileset.unions [
      ../build.zig
      ../build.zig.zon
      ../bench/paint.zig
      ../src
    ];
  };
  nativeBuildInputs = [ zig_0_17.hook ];
  zigBuildFlags = [
    "-Doptimize=fast"
    "-Dstrip"
    "-Dversion=${version}"
    "--system"
    "${zigPackages}"
  ];
  meta = {
    description = "A fast terminal markdown viewer built with Zig 0.17 and libvaxis";
    homepage = "https://github.com/mattrobenolt/skink";
    license = lib.licenses.mit;
    mainProgram = "skink";
    platforms = lib.platforms.unix;
  };
}
