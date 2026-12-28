# Releasing

Tagging is the release. There is no other trigger, and nothing publishes from
`main`.

Do not tag without Matt's approval.

## Checklist

1. `just check` passes, and `just package` builds a static binary.
2. `CHANGELOG.md` has a section for the version.
3. `build.zig.zon` `.version` matches the tag.
4. Tag and push:

   ```sh
   git tag -a vX.Y.Z -m "skink vX.Y.Z"
   git push origin vX.Y.Z
   ```

The release workflow then runs GoReleaser, which cross-compiles
`aarch64-macos`, `x86_64-linux`, and `aarch64-linux` with Zig, publishes the
archives and `checksums.txt` on the release, and commits the cask to
`mattrobenolt/homebrew-stuff`. GoReleaser passes the tag version through
`-Dversion`, so released binaries report the plain version. Local source builds
and Nix packages include the git revision, for example `0.2.0+ea610f8`.

## Secrets

- `HOMEBREW_TAP_TOKEN`: a token with `contents: write` on
  `mattrobenolt/homebrew-stuff`. Without it the cask step fails and the
  release is left without one.
- `CACHIX_AUTH_TOKEN`: used by the `ci` workflow on every push to `main`, so
  `nix run github:mattrobenolt/skink` substitutes instead of building.

## The cask

The first tag creates `Casks/skink.rb` in the tap. After that:

```sh
brew install --cask mattrobenolt/stuff/skink
```

The cask installs the `skink` binary.
