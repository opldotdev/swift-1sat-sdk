import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import OneSatSweep

/// BRC-169 handle resolution, ported from `client/src/handles.ts`.
///
///     https://<domain>/manifest.json → metanet.handles {version 1.x, resolve?}
///     <resolve>?handle=<handle>      → HandleResolution
///
/// The resolution is accepted only when its certificate's subject is the identity key it names.
/// `@handle@alias` (a dotless ecosystem, §5.5) is resolved through ``EcosystemAlias`` when the
/// resolver is given an alias lookup, and the answer then carries the fully qualified domain.
public struct HandleResolver: Sendable {
    public static let defaultResolvePath = "/.well-known/metanet-handles/resolve"

    /// One GET. Returns the status and the body; never throws for a non-2xx status.
    public typealias Fetch = @Sendable (URL) async throws -> (status: Int, body: [UInt8])

    public struct Resolution: Equatable, Sendable {
        public let metanetHandles: String
        public let handle: String
        public let domain: String
        public let identityKey: String
        public let messagebox: String
        public let ttl: Int
        public let revoked: Bool
        public let tag: String?

        public init(
            metanetHandles: String, handle: String, domain: String, identityKey: String,
            messagebox: String, ttl: Int, revoked: Bool, tag: String? = nil
        ) {
            self.metanetHandles = metanetHandles
            self.handle = handle
            self.domain = domain
            self.identityKey = identityKey
            self.messagebox = messagebox
            self.ttl = ttl
            self.revoked = revoked
            self.tag = tag
        }
    }

    public let fetch: Fetch
    /// Finds alias claims. Without one, `@name@alias` is refused with ``HandleAliasError/notConfigured(alias:)``.
    public let aliasLookup: EcosystemAlias.Lookup?
    /// Fetches what an alias points at (the claimed domain's manifest and resolver). It must not
    /// follow redirects, since the alias was checked against the domain it names.
    public let aliasFetch: Fetch

    public init(
        fetch: @escaping Fetch = HandleResolver.urlSessionFetch,
        aliasLookup: EcosystemAlias.Lookup? = nil,
        aliasFetch: @escaping Fetch = HandleResolver.strictFetch
    ) {
        self.fetch = fetch
        self.aliasLookup = aliasLookup
        self.aliasFetch = aliasFetch
    }

    /// One GET with `URLSession.shared`. A URL loading error is thrown without its URL's query
    /// string (``OneSatLog/urlFree(thrown:)``), as every SDK transport throws it.
    public static let urlSessionFetch: Fetch = { (url: URL) async throws -> (status: Int, body: [UInt8]) in
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(from: url)
        } catch {
            throw OneSatLog.urlFree(thrown: error)
        }
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, Array(data))
    }

    /// One GET that sends no cookies, follows no redirect (a redirect comes back as its 3xx
    /// status) and gives up after 5 seconds.
    public static let strictFetch: Fetch = { (url: URL) async throws -> (status: Int, body: [UInt8]) in
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await StrictSession.shared.data(from: url)
        } catch {
            throw OneSatLog.urlFree(thrown: error)
        }
        let http = response as? HTTPURLResponse
        // A redirect that was followed anyway is refused, as the TypeScript `redirect: 'error'` is.
        if let final = http?.url, final.host != url.host || final.path != url.path {
            return (0, [])
        }
        return (http?.statusCode ?? 0, Array(data))
    }

    /// The part after the handle: a domain, or a dotless ecosystem alias (§2.1).
    public enum Ecosystem: Equatable, Sendable {
        case domain(String)
        case alias(String)
    }

    /// `@handle[+tag]@ecosystem`, lowercased, with an optional leading `@`. A dotless ecosystem is
    /// an alias and is never treated as a hostname.
    public static func split(_ recipient: String) throws -> (handle: String, tag: String?, ecosystem: Ecosystem) {
        var normalized = recipient.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.hasPrefix("@") { normalized.removeFirst() }
        guard let at = normalized.firstIndex(of: "@") else {
            throw MetanetError.handle("handle has no domain: \(recipient)")
        }
        let local = String(normalized[..<at])
        let after = String(normalized[normalized.index(after: at)...])
        let ecosystem: Ecosystem
        if after.contains(".") {
            ecosystem = .domain(after)
        } else {
            guard EcosystemAlias.isAlias(after) else {
                throw MetanetError.handle("not a domain or ecosystem alias: \(after)")
            }
            ecosystem = .alias(after)
        }
        guard let plus = local.firstIndex(of: "+") else { return (local, nil, ecosystem) }
        return (String(local[..<plus]), String(local[local.index(after: plus)...]), ecosystem)
    }

    /// `@handle[+tag]@domain`, lowercased, with an optional leading `@`. A dotless domain is an
    /// ecosystem alias, which is not a hostname and is refused; ``split(_:)`` accepts it.
    public static func parse(_ recipient: String) throws -> (handle: String, tag: String?, domain: String) {
        let (handle, tag, ecosystem) = try split(recipient)
        switch ecosystem {
        case .domain(let domain): return (handle, tag, domain)
        case .alias(let alias): throw MetanetError.handle("ecosystem aliases are not supported: \(alias)")
        }
    }

    /// Resolves `@handle@domain`, or `@handle@alias` when the resolver has an alias lookup. The
    /// returned `domain` is always the fully qualified one, for display on trust surfaces (§2.4.5).
    public func resolve(_ recipient: String) async throws -> Resolution {
        let (handle, tag, ecosystem) = try Self.split(recipient)
        let domain: String
        let manifestBody: [UInt8]
        let isAlias: Bool
        switch ecosystem {
        case .domain(let named):
            domain = named
            manifestBody = try await manifest(of: named)
            isAlias = false
        case .alias(let alias):
            let chosen = try await resolveAlias(alias)
            domain = chosen.domain
            manifestBody = chosen.manifest
            isAlias = true
        }
        // A manifest that is not JSON, or has no `metanet.handles`, is a domain without handles.
        let object = try? JSONSerialization.jsonObject(with: Data(manifestBody)) as? [String: Any]
        guard let handles = (object?["metanet"] as? [String: Any])?["handles"] as? [String: Any] else {
            OneSatLog.error(
                "HandleResolver: \(domain)/manifest.json has no metanet.handles; body: \(OneSatHTTPFailure.logText(manifestBody))",
                category: Self.logCategory
            )
            throw MetanetError.handle("\(domain) does not offer handle resolution")
        }
        let version = handles["version"] as? String
        guard version?.split(separator: ".", omittingEmptySubsequences: false).first == "1" else {
            throw MetanetError.handle(
                "\(domain) metanet.handles version \(version ?? "undefined") is not supported"
            )
        }
        let resolveBase = (handles["resolve"] as? String) ?? "https://\(domain)\(Self.defaultResolvePath)"
        guard var components = URLComponents(string: resolveBase), components.scheme == "https" else {
            throw MetanetError.handle("\(domain) names an unusable resolve endpoint")
        }
        components.percentEncodedQuery = "handle=" + Self.encodeURIComponent(handle)
        guard let resolveURL = components.url, !isAlias || Self.isPublicHTTPS(resolveURL) else {
            throw MetanetError.handle("\(domain) names an unusable resolve endpoint")
        }
        let answer = try await (isAlias ? aliasFetch : fetch)(resolveURL)
        guard (200..<300).contains(answer.status) else {
            let detail = Self.failure("resolve", url: resolveURL, status: answer.status, body: answer.body, domain: domain)
            // An error body is optional; its `error.code` is added when there is one.
            let body = try? JSONSerialization.jsonObject(with: Data(answer.body)) as? [String: Any]
            let code = ((body?["error"] as? [String: Any])?["code"] as? String).map { " \($0)" } ?? ""
            var text = "resolve \(handle)@\(domain) failed: \(answer.status)\(code)"
            if let message = detail.serverMessage, !code.hasSuffix(message) { text += ": \(message)" }
            throw MetanetError.handle(text)
        }
        guard let row = try? JSONSerialization.jsonObject(with: Data(answer.body)) as? [String: Any],
              let identityKey = row["identityKey"] as? String,
              let subject = (row["certificate"] as? [String: Any])?["subject"] as? String,
              subject == identityKey else {
            OneSatLog.error(
                "HandleResolver: \(domain) resolution for \(handle) has no matching certificate subject; body: \(OneSatHTTPFailure.logText(answer.body))",
                category: Self.logCategory
            )
            throw MetanetError.handle(
                "certificate subject does not match identity key for \(handle)@\(domain)"
            )
        }
        // Through an alias, the answer must be for the handle and domain the alias led to.
        if isAlias, row["domain"] as? String != domain || row["handle"] as? String != handle {
            OneSatLog.error(
                "HandleResolver: \(domain) answered for another handle than \(handle); body: \(OneSatHTTPFailure.logText(answer.body))",
                category: Self.logCategory
            )
            throw MetanetError.handle("handle resolution does not match \(handle)@\(domain)")
        }
        guard let messagebox = row["messagebox"] as? String else {
            throw MetanetError.handle("resolution for \(handle)@\(domain) names no messagebox")
        }
        return Resolution(
            metanetHandles: row["metanetHandles"] as? String ?? "",
            handle: row["handle"] as? String ?? handle,
            domain: row["domain"] as? String ?? domain,
            identityKey: identityKey,
            messagebox: messagebox,
            ttl: (row["ttl"] as? NSNumber)?.intValue ?? 0,
            revoked: row["revoked"] as? Bool ?? false,
            tag: tag
        )
    }

    private func manifest(of domain: String) async throws -> [UInt8] {
        guard let manifestURL = URL(string: "https://\(domain)/manifest.json") else {
            throw MetanetError.handle("not a domain: \(domain)")
        }
        let manifest = try await fetch(manifestURL)
        guard (200..<300).contains(manifest.status) else {
            let detail = Self.failure("manifest", url: manifestURL, status: manifest.status, body: manifest.body, domain: domain)
            throw MetanetError.handle(
                "manifest fetch failed for \(domain): \(manifest.status)\(detail.serverMessage.map { ": \($0)" } ?? "")"
            )
        }
        return manifest.body
    }

    // MARK: - Ecosystem aliases (§5.5)

    /// The domain an alias names, and its manifest. Every live claim is read; a claim counts only
    /// when its domain's manifest has the claim's certifier as `metanet.trust.publicKey` and lists
    /// the alias in `metanet.handles.aliases`.
    func resolveAlias(_ alias: String) async throws -> (domain: String, manifest: [UInt8]) {
        guard let aliasLookup else { throw HandleAliasError.notConfigured(alias: alias) }
        let outputs = try await aliasLookup(alias, EcosystemAlias.maxClaims)
        guard outputs.count < EcosystemAlias.maxClaims else { throw HandleAliasError.tooManyClaims(alias: alias) }
        let claims = outputs.compactMap {
            EcosystemAlias.readClaim(beef: $0.beef, outputIndex: $0.outputIndex, alias: alias)
        }
        if claims.count < outputs.count {
            OneSatLog.error(
                "HandleResolver: \(outputs.count - claims.count) of \(outputs.count) claims for \(alias) are not valid claims",
                category: Self.logCategory
            )
        }
        let fetch = aliasFetch
        return try await Self.choose(alias: alias, claims: claims) { domain in
            await Self.aliasManifest(of: domain, fetch: fetch)
        }
    }

    /// What fetching a claimed domain's manifest gave.
    enum ManifestRead: Equatable, Sendable {
        case found([UInt8])
        /// The domain answered 404 or 410: it has no manifest, so its claim does not count.
        case missing
        /// The fetch failed or the domain answered something else. Its claim may still be valid.
        case unreachable
    }

    /// Picks the domain from valid claims, oldest first. More than one domain is a conflict.
    /// A claim older than the winner whose domain could not be read refuses the alias, so a
    /// newer claim can't take it over while the older domain is briefly down.
    static func choose(
        alias: String,
        claims: [EcosystemAlias.Claim],
        budget: Duration = .seconds(10),
        manifest: (String) async -> ManifestRead
    ) async throws -> (domain: String, manifest: [UInt8]) {
        let deadline = ContinuousClock.now.advanced(by: budget)
        var fetched: [String: ManifestRead] = [:]
        var unreachable: [String] = []
        var candidates: [(domain: String, manifest: [UInt8])] = []
        for claim in claims.sorted(by: EcosystemAlias.Claim.isOlder) {
            if candidates.contains(where: { $0.domain == claim.domain }) { continue }
            let read: ManifestRead
            if let known = fetched[claim.domain] {
                read = known
            } else {
                guard ContinuousClock.now < deadline else { throw HandleAliasError.timedOut(alias: alias) }
                read = await manifest(claim.domain)
                fetched[claim.domain] = read
            }
            switch read {
            case .missing:
                continue
            case .unreachable:
                if candidates.isEmpty, !unreachable.contains(claim.domain) { unreachable.append(claim.domain) }
                continue
            case .found(let body):
                guard Self.manifest(body, lists: alias, certifier: claim.certifier) else { continue }
                if let domain = unreachable.first {
                    OneSatLog.error(
                        "HandleResolver: \(alias) has an older claim by \(domain), whose manifest could not be read",
                        category: Self.logCategory
                    )
                    throw HandleAliasError.unreachable(alias: alias, domain: domain)
                }
                candidates.append((claim.domain, body))
            }
        }
        if candidates.count > 1 {
            let domains = candidates.map(\.domain)
            OneSatLog.error(
                "HandleResolver: \(alias) is claimed by \(domains.joined(separator: ", "))",
                category: Self.logCategory
            )
            throw HandleAliasError.conflict(alias: alias, domains: domains)
        }
        guard let chosen = candidates.first else {
            if let domain = unreachable.first { throw HandleAliasError.unreachable(alias: alias, domain: domain) }
            throw HandleAliasError.noValidClaim(alias: alias)
        }
        return chosen
    }

    /// Whether a manifest trusts `certifier` and lists `alias` (the domain's half of the claim).
    static func manifest(_ body: [UInt8], lists alias: String, certifier: String) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: Data(body)) as? [String: Any],
              let metanet = object["metanet"] as? [String: Any],
              let trustKey = (metanet["trust"] as? [String: Any])?["publicKey"] as? String,
              trustKey.lowercased() == certifier,
              let aliases = (metanet["handles"] as? [String: Any])?["aliases"] as? [Any] else { return false }
        return aliases.contains { $0 as? String == alias }
    }

    private static func aliasManifest(of domain: String, fetch: Fetch) async -> ManifestRead {
        guard let url = URL(string: "https://\(domain)/manifest.json"), isPublicHTTPS(url) else { return .missing }
        do {
            let answer = try await fetch(url)
            guard (200..<300).contains(answer.status) else {
                _ = failure("alias manifest", url: url, status: answer.status, body: answer.body, domain: domain)
                return answer.status == 404 || answer.status == 410 ? .missing : .unreachable
            }
            return .found(answer.body)
        } catch {
            OneSatLog.error(error, "HandleResolver alias manifest \(domain)", category: logCategory)
            return .unreachable
        }
    }

    /// An `https` URL on the default port, with no user info, at a public DNS name.
    static func isPublicHTTPS(_ url: URL) -> Bool {
        guard url.scheme == "https", url.port == nil, url.user == nil, url.password == nil,
              let host = url.host else { return false }
        return EcosystemAlias.publicDomain(host.lowercased()) != nil
    }

    static let logCategory = "OneSatMetanet"

    /// Logs a failed handle request in full; the message keeps the status and server reason.
    private static func failure(_ call: String, url: URL, status: Int, body: [UInt8], domain: String) -> OneSatHTTPFailure {
        let detail = OneSatHTTPFailure(
            service: "\(domain)'s handle service", operation: "HandleResolver \(call)", method: "GET", url: url,
            statusCode: status, body: body
        )
        detail.log(category: logCategory)
        return detail
    }

    /// JavaScript's `encodeURIComponent`.
    static func encodeURIComponent(_ text: String) -> String {
        var allowed = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: Unicode.Scalar(0)...Unicode.Scalar(127)))
        allowed.insert(charactersIn: "-_.!~*'()")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }
}

/// The session ``HandleResolver/strictFetch`` uses.
private enum StrictSession {
    static let shared: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        configuration.timeoutIntervalForResource = 5
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: NoRedirects(), delegateQueue: nil)
    }()

    final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
