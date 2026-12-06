import BSVKeys
import BSVScript

enum ActionScript {
    /// The largest transaction BSV consensus accepts since Genesis, as `TemplateScript` and the
    /// toolbox's `StorageLimits` use. Checked, never allocated.
    static let maximumByteCount = 1_000_000_000

    static func payToPublicKeyHash(_ address: Address) throws -> Script {
        try Script.payToPublicKeyHash(address, maximumByteCount: maximumByteCount)
    }

    static func payToPublicKeyHash(_ address: String) throws -> Script {
        try payToPublicKeyHash(try Address(address))
    }

    static func appending(_ extra: Script, to base: Script) throws -> Script {
        try Script(bytes: base.bytes + extra.bytes, maximumByteCount: maximumByteCount)
    }
}
