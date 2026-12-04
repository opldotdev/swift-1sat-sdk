import BSVCore
import XCTest
@testable import OneSatActions
import OneSatSweep

/// BSV-20 tick inscriptions the 1Sat indexer lists by content type only are named from their
/// own locking scripts. The scripts are the real outputs at 1sAKwr8y….
final class Bsv20InscriptionTests: XCTestCase {
    /// 405961bd….0: P2PKH, then `{"p":"bsv-20","op":"mint","tick":"JNCO","amt":"888"}`.
    private let jncoMint = "76a914097c9565c23b957b9172e0f6c4c4a667f488589888ac0063036f726451126170706c69636174696f6e2f6273762d323000347b2270223a226273762d3230222c226f70223a226d696e74222c227469636b223a224a4e434f222c22616d74223a22383838227d68"
    /// 04c10f12….1: the inscription first, then P2PKH; `{"op":"transfer","amt":"328","tick":"JNCO"}`.
    private let jncoTransfer = "0063036f726451126170706c69636174696f6e2f6273762d323000387b2270223a226273762d3230222c226f70223a227472616e73666572222c22616d74223a22333238222c227469636b223a224a4e434f227d6876a914097c9565c23b957b9172e0f6c4c4a667f488589888ac"
    /// ec178c0a….0: an emoji tick.
    private let bananaMint = "76a914097c9565c23b957b9172e0f6c4c4a667f488589888ac0063036f726451126170706c69636174696f6e2f6273762d323000347b2270223a226273762d3230222c226f70223a226d696e74222c227469636b223a22f09f8d8c222c22616d74223a22313030227d68"

    func test_readsAMintFromTheScanOutput() throws {
        let output = ScannedOutput(
            txid: String(repeating: "4", count: 64), vout: 0, satoshis: 1,
            lockingScript: try bytes(jncoMint), events: ["insc", "type:application/bsv-20"]
        )
        let read = try XCTUnwrap(Bsv20Inscription.read(output))
        XCTAssertEqual(read, Bsv20Inscription(op: "mint", tick: "JNCO", amount: "888"))
        XCTAssertEqual(read.label, "JNCO mint 888")
    }

    func test_readsATransferWrittenBeforeItsLock() throws {
        let read = try XCTUnwrap(Bsv20Inscription.read(lockingScript: try bytes(jncoTransfer)))
        XCTAssertEqual(read.label, "JNCO transfer 328")
    }

    func test_readsAnEmojiTick() throws {
        XCTAssertEqual(Bsv20Inscription.read(lockingScript: try bytes(bananaMint))?.label, "\u{1F34C} mint 100")
    }

    func test_bodiesThatAreNotBsv20TicksAreNotRead() throws {
        // BSV-21: an `id`, no `tick`.
        XCTAssertNil(Bsv20Inscription.read(lockingScript: try inscription(#"{"p":"bsv-20","op":"transfer","id":"\#(String(repeating: "a", count: 64))_0","amt":"5"}"#)))
        // Another protocol, or not JSON.
        XCTAssertNil(Bsv20Inscription.read(lockingScript: try inscription(#"{"p":"brc-20","op":"mint","tick":"ORDI","amt":"1"}"#)))
        XCTAssertNil(Bsv20Inscription.read(lockingScript: try inscription("JNCO 888")))
        // The right body under another content type.
        XCTAssertNil(Bsv20Inscription.read(lockingScript: try inscription(#"{"p":"bsv-20","op":"mint","tick":"JNCO","amt":"888"}"#, type: "application/json")))
        // A bare P2PKH.
        XCTAssertNil(Bsv20Inscription.read(lockingScript: try bytes("76a914097c9565c23b957b9172e0f6c4c4a667f488589888ac")))
    }

    func test_amountIsKeptAsWrittenOrLeftOut() throws {
        func label(_ body: String) throws -> String? {
            Bsv20Inscription.read(lockingScript: try inscription(body))?.label
        }
        XCTAssertEqual(try label(#"{"p":"bsv-20","op":"deploy","tick":"JNCO","max":"1111111","lim":"888"}"#), "JNCO deploy")
        XCTAssertEqual(try label(#"{"p":"bsv-20","op":"mint","tick":"N","amt":1000}"#), "N mint 1000")
        XCTAssertEqual(try label(#"{"p":"bsv-20","op":"mint","tick":"N","amt":"1.5"}"#), "N mint")
        XCTAssertEqual(try label(#"{"p":"bsv-20","op":"mint","tick":"N","amt":1e300}"#), "N mint")
        XCTAssertEqual(try label(#"{"p":"BSV-20","op":"MINT","tick":"N","amt":"99999999999999999999999"}"#), "N mint 99999999999999999999999")
    }

    private func bytes(_ hex: String) throws -> [UInt8] {
        try Hex.decode(hex, maximumDecodedByteCount: hex.utf8.count / 2)
    }

    /// `OP_0 OP_IF "ord" OP_1 <type> OP_0 <body> OP_ENDIF`.
    private func inscription(_ body: String, type: String = "application/bsv-20") throws -> [UInt8] {
        // A direct push up to 75 bytes, OP_PUSHDATA1 up to 255.
        func push(_ data: [UInt8]) -> [UInt8] { (data.count < 76 ? [] : [0x4c]) + [UInt8(data.count)] + data }
        let content = Array(body.utf8)
        XCTAssertLessThan(content.count, 256)
        return [0x00, 0x63] + push(Array("ord".utf8)) + [0x51] + push(Array(type.utf8)) + [0x00] + push(content) + [0x68]
    }
}
