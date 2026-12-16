#[starknet::contract(account)]
pub mod OidcRecoveryAccountV2Mock {
    use core::num::traits::Zero;
    use openzeppelin_account::AccountComponent;
    use openzeppelin_account::extensions::{OidcRecoveryComponent, SRC9Component};
    use openzeppelin_interfaces::oidc_recovery::IOidcRecovery;
    use openzeppelin_interfaces::upgrades::IUpgradeable;
    use openzeppelin_introspection::src5::SRC5Component;
    use openzeppelin_upgrades::UpgradeableComponent;
    use starknet::{ClassHash, ContractAddress};

    component!(path: AccountComponent, storage: account, event: AccountEvent);
    component!(path: SRC5Component, storage: src5, event: SRC5Event);
    component!(path: SRC9Component, storage: src9, event: SRC9Event);
    component!(path: UpgradeableComponent, storage: upgradeable, event: UpgradeableEvent);
    component!(path: OidcRecoveryComponent, storage: oidc_recovery, event: OidcRecoveryEvent);
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use crate::OidcRecoveryAccountUpgradeable::OidcRecoveryConfig;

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

    // The component's setters are the only exposed owner-key setters.
    #[abi(embed_v0)]
    impl PublicKeyImpl = OidcRecoveryComponent::PublicKeyImpl<ContractState>;
    #[abi(embed_v0)]
    impl PublicKeyCamelImpl =
        OidcRecoveryComponent::PublicKeyCamelImpl<ContractState>;
    #[abi(embed_v0)]
    impl OidcRecoveryImpl = OidcRecoveryComponent::OidcRecoveryImpl<ContractState>;
    impl OidcRecoveryInternalImpl = OidcRecoveryComponent::InternalImpl<ContractState>;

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
        pub oidc_recovery: OidcRecoveryComponent::Storage,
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
        OidcRecoveryEvent: OidcRecoveryComponent::Event,
    }

    #[external(v0)]
    fn revision(self: @ContractState) -> (u64, u64, felt252) {
        let nonce = self.oidc_recovery.recovery_state().recovery_nonce;
        let queued_key = self.oidc_recovery.pending_recovery().new_key;
        (2, nonce, queued_key)
    }

    #[external(v0)]
    fn grant_delegate(ref self: ContractState, delegate: ContractAddress) {
        self.account.assert_only_self();
        let generation = self.oidc_recovery.recovery_state().generation;
        self.delegate.write(delegate);
        self.delegated_generation.write(generation);
    }

    #[external(v0)]
    fn write_delegated_value(ref self: ContractState, value: felt252) {
        let caller = starknet::get_caller_address();
        assert(!caller.is_zero() && caller == self.delegate.read(), 'Mock: wrong delegate');
        let generation = self.oidc_recovery.recovery_state().generation;
        assert(self.delegated_generation.read() == generation, 'Mock: stale delegation');
        self.delegated_value.write(value);
    }

    #[abi(embed_v0)]
    impl UpgradeableImpl of IUpgradeable<ContractState> {
        fn upgrade(ref self: ContractState, new_class_hash: ClassHash) {
            // Upgrades require an owner-authorized self-call.
            self.account.assert_only_self();
            // Invalidate before replacing the class and emitting Upgraded.
            self.oidc_recovery._invalidate_authorizations();
            self.upgradeable.upgrade(new_class_hash);
        }
    }
}
