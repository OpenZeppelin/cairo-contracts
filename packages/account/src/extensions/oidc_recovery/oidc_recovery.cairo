// SPDX-License-Identifier: MIT
// OpenZeppelin Contracts for Cairo v4.0.1
// (account/src/extensions/oidc_recovery/oidc_recovery.cairo)

/// # OIDC Recovery Component
///
/// Installs an account's first owner and authorizes subsequent recovery through SNIP-36 proof
/// facts. The host must initialize AccountComponent with the zero key and run this component's
/// initializer in the constructor. The initializer runs at most once: it reverts once an identity
/// has been enrolled or retired or the recovery nonce or owner generation has advanced.
///
/// Hosts must use this component's key setters exclusively. Do not embed the AccountComponent
/// key setters or mixin, or call AccountComponent's internal key setter from the host. Hosts
/// must invalidate authorizations and emit Upgraded on every class replacement. Hosts may only
/// change OIDC recovery storage through this component. Delegated authority must bind the
/// generation and must never authorize owner management, verifier changes, retirement or class
/// replacement. On networks that allow transactions in block zero, the account must be
/// activated after that block.
#[starknet::component]
pub mod OidcRecoveryComponent {
    use core::num::traits::Zero;
    use core::poseidon::poseidon_hash_span;
    use openzeppelin_interfaces::accounts::{IPublicKey, IPublicKeyCamel};
    use openzeppelin_interfaces::oidc_recovery::{
        IOIDC_RECOVERY_ID, IOidcRecovery, IOidcRecoveryVerifierDispatcher,
        IOidcRecoveryVerifierDispatcherTrait, PendingRecovery, RecoveryState,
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
    use crate::account::AccountComponent::InternalTrait as AccountInternalTrait;
    use crate::extensions::oidc_recovery::storage_utils::{PendingMetadata, RecoveryCounters};
    use crate::utils::is_valid_stark_signature;

    #[storage]
    pub struct Storage {
        // Preserve these storage member names and types across upgrades.
        pub OidcRecovery_identity: felt252,
        pub OidcRecovery_verifier: ContractAddress,
        pub OidcRecovery_counters: RecoveryCounters,
        pub OidcRecovery_pending_key: felt252,
        pub OidcRecovery_replaced_key: felt252,
        pub OidcRecovery_pending_metadata: PendingMetadata,
    }

    #[event]
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub enum Event {
        OidcOwnerRecovered: OidcOwnerRecovered,
        OidcRecoveryQueued: OidcRecoveryQueued,
        OidcRecoveryCanceled: OidcRecoveryCanceled,
        OidcRecoveryInvalidated: OidcRecoveryInvalidated,
        OidcVerifierChanged: OidcVerifierChanged,
        OidcRecoveryRetired: OidcRecoveryRetired,
    }

    /// An immediate or finalized recovery installed this key at the new owner generation.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct OidcOwnerRecovered {
        #[key]
        pub new_key: felt252,
        pub generation: u64,
    }

    /// A recovery for this key can first be finalized at `ready_at`.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct OidcRecoveryQueued {
        #[key]
        pub new_key: felt252,
        pub ready_at: u64,
    }

    /// A pending recovery was cleared before finalization.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct OidcRecoveryCanceled {
        #[key]
        pub new_key: felt252,
    }

    /// The recovery nonce advanced outside `recover_owner`, invalidating earlier proofs.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct OidcRecoveryInvalidated {
        pub recovery_nonce: u64,
        pub anchor_block: u64,
    }

    /// The owner selected the verifier for subsequent proofs and epoch checks.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct OidcVerifierChanged {
        #[key]
        pub new_verifier: ContractAddress,
    }

    /// The owner permanently disabled recovery for this identity.
    #[derive(Drop, Debug, PartialEq, starknet::Event)]
    pub struct OidcRecoveryRetired {}

    pub mod Errors {
        pub const INVALID_IDENTITY: felt252 = 'OidcRecovery: invalid identity';
        pub const INVALID_VERIFIER: felt252 = 'OidcRecovery: invalid verifier';
        pub const RECOVERY_RETIRED: felt252 = 'OidcRecovery: retired';
        pub const INVALID_NEW_KEY: felt252 = 'OidcRecovery: invalid new key';
        pub const NO_PROOF_FACTS: felt252 = 'OidcRecovery: no proof facts';
        pub const MALFORMED_PROOF_FACTS: felt252 = 'OidcRecovery: malformed facts';
        pub const FACT_MISMATCH: felt252 = 'OidcRecovery: fact mismatch';
        pub const TOKEN_EXPIRED: felt252 = 'OidcRecovery: token expired';
        pub const PROOF_TOO_OLD: felt252 = 'OidcRecovery: proof too old';
        pub const INVALID_ACCEPTANCE: felt252 = 'OidcRecovery: bad acceptance';
        pub const NO_PENDING_RECOVERY: felt252 = 'OidcRecovery: nothing pending';
        pub const RECOVERY_NOT_READY: felt252 = 'OidcRecovery: not ready';
        pub const RECOVERY_EXPIRED: felt252 = 'OidcRecovery: expired';
        pub const REVOKED_SINCE_QUEUED: felt252 = 'OidcRecovery: revoked';
        pub const STALE_PENDING_RECOVERY: felt252 = 'OidcRecovery: stale pending';
        pub const ANCHOR_NOT_AVAILABLE: felt252 = 'OidcRecovery: anchor missing';
        pub const INVALID_CONFIG: felt252 = 'OidcRecovery: invalid config';
        pub const ALREADY_INITIALIZED: felt252 = 'OidcRecovery: initialized';
    }

    const MAX_CONFIG_SECONDS: u64 = 0x100000000;

    /// The delay and finalization window in seconds and the maximum proof age in blocks.
    /// A zero delay enables immediate recovery.
    pub trait ImmutableConfig {
        /// Seconds to wait before replacing an installed owner.
        const RECOVERY_DELAY: u64;
        /// Seconds after readiness during which anyone can finalize, including both endpoints.
        const FINALIZE_WINDOW: u64;
        /// Maximum age of the authenticated base block, inclusive.
        const MAX_PROOF_AGE_BLOCKS: u64;

        /// Requires a delay of at most 2^32 seconds, a finalization window of 1 to 2^32
        /// seconds and a maximum proof age of at least ten blocks. Size the window and proof
        /// age for the target network's block cadence, proving time and submission latency.
        fn validate() {
            assert(Self::RECOVERY_DELAY <= MAX_CONFIG_SECONDS, Errors::INVALID_CONFIG);
            assert(
                0 < Self::FINALIZE_WINDOW && Self::FINALIZE_WINDOW <= MAX_CONFIG_SECONDS,
                Errors::INVALID_CONFIG,
            );
            // The protocol only admits base blocks at least ten blocks behind.
            assert(Self::MAX_PROOF_AGE_BLOCKS >= 10, Errors::INVALID_CONFIG);
        }
    }

    #[derive(Copy, Drop)]
    struct RecoveryRequest {
        current_key: felt252,
        new_key: felt252,
        anchor: felt252,
        valid_until: u64,
        epoch: u64,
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

    #[embeddable_as(OidcRecoveryImpl)]
    impl OidcRecovery<
        TContractState,
        +HasComponent<TContractState>,
        impl Account: AccountComponent::HasComponent<TContractState>,
        +SRC5Component::HasComponent<TContractState>,
        impl Immutable: ImmutableConfig,
        +Drop<TContractState>,
    > of IOidcRecovery<ComponentState<TContractState>> {
        /// Consumes a proof and either installs the key immediately or queues its installation.
        fn recover_owner(
            ref self: ComponentState<TContractState>,
            new_key: felt252,
            valid_until: u64,
            acceptance: Span<felt252>,
        ) {
            self._recover_owner(new_key, valid_until, acceptance);
        }

        /// Installs the queued key within its inclusive window while the verifier epoch
        /// and the key being replaced are current.
        fn finalize_recovery(ref self: ComponentState<TContractState>, new_key: felt252) {
            self._finalize_recovery(new_key);
        }

        /// Requires a self-call. Invalidates outstanding recovery authorizations even when
        /// no recovery is queued.
        fn cancel_recovery(ref self: ComponentState<TContractState>) {
            let account = get_dep_component!(@self, Account);
            account.assert_only_self();
            self._invalidate_authorizations();
        }

        /// Requires a self-call. Invalidates existing authorizations before switching verifiers.
        fn set_verifier(ref self: ComponentState<TContractState>, new_verifier: ContractAddress) {
            let account = get_dep_component!(@self, Account);
            account.assert_only_self();
            self._set_verifier(new_verifier);
        }

        /// Requires a self-call. Permanently disables recovery, preserving the installed key.
        fn retire_recovery(ref self: ComponentState<TContractState>) {
            let account = get_dep_component!(@self, Account);
            account.assert_only_self();
            self._retire_recovery();
        }

        /// Returns the enrolled identity, live verifier, generation, nonce and anchor block.
        fn recovery_state(self: @ComponentState<TContractState>) -> RecoveryState {
            let RecoveryCounters {
                generation, recovery_nonce, anchor_block,
            } = self.OidcRecovery_counters.read();
            RecoveryState {
                identity: self.OidcRecovery_identity.read(),
                verifier: self.OidcRecovery_verifier.read(),
                generation,
                recovery_nonce,
                anchor_block,
            }
        }

        /// Returns all zeros for an empty queue. Expired and revoked entries remain visible.
        fn pending_recovery(self: @ComponentState<TContractState>) -> PendingRecovery {
            let new_key = self.OidcRecovery_pending_key.read();
            if new_key == 0 {
                return Default::default();
            }
            let PendingMetadata { ready_at, epoch } = self.OidcRecovery_pending_metadata.read();
            PendingRecovery {
                new_key,
                replaced_key: self.OidcRecovery_replaced_key.read(),
                ready_at,
                expires_at: ready_at + Immutable::FINALIZE_WINDOW,
                epoch,
            }
        }
    }

    #[embeddable_as(PublicKeyImpl)]
    impl PublicKey<
        TContractState,
        +HasComponent<TContractState>,
        impl Account: AccountComponent::HasComponent<TContractState>,
        +SRC5Component::HasComponent<TContractState>,
        impl Immutable: ImmutableConfig,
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
        impl Immutable: ImmutableConfig,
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
        /// Enrolls a nonzero identity and registers `IOIDC_RECOVERY_ID` after validating the
        /// immutable configuration. The host must call this from its constructor.
        ///
        /// Requirements:
        ///
        /// - The identity, recovery nonce and owner generation are all zero, so the component was
        ///   never enrolled, retired or rotated. Retirement always advances the nonce.
        /// - `identity` and `verifier` are nonzero.
        /// - The immutable configuration is valid.
        fn initializer(
            ref self: ComponentState<TContractState>, identity: felt252, verifier: ContractAddress,
        ) {
            let counters = self.OidcRecovery_counters.read();
            assert(
                self.OidcRecovery_identity.read() == 0
                    && counters.recovery_nonce == 0
                    && counters.generation == 0,
                Errors::ALREADY_INITIALIZED,
            );
            assert(identity != 0, Errors::INVALID_IDENTITY);
            assert(!verifier.is_zero(), Errors::INVALID_VERIFIER);
            Immutable::validate();
            self.OidcRecovery_identity.write(identity);
            self.OidcRecovery_verifier.write(verifier);
            let mut src5 = get_dep_component_mut!(ref self, SRC5);
            src5.register_interface(IOIDC_RECOVERY_ID);
        }
    }

    #[generate_trait]
    pub impl InternalImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Account: AccountComponent::HasComponent<TContractState>,
        +SRC5Component::HasComponent<TContractState>,
        impl Immutable: ImmutableConfig,
        +Drop<TContractState>,
    > of InternalTrait<TContractState> {
        /// Checks the live epoch and anchor before accepting a proof and consuming its nonce.
        /// Anyone may relay a valid proof with the proposed signer's acceptance.
        fn _recover_owner(
            ref self: ComponentState<TContractState>,
            new_key: felt252,
            valid_until: u64,
            acceptance: Span<felt252>,
        ) {
            let epoch = self.revocation_epoch();
            let state = self.recovery_state();
            let current_key = self.current_key();
            // Resolve the latest anchor even when a later recovery check would fail.
            let anchor = resolve_anchor(state.anchor_block);
            assert(state.identity != 0, Errors::RECOVERY_RETIRED);
            assert_valid_new_key(current_key, new_key);
            let request = RecoveryRequest { current_key, new_key, anchor, valid_until, epoch };
            assert_valid_proof::<Immutable>(state, request, acceptance);

            self.advance_recovery_nonce();
            if current_key == 0 || Immutable::RECOVERY_DELAY == 0 {
                let generation = self._rotate_owner(new_key);
                self.emit(OidcOwnerRecovered { new_key, generation });
            } else {
                self.queue_recovery(new_key, current_key, epoch);
            }
        }

        /// Installs the named replacement if its epoch, incumbent key and time window still match.
        /// Anyone may finalize. A successful finalization consumes the entry without canceling it.
        fn _finalize_recovery(ref self: ComponentState<TContractState>, new_key: felt252) {
            let epoch = self.revocation_epoch();
            let pending_key = self.OidcRecovery_pending_key.read();
            assert(pending_key != 0 && pending_key == new_key, Errors::NO_PENDING_RECOVERY);
            let pending = self.OidcRecovery_pending_metadata.read();
            assert(epoch == pending.epoch, Errors::REVOKED_SINCE_QUEUED);
            assert(
                self.OidcRecovery_replaced_key.read() == self.current_key(),
                Errors::STALE_PENDING_RECOVERY,
            );
            let ready_at = pending.ready_at;
            let now = get_block_timestamp();
            assert(ready_at <= now, Errors::RECOVERY_NOT_READY);
            assert(now <= ready_at + Immutable::FINALIZE_WINDOW, Errors::RECOVERY_EXPIRED);
            self.clear_pending();
            let generation = self._rotate_owner(new_key);
            self.emit(OidcOwnerRecovered { new_key, generation });
        }

        /// Changes the verifier for an active enrollment and emits `OidcVerifierChanged`.
        /// The caller must authorize the change. The new verifier must be nonzero.
        fn _set_verifier(ref self: ComponentState<TContractState>, new_verifier: ContractAddress) {
            assert(self.OidcRecovery_identity.read() != 0, Errors::RECOVERY_RETIRED);
            assert(!new_verifier.is_zero(), Errors::INVALID_VERIFIER);
            self._invalidate_authorizations();
            self.OidcRecovery_verifier.write(new_verifier);
            self.emit(OidcVerifierChanged { new_verifier });
        }

        /// Permanently disables active recovery and emits `OidcRecoveryRetired`.
        /// The caller must authorize retirement.
        fn _retire_recovery(ref self: ComponentState<TContractState>) {
            assert(self.OidcRecovery_identity.read() != 0, Errors::RECOVERY_RETIRED);
            self._invalidate_authorizations();
            self.OidcRecovery_identity.write(0);
            self.emit(OidcRecoveryRetired {});
        }

        /// Installs a distinct, nonzero key. The caller must authorize and validate the change.
        /// Clears any pending recovery before emitting the signer events. Returns the new
        /// generation.
        fn _rotate_owner(ref self: ComponentState<TContractState>, new_key: felt252) -> u64 {
            self.cancel_pending();
            let current_key = self.current_key();
            let mut account = get_dep_component_mut!(ref self, Account);
            account._replace_public_key(current_key, new_key);
            let mut counters = self.OidcRecovery_counters.read();
            counters.generation += 1;
            counters.anchor_block = get_block_number();
            self.OidcRecovery_counters.write(counters);
            counters.generation
        }

        /// Emits `OidcRecoveryCanceled` for any pending entry, then advances the nonce and
        /// anchor and emits `OidcRecoveryInvalidated`. The caller must authorize this operation,
        /// including when using it before replacing the class.
        fn _invalidate_authorizations(ref self: ComponentState<TContractState>) {
            let (recovery_nonce, anchor_block) = self.advance_recovery_nonce();
            self.emit(OidcRecoveryInvalidated { recovery_nonce, anchor_block });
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
    pub(crate) impl RecoveryImpl<
        TContractState,
        +HasComponent<TContractState>,
        impl Immutable: ImmutableConfig,
        +Drop<TContractState>,
    > of RecoveryTrait<TContractState> {
        // Read the epoch before any other checks or writes. Only the verifier address is
        // needed before the external call.
        fn revocation_epoch(self: @ComponentState<TContractState>) -> u64 {
            IOidcRecoveryVerifierDispatcher { contract_address: self.OidcRecovery_verifier.read() }
                .revocation_epoch()
        }

        // Consume one nonce even when the queue is empty. The caller emits the transition event.
        fn advance_recovery_nonce(ref self: ComponentState<TContractState>) -> (u64, u64) {
            self.cancel_pending();
            let mut counters = self.OidcRecovery_counters.read();
            counters.recovery_nonce += 1;
            counters.anchor_block = get_block_number();
            self.OidcRecovery_counters.write(counters);
            (counters.recovery_nonce, counters.anchor_block)
        }

        // The proof has already been consumed. Give each replacement a full delay and
        // check that both endpoints fit before writing any part of the new entry.
        fn queue_recovery(
            ref self: ComponentState<TContractState>,
            new_key: felt252,
            replaced_key: felt252,
            epoch: u64,
        ) {
            let ready_at = get_block_timestamp() + Immutable::RECOVERY_DELAY;
            let _expires_at = ready_at + Immutable::FINALIZE_WINDOW;
            self.OidcRecovery_pending_key.write(new_key);
            self.OidcRecovery_replaced_key.write(replaced_key);
            self.OidcRecovery_pending_metadata.write(PendingMetadata { ready_at, epoch });
            self.emit(OidcRecoveryQueued { new_key, ready_at });
        }

        fn cancel_pending(ref self: ComponentState<TContractState>) {
            let new_key = self.OidcRecovery_pending_key.read();
            if new_key != 0 {
                self.clear_pending();
                self.emit(OidcRecoveryCanceled { new_key });
            }
        }

        fn clear_pending(ref self: ComponentState<TContractState>) {
            self.OidcRecovery_pending_key.write(0);
            self.OidcRecovery_replaced_key.write(0);
            self.OidcRecovery_pending_metadata.write(Default::default());
        }
    }

    // Check the envelope, message, expiry, proof age and new-key acceptance in that order.
    fn assert_valid_proof<impl Immutable: ImmutableConfig>(
        state: RecoveryState, request: RecoveryRequest, acceptance: Span<felt252>,
    ) {
        let tx_info = get_execution_info().unbox().tx_info.unbox();
        let facts = parse_proof_facts(tx_info.proof_facts);
        let chain_id = tx_info.chain_id;
        let account = get_contract_address().into();
        let expected = expected_fact(state, request, chain_id, account);
        assert(has_message_hash(facts.message_hashes, expected), Errors::FACT_MISMATCH);
        assert(get_block_timestamp() < request.valid_until, Errors::TOKEN_EXPIRED);
        let current_block = get_block_number();
        assert(
            facts.base_block <= current_block && current_block
                - facts.base_block <= Immutable::MAX_PROOF_AGE_BLOCKS,
            Errors::PROOF_TOO_OLD,
        );
        let digest = poseidon_hash_span(
            array![
                'OZ_OIDC_ACCEPT_V1', chain_id, account, state.generation.into(),
                state.recovery_nonce.into(), request.current_key, request.new_key,
            ]
                .span(),
        );
        assert(
            is_valid_stark_signature(digest, request.new_key, acceptance),
            Errors::INVALID_ACCEPTANCE,
        );
    }

    fn parse_proof_facts(mut proof_facts: Span<felt252>) -> ProofFacts {
        assert(!proof_facts.is_empty(), Errors::NO_PROOF_FACTS);
        let facts: ProofFacts = Serde::deserialize(ref proof_facts)
            .expect(Errors::MALFORMED_PROOF_FACTS);
        assert(
            proof_facts.is_empty()
                && facts.program_variant == 'VIRTUAL_SNOS'
                && facts.output_version == 'VIRTUAL_SNOS0',
            Errors::MALFORMED_PROOF_FACTS,
        );
        facts
    }

    // Reconstruct the V1 message from live state, including the verifier as the sender.
    fn expected_fact(
        state: RecoveryState, request: RecoveryRequest, chain_id: felt252, account: felt252,
    ) -> felt252 {
        let RecoveryRequest { current_key, new_key, anchor, valid_until, epoch } = request;
        poseidon_hash_span(
            array![
                state.verifier.into(), 0, 11, 'OZ_OIDC_REC_V1', chain_id, account, state.identity,
                state.generation.into(), state.recovery_nonce.into(), current_key, new_key, anchor,
                valid_until.into(), epoch.into(),
            ]
                .span(),
        )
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
