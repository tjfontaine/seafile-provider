# AppleStubs (Linux only)

Signature-only stand-ins for the parts of FileProvider, FileProviderUI, UniformTypeIdentifiers, AppKit,
SwiftUI, AuthenticationServices, Security and os that the Apple-side sources use, written from Apple's
documentation and headers as we understand them. On Linux, `swift build` type-checks `Apple/Shared`,
`Apple/Extension`, `Apple/FileProviderUI` and `Apple/App` against these stubs. Every body traps.

What this proves: the Apple-side code is internally consistent and compiles under Swift 6 strict
concurrency against these declarations. What it does **not** prove: that these declarations match the
macOS SDK. The real check is the Xcode build on a Mac; differences found there should be fixed in both
the stub and the caller. The Mac build never sees this module (it exists only in the Linux manifest).

## Keeping the stubs honest

`APPLE-DECLARATIONS.md` holds the Swift declarations of every Apple symbol listed in `apple-symbols.txt`, fetched
from Apple's documentation JSON by `scripts/apple-decls.py` (sequential, cached under `.build/apple-docs-cache`):

```sh
python3 scripts/apple-decls.py Apple/Stubs/apple-symbols.txt Apple/Stubs/APPLE-DECLARATIONS.md
```

The stubs follow those declarations: optionality, `any`, `throws`/`async`, `@Sendable` and `@MainActor` where
shown. Objective-C optional protocol requirements are modelled as protocol-extension defaults returning an
optional, which is how they read through the protocol in Swift. When you use a new Apple API, add it to
`apple-symbols.txt`, regenerate, and write the stub from the reference. The Xcode build stays the final check.

## Sparkle

`Sparkle/` is a separate Linux-only module named `Sparkle`, so `import Sparkle` in `Apple/App/Updater.swift`
reads the same on both platforms. It is written from Sparkle 2.11.0's headers (the version `Apple/project.yml`
pins): `SPUUpdater`, `SPUUpdaterDelegate` and `SPUStandardUpdaterController` are `NS_SWIFT_UI_ACTOR`, so the
stubs are `@MainActor`; the delegate's optional methods are protocol-extension defaults. Update it with the pin.
