import BSVKeys
import BSVWallet
import ToolboxServices
import ToolboxStorage
import ToolboxStorageClient

/// Network selected for address encoding. Matches `@1sat/actions` `OneSatContext.chain`.
public enum OneSatChain: String, Equatable, Sendable {
    case main
    case test

    public var network: BitcoinNetwork {
        switch self {
        case .main: .mainnet
        case .test: .testnet
        }
    }
}

/// Overlay and token-status reads used by the BSV-21 actions.
///
/// Field names match `@1sat/actions` `tokens/index.ts` `ctx.services.bsv21`.
public protocol Bsv21ActionServices: Sendable {
    /// GET /{tokenId} (`Bsv21Client.getTokenDetails(tokenId, { fresh })`). The deploy data never
    /// changes, but the status does: with `fresh` an implementation must fetch, and may refresh a
    /// cache with the answer; without it, it may answer from that cache. Every action that gates
    /// on the status (send, purchase, mint) asks for `fresh`, as the TS actions do.
    func tokenDetails(tokenId: String, fresh: Bool) async throws -> Bsv21TokenDetails
    /// Fresh status for token listing cancellation, whose overlay fee fields may be absent.
    /// Adapters backed by `Bsv21Client` can forward to its `cancelTokenStatus(tokenID:)` helper.
    func cancelTokenStatus(tokenId: String) async throws -> Tokens.OverlayStatus
    /// POST /{tokenId}/outputs/status: one state per outpoint, in request order, with each
    /// outpoint echoed exactly as sent.
    func outputStatus(tokenId: String, outpoints: [String]) async throws -> [Tokens.OutputStatus]
    /// GET /{tokenId}/fund. Empty outputs mean the overlay needs no funding.
    func fundingTemplate(tokenId: String) async throws -> Tokens.FundingTemplate
    /// POST /{tokenId}/fund with the funding transaction's BEEF.
    func submitFunding(tokenId: String, beef: [UInt8]) async throws -> Tokens.OverlayStatus
    /// POST /overlay/submit with `X-Topics: tm_<tokenId>`: a transfer or mint (`submitBsv21`).
    func submitTransfer(tx: [UInt8], tokenId: String) async throws
    /// POST /overlay/submit with `X-Topics: tm_bsv21`: a deploy, so the indexer discovers the new
    /// token (`OverlayClient.submitBsv21Discovery` in `@1sat/client`).
    func submitDiscovery(tx: [UInt8]) async throws
}

public extension Bsv21ActionServices {
    func cancelTokenStatus(tokenId: String) async throws -> Tokens.OverlayStatus {
        let details = try await tokenDetails(tokenId: tokenId, fresh: true)
        return .init(isActive: details.isActive, feeAddress: details.feeAddress, feePerOutput: details.feePerOutput)
    }
}

public struct Bsv21TokenDetails: Equatable, Sendable {
    public let isActive: Bool
    public let feeAddress: String
    public let feePerOutput: UInt64
    public let decimals: Int
    public let symbol: String?
    public let icon: String?

    public init(
        isActive: Bool,
        feeAddress: String,
        feePerOutput: UInt64,
        decimals: Int,
        symbol: String? = nil,
        icon: String? = nil
    ) {
        self.isActive = isActive
        self.feeAddress = feeAddress
        self.feePerOutput = feePerOutput
        self.decimals = decimals
        self.symbol = symbol
        self.icon = icon
    }
}

/// Listing-transaction BEEF for `purchaseOrdinal`.
///
/// Matches `ctx.services.getBeefForTxid` in `ordinals/index.ts`.
public protocol ListingBeefSource: Sendable {
    func beef(forTxid txid: String) async throws -> [UInt8]
}

/// The market overlay (`/1sat/market`, topic `tm_ordlock_v2`) the OrdLock actions submit to.
///
/// TS `sellOrdinal`, `sellOpns`, cancel and purchase do not submit; Swift does when a context
/// carries one, so a new listing shows in the market without waiting for the indexer to find it.
public protocol MarketActionServices: Sendable {
    /// POST `/1sat/market/overlay/submit` with `X-Topics: tm_ordlock_v2`, the action's Atomic
    /// BEEF as the body (`OverlayClient.submitListing`).
    func submitListing(tx: [UInt8]) async throws
}

/// Wallet handle for 1Sat actions.
///
/// The identity key is the BRC-42 root. Storage is the frozen Swift toolbox client.
/// `ActionSigner.sign` cannot sign mixed P1SAT + BRC-29 funding inputs; execute signs
/// those groups separately after `ActionAssembler` runs.
public struct OneSatContext: Sendable {
    public let identity: PrivateKey
    public let storage: StorageClient
    public let auth: AuthID
    public let maximumFee: Int64
    public let chain: OneSatChain
    public let services: (any WalletServices)?
    public let bsv21: (any Bsv21ActionServices)?
    public let listings: (any ListingBeefSource)?
    /// Where list, cancel and purchase submit their transaction. Nil: no submit (testnet runs
    /// no market).
    public let market: (any MarketActionServices)?

    public init(
        identity: PrivateKey,
        storage: StorageClient,
        auth: AuthID,
        maximumFee: Int64 = 100_000,
        chain: OneSatChain = .main,
        services: (any WalletServices)? = nil,
        bsv21: (any Bsv21ActionServices)? = nil,
        listings: (any ListingBeefSource)? = nil,
        market: (any MarketActionServices)? = nil
    ) {
        self.identity = identity
        self.storage = storage
        self.auth = auth
        self.maximumFee = maximumFee
        self.chain = chain
        self.services = services
        self.bsv21 = bsv21
        self.listings = listings
        self.market = market
    }

    public var deriver: WalletKeyDeriver { WalletKeyDeriver(rootKey: identity) }

    /// This context with its fee cap raised to `fee` when that is higher; never lowered.
    public func allowingFee(_ fee: Int64) -> OneSatContext {
        guard fee > maximumFee else { return self }
        return OneSatContext(
            identity: identity, storage: storage, auth: auth, maximumFee: fee, chain: chain,
            services: services, bsv21: bsv21, listings: listings, market: market
        )
    }
}
