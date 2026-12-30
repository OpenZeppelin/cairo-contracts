// SPDX-License-Identifier: MIT
// OpenZeppelin Contracts for Cairo v4.0.1
// (presets/src/falcon_512_shake_direct_account.cairo)

/// # Falcon512ShakeDirectAccount Preset
///
/// OpenZeppelin's upgradeable Falcon-512 account using SHAKE-256 hash-to-point and on-chain
/// polynomial-product recomputation. Supports outside execution by implementing SRC9.
/// Its public-key and signature formats are contract-specific encodings for the FALCON submission
/// verification relation, rather than FN-DSA (FIPS 206) encodings.
///
/// WARNING: Upgrades must preserve the Falcon key layout and encoding. The hint Falcon preset
/// shares this layout; Standard and Eth account presets require an explicit storage migration.
/// Class replacement alone can leave the account unable to validate transactions.
///
/// Upgrading away from this class leaves `Falcon512Account_public_key` in storage. A later
/// upgrade back to either Falcon preset restores that key's sole control without another
/// acceptance signature, unless `set_public_key` follows `upgrade` in the same multicall.
/// Migrating from `AccountUpgradeable` or `EthAccountUpgradeable` likewise leaves the previous
/// public key in storage, where an upgrade back to that class makes it active again. Review the
/// stored key before authorizing an upgrade back.
#[starknet::contract(account)]
pub mod Falcon512ShakeDirectAccountUpgradeable {
    use openzeppelin_account::extensions::SRC9Component;
    use openzeppelin_account::{Falcon512AccountComponent, Falcon512ShakeDirectVerifier};
    use openzeppelin_interfaces::upgrades::IUpgradeable;
    use openzeppelin_introspection::src5::SRC5Component;
    use openzeppelin_upgrades::UpgradeableComponent;
    use starknet::ClassHash;

    component!(path: Falcon512AccountComponent, storage: account, event: AccountEvent);
    component!(path: SRC5Component, storage: src5, event: SRC5Event);
    component!(path: SRC9Component, storage: src9, event: SRC9Event);
    component!(path: UpgradeableComponent, storage: upgradeable, event: UpgradeableEvent);

    // Falcon512Account Mixin
    #[abi(embed_v0)]
    pub(crate) impl Falcon512AccountMixinImpl =
        Falcon512AccountComponent::Falcon512AccountMixinImpl<
            ContractState, Falcon512ShakeDirectVerifier,
        >;
    impl Falcon512AccountInternalImpl = Falcon512AccountComponent::InternalImpl<ContractState>;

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
        pub account: Falcon512AccountComponent::Storage,
        #[substorage(v0)]
        pub src5: SRC5Component::Storage,
        #[substorage(v0)]
        pub src9: SRC9Component::Storage,
        #[substorage(v0)]
        pub upgradeable: UpgradeableComponent::Storage,
    }

    #[event]
    #[derive(Drop, starknet::Event)]
    enum Event {
        #[flat]
        AccountEvent: Falcon512AccountComponent::Event,
        #[flat]
        SRC5Event: SRC5Component::Event,
        #[flat]
        SRC9Event: SRC9Component::Event,
        #[flat]
        UpgradeableEvent: UpgradeableComponent::Event,
    }

    /// Initializes the account with a nonzero, canonical 29-felt NTT-domain Falcon-512 public key.
    /// Transform coefficient-domain keys before packing and verify key usability before deployment.
    /// The constructor checks only the key encoding; generate the key with a conforming Falcon-512
    /// key-generation implementation.
    #[constructor]
    pub fn constructor(ref self: ContractState, public_key: Array<felt252>) {
        self.account.initializer::<Falcon512ShakeDirectVerifier>(public_key);
        self.src9.initializer();
    }

    #[abi(embed_v0)]
    impl UpgradeableImpl of IUpgradeable<ContractState> {
        fn upgrade(ref self: ContractState, new_class_hash: ClassHash) {
            self.account.assert_only_self();
            self.upgradeable.upgrade(new_class_hash);
        }
    }
}
