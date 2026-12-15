use core::poseidon::poseidon_hash_span;
use openzeppelin_account::extensions::oidc_recovery::storage_utils::RecoveryCounters;
use openzeppelin_interfaces::accounts::{IPublicKeyDispatcher, IPublicKeyDispatcherTrait};
use openzeppelin_interfaces::oidc_recovery::{
    IOidcRecoveryDispatcher, IOidcRecoveryDispatcherTrait, PendingRecovery, RecoveryState,
};
use openzeppelin_testing::signing::{SerializedSigning, StarkKeyPair};
use openzeppelin_testing::{EventSpyExt, EventSpyQueue, ExpectedEvent, declare_and_deploy_at};
use snforge_std::{Event, EventsFilterTrait, start_cheat_proof_facts};
use starknet::ContractAddress;
use starknet::account::Call;
use starknet::storage_access::StorePacking;
use starknet::syscalls::call_contract_syscall;
use crate::mocks::oidc_recovery::MOCK_VERIFIER;

pub const CHAIN_ID: felt252 = 'SN_SEPOLIA';
pub const IDENTITY: felt252 = 'oidc identity';

/// No queued key, incumbent, finalization window or epoch.
pub const EMPTY_QUEUE: PendingRecovery = PendingRecovery {
    new_key: 0, replaced_key: 0, ready_at: 0, expires_at: 0, epoch: 0,
};

/// Expected authorization state for the default mock enrollment.
pub fn expected_state(generation: u64, recovery_nonce: u64, anchor_block: u64) -> RecoveryState {
    RecoveryState {
        identity: IDENTITY, verifier: MOCK_VERIFIER, generation, recovery_nonce, anchor_block,
    }
}

/// Seeds the full packed counter slot for overflow tests.
pub fn store_counters(
    address: ContractAddress, generation: u64, recovery_nonce: u64, anchor_block: u64,
) {
    let value = StorePacking::pack(RecoveryCounters { generation, recovery_nonce, anchor_block });
    snforge_std::store(address, selector!("OidcRecovery_counters"), array![value].span());
}

/// Proof facts format version written by the protocol (`'PROOF1'` or `'PROOF2'`).
pub const PROOF_VERSION: felt252 = 'PROOF1';
/// Stand-in for an allowlisted virtual OS program hash. The protocol checks it against its
/// allowlist and the account leaves it to the protocol, so any placeholder serves in tests.
pub const VIRTUAL_OS_PROGRAM_HASH: felt252 = 'VIRTUAL_OS_PROGRAM_HASH';
/// Stand-in for the hash of the virtual OS config. The protocol checks it and the account leaves it
/// to the protocol, so any placeholder serves in tests.
pub const VIRTUAL_OS_CONFIG_HASH: felt252 = 'VIRTUAL_OS_CONFIG_HASH';

/// Inputs to one recovery authorization, including the account state it consumes.
#[derive(Copy, Drop)]
pub struct RecoveryMessage {
    pub verifier: ContractAddress,
    pub chain_id: felt252,
    pub account: ContractAddress,
    pub identity: felt252,
    pub generation: u64,
    pub nonce: u64,
    pub current_key: felt252,
    pub new_key: felt252,
    pub anchor: felt252,
    pub valid_until: u64,
    pub epoch: u64,
}

#[generate_trait]
pub impl RecoveryMessageImpl of RecoveryMessageTrait {
    /// Hashes the V1 verifier message including its L1 destination and payload length.
    fn fact(self: RecoveryMessage) -> felt252 {
        poseidon_hash_span(
            array![
                self.verifier.into(), 0, 11, 'OZ_OIDC_REC_V1', self.chain_id, self.account.into(),
                self.identity, self.generation.into(), self.nonce.into(), self.current_key,
                self.new_key, self.anchor, self.valid_until.into(), self.epoch.into(),
            ]
                .span(),
        )
    }

    /// Signs the distinct device acceptance domain with the supplied fixture key.
    fn acceptance(self: RecoveryMessage, key: StarkKeyPair) -> Span<felt252> {
        let digest = poseidon_hash_span(
            array![
                'OZ_OIDC_ACCEPT_V1', self.chain_id, self.account.into(), self.generation.into(),
                self.nonce.into(), self.current_key, self.new_key,
            ]
                .span(),
        );
        key.serialized_sign(digest).span()
    }

    /// Injects this fact into the named account’s transaction at the supplied base block and
    /// hash. Pass the hash the test cheats for that block, if any, or `block_hash(base)`.
    fn set_proof(self: RecoveryMessage, base: u64, base_hash: felt252) {
        start_cheat_proof_facts(
            self.account, proof_facts(base, base_hash, array![self.fact()].span()),
        );
    }

    /// Injects the fact and submits it with a signature from the supplied device.
    fn recover(self: RecoveryMessage, key: StarkKeyPair, base: u64, base_hash: felt252) {
        self.set_proof(base, base_hash);
        let account = IOidcRecoveryDispatcher { contract_address: self.account };
        account.recover_owner(self.new_key, self.valid_until, self.acceptance(key));
    }

    /// Encodes the recovery call for relay, multicall, or rejection assertions.
    fn as_call(self: RecoveryMessage, acceptance: Span<felt252>) -> Call {
        call(self.account, selector!("recover_owner"), (self.new_key, self.valid_until, acceptance))
    }
}

/// Builds a message for the deployed account’s current identity, counters, and signer.
pub fn message_for(
    account: ContractAddress,
    verifier: ContractAddress,
    new_key: felt252,
    anchor: felt252,
    valid_until: u64,
    epoch: u64,
) -> RecoveryMessage {
    let recovery = IOidcRecoveryDispatcher { contract_address: account };
    let state = recovery.recovery_state();
    let current_key = IPublicKeyDispatcher { contract_address: account }.get_public_key();
    RecoveryMessage {
        verifier,
        chain_id: CHAIN_ID,
        account,
        identity: state.identity,
        generation: state.generation,
        nonce: state.recovery_nonce,
        current_key,
        new_key,
        anchor,
        valid_until,
        epoch,
    }
}

/// Serializes the proof facts the protocol attaches to a transaction for a virtual OS run based on
/// block `base` with hash `base_hash`: the proof header `[version, 'VIRTUAL_SNOS', program hash]`,
/// then the virtual OS output `['VIRTUAL_SNOS0', base, base_hash, config hash, n, hashes...]`.
pub fn proof_facts(base: u64, base_hash: felt252, messages: Span<felt252>) -> Span<felt252> {
    let mut facts = array![
        PROOF_VERSION, 'VIRTUAL_SNOS', VIRTUAL_OS_PROGRAM_HASH, 'VIRTUAL_SNOS0', base.into(),
        base_hash, VIRTUAL_OS_CONFIG_HASH,
    ];
    messages.serialize(ref facts);
    facts.span()
}

/// A distinct block hash for a block whose hash the test does not cheat.
pub fn block_hash(block: u64) -> felt252 {
    poseidon_hash_span(array!['BLOCK_HASH', block.into()].span())
}

/// Deploys the mutable test epoch reader at the configured verifier address.
pub fn deploy_verifier(address: ContractAddress) {
    declare_and_deploy_at("OidcRecoveryVerifierMock", address, array![]);
}

/// Encodes arguments as one Starknet call.
pub fn call<T, +Serde<T>, +Drop<T>>(to: ContractAddress, selector: felt252, arguments: T) -> Call {
    let mut calldata = array![];
    arguments.serialize(ref calldata);
    Call { to, selector, calldata: calldata.span() }
}

/// Requires a revert with the given leading panic felt, allowing inspection of the resulting state.
pub fn assert_rejected(call: Call, expected: felt252) {
    let reason = call_contract_syscall(call.to, call.selector, call.calldata).unwrap_err();
    assert!(*reason.at(0) == expected, "Expected panic {expected:?}, got {reason:?}");
}

/// Compares every key and data word in emission order, then drains the spy.
pub fn assert_events(ref spy: EventSpyQueue, account: ContractAddress, expected: Span<Event>) {
    let actual = spy.get_events().emitted_by(account).events;
    assert!(actual.len() == expected.len(), "Unexpected event count");
    for i in 0..expected.len() {
        let (_, event) = actual.at(i);
        assert!(event.keys.span() == expected.at(i).keys.span(), "Unexpected keys at {i}");
        assert!(event.data.span() == expected.at(i).data.span(), "Unexpected data at {i}");
    }
    spy.drop_all_events();
}

/// Starts an expected raw event with its selector as the first key.
pub fn event(name: felt252) -> Event {
    ExpectedEvent::new().key(name)
}

/// Returns the expected account signer-addition event.
pub fn owner_added(key: felt252) -> Event {
    event(selector!("OwnerAdded")).key(key)
}

/// Returns the expected account signer-removal event.
pub fn owner_removed(key: felt252) -> Event {
    event(selector!("OwnerRemoved")).key(key)
}

/// Returns the expected event for a completed proof-authorized rotation.
pub fn recovered(key: felt252, generation: u64) -> Event {
    event(selector!("OidcOwnerRecovered")).key(key).data(generation)
}

/// Returns the expected delayed-recovery event.
pub fn queued(key: felt252, ready_at: u64) -> Event {
    event(selector!("OidcRecoveryQueued")).key(key).data(ready_at)
}

/// Returns the expected cancellation event.
pub fn canceled(new_key: felt252) -> Event {
    event(selector!("OidcRecoveryCanceled")).key(new_key)
}

/// Returns the expected event for a nonce advance, even with no queued recovery.
pub fn invalidated(recovery_nonce: u64, anchor_block: u64) -> Event {
    event(selector!("OidcRecoveryInvalidated")).data(recovery_nonce).data(anchor_block)
}
