// SPDX-License-Identifier: MIT
// OpenZeppelin Contracts for Cairo v4.0.1 (oidc/src/registry.cairo)

use garaga::signatures::rsa::RSA2048PublicKey;

/// Read-only ABI of the verifier's pinned issuer-key registry.
///
/// Both getters must be read-only, make no external call, and return the same value for every
/// caller and transaction at a given committed state.
#[starknet::interface]
pub trait IJwkRegistryReader<TState> {
    /// Returns the active RSA modulus for the canonical issuer and signed key identifier.
    /// The registry implementation must reject inactive or unknown bindings with `UNKNOWN_KID`.
    ///
    /// Only the modulus is returned and the verifier fixes the exponent at 65537, so the registry
    /// must validate the provider's original JWK at ingestion: `kty` is `RSA`, the modulus is odd
    /// and exactly 2048 bits, and the exponent is exactly 65537.
    fn get_key(self: @TState, iss: ByteArray, kid: ByteArray) -> RSA2048PublicKey;
    /// Returns the global epoch. The registry must preserve it across upgrades, advance it
    /// on emergency revocation, and keep it steady during routine key additions and retirement.
    fn revocation_count(self: @TState) -> u64;
}
