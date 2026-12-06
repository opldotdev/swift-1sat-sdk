import BSVCore
import BSVCrypto
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import OneSatActions
import OneSatClient
import XCTest

/// A file past one chunk, inscribed as an OrdFS stream through the path the app's
/// `InscribeService.inscribe` takes for it (`stream: true`), from the stream's own QA wallet C.
/// Every chunk must reach the network, the ordinal must end on the last chunk, and the 1Sat API's
/// OrdFS must serve the whole file back from the origin, byte for byte.
final class StreamInscribeFlowTests: LiveTestCase {
    /// Two full 1 MB chunks and a short third: three transactions.
    static let fileBytes = 2 * OneSatConstants.defaultStreamChunkSize + 200 * 1024

    /// Enough for about 2.3 MB of transactions at 100 sat/kB. T's one top-up per wallet is
    /// smaller than this, so C is funded by hand (`scripts/qa-transfer.sh <C's address> <sats> S`).
    static let minimumBalance: Int64 = 250_000

    func testInscribeStreamedFileReadsBackWhole() async throws {
        let c = try await qa(.C)
        _ = try await Funding.sync(c)
        let before = try await c.balance()
        print("BALANCE \(c.name) \(before)")
        guard before >= Self.minimumBalance else {
            throw LiveSetupError(
                "\(c.name) holds \(before) sats, under the \(Self.minimumBalance) a stream of \(Self.fileBytes) bytes may need. "
                    + "Fund \(try c.receiveAddress()) (scripts/qa-transfer.sh <address> <sats> S) and run again.")
        }

        var content = [UInt8](repeating: 0, count: Self.fileBytes)
        var generator = SystemRandomNumberGenerator()
        for index in content.indices { content[index] = UInt8.random(in: .min ... .max, using: &generator) }
        let request = Inscriptions.Request(
            content: content,
            contentType: "application/octet-stream",
            map: [("app", "1sat-wallet"), ("type", "ord")],
            destination: nil,
            signWithBAP: false,
            stream: true,
            streamChunkSize: nil
        )
        let prepared = try Inscriptions.prepareStream(identity: c.key, request, network: c.backend.chain.network)
        XCTAssertEqual(prepared.chunks.count, 3)

        let result = await Inscriptions.inscribe(c.context, request)
        XCTAssertNil(result.error, "stream inscribe failed: \(result.error ?? "") diagnostic: \(result.diagnostic ?? "none")")
        let txids = try XCTUnwrap(result.txids, "no txids for the chain")
        XCTAssertEqual(txids.count, 3, "one transaction per chunk")
        XCTAssertEqual(result.txid, txids.first, "the result's txid is the origin")
        for (index, txid) in txids.enumerated() {
            assertTxid(txid, "chunk \(index)")
            print("STREAM CHUNK \(index): \(txid)")
        }
        let origin = try XCTUnwrap(txids.first)
        let last = try XCTUnwrap(txids.last)
        print("STREAM \(content.count) bytes sha256 \(prepared.contentHash) origin \(origin)_0")

        let after = try await c.balance()
        print("STREAM FEE \(before - after) sats")
        XCTAssertGreaterThan(before - after, 0)

        // The ordinal moved along the chain: the wallet holds it on the last chunk.
        let output = try await c.output(of: last, in: OneSatConstants.ordinalsBasket)
        XCTAssertEqual(output.satoshis, 1)

        guard backend.kind == .testnet else { return }

        // The network has every chunk.
        let beefs = StackBeefSource(baseURL: backend.services)
        for txid in txids {
            let bytes = try await eventually("BEEF of \(txid)") { try await beefs.beef(forTxid: txid) }
            XCTAssertFalse(bytes.isEmpty, "empty BEEF for \(txid)")
        }

        // OrdFS joins the chunks from the origin along the spend chain on its stream route.
        // `/content/<origin>` serves the origin's own chunk only.
        let url = backend.services.appendingPathComponent("1sat/ordfs/stream/\(origin)_0")
        let served: [UInt8] = try await eventually("the whole file at \(url.absoluteString)") {
            let (data, response) = try await URLSession.shared.data(from: url)
            let status = (response as? HTTPURLResponse)?.statusCode ?? -1
            guard status == 200 else {
                throw LiveSetupError("HTTP \(status): \(String(decoding: data.prefix(300), as: UTF8.self))")
            }
            guard data.count == content.count else {
                throw LiveSetupError("served \(data.count) of \(content.count) bytes")
            }
            return Array(data)
        }
        XCTAssertEqual(
            Hex.encode(BSVHashing.sha256(served).bytes), prepared.contentHash,
            "OrdFS served different bytes"
        )
        XCTAssertTrue(served == content, "OrdFS served different bytes")
        print("STREAM READ BACK \(served.count) bytes from \(url.absoluteString)")
    }

    /// Retries `read` every 10 s for up to 5 minutes, while the indexer catches up.
    private func eventually<T>(_ what: String, _ read: () async throws -> T) async throws -> T {
        var lastError: (any Error)?
        for attempt in 1...30 {
            do {
                return try await read()
            } catch {
                lastError = error
                print("WAIT \(what) (\(attempt)): \(error)")
                try await Task.sleep(for: .seconds(10))
            }
        }
        throw LiveSetupError("gave up on \(what): \(lastError.map { "\($0)" } ?? "no answer")")
    }
}
