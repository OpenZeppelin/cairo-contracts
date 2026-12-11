// SPDX-License-Identifier: MIT
// OpenZeppelin Contracts for Cairo v4.0.1 (presets/src/oidc_recovery_account.cairo)

/// # OIDC Recovery Account Preset
///
/// An upgradeable Stark account with SRC9 outside execution and proof-authorized owner recovery.
/// Deploy through the UDC with the identity as both salt and constructor calldata and with
/// `not_from_zero = false`. Until the first recovery installs an owner, native validation and
/// SRC9 reject all signatures.
#[starknet::contract(account)]
pub mod OidcRecoveryAccountUpgradeable {
    use openzeppelin_account::AccountComponent;
    use openzeppelin_account::extensions::oidc_recovery::OidcRecoveryComponent::ImmutableConfig;
    use openzeppelin_account::extensions::{OidcRecoveryComponent, SRC9Component};
    use openzeppelin_interfaces::upgrades::IUpgradeable;
    use openzeppelin_introspection::src5::SRC5Component;
    use openzeppelin_upgrades::UpgradeableComponent;
    use starknet::{ClassHash, ContractAddress};

    component!(path: AccountComponent, storage: account, event: AccountEvent);
    component!(path: SRC5Component, storage: src5, event: SRC5Event);
    component!(path: SRC9Component, storage: src9, event: SRC9Event);
    component!(path: UpgradeableComponent, storage: upgradeable, event: UpgradeableEvent);
    component!(path: OidcRecoveryComponent, storage: oidc_recovery, event: OidcRecoveryEvent);

    /// Development placeholder. Replace with the deployed immutable V1 verifier before declaring
    /// the enrollment class.
    pub const OIDC_RECOVERY_VERIFIER_PLACEHOLDER: ContractAddress = 'OZ_OIDC_VERIFIER_PLACEHOLDER'
        .try_into()
        .unwrap();

    /// Delays subsequent recovery by 48 hours with a seven-day finalization window and caps
    /// proof age at 1,000 blocks.
    pub impl OidcRecoveryConfig of ImmutableConfig {
        const VERIFIER: ContractAddress = OIDC_RECOVERY_VERIFIER_PLACEHOLDER;
        const RECOVERY_DELAY: u64 = 172800;
        const FINALIZE_WINDOW: u64 = 604800;
        const MAX_PROOF_AGE_BLOCKS: u64 = 1000;
    }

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
    impl OidcRecoveryInitializer = OidcRecoveryComponent::Initializer<ContractState>;
    impl OidcRecoveryInternalImpl = OidcRecoveryComponent::InternalImpl<ContractState>;

    // SRC9
    #[abi(embed_v0)]
    impl OutsideExecutionV2Impl =
        SRC9Component::OutsideExecutionV2Impl<ContractState>;
    impl OutsideExecutionInternalImpl = SRC9Component::InternalImpl<ContractState>;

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

    /// Enrolls a nonzero identity and emits `OwnerAdded(0)` while awaiting the first proof.
    #[constructor]
    pub fn constructor(ref self: ContractState, identity: felt252) {
        // Constructor-only initialization with no signer installed.
        self.account.initializer(0);
        self.src9.initializer();
        self.oidc_recovery.initializer(identity);
    }

    #[abi(embed_v0)]
    impl UpgradeableImpl of IUpgradeable<ContractState> {
        /// Requires an owner-authorized self-call. Clears queued recovery and invalidates prior
        /// proofs before class replacement emits `Upgraded`.
        fn upgrade(ref self: ContractState, new_class_hash: ClassHash) {
            // Upgrades require an owner-authorized self-call.
            self.account.assert_only_self();
            // Invalidate before replacing the class and emitting Upgraded.
            self.oidc_recovery._invalidate_authorizations();
            self.upgradeable.upgrade(new_class_hash);
        }
    }
}
