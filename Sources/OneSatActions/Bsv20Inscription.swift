import BSVScript
import Foundation
import OneSatSweep
import OneSatTemplates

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
    /// `deploy`, `mint`, `transfer` or `burn` (`BSV20.Operation`).
    public let op: String
    public let tick: String
    /// The `amt` field as written, when it is a string of digits. Nil for a deploy, and when the
    /// amount is missing, a JSON number, or anything but digits: nothing is rounded or invented.
    /// Display decimals are the deploy's, which the body of a mint does not carry.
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

    /// A tick-based BSV-20 inscription as `BSV20.identify` defines one: a BSV-21 body (an
    /// `id`) or an unknown `op` is not one. Its amount is not needed to name it.
    /// The script has already been read from its transaction, so its own length is the bound.
    public static func read(lockingScript bytes: [UInt8]) -> Bsv20Inscription? {
        guard let script = try? Script(bytes: bytes, maximumByteCount: bytes.count),
              let inscription = Inscription.decode(script),
              let token = BSV20.identify(inscription)
        else { return nil }
        let amount = token.operation == .deploy ? nil : token.amount.flatMap(digits)
        return Bsv20Inscription(op: token.operation.rawValue, tick: token.tick, amount: amount)
    }

    private static func digits(_ text: String) -> String? {
        !text.isEmpty && text.utf8.allSatisfy({ (48...57).contains($0) }) ? text : nil
    }
}
