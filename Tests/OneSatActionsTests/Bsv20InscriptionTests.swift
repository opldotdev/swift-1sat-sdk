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
        let id = String(repeating: "a", count: 64) + "_0"
        let refused = [
            // BSV-21: an `id` takes precedence, even with a `tick` beside it.
            #"{"p":"bsv-20","op":"transfer","id":"\#(id)","amt":"5"}"#,
            #"{"p":"bsv-20","op":"transfer","id":"\#(id)","tick":"JNCO","amt":"5"}"#,
            // An op outside `BSV20.Operation`.
            #"{"p":"bsv-20","op":"airdrop","tick":"JNCO","amt":"5"}"#,
            // Another protocol, or not JSON.
            #"{"p":"brc-20","op":"mint","tick":"ORDI","amt":"1"}"#,
            "JNCO 888",
        ]
        for body in refused {
            XCTAssertNil(Bsv20Inscription.read(lockingScript: try inscription(body)), body)
        }
        // The right body under another content type.
        let json = try inscription(#"{"p":"bsv-20","op":"mint","tick":"JNCO","amt":"888"}"#, type: "application/json")
        XCTAssertNil(Bsv20Inscription.read(lockingScript: json))
        // A bare P2PKH.
        XCTAssertNil(Bsv20Inscription.read(lockingScript: try bytes("76a914097c9565c23b957b9172e0f6c4c4a667f488589888ac")))
    }

    func test_amountIsKeptAsWrittenOrLeftOut() throws {
        func label(_ body: String) throws -> String? {
            Bsv20Inscription.read(lockingScript: try inscription(body))?.label
        }
        let cases: [(body: String, label: String)] = [
            // A deploy has no amount, even with an `amt` beside its `max`.
            (#"{"p":"bsv-20","op":"deploy","tick":"JNCO","max":"1111111","lim":"888"}"#, "JNCO deploy"),
            (#"{"p":"bsv-20","op":"deploy","tick":"JNCO","max":"1111111","amt":"5"}"#, "JNCO deploy"),
            // Only a string of digits is an amount: a JSON number is never rounded into one.
            (#"{"p":"bsv-20","op":"mint","tick":"N","amt":1000}"#, "N mint"),
            (#"{"p":"bsv-20","op":"mint","tick":"N","amt":1.00000000000000001}"#, "N mint"),
            (#"{"p":"bsv-20","op":"mint","tick":"N","amt":"1.5"}"#, "N mint"),
            (#"{"p":"bsv-20","op":"mint","tick":"N"}"#, "N mint"),
            (#"{"p":"bsv-20","op":"MINT","tick":"N","amt":"99999999999999999999999"}"#, "N mint 99999999999999999999999"),
        ]
        for item in cases {
            XCTAssertEqual(try label(item.body), item.label, item.body)
        }
    }

    /// What a wallet shows for the BSV-20 inscriptions at an address: each output by tick, with
    /// mint and transfer counts and the inscribed total.
    func test_heldInscriptionsGroupByTickWithInscribedTotals() throws {
        func output(_ txid: Character, _ vout: UInt32, _ script: [UInt8]) -> ScannedOutput {
            ScannedOutput(txid: String(repeating: txid, count: 64), vout: vout, satoshis: 1, lockingScript: script, events: [])
        }
        let scanned = [
            output("1", 0, try bytes(jncoMint)),
            output("2", 0, try bytes(bananaMint)),
            output("3", 1, try bytes(jncoTransfer)),
            output("4", 0, try bytes(jncoMint)),
            // Not an inscription, and an inscription that isn't asked for.
            output("5", 0, try bytes("76a914097c9565c23b957b9172e0f6c4c4a667f488589888ac")),
            output("6", 0, try bytes(jncoMint)),
        ]
        XCTAssertEqual(scanned[0].bsv20Inscription?.label, "JNCO mint 888")
        XCTAssertNil(scanned[4].bsv20Inscription)

        let asked = Set(scanned.prefix(5).map { OutputRef(txid: $0.txid, vout: $0.vout) })
        let held = Bsv20HeldInscription.held(in: scanned, only: asked)
        XCTAssertEqual(held.map(\.outpoint.vout), [0, 0, 1, 0])
        XCTAssertEqual(held.map(\.outpoint.txid.first), ["1", "2", "3", "4"])

        let groups = Bsv20TickGroup.groups(held)
        XCTAssertEqual(groups.map(\.tick), ["JNCO", "\u{1F34C}"])
        XCTAssertEqual(groups[0].mints, 2)
        XCTAssertEqual(groups[0].transfers, 1)
        XCTAssertEqual(groups[0].inscribedTotal, 888 + 888 + 328)
        XCTAssertEqual(groups[1].inscribedTotal, 100)

        // A mint with no amount leaves the total unknown rather than short.
        let noAmount = Bsv20HeldInscription(
            outpoint: OutputRef(txid: String(repeating: "7", count: 64), vout: 0),
            inscription: Bsv20Inscription(op: "mint", tick: "JNCO", amount: nil)
        )
        XCTAssertNil(Bsv20TickGroup(tick: "JNCO", outputs: held.prefix(1) + [noAmount]).inscribedTotal)
    }

    private func bytes(_ hex: String) throws -> [UInt8] {
        try Hex.decode(hex, maximumDecodedByteCount: hex.utf8.count / 2)
    }

    /// `OP_0 OP_IF "ord" OP_1 <type> OP_0 <body> OP_ENDIF`; a push up to 75 bytes is direct,
    /// up to 255 takes OP_PUSHDATA1.
    private func inscription(_ body: String, type: String = "application/bsv-20") throws -> [UInt8] {
        let content = Array(body.utf8)
        XCTAssertLessThan(content.count, 256)
        var script: [UInt8] = [0x00, 0x63]
        append(Array("ord".utf8), to: &script)
        script.append(0x51)
        append(Array(type.utf8), to: &script)
        script.append(0x00)
        append(content, to: &script)
        script.append(0x68)
        return script
    }

    private func append(_ data: [UInt8], to script: inout [UInt8]) {
        if data.count >= 76 { script.append(0x4c) }
        script.append(UInt8(data.count))
        script.append(contentsOf: data)
    }
}
