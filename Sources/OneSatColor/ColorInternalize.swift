import Foundation
import BSVCore
import BSVKeys
import BSVScript
import BSVTransaction
import BSVWallet

/// `internalizeAction` through the color module (`@bsv/color-permission-module` 0.2.3
/// `internalizeAction`), for a caller in this package that takes in a transaction it did not
/// receive as a delivery (an AMM swap's payout). A `p color` basket insertion must carry a
/// receipt for that output, which the module checks as it checks a delivered one: an unproven
/// transaction must unlock every input and involve only admitted assets, the output must be this
/// wallet's and admitted and unspent on the overlay; its receipt is then stored encrypted, with
/// the derivation-suffix tag. Any other insertion and every wallet payment pass as given.
package enum ColorInternalize {
    package enum Output: Equatable, Sendable {
        case walletPayment(outputIndex: UInt32, derivationPrefix: String, derivationSuffix: String, senderIdentityKey: String)
        case basketInsertion(outputIndex: UInt32, basket: String, customInstructions: String)

        package var outputIndex: UInt32 {
            switch self {
            case .walletPayment(let index, _, _, _), .basketInsertion(let index, _, _): index
            }
        }
    }

    /// Takes `atomicBEEF`'s outputs in; the wallet's `accepted`.
    package static func run(
        _ ctx: OneColorContext, atomicBEEF: [UInt8], outputs: [Output], description: String, labels: [String]
    ) async throws -> Bool {
        let request = try WalletInternalizeActionRequest(
            transaction: try AtomicBEEF(bytes: atomicBEEF, limits: ColorBEEF.limits, transactionOrder: .any),
            description: description,
            labels: labels,
            outputs: try outputs.map { output in
                switch output {
                case let .walletPayment(index, prefix, suffix, sender):
                    return WalletInternalizeOutput(outputIndex: index, remittance: .walletPayment(try WalletPaymentRemittance(
                        derivationPrefix: try WalletBase64Data(base64: prefix),
                        derivationSuffix: try WalletBase64Data(base64: suffix),
                        senderIdentityKey: try PublicKey(try Hex.decode(sender, maximumDecodedByteCount: 33))
                    )))
                case let .basketInsertion(index, basket, instructions):
                    return WalletInternalizeOutput(outputIndex: index, remittance: .basketInsertion(
                        try WalletBasketInsertion(basket: basket, customInstructions: instructions)
                    ))
                }
            }
        )
        return try await run(ctx, request: request).accepted
    }

    /// The module's `internalizeAction` (TS 0.2.3, without profiles) over a wallet request, for a
    /// host that routes an app's `internalizeAction` through the module: `p color` labels are
    /// refused; each basket insertion into a `p color` basket is a receipt, checked as above, and
    /// keeps its tags with the derivation-suffix tag added; the request is otherwise passed on as
    /// given, `seekPermission` included.
    package static func run(
        _ ctx: OneColorContext, request: WalletInternalizeActionRequest
    ) async throws -> WalletInternalizeActionResult {
        if request.labels.contains(where: { $0.utf8.starts(with: "\(ColorIdentifiers.basketNamespace) ".utf8) }) {
            throw ColorError.message("p color labels have no meaning in internalizeAction")
        }
        let (subjectID, beef, subject) = try ColorBEEF.open(try request.transaction.serialized(limits: ColorBEEF.limits))
        let txid = subjectID.displayHex
        let colored = request.outputs.compactMap { output -> (UInt32, WalletBasketInsertion)? in
            guard case let .basketInsertion(insertion) = output.remittance,
                  insertion.basket.utf8.starts(with: "\(ColorIdentifiers.basketNamespace) ".utf8) else { return nil }
            return (output.outputIndex, insertion)
        }
        var remittances: [UInt32: WalletBasketInsertion] = [:]
        if !colored.isEmpty {
            let overlay = try ctx.requireOverlay()
            for (index, insertion) in colored {
                _ = try ColorReceipt.check(
                    subject: subject, outputIndex: Int(index), basket: insertion.basket,
                    customInstructions: insertion.customInstructions ?? ""
                )
            }
            if try beef.entry(for: subjectID, limits: ColorBEEF.limits.transactionLimits)?.merklePathIndex == nil {
                try ColorModule.assertUnlocks(subject, in: beef)
                for assetID in try ColorModule.involvedAssets(subject, txid: txid, in: beef) {
                    try await ColorModule.assertSupportedAsset(overlay, assetID)
                }
            }
            for (index, insertion) in colored {
                let instructions = insertion.customInstructions ?? ""
                _ = try await ColorModule.verifyReceipt(
                    ctx, overlay: overlay, transaction: subject, txid: txid, outputIndex: index,
                    basket: insertion.basket, customInstructions: instructions
                )
                remittances[index] = try WalletBasketInsertion(
                    basket: insertion.basket,
                    customInstructions: try await ColorMetadata.encrypt(instructions, identity: ctx.identity),
                    tags: ColorModule.withSuffixTag(insertion.tags)
                )
            }
        }
        let filed = try WalletInternalizeActionRequest(
            transaction: try ColorBEEF.atomic(subjectID, in: beef),
            description: request.description,
            labels: request.labels,
            seekPermission: request.seekPermission,
            outputs: request.outputs.map { output in
                guard let insertion = remittances[output.outputIndex] else { return output }
                return WalletInternalizeOutput(outputIndex: output.outputIndex, remittance: .basketInsertion(insertion))
            }
        )
        return try await ctx.storage.colorInternalizeAction(ctx.auth, filed)
    }
}

/// A plain `createAction` (no module plan), signed and processed as the module's own actions are,
/// for a caller in this package: `signCallerInputs` signs the caller's inputs over the assembled
/// transaction (input index → unlocking script); the storage's funding inputs are signed here.
package enum ColorPlainAction {
    package static func run(
        _ ctx: OneColorContext, request: WalletCreateActionRequest, funding: ColorFunding? = nil,
        signCallerInputs: (Transaction) throws -> [Int: Script]
    ) async throws -> (txid: String, atomicBEEF: [UInt8], transaction: Transaction) {
        let signed = try await ColorExecutor.execute(ctx, request: request, funding: funding, signCallerInputs: signCallerInputs)
        return (signed.transactionID.displayHex, try signed.atomicBEEF(), signed.transaction)
    }
}
