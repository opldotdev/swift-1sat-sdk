import Foundation
import BSVTransaction
import BSVWallet
import ToolboxStorage

/// The color module's `createAction` (`@bsv/color-permission-module` 0.2.3, without profiles) for
/// a wallet that hosts the module: an app's `createAction` that carries a `p color plan` is
/// checked as the module checks it, funded with the wallet's token inputs and change, consented
/// to over the signed transaction (the module's `color_send`), broadcast, and submitted to the
/// asset's topic.
///
/// The module's checks run in its order and with its messages. This host then carries the plans
/// an app sends to move one existing asset: one asset, one `transfer`, no owned outputs, input
/// positions, change positions or sighash overrides, and no explicit inputs. Any other plan, and
/// options it cannot honour as asked (`noSend`, `sendWith`, `noSendChange`,
/// `returnTransactionIDOnly`, `signAndProcess` false, `lockTime`, `version`), are refused rather
/// than run differently.
public enum ColorModuleHost {
    /// What the action sends, for the user's consent before it is processed.
    public struct SendConsent: Equatable, Sendable {
        public let assetID: ColorAssetID
        /// Units of the asset the app's outputs send.
        public let units: UInt64
        /// Units returned to the wallet as token change.
        public let change: UInt64
        /// The app's outputs, in order.
        public let outputCount: Int
        /// Satoshis the app's outputs carry.
        public let satoshis: UInt64
        /// The signed transaction's ID, as displayed.
        public let txid: String

        public init(assetID: ColorAssetID, units: UInt64, change: UInt64, outputCount: Int, satoshis: UInt64, txid: String) {
            self.assetID = assetID; self.units = units; self.change = change
            self.outputCount = outputCount; self.satoshis = satoshis; self.txid = txid
        }
    }

    /// True when the request names any `p color` label: the module, not the wallet, handles it.
    public static func isColorAction(_ request: WalletCreateActionRequest) -> Bool {
        (request.labels ?? []).contains(where: isColorLabel)
    }

    /// True when the request inserts an output into a `p color` basket: a receipt the module
    /// checks.
    public static func isColorInternalize(_ request: WalletInternalizeActionRequest) -> Bool {
        request.labels.contains(where: isColorLabel) || request.outputs.contains { output in
            guard case .basketInsertion(let insertion) = output.remittance else { return false }
            return isColorLabel(insertion.basket)
        }
    }

    /// Read as storage files names (trimmed and lowercased), so a spelling such as
    /// `" P Color …"` is routed to the module, and refused there, rather than reaching a reserved
    /// basket unchecked.
    static func isColorLabel(_ text: String) -> Bool {
        storageName(text).utf8.starts(with: "\(ColorIdentifiers.basketNamespace) ".utf8)
    }

    /// A basket or label as storage files it; out-of-range lengths are left for storage to refuse.
    static func storageName(_ text: String) -> String {
        (try? ActionBatchWire.identifier(text, name: "name")) ?? text
    }

    static func isPlanLabel(_ text: String) -> Bool {
        text.utf8.starts(with: "\(ColorIdentifiers.basketNamespace) plan ".utf8)
    }

    /// The plan's asset when the request is one this host runs, after the module's own checks.
    static func validate(_ request: WalletCreateActionRequest) throws -> ColorAssetID {
        let labels = request.labels ?? []
        guard let plan = try ColorPlan.fromLabels(labels) else {
            throw ColorError.message("a p color createAction requires a p color plan")
        }
        if labels.contains(where: { isColorLabel($0) && !isPlanLabel($0) }) {
            throw ColorError.message("unknown p color label")
        }
        // assertPlanSupported, without profiles.
        if request.options?.randomizeOutputs != false {
            throw ColorError.message("a p color plan requires options.randomizeOutputs false")
        }
        if let profileData = plan.profileData, !profileData.isEmpty {
            throw ColorError.message("plan.profileData is not supported")
        }
        if plan.changePositions.contains(where: { $0.asset == nil }) {
            throw ColorError.message("satoshi change positions are not supported: the wallet does not position satoshi change")
        }
        // What this host carries.
        guard plan.assets.count == 1, case .asset(let assetID) = plan.assets[0],
              plan.operations == [.init(asset: .asset(assetID), operation: .transfer)],
              plan.ownedOutputs.isEmpty, plan.inputPositions.isEmpty, plan.changePositions.isEmpty,
              plan.sighashTypes.isEmpty
        else {
            throw ColorError.message("this wallet runs a p color plan that transfers one existing asset with no owned outputs")
        }
        if !(request.inputs ?? []).isEmpty || request.inputBEEF != nil {
            throw ColorError.message("this wallet selects a p color action's inputs itself")
        }
        if request.lockTime != nil || request.version != nil {
            throw ColorError.message("this wallet does not set lockTime or version on a p color action")
        }
        if let options = request.options {
            if options.noSend == true || options.sendWith?.isEmpty == false || options.noSendChange?.isEmpty == false {
                throw ColorError.message("this wallet broadcasts a p color action itself")
            }
            if options.returnTransactionIDOnly == true || options.signAndProcess == false {
                throw ColorError.message("this wallet signs, processes and returns a p color action in one call")
            }
            if options.trustSelf != nil || options.knownTransactionIDs?.isEmpty == false {
                throw ColorError.message("this wallet does not take trustSelf or knownTxids on a p color action")
            }
        }
        return assetID
    }

    /// Runs an app's `internalizeAction` that inserts into a `p color` basket (an AMM buy's
    /// payout) through the module: each receipt is checked and stored encrypted and tagged. The
    /// public entry for a host outside this package; `ColorInternalize` is package-internal.
    ///
    /// Refused before anything is filed: a request that also carries a `wallet payment` (this
    /// path does not run the wallet's BRC-29 ownership check, so those go in their own
    /// `internalizeAction`), two remittances for one output, and a `p color` basket or label not
    /// spelled as storage files it.
    public static func internalizeAction(
        _ ctx: OneColorContext, request: WalletInternalizeActionRequest
    ) async throws -> WalletInternalizeActionResult {
        try checkHosted(request)
        return try await ColorInternalize.run(ctx, request: request)
    }

    static func checkHosted(_ request: WalletInternalizeActionRequest) throws {
        var seen = Set<UInt32>()
        for output in request.outputs {
            guard seen.insert(output.outputIndex).inserted else {
                throw ColorError.message("output \(output.outputIndex) is named more than once")
            }
            switch output.remittance {
            case .walletPayment:
                throw ColorError.message("a p color receipt is taken in without wallet payments; internalize those separately")
            case .basketInsertion(let insertion):
                if isColorLabel(insertion.basket), storageName(insertion.basket) != insertion.basket {
                    throw ColorError.message("p color basket names must be lowercase with no surrounding whitespace")
                }
            }
        }
        if request.labels.contains(where: isColorLabel) {
            throw ColorError.message("p color labels have no meaning in internalizeAction")
        }
    }

    /// Runs a `p color plan` `createAction`. `approve` sees what the signed transaction sends and
    /// throws to decline, which aborts the action and releases its inputs. Errors are the
    /// module's own; one after broadcast (the topic submission) is thrown as the module throws it.
    public static func createAction(
        _ ctx: OneColorContext, request: WalletCreateActionRequest,
        approve: @escaping @Sendable (SendConsent) async throws -> Void
    ) async throws -> WalletCreateActionResult {
        let assetID = try validate(request)
        let outputs = request.outputs ?? []
        let planned = try ColorModule.planOutputs(outputs, assetID: assetID)
        var satoshis: UInt64 = 0
        for output in outputs {
            let (sum, overflow) = satoshis.addingReportingOverflow(output.satoshis)
            guard !overflow else { throw ColorError.invalid("output satoshis") }
            satoshis = sum
        }
        let units = planned.value
        let count = outputs.count
        var result = Transfer1ColorResult()
        try await OneColorActions.transfer(
            ctx, assetID: assetID, outputs: outputs, description: request.description,
            labels: (request.labels ?? []).filter { !isPlanLabel($0) }, changeCustody: nil,
            acceptDelayedBroadcast: request.options?.acceptDelayedBroadcast,
            inputOrder: .largestFirst, funding: nil,
            approve: { transaction, change in
                try await approve(SendConsent(
                    assetID: assetID, units: units, change: change, outputCount: count, satoshis: satoshis,
                    txid: try transaction.transactionID(limits: ColorBEEF.limits.transactionLimits).displayHex
                ))
            },
            result: &result
        )
        guard let bytes = result.tx else { throw ColorError.invalid("signed transaction") }
        let atomic = try AtomicBEEF(bytes: bytes, limits: ColorBEEF.limits, transactionOrder: .any)
        return try WalletCreateActionResult(transactionID: atomic.subjectTransactionID, transaction: atomic)
    }
}
