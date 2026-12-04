import Foundation
import OneSatSweep
import ToolboxCore
import ToolboxServices

/// Gives wallet displays a truthful read-only view of an address's 1Sat assets.
public struct OneSatClient: Sendable {
    private static let outputLimit = 10_000

    /// Keeps the endpoint and transport injectable so reads are deterministic in tests and apps.
    public init(
        baseURL: URL = URL(string: "https://api.1sat.app")!,
        http: any HTTPGet = URLSessionHTTPGet()
    ) {
        self.baseURL = baseURL
        self.http = http
    }

    /// Every ordinal is returned separately because its outpoint is its wallet identity.
    public func ordinals(forAddress address: String) async throws -> [OrdinalOutput] {
        try await outputs(forAddress: address).compactMap { output in
            guard output.isInscribed, !output.isToken, !output.isLocked,
                  !RetiredTokens.contains(output.tokenID) else { return nil }
            return OrdinalOutput(
                txid: output.txid,
                vout: output.vout,
                satoshis: output.satoshis,
                contentType: output.inscriptionContentType
            )
        }
    }

    /// Token outputs are grouped so a wallet can render one balance per BSV-21 token id.
    ///
    /// An output whose amount cannot be read is left out of the sum and listed by
    /// ``unreadableTokenOutputs(forAddress:)`` instead; ``tokenInventory(forAddress:)`` returns
    /// both from one request. A balance that overflows still throws.
    public func tokenBalances(forAddress address: String) async throws -> [TokenBalance] {
        try await tokenInventory(forAddress: address).balances
    }

    /// Token outputs whose amount cannot be read (`@1sat/actions` `scan.ts` leaves them out of
    /// a sweep). A wallet reports them as kept rather than failing the whole read.
    public func unreadableTokenOutputs(forAddress address: String) async throws -> [OutputRef] {
        try await tokenInventory(forAddress: address).unreadable
    }

    /// Token balances and the token outputs left out of them, from one owner-stream request.
    ///
    /// A retired token's outputs (MNEE) are named in `retired` only: they are not in the
    /// balances, the token outputs or `listed`, so they are never shown, counted or moved.
    public func tokenInventory(forAddress address: String) async throws -> TokenInventory {
        let all = try await outputs(forAddress: address)
        let retired = Set(all.filter { RetiredTokens.contains($0.tokenID) }.map { OutputRef(txid: $0.txid, vout: $0.vout) })
        let outputs = all.filter { !RetiredTokens.contains($0.tokenID) }
        let inventory = try Self.tokenInventory(from: outputs)
        return TokenInventory(
            balances: inventory.balances, unreadable: inventory.unreadable, outputs: Self.tokenOutputs(from: outputs),
            listed: Set(outputs.map { OutputRef(txid: $0.txid, vout: $0.vout) }), retired: retired,
            untracked: inventory.untracked
        )
    }

    private static func tokenInventory(from outputs: [IndexedOutput]) throws -> TokenInventory {
        var balances: [String: TokenAccumulator] = [:]
        var tokenOrder: [String] = []
        var unreadable: [OutputRef] = []
        var untracked: [OutputRef] = []

        for output in outputs {
            // A plain JSON inscription whose `id` is not an outpoint is no token (`scan.ts`
            // `isBsv21Output`); it stays an ordinal.
            guard output.isToken, let tokenID = output.tokenID else { continue }
            let tokenAmount: UInt64
            if let parsed = output.tokenAmount {
                tokenAmount = parsed
            } else {
                // Logged and listed, not thrown: one unreadable output must not hide the rest.
                // It gets no balance row, as in `scan.ts`: `groupBsv20Tokens` and
                // `groupBsv21Tokens` omit an output with no parseable amount, and the plan
                // counts it as left over (`unparsedBsv20`). A BSV-20 deploy inscription (a `tick`,
                // `max` and `lim`, no `amt`) or an amount above `UInt64.max` lands here; neither is a
                // balance of 0, so neither is shown as one.
                OneSatLog.error(
                    "OneSatClient.tokenBalances: \(output.txid).\(output.vout) (token \(tokenID)) has no readable amount; it is listed as unreadable",
                    category: OneSatClientHTTP.category
                )
                unreadable.append(OutputRef(txid: output.txid, vout: output.vout))
                if output.isListedByContentTypeOnly {
                    untracked.append(OutputRef(txid: output.txid, vout: output.vout))
                }
                continue
            }

            if balances[tokenID] == nil {
                balances[tokenID] = TokenAccumulator(
                    amount: 0,
                    symbol: nil,
                    decimals: output.tokenDecimals,
                    kind: output.tokenKind
                )
                tokenOrder.append(tokenID)
            }
            guard var balance = balances[tokenID] else {
                throw OneSatClientError.unreadableResponse
            }
            let (amount, overflow) = balance.amount.addingReportingOverflow(tokenAmount)
            guard !overflow else {
                OneSatLog.error(
                    "OneSatClient.tokenBalances: the \(tokenID) balance overflows UInt64", category: OneSatClientHTTP.category
                )
                throw OneSatClientError.unreadableResponse
            }
            balance.amount = amount
            if balance.symbol == nil {
                balance.symbol = output.tokenSymbol
            }
            balances[tokenID] = balance
        }

        let rows = try tokenOrder.map { tokenID in
            guard let balance = balances[tokenID] else {
                throw OneSatClientError.unreadableResponse
            }
            return TokenBalance(
                tokenID: tokenID,
                amount: balance.amount,
                symbol: balance.symbol,
                decimals: balance.decimals,
                kind: balance.kind
            )
        }
        return TokenInventory(balances: rows, unreadable: unreadable, untracked: untracked)
    }

    /// One token UTXO at a time so a sweep can rebuild a transfer.
    public func tokenOutputs(forAddress address: String) async throws -> [TokenOutput] {
        Self.tokenOutputs(from: try await outputs(forAddress: address))
    }

    private static func tokenOutputs(from outputs: [IndexedOutput]) -> [TokenOutput] {
        outputs.compactMap { output in
            guard output.isToken,
                  let tokenID = output.tokenID,
                  !RetiredTokens.contains(tokenID),
                  let amount = output.tokenAmount
            else { return nil }
            return TokenOutput(
                txid: output.txid,
                vout: output.vout,
                tokenID: tokenID,
                amount: amount,
                symbol: output.tokenSymbol,
                decimals: output.tokenDecimals,
                kind: output.tokenKind
            )
        }
    }

    private let baseURL: URL
    private let http: any HTTPGet

    private func outputs(forAddress address: String) async throws -> [IndexedOutput] {
        let endpoint = baseURL
            .appendingPathComponent("1sat")
            .appendingPathComponent("owner")
            .appendingPathComponent(address)
            .appendingPathComponent("txos")
        guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
            throw OneSatClientError.unreadableResponse
        }
        components.queryItems = [
            URLQueryItem(name: "limit", value: String(Self.outputLimit)),
            URLQueryItem(name: "tags", value: "insc,bsv20,bsv21"),
            // As `OneSatScanner`: have the indexer sync the address first (`scan.ts` `scanAddress`).
            URLQueryItem(name: "refresh", value: "true"),
        ]
        guard let url = components.url else { throw OneSatClientError.unreadableResponse }

        // A listing cut short, or one the indexer ended with an error, is read once more: the
        // same address read whole from another connection shows the bytes were fine to begin with.
        var attempt = 1
        while true {
            let status: Int
            let body: [UInt8]
            do {
                (status, body) = try await http.get(url)
            } catch let lost as URLError where lost.code == .networkConnectionLost && attempt == 1 {
                // The connection dropped part-way through the answer; read it once more.
                OneSatLog.error(
                    "OneSatClient owner txos (attempt \(attempt)): GET \(url.host ?? "")\(url.path) lost its connection: \(lost.localizedDescription)",
                    category: OneSatClientHTTP.category
                )
                attempt += 1
                continue
            }
            try OneSatClientHTTP.check(
                (status, body), service: "the 1Sat indexer", operation: "OneSatClient owner txos", method: "GET", url: url
            )
            do {
                return try Self.parse(sse: body, limit: Self.outputLimit)
            } catch let problem as OneSatStreamProblem {
                OneSatLog.unreadable(
                    "OneSatClient owner txos (attempt \(attempt))", method: "GET", url: url, body: body, error: problem,
                    category: OneSatClientHTTP.category
                )
                if problem.isWorthAnotherRead, attempt == 1 {
                    attempt += 1
                    continue
                }
                throw OneSatClientError.unreadableStream(
                    OneSatStreamProblem(
                        kind: problem.kind, rows: problem.rows, bytes: problem.bytes,
                        endpoint: "\(url.host ?? "") \(url.path)", attempts: attempt
                    )
                )
            }
        }
    }

    /// Refuses malformed TXO frames so a partial response cannot become a misleading asset view.
    /// Like ``OneSatScanner``, a stream that sends `error`, never sends `done`, or reaches `limit`
    /// rows is refused: a truncated listing would let an unlisted token pass as an ordinal.
    private static func parse(sse body: [UInt8], limit: Int) throws -> [IndexedOutput] {
        let text = String(decoding: body, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        var outputs: [IndexedOutput] = []
        var count = 0
        var complete = false

        // Only a frame closed by a blank line is whole. What follows the last blank line is a
        // fragment of an answer that was cut short, so it is never read as a row or as `done`.
        for frame in text.components(separatedBy: "\n\n").dropLast() {
            var event = "message"
            var data = ""
            for line in frame.split(separator: "\n", omittingEmptySubsequences: true) {
                if line.hasPrefix("event:") {
                    event = line.dropFirst("event:".count).trimmingCharacters(in: .whitespaces)
                } else if line.hasPrefix("data:") {
                    data = String(line.dropFirst("data:".count).drop(while: { $0 == " " }))
                }
            }
            if event == "error" {
                OneSatLog.error("OneSatClient: the 1Sat indexer's owner stream sent an error: \(data)", category: OneSatClientHTTP.category)
                let reason = OneSatHTTPFailure.serverReason(from: Array(data.utf8))
                    .map(OneSatLog.redactingQueries) ?? ""
                throw OneSatStreamProblem(kind: .serverError(reason), rows: count, bytes: body.count)
            }
            if event == "done" { complete = true; break }
            guard event == "txo", !data.isEmpty else { continue }
            count += 1
            guard count < limit else { throw OneSatClientError.outputLimitReached(limit: limit) }

            guard let json = try? JSONDecoder().decode(JSONValue.self, from: Data(data.utf8)),
                  let outpoint = json["outpoint"]?.stringValue,
                  let (txid, vout) = OneSatScanner.splitOutpoint(outpoint),
                  let satoshisValue = json["satoshis"]?.intValue,
                  let satoshis = UInt64(exactly: satoshisValue) else {
                throw OneSatStreamProblem(kind: .unreadableRow(count), rows: count - 1, bytes: body.count)
            }
            if let spend = json["spend"]?.stringValue, !spend.isEmpty { continue }

            outputs.append(
                IndexedOutput(
                    txid: txid,
                    vout: vout,
                    satoshis: satoshis,
                    events: json["events"]?.arrayValue?.compactMap(\.stringValue) ?? [],
                    data: json["data"]?.objectValue ?? [:]
                )
            )
        }
        guard complete else {
            OneSatLog.error("OneSatClient: the 1Sat indexer's owner stream ended without done", category: OneSatClientHTTP.category)
            throw OneSatStreamProblem(kind: .cutShort, rows: count, bytes: body.count)
        }
        return outputs
    }
}

/// Carries the outpoint and display metadata needed to identify one owned inscription.
public struct OrdinalOutput: Equatable, Sendable {
    public let txid: String
    public let vout: UInt32
    public let satoshis: UInt64
    /// Explains how a wallet may render the content without fetching it first.
    public let contentType: String?

    /// Allows callers to preserve an ordinal value across their own read models.
    public init(txid: String, vout: UInt32, satoshis: UInt64, contentType: String?) {
        self.txid = txid
        self.vout = vout
        self.satoshis = satoshis
        self.contentType = contentType
    }
}

/// Distinguishes tick-based BSV-20 from id-based BSV-21 in a token balance.
public enum TokenKind: String, Equatable, Sendable {
    case bsv20
    case bsv21
}

/// One token UTXO, used when a sweep must rebuild a transfer.
public struct TokenOutput: Equatable, Sendable {
    public let txid: String
    public let vout: UInt32
    public let tokenID: String
    public let amount: UInt64
    public let symbol: String?
    public let decimals: Int
    public let kind: TokenKind

    public init(
        txid: String,
        vout: UInt32,
        tokenID: String,
        amount: UInt64,
        symbol: String?,
        decimals: Int,
        kind: TokenKind
    ) {
        self.txid = txid
        self.vout = vout
        self.tokenID = tokenID
        self.amount = amount
        self.symbol = symbol
        self.decimals = decimals
        self.kind = kind
    }
}

enum TokenAmountRead: Equatable {
    case value(UInt64)
    case tooLarge
    case none
}

/// Represents the aggregate a wallet displays instead of individual fungible token outputs.
public struct TokenBalance: Equatable, Sendable {
    public let tokenID: String
    /// Preserves the protocol's integer base-unit amount without applying display decimals.
    public let amount: UInt64
    /// Gives the ticker only when the owner stream itself reported one.
    public let symbol: String?
    /// Display decimals from the indexer, or 0 when the stream omitted them.
    public let decimals: Int
    public let kind: TokenKind

    /// Allows callers to preserve a balance value across their own read models.
    public init(
        tokenID: String,
        amount: UInt64,
        symbol: String?,
        decimals: Int = 0,
        kind: TokenKind = .bsv21
    ) {
        self.tokenID = tokenID
        self.amount = amount
        self.symbol = symbol
        self.decimals = decimals
        self.kind = kind
    }
}

/// One read of an address's tokens: the balances, each readable token UTXO, and the outputs left
/// out because their amount could not be read.
public struct TokenInventory: Equatable, Sendable {
    public let balances: [TokenBalance]
    /// Token outputs with no readable amount. They are not in `balances` (BSV-21) or count as 0
    /// there (BSV-20, as before), and a sweep cannot move them.
    public let unreadable: [OutputRef]
    /// The same rows as ``OneSatClient/tokenOutputs(forAddress:)``.
    public let outputs: [TokenOutput]
    /// Every unspent outpoint the read returned, token or not. An outpoint missing here was not
    /// checked for inscription token data, so a sweep must not move it as a bare ordinal.
    public let listed: Set<OutputRef>
    /// Outputs of a retired token (MNEE). They are in none of the above; a wallet neither shows
    /// nor moves them.
    public let retired: Set<OutputRef>
    /// The `unreadable` outputs the indexer lists by their `application/bsv-20` content type
    /// alone: no tick, id or amount anywhere in the listing, because the token index doesn't track
    /// them (BSV-20 tick inscriptions). An unreadable output with a tick or id but no usable
    /// amount is not here. For display only; a sweep treats both alike.
    public let untracked: [OutputRef]

    public init(
        balances: [TokenBalance], unreadable: [OutputRef], outputs: [TokenOutput] = [], listed: Set<OutputRef> = [],
        retired: Set<OutputRef> = [], untracked: [OutputRef] = []
    ) {
        self.balances = balances
        self.unreadable = unreadable
        self.outputs = outputs
        self.listed = listed
        self.retired = retired
        self.untracked = untracked
    }
}

/// Distinguishes transport failures from data that cannot safely represent an asset balance.
public enum OneSatClientError: Error, Equatable, Sendable, LocalizedError, CustomDebugStringConvertible {
    case unreadableResponse
    /// The indexer's owner listing could not be used; the problem says why, where, and how much
    /// had arrived.
    case unreadableStream(OneSatStreamProblem)
    /// The owner stream reached its row limit, so the read is incomplete.
    case outputLimitReached(limit: Int)
    /// `detail` carries the service, host, path, server reason and body; it does not take part
    /// in `==`, so a status still compares as before.
    case httpFailure(statusCode: Int, detail: OneSatHTTPFailure? = nil)

    public var errorDescription: String? {
        switch self {
        case .unreadableResponse:
            "A 1Sat service sent an answer this wallet could not read."
        case .unreadableStream(let problem):
            problem.message
        case .outputLimitReached(let limit):
            "This address has \(limit) or more outputs, more than one read can list; the list is incomplete."
        case .httpFailure(_, let detail?):
            detail.userMessage
        case .httpFailure(let status, nil):
            "A 1Sat service refused the request (HTTP \(status))."
        }
    }

    public var debugDescription: String {
        switch self {
        case .unreadableResponse:
            "OneSatClientError.unreadableResponse"
        case .unreadableStream(let problem):
            "OneSatClientError.unreadableStream: \(problem.message)"
        case .outputLimitReached(let limit):
            "OneSatClientError.outputLimitReached(limit: \(limit))"
        case .httpFailure(let status, let detail):
            "OneSatClientError.httpFailure(\(status)): \(detail?.debugDescription ?? "no detail")"
        }
    }

    public static func == (lhs: OneSatClientError, rhs: OneSatClientError) -> Bool {
        switch (lhs, rhs) {
        case (.unreadableResponse, .unreadableResponse): true
        case (.unreadableStream(let a), .unreadableStream(let b)): a.kind == b.kind
        case (.outputLimitReached(let a), .outputLimitReached(let b)): a == b
        case (.httpFailure(let a, _), .httpFailure(let b, _)): a == b
        default: false
        }
    }
}

private struct IndexedOutput: Sendable {
    let txid: String
    let vout: UInt32
    let satoshis: UInt64
    let events: [String]
    let data: [String: JSONValue]

    var hasBsv21Event: Bool {
        events.contains(where: { $0.hasPrefix("bsv21:") })
    }

    var isTokenInscription: Bool {
        inscriptionContentType == "application/bsv-20"
            || events.contains("type:application/bsv-20")
    }

    var isToken: Bool {
        hasBsv21Event || data["bsv21"] != nil || data["bsv20"] != nil || isTokenInscription
            || hasBsv21InscriptionSignal || hasBsv20Signal
    }

    /// `scan.ts` `isBsv21Output`: inscription JSON `id` that is an outpoint, or `op` `auth` /
    /// `deploy+...`.
    var hasBsv21InscriptionSignal: Bool {
        if let id = nonempty(inscriptionJSON?["id"]?.stringValue), Self.isValidOutpoint(id) { return true }
        guard let op = nonempty(inscriptionJSON?["op"]?.stringValue)?.lowercased() else { return false }
        return op == "auth" || op.hasPrefix("deploy+")
    }

    /// `scan.ts` `isBsv20Output`: a `tick:` event or an inscription JSON `tick`.
    var hasBsv20Signal: Bool {
        events.contains(where: { $0.hasPrefix("tick:") && $0.count > "tick:".count })
            || nonempty(inscriptionJSON?["tick"]?.stringValue) != nil
    }

    /// BSV-21 wins over every BSV-20 signal, as `isBsv20Output` checks `isBsv21Output` first.
    /// A non-outpoint JSON `id` still reads as BSV-21 here (as before); TS would not, but that
    /// sends it through overlay validation rather than a tick transfer.
    var tokenKind: TokenKind {
        if hasBsv21Event || data["bsv21"] != nil { return .bsv21 }
        if nonempty(inscriptionJSON?["id"]?.stringValue) != nil { return .bsv21 }
        if hasBsv21InscriptionSignal { return .bsv21 }
        return .bsv20
    }

    /// `@1sat/types` `isValidOutpoint`: 64 hex characters, `_` or `.`, then the output index.
    static func isValidOutpoint(_ value: String) -> Bool {
        let units = Array(value.utf8)
        guard units.count > 65, units[64] == UInt8(ascii: "_") || units[64] == UInt8(ascii: ".") else { return false }
        let hex = units[0..<64].allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) }
        let index = units[65...]
        return hex && index.allSatisfy { (48...57).contains($0) }
    }

    var tokenID: String? {
        // A BSV-20 tick is grouped, swept and shown by the one name `bsv20Tick` reads.
        if tokenKind == .bsv20, let tick = bsv20Tick { return tick }
        if let id = events.first(where: { $0.hasPrefix("bsv21:") }).map({
            String($0.dropFirst("bsv21:".count))
        }).flatMap({ $0.isEmpty ? nil : $0 }) {
            return id
        }
        if let id = nonempty(data["bsv21"]?["id"]?.stringValue) { return id }
        if let tick = nonempty(data["bsv20"]?["tick"]?.stringValue) { return tick }
        if let id = nonempty(inscriptionJSON?["id"]?.stringValue) { return id }
        if let tick = nonempty(inscriptionJSON?["tick"]?.stringValue) { return tick }
        if let tick = events.first(where: { $0.hasPrefix("tick:") }).map({
            String($0.dropFirst("tick:".count))
        }).flatMap({ $0.isEmpty ? nil : $0 }) {
            return tick
        }
        if isToken { return "\(txid)_\(vout)" }
        return nil
    }

    /// An `origin:` event naming another outpoint marks an inscription that was made in an
    /// earlier transaction and moved here: the owner listing gives it no `insc` event or data,
    /// but it is still an ordinal. An origin equal to this output's own outpoint is not: the
    /// indexer also gives one to a plain 1-sat output split from a larger input.
    /// A token output only by its content type: the listing has no BSV-21 or BSV-20 data, no
    /// inscription JSON, and no `bsv21:`, `tick:`, `amt:` or `dec:` event.
    var isListedByContentTypeOnly: Bool {
        isTokenInscription && !hasBsv21Event && data["bsv21"] == nil && data["bsv20"] == nil && inscriptionJSON == nil
            && !events.contains(where: { $0.hasPrefix("tick:") || $0.hasPrefix("amt:") || $0.hasPrefix("dec:") })
    }

    var isInscribed: Bool {
        events.contains(where: { $0 == "insc" || $0.hasPrefix("ord") }) || hasMovedOrigin
    }

    private var hasMovedOrigin: Bool {
        let own = ["\(txid.lowercased()).\(vout)", "\(txid.lowercased())_\(vout)"]
        return events.contains { event in
            guard event.hasPrefix("origin:") else { return false }
            let origin = String(event.dropFirst("origin:".count))
            return Self.isValidOutpoint(origin) && !own.contains(origin.lowercased())
        }
    }

    var isLocked: Bool {
        events.contains(where: { $0 == "lock" || $0.hasPrefix("lock:") })
    }

    /// The inscription data's file type, else the full `type:` event (`type:image/webp`, not the
    /// bare `type:image`) that a moved inscription carries without inscription data.
    var inscriptionContentType: String? {
        nonempty(data["insc"]?["file"]?["type"]?.stringValue)
            ?? events.last(where: { $0.hasPrefix("type:") && $0.contains("/") }).map { String($0.dropFirst("type:".count)) }
    }

    var inscriptionJSON: JSONValue? {
        data["insc"]?["json"]
    }

    /// What an output's amount reads as, the way `scan.ts` reads it: the first source that is
    /// present is the amount, and it is then checked; a later source never stands in for one that
    /// is present but not a whole number above 0. For a BSV-21 token the order is the data, the
    /// inscription JSON, then the `amt:` event (`parseBsv21Amount`); for a BSV-20 tick the `amt:`
    /// event, the owner data, then the inscription JSON (`parseBsv20Token`). An amount that is
    /// written but cannot be held exactly (above `UInt64.max`, or a JSON number from 2^53 up, where
    /// a `Double` no longer tells neighbouring integers apart) is `tooLarge`, never 0.
    var tokenAmountRead: TokenAmountRead {
        let event = events.first(where: { $0.hasPrefix("amt:") }).map { String($0.dropFirst("amt:".count)) }
        let candidates: [AmountSource]
        if tokenKind == .bsv21 {
            candidates = [
                .json(data["bsv21"]?["amt"]), .json(data["bsv20"]?["amt"]), .json(inscriptionJSON?["amt"]),
                .text(event),
            ]
        } else {
            candidates = [
                .text(event), .json(data["bsv20"]?["amt"]), .json(data["bsv21"]?["amt"]),
                .json(inscriptionJSON?["amt"]),
            ]
        }
        guard let source = candidates.first(where: \.isPresent) else { return .none }
        return source.read()
    }

    var tokenAmount: UInt64? {
        if case .value(let amount) = tokenAmountRead { return amount }
        return nil
    }

    /// `parseBsv20Token`'s tick: the `tick:` event, the owner data, then the inscription JSON. An
    /// event that is there but empty is no tick; the later sources do not stand in for it.
    var bsv20Tick: String? {
        if let event = events.first(where: { $0.hasPrefix("tick:") }) {
            return nonempty(String(event.dropFirst("tick:".count)))
        }
        return nonempty(data["bsv20"]?["tick"]?.stringValue) ?? nonempty(inscriptionJSON?["tick"]?.stringValue)
    }

    /// BSV-21 `sym`; a BSV-20 tick shows as the same name it is grouped and swept by.
    var tokenSymbol: String? {
        if tokenKind == .bsv20, let tick = bsv20Tick { return tick }
        return nonempty(data["bsv21"]?["sym"]?.stringValue)
            ?? nonempty(data["bsv20"]?["tick"]?.stringValue)
            ?? nonempty(data["bsv20"]?["sym"]?.stringValue)
            ?? nonempty(inscriptionJSON?["sym"]?.stringValue)
            ?? nonempty(inscriptionJSON?["tick"]?.stringValue)
    }

    /// Owner data, inscription JSON, then the `dec:` event (`parseBsv20Token`).
    var tokenDecimals: Int {
        integer(data["bsv21"]?["dec"])
            ?? integer(data["bsv20"]?["dec"])
            ?? integer(inscriptionJSON?["dec"])
            ?? events.first(where: { $0.hasPrefix("dec:") }).flatMap { Int($0.dropFirst("dec:".count)) }
            ?? 0
    }

    private enum AmountSource {
        case text(String?)
        case json(JSONValue?)

        /// `asString` in `scan.ts`: an event that is there (even empty), a non-empty string, or a
        /// finite number.
        var isPresent: Bool {
            switch self {
            case .text(let text): return text != nil
            case .json(let value):
                if let text = value?.stringValue { return !text.isEmpty }
                return value?.doubleValue?.isFinite == true
            }
        }

        func read() -> TokenAmountRead {
            switch self {
            case .text(let text):
                guard let text else { return .none }
                return Self.whole(text)
            case .json(let value):
                if let text = value?.stringValue { return Self.whole(text) }
                guard let number = value?.doubleValue, number.isFinite, number > 0 else { return .none }
                // A JSON number is a Double: whole and below 2^53 it is exact; above, digits are gone.
                if number == number.rounded(), number <= 9_007_199_254_740_991 { return .value(UInt64(number)) }
                return number == number.rounded() ? .tooLarge : .none
            }
        }

        /// ASCII digits only. 0 is no amount; a run of digits too big for `UInt64` is `tooLarge`.
        private static func whole(_ text: String) -> TokenAmountRead {
            guard !text.isEmpty, text.utf8.allSatisfy({ (48...57).contains($0) }) else { return .none }
            if let amount = UInt64(text) { return amount > 0 ? .value(amount) : .none }
            return .tooLarge
        }
    }

    private func integer(_ value: JSONValue?) -> Int? {
        if let text = value?.stringValue { return Int(text) }
        return value?.intValue
    }

    private func nonempty(_ value: String?) -> String? {
        guard let value, !value.isEmpty else { return nil }
        return value
    }
}

private struct TokenAccumulator {
    var amount: UInt64
    var symbol: String?
    var decimals: Int
    var kind: TokenKind
}

/// Why the indexer's owner listing could not be used, with what had arrived and from where.
public struct OneSatStreamProblem: Error, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        /// The answer ended before its end marker: it was cut short on the way.
        case cutShort
        /// The indexer ended the listing with an error of its own.
        case serverError(String)
        /// Row `n` (counting from 1) was not a listing row this wallet can read.
        case unreadableRow(Int)
    }

    public let kind: Kind
    /// Rows read before the problem.
    public let rows: Int
    /// Bytes received.
    public let bytes: Int
    /// Host and path of the listing, once known.
    public let endpoint: String?
    /// How many times the listing was read.
    public let attempts: Int

    public init(kind: Kind, rows: Int, bytes: Int, endpoint: String? = nil, attempts: Int = 1) {
        self.kind = kind
        self.rows = rows
        self.bytes = bytes
        self.endpoint = endpoint
        self.attempts = attempts
    }

    /// A cut-short answer or an indexer error may not happen again; a row that cannot be read will.
    var isWorthAnotherRead: Bool {
        if case .unreadableRow = kind { return false }
        return true
    }

    public var message: String {
        let what: String
        switch kind {
        case .cutShort:
            what = "The 1Sat indexer's list of this address's outputs was cut short: \(bytes) bytes and \(rows) rows arrived, without the end of the list."
        case .serverError(let reason):
            what = "The 1Sat indexer stopped listing this address's outputs after \(rows) rows with an error: \(reason.isEmpty ? "no reason given" : reason)."
        case .unreadableRow(let row):
            what = "Row \(row) of the 1Sat indexer's list of this address's outputs could not be read (\(bytes) bytes received)."
        }
        let tries = attempts > 1 ? " It was read \(attempts) times." : ""
        let place = endpoint.map { " (\($0))" } ?? ""
        return what + tries + place
    }

    public static func == (lhs: OneSatStreamProblem, rhs: OneSatStreamProblem) -> Bool { lhs.kind == rhs.kind }
}
