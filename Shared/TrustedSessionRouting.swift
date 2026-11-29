import Network

/// Used inside the existing sender session coordinator. A verified repeat
/// request for the same pending route reuses that pipeline; a changed route
/// must retire it before the normal connect path creates a replacement.
enum TrustedSessionRouting {
    /// Only the already authenticated request supplies this direct route.
    /// Bonjour is discovery metadata/fallback, never a reason to discard it.
    static func initialEndpoint(phoneInitiated: Bool, verifiedEndpoint: NWEndpoint,
                                discoveryEndpoint: NWEndpoint) -> NWEndpoint {
        phoneInitiated ? verifiedEndpoint : discoveryEndpoint
    }
    static func canReuse(peer: String, existingPeer: String?, pending: Bool,
                         existingEndpoint: NWEndpoint?, requestedEndpoint: NWEndpoint) -> Bool {
        existingPeer == peer && (!pending || existingEndpoint == requestedEndpoint)
    }
}
