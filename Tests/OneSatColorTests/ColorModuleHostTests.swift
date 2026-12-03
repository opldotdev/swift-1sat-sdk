import Foundation
import XCTest
import BSVCore
import BSVKeys
import BSVTransaction
import BSVWallet
import OneSatTemplates
@testable import OneSatColor

/// `ColorModuleHost.createAction` and `ColorModuleHost.internalizeAction`: the color module's
/// `createAction` and `internalizeAction` (TS 0.2.3, no profiles) as a wallet hosting the module
/// runs them for an app, here an AMM swap's sell (stage the tokens to the pool) and its buy
/// (take the payout into the asset's value basket).
final class ColorModuleHostTests: XCTestCase {
    private actor Consents {
        private(set) var seen: [ColorModuleHost.SendConsent] = []
        func add(_ consent: ColorModuleHost.SendConsent) { seen.append(consent) }
    }

    private struct Declined: Error {}

    private func deploy(_ party: ColorWorld.Party, amount: UInt64 = 100) async throws -> ColorAssetID {
        let deployed = await OneColorActions.deploy(party.ctx, amount: amount, symbol: "TOK")
        XCTAssertNil(deployed.error)
        return try ColorAssetID(try XCTUnwrap(deployed.assetID))
    }

    private func planLabels(_ assetID: ColorAssetID) throws -> [String] {
        try ColorPlan(assets: [.asset(assetID)], operations: [.init(asset: .asset(assetID), operation: .transfer)]).labels()
    }

    private func options(randomizeOutputs: Bool? = false, noSend: Bool? = nil) throws -> WalletCreateActionOptions {
        try WalletCreateActionOptions(acceptDelayedBroadcast: false, noSend: noSend, randomizeOutputs: randomizeOutputs)
    }

    /// A value output of `amount` to `recipient`, keyed by the custody `alice` names in its receipt.
    private func payout(
        _ assetID: ColorAssetID, amount: UInt64, from sender: ColorWorld.Party, to recipient: ColorWorld.Party
    ) throws -> (output: WalletCreateActionOutput, receipt: ColorReceipt) {
        let prefix = Data("swap-prefix".utf8).base64EncodedString()
        let suffix = Data("swap-suffix".utf8).base64EncodedString()
        let key = try ColorKeys.recipientPublicKey(
            identity: sender.identity, asset: .asset(assetID), derivationPrefix: prefix, derivationSuffix: suffix,
            recipient: recipient.identity.publicKey
        )
        let script = try OneColor.value(tokenID: assetID.description, amount: amount, lock: .publicKeyHash(ColorKeys.hash160(key))).lock()
        return (
            try WalletCreateActionOutput(lockingScript: script.bytes, satoshis: 1, outputDescription: "payout"),
            try ColorReceipt(assetID: assetID, derivationPrefix: prefix, derivationSuffix: suffix, senderIdentityKey: sender.key)
        )
    }

    // MARK: - Sell: createAction with a p color plan

    /// The AMM's stage: the plan labels, its own labels, a token output to the pool and a
    /// satoshi output into its own basket. The module funds the tokens, adds change, asks
    /// consent over the signed transaction, broadcasts and submits to the asset's topic; the
    /// app gets the txid and the Atomic BEEF. The buyer then takes the output in through the
    /// module's internalizeAction.
    func test_aPlannedTransferIsFundedConsentedSubmittedAndTheBuyerTakesItIn() async throws {
        let world = try ColorWorld()
        let assetID = try await deploy(world.alice)
        let (tokenOutput, receipt) = try payout(assetID, amount: 60, from: world.alice, to: world.bob)
        let fee = try WalletCreateActionOutput(
            lockingScript: [0x51], satoshis: 500, outputDescription: "fee", basket: "amm-swap", customInstructions: "{}"
        )
        let request = try WalletCreateActionRequest(
            description: "Swap", outputs: [tokenOutput, fee],
            labels: try planLabels(assetID) + ["amm-swap", "amm swap stage"], options: try options()
        )
        XCTAssertTrue(ColorModuleHost.isColorAction(request))

        let consents = Consents()
        let created = try await ColorModuleHost.createAction(world.alice.ctx, request: request) { consent in
            await consents.add(consent)
        }
        let txid = try XCTUnwrap(created.transactionID).displayHex
        let atomic = try XCTUnwrap(created.transaction)
        XCTAssertEqual(atomic.subjectTransactionID.displayHex, txid)
        let seen = await consents.seen
        XCTAssertEqual(seen, [.init(assetID: assetID, units: 60, change: 40, outputCount: 2, satoshis: 501, txid: txid)])

        // One wallet action: the plan labels kept, the token inputs selected, change appended.
        let requests = await world.alice.wallet.createRequests
        let sent = try XCTUnwrap(requests.last)
        XCTAssertEqual(sent.labels, try planLabels(assetID) + ["amm-swap", "amm swap stage"])
        XCTAssertEqual(sent.options?.randomizeOutputs, false)
        XCTAssertEqual(sent.options?.acceptDelayedBroadcast, false)
        XCTAssertEqual(sent.outputs?.count, 3)
        XCTAssertEqual(sent.outputs?[1].basket, "amm-swap")
        XCTAssertEqual(sent.outputs?[2].basket, ColorIdentifiers.basket(assetID, role: .value))
        let submissions = await world.overlay.submissions
        XCTAssertEqual(submissions.last, [ColorIdentifiers.topic(assetID)])
        let left = try await OneColorActions.balance(world.alice.ctx, assetID: assetID)
        XCTAssertEqual(left, 40)

        // Buy: the payout into bob's value basket, with the app's tag kept and the suffix tag added.
        let internalize = try WalletInternalizeActionRequest(
            transaction: atomic, description: "Swap payout", labels: ["amm-swap"],
            outputs: [WalletInternalizeOutput(outputIndex: 0, remittance: .basketInsertion(try WalletBasketInsertion(
                basket: ColorIdentifiers.basket(assetID, role: .value),
                customInstructions: receipt.customInstructions, tags: ["amm"]
            )))]
        )
        XCTAssertTrue(ColorModuleHost.isColorInternalize(internalize))
        let accepted = try await ColorModuleHost.internalizeAction(world.bob.ctx, request: internalize)
        XCTAssertTrue(accepted.accepted)
        let internalized = await world.bob.wallet.internalized
        let filed = try XCTUnwrap(internalized.last)
        XCTAssertEqual(filed.labels, ["amm-swap"])
        guard case .basketInsertion(let insertion) = try XCTUnwrap(filed.outputs.first).remittance else {
            return XCTFail("expected a basket insertion")
        }
        XCTAssertEqual(insertion.tags.first, "amm")
        XCTAssertEqual(insertion.tags.count, 2)
        XCTAssertTrue(ColorIdentifiers.isDerivationSuffixTag(insertion.tags[1]))
        let stored = try XCTUnwrap(insertion.customInstructions)
        XCTAssertFalse(stored.hasPrefix("{"))
        let plaintext = await ColorMetadata.decrypt(stored, identity: world.bob.identity)
        XCTAssertEqual(plaintext, receipt.customInstructions)
        let received = try await OneColorActions.balance(world.bob.ctx, assetID: assetID)
        XCTAssertEqual(received, 60)
    }

    /// A declined consent aborts the signed action: nothing is processed or submitted, and the
    /// tokens stay spendable.
    func test_aDeclinedConsentAbortsTheAction() async throws {
        let world = try ColorWorld()
        let assetID = try await deploy(world.alice)
        let (tokenOutput, _) = try payout(assetID, amount: 60, from: world.alice, to: world.bob)
        let request = try WalletCreateActionRequest(
            description: "Swap", outputs: [tokenOutput], labels: try planLabels(assetID), options: try options()
        )
        let submitted = await world.overlay.submissions.count
        let processed = await world.alice.wallet.processed.count
        do {
            _ = try await ColorModuleHost.createAction(world.alice.ctx, request: request) { _ in throw Declined() }
            XCTFail("expected the decline")
        } catch {
            XCTAssertTrue(error is Declined)
        }
        let aborted = await world.alice.wallet.aborted
        XCTAssertEqual(aborted.count, 1)
        let processedAfter = await world.alice.wallet.processed.count
        XCTAssertEqual(processedAfter, processed)
        let submissions = await world.overlay.submissions.count
        XCTAssertEqual(submissions, submitted)
        let balance = try await OneColorActions.balance(world.alice.ctx, assetID: assetID)
        XCTAssertEqual(balance, 100)
    }

    /// The module's own refusals, in its order and with its messages, then the plans and options
    /// this host does not carry. None reaches the wallet.
    func test_refusalsReachNoWallet() async throws {
        let world = try ColorWorld()
        let assetID = try ColorAssetID(String(repeating: "ab", count: 32) + "_0")
        let other = try ColorAssetID(String(repeating: "cd", count: 32) + "_1")
        let script = try OneColor.value(tokenID: assetID.description, amount: 1, lock: .publicKeyHash([UInt8](repeating: 7, count: 20))).lock()
        let outputs = [try WalletCreateActionOutput(lockingScript: script.bytes, satoshis: 1, outputDescription: "x")]
        let plan = try planLabels(assetID)
        let twoAssets = try ColorPlan(
            assets: [.asset(assetID), .asset(other)],
            operations: [.init(asset: .asset(assetID), operation: .transfer), .init(asset: .asset(other), operation: .transfer)]
        ).labels()
        let burn = try ColorPlan(assets: [.asset(assetID)], operations: [.init(asset: .asset(assetID), operation: .burn)]).labels()
        let satoshiChange = try ColorPlan(
            assets: [.asset(assetID)], operations: [.init(asset: .asset(assetID), operation: .transfer)],
            changePositions: [.init(asset: nil, index: 0)]
        ).labels()
        let input = try WalletCreateActionInput(
            outpoint: try Outpoint(String(repeating: "ef", count: 32) + ".0"), inputDescription: "x", unlockingScriptLength: 107
        )
        let cases: [(String, WalletCreateActionRequest)] = [
            ("BRC-207: a p color createAction requires a p color plan",
             try WalletCreateActionRequest(description: "x", outputs: outputs, labels: ["p color assets"], options: try options())),
            ("BRC-207: unknown p color label",
             try WalletCreateActionRequest(description: "x", outputs: outputs, labels: plan + ["p color assets"], options: try options())),
            ("BRC-207: a p color plan requires options.randomizeOutputs false",
             try WalletCreateActionRequest(description: "x", outputs: outputs, labels: plan, options: try options(randomizeOutputs: nil))),
            ("BRC-207: satoshi change positions are not supported: the wallet does not position satoshi change",
             try WalletCreateActionRequest(description: "x", outputs: outputs, labels: satoshiChange, options: try options())),
            ("BRC-207: this wallet runs a p color plan that transfers one existing asset with no owned outputs",
             try WalletCreateActionRequest(description: "x", outputs: outputs, labels: twoAssets, options: try options())),
            ("BRC-207: this wallet runs a p color plan that transfers one existing asset with no owned outputs",
             try WalletCreateActionRequest(description: "x", outputs: outputs, labels: burn, options: try options())),
            ("BRC-207: this wallet selects a p color action's inputs itself",
             try WalletCreateActionRequest(description: "x", inputs: [input], outputs: outputs, labels: plan, options: try options())),
            ("BRC-207: this wallet broadcasts a p color action itself",
             try WalletCreateActionRequest(description: "x", outputs: outputs, labels: plan, options: try options(noSend: true))),
            ("BRC-207: this wallet does not take trustSelf or knownTxids on a p color action",
             try WalletCreateActionRequest(description: "x", outputs: outputs, labels: plan, options: try WalletCreateActionOptions(
                acceptDelayedBroadcast: false, trustSelf: .known, randomizeOutputs: false
             ))),
        ]
        for (message, request) in cases {
            do {
                _ = try await ColorModuleHost.createAction(world.alice.ctx, request: request) { _ in XCTFail("no consent") }
                XCTFail("expected: \(message)")
            } catch {
                XCTAssertEqual((error as? ColorError)?.errorDescription, message)
            }
        }
        let requests = await world.alice.wallet.createRequests
        XCTAssertTrue(requests.isEmpty)
    }

    func test_internalizeRefusesColorLabels() async throws {
        let world = try ColorWorld()
        let assetID = try await deploy(world.alice)
        let (tokenOutput, _) = try payout(assetID, amount: 10, from: world.alice, to: world.bob)
        let created = try await ColorModuleHost.createAction(
            world.alice.ctx,
            request: try WalletCreateActionRequest(description: "x", outputs: [tokenOutput], labels: try planLabels(assetID), options: try options())
        ) { _ in }
        let request = try WalletInternalizeActionRequest(
            transaction: try XCTUnwrap(created.transaction), description: "x", labels: ["p color plan 0 1 00"],
            outputs: []
        )
        XCTAssertTrue(ColorModuleHost.isColorInternalize(request))
        do {
            _ = try await ColorModuleHost.internalizeAction(world.bob.ctx, request: request)
            XCTFail("expected a refusal")
        } catch {
            XCTAssertEqual((error as? ColorError)?.errorDescription, "BRC-207: p color labels have no meaning in internalizeAction")
        }
        let internalized = await world.bob.wallet.internalized
        XCTAssertTrue(internalized.isEmpty)
    }

    /// The host path does not run the wallet's BRC-29 check, so a wallet payment beside a receipt,
    /// two remittances for one output and a reserved basket not spelled as storage files it are
    /// refused before anything is filed.
    func test_hostedInternalizeRefusesWhatItCannotCheck() async throws {
        let world = try ColorWorld()
        let assetID = try await deploy(world.alice)
        let (tokenOutput, receipt) = try payout(assetID, amount: 10, from: world.alice, to: world.bob)
        let created = try await ColorModuleHost.createAction(
            world.alice.ctx,
            request: try WalletCreateActionRequest(description: "x", outputs: [tokenOutput], labels: try planLabels(assetID), options: try options())
        ) { _ in }
        let atomic = try XCTUnwrap(created.transaction)
        let basket = ColorIdentifiers.basket(assetID, role: .value)
        let insertion = WalletInternalizeOutput(outputIndex: 0, remittance: .basketInsertion(try WalletBasketInsertion(
            basket: basket, customInstructions: receipt.customInstructions
        )))
        let payment = WalletInternalizeOutput(outputIndex: 1, remittance: .walletPayment(try WalletPaymentRemittance(
            derivationPrefix: try WalletBase64Data(base64: "AAAA"),
            derivationSuffix: try WalletBase64Data(base64: "AAAA"),
            senderIdentityKey: world.alice.identity.publicKey
        )))
        let cases: [([WalletInternalizeOutput], String)] = [
            ([insertion, payment], "BRC-207: a p color receipt is taken in without wallet payments; internalize those separately"),
            ([insertion, insertion], "BRC-207: output 0 is named more than once"),
            ([WalletInternalizeOutput(outputIndex: 0, remittance: .basketInsertion(try WalletBasketInsertion(
                basket: " " + basket.uppercased(), customInstructions: receipt.customInstructions
            )))], "BRC-207: p color basket names must be lowercase with no surrounding whitespace"),
        ]
        for (outputs, message) in cases {
            let request = try WalletInternalizeActionRequest(transaction: atomic, description: "x", labels: [], outputs: outputs)
            XCTAssertTrue(ColorModuleHost.isColorInternalize(request))
            do {
                _ = try await ColorModuleHost.internalizeAction(world.bob.ctx, request: request)
                XCTFail("expected a refusal: \(message)")
            } catch {
                XCTAssertEqual((error as? ColorError)?.errorDescription, message)
            }
        }
        let internalized = await world.bob.wallet.internalized
        XCTAssertTrue(internalized.isEmpty)
    }
}
