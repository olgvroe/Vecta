import CryptoKit
import Foundation
import Network
import OSLog
import Security

/// Localhost-only HTTP/1.1 API (`127.0.0.1`) so local AI agents (Codex, Antigravity,
/// Claude, OpenCode) can list recordings, search transcripts with speaker attribution,
/// and queue local transcription without touching recorder transport or cloud services.
@MainActor final class NativeLocalAPIServer {
    struct DiscoveryState: Codable {
        let enabled: Bool
        let url: String
        let host: String
        let port: UInt16
        let token: String
        let pid: Int32
        let updatedAt: Date
    }

    private struct HTTPRequest {
        let method: String
        let path: String
        let query: [String: String]
        let headers: [String: String]
        let body: Data
    }

    private struct HTTPResponse {
        let status: Int
        let reason: String
        let contentType: String
        let body: Data

        static func json(_ status: Int, _ reason: String, object: Any) -> HTTPResponse {
            let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
            return HTTPResponse(status: status, reason: reason, contentType: "application/json; charset=utf-8", body: data)
        }

        static func text(_ status: Int, _ reason: String, body: String) -> HTTPResponse {
            HTTPResponse(status: status, reason: reason, contentType: "text/plain; charset=utf-8", body: Data(body.utf8))
        }

        func wireData() -> Data {
            var header = "HTTP/1.1 \(status) \(reason)\r\n"
            header += "Content-Type: \(contentType)\r\n"
            header += "Content-Length: \(body.count)\r\n"
            header += "Cache-Control: no-store\r\n"
            header += "X-Content-Type-Options: nosniff\r\n"
            header += "Connection: close\r\n\r\n"
            var data = Data(header.utf8)
            data.append(body)
            return data
        }
    }

    nonisolated static let defaultPort: UInt16 = 17420
    private static let enabledKey = "Vecta.localAPI.enabled"
    private static let portKey = "Vecta.localAPI.port"
    private nonisolated static let maxRequestBytes = 256 * 1024

    private let logger = Logger(subsystem: "app.vecta.mac", category: "LocalAPI")
    private let queue = DispatchQueue(label: "app.vecta.mac.local-api")
    private weak var model: NativeMacModel?
    private var listener: NWListener?
    private(set) var activePort: UInt16 = defaultPort
    private(set) var token: String = ""
    private(set) var isRunning = false
    var onStateChanged: ((Bool, UInt16, String) -> Void)?

    private var tokenURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/VectaServices/local-api-token.txt")
    }

    private var discoveryURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Vecta/api.json")
    }

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? true
    }

    static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: enabledKey)
    }

    static func configuredPort(defaults: UserDefaults = .standard) -> UInt16 {
        let raw = defaults.integer(forKey: portKey)
        if raw >= 1024 && raw <= 65535 { return UInt16(raw) }
        return defaultPort
    }

    static func agentSetupPrompt(port: UInt16, bundledSkillPath: String?, language: VectaLanguage = VL.language) -> String {
        let skillSource = bundledSkillPath ?? "/Applications/Vecta.app/Contents/Resources/AgentSkill"
        if language == .english {
            return """
            Connect my local Vecta app (Plaud recorder & local transcription on this Mac) and install its agent skill so you can read my recordings and speaker-attributed transcripts in future chats.

            Connection details:
            - Localhost-only HTTP API: http://127.0.0.1:\(port)
            - Discovery config (mode 600, contains `url`, `token`, `enabled`): ~/Library/Application Support/Vecta/api.json
            - Bundled skill files inside Vecta.app: \(skillSource) (contains `SKILL.md` and `scripts/vecta_api.py`)

            What to do:
            1. Never print or expose the Bearer token in chat or save it into any repo/notes. Always read it at runtime from `~/Library/Application Support/Vecta/api.json`.
            2. Install the `lite-vecta` skill from `\(skillSource)` into `~/.agents/skills/lite-vecta` (preserving `SKILL.md` and executable `scripts/vecta_api.py`). Also symlink it into any installed agent skill folders present on this Mac (`~/.config/opencode/skills/lite-vecta`, `~/.claude/skills/lite-vecta`, `~/.codex/skills/lite-vecta`).
            3. Verify the connection by running:
               - `python3 ~/.agents/skills/lite-vecta/scripts/vecta_api.py health`
               - `python3 ~/.agents/skills/lite-vecta/scripts/vecta_api.py list --limit 5`
            4. Confirm to me that the skill is installed and list how many recordings are visible.

            API reference (Bearer token from `api.json`, except `/v1/health`):
            - `GET /v1/health` - app status, version, build
            - `GET /v1/recordings?q=&from=&to=&has_transcript=&has_audio=&limit=50&offset=0` - list recordings
            - `GET /v1/recordings/{id}` - recording metadata, speaker-attributed segments, and raw transcript
            - `GET /v1/recordings/{id}/transcript?format=text|json` - raw transcript with speaker names and `[MM:SS]` timestamps
            - `GET /v1/search?q=...&limit=20` - search across recording titles and spoken segments
            - `POST /v1/recordings/{id}/transcribe` - queue local offline transcription + speaker diarization
            """
        }
        return """
        Подключи локальное приложение Vecta на этом Mac (записи с диктофона Plaud и локальные расшифровки со спикерами) и установи скилл `lite-vecta`, чтобы в будущих чатах ты мог забирать мои записи и транскрипты.

        Данные для подключения:
        - Локальный HTTP API (только 127.0.0.1): http://127.0.0.1:\(port)
        - Конфиг с адресом и Bearer-токеном (права 600): ~/Library/Application Support/Vecta/api.json
        - Готовые файлы скилла внутри приложения: \(skillSource) (`SKILL.md` и `scripts/vecta_api.py`)

        Что нужно сделать:
        1. Никогда не выводи сам Bearer-токен в чат и не сохраняй его в файлы проектов — всегда читай его в рантайме из `~/Library/Application Support/Vecta/api.json`.
        2. Установи скилл `lite-vecta`: скопируй `SKILL.md` и `scripts/vecta_api.py` из `\(skillSource)` в `~/.agents/skills/lite-vecta` (сделай `scripts/vecta_api.py` исполняемым) и создай симлинки в существующие каталоги скиллов твоих агентов на этом Mac (`~/.config/opencode/skills/lite-vecta`, `~/.claude/skills/lite-vecta`, `~/.codex/skills/lite-vecta`), если эти папки есть. Если есть `~/.agents/skills-sync.sh`, запусти его.
        3. Проверь подключение двумя командами:
           - `python3 ~/.agents/skills/lite-vecta/scripts/vecta_api.py health`
           - `python3 ~/.agents/skills/lite-vecta/scripts/vecta_api.py list --limit 5`
        4. Подтверди мне, что скилл установлен, API отвечает и сколько записей видно.

        Справка по HTTP API (заголовок `Authorization: Bearer <token>` из `api.json`, кроме `/v1/health`):
        - `GET /v1/health` — статус, версия и номер билда
        - `GET /v1/recordings?q=&from=&to=&has_transcript=&has_audio=&limit=50&offset=0` — список записей
        - `GET /v1/recordings/{id}` — карточка записи: метаданные, сырой транскрипт со спикерами и сегменты
        - `GET /v1/recordings/{id}/transcript?format=text|json` — чистый сырой транскрипт со спикерами и таймкодами `[MM:SS]`
        - `GET /v1/search?q=...&limit=20` — поиск по заголовкам и репликам расшифровок
        - `POST /v1/recordings/{id}/transcribe` — поставить запись на локальную расшифровку со спикерами
        """
    }

    init(model: NativeMacModel) {
        self.model = model
        self.token = Self.loadOrCreateToken(at: tokenURL)
        self.activePort = Self.configuredPort()
    }

    func startIfEnabled() {
        guard !VectaRuntimePreferences.isVerification else { return }
        if Self.isEnabled() {
            start(preferredPort: Self.configuredPort())
        } else {
            stop()
        }
    }

    func start(preferredPort: UInt16 = defaultPort) {
        guard !VectaRuntimePreferences.isVerification else { return }
        stop(writeDiscovery: false)
        if token.isEmpty { token = Self.loadOrCreateToken(at: tokenURL) }
        let candidates: [UInt16] = [preferredPort] + (0..<10).compactMap { offset in
            let next = Int(preferredPort) + offset + 1
            return next <= 65535 ? UInt16(next) : nil
        }
        startOnFirstAvailablePort(candidates)
    }

    private func startOnFirstAvailablePort(_ ports: [UInt16]) {
        guard let portNumber = ports.first, let nwPort = NWEndpoint.Port(rawValue: portNumber) else {
            isRunning = false
            writeDiscovery(enabled: false)
            onStateChanged?(false, activePort, VL.text("Не удалось открыть локальный порт для API"))
            return
        }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
        parameters.allowLocalEndpointReuse = true
        do {
            let next = try NWListener(using: parameters)
            listener = next
            next.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self, self.listener === next else { return }
                    switch state {
                    case .ready:
                        self.activePort = portNumber
                        self.isRunning = true
                        self.writeDiscovery(enabled: true)
                        self.logger.notice("Local API listening on 127.0.0.1:\(portNumber, privacy: .public)")
                        self.onStateChanged?(true, portNumber, "http://127.0.0.1:\(portNumber)")
                    case .failed:
                        next.cancel()
                        if self.listener === next { self.listener = nil }
                        self.startOnFirstAvailablePort(Array(ports.dropFirst()))
                    case .cancelled:
                        if self.listener === next { self.listener = nil }
                        self.isRunning = false
                    default:
                        break
                    }
                }
            }
            next.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            next.start(queue: queue)
        } catch {
            startOnFirstAvailablePort(Array(ports.dropFirst()))
        }
    }

    func stop(writeDiscovery shouldWrite: Bool = true) {
        listener?.cancel()
        listener = nil
        isRunning = false
        if shouldWrite {
            writeDiscovery(enabled: false)
            onStateChanged?(false, activePort, VL.text("Выключен"))
        }
    }

    func regenerateToken() -> String {
        let next = Self.generateToken()
        token = next
        Self.saveToken(next, to: tokenURL)
        writeDiscovery(enabled: isRunning)
        return next
    }

    private func writeDiscovery(enabled: Bool) {
        let state = DiscoveryState(
            enabled: enabled,
            url: "http://127.0.0.1:\(activePort)",
            host: "127.0.0.1",
            port: activePort,
            token: token,
            pid: ProcessInfo.processInfo.processIdentifier,
            updatedAt: Date()
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(state) else { return }
        let dir = discoveryURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? data.write(to: discoveryURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: discoveryURL.path)
    }

    private static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private static func loadOrCreateToken(at url: URL) -> String {
        if let existing = try? String(contentsOf: url, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           existing.count >= 32 {
            return existing
        }
        let created = generateToken()
        saveToken(created, to: url)
        return created
    }

    private static func saveToken(_ value: String, to url: URL) {
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? Data(value.utf8).write(to: url, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private nonisolated func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receiveBuffer(on: connection, accumulated: Data())
    }

    private nonisolated func receiveBuffer(on connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { connection.cancel(); return }
            if error != nil { connection.cancel(); return }
            var buffer = accumulated
            if let data { buffer.append(data) }
            if buffer.count > Self.maxRequestBytes {
                self.sendResponse(HTTPResponse.json(413, "Payload Too Large", object: ["error": "payload_too_large"]), on: connection)
                return
            }
            if let request = Self.tryParseHTTP(buffer) {
                Task { @MainActor [weak self] in
                    guard let self else { connection.cancel(); return }
                    let response = await self.handle(request)
                    self.sendResponse(response, on: connection)
                }
                return
            }
            if isComplete {
                self.sendResponse(HTTPResponse.json(400, "Bad Request", object: ["error": "bad_request"]), on: connection)
                return
            }
            self.receiveBuffer(on: connection, accumulated: buffer)
        }
    }

    private nonisolated func sendResponse(_ response: HTTPResponse, on connection: NWConnection) {
        connection.send(content: response.wireData(), completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private nonisolated static func tryParseHTTP(_ data: Data) -> HTTPRequest? {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerRange = data.range(of: separator) else { return nil }
        guard let headerText = String(data: data[..<headerRange.lowerBound], encoding: .utf8) else { return nil }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ", maxSplits: 2)
        guard parts.count >= 2 else { return nil }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[name] = value
            }
        }
        let expectedBody = Int(headers["content-length"] ?? "0") ?? 0
        guard expectedBody >= 0, expectedBody <= maxRequestBytes else { return nil }
        let bodyStart = headerRange.upperBound
        guard data.count - bodyStart >= expectedBody else { return nil }
        let body = data.subdata(in: bodyStart..<(bodyStart + expectedBody))
        let components = URLComponents(string: "http://127.0.0.1" + rawTarget)
        let path = components?.path ?? rawTarget
        var query: [String: String] = [:]
        for item in components?.queryItems ?? [] {
            if let value = item.value { query[item.name] = value }
        }
        return HTTPRequest(method: method, path: path, query: query, headers: headers, body: body)
    }

    private func isAuthorized(_ request: HTTPRequest) -> Bool {
        guard let header = request.headers["authorization"] else { return false }
        let prefix = "Bearer "
        guard header.hasPrefix(prefix) else { return false }
        let candidate = Array(header.dropFirst(prefix.count).utf8)
        let expected = Array(token.utf8)
        guard candidate.count == expected.count, !expected.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<expected.count { diff |= candidate[i] ^ expected[i] }
        return diff == 0
    }

    private func handle(_ request: HTTPRequest) async -> HTTPResponse {
        if request.method == "GET" && request.path == "/v1/health" {
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
            let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "100"
            return .json(200, "OK", object: [
                "ok": true,
                "app": "Vecta",
                "version": version,
                "build": build,
                "api": "v1"
            ])
        }
        guard isAuthorized(request) else {
            return .json(401, "Unauthorized", object: ["error": "unauthorized"])
        }
        guard let model, let library = model.library else {
            return .json(503, "Service Unavailable", object: ["error": "library_unavailable"])
        }
        if request.method == "GET" && request.path == "/v1/recordings" {
            return await listRecordings(request: request, model: model, library: library)
        }
        if request.method == "GET" && request.path == "/v1/search" {
            return await searchRecordings(request: request, model: model, library: library)
        }
        if request.path.hasPrefix("/v1/recordings/") {
            let tail = String(request.path.dropFirst("/v1/recordings/".count))
            let segments = tail.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            if segments.count == 1 && request.method == "GET" {
                let id = segments[0].removingPercentEncoding ?? segments[0]
                return await recordingDetail(id: id, model: model, library: library)
            }
            if segments.count == 2 && segments[1] == "transcript" && request.method == "GET" {
                let id = segments[0].removingPercentEncoding ?? segments[0]
                return await recordingTranscript(id: id, query: request.query, model: model, library: library)
            }
            if segments.count == 2 && segments[1] == "transcribe" && request.method == "POST" {
                let id = segments[0].removingPercentEncoding ?? segments[0]
                return queueTranscription(id: id, body: request.body, model: model, library: library)
            }
        }
        return .json(404, "Not Found", object: ["error": "not_found"])
    }

    private func recordingKey(_ identity: NativeRecordingIdentity) -> String {
        "\(identity.serialNumber)_\(identity.sessionID)"
    }

    private func findItem(_ rawID: String, in library: NativeLibraryController) -> NativeLibraryItem? {
        if let exact = library.items.first(where: { recordingKey($0.identity) == rawID }) {
            return exact
        }
        if let byAudio = library.items.first(where: { $0.audioURL?.deletingPathExtension().lastPathComponent == rawID }) {
            return byAudio
        }
        if let session = Int(rawID) {
            let matches = library.items.filter { $0.identity.sessionID == session }
            if matches.count == 1 { return matches[0] }
        }
        return nil
    }

    private func parseISO(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: raw) { return date }
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: raw) { return date }
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.dateFormat = "yyyy-MM-dd"
        return day.date(from: raw)
    }

    private func isoString(_ date: Date) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        return iso.string(from: date)
    }

    private func bestLocalResult(for item: NativeLibraryItem, library: NativeLibraryController) async -> AIProcessingResult? {
        guard item.audioURL != nil, let history = try? await library.localHistory(for: item.identity) else { return nil }
        return history.first(where: { !($0.transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            ?? history.first
    }

    private func resolvedResult(for item: NativeLibraryItem, model: NativeMacModel, library: NativeLibraryController) async -> (result: AIProcessingResult, speakers: AIRecordingSpeakers)? {
        guard let best = await bestLocalResult(for: item, library: library) else { return nil }
        let root = model.processingRoot ?? model.localAI?.root
        let speakers = await Task.detached(priority: .userInitiated) {
            Self.resolveSpeakers(for: best, root: root, includeAlignment: true)
        }.value
        return (best, speakers)
    }

    private nonisolated static func resolveSpeakers(for result: AIProcessingResult, root: URL?, includeAlignment: Bool) -> AIRecordingSpeakers {
        guard let root else { return AIRecordingSpeakers.initial(result.segments) }
        let key = SHA256.hash(data: Data((result.request.audioSHA256 + (result.request.transcriptRequestID ?? result.request.id).uuidString).utf8))
            .map { String(format: "%02x", $0) }.joined()
        let conversationStore = AIConversationStore(root: root)
        if let recording = try? conversationStore.recording(key, segments: result.segments) {
            if includeAlignment, let voices = try? conversationStore.voices() {
                let alignment = try? LocalAIFileStore(root: root).speakerAlignment(for: result)
                return voices.resolving(recording, result: result, alignment: alignment, key: key)
            }
            return recording
        }
        return AIRecordingSpeakers.initial(result.segments)
    }

    private func formattedTranscript(result: AIProcessingResult, speakers: AIRecordingSpeakers) -> (text: String, segments: [[String: Any]], speakerList: [[String: Any]]) {
        let rendered = speakers.rendered(result)
        var lines: [String] = []
        var segmentJSON: [[String: Any]] = []
        for seg in rendered.segments {
            let speakerName = seg.speaker ?? VL.text("Спикер")
            lines.append("[\(clock(seg.start))] \(speakerName): \(seg.text)")
            var entry: [String: Any] = [
                "id": seg.id,
                "start": seg.start,
                "end": seg.end,
                "speaker": speakerName,
                "text": seg.text
            ]
            if let sid = seg.speakerID { entry["speaker_id"] = sid }
            segmentJSON.append(entry)
        }
        let text = lines.isEmpty ? (rendered.readableTranscript ?? result.transcript ?? "") : lines.joined(separator: "\n")
        let speakerList: [[String: Any]] = speakers.identities.values.sorted { $0.id < $1.id }.map { identity in
            [
                "id": identity.id,
                "name": identity.displayName,
                "origin": identity.origin
            ]
        }
        return (text, segmentJSON, speakerList)
    }

    private func listRecordings(request: HTTPRequest, model: NativeMacModel, library: NativeLibraryController) async -> HTTPResponse {
        let queryText = request.query["q"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let fromDate = parseISO(request.query["from"])
        let toDate: Date? = {
            guard let raw = request.query["to"] else { return nil }
            guard let parsed = parseISO(raw) else { return nil }
            if raw.count == 10 { return parsed.addingTimeInterval(86_399) }
            return parsed
        }()
        let wantTranscript = request.query["has_transcript"].map { $0.lowercased() == "true" || $0 == "1" }
        let wantAudio = request.query["has_audio"].map { $0.lowercased() == "true" || $0 == "1" }
        let limit = min(500, max(1, Int(request.query["limit"] ?? "50") ?? 50))
        let offset = max(0, Int(request.query["offset"] ?? "0") ?? 0)

        var prefiltered: [NativeLibraryItem] = []
        prefiltered.reserveCapacity(library.items.count)
        for item in library.items {
            if let fromDate, item.createdAt < fromDate { continue }
            if let toDate, item.createdAt > toDate { continue }
            let hasAudio = item.audioURL != nil
            if let wantAudio, hasAudio != wantAudio { continue }
            if !queryText.isEmpty && !item.displayTitle.lowercased().contains(queryText) && !item.title.lowercased().contains(queryText) {
                continue
            }
            prefiltered.append(item)
        }

        let root = model.processingRoot ?? model.localAI?.root
        var entries: [[String: Any]] = []
        let candidates: ArraySlice<NativeLibraryItem>
        let totalCount: Int
        if wantTranscript == nil {
            totalCount = prefiltered.count
            candidates = offset < totalCount ? prefiltered[offset..<min(totalCount, offset + limit)] : []
        } else {
            totalCount = prefiltered.count
            candidates = prefiltered[...]
        }
        let targetCount = wantTranscript == nil ? candidates.count : (offset + limit)
        for item in candidates {
            let best = await bestLocalResult(for: item, library: library)
            let hasTranscript = !(best?.transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !(item.local?.transcript ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if let wantTranscript, hasTranscript != wantTranscript { continue }
            let speakers: AIRecordingSpeakers? = best.map { Self.resolveSpeakers(for: $0, root: root, includeAlignment: false) }
            var seenSpeakers = Set<String>()
            let speakerNames = (speakers?.identities.values.sorted { $0.id < $1.id }.map(\.displayName) ?? [])
                .filter { seenSpeakers.insert($0).inserted }
            var row: [String: Any] = [
                "id": recordingKey(item.identity),
                "serial_number": item.identity.serialNumber,
                "session_id": item.identity.sessionID,
                "title": item.displayTitle,
                "created_at": isoString(item.createdAt),
                "duration_seconds": item.duration,
                "has_audio": item.audioURL != nil,
                "has_transcript": hasTranscript,
                "speakers": speakerNames
            ]
            if item.duration > 0 {
                row["ended_at"] = isoString(item.createdAt.addingTimeInterval(item.duration))
            }
            if let stage = best?.stage.rawValue {
                row["stage"] = stage
            }
            entries.append(row)
            if wantTranscript != nil && entries.count >= targetCount { break }
        }
        let sliced: [[String: Any]]
        let reportedTotal: Int
        if wantTranscript == nil {
            sliced = entries
            reportedTotal = totalCount
        } else {
            sliced = offset < entries.count ? Array(entries[offset..<min(entries.count, offset + limit)]) : []
            reportedTotal = entries.count
        }
        return .json(200, "OK", object: [
            "total": reportedTotal,
            "offset": offset,
            "limit": limit,
            "recordings": sliced
        ])
    }

    private func recordingDetail(id: String, model: NativeMacModel, library: NativeLibraryController) async -> HTTPResponse {
        guard let item = findItem(id, in: library) else {
            return .json(404, "Not Found", object: ["error": "recording_not_found"])
        }
        var payload: [String: Any] = [
            "id": recordingKey(item.identity),
            "serial_number": item.identity.serialNumber,
            "session_id": item.identity.sessionID,
            "title": item.displayTitle,
            "created_at": isoString(item.createdAt),
            "duration_seconds": item.duration,
            "has_audio": item.audioURL != nil
        ]
        if item.duration > 0 {
            payload["ended_at"] = isoString(item.createdAt.addingTimeInterval(item.duration))
        }
        if let resolved = await resolvedResult(for: item, model: model, library: library) {
            let formatted = formattedTranscript(result: resolved.result, speakers: resolved.speakers)
            payload["stage"] = resolved.result.stage.rawValue
            payload["speech_engine"] = resolved.result.request.selectedSpeechEngine.rawValue
            payload["transcript_text"] = formatted.text
            payload["segments"] = formatted.segments
            payload["speakers"] = formatted.speakerList
        } else if let legacy = item.local?.transcript, !legacy.isEmpty {
            payload["transcript_text"] = legacy
            payload["segments"] = []
            payload["speakers"] = []
        } else {
            payload["transcript_text"] = ""
            payload["segments"] = []
            payload["speakers"] = []
        }
        return .json(200, "OK", object: payload)
    }

    private func recordingTranscript(id: String, query: [String: String], model: NativeMacModel, library: NativeLibraryController) async -> HTTPResponse {
        guard let item = findItem(id, in: library) else {
            return .json(404, "Not Found", object: ["error": "recording_not_found"])
        }
        let format = (query["format"] ?? "json").lowercased()
        let resolved = await resolvedResult(for: item, model: model, library: library)
        if let resolved {
            let formatted = formattedTranscript(result: resolved.result, speakers: resolved.speakers)
            if format == "text" || format == "markdown" || format == "md" {
                let header = "# \(item.displayTitle)\nDate: \(isoString(item.createdAt))\n\n"
                return .text(200, "OK", body: header + formatted.text)
            }
            return .json(200, "OK", object: [
                "id": recordingKey(item.identity),
                "title": item.displayTitle,
                "created_at": isoString(item.createdAt),
                "duration_seconds": item.duration,
                "speech_engine": resolved.result.request.selectedSpeechEngine.rawValue,
                "speakers": formatted.speakerList,
                "segments": formatted.segments,
                "transcript_text": formatted.text
            ])
        }
        if let legacy = item.local?.transcript, !legacy.isEmpty {
            if format == "text" || format == "markdown" || format == "md" {
                return .text(200, "OK", body: "# \(item.displayTitle)\n\n\(legacy)")
            }
            return .json(200, "OK", object: [
                "id": recordingKey(item.identity),
                "title": item.displayTitle,
                "transcript_text": legacy,
                "speakers": [],
                "segments": []
            ])
        }
        return .json(404, "Not Found", object: ["error": "transcript_not_found"])
    }

    private func searchRecordings(request: HTTPRequest, model: NativeMacModel, library: NativeLibraryController) async -> HTTPResponse {
        let query = (request.query["q"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return .json(400, "Bad Request", object: ["error": "missing_query"])
        }
        let lowered = query.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "ru_RU"))
        let terms = lowered.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let limit = min(100, max(1, Int(request.query["limit"] ?? "20") ?? 20))
        var hits: [[String: Any]] = []

        let root = model.processingRoot ?? model.localAI?.root
        for item in library.items {
            if hits.count >= limit { break }
            let titleFolded = item.displayTitle.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "ru_RU"))
            let titleMatch = terms.allSatisfy { titleFolded.contains($0) }
            var matchedSegments: [[String: Any]] = []

            if let best = await bestLocalResult(for: item, library: library) {
                let speakers = Self.resolveSpeakers(for: best, root: root, includeAlignment: false)
                let rendered = speakers.rendered(best)
                for seg in rendered.segments {
                    let textFolded = (seg.text + " " + (seg.speaker ?? "")).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "ru_RU"))
                    if terms.allSatisfy({ textFolded.contains($0) }) {
                        matchedSegments.append([
                            "id": seg.id,
                            "start": seg.start,
                            "end": seg.end,
                            "speaker": seg.speaker ?? VL.text("Спикер"),
                            "text": seg.text
                        ])
                        if matchedSegments.count >= 5 { break }
                    }
                }
            }
            if titleMatch || !matchedSegments.isEmpty {
                hits.append([
                    "id": recordingKey(item.identity),
                    "title": item.displayTitle,
                    "created_at": isoString(item.createdAt),
                    "duration_seconds": item.duration,
                    "matched_in_title": titleMatch,
                    "matches": matchedSegments
                ])
            }
        }
        return .json(200, "OK", object: [
            "query": query,
            "count": hits.count,
            "results": hits
        ])
    }

    private func queueTranscription(id: String, body: Data, model: NativeMacModel, library: NativeLibraryController) -> HTTPResponse {
        guard let item = findItem(id, in: library) else {
            return .json(404, "Not Found", object: ["error": "recording_not_found"])
        }
        guard item.audioURL != nil else {
            return .json(409, "Conflict", object: ["error": "audio_not_on_mac"])
        }
        // Agent API queues raw speech transcription + speaker diarization only.
        model.enqueueImportedAudio([item.identity], includeSummary: false)
        return .json(202, "Accepted", object: [
            "queued": true,
            "id": recordingKey(item.identity)
        ])
    }
}
