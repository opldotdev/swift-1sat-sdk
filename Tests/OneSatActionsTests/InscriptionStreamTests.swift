import XCTest
import BSVCore
import BSVCrypto
import BSVKeys
import BSVScript
import BSVTransaction
import BSVWallet
import ToolboxActions
import ToolboxAuth
import ToolboxStorage
import ToolboxStorageClient
@testable import OneSatActions
@testable import OneSatTemplates

/// OrdFS stream inscriptions (`inscribe` with `stream` or `streamChunkSize`), as
/// `inscriptions/stream.ts` and `inscribeStream` in `@1sat/actions` build them.
final class InscriptionStreamTests: XCTestCase {
    func test_splitStreamChunks() throws {
        XCTAssertEqual(
            try Inscriptions.splitStreamChunks([1, 2, 3, 4, 5], chunkSize: 2).map(Array.init),
            [[1, 2], [3, 4], [5]]
        )
        XCTAssertEqual(try Inscriptions.splitStreamChunks([1, 2], chunkSize: 2).map(Array.init), [[1, 2]])
        XCTAssertEqual(try Inscriptions.splitStreamChunks([], chunkSize: 4).map(Array.init), [[]])
        XCTAssertThrowsError(try Inscriptions.splitStreamChunks([1], chunkSize: 0)) {
            XCTAssertEqual($0 as? OneSatActionError, .invalidStreamChunkSize)
        }
    }

    func test_onlyAnExplicitOptInStreams() {
        let content = [UInt8](repeating: 1, count: 4)
        XCTAssertFalse(Inscriptions.Request(content: content, contentType: "text/plain").wantsStream)
        XCTAssertTrue(Inscriptions.Request(content: content, contentType: "text/plain", stream: true).wantsStream)
        XCTAssertTrue(
            Inscriptions.Request(content: content, contentType: "text/plain", streamChunkSize: 2).wantsStream
        )
    }

    func test_prepareStreamBuildsOriginThenStreamChunks() throws {
        let identity = try ActionVectors.identity()
        let content = Array("Hello, OrdFS stream!".utf8)
        let prepared = try Inscriptions.prepareStream(
            identity: identity,
            Inscriptions.Request(
                content: content,
                contentType: "text/plain; charset=utf-8",
                map: [("name", "hello")],
                signWithBAP: false,
                streamChunkSize: 8
            ),
            keyID: "inscribe-1"
        )
        let sha = Hex.encode(BSVHashing.sha256(content).bytes)
        XCTAssertEqual(prepared.contentHash, sha)
        XCTAssertEqual(prepared.keyID, "inscribe-1")
        XCTAssertEqual(prepared.chunks.count, 3)
        XCTAssertEqual(
            prepared.chunks.map(\.tags),
            [
                ["type:text/plain", "origin", "sha256:\(sha)", "stream-i:0"],
                ["type:ordfs/stream", "sha256:\(sha)", "stream-i:1"],
                ["type:ordfs/stream", "sha256:\(sha)", "stream-i:2"],
            ]
        )

        let recipient = try ResolveDestination.resolve(
            identity: identity,
            destination: nil,
            protocolID: try OneSatConstants.p1satProtocolID,
            keyIDPrefix: "inscribe",
            keyID: "inscribe-1"
        ).lockingScript
        XCTAssertEqual(
            prepared.chunks[0].lockingScript.bytes,
            try Inscriptions.lockingScript(
                content: Array(content[0..<8]),
                contentType: "text/plain; charset=utf-8; stream=ordfs",
                recipient: recipient,
                map: [("name", "hello")]
            ).bytes
        )
        XCTAssertEqual(
            prepared.chunks[2].lockingScript.bytes,
            try Inscriptions.lockingScript(
                content: Array(content[16...]),
                contentType: "ordfs/stream",
                recipient: recipient
            ).bytes
        )
        let instructions = try XCTUnwrap(prepared.customInstructions)
        XCTAssertTrue(instructions.contains("inscribe-1"), instructions)
    }

    func test_prepareStreamGuards() throws {
        let identity = try ActionVectors.identity()
        let content = [UInt8](repeating: 1, count: 4)
        func error(_ request: Inscriptions.Request) -> OneSatActionError? {
            do {
                _ = try Inscriptions.prepareStream(identity: identity, request)
                return nil
            } catch {
                return error as? OneSatActionError
            }
        }
        XCTAssertEqual(
            error(Inscriptions.Request(content: content, contentType: "text/plain", signWithBAP: true, stream: true)),
            .streamingWithSigmaNotSupported
        )
        XCTAssertEqual(
            error(Inscriptions.Request(content: content, contentType: "text/plain", signWithBAP: false, streamChunkSize: 0)),
            .invalidStreamChunkSize
        )
        XCTAssertEqual(
            error(Inscriptions.Request(
                content: content, contentType: "text/plain",
                destination: .address(ActionVectors.templateAddress), signWithBAP: false, stream: true
            )),
            .streamingRequiresDerivedDestination
        )
        XCTAssertEqual(
            error(Inscriptions.Request(
                content: content, contentType: "text/plain",
                destination: .counterparty(.publicKey(try ActionVectors.recipient().publicKey)),
                signWithBAP: false, stream: true
            )),
            .streamingRequiresDerivedDestination
        )
        // As in TS, a stream left to its defaults is unsigned, and empty content is one empty
        // origin chunk.
        XCTAssertNil(error(Inscriptions.Request(content: content, contentType: "text/plain", stream: true)))
        XCTAssertNil(error(Inscriptions.Request(content: [], contentType: "text/plain", stream: true)))
        XCTAssertFalse(Inscriptions.Request(content: content, contentType: "text/plain", stream: true).signWithBAP)
        XCTAssertTrue(Inscriptions.Request(content: content, contentType: "text/plain").signWithBAP)
    }

    func test_streamIsNotBoundByTheSingleTransactionCap() throws {
        // Past the 50 MiB one-transaction cap: only a single-transaction inscribe refuses it.
        let content = [UInt8](repeating: 3, count: OneSatConstants.maxInscriptionBytes + 1)
        let identity = try ActionVectors.identity()
        XCTAssertThrowsError(
            try Inscriptions.prepare(identity: identity, Inscriptions.Request(content: content, contentType: "text/plain"))
        ) {
            XCTAssertEqual($0 as? OneSatActionError, .inscriptionTooLargeWithoutStreaming(bytes: content.count))
        }
        let prepared = try Inscriptions.prepareStream(
            identity: identity,
            Inscriptions.Request(content: content, contentType: "text/plain", signWithBAP: false, stream: true)
        )
        XCTAssertEqual(prepared.chunks.count, 51)
    }

    func test_multiChunkStreamIsANoSendChainSentByItsLastChunk() async throws {
        let identity = try ActionVectors.identity()
        let transport = StreamTransport()
        let ctx = context(identity: identity, transport: transport)
        let content = [UInt8](repeating: 0x41, count: 25)

        let result = await Inscriptions.inscribe(
            ctx,
            Inscriptions.Request(
                content: content,
                contentType: "text/plain",
                signWithBAP: false,
                streamChunkSize: 10
            )
        )
        XCTAssertNil(result.error, result.error ?? "")
        let txids = try XCTUnwrap(result.txids)
        XCTAssertEqual(txids.count, 3)
        XCTAssertEqual(result.txid, txids[0])

        let creates = await transport.creates
        XCTAssertEqual(creates.map(\.description), [
            "Stream origin inscription", "Stream chunk 1/2", "Stream chunk 2/2",
        ])
        // Every chunk is held; the last sends the chain with it.
        XCTAssertEqual(creates.map(\.noSend), [true, true, true])
        XCTAssertEqual(creates[0].inputs, [])
        XCTAssertEqual(creates[1].inputs, ["\(txids[0]).0"])
        XCTAssertEqual(creates[2].inputs, ["\(txids[1]).0"])
        XCTAssertEqual(creates[1].knownTxids, [txids[0]])
        XCTAssertEqual(creates[2].knownTxids, [txids[0], txids[1]])
        XCTAssertEqual(creates[1].trustSelf, "known")
        // No chunk names the chain in its own sendWith: one send-only call sends it after.
        XCTAssertEqual(creates.map(\.sendWith), [[], [], []])
        // Each chunk is funded from the change of the one before, and only change no chunk
        // has spent is offered.
        XCTAssertEqual(creates[1].noSendChange, ["\(txids[0]).1"])
        XCTAssertEqual(creates[2].noSendChange, ["\(txids[1]).1"])
        // A chunk hands storage the transaction it spends in full and nothing older.
        XCTAssertEqual(creates[2].inputBEEFFull, [txids[1]])

        let processes = await transport.processes
        XCTAssertEqual(processes.map(\.isNoSend), [true, true, true])
        XCTAssertEqual(processes.map(\.sendWith), [[], [], []])
        let sends = await transport.sends
        XCTAssertEqual(sends, [txids], "the whole chain, in order, in one send")
        let aborted = await transport.aborted
        XCTAssertEqual(aborted, [])

        // The chunk outputs carry the stream tags, and each chunk input is signed.
        XCTAssertTrue(creates[1].tags.contains("stream-i:1"), "\(creates[1].tags)")
        XCTAssertTrue(creates[1].tags.contains("type:ordfs/stream"), "\(creates[1].tags)")
        let signed = try XCTUnwrap(processes.last?.transaction)
        XCTAssertFalse(signed.inputs[0].unlockingScript.bytes.isEmpty)

        // The result is the BEEF of the whole chain.
        let beef = try BEEF(bytes: try XCTUnwrap(result.tx), limits: WalletBEEFLimits.standard, transactionOrder: .any)
        for txid in txids {
            let id = try TransactionID(displayHex: txid)
            XCTAssertNotNil(try beef.transaction(for: id, limits: WalletTransactionLimits.standard), txid)
        }
    }

    func test_singleChunkStreamIsOneSentTransaction() async throws {
        let identity = try ActionVectors.identity()
        let transport = StreamTransport()
        let ctx = context(identity: identity, transport: transport)

        let result = await Inscriptions.inscribe(
            ctx,
            Inscriptions.Request(content: [1, 2, 3], contentType: "text/plain", signWithBAP: false, stream: true)
        )
        XCTAssertNil(result.error, result.error ?? "")
        XCTAssertEqual(result.txids, [try XCTUnwrap(result.txid)])
        let creates = await transport.creates
        XCTAssertEqual(creates.count, 1)
        XCTAssertNotEqual(creates[0].noSend, true)
        let sha = Hex.encode(BSVHashing.sha256([1, 2, 3]).bytes)
        XCTAssertEqual(
            Array(creates[0].tags.prefix(4)),
            ["type:text/plain", "origin", "sha256:\(sha)", "stream-i:0"]
        )
    }

    func test_aFailedChunkReleasesTheHeldChain() async throws {
        let identity = try ActionVectors.identity()
        let transport = StreamTransport(failCreateAt: 2)
        let ctx = context(identity: identity, transport: transport)

        let result = await Inscriptions.inscribe(
            ctx,
            Inscriptions.Request(
                content: [UInt8](repeating: 7, count: 30),
                contentType: "text/plain",
                signWithBAP: false,
                streamChunkSize: 10
            )
        )
        XCTAssertNotNil(result.error)
        XCTAssertNil(result.txid)
        let txids = try XCTUnwrap(result.txids)
        XCTAssertEqual(txids.count, 2)
        let aborted = await transport.aborted
        XCTAssertEqual(aborted, [txids[1], txids[0]])
    }

    /// The wallet locks mid-chain: the run is cancelled, as `WalletCache` cancels it, and a
    /// request made from a cancelled task never reaches storage. The held parts are still aborted.
    func test_aChainCutOffByTheLockIsStillReleased() async throws {
        let identity = try ActionVectors.identity()
        let transport = StreamTransport(cancelCreateAt: 2)
        let ctx = context(identity: identity, transport: transport)

        let result = await Inscriptions.inscribe(
            ctx,
            Inscriptions.Request(
                content: [UInt8](repeating: 7, count: 30),
                contentType: "text/plain",
                signWithBAP: false,
                streamChunkSize: 10
            )
        )
        XCTAssertNil(result.txid)
        let txids = try XCTUnwrap(result.txids)
        XCTAssertEqual(txids.count, 2)
        let aborted = await transport.aborted
        XCTAssertEqual(aborted, [txids[1], txids[0]])
    }

    /// A 1 MB transaction costs about 105,000 sats at 100 sat/kB: past the context's flat
    /// 100,000 cap, inside the allowance for its size.
    func test_aMegabyteChunkMayPayAMegabytesFee() async throws {
        let identity = try ActionVectors.identity()
        let transport = StreamTransport(fundingSatoshis: 4_900 + 105_000)
        let ctx = context(identity: identity, transport: transport)
        let content = [UInt8](repeating: 0x41, count: 1_200_000)

        let result = await Inscriptions.inscribe(
            ctx,
            Inscriptions.Request(
                content: content,
                contentType: "application/octet-stream",
                signWithBAP: false,
                streamChunkSize: 600_000
            )
        )
        XCTAssertNil(result.error, result.error ?? "")
        XCTAssertEqual(result.txids?.count, 2)
    }

    /// The same fee on a small inscription is still refused before anything is signed.
    func test_aSmallInscriptionStillRefusesALargeFee() async throws {
        let identity = try ActionVectors.identity()
        let transport = StreamTransport(fundingSatoshis: 4_900 + 105_000)
        let ctx = context(identity: identity, transport: transport)

        let result = await Inscriptions.inscribe(
            ctx,
            Inscriptions.Request(
                content: [UInt8](repeating: 0x41, count: 25),
                contentType: "text/plain",
                signWithBAP: false,
                streamChunkSize: 10
            )
        )
        let error = try XCTUnwrap(result.error)
        XCTAssertTrue(error.contains("100000"), error)
        let processes = await transport.processes
        XCTAssertTrue(processes.isEmpty, "nothing was signed")
    }

    /// A chain storage fails to send is reported as a broadcast failure and not aborted: a
    /// held chain can be sent again, and part of it may be out.
    func test_aChainStorageFailsToSendIsReportedNotAborted() async throws {
        let identity = try ActionVectors.identity()
        let transport = StreamTransport(sendStatus: "failed")
        let ctx = context(identity: identity, transport: transport)

        let result = await Inscriptions.inscribe(
            ctx,
            Inscriptions.Request(
                content: [UInt8](repeating: 0x41, count: 25),
                contentType: "text/plain",
                signWithBAP: false,
                streamChunkSize: 10
            )
        )
        XCTAssertEqual(result.error, "broadcast-failed")
        XCTAssertEqual(result.txids?.count, 3)
        let aborted = await transport.aborted
        XCTAssertEqual(aborted, [])
    }

    func test_feeAllowanceFollowsTheLargestTransaction() {
        XCTAssertEqual(Inscriptions.feeAllowance(contentBytes: 0), 10_000)
        XCTAssertEqual(Inscriptions.feeAllowance(contentBytes: 1_048_576), 219_715)
        let identity = try! ActionVectors.identity()
        let ctx = context(identity: identity, transport: StreamTransport())
        XCTAssertEqual(ctx.allowingFee(50_000).maximumFee, 100_000, "never lowered")
        XCTAssertEqual(ctx.allowingFee(219_715).maximumFee, 219_715)
    }

    private func context(identity: PrivateKey, transport: StreamTransport) -> OneSatContext {
        OneSatContext(
            identity: identity,
            storage: StorageClient(
                endpoint: URL(string: "https://example.invalid")!,
                transport: transport
            ),
            auth: AuthID(identityKey: Hex.encode(identity.publicKey.compressedBytes))
        )
    }
}

private struct StreamCreate: Sendable {
    let description: String
    let noSend: Bool?
    let trustSelf: String?
    let inputs: [String]
    let tags: [String]
    let knownTxids: [String]
    let sendWith: [String]
    let noSendChange: [String]
    /// The transactions the caller's `inputBEEF` carries in full, by txid.
    let inputBEEFFull: [String]
}

private struct StreamProcess {
    let isNoSend: Bool
    let sendWith: [String]
    let transaction: Transaction
}

/// A storage that funds each action from one source or from the `noSendChange` it is offered,
/// adds a change output at vout 1, and trims `knownTxids` from the BEEF it hands back, as
/// wallet-toolbox `trimInputBeef` does.
private actor StreamTransport: AuthenticatedTransport {
    private(set) var creates: [StreamCreate] = []
    private(set) var processes: [StreamProcess] = []
    private(set) var aborted: [String] = []
    /// The chains a send-only processAction (`isNewTx` false) was asked to send.
    private(set) var sends: [[String]] = []
    private var nextReference = 0
    private let failCreateAt: Int?
    /// The createAction that finds the run cancelled, as a wallet lock leaves it.
    private let cancelCreateAt: Int?
    /// What each funding input holds. The change is 4,900, so the fee is this less about 4,900.
    private let fundingSatoshis: Int

    /// What a send-only processAction answers for each txid.
    private let sendStatus: String

    init(failCreateAt: Int? = nil, cancelCreateAt: Int? = nil, fundingSatoshis: Int = 5_000, sendStatus: String = "unproven") {
        self.failCreateAt = failCreateAt
        self.cancelCreateAt = cancelCreateAt
        self.fundingSatoshis = fundingSatoshis
        self.sendStatus = sendStatus
    }

    func send(
        method: String,
        path: String,
        query: String?,
        headers: [String: String],
        body: [UInt8]?
    ) async throws -> AuthenticatedResponse {
        if let reply = ActiveStorageFixture.reply(to: body) { return reply }
        let object = try JSONSerialization.jsonObject(with: Data(body ?? [])) as? [String: Any]
        let id = object?["id"] as Any
        let args = (object?["params"] as? [Any])?[1] as? [String: Any] ?? [:]
        switch object?["method"] as? String ?? "" {
        case "createAction":
            if creates.count == cancelCreateAt {
                creates.append(try Self.capture(args))
                withUnsafeCurrentTask { $0?.cancel() }
                throw CancellationError()
            }
            if creates.count == failCreateAt {
                creates.append(try Self.capture(args))
                return try envelope(id: id, error: "storage refused the action")
            }
            creates.append(try Self.capture(args))
            return try envelope(id: id, result: try createActionResult(args))
        case "processAction":
            let sendWith = args["sendWith"] as? [String] ?? []
            if args["isNewTx"] as? Bool == false {
                sends.append(sendWith)
                return try envelope(id: id, result: ["sendWithResults": sendWith.map { ["txid": $0, "status": sendStatus] }])
            }
            let raw = try Self.bytes(args["rawTx"])
            processes.append(StreamProcess(
                isNoSend: args["isNoSend"] as? Bool ?? false,
                sendWith: args["sendWith"] as? [String] ?? [],
                transaction: try Transaction(bytes: raw, limits: WalletTransactionLimits.standard)
            ))
            let txid = args["txid"] as? String ?? ""
            let rows = sendWith.isEmpty ? [] : (sendWith + [txid]).map { ["txid": $0, "status": "unproven"] }
            return try envelope(id: id, result: ["sendWithResults": rows])
        case "abortAction":
            // A request from a cancelled task never leaves the device.
            try Task.checkCancellation()
            aborted.append(args["reference"] as? String ?? "")
            return try envelope(id: id, result: ["aborted": true])
        default:
            throw AuthTransportError.notImplemented("offline")
        }
    }

    private static func bytes(_ value: Any?) throws -> [UInt8] {
        if let text = value as? String, let data = Data(base64Encoded: text) { return Array(data) }
        if let array = value as? [Any] {
            return array.compactMap { ($0 as? NSNumber).map { UInt8(truncating: $0) } }
        }
        return []
    }

    private static func capture(_ args: [String: Any]) throws -> StreamCreate {
        let options = args["options"] as? [String: Any] ?? [:]
        var full: [String] = []
        let beefBytes = try bytes(args["inputBEEF"])
        if !beefBytes.isEmpty {
            let beef = try BEEF(bytes: beefBytes, limits: WalletBEEFLimits.standard, transactionOrder: .any)
            for entry in beef.transactions {
                if let transaction = entry.transaction {
                    let txid = try transaction.transactionID(limits: WalletTransactionLimits.standard).displayHex
                    // The funding source of the origin is not part of the chain.
                    if !transaction.inputs.isEmpty { full.append(txid) }
                }
            }
        }
        return StreamCreate(
            description: args["description"] as? String ?? "",
            noSend: options["noSend"] as? Bool,
            trustSelf: options["trustSelf"] as? String,
            inputs: (args["inputs"] as? [[String: Any]] ?? []).compactMap { storageOutpoint($0["outpoint"]) },
            tags: ((args["outputs"] as? [[String: Any]])?.first?["tags"] as? [String]) ?? [],
            knownTxids: options["knownTxids"] as? [String] ?? [],
            sendWith: options["sendWith"] as? [String] ?? [],
            noSendChange: (options["noSendChange"] as? [Any] ?? []).compactMap(storageOutpoint),
            inputBEEFFull: full
        )
    }

    private func createActionResult(_ args: [String: Any]) throws -> [String: Any] {
        let options = args["options"] as? [String: Any] ?? [:]
        let requested = args["outputs"] as? [[String: Any]] ?? []
        var outputs: [[String: Any]] = requested.enumerated().map { index, output in
            [
                "lockingScript": output["lockingScript"] as? String ?? "",
                "satoshis": output["satoshis"] as Any,
                "vout": index,
                "providedBy": "you",
            ]
        }
        outputs.append([
            "lockingScript": "51",
            "satoshis": 4_900,
            "vout": requested.count,
            "providedBy": "storage",
            "purpose": "change",
            "derivationSuffix": "c3VmZml4",
        ])

        var inputs: [[String: Any]] = (args["inputs"] as? [[String: Any]] ?? []).compactMap { input in
            guard let outpoint = storageOutpoint(input["outpoint"]) else { return nil }
            let parts = outpoint.split(separator: ".")
            return [
                "sourceTxid": String(parts[0]),
                "sourceVout": Int(parts[1]) ?? 0,
                "sourceSatoshis": 1,
                "sourceLockingScript": "51",
                "unlockingScriptLength": 108,
            ]
        }
        var beef = try Self.bytes(args["inputBEEF"])
        if let change = (options["noSendChange"] as? [Any])?.compactMap(storageOutpoint).first {
            let parts = change.split(separator: ".")
            inputs.append([
                "sourceTxid": String(parts[0]),
                "sourceVout": Int(parts[1]) ?? 0,
                "sourceSatoshis": fundingSatoshis,
                "sourceLockingScript": "51",
                "unlockingScriptLength": 108,
            ])
        } else {
            let source = Transaction(
                version: 1,
                inputs: [],
                outputs: [TransactionOutput(satoshis: UInt64(fundingSatoshis), lockingScript: try Script(bytes: [0x51], maximumByteCount: 10))],
                lockTime: 0
            )
            let graph = try BEEF(merklePaths: [], transactions: [.raw(source)], limits: WalletBEEFLimits.standard)
            beef = try graph.serialized(limits: WalletBEEFLimits.standard)
            inputs.append([
                "sourceTxid": try source.transactionID(limits: WalletTransactionLimits.standard).displayHex,
                "sourceVout": 0,
                "sourceSatoshis": fundingSatoshis,
                "sourceLockingScript": "51",
                "unlockingScriptLength": 108,
            ])
        }

        let known = Set(options["knownTxids"] as? [String] ?? [])
        var result: [String: Any] = [
            "reference": "ref-\(nextReference)",
            "version": 1,
            "lockTime": 0,
            "inputs": inputs,
            "outputs": outputs,
            "derivationPrefix": "cHJlZml4",
            "inputBeef": try Self.trimmed(beef, known: known).map(Int.init),
        ]
        nextReference += 1
        if beef.isEmpty { result["inputBeef"] = nil }
        return result
    }

    /// `trimInputBeef`: every known txid as a transaction-ID-only record.
    private static func trimmed(_ bytes: [UInt8], known: Set<String>) throws -> [UInt8] {
        guard !bytes.isEmpty else { return [] }
        let beef = try BEEF(bytes: bytes, limits: WalletBEEFLimits.standard, transactionOrder: .any)
        let entries = try beef.transactions.map { entry -> BEEFTransaction in
            guard let transaction = entry.transaction else { return entry }
            let id = try transaction.transactionID(limits: WalletTransactionLimits.standard)
            return known.contains(id.displayHex) ? .transactionID(id) : entry
        }
        return try BEEF(
            version: .v2, merklePaths: [], transactions: entries, limits: WalletBEEFLimits.standard
        ).serialized(limits: WalletBEEFLimits.standard)
    }

    private func envelope(id: Any, result: [String: Any]) throws -> AuthenticatedResponse {
        let data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "result": result])
        return AuthenticatedResponse(statusCode: 200, headers: [:], body: Array(data))
    }

    private func envelope(id: Any, error message: String) throws -> AuthenticatedResponse {
        let data = try JSONSerialization.data(withJSONObject: [
            "jsonrpc": "2.0", "id": id, "error": ["code": -32000, "message": message],
        ])
        return AuthenticatedResponse(statusCode: 200, headers: [:], body: Array(data))
    }
}
