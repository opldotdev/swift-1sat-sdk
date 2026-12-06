import Foundation
import BSVCore
import BSVCrypto
import BSVKeys
import BSVScript
import BSVTransaction
import BSVWallet
import ToolboxActions
import ToolboxStorage
import OneSatSweep

/// OrdFS multi-transaction stream inscriptions: `inscriptions/stream.ts` and `inscribeStream`
/// (`inscriptions/index.ts`).
///
/// The content is cut into chunks. The origin carries the first chunk under
/// `<type>; stream=ordfs`, with the MAP data; each later chunk is an `ordfs/stream`
/// inscription that spends the one before it, so the ordinal moves along the chain and ends
/// on the last chunk. Every chunk is its own transaction, small enough for wallet storage.
extension Inscriptions {
    /// One transaction of a stream: its locking script and the tags its output is filed under.
    public struct PreparedStreamChunk: Sendable {
        public let lockingScript: Script
        public let tags: [String]
    }

    /// A stream ready to inscribe: the chunks in order, the origin first.
    public struct PreparedStream: Sendable {
        public let chunks: [PreparedStreamChunk]
        /// The custom instructions every chunk output carries, built from the origin's
        /// type, `origin` and `sha256:` tags as in TS.
        public let customInstructions: String
        /// The P1SAT key every chunk is locked to, and that signs each chunk's spend of the last.
        public let keyID: String
        /// SHA-256 of the whole content, lowercase hex.
        public let contentHash: String
    }

    /// `splitStreamChunks`: consecutive chunks of at most `chunkSize` bytes. Empty content is
    /// one empty chunk.
    public static func splitStreamChunks(
        _ content: [UInt8],
        chunkSize: Int
    ) throws -> [ArraySlice<UInt8>] {
        guard chunkSize >= 1 else { throw OneSatActionError.invalidStreamChunkSize }
        if content.isEmpty { return [content[...]] }
        return stride(from: 0, to: content.count, by: chunkSize).map {
            content[$0..<min($0 + chunkSize, content.count)]
        }
    }

    /// Builds every chunk of a stream inscription.
    ///
    /// As in TS, a stream needs a chunk size of at least 1, cannot be SIGMA signed,
    /// and is not bound by `maxInscriptionBytes`, since no one transaction carries all of it.
    /// Each chunk spends the one before it with the wallet's key, so the destination must be
    /// one the wallet derives for itself: a bare address or locking script, or another
    /// party's key, cannot carry the chain.
    public static func prepareStream(
        identity: PrivateKey,
        _ request: Request,
        network: BitcoinNetwork = .mainnet,
        keyID: String? = nil
    ) throws -> PreparedStream {
        let chunkSize = request.streamChunkSize ?? OneSatConstants.defaultStreamChunkSize
        guard chunkSize >= 1 else { throw OneSatActionError.invalidStreamChunkSize }
        if request.signWithBAP {
            throw OneSatActionError.streamingWithSigmaNotSupported
        }
        if request.contentType.isEmpty || request.contentType.utf8.count > 255 {
            throw OneSatActionError.inscriptionContentTypeInvalid
        }
        let resolved = try ResolveDestination.resolve(
            identity: identity,
            destination: request.destination,
            protocolID: try OneSatConstants.p1satProtocolID,
            keyIDPrefix: "inscribe",
            keyID: keyID,
            network: network
        )
        guard let derived = resolved.customInstructions, derived.counterparty == .self else {
            throw OneSatActionError.streamingRequiresDerivedDestination
        }

        let typeBase = request.contentType.split(separator: ";", maxSplits: 1)
            .first.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            ?? request.contentType
        let contentHash = Hex.encode(BSVHashing.sha256(request.content).bytes)
        let shaTag = "sha256:\(contentHash)"
        guard let instructions = customInstructions(
            resolved,
            tags: ["type:\(typeBase)", "origin", shaTag],
            map: request.map
        ) else {
            throw OneSatActionError.streamingRequiresDerivedDestination
        }

        let pieces = try splitStreamChunks(request.content, chunkSize: chunkSize)
        var chunks: [PreparedStreamChunk] = []
        chunks.reserveCapacity(pieces.count)
        for (index, piece) in pieces.enumerated() {
            let isOrigin = index == 0
            let script = try lockingScript(
                content: Array(piece),
                contentType: isOrigin
                    ? "\(request.contentType); \(OneSatConstants.ordfsStreamParam)"
                    : OneSatConstants.ordfsStreamContentType,
                recipient: resolved.lockingScript,
                map: isOrigin ? request.map : []
            )
            let lead = isOrigin
                ? ["type:\(typeBase)", "origin"]
                : ["type:\(OneSatConstants.ordfsStreamContentType)"]
            chunks.append(PreparedStreamChunk(
                lockingScript: script,
                tags: lead + [shaTag, "stream-i:\(index)"]
            ))
        }
        return PreparedStream(
            chunks: chunks,
            customInstructions: instructions,
            keyID: derived.keyID,
            contentHash: contentHash
        )
    }

    /// `inscribeStream`: a one-chunk stream is one ordinary transaction. A longer one is a
    /// chain of noSend transactions, each funded from the change of the one before, then sent
    /// whole by one send-only processAction (`sendChain`). TS has the last chunk name the chain
    /// in its own `sendWith`; hosted storage fails that with WERR_INTERNAL.
    ///
    /// The result's `txid` is the origin's and `txids` lists the chain in order. Its `tx` is the
    /// BEEF of the whole chain, as TS returns it.
    ///
    /// Each chunk hands storage only the transaction it spends, as BEEF, with the earlier
    /// chain named in `knownTxids` under `trustSelf: known`, so no request carries more than
    /// two chunks of content.
    ///
    /// When a chunk fails before the chain is sent, the chunks storage holds are aborted, last
    /// first, so their change is not left locked. TS leaves an incomplete chain held. A
    /// rejected broadcast already handed the chain to the network, so nothing is aborted then.
    static func inscribeStream(
        _ ctx: OneSatContext,
        _ request: Request,
        keyID: String?
    ) async -> ActionResult {
        let prepared: PreparedStream
        do {
            prepared = try prepareStream(
                identity: ctx.identity,
                request,
                network: ctx.chain.network,
                keyID: keyID
            )
        } catch let error as OneSatActionError {
            return ActionResult.failure(error)
        } catch {
            return ActionResult.failure(describing: error)
        }
        do {
            return try await sendStream(ctx, prepared)
        } catch let error as OneSatActionError {
            return ActionResult.failure(error)
        } catch {
            return ActionResult.failure(describing: error)
        }
    }

    private static func output(
        _ chunk: PreparedStreamChunk,
        index: Int,
        instructions: String
    ) throws -> WalletCreateActionOutput {
        try WalletCreateActionOutput(
            lockingScript: chunk.lockingScript.bytes,
            satoshis: 1,
            outputDescription: index == 0 ? "Stream origin" : "Stream chunk \(index)",
            basket: OneSatConstants.ordinalsBasket,
            customInstructions: instructions,
            tags: chunk.tags
        )
    }

    private static func sendStream(
        _ ctx: OneSatContext,
        _ prepared: PreparedStream
    ) async throws -> ActionResult {
        let total = prepared.chunks.count
        let origin = try await TrackedAction.execute(
            ctx,
            description: "Stream origin inscription",
            outputs: [try output(prepared.chunks[0], index: 0, instructions: prepared.customInstructions)],
            options: TrackedAction.Options(
                randomizeOutputs: false,
                acceptDelayedBroadcast: total > 1,
                noSend: total > 1
            )
        )
        if origin.error != nil { return origin }
        guard let originTxid = origin.txid else {
            return ActionResult.failure(.streamOriginNoTxid, actionId: origin.actionId)
        }
        if total == 1 {
            return ActionResult(
                txid: originTxid,
                tx: origin.tx,
                actionId: origin.actionId,
                txids: [originTxid]
            )
        }

        var txids = [originTxid]
        var prior = origin
        var priorTxid = originTxid
        // The chain's change outputs no later chunk has spent yet. TS hands every chunk all
        // of them; storage takes a `noSendChange` entry only while it is unspent.
        var change = origin.noSendChange ?? []
        var chain: BEEF?
        let protocolID = try OneSatConstants.p1satProtocolID
        let identity = ctx.identity
        let keyID = prepared.keyID

        func abortHeld() async {
            for txid in txids.reversed() {
                await TrackedAction.abortHeld(ctx, txid: txid)
            }
        }

        do {
            for index in 1..<total {
                let isLast = index == total - 1
                guard let bytes = prior.tx else { throw OneSatActionError.noBeefAvailable }
                let spent = try AtomicBEEF(
                    bytes: bytes, limits: WalletBEEFLimits.standard, transactionOrder: .any
                )
                chain = try chain.map { try $0.merging(spent.beef, limits: WalletBEEFLimits.standard) }
                    ?? spent.beef
                let priorOutpoint = try Outpoint("\(priorTxid).0")
                let result = try await TrackedAction.execute(
                    ctx,
                    description: "Stream chunk \(index)/\(total - 1)",
                    inputBEEF: spent.beef,
                    inputs: [
                        try WalletCreateActionInput(
                            outpoint: priorOutpoint,
                            inputDescription: "Prior stream chunk",
                            unlockingScriptLength: OneSatConstants.p2pkhUnlockingScriptLength
                        ),
                    ],
                    outputs: [try output(prepared.chunks[index], index: index, instructions: prepared.customInstructions)],
                    options: TrackedAction.Options(
                        randomizeOutputs: false,
                        acceptDelayedBroadcast: true,
                        noSend: true,
                        noSendChange: change,
                        knownTxids: txids,
                        trustSelf: .known
                    ),
                    sign: { transaction in
                        guard let inputIndex = transaction.inputs.firstIndex(where: {
                            $0.previousOutput == priorOutpoint
                        }) else {
                            throw OneSatActionError.inputNotInTransaction(outpoint: priorOutpoint.description)
                        }
                        return [
                            UInt32(inputIndex): try SignP2PKH.unlockingScript(
                                identity: identity,
                                transaction: transaction,
                                inputIndex: inputIndex,
                                protocolID: protocolID,
                                keyID: keyID
                            ),
                        ]
                    }
                )
                if let error = result.error {
                    if !error.hasPrefix("broadcast-") { await abortHeld() }
                    return ActionResult(
                        actionId: result.actionId,
                        error: error,
                        diagnostic: result.diagnostic,
                        txids: txids
                    )
                }
                guard let txid = result.txid else {
                    if !isLast { await abortHeld() }
                    return ActionResult(
                        actionId: result.actionId,
                        error: OneSatActionError.streamChunkNoTxid(index: index).wireMessage,
                        txids: txids
                    )
                }
                txids.append(txid)
                prior = result
                priorTxid = txid
                if !isLast {
                    change = try unspentChange(change, after: result) + (result.noSendChange ?? [])
                }
            }
        } catch {
            // Only a step before storage was asked to send the chain throws here.
            await abortHeld()
            throw error
        }

        // Every chunk is held. One send-only call sends the chain, as the 1Color and swap
        // stagings send theirs: hosted storage answers WERR_INTERNAL when the last chunk is a
        // noSend that also names the chain in its own `sendWith`, which TS does.
        if let failure = await sendChain(ctx, txids: txids) {
            return ActionResult(actionId: origin.actionId, error: failure, txids: txids)
        }

        // The chain was sent, so a BEEF that cannot be built only leaves
        // `tx` nil, as a sent action does.
        var tx: [UInt8]?
        do {
            if let bytes = prior.tx {
                let last = try AtomicBEEF(bytes: bytes, limits: WalletBEEFLimits.standard, transactionOrder: .any)
                tx = try (chain.map { try $0.merging(last.beef, limits: WalletBEEFLimits.standard) } ?? last.beef)
                    .serialized(limits: WalletBEEFLimits.standard)
            }
        } catch {
            OneSatLog.error(error, "stream \(originTxid) sent; no BEEF for its result", category: "OneSatActions")
        }
        return ActionResult(txid: originTxid, tx: tx, actionId: origin.actionId, txids: txids)
    }

    /// Sends the held chain `txids` with one send-only processAction. Nil when storage sent it
    /// (`unproven`) or took it for its monitor to send (`sending`); otherwise the error, as
    /// `broadcast-<status>` or the call's own. Nothing is aborted after this call is made: the
    /// chain may already be out, and a held chain can be sent again.
    static func sendChain(_ ctx: OneSatContext, txids: [String]) async -> String? {
        guard let last = txids.last else { return nil }
        do {
            let processed = try await ctx.storage.processAction(ctx.auth, StorageProcessActionRequest(
                reference: last, isNewTx: false, isSendWith: true, rawTX: nil,
                sendWith: txids, isNoSend: false, isDelayed: false
            ))
            if let failed = processed.sendWithResults.first(where: { $0.status != .unproven && $0.status != .sending }) {
                return "broadcast-\(failed.status.rawValue)"
            }
            return nil
        } catch {
            OneSatLog.error(error, "stream \(txids.first ?? "") held; sending its chain failed", category: "OneSatActions")
            return "broadcast-\(OneSatLog.message(error))"
        }
    }

    /// `change` less the outpoints `result`'s transaction spent.
    private static func unspentChange(_ change: [String], after result: ActionResult) throws -> [String] {
        guard let bytes = result.tx, let txid = result.txid else { return change }
        let envelope = try AtomicBEEF(bytes: bytes, limits: WalletBEEFLimits.standard, transactionOrder: .any)
        guard let transaction = try envelope.beef.transaction(
            for: try TransactionID(displayHex: txid),
            limits: WalletTransactionLimits.standard
        ) else { return change }
        let spent = Set(transaction.inputs.map(\.previousOutput.description))
        return change.filter { !spent.contains($0) }
    }
}
