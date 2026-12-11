use starknet::ContractAddress;

pub const MOCK_VERIFIER: ContractAddress = 'MOCK_OIDC_VERIFIER'.try_into().unwrap();

#[starknet::contract]
pub mod OidcRecoveryVerifierMock {
    use openzeppelin_interfaces::oidc_recovery::IOidcRecoveryVerifier;
    use starknet::ContractAddress;
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};

    #[storage]
    struct Storage {
        epoch: u64,
        should_fail: bool,
    }

    #[abi(embed_v0)]
    impl VerifierImpl of IOidcRecoveryVerifier<ContractState> {
        fn prove_oidc_recovery(
            ref self: ContractState,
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
        ) {
            panic!("Mock only serves revocation_epoch");
        }

        fn revocation_epoch(self: @ContractState) -> u64 {
            assert(!self.should_fail.read(), 'Mock: epoch unavailable');
            self.epoch.read()
        }
    }

    #[external(v0)]
    fn set_epoch(ref self: ContractState, epoch: u64) {
        self.epoch.write(epoch);
    }

    #[external(v0)]
    fn set_epoch_unavailable(ref self: ContractState) {
        self.should_fail.write(true);
    }
}

#[starknet::contract(account)]
#[with_components(Account, SRC5, SRC9)]
pub mod OidcRecoveryMock {
    use core::num::traits::Zero;
    use openzeppelin_account::extensions::OidcRecoveryComponent;
    use openzeppelin_account::extensions::oidc_recovery::OidcRecoveryComponent::ImmutableConfig;
    use starknet::ContractAddress;
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use super::MOCK_VERIFIER;

    component!(path: OidcRecoveryComponent, storage: oidc_recovery, event: OidcRecoveryEvent);

    impl Config of ImmutableConfig {
        const VERIFIER: ContractAddress = MOCK_VERIFIER;
        const RECOVERY_DELAY: u64 = 0;
        const FINALIZE_WINDOW: u64 = 0x100000000;
        const MAX_PROOF_AGE_BLOCKS: u64 = 10;
    }

    #[abi(embed_v0)]
    impl SRC6Impl = AccountComponent::SRC6Impl<ContractState>;
    #[abi(embed_v0)]
    impl SRC5Impl = SRC5Component::SRC5Impl<ContractState>;
    #[abi(embed_v0)]
    impl OidcRecoveryImpl = OidcRecoveryComponent::OidcRecoveryImpl<ContractState>;
    #[abi(embed_v0)]
    impl PublicKeyImpl = OidcRecoveryComponent::PublicKeyImpl<ContractState>;
    #[abi(embed_v0)]
    impl PublicKeyCamelImpl =
        OidcRecoveryComponent::PublicKeyCamelImpl<ContractState>;
    impl OidcRecoveryInitializer = OidcRecoveryComponent::Initializer<ContractState>;

    #[storage]
    struct Storage {
        #[substorage(v0)]
        oidc_recovery: OidcRecoveryComponent::Storage,
        delegate: ContractAddress,
        delegated_generation: u64,
        delegated_value: felt252,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    enum Event {
        #[flat]
        OidcRecoveryEvent: OidcRecoveryComponent::Event,
    }

    #[constructor]
    fn constructor(ref self: ContractState, identity: felt252) {
        self.account.initializer(0);
        self.src9.initializer();
        self.oidc_recovery.initializer(identity);
    }

    // Test fixture for a narrowly scoped grant. Delegates can only write the mock's own value.
    #[external(v0)]
    fn grant_delegate(ref self: ContractState, delegate: ContractAddress) {
        self.account.assert_only_self();
        let (_, generation, _, _) = self.oidc_recovery.recovery_state();
        self.delegate.write(delegate);
        self.delegated_generation.write(generation);
    }

    #[external(v0)]
    fn write_delegated_value(ref self: ContractState, value: felt252) {
        let caller = starknet::get_caller_address();
        assert(!caller.is_zero() && caller == self.delegate.read(), 'Mock: wrong delegate');
        let (_, generation, _, _) = self.oidc_recovery.recovery_state();
        assert(self.delegated_generation.read() == generation, 'Mock: stale delegation');
        self.delegated_value.write(value);
    }
}
