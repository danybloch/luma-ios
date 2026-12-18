import Foundation
import UIKit
import ImageIO
import CryptoKit

/// Stable, case-insensitive identities. Unknown metadata is never searched online.
struct ArtworkLookup: Hashable, Sendable {
    enum Kind: String, Hashable, Sendable { case album, artist }
    let kind: Kind
    let artist: String
    let album: String

    static func normalize(_ value: String) -> String {
        value.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            .lowercased(with: Locale(identifier: "en_US_POSIX"))
            .precomposedStringWithCanonicalMapping
    }

    static func album(artist: String, title: String) -> Self? {
        let artist = normalize(artist), title = normalize(title)
        guard !["", "unknown artist", "unknown"].contains(artist),
              !["", "unknown album", "imported audio", "unknown"].contains(title) else { return nil }
        return Self(kind: .album, artist: artist, album: title)
    }

    static func artist(_ name: String) -> Self? {
        let name = normalize(name)
        guard !["", "unknown artist", "unknown", "various artists"].contains(name) else { return nil }
        return Self(kind: .artist, artist: name, album: "")
    }

    var key: String {
        let text = [kind.rawValue, artist, album].joined(separator: "\u{0}")
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func file(in directory: URL, custom: Bool = false) -> URL {
        directory.appendingPathComponent(key + (custom ? ".custom.jpg" : ".jpg"))
    }
}

struct ArtworkSource: Equatable, Sendable {
    let url: URL
    var fallbackFLAC: URL? = nil
    var lookup: ArtworkLookup? = nil
    var directory: URL? = nil
    var allowNetwork = false
    var revision = 0
}

struct ArtworkTint: Equatable, Sendable {
    let red: Double
    let green: Double
    let blue: Double
    static let neutral = ArtworkTint(red: 0.45, green: 0.45, blue: 0.45)
}

struct ArtworkCredit: Codable, Equatable, Sendable {
    let author: String
    let license: String
    let licenseURL: URL?
    let sourceURL: URL
}

/// Immutable, decoded artwork; UIKit images are only rendered, never mutated.
final class ArtworkAsset: @unchecked Sendable {
    let image: UIImage
    let tint: ArtworkTint
    let credit: ArtworkCredit?
    init(image: UIImage, tint: ArtworkTint, credit: ArtworkCredit? = nil) {
        self.image = image; self.tint = tint; self.credit = credit
    }
}

/// All network lookups share an actor and rate limit. Never downgrade redirect URLs to HTTP.
private final class ArtworkRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask,
                                willPerformHTTPRedirection response: HTTPURLResponse,
                                newRequest request: URLRequest,
                                completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        guard let url = request.url, var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let host = components.host?.lowercased(),
              Self.allowed(host) else { completionHandler(nil); return }
        components.scheme = "https"
        guard let safe = components.url else { completionHandler(nil); return }
        var updated = request
        updated.url = safe
        completionHandler(updated)
    }

    nonisolated static func allowed(_ host: String) -> Bool {
        ["musicbrainz.org", "coverartarchive.org", "archive.org",
         "www.wikidata.org", "wikidata.org", "commons.wikimedia.org", "upload.wikimedia.org"].contains(host)
            || host.hasSuffix(".archive.org")
    }
}

actor ArtworkLoader {
    static let shared = ArtworkLoader()
    private let cache = NSCache<NSURL, ArtworkAsset>()
    private var pending: [URL: Task<ArtworkAsset?, Never>] = [:]
    private var retryAt: [URL: Date] = [:]
    private var nextMusicBrainzRequest = Date.distantPast
    private var serviceCooldown: [String: Date] = [:]
    private var outcomes: [URL: String] = [:]

    init() {
        cache.totalCostLimit = 32 * 1_024 * 1_024
        cache.countLimit = 64
    }

    func load(_ url: URL) async -> ArtworkAsset? {
        await load(ArtworkSource(url: url))
    }

    func load(_ input: ArtworkSource) async -> ArtworkAsset? {
        // A manual replacement is explicit. Otherwise, embedded/local art wins.
        if let lookup = input.lookup, let directory = input.directory,
           let custom = localAsset(lookup.file(in: directory, custom: true)) { return custom }
        if let local = localAsset(input.url, fallbackFLAC: input.fallbackFLAC) { return local }
        guard let lookup = input.lookup, let directory = input.directory else { return nil }
        let file = lookup.file(in: directory)
        if let saved = localAsset(file, credit: storedCredit(for: file)) { return saved }
        guard input.allowNetwork, !Task.isCancelled else { return nil }
        let downloaded = await onlineAsset(lookup, directory: directory)
        // A manual choice made while a request is running must not be replaced.
        return localAsset(lookup.file(in: directory, custom: true)) ?? downloaded
    }

    func loadArtist(_ lookup: ArtworkLookup, directory: URL, allowNetwork: Bool) async -> ArtworkAsset? {
        guard lookup.kind == .artist else { return nil }
        let file = lookup.file(in: directory)
        if let custom = localAsset(lookup.file(in: directory, custom: true)) { return custom }
        if let credit = storedCredit(for: file), let saved = localAsset(file, credit: credit) { return saved }
        guard allowNetwork, !Task.isCancelled else { return nil }
        let downloaded = await onlineAsset(lookup, directory: directory)
        return localAsset(lookup.file(in: directory, custom: true)) ?? downloaded
    }

    private func creditURL(for file: URL) -> URL { file.appendingPathExtension("json") }
    private func storedCredit(for file: URL) -> ArtworkCredit? {
        guard let data = try? Data(contentsOf: creditURL(for: file)) else { return nil }
        return try? JSONDecoder().decode(ArtworkCredit.self, from: data)
    }

    private func thumbnail(_ source: CGImageSource?) -> CGImage? {
        guard let source else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1_024,
            kCGImageSourceShouldCacheImmediately: true
        ] as CFDictionary)
    }

    private func localAsset(_ url: URL, fallbackFLAC: URL? = nil, credit: ArtworkCredit? = nil) -> ArtworkAsset? {
        if let cached = cache.object(forKey: url as NSURL) { return cached }
        let exists = FileManager.default.fileExists(atPath: url.path)
        let source = exists && url.pathExtension.lowercased() != "flac"
            ? CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) : nil
        var decoded = thumbnail(source)
        let flac = fallbackFLAC ?? (url.pathExtension.lowercased() == "flac" ? url : nil)
        if decoded == nil, let flac, let data = EmbeddedArtwork.flacPicture(at: flac) {
            decoded = thumbnail(CGImageSourceCreateWithData(data as CFData, nil))
        }
        guard let image = decoded else { return nil }
        let asset = ArtworkAsset(image: UIImage(cgImage: image), tint: Self.dominantTint(in: image), credit: credit)
        cache.setObject(asset, forKey: url as NSURL, cost: image.bytesPerRow * image.height)
        return asset
    }

    private func onlineAsset(_ lookup: ArtworkLookup, directory: URL, force: Bool = false) async -> ArtworkAsset? {
        let file = lookup.file(in: directory)
        if let task = pending[file] { return await task.value }
        if !force {
            guard Date() >= (retryAt[file] ?? .distantPast) else { return nil }
            guard pending.count < 32 else {
                outcomes[file] = "The artwork queue is busy. Open this album or artist again in a moment."
                return nil
            }
        }
        let task = Task { await self.fetchAndSave(lookup, directory: directory) }
        pending[file] = task
        let result = await task.value
        pending[file] = nil
        return result
    }

    /// User-initiated lookup can retry a missing result without waiting for its negative cache.
    /// Do not remove a custom or embedded cover.
    func downloadReport(_ lookup: ArtworkLookup, directory: URL) async -> String {
        let file = lookup.file(in: directory)
        if localAsset(lookup.file(in: directory, custom: true)) != nil {
            return "A custom image is already saved. Use automatic artwork to remove it first."
        }
        if let cached = localAsset(file, credit: storedCredit(for: file)),
           lookup.kind == .album || cached.credit != nil {
            return "Artwork is already saved and available offline."
        }
        let name = lookup.kind == .album ? "\(lookup.artist) — \(lookup.album)" : lookup.artist
        if await onlineAsset(lookup, directory: directory, force: true) != nil {
            return "Downloaded and saved artwork for \(name)."
        }
        return "\(name)\n\n\(outcomes[file] ?? "No artwork could be downloaded. Try again later.")"
    }

    private func fetchAndSave(_ lookup: ArtworkLookup, directory: URL) async -> ArtworkAsset? {
        let file = lookup.file(in: directory)
        do {
            let result: (Data, ArtworkCredit?)?
            switch lookup.kind {
            case .album: result = try await albumImage(lookup)
            case .artist: result = try await artistImage(lookup)
            }
            guard let (data, credit) = result else {
                retryAt[file] = Date().addingTimeInterval(3600)
                outcomes[file] = "No matching image was found."
                return nil
            }
            // Save a bounded image, not the original multi-megabyte file.
            let asset = try saveImage(data, to: file, credit: credit)
            retryAt[file] = nil
            outcomes[file] = "Artwork downloaded."
            return asset
        } catch let error as FetchError {
            if case .noMatch = error { retryAt[file] = Date().addingTimeInterval(3600) }
            else { retryAt[file] = Date().addingTimeInterval(30) }
            outcomes[file] = error.localizedDescription
            return nil
        } catch {
            retryAt[file] = Date().addingTimeInterval(30)
            outcomes[file] = error.localizedDescription
            return nil
        }
    }

    private func saveImage(_ data: Data, to file: URL, credit: ArtworkCredit?) throws -> ArtworkAsset {
        guard data.count <= 20_000_000,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = thumbnail(source),
              let jpeg = UIImage(cgImage: image).jpegData(compressionQuality: 0.88) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Write the attribution first so artist photos never appear without available credits.
        if let credit { try JSONEncoder().encode(credit).write(to: creditURL(for: file), options: .atomic) }
        try jpeg.write(to: file, options: .atomic)
        let asset = ArtworkAsset(image: UIImage(cgImage: image), tint: Self.dominantTint(in: image), credit: credit)
        cache.setObject(asset, forKey: file as NSURL, cost: image.bytesPerRow * image.height)
        return asset
    }

    func setCustomImage(_ url: URL, for lookup: ArtworkLookup, directory: URL) throws {
        let accessible = url.startAccessingSecurityScopedResource()
        defer { if accessible { url.stopAccessingSecurityScopedResource() } }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size <= 20_000_000 else { throw CocoaError(.fileReadTooLarge) }
        let data = try Data(contentsOf: url)
        _ = try saveImage(data, to: lookup.file(in: directory, custom: true), credit: nil)
    }

    func resetCustomImage(for lookup: ArtworkLookup, directory: URL) throws {
        let file = lookup.file(in: directory, custom: true)
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        cache.removeObject(forKey: file as NSURL)
        retryAt[lookup.file(in: directory)] = nil
    }

    // MARK: - Network

    private enum FetchError: LocalizedError {
        case response(String), tooLarge(String), cooldown(String, Int), noMatch(String)
        var errorDescription: String? {
            switch self {
            case .response(let message): return message
            case .tooLarge(let host): return "\(host): response is too large."
            case .cooldown(let host, let seconds): return "\(host) is rate-limiting requests. Try again in \(seconds) seconds."
            case .noMatch(let message): return message
            }
        }
    }

    private func request(_ url: URL, maxBytes: Int = 4_000_000) async throws -> Data? {
        guard url.scheme == "https", let host = url.host?.lowercased(),
              ArtworkRedirectDelegate.allowed(host) else { throw FetchError.response("Invalid artwork URL.") }
        var request = URLRequest(url: url, timeoutInterval: 25)
        request.setValue("Luma-iOS/1.0 (https://github.com/danybloch/luma-ios)", forHTTPHeaderField: "User-Agent")
        if host == "musicbrainz.org" || url.path.hasSuffix("/api.php") {
            request.setValue("application/json", forHTTPHeaderField: "Accept")
        }
        // Each provider gets its own cooldown. A busy archive must not stop artist lookups.
        for attempt in 0...1 {
            while true {
                try Task.checkCancellation()
                let cooldown = serviceCooldown[host] ?? .distantPast
                let rateLimit = host == "musicbrainz.org" ? nextMusicBrainzRequest : .distantPast
                let delay = max(cooldown, rateLimit).timeIntervalSinceNow
                if delay <= 0 { break }
                guard delay <= 90 else { throw FetchError.cooldown(host, Int(min(86400, ceil(delay)))) }
                try await Task.sleep(for: .seconds(max(0.02, delay)))
            }
            if host == "musicbrainz.org" { nextMusicBrainzRequest = Date().addingTimeInterval(1.1) }
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await URLSession.shared.data(for: request, delegate: ArtworkRedirectDelegate())
            } catch {
                throw FetchError.response("\(host): \(error.localizedDescription)")
            }
            guard let http = response as? HTTPURLResponse else { throw FetchError.response("\(host): invalid HTTP response.") }
            if http.statusCode == 404 { return nil }
            if http.statusCode == 429 || http.statusCode == 503 {
                let raw = Double(http.value(forHTTPHeaderField: "Retry-After") ?? "") ?? 8
                let seconds = raw.isFinite ? min(86400, max(5, raw)) : 60
                serviceCooldown[host] = Date().addingTimeInterval(seconds)
                if attempt == 0 && seconds <= 90 { continue }
                throw FetchError.cooldown(host, Int(ceil(seconds)))
            }
            guard (200..<300).contains(http.statusCode) else {
                throw FetchError.response("\(host): HTTP \(http.statusCode).")
            }
            guard data.count <= maxBytes else { throw FetchError.tooLarge(host) }
            return data
        }
        throw FetchError.response("\(host): request failed.")
    }

    private func endpoint(_ base: String, _ items: [URLQueryItem]) -> URL? {
        var components = URLComponents(string: base)
        components?.queryItems = items
        // Form-style decoders otherwise interpret a literal plus as a space.
        if let query = components?.percentEncodedQuery { components?.percentEncodedQuery = query.replacingOccurrences(of: "+", with: "%2B") }
        return components?.url
    }

    private func quoted(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private struct Artist: Decodable, Sendable { let id: String; let name: String }
    private struct ArtistCredit: Decodable, Sendable {
        let name: String?
        let artist: Artist
        let joinphrase: String?
    }
    private struct ReleaseGroup: Decodable, Sendable {
        let id: String
        let title: String
        let artistCredit: [ArtistCredit]?
        enum CodingKeys: String, CodingKey { case id, title; case artistCredit = "artist-credit" }
    }
    private struct GroupResponse: Decodable, Sendable {
        let groups: [ReleaseGroup]
        enum CodingKeys: String, CodingKey { case groups = "release-groups" }
    }
    private struct CoverManifest: Decodable, Sendable {
        struct Image: Decodable, Sendable {
            let id: String
            let front: Bool
            let approved: Bool?
            enum CodingKeys: String, CodingKey { case id, front, approved }
            init(from decoder: Decoder) throws {
                let c = try decoder.container(keyedBy: CodingKeys.self)
                if let text = try? c.decode(String.self, forKey: .id) { id = text }
                else { id = String(try c.decode(Int64.self, forKey: .id)) }
                front = try c.decode(Bool.self, forKey: .front)
                approved = try c.decodeIfPresent(Bool.self, forKey: .approved)
            }
        }
        let release: String
        let images: [Image]
    }
    private struct ArtistResponse: Decodable, Sendable { let artists: [Artist] }
    private struct Release: Decodable, Sendable {
        struct CoverArt: Decodable, Sendable { let front: Bool? }
        let id: String
        let coverArt: CoverArt?
        enum CodingKeys: String, CodingKey { case id; case coverArt = "cover-art-archive" }
    }
    private struct ReleaseResponse: Decodable, Sendable { let releases: [Release] }

    private func creditedName(_ credits: [ArtistCredit]) -> String {
        credits.map { ($0.name ?? $0.artist.name) + ($0.joinphrase ?? "") }.joined()
    }

    private func albumImage(_ lookup: ArtworkLookup) async throws -> (Data, ArtworkCredit?)? {
        let query = "releasegroup:\(quoted(lookup.album)) AND artist:\(quoted(lookup.artist))"
        guard let url = endpoint("https://musicbrainz.org/ws/2/release-group", [
            URLQueryItem(name: "query", value: query), URLQueryItem(name: "fmt", value: "json"),
            URLQueryItem(name: "limit", value: "25")
        ]), let data = try await request(url) else { return nil }
        let groups = try JSONDecoder().decode(GroupResponse.self, from: data).groups
        let exact = groups.filter { group in
            guard ArtworkLookup.normalize(group.title) == lookup.album,
                  let credits = group.artistCredit else { return false }
            return ArtworkLookup.normalize(creditedName(credits)) == lookup.artist ||
                (credits.count == 1 && ArtworkLookup.normalize(credits[0].artist.name) == lookup.artist)
        }
        // Ambiguous same-name release groups are deliberately not guessed.
        guard exact.count == 1, let group = exact.first, UUID(uuidString: group.id) != nil else {
            throw FetchError.noMatch(exact.isEmpty
                ? "MusicBrainz: no exact album and artist match."
                : "MusicBrainz: multiple matching albums; automatic selection would be ambiguous.")
        }
        // The release-group manifest is usually a direct JSON response. Use its archive
        // identifier to request HTTPS thumbnails without an HTTP cover-art redirect.
        let manifestURL = URL(string: "https://coverartarchive.org/release-group/\(group.id)/")!
        if let data = try? await request(manifestURL),
           let manifest = try? JSONDecoder().decode(CoverManifest.self, from: data),
           let release = URL(string: manifest.release)?.lastPathComponent,
           UUID(uuidString: release) != nil,
           let front = manifest.images.first(where: { $0.front && $0.approved != false }),
           front.id.range(of: "^[0-9]+$", options: .regularExpression) != nil,
           let url = URL(string: "https://archive.org/download/mbid-\(release)/mbid-\(release)-\(front.id)-500.jpg"),
           let image = try? await request(url, maxBytes: 8_000_000) {
            return (image, nil)
        }
        let cover = URL(string: "https://coverartarchive.org/release-group/\(group.id)/front-500")!
        if let data = try await request(cover, maxBytes: 8_000_000) { return (data, nil) }

        // Some groups have no representative cover, although individual releases do.
        guard let releasesURL = endpoint("https://musicbrainz.org/ws/2/release", [
            URLQueryItem(name: "release-group", value: group.id),
            URLQueryItem(name: "status", value: "official"),
            URLQueryItem(name: "limit", value: "25"), URLQueryItem(name: "fmt", value: "json")
        ]), let releaseData = try await request(releasesURL) else { return nil }
        let releases = try JSONDecoder().decode(ReleaseResponse.self, from: releaseData).releases
        let candidates = releases.filter { $0.coverArt?.front == true } + releases.filter { $0.coverArt == nil }
        for release in candidates.prefix(3) where UUID(uuidString: release.id) != nil {
            let url = URL(string: "https://coverartarchive.org/release/\(release.id)/front-500")!
            if let data = try await request(url, maxBytes: 8_000_000) { return (data, nil) }
        }
        throw FetchError.noMatch("Cover Art Archive: a matching album was found, but no downloadable front cover is available.")
    }

    private struct ArtistRelations: Decodable, Sendable {
        struct Relation: Decodable, Sendable {
            struct Resource: Decodable, Sendable { let resource: String }
            let type: String
            let url: Resource?
        }
        let relations: [Relation]?
    }
    private struct WikidataClaims: Decodable, Sendable {
        struct Claim: Decodable, Sendable {
            struct Snak: Decodable, Sendable {
                struct Value: Decodable, Sendable {
                    // Decode only a P18 string; other properties have non-string values.
                    let value: String?
                    enum CodingKeys: String, CodingKey { case value }
                    init(from decoder: Decoder) throws {
                        let container = try decoder.container(keyedBy: CodingKeys.self)
                        value = try? container.decode(String.self, forKey: .value)
                    }
                }
                let datavalue: Value?
            }
            let rank: String?
            let mainsnak: Snak
        }
        let claims: [String: [Claim]]
    }
    private struct CommonsResponse: Decodable, Sendable {
        struct Query: Decodable, Sendable { let pages: [Page] }
        struct Page: Decodable, Sendable { let imageinfo: [ImageInfo]? }
        struct ImageInfo: Decodable, Sendable {
            struct Meta: Decodable, Sendable { let value: String }
            let thumburl: URL?
            let descriptionurl: URL?
            let extmetadata: [String: Meta]?
        }
        let query: Query?
    }

    private func plain(_ value: String?) -> String {
        (value ?? "").replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func artistImage(_ lookup: ArtworkLookup) async throws -> (Data, ArtworkCredit?)? {
        guard let searchURL = endpoint("https://musicbrainz.org/ws/2/artist", [
            URLQueryItem(name: "query", value: "artist:\(quoted(lookup.artist))"),
            URLQueryItem(name: "fmt", value: "json"), URLQueryItem(name: "limit", value: "25")
        ]), let search = try await request(searchURL) else { return nil }
        let exact = try JSONDecoder().decode(ArtistResponse.self, from: search).artists
            .filter { ArtworkLookup.normalize($0.name) == lookup.artist }
        guard exact.count == 1, let artist = exact.first, UUID(uuidString: artist.id) != nil else {
            throw FetchError.noMatch(exact.isEmpty
                ? "MusicBrainz: no exact artist match."
                : "MusicBrainz: multiple artists share this name.")
        }
        guard let artistURL = endpoint("https://musicbrainz.org/ws/2/artist/\(artist.id)", [
                URLQueryItem(name: "inc", value: "url-rels"), URLQueryItem(name: "fmt", value: "json")
              ]), let relationData = try await request(artistURL) else { return nil }
        let relations = try JSONDecoder().decode(ArtistRelations.self, from: relationData).relations ?? []
        let ids = Set(relations.compactMap { relation -> String? in
            guard relation.type == "wikidata", let resource = relation.url?.resource,
                  let url = URL(string: resource), ["wikidata.org", "www.wikidata.org"].contains(url.host ?? ""),
                  url.lastPathComponent.range(of: "^Q[0-9]+$", options: .regularExpression) != nil else { return nil }
            return url.lastPathComponent
        })
        guard ids.count == 1, let id = ids.first else {
            throw FetchError.noMatch("MusicBrainz: no unambiguous Wikidata link for this artist.")
        }
        guard let wikidataURL = endpoint("https://www.wikidata.org/w/api.php", [
                URLQueryItem(name: "action", value: "wbgetclaims"), URLQueryItem(name: "entity", value: id),
                URLQueryItem(name: "property", value: "P18"), URLQueryItem(name: "format", value: "json")
              ]), let imageData = try await request(wikidataURL) else { return nil }
        let claims = try JSONDecoder().decode(WikidataClaims.self, from: imageData).claims["P18"] ?? []
        let preferred = claims.filter { $0.rank == "preferred" }
        let images = preferred.isEmpty ? claims.filter { $0.rank != "deprecated" } : preferred
        guard !images.isEmpty else { throw FetchError.noMatch("Wikidata: no photo listed for this artist.") }
        for claim in images.prefix(3) {
            guard let filename = claim.mainsnak.datavalue?.value, !filename.isEmpty,
                  let commonsURL = endpoint("https://commons.wikimedia.org/w/api.php", [
                    URLQueryItem(name: "action", value: "query"), URLQueryItem(name: "prop", value: "imageinfo"),
                    URLQueryItem(name: "titles", value: "File:" + filename),
                    URLQueryItem(name: "iiprop", value: "url|extmetadata"), URLQueryItem(name: "iiurlwidth", value: "640"),
                    URLQueryItem(name: "iiextmetadatafilter", value: "Artist|Attribution|LicenseShortName|LicenseUrl"),
                    URLQueryItem(name: "format", value: "json"), URLQueryItem(name: "formatversion", value: "2")
                  ]), let commonsData = try await request(commonsURL) else { continue }
            let response = try JSONDecoder().decode(CommonsResponse.self, from: commonsData)
            guard let info = response.query?.pages.first?.imageinfo?.first,
                  let thumb = info.thumburl, thumb.host == "upload.wikimedia.org",
                  let source = info.descriptionurl, source.scheme == "https", source.host == "commons.wikimedia.org",
                  let metadata = info.extmetadata else { continue }
            let license = plain(metadata["LicenseShortName"]?.value)
            let lower = license.lowercased()
            let author = plain(metadata["Attribution"]?.value ?? metadata["Artist"]?.value)
            var licenseComponents = URLComponents(string: plain(metadata["LicenseUrl"]?.value))
            if licenseComponents?.host == "creativecommons.org" { licenseComponents?.scheme = "https" }
            let licenseURL = licenseComponents?.url
            // Use only well-known reusable licenses with their attribution available.
            let publicDomain = lower == "public domain" || lower.hasPrefix("cc0") || lower == "pdm"
            let attribution = lower.hasPrefix("cc by") && !lower.contains("-nc") && !lower.contains("-nd")
            guard publicDomain || (attribution && !author.isEmpty && licenseURL?.scheme == "https"),
                  let data = try await request(thumb, maxBytes: 8_000_000) else { continue }
            let credit = ArtworkCredit(author: author, license: license, licenseURL: licenseURL, sourceURL: source)
            return (data, credit)
        }
        throw FetchError.noMatch("Wikimedia Commons: no suitable downloadable photo with attribution was found.")
    }

    nonisolated static func dominantTint(in image: CGImage) -> ArtworkTint {
        let side = 40
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        let rendered = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: buffer.baseAddress, width: side, height: side, bitsPerComponent: 8,
                                          bytesPerRow: side * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.interpolationQuality = .low
            context.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        guard rendered else { return .neutral }
        struct Bucket {
            var count = 0
            var red = 0.0
            var green = 0.0
            var blue = 0.0
        }
        var buckets = [Bucket](repeating: Bucket(), count: 512)
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = Double(pixels[index + 3]) / 255
            guard alpha > 0.5 else { continue }
            let r = min(1, Double(pixels[index]) / 255 / alpha)
            let g = min(1, Double(pixels[index + 1]) / 255 / alpha)
            let b = min(1, Double(pixels[index + 2]) / 255 / alpha)
            guard max(r, g, b) > 0.08, min(r, g, b) < 0.95 else { continue }
            let key = min(7, Int(r * 8)) * 64 + min(7, Int(g * 8)) * 8 + min(7, Int(b * 8))
            buckets[key].count += 1
            buckets[key].red += r; buckets[key].green += g; buckets[key].blue += b
        }
        guard let dominant = buckets.max(by: { $0.count < $1.count }), dominant.count > 0 else { return .neutral }
        let count = Double(dominant.count)
        return ArtworkTint(red: dominant.red / count, green: dominant.green / count, blue: dominant.blue / count)
    }
}
