use openzeppelin_account::extensions::SRC9Component::SNIP12MetadataImpl;
use openzeppelin_account::extensions::oidc_recovery::storage_utils::{
    PendingMetadata, RecoveryCounters,
};
use openzeppelin_account::extensions::src9::snip12_utils::OutsideExecutionStructHash;
use openzeppelin_interfaces::accounts::{
    IPublicKeyCamelDispatcher, IPublicKeyCamelDispatcherTrait, IPublicKeyDispatcher,
    IPublicKeyDispatcherTrait, ISRC6_ID,
};
use openzeppelin_interfaces::introspection::ISRC5_ID;
use openzeppelin_interfaces::oidc_recovery::{IOIDC_RECOVERY_ID, PendingRecovery, RecoveryState};
use openzeppelin_interfaces::src9::{ISRC9_V2_ID, OutsideExecution};
use openzeppelin_test_common::account::get_accept_ownership_signature;
use openzeppelin_test_common::mocks::oidc_recovery::MOCK_VERIFIER as VERIFIER;
use openzeppelin_test_common::oidc_recovery::{
    CHAIN_ID, EMPTY_QUEUE, IDENTITY, RecoveryMessage, RecoveryMessageTrait, assert_events,
    assert_rejected, block_hash, call, canceled, deploy_verifier, event, expected_state,
    invalidated, message_for, owner_added, owner_removed, proof_facts, queued, recovered,
    store_counters,
};
use openzeppelin_testing::constants::stark::{KEY_PAIR, KEY_PAIR_2};
use openzeppelin_testing::constants::{ALICE, BOB, CLASS_HASH_ZERO, ZERO};
use openzeppelin_testing::events::ExpectedEventTrait;
use openzeppelin_testing::signing::{SerializedSigning, StarkKeyPair, get_stark_keys_from};
use openzeppelin_testing::{declare_and_deploy, declare_class, spy_events};
use openzeppelin_utils::cryptography::snip12::OffchainMessageHash;
use openzeppelin_utils::deployments::calculate_contract_address_from_udc;
use snforge_std::trace::get_call_trace;
use snforge_std::{
    ContractClassTrait, get_class_hash, load, start_cheat_block_hash,
    start_cheat_block_number_global, start_cheat_block_timestamp_global, start_cheat_caller_address,
    start_cheat_chain_id_global, start_cheat_signature_global, start_cheat_transaction_hash_global,
    start_cheat_transaction_version_global, stop_cheat_caller_address, store,
};
use starknet::account::Call;
use starknet::storage::StoragePointerReadAccess;
use starknet::syscalls::call_contract_syscall;
use starknet::{ClassHash, ContractAddress, SyscallResultTrait};
use crate::OidcRecoveryAccountUpgradeable;
use crate::interfaces::{
    OidcRecoveryAccountUpgradeableABIDispatcher as OidcRecoveryAccount,
    OidcRecoveryAccountUpgradeableABIDispatcherTrait,
};

const DELAY: u64 = 172800;
const WINDOW: u64 = 604800;
const NOW: u64 = 100;
const BLOCK: u64 = 3000;
const EXPIRY: u64 = 900;
const ANCHOR: felt252 = 0x12344321;
const EPOCH: u64 = 3;
const TX_HASH: felt252 = 0x7890;
const ANY_CALLER: ContractAddress = 'ANY_CALLER'.try_into().unwrap();

/// The earliest `valid_until` the V1 verifier can emit that is still live at `now`: it rounds the
/// token expiry down to a multiple of 900 and the account requires `now < valid_until`.
fn expiry_after(now: u64) -> u64 {
    (now / 900 + 1) * 900
}

fn set_time(now: u64) {
    assert!(now >= starknet::get_block_timestamp(), "time must not decrease");
    start_cheat_block_timestamp_global(now);
}

fn set_block(block_number: u64) {
    assert!(block_number > starknet::get_block_number(), "block must increase");
    start_cheat_block_number_global(block_number);
}

fn set_epoch(epoch: u64) {
    let update = call(VERIFIER, selector!("set_epoch"), epoch);
    call_contract_syscall(update.to, update.selector, update.calldata).unwrap_syscall();
}

fn prepare_environment() {
    deploy_verifier(VERIFIER);
    set_epoch(EPOCH);
    set_block(BLOCK);
    set_time(NOW);
    start_cheat_chain_id_global(CHAIN_ID);
    start_cheat_transaction_version_global(3);
}

fn deploy() -> OidcRecoveryAccount {
    prepare_environment();
    let contract_address = declare_and_deploy(
        "OidcRecoveryAccountUpgradeable", array![IDENTITY, VERIFIER.into()],
    );
    OidcRecoveryAccount { contract_address }
}

fn install(account: OidcRecoveryAccount) {
    let key = KEY_PAIR();
    message_for(account.contract_address, VERIFIER, key.public_key, 0, EXPIRY, EPOCH)
        .recover(key, BLOCK - 10, block_hash(BLOCK - 10));
}

fn installed_account() -> OidcRecoveryAccount {
    let account = deploy();
    install(account);
    account
}

/// Moves the chain to a later block with timestamp `now`. A block has one timestamp, so the time
/// changes only together with the height, and it never decreases.
fn advance(block: u64, now: u64) {
    set_block(block);
    set_time(now);
}

/// Cheats the hash of `anchor_block` and moves to the first block where it is readable, keeping
/// the timestamp.
fn mature_anchor(account: OidcRecoveryAccount, anchor_block: u64, anchor: felt252) {
    mature_anchor_at(account, anchor_block, anchor, starknet::get_block_timestamp());
}

/// As `mature_anchor`, with the new block's timestamp `now`.
fn mature_anchor_at(account: OidcRecoveryAccount, anchor_block: u64, anchor: felt252, now: u64) {
    start_cheat_block_hash(account.contract_address, anchor_block, anchor);
    advance(anchor_block + 10, now);
}

/// Asserts that the last transition was recorded in the current block.
fn assert_anchor_is_current_block(account: OidcRecoveryAccount) {
    let anchor_block = account.recovery_state().anchor_block;
    assert_eq!(anchor_block, starknet::get_block_number());
}

fn queue(account: OidcRecoveryAccount) -> RecoveryMessage {
    let next = KEY_PAIR_2();
    let message = message_for(
        account.contract_address, VERIFIER, next.public_key, ANCHOR, EXPIRY, EPOCH,
    );
    message.recover(next, BLOCK, ANCHOR);
    message
}

fn queued_account() -> (OidcRecoveryAccount, RecoveryMessage) {
    let account = installed_account();
    mature_anchor(account, BLOCK, ANCHOR);
    (account, queue(account))
}

fn pending_key() -> felt252 {
    KEY_PAIR_2().public_key
}

fn execute(call: Call) -> Span<felt252> {
    call_contract_syscall(call.to, call.selector, call.calldata).unwrap_syscall()
}

fn envelope(nonce: felt252, calls: Span<Call>) -> OutsideExecution {
    OutsideExecution {
        caller: ANY_CALLER, nonce, execute_after: 0, execute_before: 0xffffffffffffffff, calls,
    }
}

fn signed_outside(
    account: OidcRecoveryAccount, request: OutsideExecution, signer: StarkKeyPair,
) -> Call {
    let signature = signer.serialized_sign(request.get_message_hash(account.contract_address));
    call(
        account.contract_address, selector!("execute_from_outside_v2"), (request, signature.span()),
    )
}

fn owner_calls(account: OidcRecoveryAccount, nonce: felt252, calls: Span<Call>) {
    execute(signed_outside(account, envelope(nonce, calls), KEY_PAIR()));
}

fn finalize_call(account: OidcRecoveryAccount, key: felt252) -> Call {
    call(account.contract_address, selector!("finalize_recovery"), key)
}

fn upgrade_call(account: OidcRecoveryAccount, class_hash: ClassHash) -> Call {
    call(account.contract_address, selector!("upgrade"), class_hash)
}

fn assert_only_epoch_call(address: ContractAddress, selector: felt252) {
    let trace = get_call_trace();
    let root_calls = trace.nested_calls.span();
    let last = root_calls.at(root_calls.len() - 1);
    assert_eq!(*last.entry_point.contract_address, address);
    assert_eq!(*last.entry_point.entry_point_selector, selector);
    assert_eq!(last.nested_calls.len(), 1);
    let epoch = last.nested_calls.at(0);
    assert_eq!(*epoch.entry_point.contract_address, VERIFIER);
    assert_eq!(*epoch.entry_point.entry_point_selector, selector!("revocation_epoch"));
    assert_eq!(*epoch.entry_point.caller_address, address);
    assert!(epoch.entry_point.calldata.is_empty());
    assert!(epoch.nested_calls.is_empty());
}

#[derive(Drop, PartialEq, Debug)]
struct RecoverySnapshot {
    state: RecoveryState,
    pending: PendingRecovery,
    public_key: felt252,
}

fn recovery_snapshot(account: OidcRecoveryAccount) -> RecoverySnapshot {
    RecoverySnapshot {
        state: account.recovery_state(),
        pending: account.pending_recovery(),
        public_key: account.get_public_key(),
    }
}

fn assert_no_queue(account: OidcRecoveryAccount) {
    assert_eq!(account.pending_recovery(), EMPTY_QUEUE);
    for field in [
        selector!("OidcRecovery_pending_key"), selector!("OidcRecovery_replaced_key"),
        selector!("OidcRecovery_pending_metadata"),
    ]
        .span() {
        assert_eq!(*load(account.contract_address, *field, 1).at(0), 0);
    };
}

#[test]
fn test_constructor() {
    let mut spy = spy_events();
    let account = deploy();
    let address = account.contract_address;
    assert_events(ref spy, address, array![owner_added(0)].span());
    assert_eq!(account.recovery_state(), expected_state(0, 0, 0));
    assert_no_queue(account);
    assert_eq!(account.get_public_key(), 0);
    assert_eq!(account.getPublicKey(), 0);
    assert_events(ref spy, address, array![].span());
}

#[test]
fn test_supported_interfaces() {
    let account = deploy();
    let mut spy = spy_events();
    for id in [IOIDC_RECOVERY_ID, ISRC5_ID, ISRC6_ID, ISRC9_V2_ID].span() {
        assert!(account.supports_interface(*id));
    }
    assert!(!account.supports_interface(0x951));
    assert_events(ref spy, account.contract_address, array![].span());
}

#[test]
fn test_first_install_after_rejected_finalization_and_missing_proof() {
    let account = deploy();
    let address = account.contract_address;
    let mut spy = spy_events();
    // Check rollback of both failures before installing the first signer.
    assert_rejected(finalize_call(account, 0), 'OidcRecovery: nothing pending');
    let empty_signature: Span<felt252> = array![].span();
    assert_rejected(
        call(address, selector!("recover_owner"), (KEY_PAIR().public_key, EXPIRY, empty_signature)),
        'OidcRecovery: no proof facts',
    );
    assert_events(ref spy, address, array![].span());

    install(account);
    assert_only_epoch_call(address, selector!("recover_owner"));
    let public_key = KEY_PAIR().public_key;
    assert_eq!(account.get_public_key(), public_key);
    assert_eq!(account.getPublicKey(), public_key);
    assert_eq!(account.recovery_state(), expected_state(1, 1, BLOCK));
    assert_no_queue(account);
    assert_events(
        ref spy,
        address,
        array![owner_removed(0), owner_added(public_key), recovered(public_key, 1)].span(),
    );
}

#[test]
#[should_panic(expected: 'OidcRecovery: invalid identity')]
fn test_constructor_rejects_zero_identity() {
    declare_class("OidcRecoveryAccountUpgradeable")
        .deploy(@array![0, VERIFIER.into()])
        .unwrap_syscall();
}

#[test]
#[should_panic(expected: 'OidcRecovery: invalid verifier')]
fn test_constructor_rejects_zero_verifier() {
    declare_class("OidcRecoveryAccountUpgradeable").deploy(@array![IDENTITY, 0]).unwrap_syscall();
}

fn sign_transaction(key: StarkKeyPair) -> Array<felt252> {
    let signature = key.serialized_sign(TX_HASH);
    start_cheat_transaction_hash_global(TX_HASH);
    start_cheat_signature_global(signature.span());
    signature
}

fn assert_native_validation_rejected(account: OidcRecoveryAccount) {
    let address = account.contract_address;
    let calls: Span<Call> = array![].span();
    assert_rejected(call(address, selector!("__validate__"), calls), 'Account: invalid signature');
    assert_rejected(
        call(address, selector!("__validate_declare__"), 88), 'Account: invalid signature',
    );
}

fn assert_native_validation(account: OidcRecoveryAccount) {
    assert_eq!(account.__validate__(array![]), starknet::VALIDATED);
    assert_eq!(account.__validate_declare__(88), starknet::VALIDATED);
}

#[test]
fn test_native_signatures_before_and_after_first_install() {
    let account = deploy();
    let signature = sign_transaction(KEY_PAIR());
    assert_eq!(account.is_valid_signature(TX_HASH, signature.clone()), 0);
    assert_eq!(account.isValidSignature(TX_HASH, signature.clone()), 0);
    assert_eq!(account.is_valid_signature(TX_HASH, array![]), 0);
    assert_eq!(account.isValidSignature(TX_HASH, array![]), 0);

    // Check nonce rollback after all three ownerless validation failures.
    assert_native_validation_rejected(account);
    let outside = envelope(1, array![upgrade_call(account, CLASS_HASH_ZERO)].span());
    let submission = signed_outside(account, outside, KEY_PAIR());
    assert_rejected(submission, 'SRC9: invalid signature');
    assert!(account.is_valid_outside_execution_nonce(1));

    install(account);
    execute(call(VERIFIER, selector!("set_epoch_unavailable"), ()));
    assert_eq!(account.is_valid_signature(TX_HASH, signature.clone()), starknet::VALIDATED);
    assert_eq!(account.isValidSignature(TX_HASH, signature), starknet::VALIDATED);
    assert_native_validation(account);
    assert_eq!(account.recovery_state(), expected_state(1, 1, BLOCK));

    let address = account.contract_address;
    let calls: Span<Call> = array![].span();
    // Check rollback by retrying the signed execution on the same account.
    let invoke = call(address, selector!("__execute__"), calls);
    start_cheat_caller_address(address, ALICE);
    assert_rejected(invoke, 'Account: invalid caller');
    start_cheat_caller_address(address, ZERO);
    start_cheat_transaction_version_global(0);
    assert_rejected(invoke, 'Account: invalid tx version');
    start_cheat_transaction_version_global(3);
    execute(invoke);
    assert_eq!(account.recovery_state(), expected_state(1, 1, BLOCK));
}

#[test]
fn test_queue_recovery() {
    let account = installed_account();
    let address = account.contract_address;
    mature_anchor(account, BLOCK, ANCHOR);
    let mut spy = spy_events();
    let next = KEY_PAIR_2();
    queue(account);
    assert_only_epoch_call(address, selector!("recover_owner"));
    let ready = NOW + DELAY;
    let end = ready + WINDOW;
    assert_eq!(
        account.pending_recovery(),
        PendingRecovery {
            new_key: next.public_key,
            replaced_key: KEY_PAIR().public_key,
            ready_at: ready,
            expires_at: end,
            epoch: EPOCH
        }
    );
    assert_eq!(account.recovery_state(), expected_state(1, 2, BLOCK + 10));
    assert_eq!(account.get_public_key(), KEY_PAIR().public_key);
    assert_events(ref spy, address, array![queued(next.public_key, ready)].span());
}

#[test]
fn test_early_finalize_preserves_queue() {
    let (account, _) = queued_account();
    let address = account.contract_address;
    let mut spy = spy_events();
    let next = KEY_PAIR_2();
    let ready = NOW + DELAY;
    let end = ready + WINDOW;
    let finalize = finalize_call(account, next.public_key);
    advance(BLOCK + 11, ready - 1);
    // Check the persisted entry and event stream after an early attempt.
    assert_rejected(finalize, 'OidcRecovery: not ready');
    assert_eq!(
        account.pending_recovery(),
        PendingRecovery {
            new_key: next.public_key,
            replaced_key: KEY_PAIR().public_key,
            ready_at: ready,
            expires_at: end,
            epoch: EPOCH
        }
    );
    assert_events(ref spy, address, array![].span());
}

#[test]
fn test_finalize_recovery_at_window_end() {
    let (account, _) = queued_account();
    let address = account.contract_address;
    let next = KEY_PAIR_2();
    let finalize = finalize_call(account, next.public_key);
    let end = NOW + DELAY + WINDOW;
    let mut spy = spy_events();
    // The matching fact and acceptance are no longer available and the token has expired.
    snforge_std::stop_cheat_proof_facts(address);
    advance(BLOCK + 10_000, end);
    start_cheat_caller_address(address, ALICE);
    execute(finalize);
    assert_only_epoch_call(address, selector!("finalize_recovery"));
    assert_eq!(account.get_public_key(), next.public_key);
    assert_eq!(account.recovery_state(), expected_state(2, 2, BLOCK + 10_000));
    assert_eq!(account.pending_recovery(), EMPTY_QUEUE);
    assert_events(
        ref spy,
        address,
        array![
            owner_removed(KEY_PAIR().public_key), owner_added(next.public_key),
            recovered(next.public_key, 2),
        ]
            .span(),
    );
}

#[test]
#[should_panic(expected: ('OidcRecovery: nothing pending', 'ENTRYPOINT_FAILED'))]
fn test_finalize_consumes_queued_key() {
    let (account, _) = queued_account();
    advance(BLOCK + 11, NOW + DELAY);
    account.finalize_recovery(pending_key());
    account.finalize_recovery(pending_key());
}

#[test]
fn test_queued_recovery_expires_one_second_after_window_end() {
    let (account, _) = queued_account();
    let pending = account.pending_recovery();
    let end = pending.expires_at;
    let mut spy = spy_events();
    advance(BLOCK + 11, end + 1);
    // Check that expiry preserves the entry and owner without emitting events.
    assert_rejected(finalize_call(account, pending_key()), 'OidcRecovery: expired');
    assert_eq!(account.pending_recovery(), pending);
    assert_eq!(account.get_public_key(), KEY_PAIR().public_key);
    assert_events(ref spy, account.contract_address, array![].span());
}

fn queued_accounts(count: usize) -> Array<OidcRecoveryAccount> {
    prepare_environment();
    let class = declare_class("OidcRecoveryAccountUpgradeable");
    // One chain history for every account: installed in block `BLOCK`, queued ten blocks later.
    let mut accounts = array![];
    for _ in 0..count {
        let account = OidcRecoveryAccount {
            contract_address: openzeppelin_testing::deploy(
                class, array![IDENTITY, VERIFIER.into()],
            ),
        };
        install(account);
        start_cheat_block_hash(account.contract_address, BLOCK, ANCHOR);
        accounts.append(account);
    }
    set_block(BLOCK + 10);
    for account in accounts.span() {
        queue(*account);
    }
    accounts
}

#[test]
fn test_finalize_at_ready_and_just_inside_both_window_edges() {
    let ready = NOW + DELAY;
    let next = KEY_PAIR_2();
    let offsets = [0, 1, WINDOW - 1].span();
    let accounts = queued_accounts(offsets.len());
    // Each finalization happens in its own later block.
    for i in 0..offsets.len() {
        let account = *accounts.at(i);
        advance(BLOCK + 11 + i.into(), ready + *offsets.at(i));
        execute(finalize_call(account, next.public_key));
        assert_eq!(account.get_public_key(), next.public_key);
        assert_eq!(account.recovery_state(), expected_state(2, 2, BLOCK + 11 + i.into()));
        assert_no_queue(account);
    };
}

fn replacement_for(account: OidcRecoveryAccount) -> RecoveryMessage {
    mature_anchor_at(account, BLOCK + 10, ANCHOR + 1, NOW + 1);
    message_for(account.contract_address, VERIFIER, pending_key(), ANCHOR + 1, EXPIRY, EPOCH)
}

#[test]
fn test_replacement_restarts_delay_and_prevents_stale_finalization() {
    let (account, original) = queued_account();
    let address = account.contract_address;
    let second_key = KEY_PAIR_2();
    let mut spy = spy_events();
    let before = recovery_snapshot(account);
    let replacement = replacement_for(account);
    // Check rollback of the replay and bad acceptance before retrying the replacement.
    assert_rejected(
        original.as_call(original.acceptance(second_key)), 'OidcRecovery: fact mismatch',
    );
    replacement.set_proof(BLOCK + 10, ANCHOR + 1);
    assert_rejected(replacement.as_call(array![].span()), 'OidcRecovery: bad acceptance');
    assert_eq!(recovery_snapshot(account), before);
    assert_events(ref spy, address, array![].span());

    let original_ready = NOW + DELAY;
    replacement.recover(second_key, BLOCK + 10, ANCHOR + 1);
    assert_eq!(
        account.pending_recovery(),
        PendingRecovery {
            new_key: second_key.public_key,
            replaced_key: KEY_PAIR().public_key,
            ready_at: original_ready + 1,
            expires_at: original_ready + 1 + WINDOW,
            epoch: EPOCH
        }
    );
    assert_eq!(account.recovery_state(), expected_state(1, 3, BLOCK + 20));
    assert_events(
        ref spy,
        address,
        array![canceled(second_key.public_key), queued(second_key.public_key, original_ready + 1)]
            .span(),
    );

    let third_key = get_stark_keys_from(41);
    // Check rollback at the old ready time in the replacement event stream.
    advance(BLOCK + 21, original_ready);
    assert_rejected(finalize_call(account, second_key.public_key), 'OidcRecovery: not ready');

    mature_anchor_at(account, BLOCK + 20, ANCHOR + 2, original_ready + 1);
    let valid_until = expiry_after(original_ready + 1);
    message_for(address, VERIFIER, third_key.public_key, ANCHOR + 2, valid_until, EPOCH)
        .recover(third_key, BLOCK + 20, ANCHOR + 2);
    assert_eq!(account.recovery_state(), expected_state(1, 4, BLOCK + 30));
    // Check that the stale key leaves the replacement events and finalization intact.
    assert_rejected(finalize_call(account, second_key.public_key), 'OidcRecovery: nothing pending');
    let third_ready = original_ready + 1 + DELAY;
    assert_events(
        ref spy,
        address,
        array![canceled(second_key.public_key), queued(third_key.public_key, third_ready)].span(),
    );
    advance(BLOCK + 31, third_ready);
    execute(finalize_call(account, third_key.public_key));
    assert_eq!(account.get_public_key(), third_key.public_key);
    assert_eq!(account.recovery_state(), expected_state(2, 4, BLOCK + 31));
}

#[test]
fn test_finalize_revocation_precedes_stale_key() {
    let (account, _) = queued_account();
    let address = account.contract_address;
    let pending = account.pending_recovery();
    store(address, selector!("Account_public_key"), array![2].span());
    set_epoch(EPOCH + 1);
    // Check error precedence on the same entry and verify it survives both failures.
    assert_rejected(finalize_call(account, 0), 'OidcRecovery: nothing pending');
    assert_rejected(finalize_call(account, pending_key()), 'OidcRecovery: revoked');
    assert_eq!(account.pending_recovery(), pending);
}

// Pins branch: recover_owner / maximum generation / delayed request / it queues without rotating
// Verifies: INV-6, INV-8, INV-9
#[test]
fn test_finalize_fault_order_epoch_key_time_and_overflow() {
    // The epoch only increases, so the revoked case has its own fixture above. Here the epoch
    // is live and the probes move forward in time.
    let account = installed_account();
    let address = account.contract_address;
    store_counters(address, 0xffffffffffffffff, 1, BLOCK);
    mature_anchor(account, BLOCK, ANCHOR);
    queue(account);
    assert_eq!(account.recovery_state(), expected_state(0xffffffffffffffff, 2, BLOCK + 10));
    assert_eq!(account.pending_recovery().new_key, pending_key());
    assert_eq!(account.get_public_key(), KEY_PAIR().public_key);
    let key = pending_key();
    let finalize = finalize_call(account, key);
    let ready = NOW + DELAY;
    let pending = account.pending_recovery();
    let mut spy = spy_events();

    store(address, selector!("Account_public_key"), array![2].span());
    // Follow the check order on one queue and inspect the reverted rotation events.
    assert_rejected(finalize, 'OidcRecovery: stale pending');

    store(address, selector!("Account_public_key"), array![KEY_PAIR().public_key].span());
    assert_rejected(finalize, 'OidcRecovery: not ready');
    advance(BLOCK + 11, ready);
    assert_rejected(finalize, 'u64_add Overflow');
    advance(BLOCK + 12, ready + WINDOW + 1);
    assert_rejected(finalize, 'OidcRecovery: expired');
    assert_eq!(account.get_public_key(), KEY_PAIR().public_key);
    assert_eq!(account.pending_recovery(), pending);
    assert_eq!(account.recovery_state(), expected_state(0xffffffffffffffff, 2, BLOCK + 10));
    // snforge spies observe attempts inside reverted frames as well as committed emissions.
    assert_events(
        ref spy, address, array![owner_removed(KEY_PAIR().public_key), owner_added(key)].span(),
    );
}

const MAX_TIME: u64 = 0xffffffffffffffff;

/// A queued account and a replacement for the same key whose expiry is the largest bucket the V1
/// verifier can emit, proved against the queued state.
fn replacement_near_max_time() -> (OidcRecoveryAccount, RecoveryMessage) {
    let (account, _) = queued_account();
    let valid_until = MAX_TIME - MAX_TIME % 900;
    start_cheat_block_hash(account.contract_address, BLOCK + 10, ANCHOR + 1);
    let message = message_for(
        account.contract_address, VERIFIER, pending_key(), ANCHOR + 1, valid_until, EPOCH,
    );
    message.set_proof(BLOCK + 10, ANCHOR + 1);
    (account, message)
}

/// Settles `message` in block `BLOCK + 20` at time `now` and expects a queue-time overflow that
/// rolls back the invalidation and the replacement.
fn assert_queue_time_overflow(account: OidcRecoveryAccount, message: RecoveryMessage, now: u64) {
    let pending = account.pending_recovery();
    let mut spy = spy_events();
    advance(BLOCK + 20, now);
    assert_rejected(message.as_call(message.acceptance(KEY_PAIR_2())), 'u64_add Overflow');
    assert_eq!(account.pending_recovery(), pending);
    assert_eq!(account.recovery_state(), expected_state(1, 2, BLOCK + 10));
    // snforge spies observe attempts inside reverted frames as well as committed emissions.
    assert_events(ref spy, account.contract_address, array![canceled(pending_key())].span());
}

#[test]
fn test_queue_ready_time_overflow_rolls_back_invalidation_and_replacement() {
    let (account, message) = replacement_near_max_time();
    assert_queue_time_overflow(account, message, MAX_TIME - DELAY + 1);
}

#[test]
fn test_queue_expiry_overflow_rolls_back_invalidation_and_replacement() {
    let (account, message) = replacement_near_max_time();
    assert_queue_time_overflow(account, message, MAX_TIME - DELAY - WINDOW + 1);
}

#[test]
fn test_queue_at_the_latest_time_without_overflow() {
    let (account, message) = replacement_near_max_time();
    advance(BLOCK + 20, MAX_TIME - DELAY - WINDOW);
    message.recover(KEY_PAIR_2(), BLOCK + 10, ANCHOR + 1);
    assert_eq!(
        account.pending_recovery(),
        PendingRecovery {
            new_key: pending_key(),
            replaced_key: KEY_PAIR().public_key,
            ready_at: MAX_TIME - WINDOW,
            expires_at: MAX_TIME,
            epoch: EPOCH
        }
    );
    assert_eq!(account.recovery_state(), expected_state(1, 3, BLOCK + 20));
}

// Pins branch: recover_owner / revoked entry / fresh proof / it updates the epoch and finalizes
// Verifies: INV-8, INV-9, INV-13
#[test]
fn test_recovery_checks_live_epoch_before_proof_consumption() {
    let account = installed_account();
    let address = account.contract_address;
    mature_anchor(account, BLOCK, ANCHOR);
    let key = KEY_PAIR_2();
    let old = message_for(address, VERIFIER, key.public_key, ANCHOR, EXPIRY, EPOCH);
    old.set_proof(BLOCK, ANCHOR);
    set_epoch(EPOCH + 1);
    // Check rollback before retrying with a proof for the new epoch.
    assert_rejected(old.as_call(old.acceptance(key)), 'OidcRecovery: fact mismatch');
    assert_eq!(account.recovery_state(), expected_state(1, 1, BLOCK));
    assert_no_queue(account);
    // A fresh proof must be based on a block that has seen the new epoch: the epoch-change block.
    // The installation anchor stays `ANCHOR`; settlement waits ten blocks after the new base.
    let epoch_block = BLOCK + 10;
    start_cheat_block_hash(address, epoch_block, ANCHOR + 1);
    set_block(epoch_block + 10);
    let fresh = RecoveryMessage { epoch: EPOCH + 1, ..old };
    fresh.recover(key, epoch_block, ANCHOR + 1);
    assert_eq!(
        account.pending_recovery(),
        PendingRecovery {
            new_key: key.public_key,
            replaced_key: KEY_PAIR().public_key,
            ready_at: NOW + DELAY,
            expires_at: NOW + DELAY + WINDOW,
            epoch: EPOCH + 1
        }
    );
    assert_eq!(account.recovery_state(), expected_state(1, 2, epoch_block + 10));
    set_epoch(EPOCH + 2);
    advance(epoch_block + 11, NOW + DELAY);
    assert_rejected(finalize_call(account, key.public_key), 'OidcRecovery: revoked');

    let now = NOW + DELAY;
    let base = epoch_block + 10;
    mature_anchor_at(account, base, ANCHOR + 2, now);
    let replacement = message_for(
        address, VERIFIER, key.public_key, ANCHOR + 2, expiry_after(now), EPOCH + 2,
    );
    replacement.recover(key, base, ANCHOR + 2);
    let pending = account.pending_recovery();
    assert_eq!(pending.epoch, EPOCH + 2);
    assert_eq!(pending.ready_at, now + DELAY);
    advance(base + 11, now + DELAY);
    account.finalize_recovery(key.public_key);
    assert_eq!(account.get_public_key(), key.public_key);
}

#[test]
fn test_cancel_recovery() {
    let (account, _) = queued_account();
    let address = account.contract_address;
    set_block(BLOCK + 11);
    let mut spy = spy_events();
    owner_calls(account, 31, array![call(address, selector!("cancel_recovery"), ())].span());
    assert_eq!(account.recovery_state(), expected_state(1, 3, BLOCK + 11));
    assert_eq!(account.pending_recovery(), EMPTY_QUEUE);
    assert_eq!(account.get_public_key(), KEY_PAIR().public_key);
    assert_events(
        ref spy, address, array![canceled(pending_key()), invalidated(3, BLOCK + 11)].span(),
    );
}

#[test]
#[should_panic(expected: ('Account: unauthorized', 'ENTRYPOINT_FAILED'))]
fn test_set_verifier_requires_self_call() {
    let account = installed_account();
    start_cheat_caller_address(account.contract_address, ALICE);
    account.set_verifier(BOB);
}

#[test]
#[should_panic(expected: ('OidcRecovery: invalid verifier', 'ENTRYPOINT_FAILED'))]
fn test_set_verifier_rejects_zero() {
    let account = installed_account();
    start_cheat_caller_address(account.contract_address, account.contract_address);
    account.set_verifier(ZERO);
}

#[test]
#[should_panic(expected: ('OidcRecovery: retired', 'ENTRYPOINT_FAILED'))]
fn test_set_verifier_rejects_retired_account() {
    let account = installed_account();
    start_cheat_caller_address(account.contract_address, account.contract_address);
    account.retire_recovery();
    account.set_verifier(BOB);
}

#[test]
fn test_set_verifier_clears_queue_and_invalidates_authorizations() {
    let (account, _) = queued_account();
    let address = account.contract_address;
    set_block(BLOCK + 11);
    let mut spy = spy_events();
    owner_calls(account, 31, array![call(address, selector!("set_verifier"), BOB)].span());
    assert_eq!(
        account.recovery_state(),
        RecoveryState { verifier: BOB, ..expected_state(1, 3, BLOCK + 11) }
    );
    assert_no_queue(account);
    assert_eq!(account.get_public_key(), KEY_PAIR().public_key);
    assert_events(
        ref spy,
        address,
        array![
            canceled(pending_key()), invalidated(3, BLOCK + 11),
            event(selector!("OidcVerifierChanged")).key(BOB),
        ]
            .span(),
    );
}

#[test]
fn test_new_verifier_supplies_both_fact_sender_and_epoch() {
    let account = installed_account();
    let address = account.contract_address;
    deploy_verifier(BOB);
    execute(call(BOB, selector!("set_epoch"), EPOCH + 1));
    execute(call(VERIFIER, selector!("set_epoch_unavailable"), ()));
    let mut spy = spy_events();
    owner_calls(account, 31, array![call(address, selector!("set_verifier"), BOB)].span());
    assert_events(
        ref spy,
        address,
        array![invalidated(2, BLOCK), event(selector!("OidcVerifierChanged")).key(BOB),].span(),
    );

    mature_anchor(account, BLOCK, ANCHOR);
    let next = KEY_PAIR_2();
    let message = message_for(address, BOB, next.public_key, ANCHOR, EXPIRY, EPOCH + 1);
    // Retry with only the sender changed. Both messages use the new epoch and nonce.
    let old_sender = RecoveryMessage { verifier: VERIFIER, ..message };
    old_sender.set_proof(BLOCK, ANCHOR);
    assert_rejected(message.as_call(message.acceptance(next)), 'OidcRecovery: fact mismatch');
    message.recover(next, BLOCK, ANCHOR);
    assert_eq!(account.pending_recovery().epoch, EPOCH + 1);
    advance(BLOCK + 11, NOW + DELAY);
    account.finalize_recovery(next.public_key);
    assert_eq!(account.get_public_key(), next.public_key);
}

#[test]
fn test_cancel_requeue_and_retire_before_manual_rotation() {
    let (account, _) = queued_account();
    let address = account.contract_address;
    let cancel = call(address, selector!("cancel_recovery"), ());
    let retire = call(address, selector!("retire_recovery"), ());
    let mut spy = spy_events();
    let before = recovery_snapshot(account);
    // Check rollback before the owner cancels the surviving entry and then the empty queue.
    assert_rejected(cancel, 'Account: unauthorized');
    assert_rejected(retire, 'Account: unauthorized');
    assert_rejected(upgrade_call(account, CLASS_HASH_ZERO), 'Account: unauthorized');
    assert_eq!(recovery_snapshot(account), before);
    assert_eq!(account.recovery_state(), expected_state(1, 2, BLOCK + 10));
    assert_events(ref spy, address, array![].span());

    owner_calls(account, 31, array![cancel, cancel].span());
    assert_eq!(account.recovery_state(), expected_state(1, 4, BLOCK + 10));
    assert_no_queue(account);
    assert_events(
        ref spy,
        address,
        array![canceled(pending_key()), invalidated(3, BLOCK + 10), invalidated(4, BLOCK + 10)]
            .span(),
    );

    // Check rollback of the failed finalization and replay around the new queue entry.
    assert_rejected(finalize_call(account, pending_key()), 'OidcRecovery: nothing pending');
    mature_anchor(account, BLOCK + 10, ANCHOR + 1);
    let next = KEY_PAIR_2();
    let proof = message_for(address, VERIFIER, next.public_key, ANCHOR + 1, EXPIRY, EPOCH);
    start_cheat_caller_address(address, ALICE);
    proof.recover(next, BLOCK + 10, ANCHOR + 1);
    stop_cheat_caller_address(address);
    let before = recovery_snapshot(account);
    start_cheat_caller_address(address, BOB);
    assert_rejected(proof.as_call(proof.acceptance(next)), 'OidcRecovery: anchor missing');
    stop_cheat_caller_address(address);
    assert_eq!(recovery_snapshot(account), before);
    assert_events(ref spy, address, array![queued(pending_key(), NOW + DELAY)].span());

    owner_calls(account, 32, array![retire].span());
    assert_eq!(
        account.recovery_state(), RecoveryState { identity: 0, ..expected_state(1, 6, BLOCK + 20) }
    );
    assert_no_queue(account);
    assert_events(
        ref spy,
        address,
        array![
            canceled(pending_key()), invalidated(6, BLOCK + 20),
            event(selector!("OidcRecoveryRetired"))
        ]
            .span(),
    );

    mature_anchor(account, BLOCK + 20, ANCHOR + 2);
    // Check event and nonce rollback by reusing nonce 33 for the rotation.
    assert_rejected(proof.as_call(proof.acceptance(next)), 'OidcRecovery: retired');
    assert_rejected(finalize_call(account, next.public_key), 'OidcRecovery: nothing pending');
    let repeat = envelope(33, array![retire].span());
    assert_rejected(signed_outside(account, repeat, KEY_PAIR()), 'OidcRecovery: retired');

    let signature = get_accept_ownership_signature(address, KEY_PAIR().public_key, next);
    owner_calls(
        account,
        33,
        array![call(address, selector!("set_public_key"), (next.public_key, signature))].span(),
    );
    assert_eq!(account.get_public_key(), next.public_key);
    assert_eq!(
        account.recovery_state(), RecoveryState { identity: 0, ..expected_state(2, 6, BLOCK + 30) }
    );
    assert_events(
        ref spy,
        address,
        array![owner_removed(KEY_PAIR().public_key), owner_added(next.public_key)].span(),
    );
    assert!(account.supports_interface(IOIDC_RECOVERY_ID));
}

// Pins branch: set_public_key / self / other account's acceptance / it rejects before rotation
// Verifies: INV-5, INV-15
#[test]
fn test_manual_acceptance_is_account_bound() {
    let account = installed_account();
    let oidc = account.contract_address;
    let owner = KEY_PAIR().public_key;
    let native = declare_and_deploy("AccountUpgradeable", array![owner]);
    let next = KEY_PAIR_2();
    let mut spy = spy_events();
    for (target, other) in array![(native, oidc), (oidc, native)] {
        let signature = get_accept_ownership_signature(other, owner, next);
        start_cheat_caller_address(target, target);
        assert_rejected(
            call(target, selector!("set_public_key"), (next.public_key, signature)),
            'Account: invalid signature',
        );
        stop_cheat_caller_address(target);
        let signer = IPublicKeyDispatcher { contract_address: target };
        assert_eq!(signer.get_public_key(), owner);
        assert_events(ref spy, target, array![].span());
    }
    assert_eq!(account.recovery_state(), expected_state(1, 1, BLOCK));
}

#[test]
fn test_both_manual_setters_with_queue_and_exact_events() {
    let owner = KEY_PAIR();
    let next = KEY_PAIR_2();
    let old_key = owner.public_key;
    let selectors = [selector!("set_public_key"), selector!("setPublicKey")].span();
    let accounts = queued_accounts(selectors.len());
    for i in 0..selectors.len() {
        let account = *accounts.at(i);
        let address = account.contract_address;
        let selector = selectors.at(i);
        let pending = account.pending_recovery();
        let mut spy = spy_events();
        let same_signature = get_accept_ownership_signature(address, old_key, owner);
        let same = call(address, *selector, (old_key, same_signature));
        // Check that the rejected rotation leaves the queue and events intact before retrying.
        assert_rejected(
            signed_outside(account, envelope(1, array![same].span()), KEY_PAIR()),
            'OidcRecovery: invalid new key',
        );
        assert_eq!(account.pending_recovery(), pending);
        assert_eq!(account.recovery_state(), expected_state(1, 2, BLOCK + 10));
        assert_events(ref spy, address, array![].span());
        let manual = get_accept_ownership_signature(address, old_key, next);
        owner_calls(account, 1, array![call(address, *selector, (next.public_key, manual))].span());
        assert_eq!(account.get_public_key(), next.public_key);
        assert_eq!(account.recovery_state(), expected_state(2, 2, BLOCK + 10));
        assert_no_queue(account);
        assert_events(
            ref spy,
            address,
            array![canceled(pending_key()), owner_removed(old_key), owner_added(next.public_key),]
                .span(),
        );
    };
}

fn queued_for_upgrade() -> (OidcRecoveryAccount, ClassHash, ClassHash) {
    let (account, _) = queued_account();
    let v1 = get_class_hash(account.contract_address);
    let v2 = declare_class("OidcRecoveryAccountV2Mock").class_hash;
    (account, v1, v2)
}

fn proof_before_upgrade(account: OidcRecoveryAccount) -> RecoveryMessage {
    mature_anchor(account, BLOCK + 10, ANCHOR + 1);
    let old = message_for(
        account.contract_address, VERIFIER, KEY_PAIR_2().public_key, ANCHOR + 1, EXPIRY, EPOCH,
    );
    old.set_proof(BLOCK + 10, ANCHOR + 1);
    owner_calls(account, 33, array![].span());
    old
}

fn upgrade_with_revision(account: OidcRecoveryAccount, v2: ClassHash) -> Span<felt252> {
    let revision = call(account.contract_address, selector!("revision"), ());
    let upgrade = signed_outside(
        account, envelope(34, array![upgrade_call(account, v2), revision].span()), KEY_PAIR(),
    );
    let mut return_data = execute(upgrade);
    let result: Array<Span<felt252>> = Serde::deserialize(ref return_data).unwrap();
    *result.at(1)
}

fn downgrade(account: OidcRecoveryAccount, v1: ClassHash) {
    set_block(BLOCK + 21);
    owner_calls(account, 35, array![upgrade_call(account, v1)].span());
}

#[test]
fn test_upgrade_with_queue() {
    let (account, _, v2) = queued_for_upgrade();
    let address = account.contract_address;
    set_block(BLOCK + 11);
    let mut spy = spy_events();
    owner_calls(account, 31, array![upgrade_call(account, v2)].span());
    assert_eq!(get_class_hash(address), v2);
    assert_eq!(account.recovery_state(), expected_state(1, 3, BLOCK + 11));
    assert_eq!(account.pending_recovery(), EMPTY_QUEUE);
    assert_events(
        ref spy,
        address,
        array![
            canceled(pending_key()), invalidated(3, BLOCK + 11),
            event(selector!("Upgraded")).data(v2),
        ]
            .span(),
    );
}

#[test]
fn test_upgrade_round_trip_preserves_storage_and_invalidates_old_proof() {
    let (account, v1, v2) = queued_for_upgrade();
    let address = account.contract_address;
    let owner = KEY_PAIR().public_key;
    let old = proof_before_upgrade(account);
    let mut spy = spy_events();
    let revision = upgrade_with_revision(account, v2);
    // Only V2 exposes revision. It sees the invalidation from the V1 frame.
    assert_eq!(revision, array![2, 3, 0].span());
    assert_eq!(get_class_hash(address), v2);
    for id in [IOIDC_RECOVERY_ID, ISRC5_ID, ISRC6_ID, ISRC9_V2_ID].span() {
        assert!(account.supports_interface(*id));
    }
    assert_eq!(account.recovery_state(), expected_state(1, 3, BLOCK + 20));
    assert_eq!(account.get_public_key(), owner);
    assert!(!account.is_valid_outside_execution_nonce(33));
    assert!(!account.is_valid_outside_execution_nonce(34));
    assert_no_queue(account);
    assert_events(
        ref spy,
        address,
        array![
            canceled(pending_key()), invalidated(3, BLOCK + 20),
            event(selector!("Upgraded")).data(v2)
        ]
            .span(),
    );

    let snake = IPublicKeyDispatcher { contract_address: address };
    let camel = IPublicKeyCamelDispatcher { contract_address: address };
    assert_eq!(snake.get_public_key(), owner);
    assert_eq!(camel.getPublicKey(), owner);
    // Check rollback of both unauthorized setters in the downgrade event stream.
    let key = KEY_PAIR_2();
    for setter in [selector!("set_public_key"), selector!("setPublicKey")].span() {
        assert_rejected(
            call(address, *setter, (key.public_key, old.acceptance(key))), 'Account: unauthorized',
        );
    }
    downgrade(account, v1);
    assert_eq!(get_class_hash(address), v1);
    assert_eq!(account.recovery_state(), expected_state(1, 4, BLOCK + 21));
    assert_eq!(snake.get_public_key(), owner);
    assert_eq!(camel.getPublicKey(), owner);
    assert!(!account.is_valid_outside_execution_nonce(33));
    assert_no_queue(account);
    assert_events(
        ref spy,
        address,
        array![invalidated(4, BLOCK + 21), event(selector!("Upgraded")).data(v1)].span(),
    );

    // Check rollback by settling a fresh proof and retrying finalization on this account.
    mature_anchor(account, BLOCK + 21, ANCHOR + 2);
    assert_rejected(old.as_call(old.acceptance(key)), 'OidcRecovery: fact mismatch');
    let fresh = message_for(address, VERIFIER, key.public_key, ANCHOR + 2, EXPIRY, EPOCH);
    fresh.recover(key, BLOCK + 21, ANCHOR + 2);
    assert_eq!(account.recovery_state(), expected_state(1, 5, BLOCK + 31));
    advance(BLOCK + 32, NOW + DELAY - 1);
    assert_rejected(finalize_call(account, key.public_key), 'OidcRecovery: not ready');
    advance(BLOCK + 33, NOW + DELAY);
    execute(finalize_call(account, key.public_key));
    assert_eq!(snake.get_public_key(), key.public_key);
    assert_eq!(account.recovery_state(), expected_state(2, 5, BLOCK + 33));
}

fn assert_upgrade_rollback(
    account: OidcRecoveryAccount,
    calls: Span<Call>,
    reason: felt252,
    events: Span<snforge_std::Event>,
) {
    let address = account.contract_address;
    let original_class = get_class_hash(address);
    let original_state = account.recovery_state();
    let pending = account.pending_recovery();
    let mut spy = spy_events();
    // Inspect the reverted class, queue, nonce and attempted events together.
    assert_rejected(signed_outside(account, envelope(50, calls), KEY_PAIR()), reason);
    assert_eq!(get_class_hash(address), original_class);
    assert_eq!(account.recovery_state(), original_state);
    assert_eq!(account.pending_recovery(), pending);
    assert!(account.is_valid_outside_execution_nonce(50));
    assert_events(ref spy, address, events);
}

#[test]
fn test_upgrade_rollback_releases_nonce_for_enclosing_revert() {
    let (account, _) = queued_account();
    // Check rollback by reusing nonce 50 for the upgrade that reverts in the next call.
    assert_upgrade_rollback(
        account,
        array![upgrade_call(account, CLASS_HASH_ZERO)].span(),
        'Class hash cannot be zero',
        array![canceled(pending_key()), invalidated(3, BLOCK + 10)].span(),
    );
    let v2 = declare_class("OidcRecoveryAccountV2Mock").class_hash;
    assert_upgrade_rollback(
        account,
        array![upgrade_call(account, v2), finalize_call(account, pending_key())].span(),
        'OidcRecovery: nothing pending',
        array![
            canceled(pending_key()), invalidated(3, BLOCK + 10),
            event(selector!("Upgraded")).data(v2)
        ]
            .span(),
    );
}

#[test]
fn test_retirement_survives_round_trip() {
    let account = installed_account();
    let address = account.contract_address;
    let original = get_class_hash(address);
    let v2 = declare_class("OidcRecoveryAccountV2Mock").class_hash;
    let retire = call(address, selector!("retire_recovery"), ());
    let mut spy = spy_events();
    owner_calls(
        account,
        10,
        array![retire, upgrade_call(account, v2), upgrade_call(account, original)].span(),
    );
    assert_eq!(
        account.recovery_state(), RecoveryState { identity: 0, ..expected_state(1, 4, BLOCK) }
    );
    assert_no_queue(account);
    assert_eq!(account.get_public_key(), KEY_PAIR().public_key);
    assert_eq!(get_class_hash(address), original);
    assert_events(
        ref spy,
        address,
        array![
            invalidated(2, BLOCK), event(selector!("OidcRecoveryRetired")), invalidated(3, BLOCK),
            event(selector!("Upgraded")).data(v2), invalidated(4, BLOCK),
            event(selector!("Upgraded")).data(original),
        ]
            .span(),
    );
}

#[test]
fn test_recovery_storage_layout() {
    let (account, _) = queued_account();
    let address = account.contract_address;
    // Explicit types catch widening/narrowing even when a value fits the changed type.
    let state = @OidcRecoveryAccountUpgradeable::contract_state_for_testing();
    let _: felt252 = state.oidc_recovery.OidcRecovery_identity.read();
    let _: ContractAddress = state.oidc_recovery.OidcRecovery_verifier.read();
    let _: RecoveryCounters = state.oidc_recovery.OidcRecovery_counters.read();
    let _: felt252 = state.oidc_recovery.OidcRecovery_pending_key.read();
    let _: felt252 = state.oidc_recovery.OidcRecovery_replaced_key.read();
    let _: PendingMetadata = state.oidc_recovery.OidcRecovery_pending_metadata.read();

    // Pin the field order independently of the packing implementations.
    let shift: felt252 = 0x10000000000000000;
    let counters = 1 + 2 * shift + (BLOCK + 10).into() * shift * shift;
    let metadata = (NOW + DELAY).into() + EPOCH.into() * shift;
    let slots = array![
        (selector!("OidcRecovery_identity"), IDENTITY),
        (selector!("OidcRecovery_verifier"), VERIFIER.into()),
        (selector!("OidcRecovery_counters"), counters),
        (selector!("OidcRecovery_pending_key"), pending_key()),
        (selector!("OidcRecovery_replaced_key"), KEY_PAIR().public_key),
        (selector!("OidcRecovery_pending_metadata"), metadata),
    ];
    for (slot, expected) in slots {
        assert_eq!(*load(address, slot, 1).at(0), expected);
    };
}

#[test]
fn test_epoch_is_the_only_external_call_and_failure_precedes_local_checks() {
    let (account, _) = queued_account();
    let address = account.contract_address;
    let pending = account.pending_recovery();
    let state = account.recovery_state();
    let mut spy = spy_events();
    execute(call(VERIFIER, selector!("set_epoch_unavailable"), ()));
    let empty_signature: Span<felt252> = array![].span();
    let invalid_recovery = call(address, selector!("recover_owner"), (0, 0, empty_signature));
    for submission in [invalid_recovery, finalize_call(account, 0)].span() {
        // Inspect the failed call trace before reading the unchanged state.
        assert_rejected(*submission, 'Mock: epoch unavailable');
        assert_only_epoch_call(address, *submission.selector);
    }
    assert_eq!(account.recovery_state(), state);
    assert_eq!(account.pending_recovery(), pending);
    assert_events(ref spy, address, array![].span());
}

#[test]
fn test_udc_address_and_atomic_deploy_and_recover_with_payer() {
    prepare_environment();
    let udc = declare_and_deploy("UniversalDeployer", array![]);
    let payer = declare_and_deploy("AccountUpgradeable", array![KEY_PAIR_2().public_key]);
    let class_hash = declare_class("OidcRecoveryAccountUpgradeable").class_hash;
    let calldata = array![IDENTITY, VERIFIER.into()].span();
    let address = calculate_contract_address_from_udc(IDENTITY, class_hash, calldata, Option::None);
    let deploy_account = call(
        udc, selector!("deploy_contract"), (class_hash, IDENTITY, false, calldata),
    );
    let owner = KEY_PAIR();
    let message = RecoveryMessage {
        verifier: VERIFIER,
        chain_id: CHAIN_ID,
        account: address,
        identity: IDENTITY,
        generation: 0,
        nonce: 0,
        current_key: 0,
        new_key: owner.public_key,
        anchor: 0,
        valid_until: EXPIRY,
        epoch: EPOCH,
    };
    message.set_proof(BLOCK - 10, block_hash(BLOCK - 10));
    let mut spy = spy_events();
    let bad_batch = array![deploy_account, message.as_call(array![].span())];
    start_cheat_caller_address(payer, ZERO);
    // Check deployment rollback and attempted events before retrying the same address.
    assert_rejected(
        call(payer, selector!("__execute__"), bad_batch), 'OidcRecovery: bad acceptance',
    );
    assert_eq!(get_class_hash(address), CLASS_HASH_ZERO);
    assert_events(ref spy, address, array![owner_added(0)].span());

    let batch = array![deploy_account, message.as_call(message.acceptance(owner))];
    execute(call(payer, selector!("__execute__"), batch));
    assert_eq!(get_class_hash(address), class_hash);
    let account = OidcRecoveryAccount { contract_address: address };
    assert_eq!(account.get_public_key(), owner.public_key);
    assert_eq!(account.recovery_state(), expected_state(1, 1, BLOCK));
    assert_events(
        ref spy,
        address,
        array![
            owner_added(0), owner_removed(0), owner_added(owner.public_key),
            recovered(owner.public_key, 1),
        ]
            .span(),
    );
}

fn assert_invalid_outside_signatures(account: OidcRecoveryAccount, request: OutsideExecution) {
    let address = account.contract_address;
    // The same request signed for another chain.
    start_cheat_chain_id_global('SN_MAIN');
    let other_chain = signed_outside(account, request, KEY_PAIR());
    start_cheat_chain_id_global(CHAIN_ID);
    let wrong = signed_outside(account, request, KEY_PAIR_2());
    assert_rejected(wrong, 'SRC9: invalid signature');
    assert_rejected(other_chain, 'SRC9: invalid signature');
    let other_account = OidcRecoveryAccount { contract_address: BOB };
    let other_address_sig = KEY_PAIR()
        .serialized_sign(request.get_message_hash(other_account.contract_address));
    let wrong_account = call(
        address, selector!("execute_from_outside_v2"), (request, other_address_sig.span()),
    );
    assert_rejected(wrong_account, 'SRC9: invalid signature');
    let with_call = OutsideExecution {
        calls: array![call(address, selector!("getPublicKey"), ())].span(), ..request,
    };
    let other_calls_sig = KEY_PAIR().serialized_sign(with_call.get_message_hash(address));
    let wrong_calls = call(
        address, selector!("execute_from_outside_v2"), (request, other_calls_sig.span()),
    );
    assert_rejected(wrong_calls, 'SRC9: invalid signature');
}

#[test]
fn test_src9_callers_time_boundaries_replay_and_retry() {
    let account = installed_account();
    let address = account.contract_address;
    let request = OutsideExecution {
        caller: ALICE, execute_after: 123, execute_before: 125, ..envelope(1, array![].span()),
    };
    let submission = signed_outside(account, request, KEY_PAIR());
    // Check rollback of every rejected request by retrying nonce 1 in the valid block.
    start_cheat_caller_address(address, ALICE);
    advance(BLOCK + 1, 123);
    assert_rejected(submission, 'SRC9: now <= execute_after');
    assert!(account.is_valid_outside_execution_nonce(1));
    advance(BLOCK + 2, 124);
    start_cheat_caller_address(address, BOB);
    assert_rejected(submission, 'SRC9: invalid caller');
    assert!(account.is_valid_outside_execution_nonce(1));
    start_cheat_caller_address(address, ALICE);
    assert_invalid_outside_signatures(account, request);
    assert!(account.is_valid_outside_execution_nonce(1));
    execute(submission);
    assert!(!account.is_valid_outside_execution_nonce(1));
    assert_rejected(submission, 'SRC9: duplicated nonce');
    // At the exclusive end of the window, with an unused nonce so that only the time is wrong.
    let late = signed_outside(account, OutsideExecution { nonce: 2, ..request }, KEY_PAIR());
    advance(BLOCK + 3, 125);
    assert_rejected(late, 'SRC9: now >= execute_before');
    assert!(account.is_valid_outside_execution_nonce(2));
    assert_eq!(account.recovery_state(), expected_state(1, 1, BLOCK));
}

#[test]
fn test_src9_nonce_rollback_and_retry_across_signer_changes() {
    let account = installed_account();
    let address = account.contract_address;
    let owner = KEY_PAIR();
    let next = KEY_PAIR_2();
    let inner = envelope(70, array![].span());
    let inner_old = signed_outside(account, inner, owner);
    // Check rollback of the outer nonce by reusing it in the nested rotation.
    let repeat = signed_outside(account, envelope(70, array![inner_old].span()), owner);
    assert_rejected(repeat, 'SRC9: duplicated nonce');
    assert!(account.is_valid_outside_execution_nonce(70));

    let acceptance = get_accept_ownership_signature(address, owner.public_key, next);
    let rotate = call(address, selector!("set_public_key"), (next.public_key, acceptance));
    let outer = envelope(71, array![rotate, inner_old].span());
    let stale = signed_outside(account, outer, owner);
    let mut spy = spy_events();
    // Check both nonces, the old signer and attempted events before the retry.
    assert_rejected(stale, 'SRC9: invalid signature');
    assert_eq!(account.get_public_key(), owner.public_key);
    assert!(account.is_valid_outside_execution_nonce(70));
    assert!(account.is_valid_outside_execution_nonce(71));
    assert_eq!(account.recovery_state(), expected_state(1, 1, BLOCK));
    assert_events(
        ref spy,
        address,
        array![owner_removed(owner.public_key), owner_added(next.public_key)].span(),
    );

    let inner_new = signed_outside(account, inner, next);
    owner_calls(account, 71, array![rotate, inner_new].span());
    assert!(!account.is_valid_outside_execution_nonce(70));
    assert!(!account.is_valid_outside_execution_nonce(71));
    assert_eq!(account.get_public_key(), next.public_key);
    assert_events(
        ref spy,
        address,
        array![owner_removed(owner.public_key), owner_added(next.public_key)].span(),
    );

    // Check nonce rollback by using the old signature after the signer returns.
    let unused = signed_outside(account, envelope(73, array![].span()), owner);
    assert_rejected(unused, 'SRC9: invalid signature');
    assert!(account.is_valid_outside_execution_nonce(73));
    let back = get_accept_ownership_signature(address, next.public_key, owner);
    let reinstall = call(address, selector!("setPublicKey"), (owner.public_key, back));
    execute(signed_outside(account, envelope(72, array![reinstall].span()), next));
    execute(unused);
    assert!(!account.is_valid_outside_execution_nonce(73));
    assert_rejected(inner_old, 'SRC9: duplicated nonce');
}

fn delegated_account() -> (OidcRecoveryAccount, ClassHash, ClassHash) {
    let account = installed_account();
    let address = account.contract_address;
    let current_class = get_class_hash(address);
    let v2 = declare_class("OidcRecoveryAccountV2Mock").class_hash;
    let grant = call(address, selector!("grant_delegate"), ALICE);
    owner_calls(account, 81, array![upgrade_call(account, v2), grant].span());
    mature_anchor(account, BLOCK, ANCHOR);
    queue(account);
    (account, current_class, v2)
}

fn delegated_write(account: OidcRecoveryAccount) -> Call {
    call(account.contract_address, selector!("write_delegated_value"), 17)
}

#[test]
fn test_rejected_management_preserves_delegation_until_finalization() {
    let (account, current_class, v2) = delegated_account();
    let address = account.contract_address;
    let next = KEY_PAIR_2();
    let pending = account.pending_recovery();
    let state = account.recovery_state();
    // Check rollback of both callers' rejected operations against the same snapshot.
    start_cheat_caller_address(address, BOB);
    let allowed = delegated_write(account);
    assert_rejected(allowed, 'Mock: wrong delegate');
    assert_rejected(call(address, selector!("grant_delegate"), ALICE), 'Account: unauthorized');
    start_cheat_caller_address(address, ALICE);
    execute(allowed);
    let acceptance = get_accept_ownership_signature(address, KEY_PAIR().public_key, next);
    for management in [
        call(address, selector!("set_public_key"), (next.public_key, acceptance)),
        call(address, selector!("setPublicKey"), (next.public_key, acceptance)),
        call(address, selector!("cancel_recovery"), ()),
        call(address, selector!("set_verifier"), BOB),
        call(address, selector!("retire_recovery"), ()), upgrade_call(account, current_class),
    ]
        .span() {
        assert_rejected(*management, 'Account: unauthorized');
    }
    assert_eq!(account.recovery_state(), state);
    assert_eq!(account.pending_recovery(), pending);
    assert_eq!(get_class_hash(address), v2);
    assert_eq!(account.get_public_key(), KEY_PAIR().public_key);

    advance(BLOCK + 11, NOW + DELAY);
    execute(finalize_call(account, pending_key()));
    assert_anchor_is_current_block(account);
    assert_rejected(allowed, 'Mock: stale delegation');
    stop_cheat_caller_address(address);
}

#[test]
fn test_proof_at_age_limit_after_stale_proof_and_off_curve_key() {
    let account = installed_account();
    let address = account.contract_address;
    let now_block = BLOCK + 1500;
    set_block(now_block);
    start_cheat_block_hash(address, BLOCK, ANCHOR);
    start_cheat_block_hash(address, now_block - 10, ANCHOR + 1);

    let key = KEY_PAIR_2();
    let message = message_for(address, VERIFIER, key.public_key, ANCHOR, EXPIRY, EPOCH);
    message.set_proof(now_block - 1001, block_hash(now_block - 1001));
    // Check rollback of the queue and recovery counters after an over-age proof.
    assert_rejected(message.as_call(message.acceptance(key)), 'OidcRecovery: proof too old');
    assert_no_queue(account);
    assert_eq!(account.recovery_state(), expected_state(1, 1, BLOCK));

    let off_curve = RecoveryMessage { new_key: 5, ..message };
    off_curve.set_proof(now_block - 1000, block_hash(now_block - 1000));
    // Verify that the failed acceptance leaves the queue and counters untouched.
    assert_rejected(off_curve.as_call(off_curve.acceptance(key)), 'OidcRecovery: bad acceptance');
    assert_no_queue(account);
    assert_eq!(account.recovery_state(), expected_state(1, 1, BLOCK));

    message.recover(key, now_block - 1000, block_hash(now_block - 1000));
    assert_eq!(
        account.pending_recovery(),
        PendingRecovery {
            new_key: key.public_key,
            replaced_key: KEY_PAIR().public_key,
            ready_at: NOW + DELAY,
            expires_at: NOW + DELAY + WINDOW,
            epoch: EPOCH
        }
    );
}

fn upgraded_account(nonce: felt252) -> (OidcRecoveryAccount, ClassHash, ClassHash) {
    let account = installed_account();
    let v1 = get_class_hash(account.contract_address);
    let v2 = declare_class("OidcRecoveryAccountV2Mock").class_hash;
    owner_calls(account, nonce, array![upgrade_call(account, v2)].span());
    (account, v1, v2)
}

#[test]
fn test_upgraded_class_rotates_through_both_key_selectors() {
    let (account, _, v2) = upgraded_account(90);
    let address = account.contract_address;
    let owner = KEY_PAIR();
    let replacement = KEY_PAIR_2();
    let snake = IPublicKeyDispatcher { contract_address: address };
    let camel = IPublicKeyCamelDispatcher { contract_address: address };
    let mut spy = spy_events();
    assert_eq!(snake.get_public_key(), owner.public_key);
    assert_eq!(camel.getPublicKey(), owner.public_key);

    let accept = get_accept_ownership_signature(address, owner.public_key, replacement);
    let rotate = call(address, selector!("set_public_key"), (replacement.public_key, accept));
    owner_calls(account, 91, array![rotate].span());
    assert_eq!(snake.get_public_key(), replacement.public_key);
    assert_eq!(camel.getPublicKey(), replacement.public_key);

    let accept_back = get_accept_ownership_signature(address, replacement.public_key, owner);
    let rotate_back = call(address, selector!("setPublicKey"), (owner.public_key, accept_back));
    execute(signed_outside(account, envelope(92, array![rotate_back].span()), replacement));
    assert_eq!(snake.get_public_key(), owner.public_key);
    assert_eq!(camel.getPublicKey(), owner.public_key);
    assert_eq!(account.recovery_state(), expected_state(3, 2, BLOCK));
    assert_eq!(get_class_hash(address), v2);
    assert_events(
        ref spy,
        address,
        array![
            owner_removed(owner.public_key), owner_added(replacement.public_key),
            owner_removed(replacement.public_key), owner_added(owner.public_key),
        ]
            .span(),
    );
}

#[test]
fn test_replacement_for_same_key_finalizes_at_new_ready_time() {
    let (account, _) = queued_account();
    let next = KEY_PAIR_2();
    replacement_for(account).recover(next, BLOCK + 10, ANCHOR + 1);
    assert_eq!(account.recovery_state(), expected_state(1, 3, BLOCK + 20));
    advance(BLOCK + 21, NOW + DELAY);
    // Retry at the new ready time to check that the failed attempt preserved the entry.
    assert_rejected(finalize_call(account, next.public_key), 'OidcRecovery: not ready');
    advance(BLOCK + 22, NOW + DELAY + 1);
    account.finalize_recovery(next.public_key);
    assert_eq!(account.get_public_key(), next.public_key);
    assert_eq!(account.recovery_state(), expected_state(2, 3, BLOCK + 22));
    assert_no_queue(account);
}

#[test]
fn test_finalization_changes_signer_for_invoke_declare_and_src9() {
    let (account, _) = queued_account();
    let owner = KEY_PAIR();
    let next = KEY_PAIR_2();
    let outside = envelope(95, array![].span());
    let old_outside = signed_outside(account, outside, owner);
    let new_outside = signed_outside(account, outside, next);
    advance(BLOCK + 11, NOW + DELAY);
    let old_signature = sign_transaction(owner);
    assert_native_validation(account);
    // Check rollback by retrying nonce 95 across finalization with the new signer.
    assert_rejected(new_outside, 'SRC9: invalid signature');

    account.finalize_recovery(next.public_key);
    assert_anchor_is_current_block(account);
    assert_native_validation_rejected(account);
    assert_rejected(old_outside, 'SRC9: invalid signature');
    assert_eq!(account.is_valid_signature(TX_HASH, old_signature.clone()), 0);
    assert_eq!(account.isValidSignature(TX_HASH, old_signature), 0);
    let new_signature = sign_transaction(next);
    assert_eq!(account.is_valid_signature(TX_HASH, new_signature.clone()), starknet::VALIDATED);
    assert_eq!(account.isValidSignature(TX_HASH, new_signature), starknet::VALIDATED);
    assert_native_validation(account);
    execute(new_outside);
    assert!(!account.is_valid_outside_execution_nonce(95));
}

#[test]
fn test_constructor_only_surface_and_no_delegation_on_preset() {
    let account = deploy();
    let address = account.contract_address;
    for selector in [
        selector!("initializer"), selector!("__validate_deploy__"), selector!("grant_delegate"),
        selector!("write_delegated_value"), selector!("revision"),
    ]
        .span() {
        // Check that none of the absent selectors changes recovery state.
        assert_rejected(call(address, *selector, IDENTITY), 'ENTRYPOINT_NOT_FOUND');
    }
    assert_eq!(account.recovery_state(), expected_state(0, 0, 0));
}

#[test]
#[cfg(feature: 'fuzzing')]
#[fuzzer]
fn test_mixed_owner_and_recovery_transitions(mut actions: u32) {
    let account = installed_account();
    let address = account.contract_address;
    let first = KEY_PAIR();
    let second = KEY_PAIR_2();
    let mut owner = first;
    let mut generation = 1;
    let mut nonce = 1;
    let mut anchor_block = BLOCK;
    let mut pending = EMPTY_QUEUE;
    let mut now = NOW;
    for i in 1_u64..9 {
        let height = BLOCK + 10 * i;
        let action = actions % 4;
        actions /= 4;
        // Each operation runs in its own block, whose timestamp is set once: the ready time for a
        // finalization, otherwise unchanged.
        let pending_key = pending.new_key;
        if action == 3 && pending_key != 0 {
            now = pending.ready_at;
        }
        advance(height, now);
        let anchor = ANCHOR + anchor_block.into();
        start_cheat_block_hash(address, anchor_block, anchor);
        let next = if owner.public_key == first.public_key {
            second
        } else {
            first
        };
        if action == 0 {
            // Derive the signed transition from the model, without querying the account.
            let proof = RecoveryMessage {
                verifier: VERIFIER,
                chain_id: CHAIN_ID,
                account: address,
                identity: IDENTITY,
                generation,
                nonce,
                current_key: owner.public_key,
                new_key: next.public_key,
                anchor,
                valid_until: expiry_after(now),
                epoch: EPOCH,
            };
            proof.recover(next, height - 10, ANCHOR + (height - 10).into());
            nonce += 1;
            anchor_block = height;
            pending =
                PendingRecovery {
                    new_key: next.public_key,
                    replaced_key: owner.public_key,
                    ready_at: now + DELAY,
                    expires_at: now + DELAY + WINDOW,
                    epoch: EPOCH,
                };
        } else if action == 1 {
            let rotate = call(
                address,
                selector!("set_public_key"),
                (next.public_key, get_accept_ownership_signature(address, owner.public_key, next)),
            );
            execute(signed_outside(account, envelope(i.into(), array![rotate].span()), owner));
            generation += 1;
            owner = next;
            anchor_block = height;
            pending = EMPTY_QUEUE;
        } else if action == 2 {
            let cancel = call(address, selector!("cancel_recovery"), ());
            execute(signed_outside(account, envelope(i.into(), array![cancel].span()), owner));
            nonce += 1;
            anchor_block = height;
            pending = EMPTY_QUEUE;
        } else {
            if pending_key == 0 {
                // Check the unchanged account against the model below.
                assert_rejected(
                    finalize_call(account, next.public_key), 'OidcRecovery: nothing pending',
                );
            } else {
                account.finalize_recovery(pending_key);
                generation += 1;
                owner = next;
                anchor_block = height;
                pending = EMPTY_QUEUE;
            }
        }
        assert_eq!(account.get_public_key(), owner.public_key);
        assert_eq!(account.recovery_state(), expected_state(generation, nonce, anchor_block));
        assert_eq!(account.pending_recovery(), pending);
    };
}

fn fact_vectors(first: StarkKeyPair, next: StarkKeyPair) -> (RecoveryMessage, RecoveryMessage) {
    let identity = 0x699879a25647e9a1de81dc783daff97333d9dd8e0503c686674a62abd025ba2;
    let address: ContractAddress = 123;
    let epoch = 37;
    let valid_until = 3600;
    let initial = RecoveryMessage {
        verifier: VERIFIER,
        chain_id: 83,
        account: address,
        identity,
        generation: 0,
        nonce: 0,
        current_key: 0,
        new_key: first.public_key,
        anchor: 0,
        valid_until,
        epoch,
    };
    let request = RecoveryMessage {
        generation: 1,
        nonce: 1,
        current_key: first.public_key,
        new_key: next.public_key,
        anchor: 29,
        ..initial,
    };
    (initial, request)
}

#[test]
fn test_fact_vectors() {
    let (initial, request) = fact_vectors(get_stark_keys_from(0x1234), get_stark_keys_from(0x5678));
    // Preserve the original SDK vectors' sender independently of the deployment fixture.
    let fixed_sender: ContractAddress = 'OZ_OIDC_VERIFIER_PLACEHOLDER';
    assert_eq!(
        RecoveryMessage { verifier: fixed_sender, ..initial }.fact(),
        0x2ab92200bb5be70fbef70d055ce85acf196df5f7c87b5aaba9e0b3d3cbc88c9,
    );
    assert_eq!(
        RecoveryMessage { verifier: fixed_sender, ..request }.fact(),
        0x16f8dc09475d0d4ff3958d2159b6fb944176ce911d11b4339b19f587a2ad5e8,
    );
}

#[test]
fn test_configured_verifier_settlement() {
    // Settle messages from the verifier passed to the constructor. The integration tests in
    // `openzeppelin_oidc` also exercise signed tokens through the real verifier.
    let first = get_stark_keys_from(0x1234);
    let next = get_stark_keys_from(0x5678);
    let (initial, request) = fact_vectors(first, next);
    let address = initial.account;
    let identity = initial.identity;
    let valid_until = initial.valid_until;
    let epoch = initial.epoch;
    // The registry epoch is 37 from before the first proof's base block, `BLOCK - 10`.
    deploy_verifier(VERIFIER);
    set_epoch(epoch);
    set_block(BLOCK);
    set_time(NOW);
    start_cheat_transaction_version_global(3);
    start_cheat_chain_id_global(83);
    openzeppelin_testing::declare_and_deploy_at(
        "OidcRecoveryAccountUpgradeable", address, array![identity, VERIFIER.into()],
    );
    let account = OidcRecoveryAccount { contract_address: address };
    snforge_std::start_cheat_proof_facts(
        address, proof_facts(BLOCK - 10, block_hash(BLOCK - 10), array![initial.fact()].span()),
    );
    account.recover_owner(first.public_key, valid_until, initial.acceptance(first));
    mature_anchor(account, BLOCK, 29);
    snforge_std::start_cheat_proof_facts(
        address, proof_facts(BLOCK, 29, array![request.fact()].span()),
    );
    let other = get_stark_keys_from(41);
    let different = RecoveryMessage { new_key: other.public_key, ..request };
    // The failed substitution must leave the original proof usable for settlement.
    assert_rejected(different.as_call(different.acceptance(other)), 'OidcRecovery: fact mismatch');
    account.recover_owner(next.public_key, valid_until, request.acceptance(next));
    assert_eq!(
        account.pending_recovery(),
        PendingRecovery {
            new_key: next.public_key,
            replaced_key: first.public_key,
            ready_at: NOW + DELAY,
            expires_at: NOW + DELAY + WINDOW,
            epoch
        }
    );
    assert_eq!(
        account.recovery_state(), RecoveryState { identity, ..expected_state(1, 2, BLOCK + 10) }
    );
    advance(BLOCK + 11, NOW + DELAY);
    account.finalize_recovery(next.public_key);
    assert_eq!(account.get_public_key(), next.public_key);
    assert_eq!(
        account.recovery_state(), RecoveryState { identity, ..expected_state(2, 2, BLOCK + 11) }
    );
}

fn oidc_recovery_slots(address: ContractAddress) -> Span<felt252> {
    let mut values = array![];
    for field in [
        selector!("OidcRecovery_identity"), selector!("OidcRecovery_verifier"),
        selector!("OidcRecovery_counters"), selector!("OidcRecovery_pending_key"),
        selector!("OidcRecovery_replaced_key"), selector!("OidcRecovery_pending_metadata"),
    ]
        .span() {
        values.append(*load(address, *field, 1).at(0));
    }
    values.span()
}

#[test]
fn test_views_and_ordinary_account_calls_preserve_all_oidc_recovery_storage() {
    let (account, _) = queued_account();
    let address = account.contract_address;
    let before = oidc_recovery_slots(address);
    let key = KEY_PAIR();
    let signature = key.serialized_sign(TX_HASH).span();
    start_cheat_signature_global(signature);
    start_cheat_transaction_hash_global(TX_HASH);
    let calls: Span<Call> = array![].span();
    start_cheat_caller_address(address, ZERO);
    for operation in [
        call(address, selector!("supports_interface"), IOIDC_RECOVERY_ID),
        call(address, selector!("get_public_key"), ()),
        call(address, selector!("getPublicKey"), ()),
        call(address, selector!("recovery_state"), ()),
        call(address, selector!("pending_recovery"), ()),
        call(address, selector!("is_valid_signature"), (TX_HASH, signature)),
        call(address, selector!("isValidSignature"), (TX_HASH, signature)),
        call(address, selector!("__validate__"), calls),
        call(address, selector!("__execute__"), calls),
        call(address, selector!("__validate_declare__"), 88),
        call(address, selector!("is_valid_outside_execution_nonce"), 66),
        signed_outside(account, envelope(66, calls), key),
    ]
        .span() {
        execute(*operation);
        assert_eq!(oidc_recovery_slots(address), before);
    };
}

#[test]
fn test_overflow_restores_queue_after_owner_management() {
    let (account, _) = queued_account();
    let address = account.contract_address;
    let original_class = get_class_hash(address);
    store_counters(address, 1, 0xffffffffffffffff, BLOCK + 10);
    let state = oidc_recovery_slots(address);
    let owner = KEY_PAIR();
    let nonce = 31;
    for operation in [
        call(address, selector!("cancel_recovery"), ()),
        call(address, selector!("set_verifier"), BOB),
        call(address, selector!("retire_recovery"), ()), upgrade_call(account, original_class),
    ]
        .span() {
        let request = envelope(nonce, array![*operation].span());
        // Check storage, class and nonce rollback for each operation.
        assert_rejected(signed_outside(account, request, owner), 'u64_add Overflow');
        assert_eq!(oidc_recovery_slots(address), state);
        assert_eq!(account.get_public_key(), owner.public_key);
        assert_eq!(get_class_hash(address), original_class);
        assert!(account.is_valid_outside_execution_nonce(nonce));
    };
}

#[test]
fn test_manual_generation_overflow_restores_signer_and_pending_entry() {
    let (account, _) = queued_account();
    let address = account.contract_address;
    store_counters(address, 0xffffffffffffffff, 2, BLOCK + 10);
    let state = oidc_recovery_slots(address);
    let owner = KEY_PAIR();
    let new_owner = KEY_PAIR_2();
    let accept = get_accept_ownership_signature(address, owner.public_key, new_owner);
    let rotate = call(address, selector!("set_public_key"), (new_owner.public_key, accept));
    // Inspect signer, queue and nonce rollback after the failed rotation.
    assert_rejected(
        signed_outside(account, envelope(97, array![rotate].span()), owner), 'u64_add Overflow',
    );
    assert_eq!(oidc_recovery_slots(address), state);
    assert_eq!(account.get_public_key(), owner.public_key);
    assert!(account.is_valid_outside_execution_nonce(97));
}

#[test]
fn test_v2_upgrade_clears_its_own_queue_before_upgraded() {
    let (account, v1, _) = upgraded_account(41);
    let address = account.contract_address;
    mature_anchor(account, BLOCK, ANCHOR);
    queue(account);
    set_block(BLOCK + 11);
    let mut spy = spy_events();
    owner_calls(account, 42, array![upgrade_call(account, v1)].span());
    assert_eq!(get_class_hash(address), v1);
    assert_eq!(account.recovery_state(), expected_state(1, 4, BLOCK + 11));
    assert_no_queue(account);
    assert_events(
        ref spy,
        address,
        array![
            canceled(pending_key()), invalidated(4, BLOCK + 11),
            event(selector!("Upgraded")).data(v1)
        ]
            .span(),
    );
}
