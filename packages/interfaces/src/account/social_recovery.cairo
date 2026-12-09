// SPDX-License-Identifier: MIT
// OpenZeppelin Contracts for Cairo v4.0.1 (interfaces/src/account/social_recovery.cairo)

use starknet::ContractAddress;

/// SRC5 interface ID for ISocialRecovery.
pub const ISOCIAL_RECOVERY_ID: felt252 =
    0x3ebdadc1e96b4e5e0aa351d0b203acc1e3f859be41a39d5416b462c7270af4f;

/// Permissionless owner recovery and owner-authorized management for a single-key account.
#[starknet::interface]
pub trait ISocialRecovery<TState> {
    /// Anyone may submit a matching proof fact before `valid_until` with the new key's
    /// two-felt acceptance signature. First installation and zero-delay recovery emit
    /// `SocialOwnerRecovered`. Delayed recovery replaces any unfinalized pending entry, ready or
    /// expired, and emits `SocialRecoveryQueued` with its earliest finalization time.
    fn recover_owner(
        ref self: TState, new_key: felt252, valid_until: u64, acceptance: Span<felt252>,
    );
    /// Anyone may install the named queued key within its inclusive window while its generation
    /// and verifier epoch are current. Emits `SocialOwnerRecovered`.
    fn finalize_recovery(ref self: TState, new_key: felt252);
    /// Clears the queue and invalidates outstanding recovery authorizations; the owner key stays
    /// installed. Only callable by the account itself.
    fn cancel_recovery(ref self: TState);
    /// Permanently disables social recovery. Only callable by the account itself.
    fn retire_recovery(ref self: TState);
    /// Returns `(identity, generation, recovery_nonce, anchor_block)`.
    fn recovery_state(self: @TState) -> (felt252, u64, u64, u64);
    /// Returns `(new_key, ready_at, expires_at, epoch)`, all zero when nothing is queued.
    /// Expired and revoked entries remain visible until cleared or replaced.
    fn pending_recovery(self: @TState) -> (felt252, u64, u64, u64);
}

/// Authenticates a Google recovery token for the pinned executor and exposes the live settlement
/// epoch.
#[starknet::interface]
pub trait IOidcRecoveryVerifier<TState> {
    /// Verifies a Google RS256 ID token and emits the V1 recovery message to L1 address zero.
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
