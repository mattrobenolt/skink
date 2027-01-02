# skink for `nix run github:mattrobenolt/skink`.
#
# The Zig dependencies come from build.zig.zon.nix (`just zon2nix` regenerates
# it after a dependency bump), so the build needs no network. The version is
# read from build.zig.zon. The flake passes the source revision because a Nix
# build has no `.git` directory to query.
{
  lib,
  stdenv,
  callPackage,
  zig_0_17,
  gitRev ? null,
  gitDirty ? false,
}:
let
  packageVersion = lib.head (
    builtins.match ''[ ]*\.version = "([^"]+)".*'' (
      lib.findFirst (line: lib.hasInfix ".version = " line) "" (
        lib.splitString "\n" (builtins.readFile ../build.zig.zon)
      )
    )
  );
  version =
    if gitRev == null then
      packageVersion
    else
      "${packageVersion}+${gitRev}${lib.optionalString gitDirty ".dirty"}";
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
    description = "Terminal Markdown viewer with inline images and zoomable Mermaid diagrams";
    homepage = "https://github.com/mattrobenolt/skink";
    license = lib.licenses.mit;
    mainProgram = "skink";
    platforms = lib.platforms.unix;
  };
}
