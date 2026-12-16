// SPDX-License-Identifier: MIT
// OpenZeppelin Contracts for Cairo v4.0.1 (oidc/src/verifier.cairo)

use core::poseidon::poseidon_hash_span;
use crate::json::Claims;

/// Wire profile V1 tag of the nonce preimage.
pub const NONCE_TAG: felt252 = 'OZ_OIDC_NONCE_V1';
/// Wire profile V1 tag of the recovery message payload.
pub const MESSAGE_TAG: felt252 = 'OZ_OIDC_REC_V1';
/// Length of the coarse expiry bucket, in seconds.
pub const EXPIRY_BUCKET: u64 = 900;

pub mod Errors {
    pub const ZERO_REGISTRY: felt252 = 'ZERO_REGISTRY';
    pub const ZERO_EXECUTOR: felt252 = 'ZERO_EXECUTOR';
    pub const ZERO_PEPPER: felt252 = 'ZERO_PEPPER';
    pub const ZERO_IDENTITY: felt252 = 'ZERO_IDENTITY';
    pub const INVALID_CALLER: felt252 = 'INVALID_CALLER';
    pub const NONCE_MISMATCH: felt252 = 'NONCE_MISMATCH';
}

/// The account state and key transition that a token's nonce authorizes.
#[derive(Copy, Drop)]
pub(crate) struct Transition {
    pub chain: felt252,
    pub account: felt252,
    pub generation: u64,
    pub recovery_nonce: u64,
    pub current_key: felt252,
    pub new_key: felt252,
    pub anchor: felt252,
}

/// Returns `H(B(iss) ++ B(aud) ++ B(sub) ++ [pepper])` with the same normalized issuer used for
/// the registry lookup. The parser has already validated `iss`, `aud` and `sub`.
/// Panics on a zero pepper or a zero identity.
pub(crate) fn identity(claims: @Claims, pepper: felt252) -> felt252 {
    assert(pepper != 0, Errors::ZERO_PEPPER);
    let mut words = array![];
    claims.iss.serialize(ref words);
    claims.aud.serialize(ref words);
    claims.sub.serialize(ref words);
    words.append(pepper);
    let result = poseidon_hash_span(words.span());
    assert(result != 0, Errors::ZERO_IDENTITY);
    result
}

/// Returns the canonical string of the V1 nonce for `t` and `blinder`.
pub(crate) fn nonce(t: Transition, blinder: felt252) -> ByteArray {
    let digest = poseidon_hash_span(
        array![
            NONCE_TAG, t.chain, t.account, t.generation.into(), t.recovery_nonce.into(),
            t.current_key, t.new_key, t.anchor, blinder,
        ]
            .span(),
    );
    canonical_hex(digest)
}

/// `0x` followed by lowercase hex digits with no leading zeros; zero is `0x0`.
pub(crate) fn canonical_hex(value: felt252) -> ByteArray {
    format!("0x{:x}", value)
}

/// Rounds `exp` down to the start of its 900-second bucket.
pub(crate) fn coarse_expiry(exp: u64) -> u64 {
    exp - exp % EXPIRY_BUCKET
}

/// # OidcRecoveryVerifier
///
/// Verifies the V1 recovery profile for issuers with active registry keys. The constructor fixes
/// the registry and executor addresses. There is no owner or upgrade path.
#[starknet::contract]
pub mod OidcRecoveryVerifier {
    use core::num::traits::Zero;
    use openzeppelin_interfaces::oidc_recovery::{
        IJwkRegistryReaderDispatcher, IJwkRegistryReaderDispatcherTrait, IOidcRecoveryVerifier,
    };
    use starknet::storage::{StoragePointerReadAccess, StoragePointerWriteAccess};
    use starknet::syscalls::send_message_to_l1_syscall;
    use starknet::{ContractAddress, SyscallResultTrait, get_caller_address, get_tx_info};
    use crate::encoding::decode_segment;
    use crate::json::{parse_header, parse_payload};
    use crate::rsa;
    use super::{Errors, MESSAGE_TAG, Transition, coarse_expiry, identity, nonce};

    /// Decoded size bound of the protected header, in bytes.
    const MAX_HEADER_LEN: usize = 512;
    /// Decoded size bound of the payload, in bytes.
    const MAX_PAYLOAD_LEN: usize = 2048;

    #[storage]
    struct Storage {
        registry: ContractAddress,
        executor: ContractAddress,
    }

    /// Pins the issuer-key registry and the only executor allowed to submit proofs.
    /// Both addresses must be nonzero.
    #[constructor]
    fn constructor(ref self: ContractState, registry: ContractAddress, executor: ContractAddress) {
        assert(!registry.is_zero(), Errors::ZERO_REGISTRY);
        assert(!executor.is_zero(), Errors::ZERO_EXECUTOR);
        self.registry.write(registry);
        self.executor.write(executor);
    }

    #[abi(embed_v0)]
    impl OidcRecoveryVerifierImpl of IOidcRecoveryVerifier<ContractState> {
        /// Returns the issuer-key registry fixed at deployment.
        fn registry(self: @ContractState) -> ContractAddress {
            self.registry.read()
        }

        /// Returns the executor fixed at deployment.
        fn executor(self: @ContractState) -> ContractAddress {
            self.executor.read()
        }

        /// Verifies an ID token given as its first two base64url segments and emits the V1
        /// recovery message to L1 address zero.
        ///
        /// Callable only by the pinned executor; prove it locally through that executor. Never
        /// send this calldata to an RPC for submission, simulation or fee estimation, which
        /// exposes the token and pepper to the receiving service.
        ///
        /// Requirements:
        ///
        /// - The caller is the pinned executor.
        /// - Both segments are canonical unpadded base64url that decode to at most 512 header bytes
        ///   and 2048 payload bytes, and to the V1 header and payload profile.
        /// - `signature_with_hint` is exactly one Garaga `RSA2048SignatureWithHint` proving an
        ///   RS256 signature over `header_b64.payload_b64` under the registry key for the
        ///   normalized issuer and the header's `kid`. Pass only the first 864 felts of Garaga's
        ///   calldata builder output, omitting the appended message `ByteArray`.
        /// - The `nonce` claim is the canonical string of the V1 nonce for the arguments.
        /// - `pepper` is nonzero.
        fn prove_oidc_recovery(
            ref self: ContractState,
            header_b64: ByteArray,
            payload_b64: ByteArray,
            signature_with_hint: Span<felt252>,
            pepper: felt252,
            account: ContractAddress,
            generation: u64,
            recovery_nonce: u64,
            current_key: felt252,
            new_key: felt252,
            anchor: felt252,
            blinder: felt252,
        ) {
            // Only the single-call executor, entered directly by the protocol, may call. Nothing
            // can then write to the registry earlier in the same transaction.
            assert(get_caller_address() == self.executor(), Errors::INVALID_CALLER);
            let kid = parse_header(decode_segment(@header_b64, MAX_HEADER_LEN));
            let claims = parse_payload(decode_segment(@payload_b64, MAX_PAYLOAD_LEN));

            // The key and the epoch are read from the same registry state.
            let registry = IJwkRegistryReaderDispatcher { contract_address: self.registry() };
            let key = registry.get_key(claims.iss.clone(), kid);
            let mut signing_input = header_b64;
            signing_input.append_byte('.');
            signing_input.append(@payload_b64);
            rsa::verify(key, signature_with_hint, @signing_input);

            let t = Transition {
                chain: get_tx_info().chain_id,
                account: account.into(),
                generation,
                recovery_nonce,
                current_key,
                new_key,
                anchor,
            };
            assert(claims.nonce == nonce(t, blinder), Errors::NONCE_MISMATCH);
            let id = identity(@claims, pepper);
            let epoch = registry.revocation_count();

            // The virtual OS hashes sender, recipient and payload length with these eleven felts.
            let payload = array![
                MESSAGE_TAG, t.chain, t.account, id, generation.into(), recovery_nonce.into(),
                current_key, new_key, anchor, coarse_expiry(claims.exp).into(), epoch.into(),
            ];
            send_message_to_l1_syscall(0, payload.span()).unwrap_syscall();
        }

        /// Returns the pinned registry's current revocation epoch, read with one call.
        fn revocation_epoch(self: @ContractState) -> u64 {
            IJwkRegistryReaderDispatcher { contract_address: self.registry() }.revocation_count()
        }
    }
}
