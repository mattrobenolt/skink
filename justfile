# skink: a fast terminal markdown viewer. `just --list` lists the recipes.

[private]
default:
    @just --list

[doc("Build skink into zig-out/bin")]
[group("build")]
build:
    zig build

[doc("Build an optimized release binary")]
[group("build")]
release:
    zig build -Doptimize=ReleaseFast -Dstrip

[doc("Run the unit tests and the format check")]
[group("test")]
test:
    zig build test --summary all

[doc("Lint Zig with ziglint, the shared house rules, and zig fmt")]
[group("test")]
lint:
    ziglint
    baskingspot-lint src
    zig fmt --check src build.zig build.zig.zon

[doc("Format Zig sources")]
[group("test")]
fmt:
    zig fmt src build.zig build.zig.zon

[doc("Run skink on a document")]
[group("run")]
run +ARGS:
    zig build run -- {{ ARGS }}

[doc("Print parse and layout timings for a file")]
[group("bench")]
bench FILE:
    zig build -Doptimize=ReleaseFast -Dstrip --prefix zig-out/release
    zig-out/release/bin/skink --plain --stats --width 100 {{ FILE }} > /dev/null

[doc("Compare first-frame startup against leaf and glow with hyperfine")]
[group("bench")]
compare FILE:
    zig build -Doptimize=ReleaseFast -Dstrip --prefix zig-out/release
    cc -O2 -o zig-out/paint bench/paint.c -lutil
    hyperfine -N -w 5 -r 30 --style basic \
        "zig-out/paint zig-out/release/bin/skink {{ FILE }}" \
        "zig-out/paint leaf open {{ FILE }}" \
        "zig-out/paint glow -s dark {{ FILE }}"

[doc("Compare full-document output against glow with hyperfine")]
[group("bench")]
compare-render FILE:
    zig build -Doptimize=ReleaseFast -Dstrip --prefix zig-out/release
    hyperfine --shell=bash -w 5 -r 20 --style basic \
        "zig-out/release/bin/skink --plain --width 100 {{ FILE }} > /dev/null" \
        "glow -s dark -w 100 {{ FILE }} > /dev/null"
