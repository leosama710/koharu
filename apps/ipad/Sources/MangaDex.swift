import Foundation

enum MangaDex {
    static let userAgent = "KoharuPad/\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.4.0") (+https://github.com/leosama710/koharu)"

    struct Manga: Identifiable, Sendable {
        let id: UUID
        let title: String
    }

    struct Entry: Identifiable, Sendable {
        let id: UUID
        let title: String
        let number: String?
        let language: String
        let groups: [String]
    }

    struct ChapterPage: Sendable {
        let entries: [Entry]
        let nextOffset: Int?
    }

    static func chapterID(_ address: String) -> UUID? {
        guard let parts = URLComponents(string: address),
              parts.scheme == "https", ["mangadex.org", "www.mangadex.org"].contains(parts.host?.lowercased() ?? ""),
              parts.port == nil || parts.port == 443, parts.user == nil, parts.password == nil else { return nil }
        let path = parts.percentEncodedPath.split(separator: "/")
        guard (2...3).contains(path.count), path[0] == "chapter",
              path.count == 2 || path[2].utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        return UUID(uuidString: String(path[1]))
    }

    static func search(_ title: String) async throws -> [Manga] {
        let list: CollectionResponse<MangaResource> = try await get("/manga", [
            URLQueryItem(name: "title", value: title),
            URLQueryItem(name: "limit", value: "24"),
        ])
        return list.data.compactMap { item in
            preferredTitle(item.attributes.title).map { Manga(id: item.id, title: $0) }
        }
    }

    static func chapters(for manga: UUID, offset: Int = 0) async throws -> ChapterPage {
        guard (0..<10_000).contains(offset) else { return ChapterPage(entries: [], nextOffset: nil) }
        let limit = min(50, 10_000 - offset)
        let list: CollectionResponse<ChapterResource> = try await get("/manga/\(identifier(manga))/feed", [
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "order[chapter]", value: "desc"),
            URLQueryItem(name: "includes[]", value: "scanlation_group"),
        ])
        let nextOffset = offset + limit
        return ChapterPage(
            entries: list.data.filter(\.hosted).map(\.entry),
            nextOffset: nextOffset < min(list.total, 10_000) ? nextOffset : nil
        )
    }

    static func chapter(_ id: UUID) async throws -> SourceChapter {
        let metadata: ItemResponse<ChapterResource> = try await get("/chapter/\(identifier(id))", [
            URLQueryItem(name: "includes[]", value: "manga"),
            URLQueryItem(name: "includes[]", value: "scanlation_group"),
        ])
        guard metadata.data.id == id, metadata.data.hosted else {
            throw AppError.message(L("This chapter has no pages hosted on MangaDex."))
        }
        let entry = metadata.data.entry
        let mangaTitles = metadata.data.relationships.first { $0.type == "manga" }?.attributes?.title
        let mangaTitle = mangaTitles.flatMap(preferredTitle)
        let heading = entry.number.map { "\(L("Chapter")) \($0)" } ?? L("Chapter")
        let title = [mangaTitle, heading, entry.title.isEmpty ? nil : entry.title].compactMap { $0 }.joined(separator: " · ")
        let images = try await imageURLs(for: id)
        return try SourceChapter(
            url: "https://mangadex.org/chapter/\(identifier(id))",
            title: title,
            images: images,
            scanlationGroups: entry.groups
        ).validated()
    }

    static func imageURLs(for id: UUID) async throws -> [String] {
        let delivery: Delivery = try await get("/at-home/server/\(identifier(id))", [
            URLQueryItem(name: "forcePort443", value: "true"),
        ])
        guard let base = URL(string: delivery.baseUrl), imageServer(base),
              isChapterHash(delivery.chapter.hash),
              !delivery.chapter.data.isEmpty, delivery.chapter.data.count <= 500,
              Set(delivery.chapter.data).count == delivery.chapter.data.count,
              delivery.chapter.data.allSatisfy(safePathComponent) else {
            throw AppError.message(L("Open a MangaDex chapter containing manga pages."))
        }
        let folder = base.appendingPathComponent("data").appendingPathComponent(delivery.chapter.hash)
        return delivery.chapter.data.map { folder.appendingPathComponent($0).absoluteString }
    }

    /// Hosts and short-lived path prefixes vary between assignments. The
    /// quality, content hash, and filename identify the same page on any node.
    static func imageIdentity(_ value: String) -> String? {
        guard let url = URL(string: value), imageServer(url),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let path = components.percentEncodedPath.split(separator: "/").map(String.init)
        let page = Array(path.suffix(3))
        guard page.count == 3, ["data", "data-saver"].contains(page[0]), isChapterHash(page[1]) else { return nil }
        return page.joined(separator: "/")
    }

    private static func imageServer(_ url: URL) -> Bool {
        guard url.scheme == "https", let host = url.host?.lowercased(),
              host == "uploads.mangadex.org" || host.hasSuffix(".mangadex.network"),
              url.port == nil || url.port == 443, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        return components.percentEncodedPath.split(separator: "/").allSatisfy { safePathComponent(String($0)) }
    }

    private static func safePathComponent(_ value: String) -> Bool {
        !value.isEmpty && value != "." && value != ".." && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
        }
    }

    private static func isChapterHash(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }
    }

    private static func identifier(_ uuid: UUID) -> String { uuid.uuidString.lowercased() }

    private static func preferredTitle(_ titles: [String: String]) -> String? {
        let local = AppLocalization.shared.locale.language.languageCode?.identifier ?? "en"
        return ([titles[local], titles["en"]].compactMap { $0 } + titles.sorted { $0.key < $1.key }.map(\.value))
            .first { !$0.isEmpty }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 30
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration, delegate: RedirectBoundary { _ in false }, delegateQueue: nil)
    }()

    private static func get<T: Decodable>(_ path: String, _ query: [URLQueryItem]) async throws -> T {
        var address = URLComponents()
        address.scheme = "https"
        address.host = "api.mangadex.org"
        address.path = path
        address.queryItems = query
        address.percentEncodedQuery = address.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = address.url else { throw AppError.message(L("MangaDex is temporarily unavailable.")) }
        var request = URLRequest(url: url)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode
        if status == 429 { throw AppError.message(L("MangaDex rate limit reached. Try again later.")) }
        guard status == 200, data.count <= 2 * 1024 * 1024 else {
            throw AppError.message(L("MangaDex is temporarily unavailable."))
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    static func report(_ image: URL, success: Bool, cached: Bool, bytes: Int, duration: Int) async {
        guard image.host?.hasSuffix(".mangadex.network") == true,
              let endpoint = URL(string: "https://api.mangadex.network/report"),
              let body = try? JSONEncoder().encode(ImageReport(
                url: image.absoluteString, success: success, cached: cached, bytes: bytes, duration: duration
              )) else { return }
        var request = URLRequest(url: endpoint, timeoutInterval: 4)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        _ = try? await session.data(for: request)
    }

    private struct ImageReport: Encodable {
        let url: String
        let success: Bool
        let cached: Bool
        let bytes: Int
        let duration: Int
    }

    private struct CollectionResponse<Item: Decodable>: Decodable {
        let data: [Item]
        let total: Int
    }

    private struct ItemResponse<Item: Decodable>: Decodable {
        let data: Item
    }

    private struct MangaResource: Decodable {
        struct Attributes: Decodable { let title: [String: String] }
        let id: UUID
        let attributes: Attributes
    }

    private struct ChapterResource: Decodable {
        struct Attributes: Decodable {
            let title: String?
            let chapter: String?
            let translatedLanguage: String
            let pages: Int
            let externalUrl: String?
        }
        struct Relationship: Decodable {
            struct Attributes: Decodable {
                let title: [String: String]?
                let name: String?
            }
            let type: String
            let attributes: Attributes?
        }
        let id: UUID
        let attributes: Attributes
        let relationships: [Relationship]

        var hosted: Bool { attributes.pages > 0 && (attributes.externalUrl ?? "").isEmpty }
        var entry: Entry {
            Entry(
                id: id,
                title: attributes.title ?? "",
                number: attributes.chapter,
                language: attributes.translatedLanguage,
                groups: relationships.filter { $0.type == "scanlation_group" }.compactMap { $0.attributes?.name }
            )
        }
    }

    private struct Delivery: Decodable {
        struct Pages: Decodable {
            let hash: String
            let data: [String]
        }
        let baseUrl: String
        let chapter: Pages
    }
}
