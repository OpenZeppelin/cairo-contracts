use openzeppelin_interfaces::accounts::{
    IPublicKeyCamelDispatcher, IPublicKeyCamelDispatcherTrait, IPublicKeyDispatcher,
    IPublicKeyDispatcherTrait,
};
use openzeppelin_interfaces::oidc_recovery::{IOidcRecoveryDispatcher, IOidcRecoveryDispatcherTrait};
use openzeppelin_test_common::account::get_accept_ownership_signature;
use openzeppelin_test_common::mocks::oidc_recovery::MOCK_VERIFIER;
use openzeppelin_test_common::oidc_recovery::{
    CHAIN_ID, EMPTY_QUEUE, IDENTITY, PROOF_VERSION, RecoveryMessage, RecoveryMessageTrait,
    VIRTUAL_OS_CONFIG_HASH, VIRTUAL_OS_PROGRAM_HASH, assert_events, assert_rejected, block_hash,
    call, deploy_verifier, expected_state, invalidated, message_for, owner_added, owner_removed,
    proof_facts, recovered, store_counters,
};
use openzeppelin_testing::constants::stark::{KEY_PAIR, KEY_PAIR_2};
use openzeppelin_testing::constants::{ALICE, BOB};
use openzeppelin_testing::signing::{StarkKeyPair, get_stark_keys_from};
use openzeppelin_testing::{EventSpyQueue, declare_and_deploy_at, spy_events};
use snforge_std::{
    start_cheat_block_hash, start_cheat_block_number_global, start_cheat_block_timestamp_global,
    start_cheat_caller_address, start_cheat_chain_id_global, start_cheat_proof_facts,
    stop_cheat_caller_address,
};
use starknet::account::Call;
use starknet::syscalls::call_contract_syscall;
use starknet::{ContractAddress, SyscallResultTrait};
use crate::extensions::oidc_recovery::OidcRecoveryComponent::{Errors, ImmutableConfig};

/// A proof version outside the protocol's admitted set (`'PROOF1'`, `'PROOF2'`).
const UNSUPPORTED_PROOF_VERSION: felt252 = 'PROOF_UNSUPPORTED';

const ANCHOR: felt252 = 0x12344321;
const ADDRESS: ContractAddress = 0x12345.try_into().unwrap();
const EXPIRY: u64 = 900;

impl Config<const DELAY: u64, const WINDOW: u64, const AGE: u64> of ImmutableConfig {
    const RECOVERY_DELAY: u64 = DELAY;
    const FINALIZE_WINDOW: u64 = WINDOW;
    const MAX_PROOF_AGE_BLOCKS: u64 = AGE;
}

fn setup() -> IOidcRecoveryDispatcher {
    deploy_verifier(MOCK_VERIFIER);
    declare_and_deploy_at("OidcRecoveryMock", ADDRESS, array![IDENTITY, MOCK_VERIFIER.into()]);
    start_cheat_block_number_global(100);
    start_cheat_block_timestamp_global(100);
    start_cheat_chain_id_global(CHAIN_ID);
    IOidcRecoveryDispatcher { contract_address: ADDRESS }
}

fn first_message(new_key: felt252) -> RecoveryMessage {
    message_for(ADDRESS, MOCK_VERIFIER, new_key, 0, EXPIRY, 0)
}

fn setup_first_message() -> (IOidcRecoveryDispatcher, StarkKeyPair, RecoveryMessage) {
    let account = setup();
    let key = KEY_PAIR();
    (account, key, first_message(key.public_key))
}

fn install_first() -> IOidcRecoveryDispatcher {
    let (account, key, message) = setup_first_message();
    message.recover(key, 90, block_hash(90));
    account
}

fn after_first_install() {
    start_cheat_block_number_global(110);
    start_cheat_block_hash(ADDRESS, 100, ANCHOR);
}

fn account_with_mature_anchor() -> IOidcRecoveryDispatcher {
    let account = install_first();
    after_first_install();
    account
}

#[test]
fn test_valid_config_boundaries() {
    Config::<0, 1, 10>::validate();
    Config::<0x100000000, 0x100000000, 0xffffffffffffffff>::validate();
}

#[test]
#[should_panic(expected: 'OidcRecovery: invalid config')]
fn test_config_rejects_zero_window() {
    Config::<0, 0, 10>::validate();
}

#[test]
#[should_panic(expected: 'OidcRecovery: invalid config')]
fn test_config_rejects_oversized_delay() {
    Config::<0x100000001, 1, 10>::validate();
}

#[test]
#[should_panic(expected: 'OidcRecovery: invalid config')]
fn test_config_rejects_oversized_window() {
    Config::<0, 0x100000001, 10>::validate();
}

#[test]
#[should_panic(expected: 'OidcRecovery: invalid config')]
fn test_config_rejects_unusable_proof_age() {
    Config::<0, 1, 9>::validate();
}

#[test]
fn test_error_reasons_match_documented_strings() {
    // Wallets match these revert reasons, so a changed string must fail a test.
    assert_eq!(Errors::INVALID_IDENTITY, 'OidcRecovery: invalid identity');
    assert_eq!(Errors::INVALID_VERIFIER, 'OidcRecovery: invalid verifier');
    assert_eq!(Errors::RECOVERY_RETIRED, 'OidcRecovery: retired');
    assert_eq!(Errors::INVALID_NEW_KEY, 'OidcRecovery: invalid new key');
    assert_eq!(Errors::NO_PROOF_FACTS, 'OidcRecovery: no proof facts');
    assert_eq!(Errors::MALFORMED_PROOF_FACTS, 'OidcRecovery: malformed facts');
    assert_eq!(Errors::FACT_MISMATCH, 'OidcRecovery: fact mismatch');
    assert_eq!(Errors::TOKEN_EXPIRED, 'OidcRecovery: token expired');
    assert_eq!(Errors::PROOF_TOO_OLD, 'OidcRecovery: proof too old');
    assert_eq!(Errors::INVALID_ACCEPTANCE, 'OidcRecovery: bad acceptance');
    assert_eq!(Errors::NO_PENDING_RECOVERY, 'OidcRecovery: nothing pending');
    assert_eq!(Errors::RECOVERY_NOT_READY, 'OidcRecovery: not ready');
    assert_eq!(Errors::RECOVERY_EXPIRED, 'OidcRecovery: expired');
    assert_eq!(Errors::REVOKED_SINCE_QUEUED, 'OidcRecovery: revoked');
    assert_eq!(Errors::STALE_PENDING_RECOVERY, 'OidcRecovery: stale pending');
    assert_eq!(Errors::ANCHOR_NOT_AVAILABLE, 'OidcRecovery: anchor missing');
    assert_eq!(Errors::INVALID_CONFIG, 'OidcRecovery: invalid config');
    assert_eq!(Errors::ALREADY_INITIALIZED, 'OidcRecovery: initialized');
}

#[test]
fn test_independent_wire_and_acceptance_vectors() {
    let account = setup();
    // Generated with @scure/starknet 1.1.0, using private keys 0x1234 and 0x5678.
    let first = 0x26da8d11938b76025862be14fdb8b28438827f73e75e86f7bfa38b196951fa7;
    let second = 0x2fc9978e4a968de7ece81e58f678bc77946375f08d41f2a865f2671e1e21197;
    let fact = 0x73ba9babf8a8b7b0cd57d683492bf2ec7d9739ca5c325068a57c7a5b2ca0361;
    assert_eq!(first_message(first).fact(), fact);
    start_cheat_proof_facts(ADDRESS, proof_facts(90, block_hash(90), array![fact].span()));
    account
        .recover_owner(
            first,
            EXPIRY,
            array![
                0x45b6b7998b4b31ae4edd3e4d933d9f360ea1cbb6456beb45dc5280653f326f5,
                0x772bd66c9ffcb0a237436fd0369fcf640f56b83df3c8eb60577589a7372aa52,
            ]
                .span(),
        );
    // Second SDK vector at the same address, now binding both an incumbent and a block hash.
    let anchored = message_for(ADDRESS, MOCK_VERIFIER, second, ANCHOR, EXPIRY, 0);
    assert_eq!(anchored.fact(), 0x2d117444c7fb3792cae3ab26282bc12f04678bd89dd33c939042913f2f64961,);
    start_cheat_caller_address(ADDRESS, ADDRESS);
    IPublicKeyCamelDispatcher { contract_address: ADDRESS }
        .setPublicKey(
            second,
            array![
                0x4bc268b391b37aa66acc23f31b0cd8e5e990332ba8067279f640f1813c3528c,
                0x110618056e3e695542979aa40a5cdb4f9e429a9e1e2ce3521676148d1d2ac8d,
            ]
                .span(),
        );
    assert_eq!(IPublicKeyDispatcher { contract_address: ADDRESS }.get_public_key(), second);
    assert_eq!(account.recovery_state(), expected_state(2, 1, 100));
}

#[test]
fn test_proof_membership_after_invalid_envelopes() {
    let (account, key, message) = setup_first_message();
    let submission = message.as_call(message.acceptance(key));
    assert_rejected(submission, 'OidcRecovery: no proof facts');
    start_cheat_proof_facts(ADDRESS, proof_facts(90, block_hash(90), array![].span()));
    assert_rejected(submission, 'OidcRecovery: fact mismatch');
    start_cheat_proof_facts(ADDRESS, array![1].span());
    assert_rejected(submission, 'OidcRecovery: malformed facts');
    let fact = message.fact();
    // Every envelope has the protocol's header and names base block 90 with the same hash; each
    // malformed one breaks only its encoding.
    let (v, p, c) = (PROOF_VERSION, VIRTUAL_OS_PROGRAM_HASH, VIRTUAL_OS_CONFIG_HASH);
    let h = block_hash(90);
    // Check rollback by retrying the original fact after every malformed envelope.
    let invalid_envelopes = array![
        array![v, 'wrong', p, 'VIRTUAL_SNOS0', 90, h, c, 1, fact].span(),
        array![v, 'VIRTUAL_SNOS', p, 'wrong', 90, h, c, 1, fact].span(),
        array![v, 'VIRTUAL_SNOS', p, 'VIRTUAL_SNOS0', 90, h, c].span(),
        array![v, 'VIRTUAL_SNOS', p, 'VIRTUAL_SNOS0', 90, h, c, 0x100000000, fact].span(),
        array![v, 'VIRTUAL_SNOS', p, 'VIRTUAL_SNOS0', 90, h, c, 2, fact].span(),
        array![v, 'VIRTUAL_SNOS', p, 'VIRTUAL_SNOS0', 90, h, c, 1, fact, 666].span(),
        array![v, 'VIRTUAL_SNOS', p, 'VIRTUAL_SNOS0', 0x10000000000000000, h, c, 1, fact].span(),
    ];
    for envelope in invalid_envelopes {
        start_cheat_proof_facts(ADDRESS, envelope);
        assert_rejected(submission, 'OidcRecovery: malformed facts');
    }
    assert_eq!(account.recovery_state(), expected_state(0, 0, 0));

    // Synthetic header, account-side only. The protocol admits only proof version `'PROOF1'` or
    // `'PROOF2'`, an allowlisted program hash and the virtual OS config hash. The account leaves
    // those three words to the protocol, so values outside every admitted set do not change its
    // decision, and it finds the fact among unrelated hashes.
    start_cheat_proof_facts(
        ADDRESS,
        array![
            UNSUPPORTED_PROOF_VERSION, 'VIRTUAL_SNOS', 'UNKNOWN_PROGRAM_HASH', 'VIRTUAL_SNOS0', 90,
            h, 'UNKNOWN_CONFIG_HASH', 3, 15, fact, 16,
        ]
            .span(),
    );
    account.recover_owner(message.new_key, EXPIRY, message.acceptance(key));
    assert_eq!(account.recovery_state(), expected_state(1, 1, 100));
}

#[test]
fn test_relayer_can_submit_original_proof_after_fact_mismatches() {
    let (account, key, message) = setup_first_message();
    let other_key = KEY_PAIR_2();
    let submission = message.as_call(message.acceptance(key));
    let mismatches = array![
        RecoveryMessage { verifier: ALICE, ..message },
        RecoveryMessage { account: ALICE, ..message },
        RecoveryMessage { chain_id: 'SN_MAIN', ..message },
        RecoveryMessage { identity: IDENTITY + 1, ..message },
        RecoveryMessage { generation: 1, ..message }, RecoveryMessage { nonce: 1, ..message },
        RecoveryMessage { current_key: other_key.public_key, ..message },
        RecoveryMessage { new_key: other_key.public_key, ..message },
        RecoveryMessage { anchor: ANCHOR, ..message },
        RecoveryMessage { valid_until: EXPIRY + 1, ..message },
        RecoveryMessage { epoch: 1, ..message },
    ];
    let mut spy = spy_events();
    // Check rollback before Alice retries the original proof.
    for mismatch in mismatches {
        start_cheat_proof_facts(
            ADDRESS, proof_facts(90, block_hash(90), array![mismatch.fact()].span()),
        );
        assert_rejected(submission, 'OidcRecovery: fact mismatch');
    }
    message.set_proof(90, block_hash(90));
    let other_message = RecoveryMessage { new_key: other_key.public_key, ..message };
    assert_rejected(
        other_message.as_call(other_message.acceptance(other_key)), 'OidcRecovery: fact mismatch',
    );
    assert_eq!(account.recovery_state(), expected_state(0, 0, 0));
    assert_events(ref spy, ADDRESS, array![].span());

    install_from_relayer(account, key, message, ALICE);
}

#[test]
fn test_identical_first_transition_from_second_relayer() {
    let (account, key, message) = setup_first_message();
    install_from_relayer(account, key, message, BOB);
}

fn install_from_relayer(
    account: IOidcRecoveryDispatcher,
    key: StarkKeyPair,
    message: RecoveryMessage,
    relayer: ContractAddress,
) {
    start_cheat_caller_address(ADDRESS, relayer);
    message.recover(key, 90, block_hash(90));
    assert_eq!(account.recovery_state(), expected_state(1, 1, 100));
}

#[test]
fn test_recovery_fault_order_and_proof_age_boundaries() {
    let (account, key, message) = setup_first_message();
    let signer = IPublicKeyDispatcher { contract_address: ADDRESS };
    let state = account.recovery_state();
    let pending = account.pending_recovery();
    let owner = signer.get_public_key();
    let submission = message.as_call(array![].span());
    // Remove one fault at a time to check which error takes precedence.
    let zero = RecoveryMessage { new_key: 0, ..message };
    assert_rejected(zero.as_call(array![].span()), 'OidcRecovery: invalid new key');
    assert_rejected(submission, 'OidcRecovery: no proof facts');
    start_cheat_proof_facts(ADDRESS, array![8].span());
    assert_rejected(submission, 'OidcRecovery: malformed facts');
    start_cheat_proof_facts(ADDRESS, proof_facts(89, block_hash(89), array![1].span()));
    assert_rejected(submission, 'OidcRecovery: fact mismatch');
    message.set_proof(89, block_hash(89));
    assert_rejected(submission, 'OidcRecovery: proof too old');

    message.set_proof(101, block_hash(101));
    assert_rejected(submission, 'OidcRecovery: proof too old');
    message.set_proof(90, block_hash(90));
    assert_rejected(submission, 'OidcRecovery: bad acceptance');
    // Account-side age boundary only: the account accepts a base 9 blocks behind and proceeds to
    // the acceptance check, but the protocol would not admit such a proof.
    message.set_proof(91, block_hash(91));
    assert_rejected(submission, 'OidcRecovery: bad acceptance');
    // Account-side boundary only: the account accepts a base equal to the current block (not in
    // the future) and proceeds to the acceptance check; the protocol would not admit it.
    message.set_proof(100, block_hash(100));
    assert_rejected(submission, 'OidcRecovery: bad acceptance');
    // Check rollback before retrying the original message at the age limit.
    assert_eq!(account.recovery_state(), state);
    assert_eq!(account.pending_recovery(), pending);
    assert_eq!(signer.get_public_key(), owner);
    message.recover(key, 90, block_hash(90));
    assert_eq!(account.recovery_state(), expected_state(1, 1, 100));
}

#[test]
#[should_panic(expected: ('OidcRecovery: token expired', 'ENTRYPOINT_FAILED'))]
fn test_expiry_precedes_proof_age() {
    // A later block whose timestamp is the expiry, with a base 12 blocks behind: both bounds are
    // exceeded and the expiry is reported.
    let (_, key, message) = setup_first_message();
    start_cheat_block_number_global(101);
    start_cheat_block_timestamp_global(EXPIRY);
    message.recover(key, 89, block_hash(89));
}

#[test]
fn test_invalid_acceptances_and_off_curve_key_preserve_ownerless_state() {
    let (account, key, message) = setup_first_message();
    message.set_proof(90, block_hash(90));
    let mut spy = spy_events();
    let invalid = array![
        array![1].span(), array![1, 2, 3].span(), message.acceptance(KEY_PAIR_2()),
        RecoveryMessage { generation: 1, ..message }.acceptance(key),
        RecoveryMessage { nonce: 1, ..message }.acceptance(key),
        RecoveryMessage { account: ALICE, ..message }.acceptance(key),
        RecoveryMessage { current_key: 1, ..message }.acceptance(key),
        RecoveryMessage { new_key: 1, ..message }.acceptance(key),
        RecoveryMessage { chain_id: 'SN_MAIN', ..message }.acceptance(key),
        get_accept_ownership_signature(ADDRESS, 0, key),
    ];
    // Check rollback of both invalid signatures and the off-curve key.
    for signature in invalid {
        assert_rejected(message.as_call(signature), 'OidcRecovery: bad acceptance');
    }
    assert_no_install(account, ref spy);

    // 5 is not an x-coordinate on the Stark curve.
    let invalid_key = first_message(5);
    invalid_key.set_proof(90, block_hash(90));
    assert_rejected(
        invalid_key.as_call(invalid_key.acceptance(key)), 'OidcRecovery: bad acceptance',
    );
    assert_no_install(account, ref spy);
}

fn assert_no_install(account: IOidcRecoveryDispatcher, ref spy: EventSpyQueue) {
    assert_eq!(account.recovery_state(), expected_state(0, 0, 0));
    assert_eq!(account.pending_recovery(), EMPTY_QUEUE);
    assert_eq!(IPublicKeyDispatcher { contract_address: ADDRESS }.get_public_key(), 0);
    assert_events(ref spy, ADDRESS, array![].span());
}

#[test]
fn test_manual_aliases_reject_invalid_keys_and_recovery_signature() {
    let account = install_first();
    let owner = KEY_PAIR().public_key;
    let key = KEY_PAIR_2();
    let manual = get_accept_ownership_signature(ADDRESS, owner, key);
    let mut spy = spy_events();
    // Check rollback across both aliases on the same signer and event stream.
    for setter in [selector!("set_public_key"), selector!("setPublicKey")].span() {
        let rotate = call(ADDRESS, *setter, (key.public_key, manual));
        assert_rejected(rotate, 'Account: unauthorized');
        start_cheat_caller_address(ADDRESS, ADDRESS);
        let acceptance = first_message(key.public_key).acceptance(key);
        for signature in [acceptance, array![1].span(), array![1, 2, 3].span()].span() {
            assert_rejected(
                call(ADDRESS, *setter, (key.public_key, *signature)), 'Account: invalid signature',
            );
        }
        assert_rejected(call(ADDRESS, *setter, (5, manual)), 'Account: invalid signature');
        assert_rejected(call(ADDRESS, *setter, (0, manual)), 'OidcRecovery: invalid new key');
        assert_rejected(call(ADDRESS, *setter, (owner, manual)), 'OidcRecovery: invalid new key');
        stop_cheat_caller_address(ADDRESS);
    }
    assert_eq!(account.recovery_state(), expected_state(1, 1, 100));
    assert_events(ref spy, ADDRESS, array![].span());
}

fn grant_delegate() {
    start_cheat_caller_address(ADDRESS, ADDRESS);
    call_contract_syscall(ADDRESS, selector!("grant_delegate"), array![ALICE.into()].span())
        .unwrap_syscall();
}

fn grant_and_write() -> Call {
    grant_delegate();
    start_cheat_caller_address(ADDRESS, ALICE);
    let delegated = call(ADDRESS, selector!("write_delegated_value"), 77);
    call_contract_syscall(delegated.to, delegated.selector, delegated.calldata).unwrap_syscall();
    delegated
}

#[test]
fn test_immediate_recovery_and_same_block_rotation_back() {
    let account = account_with_mature_anchor();
    let new_owner = KEY_PAIR_2();
    let old_owner = KEY_PAIR();
    let message = message_for(ADDRESS, MOCK_VERIFIER, new_owner.public_key, ANCHOR, EXPIRY, 0);
    let mut spy = spy_events();
    let delegated = grant_and_write();
    // Check rollback of both unauthorized calls in the recovery event stream.
    assert_rejected(call(ADDRESS, selector!("cancel_recovery"), ()), 'Account: unauthorized');
    assert_rejected(call(ADDRESS, selector!("retire_recovery"), ()), 'Account: unauthorized');
    message.recover(new_owner, 100, ANCHOR);
    assert_eq!(account.recovery_state(), expected_state(2, 2, 110));
    assert_eq!(account.pending_recovery(), EMPTY_QUEUE);
    assert_events(
        ref spy,
        ADDRESS,
        array![
            owner_removed(old_owner.public_key), owner_added(new_owner.public_key),
            recovered(new_owner.public_key, 2),
        ]
            .span(),
    );

    // Check rollback of the stale write before granting the delegate access again.
    assert_rejected(delegated, 'Mock: stale delegation');
    grant_delegate();
    let signature = get_accept_ownership_signature(ADDRESS, new_owner.public_key, old_owner);
    IPublicKeyCamelDispatcher { contract_address: ADDRESS }
        .setPublicKey(old_owner.public_key, signature);
    assert_eq!(account.recovery_state(), expected_state(3, 2, 110));
    assert_events(
        ref spy,
        ADDRESS,
        array![owner_removed(new_owner.public_key), owner_added(old_owner.public_key)].span(),
    );
    start_cheat_caller_address(ADDRESS, ALICE);
    assert_rejected(delegated, 'Mock: stale delegation');
    start_cheat_block_number_global(120);
    start_cheat_block_hash(ADDRESS, 110, 0x223344);
    assert_rejected(message.as_call(message.acceptance(new_owner)), 'OidcRecovery: fact mismatch');
}

fn cancel_with_predicted_nonce() -> (IOidcRecoveryDispatcher, RecoveryMessage) {
    let account = account_with_mature_anchor();
    let key = KEY_PAIR_2();
    let premature = RecoveryMessage {
        nonce: 2, ..message_for(ADDRESS, MOCK_VERIFIER, key.public_key, ANCHOR, EXPIRY, 0),
    };
    start_cheat_caller_address(ADDRESS, ADDRESS);
    account.cancel_recovery();
    stop_cheat_caller_address(ADDRESS);
    (account, premature)
}

#[test]
fn test_cancel_empty_queue() {
    let account = account_with_mature_anchor();
    start_cheat_caller_address(ADDRESS, ADDRESS);
    let mut spy = spy_events();
    account.cancel_recovery();
    assert_events(ref spy, ADDRESS, array![invalidated(2, 110)].span());
    assert_eq!(account.recovery_state(), expected_state(1, 2, 110));
}

#[test]
fn test_fresh_anchor_after_cancel() {
    let (account, premature) = cancel_with_predicted_nonce();
    let key = KEY_PAIR_2();
    premature.set_proof(109, block_hash(109));
    // Check rollback by retrying the predicted nonce once the fresh anchor is available.
    let call = premature.as_call(premature.acceptance(key));
    start_cheat_block_number_global(119);
    assert_rejected(call, 'OidcRecovery: anchor missing');
    start_cheat_block_number_global(120);
    assert_rejected(call, 'OidcRecovery: anchor missing');
    start_cheat_block_hash(ADDRESS, 110, 0);
    assert_rejected(call, 'OidcRecovery: anchor missing');
    assert_eq!(account.recovery_state(), expected_state(1, 2, 110));
    start_cheat_block_hash(ADDRESS, 110, ANCHOR + 1);
    assert_rejected(call, 'OidcRecovery: fact mismatch');
    let fresh = RecoveryMessage { anchor: ANCHOR + 1, ..premature };
    fresh.recover(key, 110, ANCHOR + 1);
    assert_eq!(account.recovery_state(), expected_state(2, 3, 120));
    start_cheat_block_number_global(130);
    start_cheat_block_hash(ADDRESS, 120, ANCHOR + 2);
    // The replay now names the installed owner and fails the earlier destination check.
    assert_rejected(fresh.as_call(fresh.acceptance(key)), 'OidcRecovery: invalid new key');
}

fn retired_account() {
    let account = install_first();
    start_cheat_caller_address(ADDRESS, ADDRESS);
    account.retire_recovery();
}

fn invalid_recovery_call() -> Call {
    let empty_signature: Span<felt252> = array![].span();
    call(ADDRESS, selector!("recover_owner"), (0, 0, empty_signature))
}

#[test]
fn test_anchor_before_retirement() {
    retired_account();
    assert_rejected(invalid_recovery_call(), 'OidcRecovery: anchor missing');
}

#[test]
fn test_retirement_before_key() {
    retired_account();
    after_first_install();
    assert_rejected(invalid_recovery_call(), 'OidcRecovery: retired');
}

#[test]
fn test_repeat_retirement() {
    retired_account();
    after_first_install();
    assert_rejected(call(ADDRESS, selector!("retire_recovery"), ()), 'OidcRecovery: retired');
}

#[test]
fn test_empty_queue_rejects_zero_and_nonzero_keys_at_maximum_window() {
    let account = setup();
    // Verify that both failed finalizations leave the queue empty.
    for key in [0, KEY_PAIR().public_key].span() {
        assert_rejected(
            call(ADDRESS, selector!("finalize_recovery"), *key), 'OidcRecovery: nothing pending',
        );
    }
    assert_eq!(account.pending_recovery(), EMPTY_QUEUE);
}

#[test]
#[should_panic(expected: ('Mock: wrong delegate', 'ENTRYPOINT_FAILED'))]
fn test_ungranted_delegate_cannot_act_at_generation_zero() {
    setup();
    start_cheat_caller_address(ADDRESS, 0.try_into().unwrap());
    call_contract_syscall(ADDRESS, selector!("write_delegated_value"), array![17].span())
        .unwrap_syscall();
}

#[test]
fn test_recovery_nonce_overflow_rolls_back() {
    let account = account_with_mature_anchor();
    let max_nonce: u64 = 0xffffffffffffffff;
    store_counters(ADDRESS, 1, max_nonce, 100);
    let key = get_stark_keys_from(41);
    let message = message_for(ADDRESS, MOCK_VERIFIER, key.public_key, ANCHOR, EXPIRY, 0);
    let mut spy = spy_events();
    message.set_proof(100, ANCHOR);
    // Inspect the signer, queue and counters after the overflow.
    assert_rejected(message.as_call(message.acceptance(key)), 'u64_add Overflow');
    assert_eq!(account.recovery_state(), expected_state(1, max_nonce, 100));
    assert_eq!(account.pending_recovery(), EMPTY_QUEUE);
    assert_eq!(
        IPublicKeyDispatcher { contract_address: ADDRESS }.get_public_key(), KEY_PAIR().public_key
    );
    assert_events(ref spy, ADDRESS, array![].span());
}

#[test]
fn test_immediate_rotation_overflow_restores_consumed_proof_and_owner() {
    let account = account_with_mature_anchor();
    let max_generation: u64 = 0xffffffffffffffff;
    store_counters(ADDRESS, max_generation, 1, 100);
    let key = KEY_PAIR_2();
    let message = message_for(ADDRESS, MOCK_VERIFIER, key.public_key, ANCHOR, EXPIRY, 0);
    message.set_proof(100, ANCHOR);
    // Inspect the signer, queue and counters after the overflow.
    assert_rejected(message.as_call(message.acceptance(key)), 'u64_add Overflow');
    assert_eq!(account.recovery_state(), expected_state(max_generation, 1, 100));
    assert_eq!(account.pending_recovery(), EMPTY_QUEUE);
    assert_eq!(
        IPublicKeyDispatcher { contract_address: ADDRESS }.get_public_key(), KEY_PAIR().public_key
    );
}

#[test]
#[should_panic(expected: ('OidcRecovery: stale pending', 'ENTRYPOINT_FAILED'))]
fn test_finalize_rejects_key_replaced_through_account_mixin() {
    deploy_verifier(MOCK_VERIFIER);
    declare_and_deploy_at("OidcRecoveryMixinMock", ADDRESS, array![0]);
    start_cheat_block_number_global(100);
    start_cheat_block_timestamp_global(100);
    start_cheat_chain_id_global(CHAIN_ID);
    let account = IOidcRecoveryDispatcher { contract_address: ADDRESS };
    let owner = KEY_PAIR();
    first_message(owner.public_key).recover(owner, 90, block_hash(90));
    after_first_install();
    let next = KEY_PAIR_2();
    message_for(ADDRESS, MOCK_VERIFIER, next.public_key, ANCHOR, EXPIRY, 0)
        .recover(next, 100, ANCHOR);
    let pending = account.pending_recovery();
    assert_eq!(pending.replaced_key, owner.public_key);

    // The mixin leaves the generation and queue untouched. Only the live key changes.
    let replacement = get_stark_keys_from(41);
    let signer = IPublicKeyDispatcher { contract_address: ADDRESS };
    start_cheat_caller_address(ADDRESS, ADDRESS);
    signer
        .set_public_key(
            replacement.public_key,
            get_accept_ownership_signature(ADDRESS, owner.public_key, replacement),
        );
    stop_cheat_caller_address(ADDRESS);
    assert_eq!(signer.get_public_key(), replacement.public_key);
    assert_eq!(account.recovery_state(), expected_state(1, 2, 110));
    assert_eq!(account.pending_recovery(), pending);
    start_cheat_block_number_global(111);
    start_cheat_block_timestamp_global(pending.ready_at);
    account.finalize_recovery(next.public_key);
}

/// The initializer on component state, with the mock's configuration as the only one in scope.
mod initializer_guard {
    use openzeppelin_interfaces::oidc_recovery::IOidcRecovery;
    use openzeppelin_test_common::mocks::oidc_recovery::{MOCK_VERIFIER, OidcRecoveryMock};
    use openzeppelin_test_common::oidc_recovery::IDENTITY;
    use snforge_std::{start_cheat_caller_address, test_address};
    use starknet::storage::StoragePointerWriteAccess;
    use crate::extensions::oidc_recovery::OidcRecoveryComponent;
    use crate::extensions::oidc_recovery::OidcRecoveryComponent::{
        ImmutableConfig, InitializerTrait,
    };
    use crate::extensions::oidc_recovery::storage_utils::RecoveryCounters;

    impl MockConfig of ImmutableConfig {
        const RECOVERY_DELAY: u64 = 0;
        const FINALIZE_WINDOW: u64 = 1;
        const MAX_PROOF_AGE_BLOCKS: u64 = 10;
    }

    type ComponentState = OidcRecoveryComponent::ComponentState<OidcRecoveryMock::ContractState>;

    #[test]
    #[should_panic(expected: 'OidcRecovery: initialized')]
    fn test_initializer_rejects_an_enrolled_account() {
        let mut state: ComponentState = OidcRecoveryComponent::component_state_for_testing();
        state.initializer(IDENTITY, MOCK_VERIFIER);
        state.initializer(IDENTITY, MOCK_VERIFIER);
    }

    #[test]
    #[should_panic(expected: 'OidcRecovery: initialized')]
    fn test_initializer_rejects_a_retired_account() {
        let mut state: ComponentState = OidcRecoveryComponent::component_state_for_testing();
        state.initializer(IDENTITY, MOCK_VERIFIER);
        start_cheat_caller_address(test_address(), test_address());
        state.retire_recovery();
        state.initializer(IDENTITY, MOCK_VERIFIER);
    }

    #[test]
    #[should_panic(expected: 'OidcRecovery: initialized')]
    fn test_initializer_rejects_a_rotated_account() {
        // The state `set_public_key` leaves on a host that never enrolled but holds a key.
        let mut state: ComponentState = OidcRecoveryComponent::component_state_for_testing();
        state
            .OidcRecovery_counters
            .write(RecoveryCounters { generation: 1, recovery_nonce: 0, anchor_block: 0 });
        state.initializer(IDENTITY, MOCK_VERIFIER);
    }
}

/// The initializer on component state under an invalid configuration, the only one in scope.
mod initializer_config {
    use openzeppelin_test_common::mocks::oidc_recovery::{MOCK_VERIFIER, OidcRecoveryMock};
    use openzeppelin_test_common::oidc_recovery::IDENTITY;
    use crate::extensions::oidc_recovery::OidcRecoveryComponent;
    use crate::extensions::oidc_recovery::OidcRecoveryComponent::{
        ImmutableConfig, InitializerTrait,
    };

    impl UnusableProofAgeConfig of ImmutableConfig {
        const RECOVERY_DELAY: u64 = 0;
        const FINALIZE_WINDOW: u64 = 1;
        const MAX_PROOF_AGE_BLOCKS: u64 = 9;
    }

    #[test]
    #[should_panic(expected: 'OidcRecovery: invalid config')]
    fn test_initializer_validates_the_configuration() {
        let mut state: OidcRecoveryComponent::ComponentState<OidcRecoveryMock::ContractState> =
            OidcRecoveryComponent::component_state_for_testing();
        state.initializer(IDENTITY, MOCK_VERIFIER);
    }
}

mod queue {
    use openzeppelin_interfaces::oidc_recovery::{IOidcRecovery, PendingRecovery};
    use openzeppelin_test_common::mocks::oidc_recovery::OidcRecoveryMock;
    use snforge_std::{start_cheat_block_timestamp, test_address};
    use crate::extensions::oidc_recovery::OidcRecoveryComponent;
    use crate::extensions::oidc_recovery::OidcRecoveryComponent::{ImmutableConfig, RecoveryTrait};

    impl MaxConfig of ImmutableConfig {
        const RECOVERY_DELAY: u64 = 0x100000000;
        const FINALIZE_WINDOW: u64 = 0x100000000;
        const MAX_PROOF_AGE_BLOCKS: u64 = 10;
    }

    #[test]
    fn test_queue_uses_full_width_at_maximum_delay_and_window() {
        let mut state: OidcRecoveryComponent::ComponentState<OidcRecoveryMock::ContractState> =
            OidcRecoveryComponent::component_state_for_testing();
        start_cheat_block_timestamp(test_address(), 1);
        state.queue_recovery(17, 13, 5);
        assert_eq!(
            state.pending_recovery(),
            PendingRecovery {
                new_key: 17,
                replaced_key: 13,
                ready_at: 0x100000001,
                expires_at: 0x200000001,
                epoch: 5,
            }
        );
    }
}

mod packing {
    use core::num::traits::Bounded;
    use starknet::storage_access::StorePacking;
    use crate::extensions::oidc_recovery::storage_utils::{PendingMetadata, RecoveryCounters};

    #[test]
    fn test_recovery_counters_round_trip_at_maximum() {
        let max: u64 = Bounded::MAX;
        let counters = RecoveryCounters { generation: max, recovery_nonce: max, anchor_block: max };
        let packed = StorePacking::pack(counters);
        assert_eq!(packed, 0xffffffffffffffffffffffffffffffffffffffffffffffff);
        let unpacked: RecoveryCounters = StorePacking::unpack(packed);
        assert_eq!(unpacked, counters);
    }

    #[test]
    fn test_pending_metadata_round_trip_at_maximum() {
        let max: u64 = Bounded::MAX;
        let metadata = PendingMetadata { ready_at: max, epoch: max };
        let packed = StorePacking::pack(metadata);
        assert_eq!(packed, 0xffffffffffffffffffffffffffffffff);
        let unpacked: PendingMetadata = StorePacking::unpack(packed);
        assert_eq!(unpacked, metadata);
    }
}
