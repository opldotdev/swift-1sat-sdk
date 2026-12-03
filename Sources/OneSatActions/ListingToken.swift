import BSVScript
import BSVWallet

/// Token identity for a listing comes from its wallet record.
enum ListingToken {
    case bsv21(id: ListingInstructionString, amount: UInt64)
    case bsv20(tick: ListingInstructionString, amount: UInt64)

    private static let contentTypeTag = "type:application/bsv-20"

    static func listedTransfer(_ output: WalletOutput) throws -> Self? {
        let typeTag = output.tags?.first { $0.utf8.starts(with: "type:".utf8) }
        let ci = output.customInstructions.flatMap(ListingInstructions.read)
        // As in listedTransfer, a deploy tag does not supply an id for a listing.
        let tags = Bsv21Remittance.fields(tags: output.tags, customInstructions: nil, outpoint: nil)
        let id = ci?[Array("id".utf16)].flatMap(nonempty)
            ?? tags.tokenId.flatMap { nonempty(.init(units: Array($0.utf16))) }
        guard typeTag == contentTypeTag || id != nil else { return nil }

        if let amount = integerAmount(ci?[Array("amt".utf16)].flatMap(nonempty)?.text ?? tags.amt) {
            if let id { return .bsv21(id: id, amount: amount) }
            if let tick = ci?[Array("tick".utf16)].flatMap(nonempty) {
                return .bsv20(tick: tick, amount: amount)
            }
        }
        throw OneSatActionError.tokenListingRequiresTransferIdentity
    }

    private static func nonempty(_ value: ListingInstructionString) -> ListingInstructionString? {
        value.units.isEmpty ? nil : value
    }

    static func isTokenListing(_ output: WalletOutput) -> Bool {
        do {
            return try listedTransfer(output) != nil
        } catch {
            return true
        }
    }

    func returnOutput(recipient: Script, keyID: String) throws -> WalletCreateActionOutput {
        switch self {
        case .bsv21(let tokenId, let amount):
            let id = tokenId.text
            let parts = id.split(separator: "_", omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0].utf16.count == 64, parts[0].count == 64,
                  !parts[1].isEmpty, parts[1].utf8.allSatisfy(Self.isDigit) else {
                throw OneSatActionError.invalidListedTokenID
            }
            return try WalletCreateActionOutput(
                lockingScript: Tokens.transferScript(tokenId: id, amount: amount, recipient: recipient).bytes,
                satoshis: 1,
                outputDescription: "Cancelled token listing",
                basket: OneSatConstants.bsv21Basket,
                customInstructions: Bsv21Remittance.buildCustomInstructions(
                    token: .init(id: id, amt: String(amount), op: "transfer"),
                    protocolID: OneSatConstants.p1satProtocolID,
                    keyID: keyID,
                    counterparty: "self"
                ),
                tags: Bsv21Remittance.filterTags(tokenId: id)
            )
        case .bsv20(let tick, let amount):
            guard tick.units.count <= 32 else { throw OneSatActionError.listedTokenTickerTooLong }
            return try WalletCreateActionOutput(
                lockingScript: Tokens.transferBsv20Script(tick: tick.text, amount: amount, recipient: recipient).bytes,
                satoshis: 1,
                outputDescription: "Cancelled token listing"
            )
        }
    }

    private static func integerAmount(_ value: String?) -> UInt64? {
        // MAX_TOKEN_SUPPLY in @1sat/types is UInt64.max.
        guard let value, value.utf8.allSatisfy(isDigit),
              let amount = UInt64(value), amount > 0 else { return nil }
        return amount
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        (48...57).contains(byte)
    }
}

/// JSON.parse-style strings are UTF-16 code units, including escaped lone surrogates.
struct ListingInstructionString {
    let units: [UInt16]

    var text: String { String(decoding: units, as: UTF16.self) }
}

/// Validates the entire JSON object and retains its top-level string fields.
/// Listing metadata only reads strings, so nonstrings need syntax checks but no conversion.
private struct ListingInstructions {
    private enum Invalid: Error { case syntax }

    private let input: [UInt16]
    private var index = 0

    static func read(_ text: String) -> [[UInt16]: ListingInstructionString]? {
        var reader = Self(input: Array(text.utf16))
        return try? reader.object()
    }

    private var next: UInt16? { index < input.count ? input[index] : nil }

    private mutating func whitespace() {
        while let unit = next, unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D {
            index += 1
        }
    }

    private mutating func take(_ token: Unicode.Scalar) -> Bool {
        guard let unit = next, UInt32(unit) == token.value else { return false }
        index += 1
        return true
    }

    private mutating func expect(_ token: Unicode.Scalar) throws {
        guard take(token) else { throw Invalid.syntax }
    }

    private mutating func object() throws -> [[UInt16]: ListingInstructionString] {
        var fields: [[UInt16]: ListingInstructionString] = [:]
        whitespace()
        try expect("{")
        whitespace()
        if !take("}") {
            repeat {
                let key = try memberKey()
                if next == 0x22 {
                    fields[key] = ListingInstructionString(units: try string())
                } else {
                    try skipValue()
                    fields[key] = nil
                }
                whitespace()
            } while take(",")
            try expect("}")
        }
        whitespace()
        guard next == nil else { throw Invalid.syntax }
        return fields
    }

    private mutating func memberKey() throws -> [UInt16] {
        whitespace()
        let key = try string()
        whitespace()
        try expect(":")
        whitespace()
        return key
    }

    private mutating func skipValue() throws {
        var closing: [Unicode.Scalar] = []
        repeat {
            whitespace()
            if take("[") {
                whitespace()
                if !take("]") {
                    closing.append("]")
                    continue
                }
            } else if take("{") {
                whitespace()
                if !take("}") {
                    closing.append("}")
                    _ = try memberKey()
                    continue
                }
            } else {
                switch next {
                case 0x22: _ = try string()
                case 0x74: try literal("true")
                case 0x66: try literal("false")
                case 0x6E: try literal("null")
                default: try number()
                }
            }

            while let end = closing.last {
                whitespace()
                if take(end) {
                    closing.removeLast()
                } else {
                    try expect(",")
                    if end == "}" { _ = try memberKey() }
                    break
                }
            }
        } while !closing.isEmpty
    }

    private mutating func literal(_ text: String) throws {
        for unit in text.unicodeScalars { try expect(unit) }
    }

    private mutating func number() throws {
        _ = take("-")
        if !take("0") { try digits() }
        if take(".") { try digits() }
        if take("e") || take("E") {
            if !take("+") { _ = take("-") }
            try digits()
        }
    }

    private mutating func digits() throws {
        let start = index
        while let unit = next, (0x30...0x39).contains(unit) { index += 1 }
        guard start != index else { throw Invalid.syntax }
    }

    private mutating func string() throws -> [UInt16] {
        try expect("\"")
        var units: [UInt16] = []
        while let unit = next {
            index += 1
            switch unit {
            case 0x22: return units
            case 0x5C:
                guard let escaped = next else { throw Invalid.syntax }
                index += 1
                switch escaped {
                case 0x22, 0x2F, 0x5C: units.append(escaped)
                case 0x62: units.append(0x08) // b
                case 0x66: units.append(0x0C) // f
                case 0x6E: units.append(0x0A) // n
                case 0x72: units.append(0x0D) // r
                case 0x74: units.append(0x09) // t
                case 0x75: units.append(try hexUnit()) // u
                default: throw Invalid.syntax
                }
            case 0..<0x20: throw Invalid.syntax
            default: units.append(unit)
            }
        }
        throw Invalid.syntax
    }

    private mutating func hexUnit() throws -> UInt16 {
        var value: UInt16 = 0
        for _ in 0..<4 {
            let digit: UInt16
            switch next {
            case let unit? where (0x30...0x39).contains(unit): digit = unit - 0x30
            case let unit? where (0x41...0x46).contains(unit): digit = unit - 0x41 + 10
            case let unit? where (0x61...0x66).contains(unit): digit = unit - 0x61 + 10
            default: throw Invalid.syntax
            }
            value = (value << 4) | digit
            index += 1
        }
        return value
    }
}
