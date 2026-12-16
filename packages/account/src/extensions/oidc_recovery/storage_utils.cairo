// SPDX-License-Identifier: MIT
// OpenZeppelin Contracts for Cairo v4.0.1
// (account/src/extensions/oidc_recovery/storage_utils.cairo)

use core::integer::u128_safe_divmod;
use starknet::storage_access::StorePacking;

const TWO_POW_64: NonZero<u128> = 0x10000000000000000;
const TWO_POW_128: felt252 = 0x100000000000000000000000000000000;

/// Owner generation and proof authorization state, updated together on invalidation or rotation.
#[derive(Copy, Drop, PartialEq, Debug)]
pub struct RecoveryCounters {
    pub generation: u64,
    pub recovery_nonce: u64,
    pub anchor_block: u64,
}

/// One felt, least significant bits first. Generation occupies bits 0–63, recovery nonce
/// bits 64–127 and anchor block bits 128–191. Each field is 64 bits.
pub impl RecoveryCountersStorePacking of StorePacking<RecoveryCounters, felt252> {
    fn pack(value: RecoveryCounters) -> felt252 {
        let low = pack_pair(value.generation, value.recovery_nonce);
        low.into() + value.anchor_block.into() * TWO_POW_128
    }

    fn unpack(value: felt252) -> RecoveryCounters {
        let value: u256 = value.into();
        let (generation, recovery_nonce) = unpack_pair(value.low);
        RecoveryCounters {
            generation, recovery_nonce, anchor_block: value.high.try_into().unwrap(),
        }
    }
}

/// Timing and revocation epoch of a queued recovery.
#[derive(Copy, Drop, PartialEq, Debug, Default)]
pub struct PendingMetadata {
    pub ready_at: u64,
    pub epoch: u64,
}

/// One storage felt. The low 64 bits hold ready_at and the next 64 bits hold epoch.
pub impl PendingMetadataStorePacking of StorePacking<PendingMetadata, u128> {
    fn pack(value: PendingMetadata) -> u128 {
        pack_pair(value.ready_at, value.epoch)
    }

    fn unpack(value: u128) -> PendingMetadata {
        let (ready_at, epoch) = unpack_pair(value);
        PendingMetadata { ready_at, epoch }
    }
}

fn pack_pair(low: u64, high: u64) -> u128 {
    low.into() + high.into() * TWO_POW_64.into()
}

fn unpack_pair(value: u128) -> (u64, u64) {
    let (high, low) = u128_safe_divmod(value, TWO_POW_64);
    (low.try_into().unwrap(), high.try_into().unwrap())
}
