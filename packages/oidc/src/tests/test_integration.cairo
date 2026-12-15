// SPDX-License-Identifier: MIT
// OpenZeppelin Contracts for Cairo v4.0.1 (oidc/src/tests/test_integration.cairo)

//! End-to-end recovery: locally signed tokens go through the real executor and verifier, and the
//! emitted messages, as proof facts, drive the real OIDC recovery account preset through first
//! installation and a delayed recovery.
//!
//! The preset receives the deployed verifier address at construction. The wire vectors are
//! checked separately against their own fixed sender.

use core::poseidon::poseidon_hash_span;
use openzeppelin_interfaces::accounts::{
    IPublicKeyDispatcher, IPublicKeyDispatcherTrait, ISRC6Dispatcher, ISRC6DispatcherTrait,
};
use openzeppelin_interfaces::oidc_recovery::{
    IOidcRecoveryDispatcher, IOidcRecoveryDispatcherTrait, IOidcRecoverySafeDispatcher,
    IOidcRecoverySafeDispatcherTrait, PendingRecovery, RecoveryState,
};
use openzeppelin_presets::oidc_recovery_account::OidcRecoveryAccountUpgradeable::OidcRecoveryConfig;
use openzeppelin_testing::constants::stark::{KEY_PAIR, KEY_PAIR_2};
use openzeppelin_testing::declare_and_deploy_at;
use openzeppelin_testing::signing::{SerializedSigning, StarkKeyPair};
use snforge_std::{
    MessageToL1SpyTrait, spy_messages_to_l1, start_cheat_block_hash, start_cheat_block_number,
    start_cheat_block_timestamp, start_cheat_chain_id, start_cheat_proof_facts, store,
};
use starknet::ContractAddress;
use crate::verifier::Transition;
use super::common::{
    EXECUTOR, REGISTRY, VERIFIER, calldata, deploy, fixture, prove_through_executor, token,
};

const RECOVERY_DELAY: u64 = OidcRecoveryConfig::RECOVERY_DELAY;
const FINALIZE_WINDOW: u64 = OidcRecoveryConfig::FINALIZE_WINDOW;
const ACCOUNT: ContractAddress = 0x50c1a1;
const CHAIN: felt252 = 83;
const VALID_UNTIL: u64 = 3600;
const CURRENT_BLOCK: u64 = 100;
const BASE_BLOCK: u64 = CURRENT_BLOCK - 10;
/// Hash of the first installation's proof base, a block whose hash the tests do not otherwise use.
const BASE_BLOCK_HASH: felt252 = 'BASE_BLOCK_HASH';
/// Block hash of the first installation's block, as signed into the recovery vector.
const ANCHOR: felt252 = 0x7b1c0ffee;
/// The recovery settles ten blocks after the anchor block, the earliest the hash is readable.
const RECOVERY_BLOCK: u64 = CURRENT_BLOCK + 10;
/// Every positive settlement uses a proof base at least ten blocks behind the settlement block,
/// the closest base the protocol admits. Here it is the anchor block, whose hash is `ANCHOR`.
const RECOVERY_BASE_BLOCK: u64 = RECOVERY_BLOCK - 10;
/// Each settlement block has its own timestamp, increasing with the height, and both tokens are
/// still valid at the installation and recovery blocks.
const INSTALL_TIME: u64 = VALID_UNTIL - 100;
const RECOVERY_TIME: u64 = VALID_UNTIL - 1;

/// Proves the named token for transition `t` through the executor and returns the emitted
/// payload after checking its sender, recipient and length, and comparing the payload with the
/// wire vector of the same name.
fn prove(name: ByteArray, t: Transition) -> Span<felt252> {
    let wire = fixture(format!("{name}_wire"));
    let mut spy = spy_messages_to_l1();
    prove_through_executor(VERIFIER, calldata(@token(name), t, 17));
    let messages = spy.get_messages().messages;
    assert_eq!(messages.len(), 1);
    let (sender, message) = messages.at(0);
    assert_eq!(*sender, VERIFIER);
    let recipient: felt252 = (*message.to_address).into();
    assert_eq!(recipient, 0);
    assert_eq!(message.payload.len(), 11);
    let payload = message.payload.span();
    assert_eq!(payload, wire.slice(4, 11));
    payload
}

/// The fact the virtual OS publishes for a message: `H([sender, recipient, length] ++ payload)`.
fn fact(sender: ContractAddress, payload: Span<felt252>) -> felt252 {
    let mut preimage = array![sender.into(), 0, payload.len().into()];
    preimage.append_span(payload);
    poseidon_hash_span(preimage.span())
}

/// Proof facts format version written by the protocol (`'PROOF1'` or `'PROOF2'`).
const PROOF_VERSION: felt252 = 'PROOF1';
/// Stand-ins for an allowlisted virtual OS program hash and the virtual OS config hash. The
/// protocol checks both and the account leaves them to the protocol.
const VIRTUAL_OS_PROGRAM_HASH: felt252 = 'VIRTUAL_OS_PROGRAM_HASH';
const VIRTUAL_OS_CONFIG_HASH: felt252 = 'VIRTUAL_OS_CONFIG_HASH';

/// Injects the proof facts the protocol attaches for a virtual OS run based on block `base_block`
/// with hash `base_block_hash`. Pass the hash the test cheats for that block, if any.
fn set_proof_facts(base_block: u64, base_block_hash: felt252, fact: felt252) {
    let mut facts = array![
        PROOF_VERSION, 'VIRTUAL_SNOS', VIRTUAL_OS_PROGRAM_HASH, 'VIRTUAL_SNOS0', base_block.into(),
        base_block_hash, VIRTUAL_OS_CONFIG_HASH,
    ];
    array![fact].span().serialize(ref facts);
    start_cheat_proof_facts(ACCOUNT, facts.span());
}

fn acceptance(
    signer: StarkKeyPair, generation: u64, recovery_nonce: u64, current_key: felt252,
) -> Span<felt252> {
    let digest = poseidon_hash_span(
        array![
            'OZ_OIDC_ACCEPT_V1', CHAIN, ACCOUNT.into(), generation.into(), recovery_nonce.into(),
            current_key, signer.public_key,
        ]
            .span(),
    );
    signer.serialized_sign(digest).span()
}

fn signs(signer: StarkKeyPair) -> bool {
    let hash = 'MESSAGE_HASH';
    let signature = signer.serialized_sign(hash);
    ISRC6Dispatcher { contract_address: ACCOUNT }.is_valid_signature(hash, signature) == 'VALID'
}

fn enrollment() -> Transition {
    Transition {
        chain: CHAIN,
        account: ACCOUNT.into(),
        generation: 0,
        recovery_nonce: 0,
        current_key: 0,
        new_key: KEY_PAIR().public_key,
        anchor: 0,
    }
}

/// Deploys the real verifier, proves the enrollment token and
/// deploys the preset for the token's identity, with the settlement context of a fresh proof.
fn setup() -> Span<felt252> {
    deploy();
    let payload = prove("enrollment", enrollment());
    let identity = *payload.at(3);
    declare_and_deploy_at(
        "OidcRecoveryAccountUpgradeable", ACCOUNT, array![identity, VERIFIER.into()],
    );
    start_cheat_chain_id(ACCOUNT, CHAIN);
    start_cheat_block_number(ACCOUNT, CURRENT_BLOCK);
    start_cheat_block_timestamp(ACCOUNT, INSTALL_TIME);
    payload
}

/// Installs `KEY_PAIR` as the first owner through the enrollment token.
fn install_first_owner() -> Span<felt252> {
    let payload = setup();
    set_proof_facts(BASE_BLOCK, BASE_BLOCK_HASH, fact(VERIFIER, payload));
    IOidcRecoveryDispatcher { contract_address: ACCOUNT }
        .recover_owner(KEY_PAIR().public_key, VALID_UNTIL, acceptance(KEY_PAIR(), 0, 0, 0));
    payload
}

#[test]
fn test_wire_vectors_match_their_fixed_sender() {
    // The generator and the off-chain checker each derive these keys from the test-only secrets
    // of `KEY_PAIR` and `KEY_PAIR_2`; the checker then recomputes the wire hashes with them.
    assert_eq!(*fixture("enrollment_wire").at(11), KEY_PAIR().public_key);
    assert_eq!(*fixture("recovery_wire").at(10), KEY_PAIR().public_key);
    assert_eq!(*fixture("recovery_wire").at(11), KEY_PAIR_2().public_key);
    let names: Array<ByteArray> = array!["enrollment", "recovery"];
    for name in names {
        let wire = fixture(format!("{name}_wire"));
        let sender: ContractAddress = (*wire.at(1)).try_into().unwrap();
        assert_eq!(*wire.at(2), 0);
        assert_eq!(*wire.at(3), 11);
        assert_eq!(fact(sender, wire.slice(4, 11)), *wire.at(15));
    }
}

#[test]
fn test_verifier_message_installs_first_owner() {
    let payload = install_first_owner();

    assert_eq!(
        IPublicKeyDispatcher { contract_address: ACCOUNT }.get_public_key(), KEY_PAIR().public_key,
    );
    let state = IOidcRecoveryDispatcher { contract_address: ACCOUNT }.recovery_state();
    assert_eq!(
        state,
        RecoveryState {
            identity: *payload.at(3),
            verifier: VERIFIER,
            generation: 1,
            recovery_nonce: 1,
            anchor_block: CURRENT_BLOCK
        }
    );
    assert!(signs(KEY_PAIR()));
}

#[test]
#[feature("safe_dispatcher")]
fn test_verifier_message_queues_and_finalizes_delayed_recovery() {
    let enrollment_payload = install_first_owner();
    let account = IOidcRecoveryDispatcher { contract_address: ACCOUNT };
    let old = KEY_PAIR();
    let new = KEY_PAIR_2();

    // Prove against the installed state, anchored to the installation block's hash, and settle
    // in a later block with a later timestamp.
    start_cheat_block_hash(ACCOUNT, CURRENT_BLOCK, ANCHOR);
    start_cheat_block_number(ACCOUNT, RECOVERY_BLOCK);
    start_cheat_block_timestamp(ACCOUNT, RECOVERY_TIME);
    let state = account.recovery_state();
    let RecoveryState { identity, generation, recovery_nonce, anchor_block, .. } = state;
    assert_eq!(anchor_block, CURRENT_BLOCK);
    let t = Transition {
        chain: CHAIN,
        account: ACCOUNT.into(),
        generation,
        recovery_nonce,
        current_key: old.public_key,
        new_key: new.public_key,
        anchor: ANCHOR,
    };
    let payload = prove("recovery", t);
    assert_eq!(*payload.at(3), *enrollment_payload.at(3));
    assert_eq!(*payload.at(3), identity);
    assert_eq!(*payload.at(8), ANCHOR);

    // The enrollment message no longer matches the installed state.
    let safe = IOidcRecoverySafeDispatcher { contract_address: ACCOUNT };
    let accept = acceptance(new, generation, recovery_nonce, old.public_key);
    set_proof_facts(RECOVERY_BASE_BLOCK, ANCHOR, fact(VERIFIER, enrollment_payload));
    let err = safe.recover_owner(new.public_key, VALID_UNTIL, accept).unwrap_err();
    assert_eq!(*err.at(0), 'OidcRecovery: fact mismatch');

    set_proof_facts(RECOVERY_BASE_BLOCK, ANCHOR, fact(VERIFIER, payload));
    account.recover_owner(new.public_key, VALID_UNTIL, accept);

    let ready_at = RECOVERY_TIME + RECOVERY_DELAY;
    assert_eq!(
        account.pending_recovery(),
        PendingRecovery {
            new_key: new.public_key,
            replaced_key: old.public_key,
            ready_at,
            expires_at: ready_at + FINALIZE_WINDOW,
            epoch: 37
        }
    );
    assert_eq!(
        account.recovery_state(),
        RecoveryState { recovery_nonce: recovery_nonce + 1, anchor_block: RECOVERY_BLOCK, ..state }
    );
    assert_eq!(IPublicKeyDispatcher { contract_address: ACCOUNT }.get_public_key(), old.public_key);
    assert!(signs(old));
    assert!(!signs(new));

    // A later block, one second before the delay ends.
    start_cheat_block_number(ACCOUNT, RECOVERY_BLOCK + 1);
    start_cheat_block_timestamp(ACCOUNT, ready_at - 1);
    let err = safe.finalize_recovery(new.public_key).unwrap_err();
    assert_eq!(*err.at(0), 'OidcRecovery: not ready');

    // Finalization in the next block, at the end of the delay, moves the anchor to that block.
    let finalize_block = RECOVERY_BLOCK + 2;
    start_cheat_block_number(ACCOUNT, finalize_block);
    start_cheat_block_timestamp(ACCOUNT, ready_at);
    account.finalize_recovery(new.public_key);

    assert_eq!(IPublicKeyDispatcher { contract_address: ACCOUNT }.get_public_key(), new.public_key);
    assert_eq!(
        account.pending_recovery(),
        PendingRecovery { new_key: 0, replaced_key: 0, ready_at: 0, expires_at: 0, epoch: 0 }
    );
    assert_eq!(
        account.recovery_state(),
        RecoveryState {
            generation: generation + 1,
            recovery_nonce: recovery_nonce + 1,
            anchor_block: finalize_block,
            ..state
        },
    );
    assert!(signs(new));
    assert!(!signs(old));
}

#[test]
#[feature("safe_dispatcher")]
fn test_mismatched_messages_are_rejected_by_the_account() {
    let payload = setup();
    let new_key = KEY_PAIR().public_key;
    let account = IOidcRecoverySafeDispatcher { contract_address: ACCOUNT };
    let accept = acceptance(KEY_PAIR(), 0, 0, 0);

    // The same payload from any other sender, such as a verifier at another address.
    set_proof_facts(BASE_BLOCK, BASE_BLOCK_HASH, fact(EXECUTOR, payload));
    let err = account.recover_owner(new_key, VALID_UNTIL, accept).unwrap_err();
    assert_eq!(*err.at(0), 'OidcRecovery: fact mismatch');

    // The exact token expiry instead of its coarse bucket.
    set_proof_facts(BASE_BLOCK, BASE_BLOCK_HASH, fact(VERIFIER, payload));
    let err = account.recover_owner(new_key, VALID_UNTIL + 1, accept).unwrap_err();
    assert_eq!(*err.at(0), 'OidcRecovery: fact mismatch');

    // An emergency revocation after proving moves the live epoch away from the proven one. The
    // epoch only increases, so this probe comes last.
    store(REGISTRY, selector!("epoch"), array![38].span());
    let err = account.recover_owner(new_key, VALID_UNTIL, accept).unwrap_err();
    assert_eq!(*err.at(0), 'OidcRecovery: fact mismatch');

    // Nothing was installed.
    assert_eq!(IPublicKeyDispatcher { contract_address: ACCOUNT }.get_public_key(), 0);
}

#[test]
#[feature("safe_dispatcher")]
fn test_settlement_at_the_coarse_expiry_is_rejected() {
    let payload = setup();
    let account = IOidcRecoverySafeDispatcher { contract_address: ACCOUNT };
    // A later block whose timestamp is the coarse expiry; the proof base is 11 blocks behind.
    start_cheat_block_number(ACCOUNT, CURRENT_BLOCK + 1);
    start_cheat_block_timestamp(ACCOUNT, VALID_UNTIL);
    set_proof_facts(BASE_BLOCK, BASE_BLOCK_HASH, fact(VERIFIER, payload));
    let err = account
        .recover_owner(KEY_PAIR().public_key, VALID_UNTIL, acceptance(KEY_PAIR(), 0, 0, 0))
        .unwrap_err();
    assert_eq!(*err.at(0), 'OidcRecovery: token expired');
    assert_eq!(IPublicKeyDispatcher { contract_address: ACCOUNT }.get_public_key(), 0);
}
