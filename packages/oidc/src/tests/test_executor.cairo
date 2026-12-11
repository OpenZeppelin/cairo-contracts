// SPDX-License-Identifier: MIT
// OpenZeppelin Contracts for Cairo v4.0.1 (oidc/src/tests/test_executor.cairo)

use snforge_std::{
    start_cheat_caller_address, start_cheat_resource_bounds, start_cheat_tip,
    start_cheat_transaction_version,
};
use starknet::ResourcesBounds;
use starknet::account::Call;
use crate::config::PROVER_EXECUTOR;
use crate::executor::{
    IProverExecutorDispatcher, IProverExecutorDispatcherTrait, IProverExecutorSafeDispatcher,
    IProverExecutorSafeDispatcherTrait,
};
use super::common::{VERIFIER, deploy};

const QUERY_OFFSET: felt252 = 0x100000000000000000000000000000000;

fn call() -> Call {
    Call { to: VERIFIER, selector: selector!("prove_oidc_recovery"), calldata: array![].span() }
}

#[feature("safe_dispatcher")]
fn reject(calls: Array<Call>, expected: felt252) {
    let executor = IProverExecutorSafeDispatcher { contract_address: PROVER_EXECUTOR };
    assert_eq!(*executor.__validate__(calls.clone()).unwrap_err().at(0), expected);
    assert_eq!(*executor.__execute__(calls).unwrap_err().at(0), expected);
}

#[test]
fn test_executor_single_call_and_selector() {
    deploy();
    let executor = IProverExecutorDispatcher { contract_address: PROVER_EXECUTOR };
    assert_eq!(executor.__validate__(array![call()]), starknet::VALIDATED);
    reject(array![], 'ONE_CALL_ONLY');
    reject(array![call(), call()], 'ONE_CALL_ONLY');
    reject(array![Call { selector: selector!("prove_jwt"), ..call() }], 'PROVE_OIDC_RECOVERY_ONLY');
}

#[test]
fn test_executor_transaction_version() {
    deploy();
    let executor = IProverExecutorDispatcher { contract_address: PROVER_EXECUTOR };
    // The fee-estimation variant of V3 is accepted, as in the prototype.
    start_cheat_transaction_version(PROVER_EXECUTOR, QUERY_OFFSET + 3);
    assert_eq!(executor.__validate__(array![call()]), starknet::VALIDATED);
    for version in array![0, 1, 2, 4, QUERY_OFFSET + 1, QUERY_OFFSET + 2] {
        start_cheat_transaction_version(PROVER_EXECUTOR, version);
        reject(array![call()], 'V3_ONLY');
    }
}

#[test]
fn test_executor_tip_and_resource_prices() {
    deploy();
    start_cheat_tip(PROVER_EXECUTOR, 1);
    reject(array![call()], 'NO_TIP');
    start_cheat_tip(PROVER_EXECUTOR, 0);
    start_cheat_resource_bounds(PROVER_EXECUTOR, array![].span());
    reject(array![call()], 'NO_BOUNDS');
    for priced in array!['L1_GAS', 'L2_GAS', 'L1_DATA'] {
        let mut bounds = array![];
        for resource in array!['L1_GAS', 'L2_GAS', 'L1_DATA'] {
            bounds
                .append(
                    ResourcesBounds {
                        resource,
                        max_amount: 42,
                        max_price_per_unit: if resource == priced {
                            1
                        } else {
                            0
                        },
                    },
                );
        }
        start_cheat_resource_bounds(PROVER_EXECUTOR, bounds.span());
        reject(array![call()], 'VIRTUAL_ONLY');
    }
    // One unpriced bound is enough: the executor requires a nonempty list and leaves the set of
    // resources to the protocol.
    let single = ResourcesBounds { resource: 'L2_GAS', max_amount: 42, max_price_per_unit: 0 };
    start_cheat_resource_bounds(PROVER_EXECUTOR, array![single].span());
    let executor = IProverExecutorDispatcher { contract_address: PROVER_EXECUTOR };
    assert_eq!(executor.__validate__(array![call()]), starknet::VALIDATED);
}

#[test]
#[feature("safe_dispatcher")]
fn test_executor_rejects_indirect_caller() {
    deploy();
    start_cheat_caller_address(PROVER_EXECUTOR, VERIFIER);
    let executor = IProverExecutorSafeDispatcher { contract_address: PROVER_EXECUTOR };
    assert_eq!(*executor.__execute__(array![call()]).unwrap_err().at(0), 'DIRECT_ONLY');
    // Validation does not depend on the caller.
    let executor = IProverExecutorDispatcher { contract_address: PROVER_EXECUTOR };
    assert_eq!(executor.__validate__(array![call()]), starknet::VALIDATED);
}
