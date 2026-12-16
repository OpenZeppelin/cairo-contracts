// SPDX-License-Identifier: MIT
// OpenZeppelin Contracts for Cairo v4.0.1 (oidc/src/tests/common.cairo)

use core::array::ArrayTrait;
use openzeppelin_interfaces::oidc_recovery::Rsa2048Modulus;
use openzeppelin_testing::declare_and_deploy_at;
use snforge_std::fs::{FileTrait, read_txt};
use snforge_std::{
    start_cheat_caller_address, start_cheat_chain_id, start_cheat_resource_bounds, start_cheat_tip,
    start_cheat_transaction_version,
};
use starknet::account::Call;
use starknet::{ContractAddress, ResourcesBounds};
use crate::executor::{IProverExecutorDispatcher, IProverExecutorDispatcherTrait};
use crate::verifier::Transition;

pub const VERIFIER: ContractAddress = 876;
pub const REGISTRY: ContractAddress = 877;
pub const EXECUTOR: ContractAddress = 878;

pub fn fixture(name: ByteArray) -> Span<felt252> {
    read_txt(@FileTrait::new(format!("tests/vectors/{}.txt", name))).span()
}

#[derive(Drop, Serde)]
pub struct Token {
    pub header: ByteArray,
    pub payload: ByteArray,
    pub witness: Span<felt252>,
}

pub fn token(name: ByteArray) -> Token {
    let mut words = fixture(name);
    let result = Serde::deserialize(ref words).unwrap();
    assert!(words.is_empty());
    result
}

pub fn modulus() -> Rsa2048Modulus {
    let mut words = fixture("modulus");
    Serde::deserialize(ref words).unwrap()
}

pub fn replace_word(words: Span<felt252>, index: usize, new_value: felt252) -> Span<felt252> {
    let mut result = array![];
    result.append_span(words.slice(0, index));
    result.append(new_value);
    result.append_span(words.slice(index + 1, words.len() - index - 1));
    result.span()
}

pub fn transition(anchor: felt252) -> Transition {
    let (generation, recovery_nonce, current_key) = if anchor == 0 {
        (0, 0, 0)
    } else {
        (2, 3, 5)
    };
    Transition {
        chain: 83, account: 123, generation, recovery_nonce, current_key, new_key: 7, anchor,
    }
}

pub fn calldata(token: @Token, t: Transition, pepper: felt252) -> Span<felt252> {
    let mut out = array![];
    token.serialize(ref out);
    out
        .append_span(
            array![
                pepper, t.account, t.generation.into(), t.recovery_nonce.into(), t.current_key,
                t.new_key, t.anchor, 19
            ]
                .span(),
        );
    out.span()
}

pub fn deploy() {
    deploy_with_verifier_at(VERIFIER);
}

/// Deploys the registry and executor, pins both in the verifier at `verifier`, then sets a valid
/// virtual transaction context for the executor.
pub fn deploy_with_verifier_at(verifier: ContractAddress) {
    let mut args = array![24];
    args.append_span(fixture("modulus"));
    args.append(24);
    args.append_span(fixture("other_modulus"));
    args.append(37);
    declare_and_deploy_at("MockRegistry", REGISTRY, args);
    declare_and_deploy_at("ProverExecutor", EXECUTOR, array![]);
    declare_and_deploy_at(
        "OidcRecoveryVerifier", verifier, array![REGISTRY.into(), EXECUTOR.into()],
    );
    start_cheat_chain_id(verifier, 83);
    start_cheat_transaction_version(EXECUTOR, 3);
    start_cheat_caller_address(EXECUTOR, 0.try_into().unwrap());
    start_cheat_tip(EXECUTOR, 0);
    start_cheat_resource_bounds(EXECUTOR, zero_price_bounds());
}

/// The virtual OS caps validation at this much Sierra gas (`VALIDATE_MAX_SIERRA_GAS`).
pub const VALIDATE_MAX_SIERRA_GAS: u64 = 100_000_000;
/// The virtual OS caps execution at this much Sierra gas (`EXECUTE_MAX_SIERRA_GAS`).
pub const EXECUTE_MAX_SIERRA_GAS: u64 = 1_110_000_000;

/// L2 gas amount of the positive executor fixture.
///
/// The virtual OS starts validation and execution with the L2 gas bound as the budget and caps
/// each step at the constants above (sequencer 06e4bd59, `transaction_impls.cairo`), so no
/// transaction can use more than their sum. The fixture uses that sum.
pub const PROVER_L2_GAS: u64 = VALIDATE_MAX_SIERRA_GAS + EXECUTE_MAX_SIERRA_GAS;

/// Most execution gas any proof in these tests may use: 80% of `EXECUTE_MAX_SIERRA_GAS`.
///
/// Measured execution: about 11% of the cap for a token of typical size such as `initial`, and
/// 64.8% for `signed_header_512_payload_2048`, the most expensive accepted token found: its header
/// repeats the member `"":null` and its payload holds the required claims and an array of `null`.
/// Cost is linear in the segment sizes. Validation uses about 4 * 10^6 gas.
pub const PROVING_MARGIN_GAS: u64 = EXECUTE_MAX_SIERRA_GAS / 10 * 8;

/// The three V3 resource bounds with zero prices: `PROVER_L2_GAS` of L2 gas and nominal L1
/// amounts, which a zero-price virtual transaction does not consume.
pub fn zero_price_bounds() -> Span<ResourcesBounds> {
    let mut bounds = array![];
    for resource in array!['L1_GAS', 'L2_GAS', 'L1_DATA'] {
        let max_amount = if resource == 'L2_GAS' {
            PROVER_L2_GAS
        } else {
            42
        };
        bounds.append(ResourcesBounds { resource, max_amount, max_price_per_unit: 0 });
    }
    bounds.span()
}

/// Validates and executes one `prove_oidc_recovery` call to `verifier` through the executor, as
/// the protocol runs the transaction, and asserts that each step fits the protocol's cap, that
/// both together fit `PROVER_L2_GAS`, that execution stays within `PROVING_MARGIN_GAS` and that
/// `__execute__` returns the dispatched call's return data.
pub fn prove_through_executor(verifier: ContractAddress, calldata: Span<felt252>) {
    let executor = IProverExecutorDispatcher { contract_address: EXECUTOR };
    let calls = array![Call { to: verifier, selector: selector!("prove_oidc_recovery"), calldata }];
    let start = core::testing::get_available_gas();
    assert_eq!(executor.__validate__(calls.clone()), starknet::VALIDATED);
    let validated = core::testing::get_available_gas();
    let returned = executor.__execute__(calls);
    let end = core::testing::get_available_gas();
    // The executor returns the verifier's return data, which is empty, as its single element.
    assert_eq!(returned, array![array![].span()]);
    let validation = start - validated;
    let execution = validated - end;
    assert!(validation <= VALIDATE_MAX_SIERRA_GAS.into(), "validation used {} gas", validation);
    assert!(execution <= EXECUTE_MAX_SIERRA_GAS.into(), "execution used {} gas", execution);
    assert!(validation + execution <= PROVER_L2_GAS.into(), "the proof exceeds the L2 bound");
    assert!(execution <= PROVING_MARGIN_GAS.into(), "execution used {} gas", execution);
}

pub fn as_span(value: ByteArray) -> Span<u8> {
    let mut bytes = array![];
    for b in value {
        bytes.append(b);
    }
    bytes.span()
}

pub fn repeat(byte: u8, count: usize) -> ByteArray {
    let mut out: ByteArray = "";
    for _ in 0..count {
        out.append_byte(byte);
    }
    out
}

#[starknet::contract]
mod MockRegistry {
    use openzeppelin_interfaces::oidc_recovery::{IJwkRegistryReader, Rsa2048Modulus};
    use starknet::storage::{
        Map, StorageMapReadAccess, StorageMapWriteAccess, StoragePointerReadAccess,
        StoragePointerWriteAccess,
    };

    #[storage]
    struct Storage {
        modulus: Map<(bool, u32), felt252>,
        example_modulus: Option<[[felt252; 4]; 6]>,
        first_inactive: bool,
        epoch: u64,
        epoch_unavailable: bool,
    }

    #[constructor]
    fn constructor(
        ref self: ContractState, modulus: Span<felt252>, other: Span<felt252>, epoch: u64,
    ) {
        assert!(modulus.len() == 24 && other.len() == 24);
        for i in 0..modulus.len() {
            self.modulus.write((false, i), *modulus.at(i));
            self.modulus.write((true, i), *other.at(i));
        }
        self.epoch.write(epoch);
    }

    #[abi(embed_v0)]
    impl ReaderImpl of IJwkRegistryReader<ContractState> {
        fn get_key(self: @ContractState, iss: ByteArray, kid: ByteArray) -> Rsa2048Modulus {
            if iss == "https://issuer.example" && kid == "test-key" {
                return Rsa2048Modulus { chunks: self.example_modulus.read().expect('UNKNOWN_KID') };
            }
            let second = kid == "second-key";
            assert(
                iss == "https://accounts.google.com"
                    && (second || (kid == "test-key" && !self.first_inactive.read())),
                'UNKNOWN_KID',
            );
            let mut limbs = array![];
            for i in 0..24_u32 {
                limbs.append(self.modulus.read((second, i)));
            }
            let mut words = limbs.span();
            Serde::deserialize(ref words).unwrap()
        }
        fn revocation_count(self: @ContractState) -> u64 {
            assert(!self.epoch_unavailable.read(), 'Mock: epoch unavailable');
            self.epoch.read()
        }
    }
}
