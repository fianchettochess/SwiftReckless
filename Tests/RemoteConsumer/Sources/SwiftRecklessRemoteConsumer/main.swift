import Foundation
import SwiftReckless
import SwiftRecklessNetworkDownload

let missingDirectory = URL(fileURLWithPath: "/nonexistent/swiftreckless-networks")
precondition(RecklessEngine(networkDirectory: missingDirectory) == nil)
print(RecklessNetworkLoader.network.filename)

// Referenced, never called: proves the opt-in download module links for a
// version-pinned consumer without reaching the network.
let ensure: @Sendable (URL) async throws -> URL = { try await RecklessNetworkLoader().ensure(in: $0) }
_ = ensure
