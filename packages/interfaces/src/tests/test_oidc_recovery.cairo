// SPDX-License-Identifier: MIT
// OpenZeppelin Contracts for Cairo v4.0.1 (interfaces/src/tests/test_oidc_recovery.cairo)

use starknet::ContractAddress;
use crate::oidc_recovery::{IOIDC_RECOVERY_ID, PendingRecovery, RecoveryState};

#[test]
fn test_recovery_interface_id() {
    // SNIP-5: the XOR of the selectors of the extended signatures of IOidcRecovery, with
    // structs expanded in field order, including Span, and no return for unit.
    let mut id: u256 = 0;
    for signature in [
        selector!("recover_owner(felt252,u64,(@Array<felt252>))"),
        selector!("finalize_recovery(felt252)"), selector!("cancel_recovery()"),
        selector!("retire_recovery()"), selector!("set_verifier(ContractAddress)"),
        selector!("recovery_state()->(felt252,ContractAddress,u64,u64,u64)"),
        selector!("pending_recovery()->(felt252,felt252,u64,u64,u64)"),
    ]
        .span() {
        id = id ^ (*signature).into();
    }
    assert_eq!(IOIDC_RECOVERY_ID.into(), id);
}

// A shared dispatcher and implementation could agree on an incorrect wire order.
// Check the serialized words independently, with distinct values for adjacent fields of one type.
#[test]
fn test_recovery_state_abi() {
    let verifier: ContractAddress = 'VERIFIER'.try_into().unwrap();
    let state = RecoveryState {
        identity: 'IDENTITY', verifier, generation: 1, recovery_nonce: 2, anchor_block: 3,
    };
    let mut words = array![];
    state.serialize(ref words);
    assert_eq!(words, array!['IDENTITY', 'VERIFIER', 1, 2, 3]);
}

#[test]
fn test_pending_recovery_abi() {
    let pending = PendingRecovery {
        new_key: 'NEW', replaced_key: 'OLD', ready_at: 1, expires_at: 2, epoch: 3,
    };
    let mut words = array![];
    pending.serialize(ref words);
    assert_eq!(words, array!['NEW', 'OLD', 1, 2, 3]);
}
