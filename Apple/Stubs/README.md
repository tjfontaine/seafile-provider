# AppleStubs (Linux only)

Signature-only stand-ins for the parts of FileProvider, FileProviderUI, UniformTypeIdentifiers, AppKit,
SwiftUI, AuthenticationServices, Security and os that the Apple-side sources use, written from Apple's
documentation and headers as we understand them. On Linux, `swift build` type-checks `Apple/Shared`,
`Apple/Extension`, `Apple/FileProviderUI` and `Apple/App` against these stubs. Every body traps.

What this proves: the Apple-side code is internally consistent and compiles under Swift 6 strict
concurrency against these declarations. What it does **not** prove: that these declarations match the
macOS SDK. The real check is the Xcode build on a Mac; differences found there should be fixed in both
the stub and the caller. The Mac build never sees this module (it exists only in the Linux manifest).
