// SPDX-License-Identifier: MIT
// OpenZeppelin Contracts for Cairo v4.0.1 (interfaces/src/account/oidc_recovery.cairo)

use starknet::ContractAddress;

/// SRC5 interface ID for IOidcRecovery.
pub const IOIDC_RECOVERY_ID: felt252 =
    0x253512fb0420d5083db205880e771bb02f2b8ba8660d33ca2b269ad9c99633a;

/// Current recovery configuration and authorization state. A zero identity means recovery
/// is disabled. The verifier is the live address, which can differ from the deployment address.
#[derive(Copy, Drop, Debug, PartialEq, Serde)]
pub struct RecoveryState {
    pub identity: felt252,
    pub verifier: ContractAddress,
    pub generation: u64,
    pub recovery_nonce: u64,
    pub anchor_block: u64,
}

/// A replacement of `replaced_key` by `new_key` authorized at the given revocation epoch.
/// Both timestamps are inclusive. Every field is zero when no recovery is queued.
#[derive(Copy, Drop, Debug, PartialEq, Serde, Default)]
pub struct PendingRecovery {
    pub new_key: felt252,
    pub replaced_key: felt252,
    pub ready_at: u64,
    pub expires_at: u64,
    pub epoch: u64,
}

/// Permissionless owner recovery and owner-authorized management for a single-key account.
///
/// `recover_owner` advances the nonce and emits `OidcOwnerRecovered` or `OidcRecoveryQueued`.
/// All other nonce advances emit `OidcRecoveryInvalidated` with the new nonce and anchor block.
/// If an operation discards a pending entry, it first emits `OidcRecoveryCanceled` with its key.
#[starknet::interface]
pub trait IOidcRecovery<TState> {
    /// Anyone may submit a matching proof fact before `valid_until` with the new key's
    /// two-felt acceptance signature. First installation and zero-delay recovery emit
    /// `OidcOwnerRecovered`. Delayed recovery replaces any unfinalized pending entry, ready or
    /// expired, and emits `OidcRecoveryQueued` with its earliest finalization time.
    fn recover_owner(
        ref self: TState, new_key: felt252, valid_until: u64, acceptance: Span<felt252>,
    );
    /// Anyone may install the named queued key within its inclusive window while the replaced
    /// key and verifier epoch are current. Emits `OidcOwnerRecovered`.
    fn finalize_recovery(ref self: TState, new_key: felt252);
    /// Clears the queue and invalidates outstanding recovery authorizations; the owner key stays
    /// installed. Only callable by the account itself.
    fn cancel_recovery(ref self: TState);
    /// Requires a self-call and a nonzero verifier while recovery is active. Clears the queue,
    /// invalidates outstanding authorizations and emits `OidcVerifierChanged`.
    fn set_verifier(ref self: TState, new_verifier: ContractAddress);
    /// Permanently disables OIDC recovery. Only callable by the account itself.
    fn retire_recovery(ref self: TState);
    /// Returns the identity, current verifier and authorization state.
    fn recovery_state(self: @TState) -> RecoveryState;
    /// Returns the entry with expiry derived from readiness and the finalization window,
    /// or all zeros when nothing is queued.
    /// Expired and revoked entries remain visible until cleared or replaced.
    fn pending_recovery(self: @TState) -> PendingRecovery;
}

/// Authenticates an RS256 ID token for the pinned executor and exposes the live settlement epoch.
#[starknet::interface]
pub trait IOidcRecoveryVerifier<TState> {
    /// Returns the issuer-key registry fixed at deployment.
    fn registry(self: @TState) -> ContractAddress;
    /// Returns the only executor allowed to call `prove_oidc_recovery`, fixed at deployment.
    fn executor(self: @TState) -> ContractAddress;
    /// Verifies an RS256 ID token and emits the V1 recovery message to L1 address zero.
    /// Callable only by the pinned executor; prove it locally through that executor and never
    /// send this calldata to an RPC for submission, simulation or fee estimation. Treat every
    /// recipient of a first-mode proof as potentially able to learn the token and pepper; the
    /// settlement data reveals neither.
    /// Pass the two base64url segments as issued and the 864-felt RSA witness without the
    /// appended message from Garaga's calldata builder.
    fn prove_oidc_recovery(
        ref self: TState,
        header_b64: ByteArray,
        payload_b64: ByteArray,
        signature_with_hint: Span<felt252>,
        pepper: felt252,
        account: ContractAddress,
        generation: u64,
        recovery_nonce: u64,
        current_key: felt252,
        new_key: felt252,
        anchor: felt252,
        blinder: felt252,
    );
    /// Returns the pinned registry's current revocation epoch.
    fn revocation_epoch(self: @TState) -> u64;
}

/// RSA-2048 modulus in the wire format of Garaga 1.1.0's `RSA2048PublicKey`.
///
/// Six 384-bit chunks each occupy four 96-bit limbs, least significant first at both levels.
/// The fixed array serializes as 24 felts without a length prefix. Readers must check the limb
/// bounds, including the 32-bit limit on limb 21 and zero padding in limbs 22 and 23.
#[derive(Copy, Drop, Serde)]
pub struct Rsa2048Modulus {
    pub chunks: [[felt252; 4]; 6],
}

/// Read-only ABI of the verifier's pinned issuer-key registry.
///
/// Both getters must be read-only, make no external call, and return the same value for every
/// caller and transaction at a given committed state.
#[starknet::interface]
pub trait IJwkRegistryReader<TState> {
    /// Returns the active RSA modulus for the normalized issuer and signed key identifier.
    /// The registry implementation must reject inactive or unknown bindings with `UNKNOWN_KID`.
    ///
    /// Only the modulus is returned and the verifier fixes the exponent at 65537, so the registry
    /// must validate the provider's original JWK at ingestion. The `kty` must be `RSA`, the modulus
    /// odd and exactly 2048 bits, and the exponent exactly 65537.
    fn get_key(self: @TState, iss: ByteArray, kid: ByteArray) -> Rsa2048Modulus;
    /// Returns the global epoch. The registry must preserve it across upgrades, advance it
    /// on emergency revocation, and keep it steady during routine key additions and retirement.
    fn revocation_count(self: @TState) -> u64;
}
