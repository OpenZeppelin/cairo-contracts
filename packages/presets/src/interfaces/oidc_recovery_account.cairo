use openzeppelin_interfaces::oidc_recovery::{PendingRecovery, RecoveryState};
use openzeppelin_interfaces::src9::OutsideExecution;
use starknet::account::Call;
use starknet::{ClassHash, ContractAddress};

/// Complete external interface for the upgradeable OIDC recovery account.
#[starknet::interface]
pub trait OidcRecoveryAccountUpgradeableABI<TState> {
    // ISRC6
    /// Executes calls in order when invoked directly by the protocol with a valid version.
    fn __execute__(self: @TState, calls: Array<Call>);
    /// Validates an invoke transaction against the installed Stark key.
    fn __validate__(self: @TState, calls: Array<Call>) -> felt252;
    /// Returns `VALIDATED` for a valid two-felt signature from the installed key, or zero.
    fn is_valid_signature(self: @TState, hash: felt252, signature: Array<felt252>) -> felt252;

    // ISRC5
    /// Returns whether the account reports support for the SRC5 interface ID.
    fn supports_interface(self: @TState, interface_id: felt252) -> bool;

    // ISRC9
    /// Executes an SRC9 v2 request signed by the installed key and consumes its nonce.
    fn execute_from_outside_v2(
        ref self: TState, outside_execution: OutsideExecution, signature: Span<felt252>,
    ) -> Array<Span<felt252>>;
    /// Returns whether the given SRC9 nonce is unused.
    fn is_valid_outside_execution_nonce(self: @TState, nonce: felt252) -> bool;

    // IDeclarer
    /// Validates a declare transaction against the installed Stark key.
    fn __validate_declare__(self: @TState, class_hash: felt252) -> felt252;

    // IPublicKey
    /// Returns the installed Stark key, or zero before first installation.
    fn get_public_key(self: @TState) -> felt252;
    /// Rotates the key on an owner-authorized self-call with the new key's standard account
    /// ownership-acceptance signature. Clears any pending recovery.
    fn set_public_key(ref self: TState, new_public_key: felt252, signature: Span<felt252>);

    // ISRC6CamelOnly
    /// Compatibility alias for `is_valid_signature`.
    fn isValidSignature(self: @TState, hash: felt252, signature: Array<felt252>) -> felt252;

    // IPublicKeyCamel
    /// Compatibility alias for `get_public_key`.
    fn getPublicKey(self: @TState) -> felt252;
    /// Compatibility alias for `set_public_key`.
    fn setPublicKey(ref self: TState, newPublicKey: felt252, signature: Span<felt252>);

    // IOidcRecovery
    /// Accepts a matching recovery proof fact and a new-key signature before `valid_until`.
    /// Installs the first key immediately or queues a replacement.
    fn recover_owner(
        ref self: TState, new_key: felt252, valid_until: u64, acceptance: Span<felt252>,
    );
    /// Installs the named queued key within its window if the replaced key and epoch still match.
    fn finalize_recovery(ref self: TState, new_key: felt252);
    /// Requires a self-call. Clears the queue and invalidates outstanding proof authorizations.
    fn cancel_recovery(ref self: TState);
    /// Requires a self-call and a nonzero address. Invalidates outstanding proofs and queued
    /// recovery before changing the verifier. Reverts if recovery is retired.
    fn set_verifier(ref self: TState, new_verifier: ContractAddress);
    /// Requires a self-call. Permanently disables OIDC recovery and preserves the installed key.
    fn retire_recovery(ref self: TState);
    /// Returns the identity, current verifier and authorization state.
    fn recovery_state(self: @TState) -> RecoveryState;
    /// Returns the queued entry or all zeros for an empty queue.
    /// Expired and revoked entries remain visible until replaced or cleared.
    fn pending_recovery(self: @TState) -> PendingRecovery;

    // IUpgradeable
    /// Replaces the class on an owner-authorized self-call after invalidating recovery proofs.
    /// Emits `Upgraded` on success.
    fn upgrade(ref self: TState, new_class_hash: ClassHash);
}
