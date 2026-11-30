import Foundation
import ImageIO
import Security
import Darwin

enum Credentials {
    static func read(_ account: String) -> String {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "dev.flowerfx.koharu.ipad", kSecAttrAccount as String: account, kSecReturnData as String: true, kSecMatchLimit as String: kSecMatchLimitOne]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess, let data = item as? Data else { return "" }
        return String(data: data, encoding: .utf8) ?? ""
    }
    static func save(_ value: String, _ account: String) throws {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "dev.flowerfx.koharu.ipad", kSecAttrAccount as String: account]
        if value.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw AppError.message(L("Could not save credential in Keychain")) }
            return
        }
        let attributes: [String: Any] = [kSecValueData as String: Data(value.utf8)]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecSuccess { return }
        guard status == errSecItemNotFound else { throw AppError.message(L("Could not save credential in Keychain")) }
        var add = query
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw AppError.message(L("Could not save credential in Keychain")) }
    }
}

final class RedirectBoundary: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let allowed: @Sendable (URL) -> Bool
    init(_ allowed: @escaping @Sendable (URL) -> Bool) { self.allowed = allowed }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(request.url.map(allowed) == true ? request : nil)
    }
}

actor SourceImages {
    private static let rawkumaSession = makeSession(setCookies: true) {
        SourceChapter.isRawkumaImage($0.absoluteString)
    }
    private static let mangaDexSession = makeSession(setCookies: false) { _ in false }
    private let source: SourceChapter
    private let mangaDexChapter: UUID?
    private let session: URLSession
    private var reassignedURLs: [String: String]?

    init(source: SourceChapter) {
        self.source = source
        let mangaDexChapter = MangaDex.chapterID(source.url)
        self.mangaDexChapter = mangaDexChapter
        session = mangaDexChapter == nil ? Self.rawkumaSession : Self.mangaDexSession
    }

    private static func makeSession(setCookies: Bool, redirects: @escaping @Sendable (URL) -> Bool) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 90
        config.httpShouldSetCookies = setCookies
        // MangaDex gives the app the exact assigned image URL. A volunteer
        // node cannot redirect the app to a different origin.
        return URLSession(configuration: config, delegate: RedirectBoundary(redirects), delegateQueue: nil)
    }

    func fetch(url: String, chapter: UUID, previous: MangaPage?, revalidate: Bool, disk: LibraryDisk) async throws -> MangaPage {
        let identity = MangaDex.imageIdentity(url)
        let assigned = identity.flatMap { reassignedURLs?[$0] } ?? url
        guard SourceChapter.isImage(assigned, for: source.url), var address = URL(string: assigned) else {
            throw AppError.message(L("Invalid source image"))
        }
        let existing = previous.map { disk.pageURL(chapter, $0.original) }
        let cached = existing.map { FileManager.default.fileExists(atPath: $0.path) } == true
        if cached && !revalidate, var previous {
            previous.source = address.absoluteString
            return previous
        }
        let validators = cached ? previous : nil
        let downloaded: (URL, HTTPURLResponse)
        do {
            downloaded = try await transfer(address, validators: validators)
        } catch {
            try Task.checkCancellation()
            guard reassignedURLs == nil, let mangaDexChapter, let identity else { throw error }
            let urls = try await MangaDex.imageURLs(for: mangaDexChapter)
            let identities = urls.compactMap(MangaDex.imageIdentity)
            guard identities.count == urls.count, identities == source.images.compactMap(MangaDex.imageIdentity),
                  let index = identities.firstIndex(of: identity), let next = URL(string: urls[index]) else {
                throw AppError.message(L("The MangaDex chapter changed during download. Open it again."))
            }
            reassignedURLs = Dictionary(uniqueKeysWithValues: zip(identities, urls))
            address = next
            downloaded = try await transfer(address, validators: validators)
        }
        let (temporary, http) = downloaded
        defer { try? FileManager.default.removeItem(at: temporary) }
        if http.statusCode == 304, var previous = validators {
            previous.source = address.absoluteString
            return previous
        }
        let size = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= 32 * 1024 * 1024,
              let image = CGImageSourceCreateWithURL(temporary as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int, let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 20000, height <= 30000, width * height <= 24_000_000 else {
            throw AppError.message(L("Image is invalid or too large for on-device processing"))
        }
        let bytes = try Data(contentsOf: temporary, options: .mappedIfSafe)
        let filename = digest(bytes) + ".image"
        let destination = disk.pageURL(chapter, filename)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: destination.path) { try bytes.write(to: destination, options: .atomic) }
        var page = previous?.original == filename ? previous! : MangaPage(source: address.absoluteString, original: filename)
        page.source = address.absoluteString
        page.etag = http.value(forHTTPHeaderField: "ETag")
        page.modified = http.value(forHTTPHeaderField: "Last-Modified")
        return page
    }

    private func transfer(_ address: URL, validators: MangaPage?) async throws -> (URL, HTTPURLResponse) {
        var request = URLRequest(url: address)
        request.setValue(mangaDexChapter == nil ? "KoharuPad/0.1" : MangaDex.userAgent, forHTTPHeaderField: "User-Agent")
        if mangaDexChapter == nil { request.setValue(source.url, forHTTPHeaderField: "Referer") }
        if let previous = validators {
            if let etag = previous.etag { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
            if let modified = previous.modified { request.setValue(modified, forHTTPHeaderField: "If-Modified-Since") }
        }
        let started = Date()
        let temporary: URL
        let response: URLResponse
        do {
            (temporary, response) = try await session.download(for: request)
        } catch {
            try Task.checkCancellation()
            if mangaDexChapter != nil {
                await MangaDex.report(address, success: false, cached: false, bytes: 0, duration: max(0, Int(Date().timeIntervalSince(started) * 1000)))
            }
            throw error
        }
        let http = response as? HTTPURLResponse
        let success = http?.statusCode == 200 || (http?.statusCode == 304 && validators != nil)
        if mangaDexChapter != nil {
            let size = (try? temporary.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            let cacheHit = http?.value(forHTTPHeaderField: "X-Cache")?.hasPrefix("HIT") == true
            await MangaDex.report(address, success: success, cached: cacheHit, bytes: size, duration: max(0, Int(Date().timeIntervalSince(started) * 1000)))
        }
        if success, let http { return (temporary, http) }
        try? FileManager.default.removeItem(at: temporary)
        guard let http else { throw AppError.message(L("Invalid image response")) }
        throw AppError.message("HTTP \(http.statusCode): \(address.lastPathComponent)")
    }
}

enum LMStudio {
    struct Server: Identifiable { var url: String; var models: [String]; var id: String { url } }
    static func baseURL(_ text: String) throws -> URL {
        guard let url = URL(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              ["http", "https"].contains(url.scheme ?? ""), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.path.isEmpty || url.path == "/" else { throw AppError.message(L("Enter a server root URL without /v1")) }
        return url
    }
    static func session(timeout: Double = 120) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout; config.timeoutIntervalForResource = timeout
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config, delegate: RedirectBoundary { _ in false }, delegateQueue: nil)
    }
    static func models(_ server: String, token: String = "") async throws -> [String] {
        let base = try baseURL(server)
        var request = URLRequest(url: base.appendingPathComponent("api/v1/models"))
        if !token.isEmpty { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        let session = session(timeout: 5); defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 1_048_576,
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any], let models = root["models"] as? [[String: Any]] else { throw AppError.message(L("LM Studio model list is unavailable")) }
        return translationModels(models)
    }
    private static func translationModels(_ rows: [[String: Any]]) -> [String] {
        rows.filter { ["llm", "vlm"].contains($0["type"] as? String ?? "") }
            .sorted {
                let left = ($0["loaded_instances"] as? [Any])?.isEmpty == false
                let right = ($1["loaded_instances"] as? [Any])?.isEmpty == false
                if left != right { return left }
                return ($0["key"] as? String ?? "") < ($1["key"] as? String ?? "")
            }.compactMap { $0["key"] as? String }
    }
    static func privateSubnets() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var result = Set<String>(); var item = list
        while let pointer = item {
            defer { item = pointer.pointee.ifa_next }
            guard let address = pointer.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET), let mask = pointer.pointee.ifa_netmask else { continue }
            let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let bits = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            guard bits == 0xffffff00 else { continue }
            let a = ip >> 24, b = (ip >> 16) & 255, c = (ip >> 8) & 255
            guard a == 10 || (a == 192 && b == 168) || (a == 172 && (16...31).contains(b)) else { continue }
            result.insert("\(a).\(b).\(c)")
        }
        return result.sorted()
    }
    static func discover(port: Int) async throws -> [Server] {
        let subnets = privateSubnets()
        guard !subnets.isEmpty, subnets.count <= 4, (1...65535).contains(port) else { throw AppError.message(L("No private /24 network found. Enter the server URL manually.")) }
        let addresses = subnets.flatMap { subnet in (1...254).map { "http://\(subnet).\($0):\(port)" } }
        let session = session(timeout: 1.2); defer { session.invalidateAndCancel() }
        return try await withThrowingTaskGroup(of: Server?.self) { group in
            var iterator = addresses.makeIterator()
            func probe(_ address: String) { group.addTask {
                guard let url = URL(string: address + "/api/v1/models") else { return nil }
                do {
                    let (data, response) = try await session.data(from: url)
                    guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= 1_048_576,
                          let root = try JSONSerialization.jsonObject(with: data) as? [String: Any], let models = root["models"] as? [[String: Any]], models.allSatisfy({ $0["key"] is String && $0["type"] is String }) else { return nil }
                    return Server(url: address, models: translationModels(models))
                } catch { return nil }
            } }
            for _ in 0..<32 { if let address = iterator.next() { probe(address) } }
            var result: [Server] = []
            while let server = try await group.next() {
                try Task.checkCancellation()
                if let server { result.append(server) }
                if let address = iterator.next() { probe(address) }
            }
            return result.sorted { $0.url < $1.url }
        }
    }
}
