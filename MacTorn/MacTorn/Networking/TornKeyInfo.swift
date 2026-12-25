import Foundation

// Decodes the official Torn v2 `/key/info` endpoint, the only authoritative source of what a key
// can actually access. Shape verified against the live OpenAPI spec
// (`https://www.torn.com/swagger/openapi.json`, `KeyInfoResponse`) on 2026-07-15:
//
//   { "info": {
//       "access":     { "level": Int, "type": String, "faction": Bool, "company": Bool,
//                       "log": { "custom_permissions": Bool, "available": [...] } },
//       "user":       { "id": Int, "faction_id": Int?, "company_id": Int? },
//       "selections": { "user": [String], "faction": [String], "market": [String],
//                       "property": [String], "torn": [String], "racing": [String],
//                       "forum": [String], "key": [String], "company": [String] } } }
//
// `access.type` is one of: "Custom", "Public Only", "Minimal Access", "Limited Access",
// "Full Access". A Custom key grants a hand-picked subset, so gating is driven by the
// per-category `selections` arrays (authoritative), NOT by `access.level` — a Custom key
// can, e.g., expose `bars` without `battlestats`.

/// The `info` object from `/key/info`. Only the fields MacTorn needs are modelled; the
/// `access.log` block is intentionally omitted (MacTorn reads no log categories).
struct TornKeyInfo: Codable, Equatable, Sendable {
    let access: Access
    let user: User
    let selections: Selections

    struct Access: Codable, Equatable, Sendable {
        let level: Int
        /// Raw Torn access-type label, shown verbatim to the user.
        let type: String
        let faction: Bool
        let company: Bool

        init(level: Int, type: String, faction: Bool, company: Bool = false) {
            self.level = level
            self.type = type
            self.faction = faction
            self.company = company
        }

        enum CodingKeys: String, CodingKey {
            case level, type, faction, company
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            level = try container.decode(Int.self, forKey: .level)
            type = try container.decode(String.self, forKey: .type)
            faction = try container.decode(Bool.self, forKey: .faction)
            company = try container.decodeIfPresent(Bool.self, forKey: .company) ?? false
        }
    }

    struct User: Codable, Equatable, Sendable {
        /// The key owner's own Torn ID. Shown to the user to confirm the right key;
        /// treated as PII — never logged, committed, or put in a diagnostics report.
        let id: Int
        let factionId: Int?
        let companyId: Int?

        init(id: Int, factionId: Int? = nil, companyId: Int? = nil) {
            self.id = id
            self.factionId = factionId
            self.companyId = companyId
        }

        enum CodingKeys: String, CodingKey {
            case id
            case factionId = "faction_id"
            case companyId = "company_id"
        }
    }

    /// Per-category lists of the selection names this key can read.
    struct Selections: Codable, Equatable, Sendable {
        let user: [String]
        let faction: [String]
        let market: [String]
        let property: [String]
        let torn: [String]
        let racing: [String]
        let forum: [String]
        let key: [String]
        let company: [String]

        func names(for category: TornKeyInfo.Category) -> [String] {
            switch category {
            case .user: return user
            case .faction: return faction
            case .market: return market
            case .property: return property
            case .torn: return torn
            case .racing: return racing
            case .forum: return forum
            case .key: return key
            case .company: return company
            }
        }
    }

    /// The `selections` sub-object categories in `/key/info`.
    enum Category: String, CaseIterable, Sendable {
        case user, faction, market, property, torn, racing, forum, key, company
    }

    /// The wire wrapper: `/key/info` nests everything under `info`.
    struct Response: Decodable, Equatable, Sendable {
        let info: TornKeyInfo
    }

    /// Custom keys list their dedicated-endpoint capabilities; other key types imply them.
    var isCustom: Bool { access.type.caseInsensitiveCompare("Custom") == .orderedSame }

    func grantedNames(for endpoint: TornEndpoint) -> Set<String> {
        Set(selections.names(for: endpoint.keyCategory))
    }

    /// True when `self` expands access level, key scope, faction/company API permissions,
    /// faction/company membership, or granted selections compared to `previous`.
    func expandsCapabilities(over previous: TornKeyInfo) -> Bool {
        if access.level > previous.access.level { return true }
        if previous.isCustom && !isCustom { return true }
        if access.faction && !previous.access.faction { return true }
        if access.company && !previous.access.company { return true }
        if let factionId = user.factionId, factionId != previous.user.factionId { return true }
        if let companyId = user.companyId, companyId != previous.user.companyId { return true }
        for category in Category.allCases {
            let previousGranted = Set(previous.selections.names(for: category))
            if selections.names(for: category).contains(where: { !previousGranted.contains($0) }) {
                return true
            }
        }
        return false
    }

    /// Endpoint IDs whose access, membership, or granted selections expanded compared to `previous`.
    func newlyUnlockedEndpointIDs(
        over previous: TornKeyInfo,
        endpoints: [TornEndpoint] = TornEndpointRegistry.all
    ) -> [String] {
        endpoints.compactMap { endpoint in
            if endpoint.requiresFaction,
               let factionId = user.factionId,
               factionId != previous.user.factionId {
                return endpoint.id
            }
            if endpoint.requiresFactionAPIAccess, access.faction, !previous.access.faction {
                return endpoint.id
            }
            if endpoint.requiresCompany,
               let companyId = user.companyId,
               companyId != previous.user.companyId {
                return endpoint.id
            }
            if endpoint.requiresCompanyAPIAccess, access.company, !previous.access.company {
                return endpoint.id
            }
            if endpoint.selections.isEmpty {
                let minLevel = endpoint.minimumAccessLevel.rawValue
                if previous.access.level < minLevel, access.level >= minLevel {
                    return endpoint.id
                }
                if !endpoint.requiredCapabilities.isEmpty {
                    if previous.isCustom && !isCustom {
                        return endpoint.id
                    }
                    let previousGranted = previous.grantedNames(for: endpoint)
                    let incomingGranted = grantedNames(for: endpoint)
                    if endpoint.requiredCapabilities.contains(where: {
                        incomingGranted.contains($0) && !previousGranted.contains($0)
                    }) {
                        return endpoint.id
                    }
                }
            } else {
                let previousResolved = Set(endpoint.resolvedSelections(granted: previous.grantedNames(for: endpoint)))
                let incomingResolved = endpoint.resolvedSelections(granted: grantedNames(for: endpoint))
                if incomingResolved.contains(where: { !previousResolved.contains($0) }) {
                    return endpoint.id
                }
            }
            return nil
        }
    }
}

/// Whether one registered endpoint is reachable with the validated key, and if not, why.
struct EndpointAvailability: Equatable, Sendable, Identifiable {
    /// Why an endpoint cannot be called with the validated key.
    enum UnavailabilityReason: Equatable, Sendable {
        /// The endpoint requires faction membership and the player is not in a faction.
        case notInFaction
        /// The key's access tier or granted selections/capabilities do not cover this endpoint.
        case keyScope
        /// The player is in a faction, but faction API access is disabled for this key.
        case factionAPIAccessDisabled
        /// The endpoint requires a company and the player is not in one.
        case notInCompany
        /// The player is in a company, but the key has no company API access (directors only).
        case companyAPIAccessDisabled
    }

    var id: String { endpointID }
    let endpointID: String
    let name: String
    let critical: Bool
    let unavailabilityReason: UnavailabilityReason?
    /// Selection names the endpoint needs that the key lacks (empty when available).
    let missingSelections: [String]

    var available: Bool { unavailabilityReason == nil }
}

/// The outcome of a successful `/key/info` call, ready for the onboarding UI.
struct KeyValidationResult: Equatable, Sendable {
    let accessType: String
    let accessLevel: Int
    /// PII — display only; never logged or reported.
    let playerID: Int
    let inFaction: Bool
    let inCompany: Bool
    let hasCompanyAccess: Bool
    let availability: [EndpointAvailability]

    init(
        accessType: String,
        accessLevel: Int,
        playerID: Int,
        inFaction: Bool,
        inCompany: Bool = false,
        hasCompanyAccess: Bool = false,
        availability: [EndpointAvailability]
    ) {
        self.accessType = accessType
        self.accessLevel = accessLevel
        self.playerID = playerID
        self.inFaction = inFaction
        self.inCompany = inCompany
        self.hasCompanyAccess = hasCompanyAccess
        self.availability = availability
    }

    /// Endpoints withheld by the key itself (missing scope/tier or disabled faction API access).
    var keyLimitedEndpoints: [EndpointAvailability] {
        availability.filter {
            switch $0.unavailabilityReason {
            case .keyScope, .factionAPIAccessDisabled:
                return true
            case .notInFaction, .notInCompany, .companyAPIAccessDisabled, nil:
                return false
            }
        }
    }

    /// Endpoints skipped solely because the player is not currently in a faction.
    var factionUnavailableEndpoints: [EndpointAvailability] {
        availability.filter { $0.unavailabilityReason == .notInFaction }
    }

    /// Endpoints skipped because the player has no company, or no director access to it.
    /// No key can unlock these for them, so they never gate Connect.
    var companyUnavailableEndpoints: [EndpointAvailability] {
        availability.filter {
            $0.unavailabilityReason == .notInCompany
                || $0.unavailabilityReason == .companyAPIAccessDisabled
        }
    }
}

/// UI state for the onboarding "Test Connection" flow. `failure` carries an
/// already-sanitized, user-facing message (from `TornAPIError.userMessage`), never a raw
/// payload.
enum KeyValidationState: Equatable, Sendable {
    case idle
    case validating
    case success(KeyValidationResult)
    case failure(String)
}

/// Pure mapping from a decoded `TornKeyInfo` to per-endpoint availability, using the
/// endpoint registry as the source of truth for what each feature needs.
enum KeyValidator {

    /// Availability of a single endpoint under a validated key. Endpoints that take no
    /// `selections` parameter are checked against their documented access tier and any
    /// dedicated permission bit exposed by `/key/info`.
    static func availability(of endpoint: TornEndpoint, given info: TornKeyInfo) -> EndpointAvailability {
        let required = info.isCustom
            ? endpoint.selections + endpoint.requiredCapabilities
            : endpoint.selections
        let missing: [String]
        if required.isEmpty {
            missing = []
        } else {
            let granted = info.grantedNames(for: endpoint)
            missing = required.filter {
                !granted.contains($0) && !endpoint.optionalSelections.contains($0)
            }
        }
        // Selection-bearing endpoints are governed by the authoritative selection list:
        // a Custom/Minimal key with one readable selection still gets a narrowed request.
        // Dedicated endpoints have no selection entry, so their documented tier is the
        // only capability signal `/key/info` gives us.
        let hasRequiredLevel = !endpoint.selections.isEmpty
            || info.access.level >= endpoint.minimumAccessLevel.rawValue
        let hasDedicatedFactionAccess = !endpoint.requiresFactionAPIAccess || info.access.faction
        let hasFaction = !endpoint.requiresFaction || info.user.factionId != nil
        let hasDedicatedCompanyAccess = !endpoint.requiresCompanyAPIAccess || info.access.company
        let hasCompany = !endpoint.requiresCompany || info.user.companyId != nil

        // Evaluate membership before key flags so factionless or unemployed players are never
        // told their key is missing access for faction- or company-only endpoints.
        let reason: EndpointAvailability.UnavailabilityReason?
        if !hasFaction {
            reason = .notInFaction
        } else if !hasCompany {
            reason = .notInCompany
        } else if !hasDedicatedFactionAccess {
            reason = .factionAPIAccessDisabled
        } else if !hasDedicatedCompanyAccess {
            reason = .companyAPIAccessDisabled
        } else if !missing.isEmpty || !hasRequiredLevel {
            reason = .keyScope
        } else {
            reason = nil
        }

        return EndpointAvailability(endpointID: endpoint.id,
                                    name: endpoint.name,
                                    critical: endpoint.critical,
                                    unavailabilityReason: reason,
                                    missingSelections: missing)
    }

    static func validate(_ info: TornKeyInfo,
                         endpoints: [TornEndpoint] = TornEndpointRegistry.all) -> KeyValidationResult {
        KeyValidationResult(
            accessType: info.access.type,
            accessLevel: info.access.level,
            playerID: info.user.id,
            inFaction: info.user.factionId != nil,
            inCompany: info.user.companyId != nil,
            hasCompanyAccess: info.access.company,
            availability: endpoints.map { availability(of: $0, given: info) }
        )
    }
}
