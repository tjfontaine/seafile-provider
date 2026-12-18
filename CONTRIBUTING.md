# Contributing

Thanks for looking. This is a small personal project, so please open an issue before a large change.

- Logic goes in `Sources/SeafileCore` with a test (Swift Testing); the Apple targets stay thin.
- Swift 6 language mode, strict concurrency, no new warnings. `swift build && swift test` must pass on Linux,
  and the Xcode build must pass on macOS.
- Integration tests only ever talk to the throwaway server from `scratch/scratch.sh` (127.0.0.1).
- Never commit credentials, server addresses or personal data, including in test fixtures; fixtures are
  synthetic.
- Mark any Apple API use you couldn't check against the SDK with `// VERIFY-ON-MAC:` and keep `Apple/Stubs` in
  step with it.
- By contributing you agree your contribution is licensed under the MIT License.
