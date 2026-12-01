import BSVCore
import Foundation
import XCTest
@testable import OneSatMetanet

/// BRC-169 §5.5 ecosystem aliases: the claim fields, the live `sigma` claim, and the resolver.
final class HandleAliasTests: XCTestCase {
    static let sigmaCertifier = "02250905f0383085b53409876aefbf01fc8e7fd841922dc4ce55ae035b31341e6d"
    static let sigmaTxid = "ef99fd32eb490a09b1045ac503816a831390baa1251e735ab82ddf0e65e86dcc"

    // MARK: - Grammar

    func test_splitTellsAliasesFromDomains() throws {
        XCTAssertEqual(try HandleResolver.split("@Alice@Sigma").ecosystem, .alias("sigma"))
        XCTAssertEqual(try HandleResolver.split("alice@1sat").ecosystem, .alias("1sat"))
        XCTAssertEqual(try HandleResolver.split("@alice+tip@1sat.app").ecosystem, .domain("1sat.app"))
        XCTAssertEqual(try HandleResolver.split("@alice+tip@sigma").tag, "tip")
        XCTAssertThrowsError(try HandleResolver.split("@alice@-sigma"))
        XCTAssertThrowsError(try HandleResolver.split("@alice@si--gma"))
        XCTAssertThrowsError(try HandleResolver.split("@alice@" + String(repeating: "a", count: 33)))
        XCTAssertThrowsError(try HandleResolver.split("@alice@"))
    }

    func test_parseStillRefusesAliases() {
        XCTAssertThrowsError(try HandleResolver.parse("@alice@sigma")) { error in
            XCTAssertEqual(error as? MetanetError, .handle("ecosystem aliases are not supported: sigma"))
        }
        XCTAssertEqual(try? HandleResolver.parse("@alice@1sat.app").domain, "1sat.app")
    }

    func test_publicDomain() {
        XCTAssertEqual(EcosystemAlias.publicDomain("sigmaidentity.com"), "sigmaidentity.com")
        XCTAssertNil(EcosystemAlias.publicDomain("nexus.example"))
        XCTAssertNil(EcosystemAlias.publicDomain("router.home.arpa"))
        XCTAssertNil(EcosystemAlias.publicDomain("10.0.0.1"))
        XCTAssertNil(EcosystemAlias.publicDomain("Sigma.com"))
        XCTAssertNil(EcosystemAlias.publicDomain("localhost"))
    }

    // MARK: - Claim fields (sigma-auth's §5.5 and Appendix A.5 vectors)

    func test_claimVectors() throws {
        for vector in try Self.vectors() {
            XCTAssertEqual(
                EcosystemAlias.signatureIsValid(fields: vector.fields), vector.signatureValid, vector.name
            )
        }
        let a5 = try XCTUnwrap(try Self.vectors().first { $0.name == "appendix-a5" })
        let claim = try XCTUnwrap(EcosystemAlias.verify(fields: a5.fields, alias: "lkup"))
        XCTAssertEqual(claim.domain, "lkup.net")
        XCTAssertEqual(claim.certifier, a5.certifier)
        XCTAssertNil(EcosystemAlias.verify(fields: a5.fields, alias: "other"))
        // A valid signature for a special-use domain is still not a claim.
        let second = try XCTUnwrap(try Self.vectors().first { $0.name == "second-ecosystem-claims-the-same-alias" })
        XCTAssertNil(EcosystemAlias.verify(fields: second.fields, alias: "lkup"))
    }

    // MARK: - The live sigma claim (api.1sat.app, Dec 1 2026)

    func test_readsTheLiveSigmaClaim() throws {
        let output = try XCTUnwrap(try Self.sigmaLookup().first)
        let claim = try XCTUnwrap(EcosystemAlias.readClaim(beef: output.beef, outputIndex: output.outputIndex, alias: "sigma"))
        XCTAssertEqual(claim.domain, "sigmaidentity.com")
        XCTAssertEqual(claim.certifier, Self.sigmaCertifier)
        XCTAssertEqual(claim.height, 977_836)
        XCTAssertEqual(claim.transactionIndex, 10_524)
        XCTAssertEqual(claim.outputIndex, 0)
        XCTAssertEqual(claim.txid, Self.sigmaTxid)
        XCTAssertNil(EcosystemAlias.readClaim(beef: output.beef, outputIndex: output.outputIndex, alias: "1sat"))
        XCTAssertNil(EcosystemAlias.readClaim(beef: output.beef, outputIndex: 5, alias: "sigma"))
        XCTAssertNil(EcosystemAlias.readClaim(beef: Array(output.beef.dropLast()), outputIndex: 0, alias: "sigma"))
    }

    func test_decodeLookup() throws {
        XCTAssertEqual(try EcosystemAlias.decodeLookup(Array(#"{"outputs":null,"result":"","type":"output-list"}"#.utf8)), [])
        let base64 = try EcosystemAlias.decodeLookup(Array(#"{"type":"output-list","outputs":[{"beef":"AQID","outputIndex":2}]}"#.utf8))
        XCTAssertEqual(base64, [EcosystemAlias.Output(beef: [1, 2, 3], outputIndex: 2)])
        XCTAssertThrowsError(try EcosystemAlias.decodeLookup(Array(#"{"type":"freeform"}"#.utf8)))
        XCTAssertThrowsError(try EcosystemAlias.decodeLookup(Array(#"{"type":"output-list","outputs":[{"beef":[300],"outputIndex":0}]}"#.utf8)))
    }

    // MARK: - Resolver

    func test_resolvesThroughTheSigmaAlias() async throws {
        let resolver = try Self.sigmaResolver(manifest: Self.sigmaManifest())
        let resolution = try await resolver.resolve("@alice@sigma")
        XCTAssertEqual(resolution.domain, "sigmaidentity.com")
        XCTAssertEqual(resolution.handle, "alice")
        XCTAssertEqual(resolution.messagebox, "https://mb.sigmaidentity.com")
    }

    func test_aliasNeedsTheManifestToListIt() async throws {
        let resolver = try Self.sigmaResolver(manifest: Self.sigmaManifest(aliases: []))
        await assertAliasError(.noValidClaim(alias: "sigma")) { _ = try await resolver.resolve("@alice@sigma") }
    }

    func test_aliasNeedsTheManifestToTrustTheCertifier() async throws {
        let other = "03" + String(repeating: "11", count: 32)
        let resolver = try Self.sigmaResolver(manifest: Self.sigmaManifest(trustKey: other))
        await assertAliasError(.noValidClaim(alias: "sigma")) { _ = try await resolver.resolve("@alice@sigma") }
    }

    func test_aliasWithoutALookupIsRefused() async {
        let resolver = HandleResolver(fetch: { _ in (500, []) })
        await assertAliasError(.notConfigured(alias: "sigma")) { _ = try await resolver.resolve("@alice@sigma") }
    }

    func test_aliasAnswerMustBeForTheSameHandle() async throws {
        let resolver = try Self.sigmaResolver(manifest: Self.sigmaManifest(), answerHandle: "mallory")
        do {
            _ = try await resolver.resolve("@alice@sigma")
            XCTFail("expected a mismatch")
        } catch let error as MetanetError {
            XCTAssertEqual(error, .handle("handle resolution does not match alice@sigmaidentity.com"))
        }
    }

    func test_tooManyClaimsIsRefused() async throws {
        let output = try XCTUnwrap(try Self.sigmaLookup().first)
        let resolver = HandleResolver(
            fetch: { _ in (500, []) },
            aliasLookup: { _, limit in Array(repeating: output, count: limit) },
            aliasFetch: { _ in (500, []) }
        )
        await assertAliasError(.tooManyClaims(alias: "sigma")) { _ = try await resolver.resolve("@alice@sigma") }
    }

    func test_twoDomainsWithValidClaimsConflict() async throws {
        let manifests: [String: [UInt8]] = [
            "a.com": try Self.manifest(trustKey: "02aa", aliases: ["x"]),
            "b.com": try Self.manifest(trustKey: "02bb", aliases: ["x"]),
        ]
        let claims = [
            Self.claim("b.com", certifier: "02bb", height: 10),
            Self.claim("a.com", certifier: "02aa", height: 9),
        ]
        await assertAliasError(.conflict(alias: "x", domains: ["a.com", "b.com"])) {
            _ = try await HandleResolver.choose(alias: "x", claims: claims) { manifests[$0].map { .found($0) } ?? .missing }
        }
    }

    func test_oldestValidClaimWinsWhenOthersFailTheManifest() async throws {
        let manifests: [String: [UInt8]] = [
            "a.com": try Self.manifest(trustKey: "02aa", aliases: ["x"]),
            "b.com": try Self.manifest(trustKey: "02bb", aliases: []),
        ]
        let claims = [
            Self.claim("b.com", certifier: "02bb", height: 1),
            Self.claim("a.com", certifier: "02aa", height: .max),
            Self.claim("a.com", certifier: "02aa", height: 5),
        ]
        let chosen = try await HandleResolver.choose(alias: "x", claims: claims) { manifests[$0].map { .found($0) } ?? .missing }
        XCTAssertEqual(chosen.domain, "a.com")
    }

    func test_anUnreachableOlderClaimRefusesANewerOne() async throws {
        let manifests: [String: [UInt8]] = ["b.com": try Self.manifest(trustKey: "02bb", aliases: ["x"])]
        let claims = [
            Self.claim("a.com", certifier: "02aa", height: 5),
            Self.claim("b.com", certifier: "02bb", height: 9),
        ]
        await assertAliasError(.unreachable(alias: "x", domain: "a.com")) {
            _ = try await HandleResolver.choose(alias: "x", claims: claims) {
                manifests[$0].map { .found($0) } ?? .unreachable
            }
        }
    }

    func test_anUnreachableNewerClaimDoesNotBlockTheOldest() async throws {
        let manifests: [String: [UInt8]] = ["a.com": try Self.manifest(trustKey: "02aa", aliases: ["x"])]
        let claims = [
            Self.claim("b.com", certifier: "02bb", height: 9),
            Self.claim("a.com", certifier: "02aa", height: 5),
        ]
        let chosen = try await HandleResolver.choose(alias: "x", claims: claims) {
            manifests[$0].map { .found($0) } ?? .unreachable
        }
        XCTAssertEqual(chosen.domain, "a.com")
    }

    func test_claimOrder() {
        let a = Self.claim("a.com", certifier: "02", height: 7, transactionIndex: 3)
        let b = Self.claim("b.com", certifier: "02", height: 7, transactionIndex: 4)
        let c = Self.claim("c.com", certifier: "02", height: .max)
        XCTAssertEqual([c, b, a].sorted(by: EcosystemAlias.Claim.isOlder).map(\.domain), ["a.com", "b.com", "c.com"])
    }

    func test_onlyPublicHTTPSIsFetchedForAliases() throws {
        XCTAssertTrue(HandleResolver.isPublicHTTPS(try XCTUnwrap(URL(string: "https://auth.sigmaidentity.com/x"))))
        XCTAssertFalse(HandleResolver.isPublicHTTPS(try XCTUnwrap(URL(string: "http://sigmaidentity.com/x"))))
        XCTAssertFalse(HandleResolver.isPublicHTTPS(try XCTUnwrap(URL(string: "https://sigmaidentity.com:8443/x"))))
        XCTAssertFalse(HandleResolver.isPublicHTTPS(try XCTUnwrap(URL(string: "https://u:p@sigmaidentity.com/x"))))
        XCTAssertFalse(HandleResolver.isPublicHTTPS(try XCTUnwrap(URL(string: "https://127.0.0.1/x"))))
        XCTAssertFalse(HandleResolver.isPublicHTTPS(try XCTUnwrap(URL(string: "https://box.local/x"))))
    }

    // MARK: - Helpers

    private func assertAliasError(
        _ expected: HandleAliasError, file: StaticString = #filePath, line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("expected \(expected)", file: file, line: line)
        } catch let error as HandleAliasError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("unexpected \(error)", file: file, line: line)
        }
    }

    struct Vector: Decodable {
        let name: String
        let certifier: String
        let fields: [String]
        let signatureValid: Bool
    }

    struct ParsedVector {
        let name: String
        let certifier: String
        let fields: [[UInt8]]
        let signatureValid: Bool
    }

    static func vectors() throws -> [ParsedVector] {
        struct File: Decodable { let vectors: [Vector] }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "brc169-alias-vectors", withExtension: "json", subdirectory: "Fixtures"))
        return try JSONDecoder().decode(File.self, from: Data(contentsOf: url)).vectors.map {
            ParsedVector(
                name: $0.name, certifier: $0.certifier,
                fields: try $0.fields.map { try Hex.decode($0, maximumDecodedByteCount: 128) },
                signatureValid: $0.signatureValid
            )
        }
    }

    static func sigmaLookup() throws -> [EcosystemAlias.Output] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "ecosystem-alias-sigma-lookup", withExtension: "json", subdirectory: "Fixtures"))
        return try EcosystemAlias.decodeLookup(Array(Data(contentsOf: url)))
    }

    static func manifest(trustKey: String, aliases: [String]) throws -> [UInt8] {
        Array(try JSONSerialization.data(withJSONObject: [
            "metanet": [
                "trust": ["name": "test", "publicKey": trustKey],
                "handles": [
                    "version": "1.0",
                    "resolve": "https://auth.sigmaidentity.com/.well-known/metanet-handles/resolve",
                    "aliases": aliases,
                ] as [String: Any],
            ] as [String: Any],
        ]))
    }

    static func sigmaManifest(trustKey: String = sigmaCertifier, aliases: [String] = ["sigma"]) throws -> [UInt8] {
        try manifest(trustKey: trustKey, aliases: aliases)
    }

    static func sigmaResolver(manifest: [UInt8], answerHandle: String = "alice") throws -> HandleResolver {
        let lookup = try sigmaLookup()
        let identityKey = "03" + String(repeating: "22", count: 32)
        let answer = Array(try JSONSerialization.data(withJSONObject: [
            "metanetHandles": "1.0", "handle": answerHandle, "domain": "sigmaidentity.com",
            "identityKey": identityKey, "certificate": ["subject": identityKey],
            "messagebox": "https://mb.sigmaidentity.com", "ttl": 300, "revoked": false,
        ] as [String: Any]))
        return HandleResolver(
            fetch: { url in
                XCTFail("an alias must not use the ordinary fetch: \(url)")
                return (500, [])
            },
            aliasLookup: { alias, _ in alias == "sigma" ? lookup : [] },
            aliasFetch: { url in
                switch (url.host ?? "", url.path) {
                case ("sigmaidentity.com", "/manifest.json"): (200, manifest)
                case ("auth.sigmaidentity.com", "/.well-known/metanet-handles/resolve"): (200, answer)
                default: (404, [])
                }
            }
        )
    }

    static func claim(
        _ domain: String, certifier: String, height: UInt64, transactionIndex: UInt64 = 0
    ) -> EcosystemAlias.Claim {
        EcosystemAlias.Claim(
            domain: domain, certifier: certifier, height: height, transactionIndex: transactionIndex,
            outputIndex: 0, txid: domain
        )
    }
}
