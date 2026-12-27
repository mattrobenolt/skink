# skink: a fast terminal markdown viewer. `just --list` lists the recipes.

[private]
default:
    @just --list

[doc("Build skink into zig-out/bin")]
[group("build")]
build:
    zig build

[doc("Build the Nix package, static, with dependencies from the store")]
[group("test")]
package:
    nix build .#skink --print-build-logs
    ./result/bin/skink --version

[doc("Regenerate build.zig.zon.nix after changing build.zig.zon")]
[group("dev")]
zon2nix:
    nix run github:jcollie/zon2nix#zon2nix -- --17 --nix=build.zig.zon.nix build.zig.zon

[doc("Record docs/assets/skink-demo.gif using the demo devShell (vhs + JetBrains Mono)")]
[group("build")]
demo:
    nix develop .#demo --command ./scripts/record-demo.sh

[doc("Build an optimized release binary")]
[group("build")]
release:
    zig build -Doptimize=fast -Dstrip

[doc("The release gate: tests and lint")]
[group("ci")]
check: test lint

[doc("Run the unit tests and the format check")]
[group("test")]
test:
    zig build test --summary all

[doc("Lint Zig with ziglint, the shared house rules, and zig fmt")]
[group("test")]
lint:
    ziglint
    baskingspot-lint src
    ziglint fmt --check
    zig fmt --check src bench/paint.zig build.zig build.zig.zon

[doc("Format Zig sources")]
[group("test")]
fmt:
    ziglint fmt
    zig fmt src bench/paint.zig build.zig build.zig.zon

[doc("Run skink on a document")]
[group("run")]
run +ARGS:
    zig build run -- {{ ARGS }}

# Benchmarks use a separate install prefix so an editor rebuild of the default
# zig-out/bin/skink cannot replace the release binary between runs.
[private]
release-bin:
    zig build -Doptimize=fast -Dstrip --prefix zig-out/release

[private]
paint:
    zig build paint -Doptimize=fast

[doc("Print parse and layout timings for a file")]
[group("bench")]
bench FILE: release-bin
    zig-out/release/bin/skink --plain --stats --width 100 {{ FILE }} > /dev/null

[doc("Compare first-frame startup against leaf and glow with hyperfine")]
[group("bench")]
compare FILE: release-bin paint
    hyperfine --shell=none --warmup 20 --runs 50 --metrics all \
        "zig-out/bin/paint zig-out/release/bin/skink {{ FILE }}" \
        "zig-out/bin/paint leaf open {{ FILE }}" \
        "zig-out/bin/paint glow -s dark {{ FILE }}"

[doc("Compare full-document output against glow with hyperfine")]
[group("bench")]
compare-render FILE: release-bin
    hyperfine --shell=bash --warmup 15 --runs 50 --metrics all \
        "zig-out/release/bin/skink --plain --width 100 {{ FILE }} > /dev/null" \
        "glow -s dark -w 100 {{ FILE }} > /dev/null"
