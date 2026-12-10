use openzeppelin_interfaces::accounts::{
    IPublicKeyCamelDispatcher, IPublicKeyCamelDispatcherTrait, IPublicKeyDispatcher,
    IPublicKeyDispatcherTrait,
};
use openzeppelin_interfaces::social_recovery::{
    ISocialRecoveryDispatcher, ISocialRecoveryDispatcherTrait,
};
use openzeppelin_test_common::account::get_accept_ownership_signature;
use openzeppelin_test_common::mocks::social_recovery::MOCK_VERIFIER;
use openzeppelin_test_common::social_recovery::{
    CHAIN_ID, IDENTITY, PROOF_VERSION, RecoveryMessage, RecoveryMessageTrait,
    VIRTUAL_OS_CONFIG_HASH, VIRTUAL_OS_PROGRAM_HASH, assert_events, assert_rejected, block_hash,
    call, deploy_verifier, message_for, owner_added, owner_removed, proof_facts, recovered,
};
use openzeppelin_testing::constants::stark::{KEY_PAIR, KEY_PAIR_2};
use openzeppelin_testing::constants::{ALICE, BOB};
use openzeppelin_testing::signing::get_stark_keys_from;
use openzeppelin_testing::{declare_and_deploy_at, spy_events};
use snforge_std::{
    start_cheat_block_hash, start_cheat_block_number_global, start_cheat_block_timestamp_global,
    start_cheat_caller_address, start_cheat_chain_id_global, start_cheat_proof_facts,
    stop_cheat_caller_address, store,
};
use starknet::syscalls::call_contract_syscall;
use starknet::{ContractAddress, SyscallResultTrait};
use crate::extensions::social_recovery::SocialRecoveryComponent::{Errors, ImmutableConfig};

/// A proof version outside the protocol's admitted set (`'PROOF1'`, `'PROOF2'`).
const UNSUPPORTED_PROOF_VERSION: felt252 = 'PROOF_UNSUPPORTED';

const ANCHOR: felt252 = 0x12344321;
const ADDRESS: ContractAddress = 0x12345.try_into().unwrap();
const EXPIRY: u64 = 900;

impl Config<const DELAY: u64, const WINDOW: u64, const AGE: u64> of ImmutableConfig {
    const VERIFIER: ContractAddress = MOCK_VERIFIER;
    const RECOVERY_DELAY: u64 = DELAY;
    const FINALIZE_WINDOW: u64 = WINDOW;
    const MAX_PROOF_AGE_BLOCKS: u64 = AGE;
}

impl ZeroVerifierConfig of ImmutableConfig {
    const VERIFIER: ContractAddress = 0.try_into().unwrap();
    const RECOVERY_DELAY: u64 = 0;
    const FINALIZE_WINDOW: u64 = 1;
    const MAX_PROOF_AGE_BLOCKS: u64 = 10;
}

fn setup() -> ISocialRecoveryDispatcher {
    deploy_verifier(MOCK_VERIFIER);
    declare_and_deploy_at("SocialRecoveryMock", ADDRESS, array![IDENTITY]);
    start_cheat_block_number_global(100);
    start_cheat_block_timestamp_global(100);
    start_cheat_chain_id_global(CHAIN_ID);
    ISocialRecoveryDispatcher { contract_address: ADDRESS }
}

fn first_message(new_key: felt252) -> RecoveryMessage {
    message_for(ADDRESS, MOCK_VERIFIER, new_key, 0, EXPIRY, 0)
}

fn install_first() -> ISocialRecoveryDispatcher {
    let account = setup();
    first_message(KEY_PAIR().public_key).recover(KEY_PAIR(), 90, block_hash(90));
    account
}

fn after_first_install() {
    start_cheat_block_number_global(110);
    start_cheat_block_hash(ADDRESS, 100, ANCHOR);
}

#[test]
fn test_valid_config_boundaries() {
    Config::<0, 1, 10>::validate();
    Config::<0x100000000, 0x100000000, 0xffffffffffffffff>::validate();
}

#[test]
#[should_panic(expected: 'SocialRecovery: invalid config')]
fn test_config_rejects_zero_verifier() {
    ZeroVerifierConfig::validate();
}

#[test]
#[should_panic(expected: 'SocialRecovery: invalid config')]
fn test_config_rejects_zero_window() {
    Config::<0, 0, 10>::validate();
}

#[test]
#[should_panic(expected: 'SocialRecovery: invalid config')]
fn test_config_rejects_oversized_delay() {
    Config::<0x100000001, 1, 10>::validate();
}

#[test]
#[should_panic(expected: 'SocialRecovery: invalid config')]
fn test_config_rejects_oversized_window() {
    Config::<0, 0x100000001, 10>::validate();
}

#[test]
#[should_panic(expected: 'SocialRecovery: invalid config')]
fn test_config_rejects_unusable_proof_age() {
    Config::<0, 1, 9>::validate();
}

#[test]
fn test_error_reasons_match_documented_strings() {
    // Wallets match these revert reasons, so a changed string must fail a test.
    assert_eq!(Errors::RECOVERY_RETIRED, 'SocialRecovery: retired');
    assert_eq!(Errors::INVALID_NEW_KEY, 'SocialRecovery: invalid new key');
    assert_eq!(Errors::NO_PROOF_FACTS, 'SocialRecovery: no proof facts');
    assert_eq!(Errors::MALFORMED_PROOF_FACTS, 'SocialRecovery: malformed facts');
    assert_eq!(Errors::FACT_MISMATCH, 'SocialRecovery: fact mismatch');
    assert_eq!(Errors::TOKEN_EXPIRED, 'SocialRecovery: token expired');
    assert_eq!(Errors::PROOF_TOO_OLD, 'SocialRecovery: proof too old');
    assert_eq!(Errors::INVALID_ACCEPTANCE, 'SocialRecovery: bad acceptance');
    assert_eq!(Errors::NO_PENDING_RECOVERY, 'SocialRecovery: nothing pending');
    assert_eq!(Errors::RECOVERY_NOT_READY, 'SocialRecovery: not ready');
    assert_eq!(Errors::RECOVERY_EXPIRED, 'SocialRecovery: expired');
    assert_eq!(Errors::REVOKED_SINCE_QUEUED, 'SocialRecovery: revoked');
    assert_eq!(Errors::STALE_PENDING_RECOVERY, 'SocialRecovery: stale pending');
    assert_eq!(Errors::ANCHOR_NOT_AVAILABLE, 'SocialRecovery: anchor missing');
    assert_eq!(Errors::INVALID_CONFIG, 'SocialRecovery: invalid config');
    assert_eq!(Errors::ALREADY_INITIALIZED, 'SocialRecovery: initialized');
}

#[test]
fn test_independent_wire_and_acceptance_vectors() {
    let account = setup();
    // Generated with @scure/starknet 1.1.0, using private keys 0x1234 and 0x5678.
    let first = 0x26da8d11938b76025862be14fdb8b28438827f73e75e86f7bfa38b196951fa7;
    let second = 0x2fc9978e4a968de7ece81e58f678bc77946375f08d41f2a865f2671e1e21197;
    let fact = 0x57994ffce58d98368e0f05791318d88b36a2c362a2ee321902916f187d540cb;
    assert_eq!(first_message(first).fact(), fact);
    start_cheat_proof_facts(ADDRESS, proof_facts(90, block_hash(90), array![fact].span()));
    account
        .recover_owner(
            first,
            EXPIRY,
            array![
                0x72a91f18b9be0f1c9fdd8422afafe1365654861fd2f10bf0168dc9cf264b971,
                0x939f472833e89fac390403c8a0077bc447d4c608981bb41ec76c289c69776b,
            ]
                .span(),
        );
    // Second SDK vector at the same address, now binding both an incumbent and a block hash.
    let anchored = message_for(ADDRESS, MOCK_VERIFIER, second, ANCHOR, EXPIRY, 0);
    assert_eq!(anchored.fact(), 0x31f0150b3bc42b1c316ed15f088edc94b87b2c46ba9a780cd28f71d88879025,);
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
    assert_eq!(account.recovery_state(), (IDENTITY, 2, 1, 100));
}

#[test]
fn test_proof_envelope_requires_exact_encoding_and_accepts_membership() {
    let account = setup();
    let key = KEY_PAIR();
    let message = first_message(key.public_key);
    let submission = message.as_call(message.acceptance(key));
    assert_rejected(submission, 'SocialRecovery: no proof facts');
    start_cheat_proof_facts(ADDRESS, proof_facts(90, block_hash(90), array![].span()));
    assert_rejected(submission, 'SocialRecovery: fact mismatch');
    start_cheat_proof_facts(ADDRESS, array![1].span());
    assert_rejected(submission, 'SocialRecovery: malformed facts');
    let fact = message.fact();
    // Every envelope has the protocol's header and names base block 90 with the same hash; each
    // malformed one breaks only its encoding.
    let (v, p, c) = (PROOF_VERSION, VIRTUAL_OS_PROGRAM_HASH, VIRTUAL_OS_CONFIG_HASH);
    let h = block_hash(90);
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
        assert_rejected(submission, 'SocialRecovery: malformed facts');
    }
    assert_eq!(account.recovery_state(), (IDENTITY, 0, 0, 0));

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
    assert_eq!(account.recovery_state(), (IDENTITY, 1, 1, 100));
}

#[test]
fn test_every_fact_field_is_bound_and_relayer_is_not_bound() {
    let account = setup();
    let key = KEY_PAIR();
    let message = first_message(key.public_key);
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
    for mismatch in mismatches {
        start_cheat_proof_facts(
            ADDRESS, proof_facts(90, block_hash(90), array![mismatch.fact()].span()),
        );
        assert_rejected(submission, 'SocialRecovery: fact mismatch');
    }
    message.set_proof(90, block_hash(90));
    let other_message = RecoveryMessage { new_key: other_key.public_key, ..message };
    assert_rejected(
        other_message.as_call(other_message.acceptance(other_key)), 'SocialRecovery: fact mismatch',
    );
    assert_eq!(account.recovery_state(), (IDENTITY, 0, 0, 0));
    assert_events(ref spy, ADDRESS, array![].span());

    // Run the same transition in two equivalent deployments at this address in isolated tests.
    install_from_relayer(ALICE, message);
}

#[test]
fn test_identical_first_transition_from_second_relayer() {
    setup();
    install_from_relayer(BOB, first_message(KEY_PAIR().public_key));
}

fn install_from_relayer(relayer: ContractAddress, message: RecoveryMessage) {
    start_cheat_caller_address(ADDRESS, relayer);
    message.recover(KEY_PAIR(), 90, block_hash(90));
    let account = ISocialRecoveryDispatcher { contract_address: ADDRESS };
    assert_eq!(account.recovery_state(), (IDENTITY, 1, 1, 100));
}

#[test]
fn test_proof_age_equalities_and_recovery_fault_order() {
    let account = setup();
    let key = KEY_PAIR();
    let message = first_message(key.public_key);
    let submission = message.as_call(array![].span());
    let zero = RecoveryMessage { new_key: 0, ..message };
    assert_rejected(zero.as_call(array![].span()), 'SocialRecovery: invalid new key');
    assert_rejected(submission, 'SocialRecovery: no proof facts');
    start_cheat_proof_facts(ADDRESS, array![8].span());
    assert_rejected(submission, 'SocialRecovery: malformed facts');
    start_cheat_proof_facts(ADDRESS, proof_facts(89, block_hash(89), array![1].span()));
    assert_rejected(submission, 'SocialRecovery: fact mismatch');
    message.set_proof(89, block_hash(89));
    assert_rejected(submission, 'SocialRecovery: proof too old');
    message.set_proof(101, block_hash(101));
    assert_rejected(submission, 'SocialRecovery: proof too old');
    message.set_proof(90, block_hash(90));
    assert_rejected(submission, 'SocialRecovery: bad acceptance');
    // Account-side age boundary only: the account accepts a base 9 blocks behind and proceeds to
    // the acceptance check, but the protocol would not admit such a proof.
    message.set_proof(91, block_hash(91));
    assert_rejected(submission, 'SocialRecovery: bad acceptance');
    // Account-side boundary only: the account accepts a base equal to the current block (not in
    // the future) and proceeds to the acceptance check; the protocol would not admit it.
    message.set_proof(100, block_hash(100));
    assert_rejected(submission, 'SocialRecovery: bad acceptance');
    message.recover(key, 90, block_hash(90));
    assert_eq!(account.recovery_state(), (IDENTITY, 1, 1, 100));
}

#[test]
fn test_expiry_precedes_proof_age() {
    // A later block whose timestamp is the expiry, with a base 12 blocks behind: both bounds are
    // exceeded and the expiry is reported.
    setup();
    let key = KEY_PAIR();
    let message = first_message(key.public_key);
    start_cheat_block_number_global(101);
    start_cheat_block_timestamp_global(EXPIRY);
    message.set_proof(89, block_hash(89));
    assert_rejected(message.as_call(message.acceptance(key)), 'SocialRecovery: token expired');
}

#[test]
fn test_recovery_rejects_off_curve_key_and_wrong_acceptances() {
    let account = setup();
    let key = KEY_PAIR();
    let message = first_message(key.public_key);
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
    for signature in invalid {
        assert_rejected(message.as_call(signature), 'SocialRecovery: bad acceptance');
    }
    // 5 is not an x-coordinate on the Stark curve.
    let invalid_key = first_message(5);
    invalid_key.set_proof(90, block_hash(90));
    assert_rejected(
        invalid_key.as_call(invalid_key.acceptance(key)), 'SocialRecovery: bad acceptance',
    );
    assert_eq!(account.recovery_state(), (IDENTITY, 0, 0, 0));
    assert_eq!(account.pending_recovery(), (0, 0, 0, 0));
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
    for setter in [selector!("set_public_key"), selector!("setPublicKey")].span() {
        let rotate = call(ADDRESS, *setter, (key.public_key, manual));
        assert_rejected(rotate, 'Account: unauthorized');
        start_cheat_caller_address(ADDRESS, ADDRESS);
        let acceptance = first_message(key.public_key).acceptance(key);
        assert_rejected(
            call(ADDRESS, *setter, (key.public_key, acceptance)), 'Account: invalid signature',
        );
        for malformed in [array![1].span(), array![1, 2, 3].span()].span() {
            assert_rejected(
                call(ADDRESS, *setter, (key.public_key, *malformed)), 'Account: invalid signature',
            );
        }
        assert_rejected(call(ADDRESS, *setter, (5, manual)), 'Account: invalid signature');
        assert_rejected(call(ADDRESS, *setter, (0, manual)), 'SocialRecovery: invalid new key');
        assert_rejected(call(ADDRESS, *setter, (owner, manual)), 'SocialRecovery: invalid new key');
        stop_cheat_caller_address(ADDRESS);
    }
    assert_eq!(account.recovery_state(), (IDENTITY, 1, 1, 100));
    assert_events(ref spy, ADDRESS, array![].span());
}

#[test]
fn test_immediate_recovery_and_same_block_manual_rotation_back() {
    let account = install_first();
    after_first_install();
    let new_owner = KEY_PAIR_2();
    let old_owner = KEY_PAIR();
    let message = message_for(ADDRESS, MOCK_VERIFIER, new_owner.public_key, ANCHOR, EXPIRY, 0);
    let mut spy = spy_events();

    start_cheat_caller_address(ADDRESS, ADDRESS);
    call_contract_syscall(ADDRESS, selector!("grant_delegate"), array![ALICE.into()].span())
        .unwrap_syscall();
    start_cheat_caller_address(ADDRESS, ALICE);
    let delegated = call(ADDRESS, selector!("write_delegated_value"), 77);
    call_contract_syscall(delegated.to, delegated.selector, delegated.calldata).unwrap_syscall();
    assert_rejected(call(ADDRESS, selector!("cancel_recovery"), ()), 'Account: unauthorized');
    assert_rejected(call(ADDRESS, selector!("retire_recovery"), ()), 'Account: unauthorized');

    message.recover(new_owner, 100, ANCHOR);
    assert_eq!(account.recovery_state(), (IDENTITY, 2, 2, 110));
    assert_eq!(account.pending_recovery(), (0, 0, 0, 0));
    assert_events(
        ref spy,
        ADDRESS,
        array![
            owner_removed(old_owner.public_key), owner_added(new_owner.public_key),
            recovered(new_owner.public_key, 2),
        ]
            .span(),
    );
    assert_rejected(delegated, 'Mock: stale delegation');

    start_cheat_caller_address(ADDRESS, ADDRESS);
    call_contract_syscall(ADDRESS, selector!("grant_delegate"), array![ALICE.into()].span())
        .unwrap_syscall();
    let signature = get_accept_ownership_signature(ADDRESS, new_owner.public_key, old_owner);
    IPublicKeyCamelDispatcher { contract_address: ADDRESS }
        .setPublicKey(old_owner.public_key, signature);
    assert_eq!(account.recovery_state(), (IDENTITY, 3, 2, 110));
    assert_events(
        ref spy,
        ADDRESS,
        array![owner_removed(new_owner.public_key), owner_added(old_owner.public_key)].span(),
    );
    start_cheat_caller_address(ADDRESS, ALICE);
    assert_rejected(delegated, 'Mock: stale delegation');
    start_cheat_block_number_global(120);
    start_cheat_block_hash(ADDRESS, 110, 0x223344);
    assert_rejected(
        message.as_call(message.acceptance(new_owner)), 'SocialRecovery: fact mismatch',
    );
}

#[test]
fn test_cancel_anchor_buffer_and_stale_predicted_nonce() {
    let account = install_first();
    after_first_install();
    let key = KEY_PAIR_2();
    let premature = RecoveryMessage {
        nonce: 2, ..message_for(ADDRESS, MOCK_VERIFIER, key.public_key, ANCHOR, EXPIRY, 0),
    };
    start_cheat_caller_address(ADDRESS, ADDRESS);
    account.cancel_recovery();
    stop_cheat_caller_address(ADDRESS);
    assert_eq!(account.recovery_state(), (IDENTITY, 1, 2, 110));
    let call = premature.as_call(premature.acceptance(key));
    premature.set_proof(109, block_hash(109));
    start_cheat_block_number_global(119);
    assert_rejected(call, 'SocialRecovery: anchor missing');
    start_cheat_block_number_global(120);
    assert_rejected(call, 'SocialRecovery: anchor missing');
    start_cheat_block_hash(ADDRESS, 110, 0);
    assert_rejected(call, 'SocialRecovery: anchor missing');
    start_cheat_block_hash(ADDRESS, 110, ANCHOR + 1);
    assert_rejected(call, 'SocialRecovery: fact mismatch');
    let fresh = RecoveryMessage { anchor: ANCHOR + 1, ..premature };
    fresh.recover(key, 110, ANCHOR + 1);
    assert_eq!(account.recovery_state(), (IDENTITY, 2, 3, 120));
    start_cheat_block_number_global(130);
    start_cheat_block_hash(ADDRESS, 120, ANCHOR + 2);
    // The replay now names the installed owner and fails the earlier destination check.
    assert_rejected(fresh.as_call(fresh.acceptance(key)), 'SocialRecovery: invalid new key');
}

#[test]
fn test_retired_fault_follows_anchor_and_precedes_invalid_key() {
    let account = install_first();
    start_cheat_caller_address(ADDRESS, ADDRESS);
    account.retire_recovery();
    let empty_signature: Span<felt252> = array![].span();
    let invalid = call(ADDRESS, selector!("recover_owner"), (0, 0, empty_signature));
    assert_rejected(invalid, 'SocialRecovery: anchor missing');
    after_first_install();
    assert_rejected(invalid, 'SocialRecovery: retired');
    assert_rejected(call(ADDRESS, selector!("retire_recovery"), ()), 'SocialRecovery: retired');
}

#[test]
fn test_empty_queue_rejects_zero_and_nonzero_keys_at_maximum_window() {
    let account = setup();
    for key in [0, KEY_PAIR().public_key].span() {
        assert_rejected(
            call(ADDRESS, selector!("finalize_recovery"), *key), 'SocialRecovery: nothing pending',
        );
    }
    assert_eq!(account.pending_recovery(), (0, 0, 0, 0));
}

#[test]
fn test_ungranted_delegate_cannot_act_at_generation_zero() {
    setup();
    start_cheat_caller_address(ADDRESS, 0.try_into().unwrap());
    assert_rejected(call(ADDRESS, selector!("write_delegated_value"), 17), 'Mock: wrong delegate');
}

#[test]
fn test_recovery_nonce_overflow_rolls_back() {
    let account = install_first();
    after_first_install();
    let max_nonce: u64 = 0xffffffffffffffff;
    store(ADDRESS, selector!("SocialRecovery_recovery_nonce"), array![max_nonce.into()].span());
    let key = get_stark_keys_from(41);
    let message = message_for(ADDRESS, MOCK_VERIFIER, key.public_key, ANCHOR, EXPIRY, 0);
    let mut spy = spy_events();
    message.set_proof(100, ANCHOR);
    assert_rejected(message.as_call(message.acceptance(key)), 'u64_add Overflow');
    assert_eq!(account.recovery_state(), (IDENTITY, 1, max_nonce, 100));
    assert_eq!(account.pending_recovery(), (0, 0, 0, 0));
    assert_eq!(
        IPublicKeyDispatcher { contract_address: ADDRESS }.get_public_key(), KEY_PAIR().public_key
    );
    assert_events(ref spy, ADDRESS, array![].span());
}

#[test]
fn test_immediate_rotation_overflow_restores_consumed_proof_and_owner() {
    let account = install_first();
    after_first_install();
    let max_generation: u64 = 0xffffffffffffffff;
    store(ADDRESS, selector!("SocialRecovery_generation"), array![max_generation.into()].span());
    let key = KEY_PAIR_2();
    let message = message_for(ADDRESS, MOCK_VERIFIER, key.public_key, ANCHOR, EXPIRY, 0);
    message.set_proof(100, ANCHOR);
    assert_rejected(message.as_call(message.acceptance(key)), 'u64_add Overflow');
    assert_eq!(account.recovery_state(), (IDENTITY, max_generation, 1, 100));
    assert_eq!(account.pending_recovery(), (0, 0, 0, 0));
    assert_eq!(
        IPublicKeyDispatcher { contract_address: ADDRESS }.get_public_key(), KEY_PAIR().public_key
    );
}

/// The initializer on component state, with the mock's configuration as the only one in scope.
mod initializer_guard {
    use openzeppelin_interfaces::social_recovery::ISocialRecovery;
    use openzeppelin_test_common::mocks::social_recovery::{MOCK_VERIFIER, SocialRecoveryMock};
    use openzeppelin_test_common::social_recovery::IDENTITY;
    use snforge_std::{start_cheat_caller_address, test_address};
    use starknet::ContractAddress;
    use starknet::storage::StoragePointerWriteAccess;
    use crate::extensions::social_recovery::SocialRecoveryComponent;
    use crate::extensions::social_recovery::SocialRecoveryComponent::{
        ImmutableConfig, InitializerTrait,
    };

    impl MockConfig of ImmutableConfig {
        const VERIFIER: ContractAddress = MOCK_VERIFIER;
        const RECOVERY_DELAY: u64 = 0;
        const FINALIZE_WINDOW: u64 = 1;
        const MAX_PROOF_AGE_BLOCKS: u64 = 10;
    }

    type ComponentState =
        SocialRecoveryComponent::ComponentState<SocialRecoveryMock::ContractState>;

    #[test]
    #[should_panic(expected: 'SocialRecovery: initialized')]
    fn test_initializer_rejects_an_enrolled_account() {
        let mut state: ComponentState = SocialRecoveryComponent::component_state_for_testing();
        state.initializer(IDENTITY);
        state.initializer(IDENTITY);
    }

    #[test]
    #[should_panic(expected: 'SocialRecovery: initialized')]
    fn test_initializer_rejects_a_retired_account() {
        let mut state: ComponentState = SocialRecoveryComponent::component_state_for_testing();
        state.initializer(IDENTITY);
        start_cheat_caller_address(test_address(), test_address());
        state.retire_recovery();
        state.initializer(IDENTITY);
    }

    #[test]
    #[should_panic(expected: 'SocialRecovery: initialized')]
    fn test_initializer_rejects_a_rotated_account() {
        // The state `set_public_key` leaves on a host that never enrolled but holds a key.
        let mut state: ComponentState = SocialRecoveryComponent::component_state_for_testing();
        state.SocialRecovery_generation.write(1);
        state.initializer(IDENTITY);
    }
}

/// The initializer on component state under an invalid configuration, the only one in scope.
mod initializer_config {
    use openzeppelin_test_common::mocks::social_recovery::{MOCK_VERIFIER, SocialRecoveryMock};
    use openzeppelin_test_common::social_recovery::IDENTITY;
    use starknet::ContractAddress;
    use crate::extensions::social_recovery::SocialRecoveryComponent;
    use crate::extensions::social_recovery::SocialRecoveryComponent::{
        ImmutableConfig, InitializerTrait,
    };

    impl UnusableProofAgeConfig of ImmutableConfig {
        const VERIFIER: ContractAddress = MOCK_VERIFIER;
        const RECOVERY_DELAY: u64 = 0;
        const FINALIZE_WINDOW: u64 = 1;
        const MAX_PROOF_AGE_BLOCKS: u64 = 9;
    }

    #[test]
    #[should_panic(expected: 'SocialRecovery: invalid config')]
    fn test_initializer_validates_the_configuration() {
        let mut state: SocialRecoveryComponent::ComponentState<SocialRecoveryMock::ContractState> =
            SocialRecoveryComponent::component_state_for_testing();
        state.initializer(IDENTITY);
    }
}
