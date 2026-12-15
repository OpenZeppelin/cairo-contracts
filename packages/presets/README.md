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
- [`OidcRecoveryAccountUpgradeable`](src/oidc_recovery_account.cairo) (experimental)
- [`UniversalDeployer`](https://docs.openzeppelin.com/contracts-cairo/3.x/api/udc#UniversalDeployer)

### OIDC recovery

> **Experimental.** In SNIP-36 Phase 1, only L2 consensus verifies the client proof.
> Do not use this for significant funds until the Starknet OS and L1 verify the proof in Phase 2.

Deploy `OidcRecoveryAccountUpgradeable` with `constructor(identity, verifier)`. Keep the
original verifier address for discovery even if the owner later calls `set_verifier`.
See the [preset guide](../account/README.md#preset) and
[deployment requirements](../../RELEASING.md#social-login-deployments).
