#[starknet::contract(account)]
pub mod SocialAccountV2Mock {
    use core::num::traits::Zero;
    use openzeppelin_account::AccountComponent;
    use openzeppelin_account::extensions::{SRC9Component, SocialRecoveryComponent};
    use openzeppelin_interfaces::social_recovery::ISocialRecovery;
    use openzeppelin_interfaces::upgrades::IUpgradeable;
    use openzeppelin_introspection::src5::SRC5Component;
    use openzeppelin_upgrades::UpgradeableComponent;
    use starknet::{ClassHash, ContractAddress};

    component!(path: AccountComponent, storage: account, event: AccountEvent);
    component!(path: SRC5Component, storage: src5, event: SRC5Event);
    component!(path: SRC9Component, storage: src9, event: SRC9Event);
    component!(path: UpgradeableComponent, storage: upgradeable, event: UpgradeableEvent);
    component!(path: SocialRecoveryComponent, storage: social_recovery, event: SocialRecoveryEvent);
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use crate::SocialAccountUpgradeable::SocialRecoveryConfig;

    // No deploy-account validation. Preserve native execution and signature rules.
    #[abi(embed_v0)]
    impl SRC6Impl = AccountComponent::SRC6Impl<ContractState>;
    #[abi(embed_v0)]
    impl SRC6CamelOnlyImpl = AccountComponent::SRC6CamelOnlyImpl<ContractState>;
    #[abi(embed_v0)]
    impl DeclarerImpl = AccountComponent::DeclarerImpl<ContractState>;
    impl AccountInternalImpl = AccountComponent::InternalImpl<ContractState>;

    #[abi(embed_v0)]
    impl SRC5Impl = SRC5Component::SRC5Impl<ContractState>;

    // The social setters are the only exposed owner-key setters.
    #[abi(embed_v0)]
    impl PublicKeyImpl = SocialRecoveryComponent::PublicKeyImpl<ContractState>;
    #[abi(embed_v0)]
    impl PublicKeyCamelImpl =
        SocialRecoveryComponent::PublicKeyCamelImpl<ContractState>;
    #[abi(embed_v0)]
    impl SocialRecoveryImpl =
        SocialRecoveryComponent::SocialRecoveryImpl<ContractState>;
    impl SocialRecoveryInternalImpl = SocialRecoveryComponent::InternalImpl<ContractState>;

    // SRC9
    #[abi(embed_v0)]
    impl OutsideExecutionV2Impl =
        SRC9Component::OutsideExecutionV2Impl<ContractState>;

    // Upgradeable
    impl UpgradeableInternalImpl = UpgradeableComponent::InternalImpl<ContractState>;

    #[storage]
    pub struct Storage {
        #[substorage(v0)]
        pub account: AccountComponent::Storage,
        #[substorage(v0)]
        pub src5: SRC5Component::Storage,
        #[substorage(v0)]
        pub src9: SRC9Component::Storage,
        #[substorage(v0)]
        pub upgradeable: UpgradeableComponent::Storage,
        #[substorage(v0)]
        pub social_recovery: SocialRecoveryComponent::Storage,
        delegate: ContractAddress,
        delegated_generation: u64,
        delegated_value: felt252,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    enum Event {
        #[flat]
        AccountEvent: AccountComponent::Event,
        #[flat]
        SRC5Event: SRC5Component::Event,
        #[flat]
        SRC9Event: SRC9Component::Event,
        #[flat]
        UpgradeableEvent: UpgradeableComponent::Event,
        #[flat]
        SocialRecoveryEvent: SocialRecoveryComponent::Event,
    }

    #[external(v0)]
    fn revision(self: @ContractState) -> (u64, u64, felt252) {
        let (_, _, nonce, _) = self.social_recovery.recovery_state();
        let (queued_key, _, _, _) = self.social_recovery.pending_recovery();
        (2, nonce, queued_key)
    }

    #[external(v0)]
    fn grant_delegate(ref self: ContractState, delegate: ContractAddress) {
        self.account.assert_only_self();
        let (_, generation, _, _) = self.social_recovery.recovery_state();
        self.delegate.write(delegate);
        self.delegated_generation.write(generation);
    }

    #[external(v0)]
    fn write_delegated_value(ref self: ContractState, value: felt252) {
        let caller = starknet::get_caller_address();
        assert(!caller.is_zero() && caller == self.delegate.read(), 'Mock: wrong delegate');
        let (_, generation, _, _) = self.social_recovery.recovery_state();
        assert(self.delegated_generation.read() == generation, 'Mock: stale delegation');
        self.delegated_value.write(value);
    }

    #[abi(embed_v0)]
    impl UpgradeableImpl of IUpgradeable<ContractState> {
        fn upgrade(ref self: ContractState, new_class_hash: ClassHash) {
            // Upgrades require an owner-authorized self-call.
            self.account.assert_only_self();
            // Invalidate before replacing the class and emitting Upgraded.
            self.social_recovery._invalidate_authorizations();
            self.upgradeable.upgrade(new_class_hash);
        }
    }
}
