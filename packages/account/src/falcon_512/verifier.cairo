// SPDX-License-Identifier: MIT
// OpenZeppelin Contracts for Cairo v4.0.1 (account/src/falcon_512/verifier.cairo)

/// Verification strategy used by `Falcon512AccountComponent`.
pub trait Falcon512SignatureVerifier {
    /// Returns whether `signature` authenticates `message_hash` under `public_key`.
    fn verify(message_hash: felt252, public_key: Span<felt252>, signature: Span<felt252>) -> bool;

    /// Returns whether the packed public key has the required canonical encoding.
    /// Supplied strategies also reject the all-zero key.
    ///
    /// The check covers only the encoding and does not prove key ownership. It cannot establish
    /// that the key came from Falcon key generation, so it accepts structurally weak keys such as
    /// the constant polynomial `h = 110`, for which anyone can compute valid signatures without a
    /// private key. Public keys must be produced by a conforming Falcon-512 key-generation
    /// implementation.
    fn is_valid_public_key(public_key: Span<felt252>) -> bool;
}
