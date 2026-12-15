// SPDX-License-Identifier: MIT
// OpenZeppelin Contracts for Cairo v4.0.1 (oidc/src/tests/test_verifier.cairo)

use core::poseidon::poseidon_hash_span;
use openzeppelin_interfaces::oidc_recovery::{
    IJwkRegistryReaderDispatcher, IJwkRegistryReaderDispatcherTrait,
    IOidcRecoveryVerifierDispatcher, IOidcRecoveryVerifierDispatcherTrait,
};
use openzeppelin_testing::constants::{ALICE, BOB};
use openzeppelin_testing::{declare_and_deploy, declare_class};
use snforge_std::{
    ContractClassTrait, MessageToL1SpyTrait, spy_messages_to_l1, start_cheat_caller_address,
    start_cheat_chain_id, stop_cheat_caller_address, store,
};
use starknet::account::Call;
use starknet::{ContractAddress, SyscallResultTrait};
use crate::executor::{IProverExecutorSafeDispatcher, IProverExecutorSafeDispatcherTrait};
use crate::json::Claims;
use crate::verifier::{Transition, canonical_hex, coarse_expiry, identity, nonce};
use super::common::{
    EXECUTOR, REGISTRY, VERIFIER, calldata, deploy, fixture, prove_through_executor, repeat,
    replace_word, token, transition,
};

fn issue(name: ByteArray, wire_name: ByteArray, anchor: felt252) {
    let epoch = *fixture(wire_name.clone()).at(14);
    issue_with_epoch(name, wire_name, anchor, epoch);
}

/// Proves token `name` through the executor and checks that exactly one message is emitted and
/// that its sender, zero recipient, payload length 11 and every payload word equal the wire vector
/// `wire_name`, with the epoch (the last payload word) replaced by `epoch`. For the vector's own
/// epoch, the fact must also equal the vector's.
fn issue_with_epoch(name: ByteArray, wire_name: ByteArray, anchor: felt252, epoch: felt252) {
    let t = transition(anchor);
    let wire = fixture(wire_name);
    let signed = token(name);
    assert_eq!(nonce(t, 19), canonical_hex(*wire.at(0)));
    let mut spy = spy_messages_to_l1();
    prove_through_executor(VERIFIER, calldata(@signed, t, 17));
    let messages = spy.get_messages().messages;
    assert_eq!(messages.len(), 1);
    let (emitter, message) = messages.at(0);
    let sender: felt252 = (*emitter).into();
    let recipient: felt252 = (*message.to_address).into();
    assert_eq!(sender, VERIFIER.into());
    assert_eq!(recipient, 0);
    assert_eq!(message.payload.len(), 11);
    let mut preimage = array![sender, recipient, message.payload.len().into()];
    preimage.append_span(message.payload.span());
    assert_eq!(preimage.span(), replace_word(wire.slice(1, 14), 13, epoch));
    if epoch == *wire.at(14) {
        assert_eq!(poseidon_hash_span(preimage.span()), *wire.at(15));
    }
}

#[test]
fn test_constructor_pins_registry_and_executor() {
    deploy();
    let verifier = IOidcRecoveryVerifierDispatcher { contract_address: VERIFIER };
    assert_eq!(verifier.registry(), REGISTRY);
    assert_eq!(verifier.executor(), EXECUTOR);

    let address = declare_and_deploy("OidcRecoveryVerifier", array![ALICE.into(), BOB.into()]);
    let other = IOidcRecoveryVerifierDispatcher { contract_address: address };
    assert_eq!(other.registry(), ALICE);
    assert_eq!(other.executor(), BOB);
    start_cheat_caller_address(address, EXECUTOR);
    rejected_at(address, calldata(@token("initial"), transition(0), 17), 'INVALID_CALLER');
}

#[test]
#[should_panic(expected: 'ZERO_REGISTRY')]
fn test_constructor_rejects_zero_registry() {
    declare_class("OidcRecoveryVerifier").deploy(@array![0, EXECUTOR.into()]).unwrap_syscall();
}

#[test]
#[should_panic(expected: 'ZERO_EXECUTOR')]
fn test_constructor_rejects_zero_executor() {
    declare_class("OidcRecoveryVerifier").deploy(@array![REGISTRY.into(), 0]).unwrap_syscall();
}

#[test]
fn test_signed_messages_and_fact_preimages() {
    // Each signed token goes through the deployed executor and verifier.
    deploy();
    issue("initial", "initial_wire", 0);
    issue("reordered", "initial_wire", 0);
    // The registry only recognizes the HTTPS spelling, even for this legacy Google token.
    issue("anchored", "anchored_wire", 29);
}

fn rejected(args: Span<felt252>, expected: felt252) {
    rejected_at(VERIFIER, args, expected);
}

fn rejected_at(verifier: ContractAddress, args: Span<felt252>, expected: felt252) {
    let mut spy = spy_messages_to_l1();
    let err = starknet::syscalls::call_contract_syscall(
        verifier, selector!("prove_oidc_recovery"), args,
    )
        .unwrap_err();
    assert_eq!(*err.at(0), expected);
    assert!(spy.get_messages().messages.is_empty());
}

#[test]
fn test_second_issuer_requires_its_own_registry_key() {
    deploy();
    // The Google key with the same kid cannot authorize this issuer.
    start_cheat_caller_address(VERIFIER, EXECUTOR);
    rejected(calldata(@token("example"), transition(0), 17), 'UNKNOWN_KID');
    stop_cheat_caller_address(VERIFIER);
    // The storage representation of Some(modulus) starts with a one.
    let mut entry = array![1];
    entry.append_span(fixture("example_modulus"));
    store(REGISTRY, selector!("example_modulus"), entry.span());
    issue("example", "example_wire", 0);
}

#[test]
fn test_signed_bytes_caller_and_pepper() {
    deploy();
    let t = transition(0);
    let mut initial = token("initial");
    let mut reordered = token("reordered");
    rejected(calldata(@initial, t, 17), 'INVALID_CALLER');
    start_cheat_caller_address(VERIFIER, EXECUTOR);
    rejected(calldata(@initial, t, 0), 'ZERO_PEPPER');
    let original = initial.witness;
    initial.witness = reordered.witness;
    reordered.witness = original;
    rejected(calldata(@initial, t, 17), 'BAD_SIGNATURE');
    rejected(calldata(@reordered, t, 17), 'BAD_SIGNATURE');
}

#[test]
fn test_nonce_binds_account_and_counters() {
    // Keep the signed bytes, key and witness valid for every rejection.
    deploy();
    start_cheat_caller_address(VERIFIER, EXECUTOR);
    let t = transition(0);
    let signed = token("initial");
    for changed in array![
        Transition { account: t.account + 1, ..t },
        Transition { generation: t.generation + 1, ..t },
        Transition { recovery_nonce: t.recovery_nonce + 1, ..t },
    ] {
        rejected(calldata(@signed, changed, 17), 'NONCE_MISMATCH');
    }
}

#[test]
fn test_nonce_binds_keys_and_anchor() {
    // Keep the signed bytes, key and witness valid for every rejection.
    deploy();
    start_cheat_caller_address(VERIFIER, EXECUTOR);
    let t = transition(0);
    let signed = token("initial");
    for changed in array![
        Transition { current_key: t.current_key + 1, ..t },
        Transition { new_key: t.new_key + 1, ..t }, Transition { anchor: t.anchor + 1, ..t },
    ] {
        rejected(calldata(@signed, changed, 17), 'NONCE_MISMATCH');
    }
}

#[test]
fn test_nonce_binds_blinder_and_chain() {
    // Keep the signed bytes, key and witness valid for every rejection.
    deploy();
    start_cheat_caller_address(VERIFIER, EXECUTOR);
    let t = transition(0);
    let signed = token("initial");
    let args = calldata(@signed, t, 17);
    rejected(replace_word(args, args.len() - 1, 20), 'NONCE_MISMATCH');
    start_cheat_chain_id(VERIFIER, t.chain + 1);
    rejected(args, 'NONCE_MISMATCH');
}

#[test]
fn test_epoch_forwarding_uses_live_registry() {
    deploy();
    let verifier = IOidcRecoveryVerifierDispatcher { contract_address: VERIFIER };
    assert_eq!(verifier.revocation_epoch(), 37);
    store(REGISTRY, selector!("epoch"), array![0xffffffffffffffff].span());
    start_cheat_caller_address(VERIFIER, REGISTRY);
    assert_eq!(verifier.revocation_epoch(), 0xffffffffffffffff);
    let calls = snforge_std::trace::get_call_trace().nested_calls;
    let last = calls.at(calls.len() - 1);
    assert_eq!(*last.entry_point.contract_address, VERIFIER);
    assert_eq!(last.nested_calls.len(), 1);
    let read = last.nested_calls.at(0);
    assert_eq!(*read.entry_point.contract_address, REGISTRY);
    assert_eq!(*read.entry_point.entry_point_selector, selector!("revocation_count"));
    assert!(read.nested_calls.is_empty());
}

// Pins branch: revocation_epoch and prove_oidc_recovery / live key / counter fails / it reverts
// Verifies: INV-2, INV-13, INV-14
#[test]
#[feature("safe_dispatcher")]
fn test_registry_epoch_failure_propagates_through_executor() {
    deploy();
    store(REGISTRY, selector!("epoch_unavailable"), array![1].span());
    let err = starknet::syscalls::call_contract_syscall(
        VERIFIER, selector!("revocation_epoch"), array![].span(),
    )
        .unwrap_err();
    assert_eq!(*err.at(0), 'Mock: epoch unavailable');

    let mut spy = spy_messages_to_l1();
    let calls = array![
        Call {
            to: VERIFIER,
            selector: selector!("prove_oidc_recovery"),
            calldata: calldata(@token("initial"), transition(0), 17),
        },
    ];
    let executor = IProverExecutorSafeDispatcher { contract_address: EXECUTOR };
    assert_eq!(executor.__validate__(calls.clone()).unwrap(), starknet::VALIDATED);
    let err = executor.__execute__(calls).unwrap_err();
    assert_eq!(*err.at(0), 'Mock: epoch unavailable');
    assert!(spy.get_messages().messages.is_empty());
}

#[test]
fn test_coarse_expiry_and_canonical_hex() {
    assert_eq!(coarse_expiry(0), 0);
    assert_eq!(coarse_expiry(899), 0);
    assert_eq!(coarse_expiry(900), 900);
    assert_eq!(coarse_expiry(901), 900);
    assert_eq!(coarse_expiry(0xffffffffffffffff), 18446744073709551600);
    assert_eq!(canonical_hex(0), "0x0");
    assert_eq!(canonical_hex(0x10af), "0x10af");
}

fn identity_claims(iss: ByteArray, aud: ByteArray, sub: ByteArray) -> Claims {
    Claims { iss, aud, sub, nonce: "0x1", exp: 900 }
}

#[test]
fn test_independent_byte_array_packing() {
    let hashes = fixture("packing");
    for n in 30..33_u32 {
        let c = identity_claims("https://accounts.google.com", repeat('a', n), "123");
        assert_eq!(identity(@c, 17), *hashes.at(n - 30));
    }
}

#[cfg(feature: 'fuzzing')]
#[test]
#[fuzzer]
fn test_coarse_expiry_rounds_down(exp: u64) {
    let coarse = coarse_expiry(exp);
    assert!(coarse <= exp && exp - coarse <= 899 && coarse % 900 == 0);
}

#[test]
fn test_signed_nonce_with_leading_zero() {
    // The RSA signature is valid for this non-canonical spelling.
    deploy();
    start_cheat_caller_address(VERIFIER, EXECUTOR);
    rejected(calldata(@token("leading_zero_nonce"), transition(0), 17), 'NONCE_MISMATCH');
}

#[test]
fn test_retired_key_and_epoch_at_verifier_boundary() {
    // The registry fixture binds `test-key` and `second-key` to two independent test keys.
    deploy();
    let registry = IJwkRegistryReaderDispatcher { contract_address: REGISTRY };
    let verifier = IOidcRecoveryVerifierDispatcher { contract_address: VERIFIER };
    for caller in array![VERIFIER, EXECUTOR] {
        start_cheat_caller_address(REGISTRY, caller);
        snforge_std::start_cheat_transaction_hash(REGISTRY, caller.into());
        let key = registry.get_key("https://accounts.google.com", "second-key");
        let mut words = array![];
        key.serialize(ref words);
        assert_eq!(words.span(), fixture("other_modulus"));
        assert_eq!(registry.revocation_count(), 37);
        let calls = snforge_std::trace::get_call_trace().nested_calls;
        for i in calls.len() - 2..calls.len() {
            let read = calls.at(i);
            assert_eq!(*read.entry_point.contract_address, REGISTRY);
            assert!(read.nested_calls.is_empty());
        }
    }
    start_cheat_caller_address(VERIFIER, EXECUTOR);
    let args = calldata(@token("initial"), transition(0), 17);
    // Before retirement, a token signed by the second key under its own identifier is accepted
    // alongside the first key's tokens.
    issue("second_key", "initial_wire", 0);
    // Routine retirement of the first key: its tokens fail, the second key's still prove.
    store(REGISTRY, selector!("first_inactive"), array![1].span());
    rejected(args, 'UNKNOWN_KID');
    issue("second_key", "initial_wire", 0);
    assert_eq!(verifier.revocation_epoch(), 37);
    store(REGISTRY, selector!("epoch"), array![38].span());
    rejected(args, 'UNKNOWN_KID');
    assert_eq!(verifier.revocation_epoch(), 38);
    let mut second = array![];
    registry.get_key("https://accounts.google.com", "second-key").serialize(ref second);
    assert_eq!(second.span(), fixture("other_modulus"));
    // The surviving key still proves after the epoch advance, and the complete message is the
    // one before the advance with only the epoch changed.
    issue_with_epoch("second_key", "initial_wire", 0, 38);
}

#[test]
fn test_signed_segments_at_and_over_the_verifier_bounds() {
    // Signed tokens through the executor. The token at both bounds, a 512-byte header and a
    // 2048-byte payload, is the most expensive accepted construction found and proves within
    // `PROVING_MARGIN_GAS`; one decoded byte more in either segment is rejected before any other
    // check.
    deploy();
    issue("signed_header_512_payload_2048", "initial_wire", 0);
    start_cheat_caller_address(VERIFIER, EXECUTOR);
    rejected(calldata(@token("signed_header_513"), transition(0), 17), 'BOUND_EXCEEDED');
    rejected(calldata(@token("signed_payload_2049"), transition(0), 17), 'BOUND_EXCEEDED');
}

#[test]
fn test_signed_pepper_service_challenge_rejected() {
    // The second sign-in domain remains separate even with a valid issuer signature.
    deploy();
    start_cheat_caller_address(VERIFIER, EXECUTOR);
    rejected(calldata(@token("pepper_nonce"), transition(0), 17), 'NONCE_MISMATCH');
}

#[test]
fn test_messages_hide_unused_claims_and_exact_expiry() {
    // Each token independently authenticates the same public preimage.
    deploy();
    issue("unused_claim", "initial_wire", 0);
    issue("same_bucket", "initial_wire", 0);
}

#[test]
fn test_signed_payload_with_multibyte_utf8_in_skipped_claims() {
    // The display name holds U+00E9, U+20AC and U+1F600 (F0 9F 98 80) in raw UTF-8, and a second
    // skipped claim holds the lowest and highest scalar of every lead-byte class. The signed token
    // proves the same message as `initial`.
    deploy();
    issue("utf8_display_name", "initial_wire", 0);
}

#[test]
fn test_signed_payload_with_every_number_form_in_a_skipped_claim() {
    // A skipped claim holds 1E2, 1E+2, 1E-2, 1e2, 1e+2, 1e-2, -0, 0.5 and -1.25E-3. The signed
    // token proves the same message as `initial`.
    deploy();
    issue("number_forms", "initial_wire", 0);
}

#[test]
fn test_independent_identity_inputs() {
    // Change exactly one field from the initial credential for each vector.
    let hashes = fixture("identity_variants");
    let base = identity_claims("https://accounts.google.com", repeat('a', 31), "123");
    let aud = identity_claims("https://accounts.google.com", repeat('b', 31), "123");
    let sub = identity_claims("https://accounts.google.com", repeat('a', 31), "321");
    let iss = identity_claims("https://issuer.example", repeat('a', 31), "123");
    assert_eq!(identity(@aud, 17), *hashes.at(0));
    assert_eq!(identity(@sub, 17), *hashes.at(1));
    assert_eq!(identity(@base, 18), *hashes.at(2));
    assert_eq!(identity(@iss, 17), *hashes.at(3));
    assert_ne!(identity(@iss, 17), identity(@base, 17));
}
