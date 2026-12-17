/// What a credential field accepts before it is saved to Keychain.
enum CredentialFormat: Equatable, Sendable {
    case plain

    /// Why `value` cannot be saved, or nil when it can.
    func problem(with value: String) -> String? {
        switch self {
        case .plain:
            nil
        }
    }

    /// The mask shown for a stored `value`, or nil when it is empty.
    func mask(of value: String) -> CredentialMask? {
        switch self {
        case .plain:
            CredentialMask(value: value)
        }
    }
}
