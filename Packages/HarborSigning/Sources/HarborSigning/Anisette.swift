import Foundation
import HarborCore
import SideSign

/// Supplies the device-attestation headers Apple's authentication requires.
public protocol AnisetteProviding: Sendable {
    func anisetteData() async throws -> AnisetteData
}

