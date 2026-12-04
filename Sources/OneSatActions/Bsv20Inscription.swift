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

extension ScannedOutput {
    /// The tick-based BSV-20 inscription this output's locking script holds, read from its bytes
    /// (``Bsv20Inscription/read(_:)``); nil when it holds none this wallet can read.
    public var bsv20Inscription: Bsv20Inscription? { Bsv20Inscription.read(self) }
}

/// One output holding a BSV-20 inscription, for a wallet to show by tick, amount, op and outpoint.
public struct Bsv20HeldInscription: Equatable, Sendable {
    public let outpoint: OutputRef
    public let inscription: Bsv20Inscription

    public init(outpoint: OutputRef, inscription: Bsv20Inscription) {
        self.outpoint = outpoint
        self.inscription = inscription
    }

    /// Each output of `scanned` whose bytes hold a BSV-20 inscription, in scan order. With
    /// `only`, just those outpoints (e.g. `TokenInventory.unreadable`, the token outputs the
    /// indexer gave no usable amount for).
    public static func held(in scanned: [ScannedOutput], only: Set<OutputRef>? = nil) -> [Bsv20HeldInscription] {
        scanned.compactMap { output in
            let ref = OutputRef(txid: output.txid, vout: output.vout)
            if let only, !only.contains(ref) { return nil }
            return output.bsv20Inscription.map { Bsv20HeldInscription(outpoint: ref, inscription: $0) }
        }
    }
}

/// The BSV-20 inscriptions of one tick, with the sum of their amounts as inscribed.
///
/// The total adds what the inscriptions say; it is not a balance. Nothing here checks that a
/// mint was within the tick's supply or that a transfer was backed, and the amounts are in the
/// tick's base units as written (its decimals are in its deploy, which is not read here).
public struct Bsv20TickGroup: Equatable, Sendable {
    public let tick: String
    /// In the order given.
    public let outputs: [Bsv20HeldInscription]

    public init(tick: String, outputs: [Bsv20HeldInscription]) {
        self.tick = tick
        self.outputs = outputs
    }

    public var mints: Int { outputs.filter { $0.inscription.op == BSV20.Operation.mint.rawValue }.count }
    public var transfers: Int { outputs.filter { $0.inscription.op == BSV20.Operation.transfer.rawValue }.count }

    /// The mint and transfer amounts added up, or nil when one of them has no amount or the sum
    /// passes `UInt64.max`. Deploys and burns are not added.
    public var inscribedTotal: UInt64? {
        var total: UInt64 = 0
        for output in outputs {
            let op = output.inscription.op
            guard op == BSV20.Operation.mint.rawValue || op == BSV20.Operation.transfer.rawValue else { continue }
            guard let text = output.inscription.amount, let amount = UInt64(text) else { return nil }
            let (sum, overflow) = total.addingReportingOverflow(amount)
            if overflow { return nil }
            total = sum
        }
        return total
    }

    /// `held` grouped by tick, ticks in first-seen order.
    public static func groups(_ held: [Bsv20HeldInscription]) -> [Bsv20TickGroup] {
        var order: [String] = []
        var byTick: [String: [Bsv20HeldInscription]] = [:]
        for item in held {
            if byTick[item.inscription.tick] == nil { order.append(item.inscription.tick) }
            byTick[item.inscription.tick, default: []].append(item)
        }
        return order.map { Bsv20TickGroup(tick: $0, outputs: byTick[$0] ?? []) }
    }
}
