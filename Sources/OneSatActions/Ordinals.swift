import BSVCore
import BSVKeys
import BSVScript
import BSVTransaction
import BSVWallet
import OneSatTemplates
import ToolboxActions

/// Ordinals transfer, OrdLock listing, cancel, purchase, and wallet listing.
///
/// Semantics from `packages/actions/src/ordinals/index.ts`. Listing create, buy and cancel are
/// OrdLock v2 only. b-open-io/1sat-sdk 8fb809d5 removed v1 detection and the v1 sweep cancel
/// after the v1 listings were cancelled; TS buy/cancel keep a vestigial v1 fallback that Swift
/// drops on purpose. List, cancel and purchase submit to the market overlay when
/// `OneSatContext.market` is set (see ``OverlaySubmit``).
public enum Ordinals {
    public struct TransferItem: Sendable {
        public let ordinal: WalletOutput
        public let counterparty: PublicKey?
        public let address: String?
        /// TS `counterparty: 'self'` with `forSelf: true`, keyID = source outpoint.
        public let toSelf: Bool
        public let map: [(String, String)]
        public let extraTags: [String]
        /// Optional new inscription payload. Same coin, same origin, new content.
        public let inscription: InscriptionPayload?
        /// Sign a new inscription envelope with the current BAP identity.
        public let signWithBAP: Bool
        /// Internal family override used by OpNS; normal ordinals always use `1sat`.
        public let basket: String?

        public init(
            ordinal: WalletOutput,
            counterparty: PublicKey? = nil,
            address: String? = nil,
            toSelf: Bool = false,
            map: [(String, String)] = [],
            extraTags: [String] = [],
            inscription: InscriptionPayload? = nil,
            signWithBAP: Bool = false,
            basket: String? = nil
        ) {
            self.ordinal = ordinal
            self.counterparty = counterparty
            self.address = address
            self.toSelf = toSelf
            self.map = map
            self.extraTags = extraTags
            self.inscription = inscription
            self.signWithBAP = signWithBAP
            self.basket = basket
        }
    }

    public struct InscriptionPayload: Sendable {
        public let content: [UInt8]
        public let contentType: String

        public init(content: [UInt8], contentType: String) {
            self.content = content
            self.contentType = contentType
        }
    }

    public struct TransferRequest: Sendable {
        public let transfers: [TransferItem]
        public let inputBEEF: [UInt8]?

        public init(transfers: [TransferItem], inputBEEF: [UInt8]? = nil) {
            self.transfers = transfers
            self.inputBEEF = inputBEEF
        }
    }

    /// `SellOrdinalRequest`: list `ordinal` for `price` satoshis on the OrdLock v2 orderbook.
    public struct ListRequest: Sendable {
        public let ordinal: WalletOutput
        public let inputBEEF: [UInt8]?
        public let price: UInt64
        /// Where the buyer's payment goes. Nil is TS `defaultPayAddress`: P1SAT keyID `1sat 0`,
        /// self, the wallet's first deposit address (``Ordinals/defaultPayAddress(identity:network:)``).
        public let payAddress: String?
        /// MAP metadata appended after the OrdLock, in field order (`map` in TS).
        public let map: [(String, String)]

        public init(
            ordinal: WalletOutput,
            price: UInt64,
            payAddress: String? = nil,
            map: [(String, String)] = [],
            inputBEEF: [UInt8]? = nil
        ) {
            self.ordinal = ordinal
            self.price = price
            self.payAddress = payAddress
            self.map = map
            self.inputBEEF = inputBEEF
        }
    }

    public struct CancelRequest: Sendable {
        public let listing: WalletOutput
        public let inputBEEF: [UInt8]?

        public init(listing: WalletOutput, inputBEEF: [UInt8]? = nil) {
            self.listing = listing
            self.inputBEEF = inputBEEF
        }
    }

    public struct PurchaseRequest: Sendable {
        public let outpoint: Outpoint
        public let marketplaceAddress: String?
        public let marketplaceRate: Double?
        public let contentType: String?
        public let origin: String?
        public let name: String?

        public init(
            outpoint: Outpoint,
            marketplaceAddress: String? = nil,
            marketplaceRate: Double? = nil,
            contentType: String? = nil,
            origin: String? = nil,
            name: String? = nil
        ) {
            self.outpoint = outpoint
            self.marketplaceAddress = marketplaceAddress
            self.marketplaceRate = marketplaceRate
            self.contentType = contentType
            self.origin = origin
            self.name = name
        }
    }

    public struct PreparedAction: Sendable {
        public let description: String
        public let inputs: [WalletCreateActionInput]
        public let outputs: [WalletCreateActionOutput]
        public let labels: [String]
        public let signers: [P2PKHSigner]
    }

    public struct P2PKHSigner: Sendable {
        public let outpoint: Outpoint
        public let protocolID: WalletProtocolID
        public let keyID: String
        public let counterparty: WalletCounterparty
    }

    /// 1-sat P2PKH, optional MAP suffix. `ordinals/index.ts` `buildTransferOrdinals`.
    public static func transferLockingScript(
        address: String,
        map: [(String, String)] = []
    ) throws -> Script {
        try MapSuffix.appending(map, to: ActionScript.payToPublicKeyHash(address))
    }

    public static func recipientAddress(
        identity: PrivateKey,
        outpoint: String,
        counterparty: PublicKey,
        network: BitcoinNetwork = .mainnet
    ) throws -> Address {
        try P1SATKey.address(
            identity: identity,
            keyID: outpoint,
            counterparty: .publicKey(counterparty),
            forSelf: false,
            network: network
        )
    }

    public static func cancelAddress(
        identity: PrivateKey,
        outpoint: String,
        network: BitcoinNetwork = .mainnet
    ) throws -> Address {
        try P1SATKey.address(
            identity: identity,
            keyID: outpoint,
            counterparty: .self,
            forSelf: true,
            network: network
        )
    }

    /// `defaultPayAddress`: P1SAT keyID `1sat 0`, counterparty self, `forSelf`. The same key as
    /// `DepositAddresses.address(index: 0)`, so a sale pays the wallet's first deposit address.
    public static func defaultPayAddress(
        identity: PrivateKey,
        network: BitcoinNetwork = .mainnet
    ) throws -> Address {
        try P1SATKey.address(
            identity: identity,
            keyID: defaultPayKeyID,
            counterparty: .self,
            forSelf: true,
            network: network
        )
    }

    /// The keyID of ``defaultPayAddress(identity:network:)``.
    public static let defaultPayKeyID = "1sat 0"

    /// `buildOrdLockScript` plus the MAP suffix `buildListOrdinal` appends: OrdLock v2 locked to
    /// `cancelAddress`, demanding `price` satoshis to `payAddress`. OP_RETURN ends the contract
    /// before the MAP data, so the spend paths ignore it.
    public static func listingLockingScript(
        cancelAddress: String,
        payAddress: String,
        price: UInt64,
        map: [(String, String)] = []
    ) throws -> Script {
        try MapSuffix.appending(
            map,
            to: OrdLockV2.lock(cancelAddress: cancelAddress, payAddress: payAddress, price: price)
        )
    }

    public static func resolveOrdinalTags(
        outpoint: String,
        tags: [String]?,
        contentType: String? = nil,
        origin: String? = nil,
        name: String? = nil
    ) -> (tags: [String], basket: String, name: String?) {
        let resolvedContentType = tagContentType(tags, contentType: contentType)
        let resolvedOrigin = origin ?? tagOrigin(outpoint: outpoint, tags: tags)
        var resolvedName = name
        if resolvedName == nil, let tag = tags?.first(where: { $0.hasPrefix("name:") }) {
            resolvedName = String(tag.dropFirst(5))
        }
        var next: [String] = resolvedContentType.map { ["type:\($0)"] } ?? []
        if let resolvedOrigin {
            next.append("origin:\(Bsv21Remittance.formatOrdinalOutpoint(resolvedOrigin))")
        }
        let basket = resolvedContentType == "application/op-ns"
            ? OneSatConstants.opnsBasket
            : OneSatConstants.ordinalsBasket
        return (next, basket, OrdinalRemittance.displayName(resolvedName))
    }

    /// The content type `resolveOrdinalTags` settles on. It starts from `contentType` when given;
    /// a `type:` tag then takes over only when there is no value yet or the value is a bare
    /// category (`image`) and the tag has a subtype (`image/png`), so otherwise the first value
    /// stands. `;` parameters are dropped. Nil when there is none.
    ///
    /// The tag loop of TS `resolveOrdinalTags` (`packages/actions/src/ordinals/index.ts`), before
    /// its ORDFS lookup.
    public static func tagContentType(_ tags: [String]?, contentType: String? = nil) -> String? {
        var resolved = contentType.map(baseContentType).flatMap { $0.isEmpty ? nil : $0 }
        for tag in tags ?? [] where tag.hasPrefix("type:") {
            let value = baseContentType(String(tag.dropFirst(5)))
            if !value.isEmpty, resolved == nil || (resolved?.contains("/") == false && value.contains("/")) {
                resolved = value
            }
        }
        return resolved
    }

    /// The origin an output's tags name: a bare `origin` tag means `outpoint` itself and
    /// `origin:<outpoint>` names another; the first such tag wins. Nil when there is neither.
    ///
    /// The value comes back as written, not in `txid_vout` form: `resolveOrdinalTags` formats it
    /// only when it writes the `origin:` tag. The tag loop of TS `resolveOrdinalTags`, before its
    /// ORDFS lookup.
    public static func tagOrigin(outpoint: String, tags: [String]?) -> String? {
        for tag in tags ?? [] {
            if tag == "origin" { return outpoint }
            if tag.hasPrefix("origin:") { return String(tag.dropFirst(7)) }
        }
        return nil
    }

    /// A MIME type without its `;` parameters, trimmed.
    private static func baseContentType(_ value: String) -> String {
        String(value.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false)[0])
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `ordinalSeedTags` from `packages/actions/src/utils/ordinalSeedTags.ts`.
    public static func seedTags(source: WalletOutput) -> [String] {
        var out: [String] = []
        for tag in source.tags ?? [] {
            if tag == "origin" {
                let promoted = "origin:\(Bsv21Remittance.formatOrdinalOutpoint(source.outpoint.description))"
                if !out.contains(promoted) { out.append(promoted) }
                continue
            }
            if tag.hasPrefix("origin:") {
                let normalized = "origin:\(Bsv21Remittance.formatOrdinalOutpoint(String(tag.dropFirst(7))))"
                if !out.contains(normalized) { out.append(normalized) }
                continue
            }
            if tag.hasPrefix("content:") {
                let normalized = "content:\(Bsv21Remittance.formatOrdinalOutpoint(String(tag.dropFirst(8))))"
                if !out.contains(normalized) { out.append(normalized) }
                continue
            }
            if tag.hasPrefix("collection:") {
                let normalized = "collection:\(Bsv21Remittance.formatOrdinalOutpoint(String(tag.dropFirst(11))))"
                if !out.contains(normalized) { out.append(normalized) }
                continue
            }
            if tag.hasPrefix("type:") || tag.hasPrefix("app:") || tag.hasPrefix("creator:") {
                if !out.contains(tag) { out.append(tag) }
            }
        }
        let types = out.filter { $0.hasPrefix("type:") }
        if types.count > 1 {
            let full = types.filter { $0.contains("/") }
            if !full.isEmpty {
                return out.filter { !$0.hasPrefix("type:") || full.contains($0) }
            }
        }
        return out
    }

    public static func buildTransfer(
        _ ctx: OneSatContext,
        _ request: TransferRequest
    ) throws -> PreparedAction {
        guard !request.transfers.isEmpty else { throw OneSatActionError.noTransfers }

        var inputs: [WalletCreateActionInput] = []
        var outputs: [WalletCreateActionOutput] = []
        var labels: [String] = []
        var signers: [P2PKHSigner] = []

        for item in request.transfers {
            if !item.toSelf, item.counterparty == nil, item.address == nil {
                throw OneSatActionError.mustProvideCounterpartyOrAddress
            }
            if item.signWithBAP, item.inscription == nil {
                throw OneSatActionError.signWithBapRequiresInscription
            }
            let outpoint = item.ordinal.outpoint.description
            if let sourceType = item.ordinal.tags?.first(where: { $0.hasPrefix("type:") })?
                .dropFirst(5),
                sourceType == "application/bsv-20"
            {
                throw OneSatActionError.cannotTransferBsv20(outpoint: outpoint)
            }

            let recipient: String
            if item.toSelf {
                recipient = try P1SATKey.address(
                    identity: ctx.identity,
                    keyID: outpoint,
                    counterparty: .self,
                    forSelf: true,
                    network: ctx.chain.network
                ).description
            } else if let counterparty = item.counterparty {
                recipient = try Self.recipientAddress(
                    identity: ctx.identity,
                    outpoint: outpoint,
                    counterparty: counterparty,
                    network: ctx.chain.network
                ).description
            } else if let address = item.address {
                recipient = address
            } else {
                throw OneSatActionError.mustProvideCounterpartyOrAddress
            }

            var inscriptionContent: [UInt8]?
            var inscriptionType: String?
            if let payload = item.inscription {
                if payload.contentType.isEmpty || payload.contentType.utf8.count > 255 {
                    throw OneSatActionError.inscriptionContentTypeInvalid
                }
                if payload.content.isEmpty {
                    throw OneSatActionError.inscriptionContentEmpty
                }
                if payload.content.count > OneSatConstants.maxInscriptionBytes {
                    throw OneSatActionError.inscriptionTooLarge(bytes: payload.content.count)
                }
                inscriptionContent = payload.content
                inscriptionType = payload.contentType
            }

            // BRC-147 identity is the first envelope. Reinscription changes the
            // current bytes but preserves the source origin and type tags.
            var tags = seedTags(source: item.ordinal)
            tags.append(contentsOf: item.extraTags)
            let basket = item.basket ?? OneSatConstants.ordinalsBasket

            try inputs.append(
                WalletCreateActionInput(
                    outpoint: item.ordinal.outpoint,
                    inputDescription: "Ordinal to transfer",
                    unlockingScriptLength: OneSatConstants.p2pkhUnlockingScriptLength
                )
            )
            if let inputID = OneSatConstants.assetID(in: item.ordinal.tags) {
                labels.append(
                    OneSatConstants.inputAssetLabel(
                        basket: OneSatConstants.ordinalsBasket,
                        id: inputID
                    )
                )
            }

            let recipientScript = try ActionScript.payToPublicKeyHash(recipient)
            var lockingScript: Script
            if let inscriptionContent, let inscriptionType {
                lockingScript = try Inscriptions.lockingScript(
                    content: inscriptionContent,
                    contentType: inscriptionType,
                    recipient: recipientScript,
                    map: item.map
                )
            } else {
                lockingScript = try transferLockingScript(address: recipient, map: item.map)
            }
            if item.signWithBAP {
                lockingScript = try Sigma.appendPlaceholder(to: lockingScript, vin: inputs.count - 1)
            }
            if item.toSelf {
                let sourceName = sourceName(from: item.ordinal)
                try outputs.append(
                    WalletCreateActionOutput(
                        lockingScript: lockingScript.bytes,
                        satoshis: 1,
                        outputDescription: "Ordinal self-transfer",
                        basket: basket,
                        customInstructions: OrdinalRemittance.buildCustomInstructions(
                            protocolID: try OneSatConstants.p1satProtocolID,
                            keyID: outpoint,
                            tags: tags,
                            name: sourceName
                        ),
                        tags: tags
                    )
                )
            } else {
                try outputs.append(
                    WalletCreateActionOutput(
                        lockingScript: lockingScript.bytes,
                        satoshis: 1,
                        outputDescription: item.counterparty == nil
                            ? "Ordinal transfer to external address"
                            : "Ordinal transfer",
                        tags: []
                    )
                )
            }

            guard let instructions = item.ordinal.customInstructions else {
                throw OneSatActionError.missingCustomInstructions
            }
            let parsed = try CustomInstructions.parse(instructions)
            signers.append(
                P2PKHSigner(
                    outpoint: item.ordinal.outpoint,
                    protocolID: parsed.protocolID,
                    keyID: parsed.keyID,
                    counterparty: parsed.counterparty
                )
            )
        }

        let description = request.transfers.count == 1
            ? "Transfer ordinal"
            : "Transfer \(request.transfers.count) ordinals"
        return PreparedAction(
            description: description,
            inputs: inputs,
            outputs: outputs,
            labels: labels,
            signers: signers
        )
    }

    public static func transfer(
        _ ctx: OneSatContext,
        _ request: TransferRequest
    ) async -> ActionResult {
        do {
            let prepared = try buildTransfer(ctx, request)
            var outputs = prepared.outputs
            for (index, item) in request.transfers.enumerated() where item.signWithBAP {
                let placeholder = try Script(
                    bytes: outputs[index].lockingScript,
                    maximumByteCount: ActionScript.maximumByteCount
                )
                let sealed = try await Sigma.sealPlaceholder(
                    ctx,
                    in: placeholder,
                    inputTxid: item.ordinal.outpoint.transactionID.displayHex,
                    inputVout: item.ordinal.outpoint.outputIndex,
                    refVin: index
                )
                let tags = outputs[index].tags.filter { !$0.hasPrefix("creator:") }
                    + ["creator:\(sealed.creator)"]
                var sourceName: String?
                if let instructions = outputs[index].customInstructions {
                    sourceName = (try? CustomInstructions.parse(instructions))?.name
                }
                let customInstructions = item.toSelf
                    ? OrdinalRemittance.buildCustomInstructions(
                        protocolID: try OneSatConstants.p1satProtocolID,
                        keyID: item.ordinal.outpoint.description,
                        tags: tags,
                        name: sourceName
                    )
                    : outputs[index].customInstructions
                outputs[index] = try WalletCreateActionOutput(
                    lockingScript: sealed.script.bytes,
                    satoshis: outputs[index].satoshis,
                    outputDescription: outputs[index].outputDescription,
                    basket: outputs[index].basket,
                    customInstructions: customInstructions,
                    tags: tags
                )
            }
            return try await TrackedAction.execute(
                ctx,
                description: prepared.description,
                inputBEEF: try TrackedAction.parseInputBEEF(request.inputBEEF),
                inputs: prepared.inputs,
                outputs: outputs,
                labels: prepared.labels,
                options: TrackedAction.Options(randomizeOutputs: false)
            ) { transaction in
                try signP2PKHInputs(ctx.identity, transaction, prepared.signers)
            }
        } catch let error as OneSatActionError {
            return ActionResult.failure(error)
        } catch {
            return ActionResult.failure(describing: error)
        }
    }

    /// `buildListOrdinal` (`ordinals/index.ts`): the ordinal in, one 1-sat OrdLock v2 output back
    /// to the ordinals basket. The `price:` tag is read back out of the built script, so it is
    /// the price the chain enforces.
    public static func buildList(
        _ ctx: OneSatContext,
        _ request: ListRequest
    ) throws -> PreparedAction {
        guard request.price > 0 else { throw OneSatActionError.invalidPrice }
        guard let instructions = request.ordinal.customInstructions else {
            throw OneSatActionError.missingCustomInstructions
        }
        let outpoint = request.ordinal.outpoint.description
        let payAddress = try request.payAddress
            ?? defaultPayAddress(identity: ctx.identity, network: ctx.chain.network).description
        let cancel = try cancelAddress(
            identity: ctx.identity,
            outpoint: outpoint,
            network: ctx.chain.network
        )
        let lockingScript = try listingLockingScript(
            cancelAddress: cancel.description,
            payAddress: payAddress,
            price: request.price,
            map: request.map
        )
        guard let decoded = OrdLockV2.decode(lockingScript, network: ctx.chain.network) else {
            throw OneSatActionError.listingScriptInvalid
        }
        let tags = seedTags(source: request.ordinal)
            + [OneSatConstants.ordlockV2Tag, "price:\(decoded.price)"]
        let basket = OneSatConstants.ordinalsBasket
        let labels = OneSatConstants.assetID(in: request.ordinal.tags).map {
            [OneSatConstants.inputAssetLabel(basket: basket, id: $0)]
        } ?? []
        let parsed = try CustomInstructions.parse(instructions)
        let description = "List ordinal for \(request.price) sats"

        return PreparedAction(
            description: description,
            inputs: [
                try WalletCreateActionInput(
                    outpoint: request.ordinal.outpoint,
                    inputDescription: "Ordinal to list",
                    unlockingScriptLength: OneSatConstants.p2pkhUnlockingScriptLength
                ),
            ],
            outputs: [
                try WalletCreateActionOutput(
                    lockingScript: lockingScript.bytes,
                    satoshis: 1,
                    outputDescription: description,
                    basket: basket,
                    customInstructions: OrdinalRemittance.buildCustomInstructions(
                        protocolID: try OneSatConstants.p1satProtocolID,
                        keyID: outpoint,
                        counterparty: "self",
                        tags: tags,
                        name: sourceName(from: request.ordinal)
                    ),
                    tags: tags
                ),
            ],
            labels: labels,
            signers: [
                P2PKHSigner(
                    outpoint: request.ordinal.outpoint,
                    protocolID: parsed.protocolID,
                    keyID: parsed.keyID,
                    counterparty: parsed.counterparty
                ),
            ]
        )
    }

    /// `sellOrdinal`: lists the ordinal, then submits the listing to the market overlay
    /// (`tm_ordlock_v2`) when `ctx.market` is set. The submit is a deliberate addition over TS,
    /// the same pattern as the BSV-21 deploy and mint: the listing is on chain either way, and a
    /// failed submit only sets `submitError`.
    public static func list(
        _ ctx: OneSatContext,
        _ request: ListRequest
    ) async -> ActionResult {
        do {
            let prepared = try buildList(ctx, request)
            let actionID = TrackedAction.randomActionID()
            let result = try await TrackedAction.execute(
                ctx,
                description: prepared.description,
                inputBEEF: try TrackedAction.parseInputBEEF(request.inputBEEF),
                inputs: prepared.inputs,
                outputs: try prepared.outputs.enumerated().map {
                    try listingTracked($0.element, actionID: actionID, index: $0.offset)
                },
                labels: prepared.labels,
                actionID: actionID,
                options: TrackedAction.Options(randomizeOutputs: false)
            ) { transaction in
                try signP2PKHInputs(ctx.identity, transaction, prepared.signers)
            }
            return await OverlaySubmit.market(ctx, result)
        } catch let error as OneSatActionError {
            return ActionResult.failure(error)
        } catch {
            return ActionResult.failure(describing: error)
        }
    }

    /// A listing output's tags as the TS create pipeline (`applyP1SatCreateAction`) leaves them:
    /// the managed `id:<actionId>_<index>` (`stampManagedOutputIds`), then the `price:` read from
    /// the OrdLock (`stampScriptDerivedTags`), which moves it after the id. Stamped here because
    /// `TrackedAction` keeps an output that already carries its own id tag as it is.
    static func listingTracked(
        _ output: WalletCreateActionOutput,
        actionID: String,
        index: Int
    ) throws -> WalletCreateActionOutput {
        guard output.basket != nil,
              let price = output.tags.last(where: { $0.hasPrefix("price:") })
        else { return output }
        let tags = output.tags.filter { !$0.hasPrefix("id:") && !$0.hasPrefix("price:") }
            + [TrackedAction.idTag(actionID, index: index), price]
        return try WalletCreateActionOutput(
            lockingScript: output.lockingScript,
            satoshis: output.satoshis,
            outputDescription: output.outputDescription,
            basket: output.basket,
            customInstructions: output.customInstructions,
            tags: tags
        )
    }

    public static func buildCancel(
        _ ctx: OneSatContext,
        _ request: CancelRequest
    ) throws -> (prepared: PreparedAction, signProtocolID: WalletProtocolID, signKeyID: String, signCounterparty: WalletCounterparty) {
        guard let instructions = request.listing.customInstructions, !instructions.isEmpty else {
            throw OneSatActionError.missingCustomInstructions
        }
        guard !ListingToken.isTokenListing(request.listing) else {
            throw OneSatActionError.cannotCancelTokenListingThroughOrdinalCancel
        }
        let parsed = try CustomInstructions.parse(instructions)
        if let script = request.listing.lockingScript,
           !OrdLockV2.isOrdLockV2(try Script(bytes: script, maximumByteCount: ActionScript.maximumByteCount)) {
            throw OneSatActionError.notAnOrdLockListing
        }
        let outpoint = request.listing.outpoint.description
        let newKeyID = outpoint
        let cancel = try cancelAddress(
            identity: ctx.identity,
            outpoint: newKeyID,
            network: ctx.chain.network
        )
        let tags = seedTags(source: request.listing)
        let sourceName = sourceName(from: request.listing)
        let inputID = OneSatConstants.assetID(in: request.listing.tags)
        let labels = inputID.map {
            [OneSatConstants.inputAssetLabel(basket: OneSatConstants.ordinalsBasket, id: $0)]
        } ?? []

        let prepared = PreparedAction(
            description: "Cancel ordinal listing",
            inputs: [
                try WalletCreateActionInput(
                    outpoint: request.listing.outpoint,
                    inputDescription: "Listed ordinal",
                    unlockingScriptLength: UInt32(OrdLockV2.cancelUnlockLength)
                ),
            ],
            outputs: [
                try WalletCreateActionOutput(
                    lockingScript: try ActionScript.payToPublicKeyHash(cancel).bytes,
                    satoshis: 1,
                    outputDescription: "Cancelled listing",
                    basket: OneSatConstants.ordinalsBasket,
                    customInstructions: OrdinalRemittance.buildCustomInstructions(
                        protocolID: try OneSatConstants.p1satProtocolID,
                        keyID: newKeyID,
                        tags: tags,
                        name: sourceName
                    ),
                    tags: tags
                ),
            ],
            labels: labels,
            signers: []
        )
        return (prepared, parsed.protocolID, parsed.keyID, parsed.counterparty)
    }

    public static func cancelListing(
        _ ctx: OneSatContext,
        _ request: CancelRequest
    ) async -> ActionResult {
        do {
            let built = try buildCancel(ctx, request)
            let result = try await executeCancel(
                ctx, request, prepared: built.prepared, protocolID: built.signProtocolID,
                keyID: built.signKeyID, counterparty: built.signCounterparty
            )
            return await OverlaySubmit.market(ctx, result)
        } catch let error as OneSatActionError {
            return ActionResult.failure(error)
        } catch {
            return ActionResult.failure(describing: error)
        }
    }

    static func executeCancel(
        _ ctx: OneSatContext,
        _ request: CancelRequest,
        prepared: PreparedAction,
        protocolID: WalletProtocolID,
        keyID: String,
        counterparty: WalletCounterparty
    ) async throws -> ActionResult {
        try await TrackedAction.execute(
            ctx,
            description: prepared.description,
            inputBEEF: try TrackedAction.parseInputBEEF(request.inputBEEF),
            inputs: prepared.inputs,
            outputs: prepared.outputs,
            labels: prepared.labels,
            options: TrackedAction.Options(randomizeOutputs: false)
        ) { transaction in
            let index = try inputIndex(request.listing.outpoint, in: transaction)
            return [
                UInt32(index): try UnlockScripts.ordLockV2Cancel(
                    identity: ctx.identity,
                    transaction: transaction,
                    inputIndex: index,
                    protocolID: protocolID,
                    keyID: keyID,
                    counterparty: counterparty
                ),
            ]
        }
    }

    /// The purchase draft: `outputs[0]` is the buyer's 1-sat receive, `outputs[1]`
    /// the seller payout read from the listing, then the optional marketplace fee.
    /// The listing input reserves the exact v2 purchase unlock length.
    /// ``purchase(_:_:)`` hands this to ``OrdLockV2Purchase``, which adds the front
    /// funding and moves the payout to the listing's input index.
    public static func buildPurchase(
        _ ctx: OneSatContext,
        outpoint: Outpoint,
        listingScript: Script,
        listingSatoshis: UInt64,
        marketplaceAddress: String? = nil,
        marketplaceRate: Double? = nil,
        contentType: String? = nil,
        origin: String? = nil,
        name: String? = nil
    ) throws -> PreparedAction {
        guard OrdLockV2.isOrdLockV2(listingScript) else {
            throw OneSatActionError.notAnOrdLockListing
        }
        let outpointText = outpoint.description
        let ourAddress = try cancelAddress(
            identity: ctx.identity,
            outpoint: outpointText,
            network: ctx.chain.network
        )
        let resolved = resolveOrdinalTags(
            outpoint: outpointText,
            tags: nil,
            contentType: contentType,
            origin: origin,
            name: name
        )

        var outputs: [WalletCreateActionOutput] = [
            try WalletCreateActionOutput(
                lockingScript: try ActionScript.payToPublicKeyHash(ourAddress).bytes,
                satoshis: 1,
                outputDescription: "Purchased ordinal",
                basket: resolved.basket,
                customInstructions: OrdinalRemittance.buildCustomInstructions(
                    protocolID: try OneSatConstants.p1satProtocolID,
                    keyID: outpointText,
                    tags: resolved.tags,
                    name: resolved.name
                ),
                tags: resolved.tags
            ),
        ]

        let payout = try OrdLockV2.payoutOutput(listingScript)
        try outputs.append(
            WalletCreateActionOutput(
                lockingScript: payout.script.bytes,
                satoshis: payout.satoshis,
                outputDescription: "Payment to seller",
                tags: []
            )
        )

        if let marketplaceAddress, let marketplaceRate, marketplaceRate > 0 {
            let marketFee = UInt64((Double(payout.satoshis) * marketplaceRate).rounded(.up))
            if marketFee > 0 {
                try outputs.append(
                    WalletCreateActionOutput(
                        lockingScript: try ActionScript.payToPublicKeyHash(marketplaceAddress).bytes,
                        satoshis: marketFee,
                        outputDescription: "Marketplace fee",
                        tags: []
                    )
                )
            }
        }

        _ = listingSatoshis
        return PreparedAction(
            description: "Purchase ordinal for \(payout.satoshis) sats",
            inputs: [
                try WalletCreateActionInput(
                    outpoint: outpoint,
                    inputDescription: "Listed ordinal",
                    unlockingScriptLength: UInt32(try OrdLockV2.estimatePurchaseUnlockLength(listingScript))
                ),
            ],
            outputs: outputs,
            labels: [],
            signers: []
        )
    }

    public static func purchase(
        _ ctx: OneSatContext,
        _ request: PurchaseRequest
    ) async -> ActionResult {
        do {
            guard let listings = ctx.listings else {
                return ActionResult.failure(.servicesRequiredForPurchase)
            }
            let parsed = try await listings.beefGraph(forTxid: request.outpoint.transactionID.displayHex)
            let limits = WalletBEEFLimits.standard.transactionLimits
            guard let listingTx = parsed.transactions.compactMap(\.transaction).first(where: {
                (try? $0.transactionID(limits: limits).displayHex)
                    == request.outpoint.transactionID.displayHex
            }) else {
                return ActionResult.failure(.listingTransactionNotFound)
            }
            let vout = Int(request.outpoint.outputIndex)
            guard listingTx.outputs.indices.contains(vout) else {
                return ActionResult.failure(.listingOutputNotFound)
            }
            let listingOutput = listingTx.outputs[vout]
            let prepared = try buildPurchase(
                ctx,
                outpoint: request.outpoint,
                listingScript: listingOutput.lockingScript,
                listingSatoshis: listingOutput.satoshis,
                marketplaceAddress: request.marketplaceAddress,
                marketplaceRate: request.marketplaceRate,
                contentType: request.contentType,
                origin: request.origin,
                name: request.name
            )
            let result = try await OrdLockV2Purchase.execute(
                ctx,
                description: prepared.description,
                listingOutpoint: request.outpoint,
                listingScript: listingOutput.lockingScript,
                listingInputDescription: "Listed ordinal",
                listingBEEF: parsed,
                receive: prepared.outputs[0],
                extras: Array(prepared.outputs.dropFirst(2)),
                labels: prepared.labels
            )
            return await OverlaySubmit.market(ctx, result)
        } catch let error as OneSatActionError {
            return ActionResult.failure(error)
        } catch {
            return ActionResult.failure(describing: error)
        }
    }

    public static func getOrdinals(
        _ ctx: OneSatContext,
        limit: UInt32 = 100,
        offset: UInt32 = 0
    ) async throws -> [WalletOutput] {
        let result = try await ctx.storage.listOutputs(
            ctx.auth,
            try WalletListOutputsRequest(
                basket: OneSatConstants.ordinalsBasket,
                include: .entireTransactions,
                includeCustomInstructions: true,
                includeTags: true,
                pagination: WalletPagination(limit: limit, offset: offset)
            )
        )
        return result.outputs
    }

    static func sourceName(from output: WalletOutput) -> String? {
        if let displayName = OrdinalRemittance.displayName(
            fromCustomInstructions: output.customInstructions
        ) {
            return displayName
        }
        let legacyName = output.tags?.first(where: { $0.hasPrefix("name:") }).map {
            String($0.dropFirst(5))
        }
        return OrdinalRemittance.displayName(legacyName)
    }

    static func signP2PKHInputs(
        _ identity: PrivateKey,
        _ transaction: Transaction,
        _ signers: [P2PKHSigner]
    ) throws -> [UInt32: Script] {
        var spends: [UInt32: Script] = [:]
        for signer in signers {
            let index = try inputIndex(signer.outpoint, in: transaction)
            spends[UInt32(index)] = try SignOrdinalInput.unlockingScript(
                identity: identity,
                transaction: transaction,
                inputIndex: index,
                protocolID: signer.protocolID,
                keyID: signer.keyID,
                counterparty: signer.counterparty
            )
        }
        return spends
    }

    static func inputIndex(_ outpoint: Outpoint, in transaction: Transaction) throws -> Int {
        guard let index = transaction.inputs.firstIndex(where: {
            $0.previousOutput == outpoint
        }) else {
            throw OneSatActionError.inputNotInTransaction(outpoint: outpoint.description)
        }
        return index
    }
}
