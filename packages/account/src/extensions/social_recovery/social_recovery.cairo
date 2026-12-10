// SPDX-License-Identifier: MIT
// OpenZeppelin Contracts for Cairo v4.0.1
// (account/src/extensions/social_recovery/social_recovery.cairo)

/// # Social Recovery Component
///
/// Installs an account's first owner and authorizes subsequent recovery through SNIP-36 proof
/// facts. The host must initialize AccountComponent with the zero key and run this component's
/// initializer in the constructor. The initializer runs at most once: it reverts once an identity
/// has been enrolled or retired or the recovery nonce or owner generation has advanced.
///
/// Hosts must use this component's key setters exclusively. Do not embed the AccountComponent
/// key setters or mixin, or call AccountComponent's internal key setter from the host. Hosts
/// must invalidate authorizations and emit Upgraded on every class replacement. Hosts may only
/// change social storage through this component. Delegated authority must bind the generation
/// and must never authorize owner management, retirement, or class replacement. On networks that
/// allow transactions in block zero, the account must be activated after that block.
#[starknet::component]
pub mod SocialRecoveryComponent {
    use core::num::traits::Zero;
    use core::poseidon::poseidon_hash_span;
    use openzeppelin_interfaces::accounts::{IPublicKey, IPublicKeyCamel};
    use openzeppelin_interfaces::social_recovery::{
        IOidcRecoveryVerifierDispatcher, IOidcRecoveryVerifierDispatcherTrait, ISOCIAL_RECOVERY_ID,
        ISocialRecovery,
    };
    use openzeppelin_introspection::src5::SRC5Component;
    use openzeppelin_introspection::src5::SRC5Component::InternalTrait as SRC5InternalTrait;
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use starknet::syscalls::get_block_hash_syscall;
    use starknet::{
        ContractAddress, get_block_number, get_block_timestamp, get_contract_address,
        get_execution_info,
    };
    use crate::AccountComponent;
    use crate::account::AccountComponent::{InternalTrait as AccountInternalTrait, OwnerRemoved};
    use crate::utils::is_valid_stark_signature;

    #[storage]
    pub struct Storage {
        // Preserve these storage member names and types across upgrades.
        pub SocialRecovery_identity: felt252,
        pub SocialRecovery_generation: u64,
        pub SocialRecovery_recovery_nonce: u64,
        pub SocialRecovery_anchor_block: u64,
        pub SocialRecovery_pending_key: felt252,
        pub SocialRecovery_pending_ready_at: u64,
        pub SocialRecovery_pending_generation: u64,
        pub SocialRecovery_pending_epoch: u64,
    }

    #[event]
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub enum Event {
        SocialOwnerRecovered: SocialOwnerRecovered,
        SocialRecoveryQueued: SocialRecoveryQueued,
        SocialRecoveryCanceled: SocialRecoveryCanceled,
        SocialRecoveryRetired: SocialRecoveryRetired,
    }

    /// An immediate or finalized recovery installed this key at the new owner generation.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct SocialOwnerRecovered {
        #[key]
        pub new_key: felt252,
        pub generation: u64,
    }

    /// A recovery for this key can first be finalized at `ready_at`.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct SocialRecoveryQueued {
        #[key]
        pub new_key: felt252,
        pub ready_at: u64,
    }

    /// A pending recovery was cleared before finalization.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct SocialRecoveryCanceled {}

    /// The owner permanently disabled recovery for this identity.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct SocialRecoveryRetired {}

    pub mod Errors {
        pub const RECOVERY_RETIRED: felt252 = 'SocialRecovery: retired';
        pub const INVALID_NEW_KEY: felt252 = 'SocialRecovery: invalid new key';
        pub const NO_PROOF_FACTS: felt252 = 'SocialRecovery: no proof facts';
        pub const MALFORMED_PROOF_FACTS: felt252 = 'SocialRecovery: malformed facts';
        pub const FACT_MISMATCH: felt252 = 'SocialRecovery: fact mismatch';
        pub const TOKEN_EXPIRED: felt252 = 'SocialRecovery: token expired';
        pub const PROOF_TOO_OLD: felt252 = 'SocialRecovery: proof too old';
        pub const INVALID_ACCEPTANCE: felt252 = 'SocialRecovery: bad acceptance';
        pub const NO_PENDING_RECOVERY: felt252 = 'SocialRecovery: nothing pending';
        pub const RECOVERY_NOT_READY: felt252 = 'SocialRecovery: not ready';
        pub const RECOVERY_EXPIRED: felt252 = 'SocialRecovery: expired';
        pub const REVOKED_SINCE_QUEUED: felt252 = 'SocialRecovery: revoked';
        pub const STALE_PENDING_RECOVERY: felt252 = 'SocialRecovery: stale pending';
        pub const ANCHOR_NOT_AVAILABLE: felt252 = 'SocialRecovery: anchor missing';
        pub const INVALID_CONFIG: felt252 = 'SocialRecovery: invalid config';
        pub const ALREADY_INITIALIZED: felt252 = 'SocialRecovery: initialized';
    }

    const MAX_CONFIG_SECONDS: u64 = 0x100000000;

    /// The fixed verifier address, the delay and finalization window in seconds, and the maximum
    /// proof age in blocks. A zero delay enables immediate recovery.
    pub trait ImmutableConfig {
        /// Verifier that emitted the recovery message and supplies the current epoch.
        const VERIFIER: ContractAddress;
        /// Seconds to wait before replacing an installed owner.
        const RECOVERY_DELAY: u64;
        /// Seconds after readiness during which anyone can finalize, including both endpoints.
        const FINALIZE_WINDOW: u64;
        /// Maximum age of the authenticated base block, inclusive.
        const MAX_PROOF_AGE_BLOCKS: u64;

        /// Requires a nonzero verifier address, a delay at most 2^32 seconds, a finalization
        /// window of 1 to 2^32 seconds, and a maximum proof age of at least ten blocks. These are
        /// only what the check rejects: size the window and the proof age for the target
        /// network's block cadence, proving time and submission latency.
        fn validate() {
            assert(!Self::VERIFIER.is_zero(), Errors::INVALID_CONFIG);
            assert(Self::RECOVERY_DELAY <= MAX_CONFIG_SECONDS, Errors::INVALID_CONFIG);
            assert(
                0 < Self::FINALIZE_WINDOW && Self::FINALIZE_WINDOW <= MAX_CONFIG_SECONDS,
                Errors::INVALID_CONFIG,
            );
            // The protocol only admits base blocks at least ten blocks behind.
            assert(Self::MAX_PROOF_AGE_BLOCKS >= 10, Errors::INVALID_CONFIG);
        }
    }

    #[derive(Drop, Serde)]
    struct ProofFacts {
        proof_version: felt252,
        program_variant: felt252,
        program_hash: felt252,
        output_version: felt252,
        base_block: u64,
        base_block_hash: felt252,
        config_hash: felt252,
        message_hashes: Span<felt252>,
    }

    #[embeddable_as(SocialRecoveryImpl)]
    impl SocialRecovery<
        TContractState,
        +HasComponent<TContractState>,
        impl Account: AccountComponent::HasComponent<TContractState>,
        +SRC5Component::HasComponent<TContractState>,
        impl Immutable: ImmutableConfig,
        +Drop<TContractState>,
    > of ISocialRecovery<ComponentState<TContractState>> {
        /// Consumes a proof and either installs the key immediately or queues its installation.
        fn recover_owner(
            ref self: ComponentState<TContractState>,
            new_key: felt252,
            valid_until: u64,
            acceptance: Span<felt252>,
        ) {
            // Use the live epoch. Make the sole external call before reading state.
            let verifier = IOidcRecoveryVerifierDispatcher {
                contract_address: Immutable::VERIFIER,
            };
            let epoch = verifier.revocation_epoch();

            let (identity, generation, recovery_nonce, anchor_block) = self.recovery_state();
            let current_key = self.current_key();
            // Resolve the latest anchor even when a later recovery check would fail.
            let anchor = resolve_anchor(anchor_block);
            assert(identity != 0, Errors::RECOVERY_RETIRED);
            assert_valid_new_key(current_key, new_key);

            // Reconstruct the V1 message from live state and check the whole envelope.
            let tx_info = get_execution_info().unbox().tx_info.unbox();
            let mut proof_facts = tx_info.proof_facts;
            assert(!proof_facts.is_empty(), Errors::NO_PROOF_FACTS);
            let facts: ProofFacts = Serde::deserialize(ref proof_facts)
                .expect(Errors::MALFORMED_PROOF_FACTS);
            assert(
                proof_facts.is_empty()
                    && facts.program_variant == 'VIRTUAL_SNOS'
                    && facts.output_version == 'VIRTUAL_SNOS0',
                Errors::MALFORMED_PROOF_FACTS,
            );
            let chain_id = tx_info.chain_id;
            let account = get_contract_address().into();
            let expected_fact = poseidon_hash_span(
                array![
                    Immutable::VERIFIER.into(), 0, 11, 'OZ_OIDC_REC_V1', chain_id, account,
                    identity, generation.into(), recovery_nonce.into(), current_key, new_key,
                    anchor, valid_until.into(), epoch.into(),
                ]
                    .span(),
            );
            assert(has_message_hash(facts.message_hashes, expected_fact), Errors::FACT_MISMATCH);

            // The expiry is exclusive and the upper age bound is inclusive.
            let now = get_block_timestamp();
            assert(now < valid_until, Errors::TOKEN_EXPIRED);
            let current_block = get_block_number();
            assert(
                facts.base_block <= current_block && current_block
                    - facts.base_block <= Immutable::MAX_PROOF_AGE_BLOCKS,
                Errors::PROOF_TOO_OLD,
            );
            // Require possession of the proposed signer in the recovery signing domain.
            let digest = poseidon_hash_span(
                array![
                    'OZ_SOCIAL_ACCEPT_V1', chain_id, account, generation.into(),
                    recovery_nonce.into(), current_key, new_key,
                ]
                    .span(),
            );
            assert(
                is_valid_stark_signature(digest, new_key, acceptance), Errors::INVALID_ACCEPTANCE,
            );

            // Consume once. A replacement gets a full delay and fresh epoch.
            self._invalidate_authorizations();
            if current_key == 0 || Immutable::RECOVERY_DELAY == 0 {
                let new_generation = self._rotate_owner(new_key);
                self.emit(SocialOwnerRecovered { new_key, generation: new_generation });
            } else {
                let ready_at = now + Immutable::RECOVERY_DELAY;
                // Check the derived expiry before committing any pending entry.
                let _expires_at = ready_at + Immutable::FINALIZE_WINDOW;
                self.SocialRecovery_pending_key.write(new_key);
                self.SocialRecovery_pending_ready_at.write(ready_at);
                self.SocialRecovery_pending_generation.write(generation);
                self.SocialRecovery_pending_epoch.write(epoch);
                self.emit(SocialRecoveryQueued { new_key, ready_at });
            }
        }

        /// Installs the named queued key within its inclusive window while its registry epoch
        /// and owner generation are current.
        fn finalize_recovery(ref self: ComponentState<TContractState>, new_key: felt252) {
            // Make the sole external call before reading any account state.
            let verifier = IOidcRecoveryVerifierDispatcher {
                contract_address: Immutable::VERIFIER,
            };
            let epoch = verifier.revocation_epoch();

            // Check the entry, epoch, generation, and time in that order.
            let pending_key = self.SocialRecovery_pending_key.read();
            assert(pending_key != 0 && pending_key == new_key, Errors::NO_PENDING_RECOVERY);
            assert(epoch == self.SocialRecovery_pending_epoch.read(), Errors::REVOKED_SINCE_QUEUED);
            let generation = self.SocialRecovery_generation.read();
            assert(
                self.SocialRecovery_pending_generation.read() == generation,
                Errors::STALE_PENDING_RECOVERY,
            );
            let ready_at = self.SocialRecovery_pending_ready_at.read();
            let now = get_block_timestamp();
            assert(ready_at <= now, Errors::RECOVERY_NOT_READY);
            assert(now <= ready_at + Immutable::FINALIZE_WINDOW, Errors::RECOVERY_EXPIRED);
            self.clear_pending();
            let new_generation = self._rotate_owner(new_key);
            self.emit(SocialOwnerRecovered { new_key, generation: new_generation });
        }

        /// Requires a self-call. Invalidates outstanding recovery authorizations even when
        /// no recovery is queued.
        fn cancel_recovery(ref self: ComponentState<TContractState>) {
            let account = get_dep_component!(@self, Account);
            account.assert_only_self();
            // Invalidate immediately, even if the queue is empty.
            self._invalidate_authorizations();
        }

        /// Requires a self-call. Permanently disables social recovery while preserving the
        /// installed key. Reverts if recovery is already retired.
        fn retire_recovery(ref self: ComponentState<TContractState>) {
            let account = get_dep_component!(@self, Account);
            account.assert_only_self();
            assert(self.SocialRecovery_identity.read() != 0, Errors::RECOVERY_RETIRED);
            self._invalidate_authorizations();
            self.SocialRecovery_identity.write(0);
            self.emit(SocialRecoveryRetired {});
        }

        /// Returns the identity, generation, recovery nonce and anchor block.
        fn recovery_state(self: @ComponentState<TContractState>) -> (felt252, u64, u64, u64) {
            (
                self.SocialRecovery_identity.read(),
                self.SocialRecovery_generation.read(),
                self.SocialRecovery_recovery_nonce.read(),
                self.SocialRecovery_anchor_block.read(),
            )
        }

        /// Returns the stored queue entry, including ones past expiry or under an outdated epoch.
        fn pending_recovery(self: @ComponentState<TContractState>) -> (felt252, u64, u64, u64) {
            // The empty queue is all zero. Compute the expiry only for a stored entry.
            let pending_key = self.SocialRecovery_pending_key.read();
            if pending_key == 0 {
                return (0, 0, 0, 0);
            }
            let ready_at = self.SocialRecovery_pending_ready_at.read();
            (
                pending_key,
                ready_at,
                ready_at + Immutable::FINALIZE_WINDOW,
                self.SocialRecovery_pending_epoch.read(),
            )
        }
    }

    #[embeddable_as(PublicKeyImpl)]
    impl PublicKey<
        TContractState,
        +HasComponent<TContractState>,
        impl Account: AccountComponent::HasComponent<TContractState>,
        +SRC5Component::HasComponent<TContractState>,
        +Drop<TContractState>,
    > of IPublicKey<ComponentState<TContractState>> {
        /// Returns the current owner key.
        fn get_public_key(self: @ComponentState<TContractState>) -> felt252 {
            self.current_key()
        }

        /// Rotates to a distinct, nonzero key on an owner-authorized self-call with the new key's
        /// standard account ownership-acceptance signature. Clears any pending recovery.
        fn set_public_key(
            ref self: ComponentState<TContractState>,
            new_public_key: felt252,
            signature: Span<felt252>,
        ) {
            let account = get_dep_component!(@self, Account);
            account.assert_only_self();
            let current_key = self.current_key();
            assert_valid_new_key(current_key, new_public_key);
            account.assert_valid_new_owner(current_key, new_public_key, signature);
            self._rotate_owner(new_public_key);
        }
    }

    #[embeddable_as(PublicKeyCamelImpl)]
    impl PublicKeyCamel<
        TContractState,
        +HasComponent<TContractState>,
        +AccountComponent::HasComponent<TContractState>,
        +SRC5Component::HasComponent<TContractState>,
        +Drop<TContractState>,
    > of IPublicKeyCamel<ComponentState<TContractState>> {
        /// Returns the current owner key.
        fn getPublicKey(self: @ComponentState<TContractState>) -> felt252 {
            PublicKey::get_public_key(self)
        }

        /// Rotates the key using the same authorization as the snake-case entry point.
        fn setPublicKey(
            ref self: ComponentState<TContractState>,
            newPublicKey: felt252,
            signature: Span<felt252>,
        ) {
            PublicKey::set_public_key(ref self, newPublicKey, signature);
        }
    }

    #[generate_trait]
    pub impl Initializer<
        TContractState,
        +HasComponent<TContractState>,
        impl SRC5: SRC5Component::HasComponent<TContractState>,
        impl Immutable: ImmutableConfig,
        +Drop<TContractState>,
    > of InitializerTrait<TContractState> {
        /// Enrolls a nonzero identity and registers `ISOCIAL_RECOVERY_ID` after validating the
        /// immutable configuration. The host must call this from its constructor.
        ///
        /// Requirements:
        ///
        /// - The identity, recovery nonce and owner generation are all zero, so the component was
        ///   never enrolled, retired or rotated. Retirement always advances the nonce.
        /// - `identity` is nonzero.
        /// - The immutable configuration is valid.
        fn initializer(ref self: ComponentState<TContractState>, identity: felt252) {
            assert(
                self.SocialRecovery_identity.read() == 0
                    && self.SocialRecovery_recovery_nonce.read() == 0
                    && self.SocialRecovery_generation.read() == 0,
                Errors::ALREADY_INITIALIZED,
            );
            assert(identity != 0, Errors::RECOVERY_RETIRED);
            Immutable::validate();
            self.SocialRecovery_identity.write(identity);
            let mut src5 = get_dep_component_mut!(ref self, SRC5);
            src5.register_interface(ISOCIAL_RECOVERY_ID);
        }
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Account: AccountComponent::HasComponent<TContractState>,
        +SRC5Component::HasComponent<TContractState>,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// Installs a distinct, nonzero key. The caller must authorize and validate the change.
        /// Clears any pending recovery before emitting the signer events. Returns the new
        /// generation.
        fn _rotate_owner(ref self: ComponentState<TContractState>, new_key: felt252) -> u64 {
            self.cancel_pending();
            let mut account = get_dep_component_mut!(ref self, Account);
            let old = account.Account_public_key.read();
            account.emit(OwnerRemoved { removed_owner_guid: old });
            account._set_public_key(new_key);
            let new_generation = self.SocialRecovery_generation.read() + 1;
            self.SocialRecovery_generation.write(new_generation);
            self.SocialRecovery_anchor_block.write(get_block_number());
            new_generation
        }

        /// Clears pending recovery and advances the nonce and anchor. The caller must authorize
        /// this operation, including when using it before replacing the class.
        fn _invalidate_authorizations(ref self: ComponentState<TContractState>) {
            // Even with no pending entry, consume one recovery nonce.
            self.cancel_pending();
            self.SocialRecovery_recovery_nonce.write(self.SocialRecovery_recovery_nonce.read() + 1);
            self.SocialRecovery_anchor_block.write(get_block_number());
        }
    }

    #[generate_trait]
    impl AccountKeyImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Account: AccountComponent::HasComponent<TContractState>,
        +Drop<TContractState>,
    > of AccountKeyTrait<TContractState> {
        fn current_key(self: @ComponentState<TContractState>) -> felt252 {
            let account = get_dep_component!(self, Account);
            account.Account_public_key.read()
        }
    }

    #[generate_trait]
    impl PendingImpl<
        TContractState, +HasComponent<TContractState>, +Drop<TContractState>,
    > of PendingTrait<TContractState> {
        fn cancel_pending(ref self: ComponentState<TContractState>) {
            if self.SocialRecovery_pending_key.read() != 0 {
                self.clear_pending();
                self.emit(SocialRecoveryCanceled {});
            }
        }

        fn clear_pending(ref self: ComponentState<TContractState>) {
            self.SocialRecovery_pending_key.write(0);
            self.SocialRecovery_pending_ready_at.write(0);
            self.SocialRecovery_pending_generation.write(0);
            self.SocialRecovery_pending_epoch.write(0);
        }
    }

    fn assert_valid_new_key(current_key: felt252, new_key: felt252) {
        assert(new_key != 0 && new_key != current_key, Errors::INVALID_NEW_KEY);
    }

    fn has_message_hash(message_hashes: Span<felt252>, expected_fact: felt252) -> bool {
        for hash in message_hashes {
            if *hash == expected_fact {
                return true;
            }
        }
        false
    }

    fn resolve_anchor(anchor_block: u64) -> felt252 {
        if anchor_block == 0 {
            return 0;
        }
        let anchor = get_block_hash_syscall(anchor_block).expect(Errors::ANCHOR_NOT_AVAILABLE);
        assert(anchor != 0, Errors::ANCHOR_NOT_AVAILABLE);
        anchor
    }
}
