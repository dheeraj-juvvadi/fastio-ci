# Fastio CI

[![Fastio checks](https://github.com/dheeraj-juvvadi/fastio-ci/actions/workflows/check.yml/badge.svg)](https://github.com/dheeraj-juvvadi/fastio-ci/actions/workflows/check.yml)

This repository contains reviewed source snapshots for testing the Fastio macOS app, the playback helper and the recommendation engine. It starts with a fresh history. It does not distribute an application.

The workflow runs on a standard macOS runner when changes reach main or a maintainer starts it manually. It skips private copies and forks. The jobs have read-only access to source and upload no caches. The app job generates its own media fixture and uploads only the `nvp-macos-arm64` playback helper for headless benchmarking. GitHub retains the artifact for one day.

## Scope

The snapshot contains Swift, Rust, C, Objective-C and Lua source, required test helpers and third-party notices. Local accounts, app state, signing material, deployment scripts, built libraries, bundled artwork and fonts, historical benchmarks and design captures are excluded. The public backend discovery fallback is empty in CI. Testing does not require a personal service account.

## Local packaging inputs

Maintainers can run **Fastio native binaries** manually on `main` to compile the three optimized Swift executables and App Intents constants. Submit a short-lived public PEM encryption certificate as `recipient_pem`. Keep its private key on the destination Mac. The runner uploads only a CMS-encrypted archive for one day. The archive includes the source commit for comparison with the checks and playback helper. Packaging, local assets and signing remain separate.

## Local checks

Use a Mac with Xcode, Homebrew and Rust installed. Run from the repository root.

```sh
brew install pkgconf libarchive mpv ffmpeg luajit
export PKG_CONFIG_PATH="$(brew --prefix mpv)/lib/pkgconfig:$(brew --prefix libarchive)/lib/pkgconfig:$(brew --prefix ffmpeg)/lib/pkgconfig"
luajit fastio/scripts/tests/osc_presentation.lua
cargo test --locked --manifest-path player/Cargo.toml -- --test-threads=1
cargo build --locked --release --manifest-path player/Cargo.toml
swift test --package-path engine -j 3
swift test --package-path fastio -j 3
```

For native AV playback tests, provide a short local video through `FASTIO_NATIVE_AV_FIXTURE`. The workflow includes a command that creates a synthetic fixture. Tests requiring an external peer or a packaged application may skip in this environment. Check performance on the target Mac before release.
