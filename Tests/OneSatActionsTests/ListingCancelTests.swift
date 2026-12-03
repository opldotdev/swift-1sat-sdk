import BSVTransaction
import BSVWallet
import OneSatClient
import OneSatTemplates
import XCTest
@testable import OneSatActions

final class ListingCancelTests: XCTestCase {
    private let tokenId = ActionVectors.tokenID
    private let mimeTag = "type:application/bsv-20"

    func test_ordinalCancelRefusesTokenRecords() async throws {
        let listings = [
            try listing(tags: [mimeTag]),
            try listing(tags: ["bsv21:\(tokenId)", "amt:5"]),
            try listing(fields: ["id": tokenId, "amt": "5"]),
        ]
        let storage = Bsv21CreateStorage()
        let context = try listContext(storage: storage)
        let expected = "Cannot cancel BSV-20 token listing through ordinal cancel — use cancelTokenListing instead"
        for source in listings {
            let request = Ordinals.CancelRequest(listing: source.output, inputBEEF: source.beef)
            XCTAssertThrowsError(try Ordinals.buildCancel(context, request)) {
                XCTAssertEqual($0 as? OneSatActionError, .cannotCancelTokenListingThroughOrdinalCancel)
            }
            let result = await Ordinals.cancelListing(context, request)
            XCTAssertEqual(result.error, expected)
            XCTAssertEqual(result.error.flatMap(OneSatActionError.init(wireMessage:)), .cannotCancelTokenListingThroughOrdinalCancel)
        }
        let methods = await storage.methods
        XCTAssertTrue(methods.isEmpty)
    }

    func test_ordinalCancelSpendsNFTListingsWithAndWithoutMAP() async throws {
        for map: [(String, String)] in [[], [("name", "Collectible")]] {
            let source = try listing(tags: ["type:image/png", "id:listing_0"], map: map)
            let storage = try source.storage()
            let context = try listContext(storage: storage)
            let result = await Ordinals.cancelListing(
                context, .init(listing: source.output, inputBEEF: source.beef)
            )
            XCTAssertNil(result.error, result.error ?? "")
            try source.assertUnlocks(bsv21SubjectTransaction(XCTUnwrap(result.tx)))
            let outputs = await storage.createdOutputs
            XCTAssertEqual(outputs.first?.basket, OneSatConstants.ordinalsBasket)
            XCTAssertEqual(outputs.first?.lockingScript, try recipientHex(context, source))
        }
    }

    func test_classificationUsesExactFirstTypeTagAndNeverReadsScript() throws {
        let source = try listing()
        let tokenScript = try Tokens.transferScript(
            tokenId: tokenId, amount: 1, recipient: ActionScript.payToPublicKeyHash(ActionVectors.templateAddress)
        )
        for tags in [
            ["type:image/png", mimeTag], ["\(mimeTag); charset=utf-8"],
            ["type:Application/bsv-20"], ["bsv21:deploy", "amt:5"],
            ["id:\(tokenId)", "amt:5"],
        ] {
            let output = try WalletOutput(
                satoshis: 1, lockingScript: tokenScript.bytes, spendable: true, tags: tags,
                outpoint: source.output.outpoint
            )
            XCTAssertFalse(ListingToken.isTokenListing(output), "\(tags)")
        }
    }

    func test_classificationTreatsInvalidJSONAsMissingInstructions() throws {
        let invalid = [
            #"{"id":"ci_0","amt":"9",}"#,
            #"{"id":"ci_0","amt":"9","ignored":[1, ]}"#,
            "\u{FEFF}" + #"{"id":"ci_0","amt":"9"}"#,
            #"{"id":"ci_0","amt":"9"}"#.map { "\($0)\u{0}" }.joined(),
            #"{id:'ci_0',amt:'9'}"#,
            #"{"id":"ci_0","amt":"9","ignored":01}"#,
            #"{"id":"ci_0","amt":"9","ignored":1.}"#,
            #"{"id":"ci_0","amt":"9","ignored":1e+}"#,
            #"{"id":"ci_0","amt":"9","ignored":"\x00"}"#,
            #"{"id":"ci_0","amt":"9" /* comment */}"#,
            #"{"id":"ci_0","amt":"9","ignored":0x10}"#,
        ]
        for instructions in invalid {
            XCTAssertNil(try ListingToken.listedTransfer(try row(instructions)), instructions)
            guard case .bsv21(let id, let amount)? = try ListingToken.listedTransfer(
                try row(instructions, tags: ["bsv21:\(tokenId)", "amt:5"])
            ) else {
                XCTFail("Expected a transfer from tags for \(instructions)")
                continue
            }
            XCTAssertEqual(id.text, tokenId, instructions)
            XCTAssertEqual(amount, 5, instructions)
        }
        XCTAssertThrowsError(try ListingToken.listedTransfer(
            try row(#"{"tick":"TEST","amt":"9",}"#, tags: [mimeTag, "amt:5"])
        )) {
            XCTAssertEqual($0 as? OneSatActionError, .tokenListingRequiresTransferIdentity)
        }
        let valid = #"{"tick":"TEST\",[},]","amt":"9","ignored":[1,2]}"#
        guard case .bsv20(let tick, let amount)? = try ListingToken.listedTransfer(
            try row(valid, tags: [mimeTag, "amt:5"])
        ) else {
            return XCTFail("Expected a transfer from valid JSON")
        }
        XCTAssertEqual(tick.text, "TEST\",[},]")
        XCTAssertEqual(amount, 9)
    }

    func test_classificationUsesLastDuplicateValueAndItsType() throws {
        let tagged = ["bsv21:\(tokenId)", "amt:5"]
        let cases = [
            (#"{"id":"first","amt":"7","id":"last","amt":"9"}"#, "last", 9),
            (#"{"id":"last","amt":"9","id":"first","amt":"7"}"#, "first", 7),
            (#"{"id":"ci","amt":"9","\u0069d":null,"amt":1e400}"#, tokenId, 5),
            (#"{"id":null,"amt":1e400,"\u0069d":"ci","amt":"9"}"#, "ci", 9),
        ]
        for (instructions, expectedID, expectedAmount) in cases {
            guard case .bsv21(let id, let amount)? = try ListingToken.listedTransfer(
                row(instructions, tags: tagged)
            ) else { return XCTFail(instructions) }
            XCTAssertEqual(id.text, expectedID, instructions)
            XCTAssertEqual(amount, UInt64(expectedAmount), instructions)
        }

        let instructions = #"{"tick":false,"tick":"T\u0045ST","amt":{"ignored":true},"amt":"9"}"#
        guard case .bsv20(let tick, let amount)? = try ListingToken.listedTransfer(
            row(instructions, tags: [mimeTag])
        ) else { return XCTFail(instructions) }
        XCTAssertEqual(tick.text, "TEST")
        XCTAssertEqual(amount, 9)
        XCTAssertThrowsError(try ListingToken.listedTransfer(
            row(#"{"tick":"TEST","tick":false,"amt":"9"}"#, tags: [mimeTag])
        ))
    }

    func test_classificationIgnoresTheMagnitudeOfUnrelatedNumbers() throws {
        let integer = String(repeating: "9", count: 500)
        let instructions = #"{"id":"ci","amt":"9","ignored":{"values":[1e400,-0.5e-400,\#(integer)]}}"#
        guard case .bsv21(let id, let amount)? = try ListingToken.listedTransfer(
            row(instructions)
        ) else { return XCTFail(instructions) }
        XCTAssertEqual(id.text, "ci")
        XCTAssertEqual(amount, 9)
    }

    func test_classificationPreservesJSONStringCodeUnits() throws {
        let instructions = #"{"tick":"e\u0301\ud83d\ude00\uD800\u0000","amt":"9"}"#
        guard case .bsv20(let tick, _)? = try ListingToken.listedTransfer(
            row(instructions, tags: [mimeTag])
        ) else { return XCTFail(instructions) }
        XCTAssertEqual(tick.units, [0x65, 0x301, 0xD83D, 0xDE00, 0xD800, 0])
    }

    func test_ordinalCancelReportsMissingInstructionsBeforeTokenGuard() async throws {
        let context = try listContext(storage: Bsv21CreateStorage())
        for instructions in [nil, ""] {
            let listing = try row(instructions, tags: ["bsv21:\(tokenId)", "amt:5"])
            let result = await Ordinals.cancelListing(context, .init(listing: listing))
            XCTAssertEqual(result.error, "missing-custom-instructions")
        }
    }

    func test_bsv21CancelReturnsTransferAndPaysOverlay() async throws {
        let source = try listing(
            tags: ["bsv21:\(tokenId)", "amt:0017", "id:listing_0"],
            fields: ["id": ""]
        )
        let overlay = Bsv21CreateOverlay(details: .init(
            isActive: true, feeAddress: ActionVectors.templateAddress, feePerOutput: 42, decimals: 8
        ))
        let storage = try source.storage()
        let context = try bsv21CreateContext(storage: storage, bsv21: overlay)
        let result = await Tokens.cancelListing(context, .init(listing: source.output, inputBEEF: source.beef))
        XCTAssertNil(result.error, result.error ?? "")
        let transaction = try bsv21SubjectTransaction(XCTUnwrap(result.tx))
        try source.assertUnlocks(transaction)

        let outputs = await storage.createdOutputs
        XCTAssertEqual(outputs.count, 2)
        let receive = try XCTUnwrap(outputs.first)
        XCTAssertEqual(receive.outputDescription, "Cancelled token listing")
        XCTAssertEqual(receive.satoshis, 1)
        XCTAssertEqual(receive.basket, OneSatConstants.bsv21Basket)
        XCTAssertEqual(receive.tags.filter { !$0.hasPrefix("id:") }, ["bsv21:\(tokenId)"])
        XCTAssertEqual(receive.tags.last, result.actionId.map { "id:\($0)_0" })
        XCTAssertEqual(
            receive.customInstructions,
            #"{"id":"\#(tokenId)","amt":"17","op":"transfer","protocolID":[0,"onesat"],"keyID":"\#(source.outpoint)","counterparty":"self"}"#
        )
        try assertTransfer(
            transaction.outputs[0], json: #"{"p":"bsv-20","op":"transfer","id":"\#(tokenId)","amt":"17"}"#,
            recipient: recipientHex(context, source)
        )
        let fee = try XCTUnwrap(outputs.dropFirst().first)
        XCTAssertEqual(fee.satoshis, 42)
        XCTAssertEqual(fee.outputDescription, "Overlay processing fee")
        XCTAssertEqual(fee.tags, ["fee:overlay"])
        XCTAssertNil(fee.basket)
        XCTAssertNil(fee.customInstructions)
        XCTAssertEqual(fee.lockingScript, try ActionScript.payToPublicKeyHash(ActionVectors.templateAddress).hex)
        let fresh = await overlay.detailsFresh
        XCTAssertEqual(fresh, [true])
        await assertTokenRequest(storage, source: source)
    }

    func test_bsv20CancelReturnsTransferWithoutBasketOrFee() async throws {
        let source = try listing(
            tags: [mimeTag, "id:listing_0"], fields: ["tick": "TEST", "amt": "018446744073709551615"]
        )
        let storage = try source.storage()
        let context = try listContext(storage: storage)
        let result = await Tokens.cancelListing(context, .init(listing: source.output, inputBEEF: source.beef))
        XCTAssertNil(result.error, result.error ?? "")
        let transaction = try bsv21SubjectTransaction(XCTUnwrap(result.tx))
        try source.assertUnlocks(transaction)
        let outputs = await storage.createdOutputs
        XCTAssertEqual(outputs.count, 1)
        let receive = try XCTUnwrap(outputs.first)
        XCTAssertEqual(receive.outputDescription, "Cancelled token listing")
        XCTAssertEqual(receive.satoshis, 1)
        XCTAssertTrue(receive.tags.isEmpty)
        XCTAssertNil(receive.basket)
        XCTAssertNil(receive.customInstructions)
        try assertTransfer(
            transaction.outputs[0], json: #"{"p":"bsv-20","op":"transfer","tick":"TEST","amt":"18446744073709551615"}"#,
            recipient: recipientHex(context, source)
        )
        await assertTokenRequest(storage, source: source)
    }

    func test_tokenMIMERequiresTransferIdentityAndValidIntegerAmount() async throws {
        let storage = Bsv21CreateStorage()
        let context = try listContext(storage: storage)
        for fields in [[:], ["amt": "5"], ["tick": "TEST", "amt": ""]] + [
            "0", "1.5", "1e2", "-1", "+1", " 1", "1\n", "١", "18446744073709551616",
        ].map({ ["tick": "TEST", "amt": $0] }) {
            let source = try listing(tags: [mimeTag, "id:listing_0"], fields: fields)
            let result = await Tokens.cancelListing(context, .init(listing: source.output))
            XCTAssertEqual(result.error, "token-listing-requires-transfer-identity", "\(fields)")
            XCTAssertEqual(result.error.flatMap(OneSatActionError.init(wireMessage:)), .tokenListingRequiresTransferIdentity)
        }
        let methods = await storage.methods
        XCTAssertTrue(methods.isEmpty)
    }

    func test_inactiveTokenAndMissingServicesRefuseCancellation() async throws {
        let source = try listing(fields: ["id": tokenId, "amt": "5"])
        let overlay = Bsv21CreateOverlay(details: .init(isActive: false, feeAddress: "", feePerOutput: 0, decimals: 0))
        let storage = Bsv21CreateStorage()
        let request = Tokens.CancelRequest(listing: source.output)
        let inactive = await Tokens.cancelListing(try bsv21CreateContext(storage: storage, bsv21: overlay), request)
        XCTAssertEqual(inactive.error, "token-not-active")
        let withoutServices = await Tokens.cancelListing(try listContext(storage: storage), request)
        XCTAssertEqual(withoutServices.error, "services-required")
        let methods = await storage.methods
        XCTAssertTrue(methods.isEmpty)
    }

    func test_tokenCancelRequiresSigningInstructionsAfterClassification() async throws {
        let source = try listing()
        let row = try WalletOutput(
            satoshis: 1, spendable: true, tags: ["bsv21:\(tokenId)", "amt:5"],
            outpoint: source.output.outpoint
        )
        let result = await Tokens.cancelListing(try listContext(storage: Bsv21CreateStorage()), .init(listing: row))
        XCTAssertEqual(result.error, "missing-custom-instructions")
    }

    func test_bsv21CancelOmitsFeeWithoutBothAmountAndAddress() async throws {
        let source = try listing(fields: ["id": tokenId, "amt": "5"])
        for (fee, address) in [(0, ActionVectors.templateAddress), (42, "")] {
            let overlay = Bsv21CreateOverlay(details: .init(
                isActive: true, feeAddress: address, feePerOutput: UInt64(fee), decimals: 0
            ))
            let context = try bsv21CreateContext(storage: Bsv21CreateStorage(), bsv21: overlay)
            let built = try await Tokens.buildCancel(context, .init(listing: source.output))
            XCTAssertEqual(built.prepared.outputs.count, 1)
        }
    }

    func test_bsv21CancelAcceptsMissingFeeFieldsAndSendStillRejectsThem() async throws {
        for status in [
            #"{"is_active":true}"#,
            #"{"is_active":true,"fee_per_output":42}"#,
            #"{"is_active":true,"fee_address":"\#(ActionVectors.templateAddress)"}"#,
        ] {
            let (context, _) = try overlayContext(status)
            let listing = try listing(fields: ["id": tokenId, "amt": "5"])
            let built = try await Tokens.buildCancel(context, .init(listing: listing.output))
            XCTAssertEqual(built.prepared.outputs.map(\.outputDescription), ["Cancelled token listing"])
            await assertSendRejectsOverlayDetails(context)
        }
    }

    func test_bsv21CancelTreatsMissingActiveFlagAsInactiveAndSendStillRejectsIt() async throws {
        let (context, storage) = try overlayContext(
            #"{"fee_address":"\#(ActionVectors.templateAddress)","fee_per_output":42}"#
        )
        let listing = try listing(fields: ["id": tokenId, "amt": "5"])
        let result = await Tokens.cancelListing(context, .init(listing: listing.output))
        XCTAssertEqual(result.error, "token-not-active")
        await assertSendRejectsOverlayDetails(context)
        let methods = await storage.methods
        XCTAssertTrue(methods.isEmpty)
    }

    func test_bsv21CancelDoesNotRequireValidDecimals() async throws {
        let (context, _) = try overlayContext(
            #"{"is_active":true,"fee_address":"\#(ActionVectors.templateAddress)","fee_per_output":42}"#,
            tokenFields: #","dec":"two""#
        )
        let listing = try listing(fields: ["id": tokenId, "amt": "5"])
        let built = try await Tokens.buildCancel(context, .init(listing: listing.output))
        XCTAssertEqual(built.prepared.outputs.map(\.satoshis), [1, 42])
        await assertSendRejectsOverlayDetails(context)
    }

    private func overlayContext(
        _ status: String,
        tokenFields: String = ""
    ) throws -> (OneSatContext, Bsv21CreateStorage) {
        let transport = ListingCancelHTTP(
            body: Array(#"{"tokenId":"\#(tokenId)","token":{"id":"\#(tokenId)"\#(tokenFields)},"status":\#(status)}"#.utf8)
        )
        let storage = Bsv21CreateStorage()
        let overlay = Bsv21CreateOverlay(client: Bsv21Client(transport: transport))
        return (try bsv21CreateContext(storage: storage, bsv21: overlay), storage)
    }

    private func assertSendRejectsOverlayDetails(_ context: OneSatContext) async {
        let result = await Tokens.send(
            context, .init(tokenId: tokenId, recipients: [
                .init(amount: 1, destination: .address(ActionVectors.templateAddress)),
            ])
        )
        XCTAssertEqual(result.error, "token-not-found")
    }

    func test_tokenCancelRefusesNonTokens() async throws {
        let source = try listing(tags: ["type:image/png", "id:listing_0"], fields: ["tick": "TEST", "amt": "5"])
        let result = await Tokens.cancelListing(
            try listContext(storage: Bsv21CreateStorage()), .init(listing: source.output)
        )
        XCTAssertEqual(result.error, "not-a-token-listing")
        XCTAssertEqual(result.error.flatMap(OneSatActionError.init(wireMessage:)), .notATokenListing)
    }

    func test_tokenReturnRejectsInvalidIdentifiersBeforeFunding() async throws {
        let storage = Bsv21CreateStorage()
        let context = try listContext(storage: storage)
        let txid = String(repeating: "a", count: 64)
        for id in ["\(txid)_", "\(txid)_١"] {
            let source = try listing(fields: ["id": id, "amt": "5"])
            let result = await Tokens.cancelListing(context, .init(listing: source.output))
            XCTAssertEqual(result.error, "Token ID must be in format: txid_vout")
            XCTAssertEqual(result.error.flatMap(OneSatActionError.init(wireMessage:)), .invalidListedTokenID)
        }
        let source = try listing(tags: [mimeTag], fields: ["tick": String(repeating: "🦊", count: 17), "amt": "5"])
        let result = await Tokens.cancelListing(context, .init(listing: source.output))
        XCTAssertEqual(result.error, "Ticker cannot exceed 32 characters")
        XCTAssertEqual(result.error.flatMap(OneSatActionError.init(wireMessage:)), .listedTokenTickerTooLong)
        let methods = await storage.methods
        XCTAssertTrue(methods.isEmpty)
    }

    private func listing(
        tags: [String] = [], fields: [String: String] = [:], map: [(String, String)] = []
    ) throws -> ListingSource {
        let keyID = "listing-signing-key"
        let address = try Ordinals.cancelAddress(identity: ActionVectors.identity(), outpoint: keyID)
        let script = try Ordinals.listingLockingScript(
            cancelAddress: address.description, payAddress: ActionVectors.payAddress, price: 50_000, map: map
        )
        let instructions = try CustomInstructions(keyID: keyID).encoded(includeSelfCounterparty: true)
        let extras = fields.sorted { $0.key < $1.key }.map { (key, value) in
            ",\(RemittanceJSON.string(key)):\(RemittanceJSON.string(value))"
        }.joined()
        return try ListingSource.make(script: script, customInstructions: instructions.dropLast() + extras + "}", tags: tags)
    }

    private func row(_ instructions: String?, tags: [String] = []) throws -> WalletOutput {
        try WalletOutput(
            satoshis: 1, spendable: true, customInstructions: instructions, tags: tags,
            outpoint: listing().output.outpoint
        )
    }

    private func recipientHex(_ context: OneSatContext, _ source: ListingSource) throws -> String {
        try ActionScript.payToPublicKeyHash(
            Ordinals.cancelAddress(identity: context.identity, outpoint: source.outpoint)
        ).hex
    }

    private func assertTransfer(_ output: TransactionOutput, json: String, recipient: String) throws {
        let inscription = try XCTUnwrap(Inscription.decode(output.lockingScript))
        XCTAssertEqual(inscription.contentType, "application/bsv-20")
        XCTAssertEqual(String(decoding: inscription.content, as: UTF8.self), json)
        XCTAssertTrue(output.lockingScript.hex.hasSuffix(recipient))
    }

    private func assertTokenRequest(_ storage: Bsv21CreateStorage, source: ListingSource) async {
        let description = await storage.createdDescription
        let labels = await storage.createdLabels
        let randomize = await storage.createdRandomizeOutputs
        let inputs = await storage.createdInputs
        XCTAssertEqual(description, "Cancel token listing")
        XCTAssertEqual(labels, [OneSatConstants.inputAssetLabel(basket: OneSatConstants.ordinalsBasket, id: "listing_0")])
        XCTAssertEqual(randomize, false)
        XCTAssertEqual(inputs, [.init(
            outpoint: source.outpoint, inputDescription: "Listed token",
            unlockingScriptLength: OrdLockV2.cancelUnlockLength
        )])
    }
}

private struct ListingCancelHTTP: OneSatHTTPTransport {
    let body: [UInt8]

    func send(
        method: String, url: URL, headers: [String: String], body: [UInt8]?
    ) async throws -> (status: Int, body: [UInt8]) {
        (200, self.body)
    }
}
