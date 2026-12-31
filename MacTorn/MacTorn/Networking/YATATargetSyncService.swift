import Foundation
import os.log

/// Target entry decoded from Torn's `v2/user/list?cat=Targets` or YATA's targets export API.
struct ImportedStakeoutTarget: Equatable, Sendable {
    let id: Int
    let name: String?
    let note: String?
    let color: Int?

    init(id: Int, name: String? = nil, note: String? = nil, color: Int? = nil) {
        self.id = id
        self.name = TornPlayerStatus.boundedText(name)
        self.note = StakeoutTarget.normalizedNote(note)
        self.color = color
    }
}

/// Target payload sent to YATA's `/api/v1/targets/import/` endpoint.
/// Omitted `note` and `color` fields are left out of the JSON object so YATA preserves
/// existing remote metadata instead of overwriting it with defaults.
struct YATAExportTarget: Equatable, Sendable {
    let id: Int
    let note: String?
    let color: Int?

    init(id: Int, note: String? = nil, color: Int? = nil) {
        self.id = id
        self.note = StakeoutTarget.normalizedNote(note)
        self.color = color
    }
}

enum YATATargetImportResult: Equatable, Sendable {
    case loaded([ImportedStakeoutTarget])
    case failed(String)
}

enum YATATargetExportResult: Equatable, Sendable {
    case exported(count: Int, message: String?)
    case failed(String)
}

/// On-demand two-way target and note sync with YATA (`yata.yt`).
///
/// Never runs in the background. Callers must obtain explicit user consent before invoking
/// either method because YATA authenticates target sync requests with the user's Torn API key.
final class YATATargetSyncService: Sendable {
    private static let logger = Logger(subsystem: TornConstants.logSubsystem, category: "YATATargetSyncService")

    static let exportURL = URL(string: "https://yata.yt/api/v1/targets/export/")!
    static let importURL = URL(string: "https://yata.yt/api/v1/targets/import/")!
    static let requestTimeout: TimeInterval = 15

    private let session: NetworkSession

    init(session: NetworkSession = URLSession.shared) {
        self.session = session
    }

    func importTargets(apiKey: String) async -> YATATargetImportResult {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            return .failed("Add a Torn API key before syncing with YATA.")
        }
        guard var components = URLComponents(url: Self.exportURL, resolvingAgainstBaseURL: false) else {
            return .failed("Could not build YATA export URL.")
        }
        components.queryItems = [URLQueryItem(name: "key", value: trimmedKey)]
        guard let url = components.url else {
            return .failed("Could not build YATA export URL.")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = Self.requestTimeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("MacTorn", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: request)
            guard !Task.isCancelled else {
                return .failed("YATA import cancelled.")
            }
            if let yataError = Self.decodeYATAError(from: data) {
                return .failed("YATA error: \(yataError)")
            }
            guard let http = response as? HTTPURLResponse else {
                return .failed("Invalid response from YATA.")
            }
            guard (200..<300).contains(http.statusCode) else {
                Self.logger.warning("YATA targets export returned HTTP \(http.statusCode)")
                return .failed("YATA returned HTTP \(http.statusCode). Please try again.")
            }
            guard let targets = Self.decodeYATATargets(from: data) else {
                Self.logger.warning("YATA targets export returned an unreadable payload")
                return .failed("Could not read target list from YATA.")
            }
            return .loaded(targets)
        } catch {
            if !Task.isCancelled {
                Self.logger.warning("YATA targets import failed: \(error.localizedDescription)")
            }
            return .failed("Could not reach YATA. Check your connection and try again.")
        }
    }

    func exportTargets(_ targets: [StakeoutTarget], apiKey: String) async -> YATATargetExportResult {
        let items = targets.map { YATAExportTarget(id: $0.id, note: $0.note, color: nil) }
        return await exportTargets(items, apiKey: apiKey)
    }

    func exportTargets(_ targets: [YATAExportTarget], apiKey: String) async -> YATATargetExportResult {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedKey.isEmpty else {
            return .failed("Add a Torn API key before syncing with YATA.")
        }
        guard !targets.isEmpty else {
            return .failed("No stakeout targets to export.")
        }

        let bodyData: Data
        do {
            bodyData = try Self.encodeExportPayload(targets: targets, apiKey: trimmedKey)
        } catch {
            return .failed("Could not prepare YATA export payload.")
        }

        var request = URLRequest(url: Self.importURL)
        request.httpMethod = "POST"
        request.timeoutInterval = Self.requestTimeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("MacTorn", forHTTPHeaderField: "User-Agent")
        request.httpBody = bodyData

        do {
            let (data, response) = try await session.data(for: request)
            guard !Task.isCancelled else {
                return .failed("YATA export cancelled.")
            }
            if let yataError = Self.decodeYATAError(from: data) {
                return .failed("YATA error: \(yataError)")
            }
            guard let http = response as? HTTPURLResponse else {
                return .failed("Invalid response from YATA.")
            }
            guard (200..<300).contains(http.statusCode) else {
                Self.logger.warning("YATA targets import returned HTTP \(http.statusCode)")
                return .failed("YATA returned HTTP \(http.statusCode). Please try again.")
            }
            guard let message = Self.decodeExportSuccessMessage(from: data) else {
                Self.logger.warning("YATA targets import returned an unreadable payload")
                return .failed("Could not verify export response from YATA.")
            }
            return .exported(count: targets.count, message: message)
        } catch {
            if !Task.isCancelled {
                Self.logger.warning("YATA targets export failed: \(error.localizedDescription)")
            }
            return .failed("Could not reach YATA. Check your connection and try again.")
        }
    }

    // MARK: - Payload Encoding & Decoding

    nonisolated static func encodeExportPayload(targets: [StakeoutTarget], apiKey: String) throws -> Data {
        let items = targets.map { YATAExportTarget(id: $0.id, note: $0.note, color: nil) }
        return try encodeExportPayload(targets: items, apiKey: apiKey)
    }

    nonisolated static func encodeExportPayload(targets: [YATAExportTarget], apiKey: String) throws -> Data {
        var encodedTargets: [String: [String: Any]] = [:]
        for target in targets where target.id > 0 {
            var entry: [String: Any] = [:]
            if let note = StakeoutTarget.normalizedNote(target.note) {
                entry["note"] = note
            }
            if let color = target.color {
                entry["color"] = color
            }
            encodedTargets[String(target.id)] = entry
        }
        let payload: [String: Any] = [
            "key": apiKey,
            "user": "MacTorn",
            "targets": encodedTargets
        ]
        return try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
    }

    nonisolated static func decodeYATATargets(from data: Data) -> [ImportedStakeoutTarget]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        guard let rawTargets = root["targets"] as? [String: Any] else {
            return nil
        }

        var parsed: [ImportedStakeoutTarget] = []
        parsed.reserveCapacity(rawTargets.count)
        for (key, value) in rawTargets {
            guard let id = Int(key.trimmingCharacters(in: .whitespacesAndNewlines)), id > 0 else {
                continue
            }
            let dict = value as? [String: Any]
            let name = dict?["name"] as? String
            let note = dict?["note"] as? String
            let color = CommunityFeedSupport.parseInt(dict?["color"])
            parsed.append(ImportedStakeoutTarget(id: id, name: name, note: note, color: color))
        }
        return parsed.sorted { $0.id < $1.id }
    }

    nonisolated static func decodeYATAError(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let errorValue = root["error"] else {
            return nil
        }
        if let dict = errorValue as? [String: Any],
           let message = TornPlayerStatus.boundedText(dict["error"], maxLength: 160) {
            return message
        }
        if let message = TornPlayerStatus.boundedText(errorValue, maxLength: 160) {
            return message
        }
        return "Request rejected by YATA."
    }

    nonisolated static func decodeExportSuccessMessage(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              root["error"] == nil,
              let rawMessage = root["message"] as? String else {
            return nil
        }
        return TornPlayerStatus.boundedText(rawMessage, maxLength: 160)
    }
}
