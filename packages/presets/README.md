## Presets

> **NOTE:** This document is better viewed at [https://docs.openzeppelin.com/contracts-cairo/presets](https://docs.openzeppelin.com/contracts-cairo/3.x/presets)

Presets are ready-to-deploy contracts provided by the library. Since presets are intended to be very simple and as
generic as possible, there’s no support for custom or complex contracts such as `ERC20Pausable` or `ERC721Mintable`.

For contract customization and combination of modules you can use
[Wizard for Cairo](https://wizard.openzeppelin.com/cairo), our code-generation tool.

### Presets

- [`AccountUpgradeable`](https://docs.openzeppelin.com/contracts-cairo/3.x/api/account#AccountUpgradeable)
- [`ERC20Upgradeable`](https://docs.openzeppelin.com/contracts-cairo/3.x/api/erc20#ERC20Upgradeable)
- [`ERC721Upgradeable`](https://docs.openzeppelin.com/contracts-cairo/3.x/api/erc721#ERC721Upgradeable)
- [`ERC1155Upgradeable`](https://docs.openzeppelin.com/contracts-cairo/3.x/api/erc1155#ERC1155Upgradeable)
- [`EthAccountUpgradeable`](https://docs.openzeppelin.com/contracts-cairo/3.x/api/account#EthAccountUpgradeable)
- [`Falcon512ShakeAccountUpgradeable`](src/falcon_512_shake_account.cairo)
- [`Falcon512ShakeDirectAccountUpgradeable`](src/falcon_512_shake_direct_account.cairo)
- [`MultisigAccountUpgradeable`](src/multisig_account.cairo)
- [`OidcRecoveryAccountUpgradeable`](src/oidc_recovery_account.cairo)
- [`UniversalDeployer`](https://docs.openzeppelin.com/contracts-cairo/3.x/api/udc#UniversalDeployer)

### OIDC recovery account

`OidcRecoveryAccountUpgradeable` combines Stark-curve signing, SRC9 v2 outside execution and owner
recovery. The canonical address is the wallet's rule: a UDC deployment with the identity as the
salt and sole constructor argument and `not_from_zero = false`. The contracts do not enforce the
salt. Derive and check the canonical address under every published enrollment class, including
classes retired from new enrollment, and reuse an existing enrollment when one is found. Deploy
under the single currently active class only for a new enrollment. The enrollment class hash is
part of the address derivation. The preset starts with key zero and has no `__validate_deploy__`
entry point. Native transaction and SRC9 validation require an installed key.

A payer the wallet chooses can deploy and call `recover_owner` in one invoke carrying the SNIP-36
proof and its facts. The first key installs immediately. Later recoveries wait 48 hours and can be
finalized during the following seven days, including both endpoints. The proof base block can be at
most 1,000 blocks old at submission. The delay protects only this queued path. Monitor
`OidcRecoveryQueued` with an alert the signing origin does not control, so an owner with a copy of
the key outside that origin can cancel an unexpected recovery before it finalizes.

The owner can upgrade through an authorized self-call. The preset clears the queue, advances
the recovery nonce and updates the anchor before replacing its class. A zero class hash reverts
with `Class hash cannot be zero`. Upgrade to compatible classes that preserve the signer and
recovery storage and enforce the same host requirements. The class enrolls only at deployment: an
account upgraded into it from another class keeps identity zero, so `recover_owner` fails with
`OidcRecovery: retired` and `IOidcRecovery` is not registered, and it signs only with a key
the previous class left in `Account_public_key`, which `EthAccountUpgradeable` does not use. Do
not upgrade another account class into `OidcRecoveryAccountUpgradeable`.
The preset exposes [`OidcRecoveryAccountUpgradeableABI`](src/interfaces/oidc_recovery_account.cairo), including
`IOidcRecovery`. See the [recovery component](../account/README.md#oidc-recovery),
[trust model](../oidc/README.md#trust-model) and [release gate](../../RELEASING.md#social-login-deployments).
