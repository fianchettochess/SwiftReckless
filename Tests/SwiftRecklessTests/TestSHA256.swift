//===----------------------------------------------------------------------===//
// TestSHA256.swift — the test target's half of the net check's hashing seam.
//
// ENGINE TWIN (Tools/check-engine-twins.py). The library imports CryptoKit only
// `#if canImport(CryptoKit)` and aliases `NetworkHasher` to either
// `CryptoKit.SHA256` or the vendored FIPS 180-4 `VendoredSHA256`. The tests once
// called a bare `SHA256.hash(data:)`, which exists only where CryptoKit does: on
// Apple the drift was invisible, and the first Windows CI run (2026-09-01) failed
// with "cannot find 'SHA256' in scope". A sibling copy imported swift-crypto's
// `Crypto` after the package had dropped it ("no such module 'Crypto'"). Any
// non-Apple host takes the `#else` arm, so both breakages were portable ones.
//
// A FUNCTION RATHER THAN A TYPEALIAS: `VendoredSHA256` offers the streaming
// shape — `update(data:)` then `finalize()` — and no static `hash(data:)`, so
// aliasing the type would not make the call sites compile. They all want the
// hex digest anyway.
//===----------------------------------------------------------------------===//

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif
@testable import SwiftReckless

/// Lowercase hex SHA-256 of `data`, on every platform the package supports.
func sha256Hex(_ data: Data) -> String {
    #if canImport(CryptoKit)
    return CryptoKit.SHA256.hash(data: data)
        .map { String(format: "%02x", $0) }
        .joined()
    #else
    var hasher = VendoredSHA256()
    hasher.update(data: data)
    return hasher.finalize()
        .map { String(format: "%02x", $0) }
        .joined()
    #endif
}
