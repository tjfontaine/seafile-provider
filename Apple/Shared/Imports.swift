// The only place Apple frameworks are imported for this module. On Linux the same sources compile
// against AppleStubs (signature-only stand-ins) so CI can type-check them; the Mac build never sees the stubs.
#if os(Linux)
@_exported import AppleStubs
#else
@_exported import FileProvider
@_exported import UniformTypeIdentifiers
@_exported import Security
@_exported import os
#endif
@_exported import Foundation
@_exported import SeafileCore
