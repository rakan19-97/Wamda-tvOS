import Foundation

// MARK: - Debrid (Real-Debrid / TorBox)
//
// Turns torrent streams (infoHash + optional fileIdx, as returned by
// the user's own add-ons) into direct HTTPS download URLs using the
// user's own API key. Keys live in the Keychain only; no key is
// bundled with the app.
//
// Verified APIs:
// Real-Debrid  https://api.real-debrid.com/rest/1.0  (Bearer key)
//   GET  /user
//   POST /torrents/addMagnet        (form: magnet=)
//   POST /torrents/selectFiles/{id} (form: files=all or ids)
//   GET  /torrents/info/{id}        (status, files, links)
//   POST /unrestrict/link           (form: link=) -> download
// TorBox       https://api.torbox.app/v1/api          (Bearer key)
//   GET  /user/me
//   POST /torrents/createtorrent    (multipart magnet, seed,
//                                    allow_zip, add_only_if_cached)
//   GET  /torrents/mylist?id=
//   GET  /torrents/requestdl?token=&torrent_id=&file_id=
//        -> data URL. This ONE endpoint takes the key as the
//        `token` query parameter (official SDKs fill it in);
//        header-only auth there fails, which is why TorBox
//        tested "connected" but never resolved a stream. The
//        URL is never logged or shown in errors.
//   Envelope: {success, error, detail, data}
//
// Wired in DetailView.debridResolved: playing an infoHash stream
// (manual row, Smart Play, or Infuse hand-off) resolves it here
// first when settings.debridProvider != .none, then plays the
// returned URL with the normal player selection. Smart/auto picks
// additionally require settings.debridAutoResolve
// (StreamRanker.isAutoCandidate).

enum DebridError: LocalizedError, Sendable {
    case noKey(DebridProvider)
    case invalidKey(DebridProvider)
    case notCached(String)
    case timedOut(String)
    case server(String)
    case network(String)
    case noProvider
    /// Torrent is not cached at the provider; adding it starts a
    /// download there and can take a long time. The UI should warn
    /// and ask, then retry `resolve(..., allowUncachedAdd: true)`.
    case uncachedNeedsConfirmation(DebridProvider)

    var errorDescription: String? {
        switch self {
        case .noKey(let provider):
            return "ما في مفتاح API محفوظ لخدمة \(provider.label). الصقه في الإعدادات ← الحسابات ← Debrid."
        case .invalidKey(let provider):
            return "مفتاح \(provider.label) غير صالح أو منتهي. تأكد من المفتاح ومن اشتراكك."
        case .notCached(let detail):
            return "هذا الرابط غير مخزّن عند خدمة Debrid بعد، وبياخذ وقت للتحميل عندهم. جرّب رابطًا ثانيًا. (\(detail))"
        case .timedOut(let detail):
            return "انتهت مهلة الانتظار عند خدمة Debrid. جرّب مرة ثانية أو اختر رابطًا ثانيًا. (\(detail))"
        case .server(let message):
            return "ردت خدمة Debrid بخطأ: \(message)"
        case .network(let message):
            return "تعذر الاتصال بخدمة Debrid. تأكد من الإنترنت وحاول مرة ثانية. (\(message))"
        case .noProvider:
            return "ما اخترت خدمة Debrid بعد. اختر Real-Debrid أو TorBox من الإعدادات ← الحسابات."
        case .uncachedNeedsConfirmation(let provider):
            return "هذا الرابط غير مخزّن عند \(provider.label) بعد. إضافته بتبدأ تحميل التورنت عندهم وقد ياخذ وقت طويل قبل ما يشتغل. جرّب رابطًا مخزّنًا (⚡) أو أكّد الإضافة."
        }
    }
}

enum DebridService {

    // MARK: Key storage (Keychain only)

    static func keychainKey(for provider: DebridProvider) -> String? {
        switch provider {
        case .realDebrid: return KeychainStore.Keys.realDebridAPIKey
        case .torBox: return KeychainStore.Keys.torBoxAPIKey
        case .none: return nil
        }
    }

    static func hasKey(for provider: DebridProvider) -> Bool {
        guard let key = keychainKey(for: provider) else { return false }
        return KeychainStore.load(key) != nil
    }

    /// False when the Keychain rejected the write/removal —
    /// the settings UI must not claim "key saved" then.
    @discardableResult
    static func saveKey(_ key: String,
                        for provider: DebridProvider) -> Bool {
        guard let storageKey = keychainKey(for: provider)
        else { return false }
        let trimmed = key.trimmingCharacters(
            in: .whitespacesAndNewlines)
        guard trimmed.count <= 512,
              !trimmed.contains(where: { $0.isWhitespace })
        else { return false }
        if trimmed.isEmpty {
            return KeychainStore.delete(storageKey)
        }
        return KeychainStore.save(trimmed, for: storageKey)
    }

    @discardableResult
    static func deleteKey(for provider: DebridProvider) -> Bool {
        guard let storageKey = keychainKey(for: provider)
        else { return false }
        return KeychainStore.delete(storageKey)
    }

    fileprivate static func apiKey(for provider: DebridProvider) throws -> String {
        guard provider != .none else { throw DebridError.noProvider }
        guard let storageKey = keychainKey(for: provider),
              let key = KeychainStore.load(storageKey), !key.isEmpty else {
            throw DebridError.noKey(provider)
        }
        return key
    }

    // MARK: Public API

    /// Test the saved key. Returns a short Arabic status line
    /// (username / plan) for display in settings.
    static func testConnection(provider: DebridProvider) async throws -> String {
        switch provider {
        case .realDebrid: return try await RealDebrid.test()
        case .torBox: return try await TorBox.test()
        case .none: throw DebridError.noProvider
        }
    }

    /// Resolve an infoHash stream to a direct playable URL.
    /// Polls briefly for cached/downloaded state; throws a clear
    /// Arabic error when the torrent is not cached yet.
    /// True when `error` is the uncached-add confirmation state:
    /// show a warning, and on user confirm retry with
    /// `allowUncachedAdd: true`.
    static func isUncachedConfirmation(_ error: Error) -> Bool {
        if case DebridError.uncachedNeedsConfirmation = error {
            return true
        }
        return false
    }

    /// Concurrent resolves of the same stream (manual tap +
    /// Smart Play + Infuse hand-off racing) used to add the
    /// same torrent to the provider several times. Identical
    /// in-flight resolves share one task.
    private static let inFlightLock = NSLock()
    private static var inFlight: [String: Task<URL, Error>] = [:]

    static func resolve(provider: DebridProvider,
                        infoHash: String,
                        fileIdx: Int?,
                        allowUncachedAdd: Bool = false)
        async throws -> URL {
        let hash = normalizedInfoHash(infoHash)
        guard !hash.isEmpty else {
            throw DebridError.server("رابط بدون infoHash صالح")
        }
        // A negative/absurd file index is corrupt add-on data;
        // treat it as "no index" instead of letting it alias
        // some provider file id.
        let fileIdx = fileIdx.flatMap {
            (0...10_000).contains($0) ? $0 : nil
        }
        guard provider != .none else {
            throw DebridError.noProvider
        }
        // Key fingerprint in the dedupe key: swapping the API
        // key mid-flight must not serve the old account's URL.
        let keyFingerprint = (try? apiKey(for: provider))
            .map { String($0.hashValue) } ?? "-"
        let dedupeKey = "\(provider.rawValue)|\(hash)"
            + "|\(fileIdx.map(String.init) ?? "-")"
            + "|\(allowUncachedAdd)|\(keyFingerprint)"
        inFlightLock.lock()
        if let existing = inFlight[dedupeKey] {
            inFlightLock.unlock()
            return try await existing.value
        }
        let task = Task<URL, Error> {
            switch provider {
            case .realDebrid:
                return try await RealDebrid.resolve(
                    infoHash: hash, fileIdx: fileIdx,
                    allowUncachedAdd: allowUncachedAdd)
            case .torBox:
                return try await TorBox.resolve(
                    infoHash: hash, fileIdx: fileIdx,
                    allowUncachedAdd: allowUncachedAdd)
            case .none:
                throw DebridError.noProvider
            }
        }
        inFlight[dedupeKey] = task
        inFlightLock.unlock()
        defer {
            inFlightLock.lock()
            if inFlight[dedupeKey] == task {
                inFlight.removeValue(forKey: dedupeKey)
            }
            inFlightLock.unlock()
        }
        return try await task.value
    }

    /// A provider-returned playable URL: https only, real
    /// host, no embedded credentials. (The path/query may
    /// carry the provider's own download token — that is the
    /// point of the link — but it is never logged or put in
    /// an error.)
    fileprivate static func validatedDownloadURL(
        _ raw: String?) -> URL? {
        guard let raw, raw.count <= 8_192,
              SecretRedactor.isAcceptableWebURL(
                raw, requireHTTPS: true),
              let url = URL(string: raw) else { return nil }
        return url
    }

    /// Convenience using the user's settings (provider + auto flag
    /// is the caller's decision; this only checks the provider).
    static func resolve(settings: CustomizationSettings,
                        infoHash: String,
                        fileIdx: Int?,
                        allowUncachedAdd: Bool = false)
        async throws -> URL {
        try await resolve(provider: settings.debridProvider,
                          infoHash: infoHash, fileIdx: fileIdx,
                          allowUncachedAdd: allowUncachedAdd)
    }

    static func magnet(infoHash: String) -> String {
        "magnet:?xt=urn:btih:\(infoHash)"
    }

    /// Canonical infoHash: hex hashes lowercased (providers key
    /// cache lookups by the lowercase form, so an uppercase hash
    /// read as "not cached"), base32 kept as-is. Anything that
    /// is neither shape is rejected instead of being sent as a
    /// magnet that can never resolve.
    static func normalizedInfoHash(_ raw: String) -> String {
        let hash = raw.trimmingCharacters(
            in: .whitespacesAndNewlines)
        let hex = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        if hash.count == 40,
           hash.unicodeScalars.allSatisfy({ hex.contains($0) }) {
            return hash.lowercased()
        }
        let base32 = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        if hash.count == 32,
           hash.uppercased().unicodeScalars
               .allSatisfy({ base32.contains($0) }) {
            return hash.uppercased()
        }
        return ""
    }

    fileprivate static func isVideoFileName(_ name: String) -> Bool {
        let lowered = name.lowercased()
        // Samples/trailers are video files too — never the
        // fallback pick for the actual title.
        if lowered.contains("sample")
            || lowered.contains("trailer") {
            return false
        }
        let extensions = [".mkv", ".mp4", ".m4v", ".avi", ".mov",
                          ".webm", ".ts", ".m2ts", ".wmv", ".mpg",
                          ".mpeg", ".flv", ".ogv", ".iso"]
        return extensions.contains { lowered.hasSuffix($0) }
    }

    // MARK: Shared HTTP helpers

    fileprivate static func request(
        _ urlString: String,
        method: String = "GET",
        bearer: String? = nil,
        form: [String: String]? = nil,
        multipart: [String: String]? = nil,
        provider: DebridProvider
    ) async throws -> [String: Any] {
        guard let url = URL(string: urlString) else {
            throw DebridError.server("رابط خدمة غير صالح")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 30
        if let bearer {
            req.setValue("Bearer \(bearer)",
                         forHTTPHeaderField: "Authorization")
        }
        if let form {
            req.setValue("application/x-www-form-urlencoded",
                         forHTTPHeaderField: "Content-Type")
            req.httpBody = form
                .map { "\(escape($0.key))=\(escape($0.value))" }
                .joined(separator: "&")
                .data(using: .utf8)
        }
        if let multipart {
            let boundary = "WamdaBoundary\(UUID().uuidString)"
            req.setValue("multipart/form-data; boundary=\(boundary)",
                         forHTTPHeaderField: "Content-Type")
            var body = Data()
            for (name, value) in multipart {
                body.append("--\(boundary)\r\n".data(using: .utf8)!)
                body.append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n"
                    .data(using: .utf8)!)
                body.append("\(value)\r\n".data(using: .utf8)!)
            }
            body.append("--\(boundary)--\r\n".data(using: .utf8)!)
            req.httpBody = body
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await BoundedHTTP.data(
                for: req, limit: 2_000_000)
        } catch BoundedHTTP.Failure.tooLarge {
            throw DebridError.server(
                "استجابة خدمة Debrid كبيرة بشكل غير معتاد")
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // URLError text can embed the request URL — for
            // TorBox requestdl that URL carries the API key.
            throw DebridError.network(SecretRedactor.scrub(
                error.localizedDescription,
                secrets: [bearer ?? ""]))
        }
        let json = (try? JSONSerialization.jsonObject(with: data))
            as? [String: Any] ?? [:]
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw DebridError.invalidKey(provider)
            }
            if !(200...299).contains(http.statusCode) {
                // Surface the provider's own detail (TorBox
                // envelope `detail`, RD `error`) instead of
                // returning the error body as if it were data
                // — that made failures look like empty success.
                let detail = (json["detail"] as? String)
                    ?? (json["error"] as? String)
                    ?? "HTTP \(http.statusCode)"
                let lowered = detail.lowercased()
                if lowered.contains("auth")
                    || lowered.contains("token")
                    || lowered.contains("api key") {
                    throw DebridError.invalidKey(provider)
                }
                throw DebridError.server(SecretRedactor.scrub(
                    detail, secrets: [bearer ?? ""]))
            }
        }
        return json
    }

    fileprivate static func escape(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed)
            ?? value
    }

    fileprivate static func intValue(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let string = value as? String { return Int(string) }
        return nil
    }

    fileprivate static func doubleValue(_ value: Any?) -> Double? {
        if let number = value as? NSNumber { return number.doubleValue }
        if let string = value as? String { return Double(string) }
        return nil
    }
}

// MARK: - Real-Debrid

private enum RealDebrid {
    static let base = "https://api.real-debrid.com/rest/1.0"

    static func test() async throws -> String {
        let key = try DebridService.apiKey(for: .realDebrid)
        let json = try await DebridService.request(
            "\(base)/user", bearer: key, provider: .realDebrid)
        guard let username = json["username"] as? String else {
            throw DebridError.invalidKey(.realDebrid)
        }
        let type = (json["type"] as? String) ?? ""
        let displayUsername = String(username.prefix(80))
        let premium = DebridService.intValue(json["premium"]) ?? 0
        if type == "premium" || premium > 0 {
            let days = premium / 86400
            return "متصل: \(displayUsername) — Premium (متبقي تقريبًا \(days) يوم)"
        }
        return "متصل: \(displayUsername) — حساب مجاني (روابط التورنت تحتاج Premium عادة)"
    }

    static func resolve(infoHash: String, fileIdx: Int?,
                        allowUncachedAdd: Bool) async throws -> URL {
        let key = try DebridService.apiKey(for: .realDebrid)
        if !allowUncachedAdd {
            try await requireCached(infoHash: infoHash,
                                    fileIdx: fileIdx, key: key)
        }
        let added = try await DebridService.request(
            "\(base)/torrents/addMagnet", method: "POST", bearer: key,
            form: ["magnet": DebridService.magnet(infoHash: infoHash)],
            provider: .realDebrid)
        guard let torrentID = added["id"] as? String,
              !torrentID.isEmpty, torrentID.count <= 64,
              torrentID.allSatisfy({
                  $0.isLetter || $0.isNumber
                      || $0 == "-" || $0 == "_"
              }) else {
            throw DebridError.server(SecretRedactor.scrub(
                (added["error"] as? String) ?? "تعذر إضافة التورنت",
                secrets: [key]))
        }
        // Select all files; the wanted one is picked from links
        // after. Re-adding an already-downloaded torrent makes
        // selectFiles fail (nothing left to select) — that must
        // not abort a resolve whose links are already ready, so
        // only auth failures are fatal here; the poll below
        // reports the real state.
        do {
            _ = try await DebridService.request(
                "\(base)/torrents/selectFiles/\(torrentID)",
                method: "POST", bearer: key,
                form: ["files": "all"], provider: .realDebrid)
        } catch DebridError.invalidKey {
            throw DebridError.invalidKey(.realDebrid)
        } catch {
            // Fall through to the status poll.
        }

        // Poll briefly: cached torrents finish almost immediately.
        var info: [String: Any] = [:]
        var status = ""
        for _ in 0..<15 {
            try Task.checkCancellation()
            info = try await DebridService.request(
                "\(base)/torrents/info/\(torrentID)",
                bearer: key, provider: .realDebrid)
            status = (info["status"] as? String) ?? ""
            if status == "downloaded" { break }
            if status == "error" || status == "dead"
                || status == "virus" || status == "magnet_error" {
                throw DebridError.notCached("حالة التورنت: \(status)")
            }
            try await Task.sleep(for: .seconds(2))
        }
        guard status == "downloaded" else {
            throw DebridError.timedOut("حالة التورنت: \(status)")
        }
        let files = (info["files"] as? [[String: Any]]) ?? []
        let links = (info["links"] as? [String]) ?? []
        guard !links.isEmpty else {
            throw DebridError.notCached("لا توجد روابط جاهزة")
        }
        // fileIdx indexes the torrent's file list. RD returns
        // files[] with 1-based ids (array order is not a
        // contract) and links[] covering ONLY the selected
        // files, in selected order. The old code used fileIdx
        // directly as a links[] index, so any unselected or
        // non-video file before the wanted one shifted the pick
        // onto the wrong file. Map properly: order files by id,
        // take fileIdx, then find that file's position among
        // the selected files — that position is the links[]
        // index.
        let orderedFiles: [[String: Any]]
        if files.allSatisfy({
            DebridService.intValue($0["id"]) != nil
        }) {
            orderedFiles = files.sorted {
                (DebridService.intValue($0["id"]) ?? 0)
                    < (DebridService.intValue($1["id"]) ?? 0)
            }
        } else {
            orderedFiles = files
        }
        let hasSelectionInfo = orderedFiles.contains {
            $0["selected"] != nil
        }
        let selectedPositions: [Int] = orderedFiles.indices.filter {
            !hasSelectionInfo
                || (DebridService.intValue(
                    orderedFiles[$0]["selected"]) ?? 0) != 0
        }
        func linkIndex(forFilePosition position: Int) -> Int? {
            guard let selectedIndex = selectedPositions
                    .firstIndex(of: position),
                  links.indices.contains(selectedIndex)
            else { return nil }
            return selectedIndex
        }
        var chosenLinkIndex: Int? = nil
        if let fileIdx {
            if orderedFiles.indices.contains(fileIdx) {
                chosenLinkIndex = linkIndex(
                    forFilePosition: fileIdx)
            }
            // The add-on named a specific file (an episode).
            // If it cannot be mapped, playing the largest
            // file instead silently plays the WRONG episode —
            // fail honestly so another stream can be picked.
            guard chosenLinkIndex != nil else {
                throw DebridError.notCached(
                    "الملف المطلوب غير جاهز عند Real-Debrid")
            }
        }
        if chosenLinkIndex == nil {
            // Fallback: largest selected VIDEO file (the old
            // largest-anything pick could land on a sample or
            // an archive); largest selected file of any kind
            // only when no video file is present.
            let candidates = selectedPositions.filter {
                linkIndex(forFilePosition: $0) != nil
            }
            let videos = candidates.filter {
                DebridService.isVideoFileName(
                    orderedFiles[$0]["path"] as? String ?? "")
            }
            let pool = videos.isEmpty ? candidates : videos
            if let largest = pool.max(by: {
                (DebridService.doubleValue(
                    orderedFiles[$0]["bytes"]) ?? 0)
                    < (DebridService.doubleValue(
                        orderedFiles[$1]["bytes"]) ?? 0)
            }) {
                chosenLinkIndex = linkIndex(forFilePosition: largest)
            }
        }
        guard let chosenLinkIndex else {
            throw DebridError.notCached("لا توجد روابط جاهزة")
        }
        let unrestricted = try await DebridService.request(
            "\(base)/unrestrict/link", method: "POST", bearer: key,
            form: ["link": links[chosenLinkIndex]], provider: .realDebrid)
        guard let url = DebridService.validatedDownloadURL(
                unrestricted["download"] as? String) else {
            throw DebridError.server(SecretRedactor.scrub(
                (unrestricted["error"] as? String)
                    ?? "تعذر فتح الرابط",
                secrets: [key]))
        }
        return url
    }
}

extension RealDebrid {
    /// Best-effort cache check via instantAvailability. A
    /// positively-empty answer means not cached -> confirmation
    /// state BEFORE addMagnet starts anything. Endpoint errors /
    /// unexpected payloads are treated as "unknown" and playback
    /// proceeds (the endpoint has been unreliable historically;
    /// blocking on it would break cached playback).
    static func requireCached(infoHash: String, fileIdx: Int?,
                              key: String) async throws {
        let json: [String: Any]
        do {
            json = try await DebridService.request(
                "\(base)/torrents/instantAvailability/\(infoHash)",
                bearer: key, provider: .realDebrid)
        } catch DebridError.invalidKey {
            throw DebridError.invalidKey(.realDebrid)
        } catch {
            return
        }
        if json.isEmpty {
            throw DebridError.uncachedNeedsConfirmation(.realDebrid)
        }
        // Shape: { "<hash>": { "rd": [ {...} ] } } when cached.
        // Each rd variant maps RD file ids (1-based, as strings)
        // to file info: the torrent being cached is not enough
        // when the REQUESTED file is missing from every variant
        // (partial cache), so check the file too when known.
        if let entry = json[infoHash.lowercased()] as? [String: Any]
            ?? json[infoHash] as? [String: Any] {
            let rd = entry["rd"] as? [Any] ?? []
            if rd.isEmpty {
                throw DebridError.uncachedNeedsConfirmation(
                    .realDebrid)
            }
            if let fileIdx {
                let wantedID = String(fileIdx + 1)
                var sawFileMap = false
                var fileCached = false
                for variant in rd {
                    guard let map = variant as? [String: Any],
                          map.keys.contains(where: {
                              Int($0) != nil
                          }) else { continue }
                    sawFileMap = true
                    if map[wantedID] != nil { fileCached = true }
                }
                if sawFileMap, !fileCached {
                    throw DebridError.uncachedNeedsConfirmation(
                        .realDebrid)
                }
            }
        }
        // Any other non-empty shape: unknown, proceed.
    }
}

// MARK: - TorBox

private enum TorBox {
    static let base = "https://api.torbox.app/v1/api"

    /// Unwrap the {success, error, detail, data} envelope.
    private static func unwrap(_ json: [String: Any]) throws -> Any? {
        if let success = json["success"] as? Bool, !success {
            let detail = (json["detail"] as? String)
                ?? (json["error"] as? String) ?? "خطأ غير معروف"
            let lowered = detail.lowercased()
            if lowered.contains("auth")
                || lowered.contains("token")
                || lowered.contains("api key") {
                throw DebridError.invalidKey(.torBox)
            }
            throw DebridError.server(
                SecretRedactor.scrub(detail))
        }
        return json["data"]
    }

    static func test() async throws -> String {
        let key = try DebridService.apiKey(for: .torBox)
        let json = try await DebridService.request(
            "\(base)/user/me", bearer: key, provider: .torBox)
        guard let data = try unwrap(json) as? [String: Any],
              data["email"] != nil || data["plan"] != nil else {
            throw DebridError.invalidKey(.torBox)
        }
        let email = String(
            ((data["email"] as? String) ?? "TorBox").prefix(120))
        let plan = DebridService.intValue(data["plan"]) ?? 0
        var status = plan > 0
            ? "متصل فعليًا بـ TorBox: \(email) — خطة مدفوعة"
            : "متصل فعليًا بـ TorBox: \(email) — خطة مجانية (روابط التورنت قد تكون محدودة)"
        if let expiry = data["premium_expires_at"] as? String,
           expiry.count >= 10 {
            status += " — تنتهي \(expiry.prefix(10))"
        }
        return status
    }

    static func resolve(infoHash: String, fileIdx: Int?,
                        allowUncachedAdd: Bool) async throws -> URL {
        let key = try DebridService.apiKey(for: .torBox)
        let created: [String: Any]
        do {
            created = try await DebridService.request(
                "\(base)/torrents/createtorrent", method: "POST",
                bearer: key,
                multipart: [
                    "magnet": DebridService.magnet(
                        infoHash: infoHash),
                    "seed": "1",
                    "allow_zip": "false",
                    // Cached-only unless the user confirmed adding
                    // an uncached torrent (warning state).
                    "add_only_if_cached":
                        allowUncachedAdd ? "false" : "true"
                ],
                provider: .torBox)
        } catch DebridError.server(let detail)
            where !allowUncachedAdd
                && detail.lowercased().contains("cach") {
            throw DebridError.uncachedNeedsConfirmation(.torBox)
        }
        let createdData: [String: Any]?
        do {
            createdData = try unwrap(created) as? [String: Any]
        } catch DebridError.server(let detail)
            where !allowUncachedAdd
                && detail.lowercased().contains("cach") {
            throw DebridError.uncachedNeedsConfirmation(.torBox)
        }
        guard let torrentID = DebridService.intValue(
            createdData?["torrent_id"] ?? createdData?["id"]) else {
            throw DebridError.server("تعذر إضافة التورنت إلى TorBox")
        }

        var torrent: [String: Any] = [:]
        var ready = false
        for _ in 0..<15 {
            try Task.checkCancellation()
            let list = try await DebridService.request(
                "\(base)/torrents/mylist?id=\(torrentID)",
                bearer: key, provider: .torBox)
            let data = try unwrap(list)
            if let dict = data as? [String: Any] {
                torrent = dict
            } else if let array = data as? [[String: Any]],
                      let first = array.first {
                torrent = first
            }
            let present = (torrent["download_present"] as? Bool) ?? false
            let finished = (torrent["download_finished"] as? Bool) ?? false
            if present || finished { ready = true; break }
            try await Task.sleep(for: .seconds(2))
        }
        guard ready else {
            throw DebridError.timedOut("التورنت لسا يتحمّل عند TorBox")
        }
        let files = (torrent["files"] as? [[String: Any]]) ?? []
        guard !files.isEmpty else {
            throw DebridError.notCached("لا توجد ملفات جاهزة")
        }
        // fileIdx indexes the torrent's file list in torrent
        // order. TorBox assigns file ids in that order but the
        // files[] array order is not guaranteed, so index into
        // the id-sorted list — indexing the raw array picked
        // the wrong episode whenever TorBox shuffled it. An id
        // match (0- or 1-based) is the fallback, then the
        // largest video file.
        let orderedFiles: [[String: Any]]
        if files.allSatisfy({
            DebridService.intValue($0["id"]) != nil
        }) {
            orderedFiles = files.sorted {
                (DebridService.intValue($0["id"]) ?? 0)
                    < (DebridService.intValue($1["id"]) ?? 0)
            }
        } else {
            orderedFiles = files
        }
        var chosen: [String: Any]? = nil
        if let fileIdx {
            if orderedFiles.indices.contains(fileIdx) {
                chosen = orderedFiles[fileIdx]
            } else {
                chosen = orderedFiles.first {
                    let id = DebridService.intValue($0["id"])
                    return id == fileIdx || id == fileIdx + 1
                }
            }
            // Named file not found: never substitute the
            // largest file (wrong episode) silently.
            guard chosen != nil else {
                throw DebridError.notCached(
                    "الملف المطلوب غير جاهز عند TorBox")
            }
        }
        if chosen == nil {
            let videos = orderedFiles.filter {
                DebridService.isVideoFileName(
                    $0["name"] as? String
                        ?? $0["short_name"] as? String ?? "")
            }
            let pool = videos.isEmpty ? orderedFiles : videos
            chosen = pool.max {
                (DebridService.doubleValue($0["size"]) ?? 0)
                    < (DebridService.doubleValue($1["size"]) ?? 0)
            }
        }
        guard let chosen else {
            throw DebridError.notCached("لا توجد ملفات جاهزة")
        }
        guard let fileID = DebridService.intValue(chosen["id"]) else {
            throw DebridError.server("ملف بدون معرّف")
        }
        // requestdl authenticates via the `token` query
        // parameter (official TorBox SDK behaviour); the
        // bearer header alone is rejected there. This URL is
        // built in memory only — never logged, never put in
        // an error message.
        let dl = try await DebridService.request(
            "\(base)/torrents/requestdl"
                + "?token=\(DebridService.escape(key))"
                + "&torrent_id=\(torrentID)&file_id=\(fileID)"
                + "&zip_link=false&redirect=false",
            bearer: key, provider: .torBox)
        guard let url = DebridService.validatedDownloadURL(
                try unwrap(dl) as? String) else {
            throw DebridError.server("تعذر جلب رابط التحميل من TorBox")
        }
        return url
    }
}
