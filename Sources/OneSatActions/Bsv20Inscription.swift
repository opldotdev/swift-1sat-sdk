import BSVScript
import Foundation
import OneSatSweep
import OneSatTemplates
import ToolboxCore

/// What a tick-based BSV-20 inscription says, read from its own bytes.
///
/// The 1Sat indexer (`api.1sat.app`) lists a BSV-20 tick inscription by its content type only:
/// no `tick:` or `amt:` event, no `bsv20` data and no inscription JSON. The inscription body
/// still says what it is (`{"p":"bsv-20","op":"mint","tick":"JNCO","amt":"888"}`), and the scan
/// already holds the locking script, so the output can be named without another request.
///
/// This names an output; it does not check it. Whether a mint fell inside the tick's supply, or
/// a transfer was backed by a balance, takes a BSV-20 indexer, and nothing here asks one. A sweep
/// still holds such an output back (``LegacySweepRunner/LeftoverReason/unreadableTokenAmount``).
public struct Bsv20Inscription: Equatable, Sendable {
    /// `deploy`, `mint` or `transfer`, as written (lowercased).
    public let op: String
    public let tick: String
    /// The `amt` field as written: digits only. Nil for a deploy, or when it is missing or not a
    /// whole number. Display decimals are the deploy's, which the body of a mint does not carry.
    public let amount: String?

    public init(op: String, tick: String, amount: String?) {
        self.op = op
        self.tick = tick
        self.amount = amount
    }

    /// "JNCO mint 888", "BSVD transfer 500", "JNCO deploy".
    public var label: String {
        [tick, op, amount].compactMap { $0 }.joined(separator: " ")
    }

    /// The BSV-20 inscription in `output`'s locking script, if it holds one.
    public static func read(_ output: ScannedOutput) -> Bsv20Inscription? {
        read(lockingScript: output.lockingScript)
    }

    /// The script has already been read from its transaction, so its own length is the bound.
    /// A 1Sat inscription of type `application/bsv-20` whose JSON body has `"p":"bsv-20"`, an
    /// `op` and a `tick`. A BSV-21 body (an `id`, no `tick`) is not one.
    public static func read(lockingScript bytes: [UInt8]) -> Bsv20Inscription? {
        guard let script = try? Script(bytes: bytes, maximumByteCount: bytes.count),
              let inscription = Inscription.decode(script),
              inscription.contentType.lowercased() == "application/bsv-20",
              let body = try? JSONDecoder().decode(JSONValue.self, from: Data(inscription.content)),
              body["p"]?.stringValue?.lowercased() == "bsv-20",
              let op = body["op"]?.stringValue?.lowercased(), !op.isEmpty,
              let tick = body["tick"]?.stringValue, !tick.isEmpty
        else { return nil }
        return Bsv20Inscription(op: op, tick: tick, amount: wholeNumber(body["amt"]))
    }

    /// Digits as written, or a JSON number that is a whole number below 2^53 (where a `Double`
    /// still holds it exactly).
    private static func wholeNumber(_ value: JSONValue?) -> String? {
        if let text = value?.stringValue {
            return !text.isEmpty && text.utf8.allSatisfy({ (48...57).contains($0) }) ? text : nil
        }
        guard let double = value?.doubleValue, double.isFinite, double >= 0, double == double.rounded(), double <= 9_007_199_254_740_991 else { return nil }
        return String(UInt64(double))
    }
}
