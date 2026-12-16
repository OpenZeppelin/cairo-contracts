// SPDX-License-Identifier: MIT
// OpenZeppelin Contracts for Cairo v4.0.1 (oidc/src/executor.cairo)
//
// Derived from `social_account/src/social/prover_executor.cairo` of the Social-Account prototype
// at commit e1681348afbf5fc55ea410ea7ef93e1df575e969, Copyright (c) 2026 Keep Starknet Strange,
// used under the MIT License. See the package README for the full notice.

use starknet::account::Call;

/// The two invoke entry points of the keyless recovery transaction sender.
#[starknet::interface]
pub trait IProverExecutor<TState> {
    /// Returns `VALIDATED` without checking a signature for exactly one call with the
    /// `prove_oidc_recovery` selector. Requires V3 or query V3, nonempty resource bounds, zero
    /// resource prices and zero tip. The transaction supplies the target address. Resource
    /// amounts are not checked; the L2 gas amount is the budget for validation and execution.
    fn __validate__(self: @TState, calls: Array<Call>) -> felt252;
    /// Requires caller address zero, rechecks the validation restrictions and returns the
    /// dispatched call's return data as a single-element array.
    fn __execute__(ref self: TState, calls: Array<Call>) -> Array<Span<felt252>>;
}

/// # ProverExecutor
///
/// Keyless account that sends the `prove_oidc_recovery` transaction for local SNIP-36 proving. It
/// has no storage, no constructor arguments, no owner and no upgrade path. Anyone can send through
/// it. Never send its calldata to an RPC for submission, simulation or fee estimation.
#[starknet::contract(account)]
pub mod ProverExecutor {
    use core::num::traits::Zero;
    use starknet::account::Call;
    use starknet::syscalls::call_contract_syscall;
    use starknet::{SyscallResultTrait, get_caller_address, get_tx_info};
    use super::IProverExecutor;

    /// Offset added to the transaction version of fee-estimation (query) transactions.
    const QUERY_OFFSET: u256 = 0x100000000000000000000000000000000;

    #[storage]
    struct Storage {}

    pub mod Errors {
        pub const DIRECT_ONLY: felt252 = 'DIRECT_ONLY';
        pub const ONE_CALL_ONLY: felt252 = 'ONE_CALL_ONLY';
        pub const PROVE_OIDC_RECOVERY_ONLY: felt252 = 'PROVE_OIDC_RECOVERY_ONLY';
        pub const V3_ONLY: felt252 = 'V3_ONLY';
        pub const NO_BOUNDS: felt252 = 'NO_BOUNDS';
        pub const NO_TIP: felt252 = 'NO_TIP';
        pub const VIRTUAL_ONLY: felt252 = 'VIRTUAL_ONLY';
    }

    #[abi(embed_v0)]
    impl ProverExecutorImpl of IProverExecutor<ContractState> {
        fn __validate__(self: @ContractState, calls: Array<Call>) -> felt252 {
            check(calls.span());
            starknet::VALIDATED
        }

        fn __execute__(ref self: ContractState, calls: Array<Call>) -> Array<Span<felt252>> {
            assert(get_caller_address().is_zero(), Errors::DIRECT_ONLY);
            check(calls.span());
            let call = calls.at(0);
            array![call_contract_syscall(*call.to, *call.selector, *call.calldata).unwrap_syscall()]
        }
    }

    fn check(calls: Span<Call>) {
        assert(calls.len() == 1, Errors::ONE_CALL_ONLY);
        assert(
            *calls.at(0).selector == selector!("prove_oidc_recovery"),
            Errors::PROVE_OIDC_RECOVERY_ONLY,
        );
        let info = get_tx_info().unbox();
        // The price check below assumes V3 resource bounds. Pin the version, and allow its
        // fee-estimation variant, so that an empty bounds list cannot pass.
        let version: u256 = info.version.into();
        assert(version == 3 || version == QUERY_OFFSET + 3, Errors::V3_ONLY);
        assert(info.resource_bounds.len() > 0, Errors::NO_BOUNDS);
        assert(info.tip == 0, Errors::NO_TIP);
        for bound in info.resource_bounds {
            assert(*bound.max_price_per_unit == 0, Errors::VIRTUAL_ONLY);
        }
    }
}
