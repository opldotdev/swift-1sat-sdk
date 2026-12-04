import Foundation
import ToolboxServices
import XCTest
@testable import OneSatClient
import OneSatSweep

/// Proves the display client preserves the exact owner-stream metadata emitted by 1sat-stack.
final class OneSatClientTests: XCTestCase {
    private actor URLRecorder {
        private var url: URL?

        func record(_ url: URL) { self.url = url }
        func value() -> URL? { url }
    }

    private struct StubHTTP: HTTPGet {
        let status: Int
        let body: [UInt8]

        func get(_ url: URL) async throws -> (status: Int, body: [UInt8]) {
            (status, body)
        }
    }

    private struct RecordingHTTP: HTTPGet {
        let recorder: URLRecorder
        let body: [UInt8]

        func get(_ url: URL) async throws -> (status: Int, body: [UInt8]) {
            await recorder.record(url)
            return (200, body)
        }
    }

    private let address = "1BvBMSEYstWetqTFn5Au4m4GFg7xJaNVN2"
    private let tokenID = String(repeating: "b", count: 64) + "_0"

    /// One ordinal and two token outputs exercise filtering, metadata, and balance aggregation.
    private var sse: String {
        """
        event: sync
        data: {"phase":"done"}

        event: txo
        data: {"outpoint":"\(String(repeating: "a", count: 64)).1","score":1,"satoshis":1,"events":["1sat","insc","type:image","type:image/png"],"data":{"insc":{"file":{"hash":"AA==","size":1,"type":"image/png"}}}}
        id: 1

        event: txo
        data: {"outpoint":"\(String(repeating: "c", count: 64)).2","score":2,"satoshis":1,"events":["1sat","insc","type:application","type:application/bsv-20","bsv21:\(tokenID)"],"data":{"insc":{"file":{"hash":"AA==","size":1,"type":"application/bsv-20"}},"bsv21":{"id":"\(tokenID)","op":"transfer","amt":"40","sym":"GOLD"}}}
        id: 2

        event: txo
        data: {"outpoint":"\(String(repeating: "d", count: 64)).3","score":3,"satoshis":1,"events":["1sat","insc","type:application","type:application/bsv-20","bsv21:\(tokenID)"],"data":{"insc":{"file":{"hash":"AA==","size":1,"type":"application/bsv-20"}},"bsv21":{"id":"\(tokenID)","op":"transfer","amt":"2"}}}
        id: 3

        event: txo
        data: {"outpoint":"\(String(repeating: "e", count: 64)).4","score":4,"satoshis":1,"events":["1sat","insc","type:application","type:application/bsv-20"],"data":{"insc":{"file":{"hash":"AA==","size":1,"type":"application/bsv-20"},"json":{"p":"bsv-20","op":"transfer","tick":"SHUA","amt":"1000"}},"bsv20":{"tick":"SHUA","op":"transfer","amt":"1000"}}}
        id: 4

        event: done
        data: {}



        """
    }

    /// A retired token (MNEE) is left out of balances, token outputs and the listed outpoints;
    /// the ordinal and the other tokens on the same address still read.
    func test_retiredTokenIsLeftOutOfEveryRead() async throws {
        let retired = RetiredTokens.ids.first!
        let extra = """
        event: txo
        data: {"outpoint":"\(String(repeating: "f", count: 64)).5","score":5,"satoshis":1,"events":["1sat","insc","type:application","type:application/bsv-20","bsv21:\(retired)"],"data":{"insc":{"file":{"hash":"AA==","size":1,"type":"application/bsv-20"}},"bsv21":{"id":"\(retired)","op":"transfer","amt":"500","sym":"MNEE"}}}
        id: 5

        event: txo
        data: {"outpoint":"\(String(repeating: "f", count: 64)).6","score":6,"satoshis":1,"events":["1sat","insc"],"data":{"insc":{"file":{"hash":"AA==","size":1,"type":"application/bsv-20"}},"bsv21":{"id":"\(retired)","op":"transfer","amt":"7","sym":"MNEE"}}}
        id: 6


        """
        let body = sse.replacingOccurrences(of: "event: done", with: extra + "event: done")
        let client = OneSatClient(http: StubHTTP(status: 200, body: Array(body.utf8)))

        let inventory = try await client.tokenInventory(forAddress: address)

        XCTAssertEqual(inventory.balances.map(\.tokenID), [tokenID, "SHUA"])
        XCTAssertFalse(inventory.outputs.contains { $0.tokenID == retired })
        let retiredRefs: Set<OutputRef> = [
            OutputRef(txid: String(repeating: "f", count: 64), vout: 5),
            OutputRef(txid: String(repeating: "f", count: 64), vout: 6),
        ]
        XCTAssertEqual(inventory.retired, retiredRefs)
        XCTAssertTrue(inventory.listed.isDisjoint(with: retiredRefs))
        XCTAssertEqual(inventory.listed.count, 4)
        let ordinals = try await client.ordinals(forAddress: address)
        XCTAssertEqual(ordinals.count, 1)
    }

    func test_ordinalsReturnsOnlyTheNonTokenInscription() async throws {
        let client = OneSatClient(http: StubHTTP(status: 200, body: Array(sse.utf8)))

        let ordinals = try await client.ordinals(forAddress: address)

        XCTAssertEqual(
            ordinals,
            [
                OrdinalOutput(
                    txid: String(repeating: "a", count: 64),
                    vout: 1,
                    satoshis: 1,
                    contentType: "image/png"
                )
            ]
        )
    }

    /// An inscription made in an earlier transaction and moved here has an `origin:` event and
    /// `type:` events but no `insc` event or data (rows from 1sAKwr8y…). It is an ordinal, typed
    /// by its full `type:` event. A BSV-20 inscription beside it stays out of the ordinals, and so
    /// does a plain 1-sat output whose origin is its own outpoint.
    func test_ordinalsIncludeAMovedInscriptionWithOnlyAnOrigin() async throws {
        let moved = String(repeating: "7", count: 64)
        let origin = String(repeating: "2", count: 64)
        let tokenTxid = String(repeating: "4", count: 64)
        // A plain 1-sat P2PKH output split from a larger input: its origin is itself.
        let split = String(repeating: "9", count: 64)
        let body = """
        event: txo
        data: {"outpoint":"\(moved).0","score":1,"satoshis":1,"events":["txid:\(moved)","type:image","type:image/webp","name:Bitcoin Puppets #5983","p2pkh:\(address)","origin:\(origin).0","own:\(address)"]}
        id: 1

        event: txo
        data: {"outpoint":"\(split).0","score":3,"satoshis":1,"events":["txid:\(split)","p2pkh:\(address)","origin:\(split).0","own:\(address)"]}
        id: 3

        event: txo
        data: {"outpoint":"\(tokenTxid).0","score":2,"satoshis":1,"events":["txid:\(tokenTxid)","insc","type:application","type:application/bsv-20","origin:\(tokenTxid).0","own:\(address)"],"data":{"insc":{"file":{"hash":"AA==","size":52,"type":"application/bsv-20"}}}}
        id: 2

        event: done
        data: {}


        """
        let client = OneSatClient(http: StubHTTP(status: 200, body: Array(body.utf8)))

        let ordinals = try await client.ordinals(forAddress: address)

        XCTAssertEqual(ordinals, [OrdinalOutput(txid: moved, vout: 0, satoshis: 1, contentType: "image/webp")])
        // The token read is unchanged: the BSV-20 inscription is still a token output.
        let inventory = try await client.tokenInventory(forAddress: address)
        XCTAssertEqual(inventory.unreadable, [OutputRef(txid: tokenTxid, vout: 0)])
    }

    func test_tokenOutputsKeepsEachUTXOAndItsProtocol() async throws {
        let client = OneSatClient(http: StubHTTP(status: 200, body: Array(sse.utf8)))

        let outputs = try await client.tokenOutputs(forAddress: address)

        XCTAssertEqual(
            outputs,
            [
                TokenOutput(
                    txid: String(repeating: "c", count: 64),
                    vout: 2,
                    tokenID: tokenID,
                    amount: 40,
                    symbol: "GOLD",
                    decimals: 0,
                    kind: .bsv21
                ),
                TokenOutput(
                    txid: String(repeating: "d", count: 64),
                    vout: 3,
                    tokenID: tokenID,
                    amount: 2,
                    symbol: nil,
                    decimals: 0,
                    kind: .bsv21
                ),
                TokenOutput(
                    txid: String(repeating: "e", count: 64),
                    vout: 4,
                    tokenID: "SHUA",
                    amount: 1000,
                    symbol: "SHUA",
                    decimals: 0,
                    kind: .bsv20
                ),
            ]
        )
    }

    func test_tokenBalancesGroupsOutputsAndSumsProtocolAmounts() async throws {
        let client = OneSatClient(http: StubHTTP(status: 200, body: Array(sse.utf8)))

        let balances = try await client.tokenBalances(forAddress: address)

        XCTAssertEqual(
            balances,
            [
                TokenBalance(tokenID: tokenID, amount: 42, symbol: "GOLD", kind: .bsv21),
                TokenBalance(tokenID: "SHUA", amount: 1000, symbol: "SHUA", kind: .bsv20),
            ]
        )
    }

    func test_requestsTheOwnerStreamWithInscriptionAndTokenData() async throws {
        let recorder = URLRecorder()
        let client = OneSatClient(http: RecordingHTTP(recorder: recorder, body: Array(sse.utf8)))

        _ = try await client.ordinals(forAddress: address)

        let recordedURL = await recorder.value()
        let url = try XCTUnwrap(recordedURL)
        XCTAssertEqual(url.path, "/1sat/owner/\(address)/txos")
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(items, [
            URLQueryItem(name: "limit", value: "10000"),
            URLQueryItem(name: "tags", value: "insc,bsv20,bsv21"),
            URLQueryItem(name: "refresh", value: "true"),
        ])
    }

    private actor Bodies {
        private var bodies: [String]
        private(set) var calls = 0
        init(_ bodies: [String]) { self.bodies = bodies }
        func next() -> String { calls += 1; return bodies.removeFirst() }
    }

    private struct SequenceHTTP: HTTPGet {
        let bodies: Bodies
        init(_ bodies: [String]) { self.bodies = Bodies(bodies) }
        var calls: Int { get async { await bodies.calls } }
        func get(_ url: URL) async throws -> (status: Int, body: [UInt8]) {
            (200, Array(await bodies.next().utf8))
        }
    }

    /// A listing cut short on the way is read once more, and the whole one is used.
    func test_aListingCutShortIsReadOnceMore() async throws {
        let cut = sse.components(separatedBy: "event: done")[0]
        let http = SequenceHTTP([cut, sse])
        let inventory = try await OneSatClient(http: http).tokenInventory(forAddress: address)
        let calls = await http.calls
        XCTAssertEqual(calls, 2)
        XCTAssertFalse(inventory.balances.isEmpty)
    }

    /// An answer that stops part-way through a row, or whose last frame is a bare `done` with no
    /// blank line after it, was cut short: it is read once more, not taken as a bad row or as whole.
    func test_aFrameCutPartWayIsACutShortAnswer() async throws {
        let midRow = sse.components(separatedBy: "event: done")[0] + "event: txo\ndata: {\"outpo"
        let bareDone = sse.components(separatedBy: "event: done")[0] + "event: done\ndata: {}"
        for cut in [midRow, bareDone] {
            let http = SequenceHTTP([cut, cut])
            do {
                _ = try await OneSatClient(http: http).tokenInventory(forAddress: address)
                XCTFail("expected a cut-short answer to be refused")
            } catch OneSatClientError.unreadableStream(let problem) {
                XCTAssertEqual(problem.kind, .cutShort)
                XCTAssertEqual(problem.attempts, 2)
            }
        }
    }

    /// The indexer's error event shows its reason, not raw JSON.
    func test_anIndexerErrorShowsItsReason() async throws {
        let errored = "event: error\ndata: {\"phase\":\"refresh\",\"error\":\"sync timed out\",\"owner\":\"x\"}\n\n"
        do {
            _ = try await OneSatClient(http: SequenceHTTP([errored, errored])).ordinals(forAddress: address)
            XCTFail("expected the error to be refused")
        } catch OneSatClientError.unreadableStream(let problem) {
            XCTAssertEqual(problem.kind, .serverError("sync timed out"))
            XCTAssertFalse(problem.message.contains("{"), problem.message)
        }
    }

    private struct DroppingHTTP: HTTPGet {
        let bodies: Bodies
        func get(_ url: URL) async throws -> (status: Int, body: [UInt8]) {
            let next = await bodies.next()
            if next == "drop" { throw URLError(.networkConnectionLost) }
            return (200, Array(next.utf8))
        }
    }

    /// A connection lost part-way through the answer is read once more.
    func test_aDroppedConnectionIsReadOnceMore() async throws {
        let bodies = Bodies(["drop", sse])
        let inventory = try await OneSatClient(http: DroppingHTTP(bodies: bodies)).tokenInventory(forAddress: address)
        XCTAssertFalse(inventory.balances.isEmpty)
        let calls = await bodies.calls
        XCTAssertEqual(calls, 2)
    }

    /// A row that cannot be read will not read better a second time: it fails at once, naming the row.
    func test_anUnreadableRowFailsAtOnceNamingIt() async throws {
        let bad = "event: txo\ndata: {\"outpoint\":\"nope\",\"satoshis\":1}\n\nevent: done\ndata: {}\n\n"
        let http = SequenceHTTP([bad, bad])
        do {
            _ = try await OneSatClient(http: http).ordinals(forAddress: address)
            XCTFail("expected the row to be refused")
        } catch OneSatClientError.unreadableStream(let problem) {
            XCTAssertEqual(problem.kind, .unreadableRow(1))
            let calls = await http.calls
            XCTAssertEqual(calls, 1)
            XCTAssertTrue(problem.message.contains("Row 1"), problem.message)
        }
    }

    /// A truncated listing could let a token pass as an ordinal, so it is refused.
    func test_aListingWithoutDoneOrAtTheRowLimitIsRefused() async throws {
        let noDone = sse.components(separatedBy: "event: done")[0]
        let errored = noDone + "event: error\ndata: boom\n\nevent: done\ndata: {}\n\n"
        for (body, kind) in [(noDone, OneSatStreamProblem.Kind.cutShort), (errored, .serverError("boom"))] {
            let client = OneSatClient(http: StubHTTP(status: 200, body: Array(body.utf8)))
            do {
                _ = try await client.tokenInventory(forAddress: address)
                XCTFail("expected an incomplete listing to be refused")
            } catch let error as OneSatClientError {
                guard case .unreadableStream(let problem) = error else { return XCTFail("\(error)") }
                XCTAssertEqual(problem.kind, kind)
                XCTAssertEqual(problem.attempts, 2, "read once more before giving up")
                XCTAssertEqual(problem.bytes, body.utf8.count)
                XCTAssertTrue(problem.message.contains("/1sat/owner/"), problem.message)
            }
        }
        let rows = (0..<10_000).map {
            "event: txo\ndata: {\"outpoint\":\"\(String(repeating: "a", count: 64)).\($0)\",\"satoshis\":1}\n\n"
        }.joined() + "event: done\ndata: {}\n\n"
        let capped = OneSatClient(http: StubHTTP(status: 200, body: Array(rows.utf8)))
        do {
            _ = try await capped.tokenInventory(forAddress: address)
            XCTFail("expected the row limit to be refused")
        } catch let error as OneSatClientError {
            XCTAssertEqual(error, .outputLimitReached(limit: 10_000))
        }
    }

    /// The inventory lists every outpoint the read returned, token or not.
    func test_theInventoryListsEveryReturnedOutpoint() async throws {
        let client = OneSatClient(http: StubHTTP(status: 200, body: Array(sse.utf8)))
        let inventory = try await client.tokenInventory(forAddress: address)
        XCTAssertEqual(inventory.listed, [
            OutputRef(txid: String(repeating: "a", count: 64), vout: 1),
            OutputRef(txid: String(repeating: "c", count: 64), vout: 2),
            OutputRef(txid: String(repeating: "d", count: 64), vout: 3),
            OutputRef(txid: String(repeating: "e", count: 64), vout: 4),
        ])
    }

    /// G12: one unreadable BSV-21 amount is listed, not thrown; the other outputs still sum.
    func test_unreadableTokenAmountIsListedAndTheRestStillSum() async throws {
        let malformed = sse.replacingOccurrences(of: "\"amt\":\"40\"", with: "\"amt\":\"forty\"")
        let client = OneSatClient(http: StubHTTP(status: 200, body: Array(malformed.utf8)))

        let inventory = try await client.tokenInventory(forAddress: address)
        XCTAssertEqual(inventory.balances, [
            TokenBalance(tokenID: tokenID, amount: 2, symbol: nil, kind: .bsv21),
            TokenBalance(tokenID: "SHUA", amount: 1000, symbol: "SHUA", kind: .bsv20),
        ])
        XCTAssertEqual(inventory.unreadable, [OutputRef(txid: String(repeating: "c", count: 64), vout: 2)])
        let unreadable = try await client.unreadableTokenOutputs(forAddress: address)
        XCTAssertEqual(unreadable, inventory.unreadable)
        let balances = try await client.tokenBalances(forAddress: address)
        XCTAssertEqual(balances, inventory.balances)
        let outputs = try await client.tokenOutputs(forAddress: address)
        XCTAssertFalse(outputs.contains { $0.vout == 2 }, "an output with no amount cannot be swept")
        XCTAssertEqual(inventory.outputs, outputs)
    }

    /// `scan.ts` `parseBsv21Amount`: the `amt:` event is the last fallback, and 0 is no amount.
    func test_amountFallsBackToTheAmtEventAndRejectsZero() async throws {
        let id = String(repeating: "f", count: 64) + "_0"
        func row(_ vout: Int, _ events: String) -> String {
            """
            event: txo
            data: {"outpoint":"\(String(repeating: "f", count: 64)).\(vout)","satoshis":1,"events":[\(events)],"data":{}}

            """ + "\n"
        }
        let body = row(0, "\"bsv21:\(id)\",\"amt:75\"") + row(1, "\"bsv21:\(id)\",\"amt:0\"") + "event: done\ndata: {}\n\n"
        let client = OneSatClient(http: StubHTTP(status: 200, body: Array(body.utf8)))
        let inventory = try await client.tokenInventory(forAddress: address)
        XCTAssertEqual(inventory.balances, [TokenBalance(tokenID: id, amount: 75, symbol: nil, kind: .bsv21)])
        XCTAssertEqual(inventory.unreadable.map(\.vout), [1])
    }

    /// A balance that overflows is still refused.
    func test_overflowingBalanceIsStillRefused() async throws {
        let huge = sse.replacingOccurrences(of: "\"amt\":\"40\"", with: "\"amt\":\"\(UInt64.max)\"")
        let client = OneSatClient(http: StubHTTP(status: 200, body: Array(huge.utf8)))
        do {
            _ = try await client.tokenBalances(forAddress: address)
            XCTFail("expected the overflow to be refused")
        } catch let error as OneSatClientError {
            XCTAssertEqual(error, .unreadableResponse)
        }
    }

    private func bsv20Inventory(_ rows: [(events: String, data: String)]) async throws -> TokenInventory {
        var body = ""
        for (index, row) in rows.enumerated() {
            body += "event: txo\ndata: {\"outpoint\":\"\(String(repeating: "5", count: 64)).\(index)\",\"satoshis\":1,\"events\":[\(row.events)],\"data\":\(row.data)}\n\n"
        }
        body += "event: done\ndata: {}\n\n"
        let client = OneSatClient(http: StubHTTP(status: 200, body: Array(body.utf8)))
        return try await client.tokenInventory(forAddress: address)
    }

    /// Only an output listed by its content type alone is `untracked`; one whose tick the listing
    /// gives but whose amount is missing (a deploy with `max` and no `amt`) is unreadable only.
    func test_onlyAContentTypeOnlyListingIsUntracked() async throws {
        let inventory = try await bsv20Inventory([
            (#""insc","type:application","type:application/bsv-20""#, #"{"insc":{"file":{"hash":"AA==","size":52,"type":"application/bsv-20"}}}"#),
            (#""insc","type:application/bsv-20""#, #"{"insc":{"file":{"hash":"AA==","size":60,"type":"application/bsv-20"},"json":{"p":"bsv-20","op":"deploy","tick":"JNCO","max":"1111111","lim":"888"}}}"#),
            (#""insc","type:application/bsv-20","tick:JNCO""#, #"{}"#),
        ])
        XCTAssertEqual(inventory.unreadable.map(\.vout), [0, 1, 2])
        XCTAssertEqual(inventory.untracked.map(\.vout), [0])
    }

    /// `parseBsv20Token`: tick, amount and decimals from the events alone name the row.
    func test_bsv20TickAndDecimalsComeFromEventsAlone() async throws {
        let inventory = try await bsv20Inventory([
            (#""1sat","insc","tick:SHUA","amt:123456","dec:2""#, #"{}"#)
        ])
        XCTAssertEqual(
            inventory.balances,
            [TokenBalance(tokenID: "SHUA", amount: 123_456, symbol: "SHUA", decimals: 2, kind: .bsv20)]
        )
        XCTAssertTrue(inventory.unreadable.isEmpty)
    }

    /// The `amt:` event is read before the owner data, as `parseBsv20Token` does.
    func test_bsv20AmountEventComesBeforeOwnerData() async throws {
        let inventory = try await bsv20Inventory([
            (#""1sat","insc","tick:SHUA","amt:7""#, #"{"bsv20":{"tick":"SHUA","amt":"9"}}"#)
        ])
        XCTAssertEqual(inventory.balances.first?.amount, 7)
    }

    /// An amount above `UInt64.max` is no balance of 0 and no row: the output is listed unreadable.
    func test_bsv20AmountAboveUInt64IsUnreadableNotAZeroRow() async throws {
        let huge = "99999999999999999999"
        let inventory = try await bsv20Inventory([
            (#""1sat","insc","tick:AAAA","amt:\#(huge)""#, #"{}"#),
            (#""1sat","insc""#, #"{"bsv20":{"tick":"BBBB","amt":"\#(huge)"}}"#),
            (#""1sat","insc""#, #"{"insc":{"json":{"p":"bsv-20","op":"transfer","tick":"CCCC","amt":"\#(huge)"}}}"#),
        ])
        XCTAssertTrue(inventory.balances.isEmpty)
        XCTAssertEqual(inventory.unreadable.map(\.vout), [0, 1, 2])
        XCTAssertEqual(inventory.listed.count, 3, "still listed, so never swept as a bare ordinal")
    }

    /// A BSV-20 deploy inscription has a tick but no `amt`: not a balance, so no 0 row, but kept
    /// in the unreadable list. A real transfer beside it still reads.
    func test_bsv20DeployIsNotAZeroBalance() async throws {
        let inventory = try await bsv20Inventory([
            (#""1sat","insc","type:application/bsv-20""#,
             #"{"insc":{"file":{"type":"application/bsv-20"},"json":{"p":"bsv-20","op":"deploy","tick":"NEWT","max":"21000000","lim":"1000"}}}"#),
            (#""1sat","insc","tick:GOOD","amt:5""#, #"{}"#),
        ])
        XCTAssertEqual(inventory.balances, [TokenBalance(tokenID: "GOOD", amount: 5, symbol: "GOOD", kind: .bsv20)])
        XCTAssertEqual(inventory.unreadable.map(\.vout), [0])
    }

    /// JSON numbers: a whole one that is exact reads; one past 2^53 has lost digits and is unreadable.
    func test_bsv20JSONNumberAmounts() async throws {
        let inventory = try await bsv20Inventory([
            (#""1sat","insc""#, #"{"bsv20":{"tick":"NUMA","amt":1500,"dec":"3"}}"#),
            (#""1sat","insc""#, #"{"bsv20":{"tick":"NUMB","amt":1e30}}"#),
            (#""1sat","insc""#, #"{"insc":{"json":{"tick":"NUMC","amt":42,"dec":1}}}"#),
        ])
        XCTAssertEqual(
            inventory.balances,
            [
                TokenBalance(tokenID: "NUMA", amount: 1500, symbol: "NUMA", decimals: 3, kind: .bsv20),
                TokenBalance(tokenID: "NUMC", amount: 42, symbol: "NUMC", decimals: 1, kind: .bsv20),
            ]
        )
        XCTAssertEqual(inventory.unreadable.map(\.vout), [1])
    }

    /// A JSON number from 2^53 up cannot be told from its neighbours once decoded, so it is listed
    /// unreadable rather than swept under an amount it may not hold. One below still reads.
    func test_bsv20JSONNumberAt2To53IsUnreadable() async throws {
        let inventory = try await bsv20Inventory([
            (#""1sat","insc""#, #"{"bsv20":{"tick":"EDGE","amt":9007199254740992}}"#),
            (#""1sat","insc""#, #"{"bsv20":{"tick":"BELO","amt":9007199254740991}}"#),
        ])
        XCTAssertEqual(
            inventory.balances,
            [TokenBalance(tokenID: "BELO", amount: 9_007_199_254_740_991, symbol: "BELO", kind: .bsv20)]
        )
        XCTAssertEqual(inventory.unreadable.map(\.vout), [0])
    }

    /// The tick a BSV-20 row is grouped and swept by is the one it shows: the `tick:` event first.
    func test_bsv20TickIsTheSameForIdentityAndDisplay() async throws {
        let inventory = try await bsv20Inventory([
            (#""1sat","insc","tick:SHUA","amt:3""#, #"{"bsv20":{"tick":"OTHER","amt":"3"}}"#)
        ])
        XCTAssertEqual(inventory.balances, [TokenBalance(tokenID: "SHUA", amount: 3, symbol: "SHUA", kind: .bsv20)])
    }

    /// The first amount that is there is the amount: a later source never stands in for one that
    /// is 0 or too large.
    func test_invalidFirstAmountIsNotReplacedByALaterOne() async throws {
        let id = String(repeating: "e", count: 64) + "_0"
        let inventory = try await bsv20Inventory([
            (#""bsv21:\#(id)","amt:75""#, #"{"bsv21":{"id":"\#(id)","amt":"0"}}"#),
            (#""1sat","insc","tick:BIGG","amt:99999999999999999999""#, #"{"bsv20":{"tick":"BIGG","amt":"5"}}"#),
            (#""1sat","insc","tick:GOOD","amt:4""#, #"{}"#),
        ])
        XCTAssertEqual(inventory.balances, [TokenBalance(tokenID: "GOOD", amount: 4, symbol: "GOOD", kind: .bsv20)])
        XCTAssertEqual(inventory.unreadable.map(\.vout), [0, 1])
        XCTAssertFalse(inventory.outputs.contains { $0.vout == 0 || $0.vout == 1 })
    }

    /// G14: the remaining `scan.ts` token signals keep an output off the ordinal path, and
    /// BSV-21 wins over a tick.
    func test_inscriptionTokenSignalsAreTokens() async throws {
        let deploy = String(repeating: "9", count: 64) + "_0"
        func row(_ vout: Int, events: String = "\"1sat\",\"insc\"", json: String) -> String {
            """
            event: txo
            data: {"outpoint":"\(String(repeating: "7", count: 64)).\(vout)","satoshis":1,"events":[\(events)],"data":{"insc":{"file":{"type":"text/plain"},"json":\(json)}}}

            """ + "\n"
        }
        let body = row(0, json: "{\"id\":\"\(deploy)\",\"amt\":\"5\",\"tick\":\"NOPE\"}")
            + row(1, json: "{\"op\":\"deploy+mint\",\"amt\":\"9\"}")
            + row(2, json: "{\"op\":\"AUTH\",\"amt\":\"3\"}")
            + row(3, json: "{\"tick\":\"PEPE\",\"amt\":\"8\"}")
            + row(4, events: "\"1sat\",\"insc\",\"tick:WOOF\",\"amt:6\"", json: "{}")
            + row(5, json: "{\"note\":\"hello\"}")
            + row(6, json: "{\"id\":\"not-an-outpoint\"}")
            + "event: done\ndata: {}\n\n"
        let client = OneSatClient(http: StubHTTP(status: 200, body: Array(body.utf8)))

        let outputs = try await client.tokenOutputs(forAddress: address)
        XCTAssertEqual(outputs.map(\.vout), [0, 1, 2, 3, 4])
        XCTAssertEqual(outputs.map(\.kind), [.bsv21, .bsv21, .bsv21, .bsv20, .bsv20])
        XCTAssertEqual(outputs.map(\.tokenID)[0], deploy, "bsv21 wins over tick")
        XCTAssertEqual(outputs.map(\.tokenID)[3...], ["PEPE", "WOOF"])
        let ordinals = try await client.ordinals(forAddress: address)
        XCTAssertEqual(ordinals.map(\.vout), [5, 6], "only the non-token inscriptions are ordinals")
        // A plain JSON inscription with a non-outpoint id and no amount is no token (`isBsv21Output`).
        let inventory = try await client.tokenInventory(forAddress: address)
        XCTAssertFalse(inventory.unreadable.contains { $0.vout == 6 })
        XCTAssertFalse(inventory.balances.contains { $0.tokenID == "not-an-outpoint" })
    }

    func test_nonSuccessStatusIsTyped() async throws {
        let client = OneSatClient(http: StubHTTP(status: 503, body: []))

        do {
            _ = try await client.ordinals(forAddress: address)
            XCTFail("expected the HTTP failure")
        } catch let error as OneSatClientError {
            XCTAssertEqual(error, .httpFailure(statusCode: 503))
        }
    }

    /// A real call catches owner-route or tag-shape drift when live-chain testing is requested.
    func test_liveReadsAgainstARealAddress() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["TEST_RUNNER_LIVE_CHAIN"] != nil,
            "set TEST_RUNNER_LIVE_CHAIN to hit the real 1Sat indexer"
        )
        let client = OneSatClient()

        _ = try await client.ordinals(forAddress: address)
        _ = try await client.tokenBalances(forAddress: address)
    }
}
