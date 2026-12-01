import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import BSVCore
import BSVCrypto
import BSVKeys
import BSVScript
import BSVTransaction
import OneSatSweep
import ToolboxStorage

/// BRC-169 §5.5 ecosystem aliases, ported from 1sat-sdk `client/src/handle-aliases.ts` and
/// `client/src/services/EcosystemAliasClient.ts`.
///
/// `@name@sigma` names the domain whose certifier signed an overlay claim for `sigma` and whose
/// `manifest.json` lists `sigma` in `metanet.handles.aliases`. Both halves must agree.
public enum EcosystemAlias {
    /// A lookup that returns this many outputs or more is refused rather than resolved.
    public static let maxClaims = 500
    public static let lookupService = "ls_ecosystemalias"
    public static let lookupPath = "/1sat/ecosystemalias/overlay/lookup"
    /// The 1Sat overlay that indexes alias claims. Claims live on mainnet only.
    public static let defaultOverlay = URL(string: "https://api.1sat.app")!

    /// One output-list entry from the alias overlay.
    public struct Output: Equatable, Sendable {
        /// Atomic BEEF bytes as the overlay returned them.
        public let beef: [UInt8]
        public let outputIndex: UInt32

        public init(beef: [UInt8], outputIndex: UInt32) {
            self.beef = beef
            self.outputIndex = outputIndex
        }
    }

    /// Every live claim for one alias, up to `limit`.
    public typealias Lookup = @Sendable (_ alias: String, _ limit: Int) async throws -> [Output]

    /// A claim whose fields and signature are valid. Its domain still has to list the alias.
    public struct Claim: Equatable, Sendable {
        public let domain: String
        /// The certifier key, lowercase compressed hex.
        public let certifier: String
        /// The block height, or `UInt64.max` when the BEEF carries no proof for it.
        public let height: UInt64
        /// The transaction's position in its block, or `UInt64.max` when unproven.
        public let transactionIndex: UInt64
        public let outputIndex: UInt32
        public let txid: String

        public init(
            domain: String, certifier: String, height: UInt64, transactionIndex: UInt64,
            outputIndex: UInt32, txid: String
        ) {
            self.domain = domain
            self.certifier = certifier
            self.height = height
            self.transactionIndex = transactionIndex
            self.outputIndex = outputIndex
            self.txid = txid
        }

        /// §5.5: the earliest confirmed claim wins; ties go to the lower position, then txid.
        public static func isOlder(_ a: Claim, _ b: Claim) -> Bool {
            if a.height != b.height { return a.height < b.height }
            if a.transactionIndex != b.transactionIndex { return a.transactionIndex < b.transactionIndex }
            if a.outputIndex != b.outputIndex { return a.outputIndex < b.outputIndex }
            return a.txid < b.txid
        }
    }

    // MARK: - Grammar

    /// `alias = 1*32(a-z / 0-9 / "-")`, with no leading, trailing or doubled hyphen.
    public static func isAlias(_ text: String) -> Bool {
        guard (1...32).contains(text.utf8.count),
              !text.hasPrefix("-"), !text.hasSuffix("-"), !text.contains("--") else { return false }
        return text.utf8.allSatisfy(isLabelByte)
    }

    /// A lowercase DNS name of two or more labels, as the overlay normalizes it, or nil.
    public static func normalizedDomain(_ text: String) -> String? {
        let labels = text.split(separator: ".", omittingEmptySubsequences: false)
        guard text.utf8.count <= 253, labels.count >= 2 else { return nil }
        for label in labels {
            guard (1...63).contains(label.utf8.count), !label.hasPrefix("-"), !label.hasSuffix("-"),
                  label.utf8.allSatisfy(isLabelByte) else { return nil }
        }
        return text
    }

    private static let specialUseSuffixes: Set<String> = [
        "example", "internal", "invalid", "lan", "local", "localdomain", "localhost", "onion", "test",
    ]

    /// `domain` when it is a public DNS name a claim may point at, else nil.
    public static func publicDomain(_ text: String) -> String? {
        guard let domain = normalizedDomain(text), let suffix = domain.split(separator: ".").last,
              suffix.utf8.contains(where: { (UInt8(ascii: "a")...UInt8(ascii: "z")).contains($0) }),
              !specialUseSuffixes.contains(String(suffix)), !domain.hasSuffix(".home.arpa") else { return nil }
        return domain
    }

    private static func isLabelByte(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
            || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
            || byte == UInt8(ascii: "-")
    }

    // MARK: - Claims

    /// The six PushDrop fields of a claim for `alias`, checked: protocol, version, alias, a public
    /// domain, a 33-byte certifier key, and its DER signature over SHA-256 of fields 1 to 5.
    /// Returns the domain and the certifier key, or nil when any check fails.
    public static func verify(fields: [[UInt8]], alias: String) -> (domain: String, certifier: String)? {
        guard fields.count == 6,
              fields[0] == Array("ecosystem-alias".utf8),
              fields[1] == Array("1".utf8),
              fields[2] == Array(alias.utf8),
              let domain = String(bytes: fields[3], encoding: .utf8),
              publicDomain(domain) == domain,
              signatureIsValid(fields: fields) else { return nil }
        return (domain, Hex.encode(fields[4]))
    }

    /// Whether field 6 is a strict DER signature by the 33-byte key in field 5 over SHA-256 of
    /// fields 1 to 5 concatenated. High-S signatures are refused, as libsecp256k1 refuses them.
    public static func signatureIsValid(fields: [[UInt8]]) -> Bool {
        guard fields.count == 6, fields[4].count == 33,
              let key = try? PublicKey(fields[4]),
              let signature = try? ECDSASignature(derBytes: fields[5]) else { return false }
        return key.verify(signature, digest: BSVHashing.sha256(fields[0..<5].flatMap { $0 }))
    }

    /// The claim for `alias` in output `outputIndex` of an Atomic BEEF, or nil when the output is
    /// not a valid claim for it. A positive amount is all §5.5 asks of the output itself.
    public static func readClaim(beef bytes: [UInt8], outputIndex: UInt32, alias: String) -> Claim? {
        let limits = StorageLimits.beef
        guard let atomic = try? AtomicBEEF(bytes: bytes, limits: limits, transactionOrder: .any),
              let transaction = try? atomic.beef.transaction(
                  for: atomic.subjectTransactionID, limits: limits.transactionLimits
              ),
              Int(outputIndex) < transaction.outputs.count else { return nil }
        let output = transaction.outputs[Int(outputIndex)]
        guard output.satoshis > 0,
              let decoded = try? PushDrop.decode(output.lockingScript, lockPosition: .after),
              let verified = verify(fields: decoded.fields, alias: alias) else { return nil }
        let txid = atomic.subjectTransactionID
        var height = UInt64.max
        var transactionIndex = UInt64.max
        if let path = atomic.beef.merklePath(for: txid),
           let leafHash = try? Hash256(txid.wireBytes),
           let leaf = path.levels.first?.first(where: { $0.hash == leafHash }) {
            height = UInt64(path.blockHeight)
            transactionIndex = leaf.offset
        }
        return Claim(
            domain: verified.domain, certifier: verified.certifier, height: height, transactionIndex: transactionIndex,
            outputIndex: outputIndex, txid: txid.displayHex
        )
    }

    // MARK: - Overlay lookup

    /// Looks claims up on a 1Sat overlay (`POST <base>/1sat/ecosystemalias/overlay/lookup`).
    public static func overlayLookup(baseURL: URL = defaultOverlay, session: URLSession = .shared) -> Lookup {
        { alias, limit in
            guard let url = URL(string: lookupPath, relativeTo: baseURL)?.absoluteURL else {
                throw MetanetError.handle("alias overlay URL is unusable: \(baseURL)")
            }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: [
                "service": lookupService,
                "query": ["alias": alias, "limit": limit] as [String: Any],
            ] as [String: Any])
            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: request)
            } catch {
                OneSatLog.error(error, "EcosystemAlias lookup \(alias)", category: HandleResolver.logCategory)
                throw OneSatLog.urlFree(thrown: error)
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard (200..<300).contains(status) else {
                let failure = OneSatHTTPFailure(
                    service: "the alias overlay", operation: "EcosystemAlias lookup", method: "POST", url: url,
                    statusCode: status, body: Array(data)
                )
                failure.log(category: HandleResolver.logCategory)
                throw failure
            }
            return try decodeLookup(Array(data))
        }
    }

    /// A BRC-24 `output-list` answer. `outputs: null` is an empty list. `beef` may be a byte
    /// array or base64.
    public static func decodeLookup(_ body: [UInt8]) throws -> [Output] {
        guard let object = try? JSONSerialization.jsonObject(with: Data(body)) as? [String: Any],
              object["type"] as? String == "output-list" else {
            OneSatLog.error(
                "EcosystemAlias: lookup answer is not an output-list; body: \(OneSatHTTPFailure.logText(body))",
                category: HandleResolver.logCategory
            )
            throw MetanetError.handle("the alias overlay sent an unreadable answer")
        }
        guard let rows = object["outputs"] as? [Any] else {
            if object["outputs"] == nil || object["outputs"] is NSNull { return [] }
            throw MetanetError.handle("the alias overlay sent an unreadable answer")
        }
        return try rows.map { row in
            guard let row = row as? [String: Any],
                  let index = (row["outputIndex"] as? NSNumber)?.int64Value,
                  (0...Int64(UInt32.max)).contains(index),
                  let beef = bytes(row["beef"]) else {
                throw MetanetError.handle("the alias overlay sent an unreadable output")
            }
            return Output(beef: beef, outputIndex: UInt32(index))
        }
    }

    private static func bytes(_ value: Any?) -> [UInt8]? {
        if let text = value as? String { return Data(base64Encoded: text).map { [UInt8]($0) } }
        guard let numbers = value as? [Any] else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(numbers.count)
        for number in numbers {
            guard let value = (number as? NSNumber)?.intValue, (0...255).contains(value) else { return nil }
            bytes.append(UInt8(value))
        }
        return bytes
    }
}

/// Why an ecosystem alias did not resolve.
public enum HandleAliasError: Error, Equatable, Sendable, LocalizedError {
    /// The resolver was made without an alias lookup.
    case notConfigured(alias: String)
    /// No claim for the alias is valid on both halves (overlay claim and domain manifest).
    case noValidClaim(alias: String)
    /// More than one domain holds a valid claim, oldest first. The user has to type the full handle.
    case conflict(alias: String, domains: [String])
    /// The overlay returned too many claims to check.
    case tooManyClaims(alias: String)
    /// Checking the claimed domains took too long.
    case timedOut(alias: String)
    /// An older claim's domain could not be read, so a newer claim is not trusted.
    case unreachable(alias: String, domain: String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured(let alias): "@\(alias) can't be looked up here"
        case .noValidClaim(let alias): "No service has claimed @\(alias)"
        case .conflict(let alias, let domains):
            "More than one service claims @\(alias): \(domains.joined(separator: ", "))"
        case .tooManyClaims(let alias): "@\(alias) has too many claims to check"
        case .timedOut(let alias): "Checking @\(alias) took too long"
        case .unreachable(let alias, let domain): "Couldn't reach \(domain) to check @\(alias)"
        }
    }
}
