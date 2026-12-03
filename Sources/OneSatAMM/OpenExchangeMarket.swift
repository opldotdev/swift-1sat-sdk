import Foundation
import BigInt
import OneSatSweep

// The exchange's public market reads (skein-amm cc146be web/ui/src/lib/overlay.ts, the 0.55.1
// client): a token's pools (P2), its stats (H3) and every enabled token's (H4); and discovery's
// token search (`?q=`, as 1sat-amm src/data/openex/api.ts reads it). Plain GETs.

/// `PoolRow` (lib/overlay.ts): a pool of the pools routes, the engine's `PoolState` with its id,
/// LP key, swap count and validator's peer ID.
public struct OpenExchangePoolRow: Equatable, Sendable {
    /// The engine's view of the pool (`minLegSats` set by `OpenExchangePrices.poolsWithMinimums`).
    public var pool: AMMPoolState
    /// The pool's id: its deploy outpoint, `<txid>_<vout>`, lowercase ("" when the row has none).
    public let poolId: String
    /// Lowercase ("" when the row has none).
    public let lpPubKey: String
    /// The pool's swaps so far: `Number(raw.swaps ?? 0)`, NaN for a value that is not a number.
    public let swaps: Double
    /// The validator's libp2p peer ID (P2).
    public let validatorPeerId: String?
    /// The token (P1).
    public let tokenId: String?

    /// A row as given: for a copy of a pools read (a subset of its rows, say), not a read.
    public init(
        pool: AMMPoolState, poolId: String, lpPubKey: String, swaps: Double, validatorPeerId: String?, tokenId: String?
    ) {
        self.pool = pool
        self.poolId = poolId
        self.lpPubKey = lpPubKey
        self.swaps = swaps
        self.validatorPeerId = validatorPeerId
        self.tokenId = tokenId
    }

    /// `toPoolRow`: one wire row, nil when it is not one; throws where TS's `BigInt(...)` of a
    /// reserve or fee does.
    static func read(_ raw: JSONValue) throws -> OpenExchangePoolRow? {
        guard case .object = raw, case .string(let outpoint)? = raw["outpoint"],
              case .string(let validator)? = raw["validatorIdentityKey"],
              let bsv = raw["bsvReserve"], let tokens = raw["tokenReserve"] else { return nil }
        func required(_ key: String) throws -> BigInt {
            guard let value = raw[key] else { throw JS.ConversionError(description: "TypeError: Cannot convert undefined to a BigInt") }
            return try JS.bigInt(value)
        }
        let commission: BigInt = switch raw["commissionBps"] {
        case nil, .null?: 0
        case let value?: try JS.bigInt(value)
        }
        let pool = AMMPoolState(
            outpoint: outpoint,
            bsvReserve: try JS.bigInt(bsv),
            tokenReserve: try JS.bigInt(tokens),
            liquidityFeeBps: try required("liquidityFeeBps"),
            validationFeeBps: try required("validationFeeBps"),
            commissionBps: commission,
            validatorIdentityKey: validator
        )
        let swaps: Double = switch raw["swaps"] {
        case nil, .null?: 0
        case let value?: JS.number(value)
        }
        return OpenExchangePoolRow(
            pool: pool,
            poolId: raw["poolId"]?.string?.lowercased() ?? "",
            lpPubKey: raw["lpPubKey"]?.string?.lowercased() ?? "",
            swaps: swaps,
            validatorPeerId: raw["validatorPeerId"]?.string.flatMap { $0.isEmpty ? nil : $0 },
            tokenId: raw["tokenId"]?.string
        )
    }
}

/// `PoolsAnswer` (lib/overlay.ts): a token's pools route (P2), the pools a swap may use now.
public struct OpenExchangePools: Equatable, Sendable {
    /// `Market`: the exchange instance's identity key (lowercase compressed hex) and its
    /// minimum commission.
    public struct Market: Equatable, Sendable {
        public let identityKey: String?
        public let minCommissionBps: Int

        public init(identityKey: String?, minCommissionBps: Int) {
            self.identityKey = identityKey
            self.minCommissionBps = minCommissionBps
        }
    }

    /// `BeatingValidator`: a validator beating on the token's topic now, and the minimum leg its
    /// terms announce (sats; nil for none).
    public struct Validator: Equatable, Sendable {
        public let identity: String
        public let peerId: String
        public let minLegSats: BigInt?

        public init(identity: String, peerId: String, minLegSats: BigInt?) {
            self.identity = identity
            self.peerId = peerId
            self.minLegSats = minLegSats
        }
    }

    public let market: Market
    public let pools: [OpenExchangePoolRow]
    public let validators: [Validator]

    /// An answer as given: for a copy of a read with some of its rows (drained pools left out,
    /// say), which quotes as a read of those rows would.
    public init(market: Market, pools: [OpenExchangePoolRow], validators: [Validator]) {
        self.market = market
        self.pools = pools
        self.validators = validators
    }

    public static let empty = OpenExchangePools(market: Market(identityKey: nil, minCommissionBps: 0), pools: [], validators: [])

    /// `parsePools`.
    static func read(_ x: JSONValue?) throws -> OpenExchangePools {
        let validators = try (x?["validators"]?.array ?? []).compactMap { v -> Validator? in
            guard case .object = v, case .string(let identity)? = v["identity"] else { return nil }
            let min: BigInt = switch v["minLegSats"] {
            case .number?, .string?: try JS.bigInt(v["minLegSats"]!)
            default: 0
            }
            return Validator(identity: identity.lowercased(), peerId: v["peerId"]?.string ?? "", minLegSats: min > 0 ? min : nil)
        }
        let rows = try (x?["pools"]?.array ?? []).compactMap(OpenExchangePoolRow.read)
        return OpenExchangePools(market: market(x?["market"]), pools: rows, validators: validators)
    }

    /// `toMarket`.
    static func market(_ m: JSONValue?) -> Market {
        var identity: String?
        if case .string(let key)? = m?["identityKey"], OpenExchange.isIdentityKey(key.lowercased()), key.utf8.count == 66 {
            identity = key.lowercased()
        }
        return Market(identityKey: identity, minCommissionBps: m?["minCommissionBps"]?.int ?? 0)
    }
}

/// `TokenStats` (lib/overlay.ts): a token at the read's time (H3, H4). Counts and times are
/// JS numbers, as TS reads them; the changes are basis points.
public struct OpenExchangeTokenStats: Equatable, Sendable {
    public let tokenId: String
    /// The midpoint of what a buy and a sell of 1% of the pooled reserves would pay now (the
    /// engine's `priceOf(listed pools).mid`), nil with no pool.
    public let price: AMMPricePair?
    public let buyPrice: AMMPricePair?
    public let sellPrice: AMMPricePair?
    /// The last trade's price, nil without one.
    public let lastTradePrice: AMMPricePair?
    /// Bps; nil without a trade at or before the window's start.
    public let change1h: Double?
    public let change24h: Double?
    public let volume24hSats: BigInt
    public let volume24hTokens: BigInt
    public let buys24h: Double
    public let sells24h: Double
    /// Ms; nil without a trade.
    public let lastTradeAt: Double?
    public let tvlSats: BigInt
    public let tvlTokens: BigInt
    public let pools: Double
    /// The token's lifetime counters.
    public let volumeSats: BigInt
    public let volumeTokens: BigInt
    public let trades: Double

    /// `toStats`: a stats record, nil when it is not one; throws where `wireBig` does.
    static func read(_ r: JSONValue) throws -> OpenExchangeTokenStats? {
        guard case .object = r, case .string(let tokenId)? = r["tokenId"] else { return nil }
        return OpenExchangeTokenStats(
            tokenId: tokenId,
            price: try price(r["price"]),
            buyPrice: try price(r["buyPrice"]),
            sellPrice: try price(r["sellPrice"]),
            lastTradePrice: try price(r["lastTradePrice"]),
            change1h: finite(r["change1h"]),
            change24h: finite(r["change24h"]),
            volume24hSats: try wireBig(r["volume24hSats"]),
            volume24hTokens: try wireBig(r["volume24hTokens"]),
            buys24h: finite(r["buys24h"]) ?? 0,
            sells24h: finite(r["sells24h"]) ?? 0,
            lastTradeAt: finite(r["lastTradeAt"]),
            tvlSats: try wireBig(r["tvlSats"]),
            tvlTokens: try wireBig(r["tvlTokens"]),
            pools: finite(r["pools"]) ?? 0,
            volumeSats: try wireBig(r["volumeSats"]),
            volumeTokens: try wireBig(r["volumeTokens"]),
            trades: finite(r["trades"]) ?? 0
        )
    }

    /// `toPrice`: an object with `sats` and `tokens` (either may be null), else nil.
    static func price(_ x: JSONValue?) throws -> AMMPricePair? {
        guard let x, case .object = x, let sats = x["sats"], let tokens = x["tokens"] else { return nil }
        return AMMPricePair(sats: try wireBig(sats), tokens: try wireBig(tokens))
    }

    /// `wireBig`: `BigInt(x)` of a number or string, else 0.
    static func wireBig(_ x: JSONValue?) throws -> BigInt {
        switch x {
        case .number?, .string?: try JS.bigInt(x!)
        default: 0
        }
    }

    /// `intOrNull`: a finite number, else nil.
    static func finite(_ x: JSONValue?) -> Double? {
        guard case .number(let n)? = x, n.isFinite else { return nil }
        return n
    }
}

/// A row of discovery's token search (1sat-amm `WireDiscoveryRow`): display fields, the icon as
/// an absolute URL, the deploy's supply and block height.
public struct OpenExchangeDiscoveryRow: Equatable, Sendable {
    public let tokenId: String
    public let sym: String?
    /// The row's `dec` when an integer.
    public let dec: Int?
    public let icon: String?
    /// Supply in base units; 0 for an authority-only deploy.
    public let amount: BigInt
    /// The row's `height` when an integer.
    public let height: Int?
}

/// A candle's resolution (`CandleTf`, lib/overlay.ts): the host's bucket widths.
public enum OpenExchangeCandleTimeframe: String, CaseIterable, Sendable {
    case oneMinute = "1m"
    case fiveMinutes = "5m"
    case fifteenMinutes = "15m"
    case oneHour = "1h"
    case fourHours = "4h"
    case oneDay = "1d"

    /// The bucket width in ms (host/folds/candles.ts `TF`).
    public var milliseconds: Double {
        switch self {
        case .oneMinute: 60_000
        case .fiveMinutes: 300_000
        case .fifteenMinutes: 900_000
        case .oneHour: 3_600_000
        case .fourHours: 14_400_000
        case .oneDay: 86_400_000
        }
    }

    /// The most buckets one read may span; the host refuses more (`MAX_BUCKETS`).
    public static let maxBuckets = 5000
}

/// The source of candle prices supported by the host.
public enum OpenExchangeCandleSeries: String, Sendable {
    /// Prices of the exchange's fills.
    case fill
}

/// `Candle` (lib/overlay.ts): one non-empty bucket of a token's fills with
/// `t ≤ at < t + tf`. Prices are sats per tokens, in base units.
public struct OpenExchangeCandle: Equatable, Sendable {
    /// The bucket's start, ms since the epoch, a multiple of the timeframe.
    public let t: Double
    public let open: AMMPricePair
    public let high: AMMPricePair
    public let low: AMMPricePair
    public let close: AMMPricePair
    public let volumeSats: BigInt
    public let volumeTokens: BigInt
    /// The bucket's trades.
    public let trades: Double

    static func readRows(
        _ body: [UInt8], url: String, timeframe: OpenExchangeCandleTimeframe, from: Int64, to: Int64
    ) throws -> [OpenExchangeCandle] {
        var parser = CandleJSONParser(bytes: body, url: url)
        guard case .array(let rows) = try parser.parse() else {
            throw OpenExchangeError.failed("GET \(url): expected a top-level JSON array of candles")
        }
        guard from != to || rows.isEmpty else {
            throw OpenExchangeError.failed("GET \(url): expected an empty candle response for an empty window")
        }
        let firstBucket = from - from % Int64(timeframe.milliseconds)
        var candles: [OpenExchangeCandle] = []
        for row in rows {
            guard let candle = try read(
                row, timeframe: timeframe, firstBucket: Double(firstBucket), to: Double(to)
            ) else { continue }
            if let previous = candles.last, candle.t <= previous.t {
                throw OpenExchangeError.failed("Candle t: expected strictly increasing bucket timestamps")
            }
            candles.append(candle)
        }
        return candles
    }

    /// Skip rows with a missing price or start.
    private static func read(
        _ r: CandleJSON, timeframe: OpenExchangeCandleTimeframe,
        firstBucket: Double, to: Double
    ) throws -> OpenExchangeCandle? {
        guard case .object = r else { return nil }
        func price(_ key: String) throws -> AMMPricePair? {
            guard let value = r[key] else { return nil }
            if case .null = value { return nil }
            guard case .object = value else {
                throw OpenExchangeError.failed("Candle \(key): expected a price object")
            }
            let sats = try amount(value["sats"], field: "\(key).sats")
            let tokens = try amount(value["tokens"], field: "\(key).tokens")
            if let sats, sats < 0 {
                throw OpenExchangeError.failed("Candle \(key).sats: expected a nonnegative amount")
            }
            if let tokens, tokens <= 0 {
                throw OpenExchangeError.failed("Candle \(key).tokens: expected a positive amount")
            }
            guard let sats, let tokens else { return nil }
            return AMMPricePair(sats: sats, tokens: tokens)
        }
        let open = try price("o")
        let high = try price("h")
        let low = try price("l")
        let close = try price("c")
        guard let open, let high, let low, let close, let start = r["t"] else { return nil }
        func isWithinRange(_ price: AMMPricePair) -> Bool {
            low.sats * price.tokens <= price.sats * low.tokens &&
                price.sats * high.tokens <= high.sats * price.tokens
        }
        guard isWithinRange(open), isWithinRange(close) else {
            throw OpenExchangeError.failed("Candle: open and close must be between low and high")
        }
        guard case .number(let literal) = start else {
            throw OpenExchangeError.failed("Candle t: expected an exact nonnegative integer")
        }
        let t = try exactInteger(literal, field: "t")
        guard t.truncatingRemainder(dividingBy: timeframe.milliseconds) == 0 else {
            throw OpenExchangeError.failed("Candle t: expected alignment to \(timeframe.rawValue)")
        }
        guard t >= firstBucket, t < to else {
            throw OpenExchangeError.failed("Candle t: expected a bucket in the requested window")
        }
        let volumeSats = try amount(r["volumeSats"], field: "volumeSats")
        let volumeTokens = try amount(r["volumeTokens"], field: "volumeTokens")
        guard let volumeSats, let volumeTokens else {
            throw OpenExchangeError.failed("Candle: expected volumeSats and volumeTokens")
        }
        guard volumeSats >= 0, volumeTokens >= 0 else {
            throw OpenExchangeError.failed("Candle: expected nonnegative volumeSats and volumeTokens")
        }
        let trades: Double
        if let count = r["n"] {
            guard case .number(let literal) = count else {
                throw OpenExchangeError.failed("Candle n: expected an exact nonnegative integer")
            }
            trades = try exactInteger(literal, field: "n")
        } else {
            trades = 0
        }
        return OpenExchangeCandle(
            t: t, open: open, high: high, low: low, close: close,
            volumeSats: volumeSats, volumeTokens: volumeTokens,
            trades: trades
        )
    }

    private static func exactInteger(_ literal: String, field: String) throws -> Double {
        let error = OpenExchangeError.failed("Candle \(field): expected an exact nonnegative integer")
        guard let number = Double(literal), number.isFinite, number >= 0,
              let integer = BigInt(exactly: number) else { throw error }
        let parts = literal.split { $0 == "e" || $0 == "E" }
        let mantissa = parts[0].split(separator: ".")
        let fraction = mantissa.count == 2 ? mantissa[1] : ""
        let digits = (mantissa[0].drop(while: { $0 == "-" }) + fraction).drop(while: { $0 == "0" })
        if digits.isEmpty { return 0 }

        // Compare the significands and decimal shift against the exact integer carried by Double.
        let expected = integer.description
        let shared = min(digits.count, expected.count)
        let exponent = parts.count == 2 ? Int(parts[1]) : 0
        guard exponent == expected.count - digits.count + fraction.count,
              digits.prefix(shared) == expected.prefix(shared),
              digits.dropFirst(shared).allSatisfy({ $0 == "0" }),
              expected.dropFirst(shared).allSatisfy({ $0 == "0" }) else { throw error }
        return number
    }

    private static func amount(_ value: CandleJSON?, field: String) throws -> BigInt? {
        switch value {
        case nil:
            return nil
        case .string(let digits)?:
            if digits.wholeMatch(of: #/[+-]?[0-9]+/#) != nil, let amount = BigInt(digits) {
                return amount
            }
        case .number(let literal)?:
            if let amount = integralAmount(literal) { return amount }
        default:
            break
        }
        throw OpenExchangeError.failed("Candle \(field): expected a decimal integer")
    }

    private static func integralAmount(_ literal: String) -> BigInt? {
        let parts = literal.split { $0 == "e" || $0 == "E" }
        let mantissa = parts[0].split(separator: ".")
        let fraction = mantissa.count == 2 ? mantissa[1] : ""
        let negative = literal.hasPrefix("-")
        var digits = (mantissa[0].dropFirst(negative ? 1 : 0) + fraction).drop(while: { $0 == "0" })
        if digits.isEmpty { return 0 }

        guard let exponent = parts.count == 2 ? Int(parts[1]) : 0 else { return nil }
        let (shift, overflow) = exponent.subtractingReportingOverflow(fraction.count)
        guard !overflow else { return nil }
        if shift < 0 {
            guard shift >= -digits.count, digits.suffix(-shift).allSatisfy({ $0 == "0" }) else { return nil }
            digits = digits.dropLast(-shift)
        }
        // An amount is at most 78 digits (2^256); a larger exponent is malformed, not a number to expand.
        guard digits.count <= 78, shift <= 78 - digits.count, let significand = BigInt(digits) else { return nil }
        let amount = shift > 0 ? significand * BigInt(10).power(shift) : significand
        return negative ? -amount : amount
    }
}

private enum CandleJSON {
    case object([[UInt8]: CandleJSON])
    case array([CandleJSON])
    case string(String)
    case number(String)
    case boolean(Bool)
    case null

    subscript(_ key: String) -> CandleJSON? {
        guard case .object(let fields) = self else { return nil }
        return fields[Array(key.utf8)]
    }
}

private struct CandleJSONParser {
    let bytes: [UInt8]
    let url: String
    private var offset = 0

    init(bytes: [UInt8], url: String) {
        self.bytes = bytes
        self.url = url
    }

    mutating func parse() throws -> CandleJSON {
        guard !bytes.starts(with: [0xEF, 0xBB, 0xBF]), !bytes.contains(0),
              String(bytes: bytes, encoding: .utf8) != nil else {
            throw failure("expected UTF-8 JSON without NUL bytes")
        }
        let result = try value(depth: 0)
        skipWhitespace()
        guard offset == bytes.count else { throw invalid }
        return result
    }

    private var next: UInt8? { offset < bytes.count ? bytes[offset] : nil }

    private var invalid: OpenExchangeError { failure("invalid candle JSON at byte \(offset)") }

    private func failure(_ message: String) -> OpenExchangeError {
        .failed("GET \(url): \(message)")
    }

    private mutating func take(_ byte: UInt8) -> Bool {
        guard next == byte else { return false }
        offset += 1
        return true
    }

    private mutating func skipWhitespace() {
        while next == 0x20 || next == 0x09 || next == 0x0A || next == 0x0D { offset += 1 }
    }

    private mutating func value(depth: Int) throws -> CandleJSON {
        skipWhitespace()
        guard let byte = next else { throw invalid }
        switch byte {
        case 0x7B: // {
            guard depth < 64 else { throw failure("candle JSON exceeds 64 nested containers") }
            offset += 1
            var fields: [[UInt8]: CandleJSON] = [:]
            try members(endingWith: 0x7D) { parser in
                let key = try parser.string()
                guard fields[key] == nil else {
                    throw parser.failure("duplicate JSON member \(String(decoding: key, as: UTF8.self))")
                }
                parser.skipWhitespace()
                guard parser.take(0x3A) else { throw parser.invalid }
                fields[key] = try parser.value(depth: depth + 1)
            }
            return .object(fields)
        case 0x5B: // [
            guard depth < 64 else { throw failure("candle JSON exceeds 64 nested containers") }
            offset += 1
            var items: [CandleJSON] = []
            try members(endingWith: 0x5D) { parser in
                items.append(try parser.value(depth: depth + 1))
            }
            return .array(items)
        case 0x22:
            return .string(String(decoding: try string(), as: UTF8.self))
        case 0x2D, 0x30...0x39:
            return .number(try number())
        case 0x74:
            try keyword("true")
            return .boolean(true)
        case 0x66:
            try keyword("false")
            return .boolean(false)
        case 0x6E:
            try keyword("null")
            return .null
        default:
            throw invalid
        }
    }

    private mutating func members(
        endingWith end: UInt8, read: (inout CandleJSONParser) throws -> Void
    ) throws {
        skipWhitespace()
        if take(end) { return }
        while true {
            try read(&self)
            skipWhitespace()
            if take(end) { return }
            guard take(0x2C) else { throw invalid }
            skipWhitespace()
            guard next != end else { throw failure("trailing comma in candle JSON") }
        }
    }

    private mutating func keyword(_ word: String) throws {
        for byte in word.utf8 {
            guard take(byte) else { throw invalid }
        }
    }

    private mutating func number() throws -> String {
        let start = offset
        _ = take(0x2D)
        if !take(0x30) { try digits() }
        if take(0x2E) { try digits() }
        if take(0x65) || take(0x45) {
            if !take(0x2B) { _ = take(0x2D) }
            try digits()
        }
        return String(decoding: bytes[start..<offset], as: UTF8.self)
    }

    private mutating func digits() throws {
        let start = offset
        while let byte = next, (0x30...0x39).contains(byte) { offset += 1 }
        guard offset > start else { throw invalid }
    }

    private mutating func string() throws -> [UInt8] {
        guard take(0x22) else { throw invalid }
        var decoded: [UInt8] = []
        while let byte = next {
            offset += 1
            switch byte {
            case 0x22:
                return decoded
            case 0x5C:
                guard let escaped = next else { throw invalid }
                offset += 1
                switch escaped {
                case 0x22, 0x2F, 0x5C: decoded.append(escaped)
                case 0x62: decoded.append(0x08)
                case 0x66: decoded.append(0x0C)
                case 0x6E: decoded.append(0x0A)
                case 0x72: decoded.append(0x0D)
                case 0x74: decoded.append(0x09)
                case 0x75: decoded.append(contentsOf: try unicodeEscape().utf8)
                default: throw invalid
                }
            case 0x00...0x1F:
                throw invalid
            default:
                decoded.append(byte)
            }
        }
        throw invalid
    }

    private mutating func unicodeEscape() throws -> Unicode.Scalar {
        let first = try hexCodeUnit()
        var codePoint = first
        if (0xD800...0xDBFF).contains(first) {
            guard take(0x5C), take(0x75) else { throw invalid }
            let second = try hexCodeUnit()
            guard (0xDC00...0xDFFF).contains(second) else { throw invalid }
            codePoint = 0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00)
        }
        guard let scalar = Unicode.Scalar(codePoint) else { throw invalid }
        return scalar
    }

    private mutating func hexCodeUnit() throws -> UInt32 {
        var result: UInt32 = 0
        for _ in 0..<4 {
            guard let byte = next else { throw invalid }
            let digit: UInt8
            switch byte {
            case 0x30...0x39: digit = byte - 0x30
            case 0x41...0x46: digit = byte - 0x41 + 10
            case 0x61...0x66: digit = byte - 0x61 + 10
            default: throw invalid
            }
            offset += 1
            result = (result << 4) | UInt32(digit)
        }
        return result
    }
}

extension OpenExchange {
    /// P2 (`tokenPools`, client.ts:958; `readPools`): a token's pools as the host lists them
    /// now, `GET <origin>/@<tokenId>/amm/pools`.
    public func tokenPools(_ tokenId: String) async throws -> OpenExchangePools {
        do {
            return try OpenExchangePools.read(try await getJSON("\(OpenExchangeURLs.trimTrailingSlashes(try tokenBase(tokenId)))/pools"))
        } catch {
            throw OpenExchangeError.of(error)
        }
    }

    /// H2 (`candles`, client.ts:984; `readCandles`): one candle per non-empty bucket of
    /// `timeframe` over `from ≤ at < to` (ms), oldest first. Omit `series` for the host's fill
    /// default. The host refuses windows larger than `OpenExchangeCandleTimeframe.maxBuckets`.
    /// Incomplete rows are skipped. Malformed values or inconsistent price ranges fail the read.
    public func candles(
        _ tokenId: String, timeframe: OpenExchangeCandleTimeframe, from: Int64, to: Int64,
        series: OpenExchangeCandleSeries? = nil
    ) async throws -> [OpenExchangeCandle] {
        let safeTimestamps: ClosedRange<Int64> = 0...9_007_199_254_740_991
        guard safeTimestamps.contains(from), safeTimestamps.contains(to) else {
            throw OpenExchangeError.failed("Candles from and to must be JavaScript safe nonnegative integers")
        }
        do {
            let seriesQuery = series.map { "&series=\($0.rawValue)" } ?? ""
            let url = "\(OpenExchangeURLs.trimTrailingSlashes(try tokenBase(tokenId)))/candles?tf=\(timeframe.rawValue)&from=\(from)&to=\(to)\(seriesQuery)"
            let response = try await get(url, accept: "application/json")
            guard (200..<300).contains(response.statusCode) else {
                Self.logHTTP("candles", url: url, status: response.statusCode, body: response.body)
                throw OpenExchangeError.failed("GET \(url): \(response.statusCode) \(Self.preview(response.body))")
            }
            return try OpenExchangeCandle.readRows(response.body, url: url, timeframe: timeframe, from: from, to: to)
        } catch {
            throw OpenExchangeError.of(error)
        }
    }

    /// H3 (`stats`, client.ts:1004; `readStats`): a token's stats, `GET <origin>/@<tokenId>/amm/stats`.
    public func stats(_ tokenId: String) async throws -> OpenExchangeTokenStats {
        do {
            let url = "\(OpenExchangeURLs.trimTrailingSlashes(try tokenBase(tokenId)))/stats"
            guard let value = try await getJSON(url), let stats = try OpenExchangeTokenStats.read(value) else {
                throw OpenExchangeError.failed("GET \(url): not a stats record")
            }
            return stats
        } catch {
            throw OpenExchangeError.of(error)
        }
    }

    /// H4 (`statsAll`, client.ts:1009; `readAllStats`): every enabled token's stats in one read,
    /// `GET <swap>/stats`; with `ids`, those tokens only, in that order (`?ids=a,b`).
    public func statsAll(ids: [String]? = nil) async throws -> [OpenExchangeTokenStats] {
        do {
            let query = ids.map { "?ids=" + $0.map(Self.uriComponent).joined(separator: ",") } ?? ""
            let rows = try await getJSON("\(OpenExchangeURLs.trimTrailingSlashes(base))/stats\(query)")?.array ?? []
            return try rows.compactMap(OpenExchangeTokenStats.read)
        } catch {
            throw OpenExchangeError.of(error)
        }
    }

    /// `hostedTokens` (client.ts:952): the tokens this exchange hosts, priced from one read of
    /// the host-wide stats. A failed stats read leaves every token unpriced; a failed token list
    /// throws.
    public func hostedTokens() async throws -> [OpenExchangeHostedToken] {
        async let list = tokens()
        async let stats = statsOrNil()
        let (tokens, rows) = try await (list, stats)
        do {
            return try OpenExchangePrices.hostedFrom(tokens, stats: rows)
        } catch {
            throw OpenExchangeError.of(error)
        }
    }

    /// `statsAll().catch(() => null)`.
    private func statsOrNil() async -> [OpenExchangeTokenStats]? {
        do {
            return try await statsAll()
        } catch {
            OneSatLog.error(error, "Open Exchange: host-wide stats (tokens shown unpriced)", category: Self.logCategory)
            return nil
        }
    }

    /// Discovery's token search (1sat-amm `api.discoverySearch`): tokens whose symbol or id
    /// starts with `query` (ASCII case-insensitive), in discovery order, listed or not;
    /// `GET <origin>/@discovery/1color/tokens?q=&limit=&after=`. `limit` is held to 1–100;
    /// `after` is a cursor, the last row's token id.
    public func discoverySearch(_ query: String, limit: Int = 20, after: String? = nil) async throws -> [OpenExchangeDiscoveryRow] {
        do {
            let list = "\(try discoveryBase())/tokens"
            var params = "q=\(Self.formComponent(query))&limit=\(Swift.min(100, Swift.max(1, limit)))"
            if let after, !after.isEmpty { params += "&after=\(Self.formComponent(after))" }
            let rows = try await getJSON("\(list)?\(params)")?.array ?? []
            return try rows.compactMap { try Self.discoveryRow($0, listURL: list) }
        } catch {
            throw OpenExchangeError.of(error)
        }
    }

    /// One discovery row as 1sat-amm maps it; nil without a token id.
    static func discoveryRow(_ r: JSONValue, listURL: String) throws -> OpenExchangeDiscoveryRow? {
        guard case .string(let tokenId)? = r["tokenId"] else { return nil }
        var icon: String?
        if case .string(let iconUrl)? = r["iconUrl"], !iconUrl.isEmpty {
            guard let url = URL(string: iconUrl, relativeTo: URL(string: listURL)) else {
                throw OpenExchangeError.failed("Invalid URL: \(iconUrl)")
            }
            icon = url.absoluteString
        }
        // `big(x)`: `BigInt(String(x ?? 0))`, 0 for anything that is not an integer.
        let amount: BigInt = switch r["amount"] {
        case nil, .null?: 0
        case let value?: (try? JS.bigInt(JS.string(value))) ?? 0
        }
        return OpenExchangeDiscoveryRow(
            tokenId: tokenId, sym: r["sym"]?.string, dec: r["dec"]?.int, icon: icon, amount: amount,
            height: r["height"]?.int
        )
    }

    /// A search hit (1sat-amm `TokenSearchHit`): a hosted token, or a discovery row not listed
    /// here.
    public struct SearchHit: Equatable, Sendable {
        public let tokenId: String
        public let sym: String
        public let dec: Int
        public let icon: String?
        /// The token is hosted (enabled) here.
        public let listed: Bool
        /// The hosted token, when listed.
        public let hosted: OpenExchangeHostedToken?
    }

    /// 1sat-amm `searchTokens`: the hosted tokens the text filter keeps, then discovery's
    /// search hits not among them (a hosted token found there listed, any other not), at most
    /// `limit`. A failed discovery read leaves the local hits. Empty for an empty query.
    public func searchTokens(_ query: String, in hosted: [OpenExchangeHostedToken], limit: Int = 20) async -> [SearchHit] {
        let q = AMMTokenID.jsTrim(query)
        if q.isEmpty { return [] }
        async let remoteRows = discoveryHits(q, limit: Swift.min(100, limit))
        func hit(_ t: OpenExchangeHostedToken, icon: String? = nil) -> SearchHit {
            SearchHit(tokenId: t.tokenId, sym: t.sym, dec: t.dec, icon: t.icon ?? icon, listed: true, hosted: t)
        }
        var out = OpenExchangePrices.filter(hosted, query: q).map { hit($0) }
        var seen = Set(out.map(\.tokenId))
        for r in await remoteRows where !seen.contains(r.tokenId) {
            seen.insert(r.tokenId)
            if let row = hosted.first(where: { $0.tokenId == r.tokenId }) {
                out.append(hit(row, icon: r.icon))
            } else {
                out.append(SearchHit(
                    tokenId: r.tokenId, sym: r.sym ?? JS.prefix(r.tokenId, 8), dec: r.dec ?? 0, icon: r.icon,
                    listed: false, hosted: nil
                ))
            }
        }
        // `out.slice(0, limit)`: a negative limit counts back from the end.
        return Array(out.prefix(limit >= 0 ? limit : Swift.max(0, out.count + limit)))
    }

    /// `api.discoverySearch(...).catch(() => [])`.
    private func discoveryHits(_ query: String, limit: Int) async -> [OpenExchangeDiscoveryRow] {
        do {
            return try await discoverySearch(query, limit: limit)
        } catch {
            OneSatLog.error(error, "Open Exchange: discovery search (local hits only)", category: Self.logCategory)
            return []
        }
    }
}
