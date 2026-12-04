# How to Contribute

We'd love to accept your patches and contributions to HomePod Tune. There are
just a few small guidelines you need to follow.

## Before you begin

### License

By contributing, you agree that your contributions will be licensed under the
project's [MIT License](../LICENSE). New source files should start with:

```swift
// Copyright 2026 <your name>
// SPDX-License-Identifier: MIT
```

### Review our community guidelines

This project follows the [code of conduct](code-of-conduct.md).

## Contribution process

### Reporting issues

Open a GitHub issue. For audio problems, include your macOS version, the
output device (HomePod model, stereo pair or single), the microphone, and a
screenshot of the app window.

### Code reviews

All submissions, including submissions by project members, require review. We
use GitHub pull requests for this purpose. Consult
[GitHub Help](https://help.github.com/articles/about-pull-requests/) for more
information on using pull requests.

Before opening a pull request:

1. Run `swift test` and make sure every test passes.
2. Build the app with `./Scripts/build-app.sh` and check the change by
   listening, not only by reading the code. Signal-processing changes should
   come with a test that measures the result (see
   `Tests/TuneCoreTests/AnalyzerTests.swift`).
3. Keep the audio thread real-time safe: no allocation, locks (other than a
   try-lock), Objective-C messaging or I/O inside the render callback.
