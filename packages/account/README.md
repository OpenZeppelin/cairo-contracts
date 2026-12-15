## Account

> **NOTE:** This document is better viewed at [https://docs.openzeppelin.com/contracts-cairo/api/account](https://docs.openzeppelin.com/contracts-cairo/3.x/api/account)

This crate provides components for building account contracts that interact with the network.

- `AccountComponent` validates transactions from signatures over the
  [STARK Curve](https://docs.starknet.io/architecture-and-concepts/cryptography/#the_stark_curve).

- `EthAccountComponent` validates transactions from signatures over the
  [Secp256k1 curve](https://en.bitcoin.it/wiki/Secp256k1).

- `MultisigAccountComponent` validates transactions when a configured quorum of registered
  STARK-curve signers authorizes the same hash.

- `Falcon512AccountComponent` provides felt-array public-key management and account behavior for
  canonical Falcon-512 public keys. It is generic over `Falcon512SignatureVerifier` and supports
  two supplied SHAKE-256 strategies:

  - `Falcon512ShakeVerifier` validates a 60-felt signature containing a verifier-checked
    polynomial-product hint to reduce on-chain execution cost.

  - `Falcon512ShakeDirectVerifier` validates a 31-felt signature and recomputes the polynomial
    product on-chain.

Choose the hint strategy for lower execution cost, or the direct strategy for shorter signatures
and signing tools that do not generate a product hint.

> **WARNING:** The supplied Falcon verifiers target the verification relation and SHAKE-256
> hash-to-point from the FALCON submission selected by NIST. Their public-key and signature
> encodings are contract-specific, and they are not FN-DSA (FIPS 206) implementations.

The Falcon component implements invoke, declare, and deploy-account validation,
signature validation, and owner-authorized felt-array public-key management. Contracts embed it
with `SRC5Component` and one of the supplied verifier strategies. Ready-to-deploy variants with
SRC9 outside execution and class upgrades are provided by the `openzeppelin_presets` package.
Use the same verifier strategy for initialization and every embedded account implementation.
Call the initializer only from the constructor; like the other account components, it has no
reinitialization guard.

### Key and signature encoding

Public keys contain 512 canonical residues in `[0, 12289)` in the verifier's **NTT evaluation
order**, packed into 29 felts. A coefficient-domain Falcon public key must be transformed before
packing. The supplied strategies reject the all-zero key at initialization and rotation as an
uninitialized-key guard, not a weak-key check: any other canonical encoding passes. Canonical
packing alone does not prove that a key is usable or that its secret key is known. Verify a
signature with the intended key before deployment, especially when deploying through a
constructor without deploy-account validation.

The evaluation points are `(r, 12289 - r)` for each root `r` in the degree-512
[forward root table](src/falcon_512/ntt/roots_felt.cairo), in table order.

Each full packed felt holds 18 residues: nine base-12289 digits in its low 128 bits and nine in
its high 128 bits, least-significant digit first within each limb. The last felt holds eight
digits in the low limb and zero in the high limb. Both full limbs must be below `12289^9`, and
the final limb must be below `12289^8`.

The direct signature is `pack(s1) || salt_a || salt_b` (31 felts). The hint signature appends
`pack(s1 * h mod (x^512 + 1, 12289))` (60 felts). Signature polynomials use coefficient order,
with negative coefficients represented modulo 12289. Each salt felt encodes 20 bytes in
little-endian order. SHAKE-256 absorbs `salt_a[20 LE] || salt_b[20 LE] || message_hash[32 LE]`;
its output is read as big-endian 16-bit words, discarding words at least 61445 and reducing the
others modulo 12289 until 512 coefficients are available.

The two signature layouts authenticate the same message: removing a valid hint signature's
29-felt product suffix gives a direct signature. Do not use signature bytes as a unique message ID.

### Key rotation

Falcon accounts support owner-authorized key rotation by executing a self-call to
`set_public_key` or `setPublicKey`. As with the STARK-curve and Secp256k1 accounts, the
current key authorizes the outer account transaction and the new key signs a
domain-separated ownership-acceptance message. Rotation keeps the same account address.
Because the current key authorizes the outer transaction, rotating a lost or unavailable key
requires an independent recovery mechanism. The upgradeable presets can adopt verifier changes at
the same account address through a self-authorized class upgrade.

> **WARNING:** Class upgrades preserve storage and do not run the target constructor. The two
> Falcon presets share a compatible key layout; `AccountUpgradeable` and `EthAccountUpgradeable`
> use different layouts. A plain upgrade between these account types can leave the account unable
> to validate transactions. Migrate to Falcon with the atomic sequence below; other migration paths
> require separate verification.
> Upgrades without migration must preserve the key layout and its verifier's interpretation.

To migrate `AccountUpgradeable` or `EthAccountUpgradeable` to either Falcon preset, submit both
self-calls in one transaction. Call `upgrade` with the declared Falcon class, then `set_public_key`
with the Falcon key and its ownership-acceptance signature. The existing key authorizes the outer
transaction; the second call runs the Falcon implementation and checks acceptance by the new key.
If acceptance fails, the class replacement is reverted as well.

Use the Falcon setter's calldata encoding and the target variant's signature layout. On a first
migration, the acceptance message uses `poseidon_hash_span([])` as the current-owner GUID because
Falcon key storage is empty, rather than the Standard or Eth owner GUID. If the account previously
used Falcon, derive that GUID from its stored Falcon key. Keep both calls in the same transaction
so the account can validate subsequent transactions with the new key.

Ownership acceptance follows the existing account protocol: the proof binds the account address
and current-owner GUID, not a chain ID, nonce, or expiry. The current owner must still authorize
every rotation; acceptance proofs are not one-time authorizations.

### Build profile

Build deployable Falcon preset artifacts from this repository with
`scarb --release build -p openzeppelin_presets`. The workspace dev profile produces Falcon Sierra
artifacts that cannot be lowered to CASM. Only the workspace's `target/release` Falcon preset
artifacts are suitable for declaration. A consuming project that embeds the component must
likewise use a declaration profile with inlining enabled.

The `openzeppelin_corelib_imports` dependency exposes internal, unstable Cairo APIs through an
edition-2023 compatibility package. Compiler upgrades require rebuilding, testing, and checking
resource limits again. A successful local build does not verify a public network's supported
Sierra version or permitted libfuncs.

### Validation resources

With Scarb 2.18.0 and Starknet Foundry 0.64.0, the reference-vector transaction validations use
approximately 32 million Sierra gas for the hint strategy and 44 million for direct. Against
Starknet's [documented 100 million validation-gas limit](https://docs.starknet.io/learn/cheatsheets/chain-info),
that leaves roughly 68% and 56% headroom for these vectors. These measurements are not worst-case
bounds or public-network deployment checks. Measure the complete validation path when adding
guardians, multisignature logic, or other account features, and recheck after compiler or network
gas-schedule changes. SHAKE rejection sampling makes verification cost input-dependent.

Transactions that fail validation are rejected without charging the sender. Well-formed invalid
signatures can still require substantial verification work; operators should account for this in
mempool admission and rate-limiting policies.

### Multisig signatures

`MultisigAccountComponent` accepts the canonical felt-array encoding
`[1, n, public_key_1, r_1, s_1, ..., public_key_n, r_n, s_n]`. The first felt is the signature
format version, and `n` is the number of signer records that follow. Signer public keys must be
strictly increasing, which makes every signer distinct, and every `(r, s)` pair must be a valid
STARK-curve signature for the same hash from its associated registered signer. The encoding is
the Serde layout of a version felt followed by an array of `[public_key, r, s]` records, so
standard calldata serialization produces it.

A signature is valid when its header matches the encoded records and every supplied record is
valid. The record count `n` must be at least the quorum and no greater than either the registered
signer count or `MAX_QUORUM` (32).
`is_valid_signature` returns `starknet::VALIDATED` for a valid signature and `0` otherwise. The
`invoke`, `declare`, and `deploy_account` validation entry points return `starknet::VALIDATED` for
a valid signature and revert when validation fails.

Signature validation verifies every supplied signer record, so its execution cost grows linearly
with `n`. Callers can minimize validation work by supplying the smallest valid signer quorum.
Both the quorum and the signature record count are capped at `MAX_QUORUM` to limit validation
work. The signer set itself is not capped.

With Scarb 2.18.0 and Starknet Foundry 0.64.0, the 32-record reference-vector transaction
validation uses approximately 4.7 million L2 gas, compared with the
[100 million validation-gas limit](https://docs.starknet.io/learn/cheatsheets/chain-info).
This measurement uses a matching deployment and signature-setup baseline; it is not a worst-case
bound or a public-network deployment check. Recheck the complete validation path after adding
account features or changing the compiler or network gas schedule.

Signer additions, removals, replacements, and quorum changes accept calls only from the account
itself. The current quorum can therefore manage the account configuration through an authorized
account transaction. The governance multisig coordinates proposals and confirmations, while
`MultisigAccountComponent` authenticates account transactions during SRC6 validation.

Added keys are checked for being non-zero and on the STARK curve, without requiring proof of
private-key possession. Keep the quorum reachable when rotating keys: add the
new key first, confirm that it can sign, for example through `is_valid_signature`, and remove the
old key afterwards. On an account whose quorum equals its signer count, replacing a key with an
unusable one cannot be undone.

### Multisig security considerations

- A valid bundle is not unique. For `0 < s < ORDER`, `(r, ORDER - s)` also verifies, where `ORDER`
  is the STARK-curve subgroup order. A relayer can also drop surplus records while keeping `n`
  at or above the quorum. Do not use signature bytes as an identifier.
- One invalid record rejects the whole bundle, so verify partial signatures off-chain before
  aggregating them.
- `is_valid_signature` checks a raw hash. Another account can accept the same bundle if its
  signer set and quorum accept those records. Use SNIP-12 message hashes bound to the account
  address for off-chain authorizations.
- To cancel a pending SRC9 outside execution, the quorum can sign and submit an empty outside
  execution with the same nonce and a valid caller and time window. The cancellation must
  execute first: it consumes the nonce, so the pending execution fails with `duplicated nonce`.
  An invalid cancellation signature reverts without consuming the nonce.

### Interfaces

- [`ISRC6`](https://docs.openzeppelin.com/contracts-cairo/3.x/api/account#ISRC6)
- [`IFeltArrayDeployable`](../interfaces/src/account/accounts.cairo)
- [`IFeltArrayPublicKey`](../interfaces/src/account/accounts.cairo)
- [`IFeltArrayPublicKeyCamel`](../interfaces/src/account/accounts.cairo)
- [`IMultisigAccount`](../interfaces/src/account/accounts.cairo)
- [`IMultisigDeployable`](../interfaces/src/account/accounts.cairo)
- [`ISRC9_V2`](https://docs.openzeppelin.com/contracts-cairo/3.x/api/account#ISRC9_V2)
- [`IOidcRecovery`](../interfaces/src/account/oidc_recovery.cairo)

### Components

- [`AccountComponent`](https://docs.openzeppelin.com/contracts-cairo/3.x/api/account#AccountComponent)
- [`EthAccountComponent`](https://docs.openzeppelin.com/contracts-cairo/3.x/api/account#EthAccountComponent)
- [`Falcon512AccountComponent`](src/falcon_512/account.cairo)
- [`MultisigAccountComponent`](src/multisig_account/multisig_account.cairo)
- [`SRC9Component`](https://docs.openzeppelin.com/contracts-cairo/3.x/api/account#SRC9Component)
- [`OidcRecoveryComponent`](src/extensions/oidc_recovery/oidc_recovery.cairo)

### OIDC recovery

> **Experimental.** In SNIP-36 Phase 1, only L2 consensus verifies the client proof.
> Do not use this for significant funds until the Starknet OS and L1 verify the proof in Phase 2.

Anyone can call `recover_owner` with a [V1 proof fact](../oidc/README.md#wire-profile-v1) and
the proposed Stark key's two-felt acceptance signature. `OidcRecoveryComponent` installs the
first key immediately. For an installed owner, a zero delay makes replacement immediate.
Otherwise a fresh authorization replaces any queued entry, even a ready or expired one, and
starts the full delay again.

Anyone can call `finalize_recovery(new_key)` from `ready_at` through `expires_at` inclusive
while the live key equals `replaced_key` and the registry epoch matches. No new proof or token
is needed. Expired and revoked entries remain visible until cleared or replaced.

Events show every change. Read the views for current values at the same block.

- `recovery_state()` returns `RecoveryState { identity, verifier, generation, recovery_nonce, anchor_block }`.
- `pending_recovery()` returns `PendingRecovery { new_key, replaced_key, ready_at, expires_at, epoch }`.
  All five fields are zero for an empty queue. Compare the entry with `get_public_key()`, the
  block timestamp and the current verifier's `revocation_epoch()`.

Every owner change increments the generation. Each successful `recover_owner`,
`cancel_recovery`, `set_verifier`, `retire_recovery` or preset upgrade increments the recovery
nonce. Both kinds of change set the anchor to the current block. Finalization and manual
rotation leave the nonce unchanged.

| Field | What it prevents |
| --- | --- |
| `generation` | Reuse of a recovery acceptance signature or generation-bound delegation from a previous ownership period, even if the displaced key returns (A → B → A). |
| `recovery_nonce` | Reuse of consumed or withdrawn recovery authorizations while the owner stays the same. It distinguishes invalidations in the same block, which share an anchor. |
| Anchor hash | Tokens issued in advance for predictable future counters. This relies on the transition block hash being unpredictable before the block closes. After a transition, proof settlement must wait ten blocks and depends on `get_block_hash`. |

Two Google sign-ins are needed because the pepper service requires a separate `pepper-v1.`
challenge. The second token authorizes recovery. State binding alone needs only one token.

The owner can make these self-calls. Each clears the queue, advances the nonce and updates
the anchor without changing the owner key or generation.

- `cancel_recovery()` invalidates outstanding authorizations even when the queue is empty.
- `set_verifier(new_verifier)` requires active recovery and a nonzero address. It stores the
  new verifier and emits `OidcVerifierChanged` with the indexed address.
- `retire_recovery()` permanently clears the identity.

Discarding an entry first emits `OidcRecoveryCanceled` with its indexed `new_key`.
`recover_owner` advances the nonce and emits `OidcOwnerRecovered` on installation or
`OidcRecoveryQueued` on queueing, including replacement. Finalization consumes the entry
without a cancellation.

Only `cancel_recovery` (even when empty), `set_verifier`, `retire_recovery` and preset upgrades
emit `OidcRecoveryInvalidated(recovery_nonce, anchor_block)`. An upgrade emits
`OidcRecoveryCanceled` if queued, then `OidcRecoveryInvalidated`, then `Upgraded`.

Manual rotation uses the standard account ownership-acceptance signature and clears the queue.
An unused SRC9 authorization signed by a displaced key may become executable again if that key
returns and the caller, execution-window, nonce and signature checks still pass.
See the [trust model](../oidc/README.md#trust-model) before enabling recovery.

The wallet generates and keeps the new key, computes the token nonce and accepts only responses
to sign-ins it started. A dApp that supplies a key can also supply its acceptance signature and
take control on first installation without learning the token or pepper.

The owner key carries full account authority. Refuse raw or opaque hashes and dApp requests
that reach `set_public_key`, `setPublicKey`, `cancel_recovery`, `set_verifier`, `retire_recovery`
or `upgrade` by self-call. Check nested calls and SRC9 outside executions, including SNIP-12 typed data.

#### Preset

The experimental `OidcRecoveryAccountUpgradeable` preset combines Stark-curve signing, SRC9 v2
and OIDC recovery. Its `constructor(identity, verifier)` stores both nonzero arguments and
starts with key zero. There is no `__validate_deploy__`. Native and SRC9 validation require
an installed key.

Deploy through the UDC with salt `identity`, `not_from_zero = false` and calldata
`[identity, verifier]`. Wallets must retain the enrollment class hash and **original verifier**
to derive the counterfactual address, even after `set_verifier`. Use the stored verifier for
proofs and epoch reads. The identity is immutable so wallets can discover the account without
an indexer. To change it, deploy a new account with the new identity, move the assets and
retire recovery on the old account.

Check every published enrollment class and verifier pair for an installed key. Anyone can
deploy at the canonical address. If no key is installed, use the active pair for first
installation. Resume only with matching identity and verifier, zero counters and anchor and
an empty queue. Ignore ownerless accounts under other pairs.

A payer can deploy and install the first key in one invoke. Later recoveries wait 48 hours
and can be finalized during the following seven days. Monitor `OidcRecoveryQueued` through
an independent alert so the owner can cancel an unexpected recovery before it finalizes.
The preset caps proof age (`MAX_PROOF_AGE_BLOCKS`) at 1,000 blocks at settlement, about 33
minutes at two seconds per block. Faster blocks shorten that time. The limit will be sized
from a measured end-to-end proving and settlement flow before release.

Only the owner can authorize an upgrade by self-call. Use compatible classes that preserve
signer and recovery storage. Upgrading into this class skips the constructor and cannot
enroll an existing account. Without prior enrollment, the identity and verifier are unset,
`IOidcRecovery` is unregistered and signing depends on `Account_public_key`. Do not upgrade
an account with incompatible signer or recovery storage into this preset.

**Proof-output version.** Recovery depends on the network continuing to support
`VIRTUAL_SNOS0`. If the network replaces this version, this class can no longer install a
first key or accept a new recovery. An installed owner can upgrade the account. An already
queued recovery can still finalize because it needs no proof. Without the key or a viable
queued recovery, funds may become permanently inaccessible. No administrator can migrate
the account.

| Change | Owner with the key | Owner without the key, nothing queued | Recovery already queued |
| --- | --- | --- | --- |
| Registry stops answering | Can select a verifier with another registry using `set_verifier` | Cannot recover | Cannot finalize without the epoch read |
| Revoker advances the epoch | Can still sign | Needs a new proof under the new epoch | Fails with `OidcRecovery: revoked`. Queue again with a new proof |
| Verifier, executor or token profile must change | Can select a compatible verifier with `set_verifier` | Depends on the current verifier, executor and token profile | Can finalize if the epoch remains available and unchanged |
| Network drops `VIRTUAL_SNOS0` or V1 proofs | Can upgrade to a compatible class | Cannot recover on this class | Can finalize without a proof |
| Proving exceeds the proof-age limit | Can upgrade to a class with a longer limit | Cannot recover within the limit | Proof age no longer matters |
| OAuth client, pepper or hosted origin is lost | Can sign if the key remains accessible | Cannot start a recovery | Can finalize without a new token |

Finalization always requires a matching live key and epoch within the inclusive window.
Changing the verifier or upgrading clears the queue. Announce changes while owners can still
sign to switch verifiers, upgrade or export their key.

The preset exposes
[`OidcRecoveryAccountUpgradeableABI`](../presets/src/interfaces/oidc_recovery_account.cairo),
including `IOidcRecovery`. See the [trust model](../oidc/README.md#trust-model) and
[release gate](../../RELEASING.md#social-login-deployments).

#### Custom accounts

- Compose `AccountComponent`, `SRC5Component` and `OidcRecoveryComponent`. In the constructor,
  call `account.initializer(0)` once, then `oidc_recovery.initializer(identity, verifier)`
  once with a nonzero identity and verifier. This registers `IOIDC_RECOVERY_ID` with SRC5.
  Reinitialization after enrollment, retirement, rotation or a nonce advance reverts with
  `OidcRecovery: initialized`. Activate after block zero, which denotes an unset anchor.
- Embed `OidcRecoveryImpl`, `PublicKeyImpl` and `PublicKeyCamelImpl` from `OidcRecoveryComponent`.
  Use the individual native account implementations for validation and execution. Keep the native
  key setters, `AccountMixinImpl` and direct account key writes out of the host. Component
  rotations clear the queue and advance the generation. Whatever public-key implementation
  the host embeds, finalization rejects a live key different from `replaced_key`. Rotations
  that bypass the component can leave the queue intact through A → B → A. The owner should
  cancel the entry explicitly in that case.
- Implement `ImmutableConfig` with a delay of 0 through `2^32` seconds, a finalization window
  of 1 through `2^32` seconds and a maximum proof age of at least ten blocks. Size these for
  block cadence, proving and submission latency. A one-second window can fall between blocks
  and a ten-block proof age leaves only one eligible height. Preserve the six `OidcRecovery_*`
  storage members and their packed layouts across compatible upgrades.
- Restrict owner management to owner-authorized self-calls. Bind any delegated authority to the
  owner generation and prevent it from reaching owner management or class replacement, including
  through self-calls. Route OIDC recovery storage writes through the component. Before every class
  replacement, call `_invalidate_authorizations()` and emit `Upgraded` on success.

#### Recovery errors

| Error constant | Revert reason | Condition |
| --- | --- | --- |
| `RECOVERY_RETIRED` | `OidcRecovery: retired` | Recovery, verifier change or retirement after retirement |
| `INVALID_IDENTITY` | `OidcRecovery: invalid identity` | Zero identity at enrollment |
| `INVALID_VERIFIER` | `OidcRecovery: invalid verifier` | Zero verifier at enrollment or in `set_verifier` |
| `INVALID_NEW_KEY` | `OidcRecovery: invalid new key` | Proposed key is zero or equals the current key |
| `NO_PROOF_FACTS` | `OidcRecovery: no proof facts` | Transaction proof-facts span is empty |
| `MALFORMED_PROOF_FACTS` | `OidcRecovery: malformed facts` | Envelope decoding, trailing data or marker check failed |
| `FACT_MISMATCH` | `OidcRecovery: fact mismatch` | No message hash matches the current state, arguments and live epoch |
| `TOKEN_EXPIRED` | `OidcRecovery: token expired` | Block time is at or after `valid_until` |
| `PROOF_TOO_OLD` | `OidcRecovery: proof too old` | Proof base block is in the future or exceeds the configured age |
| `INVALID_ACCEPTANCE` | `OidcRecovery: bad acceptance` | Proposed key or recovery acceptance signature failed validation |
| `NO_PENDING_RECOVERY` | `OidcRecovery: nothing pending` | Queue is empty or holds a different key |
| `RECOVERY_NOT_READY` | `OidcRecovery: not ready` | Block time precedes `ready_at` |
| `RECOVERY_EXPIRED` | `OidcRecovery: expired` | Block time is after `expires_at` |
| `REVOKED_SINCE_QUEUED` | `OidcRecovery: revoked` | Live verifier epoch differs from the queued epoch |
| `STALE_PENDING_RECOVERY` | `OidcRecovery: stale pending` | Live owner key differs from `replaced_key` |
| `ANCHOR_NOT_AVAILABLE` | `OidcRecovery: anchor missing` | Stored anchor block hash is unavailable or zero |
| `INVALID_CONFIG` | `OidcRecovery: invalid config` | Immutable configuration violates the enrollment bounds |
| `ALREADY_INITIALIZED` | `OidcRecovery: initialized` | Initializer called after enrollment, retirement, a key rotation or a recovery nonce advance |

Owner actions can also revert with `Account: unauthorized`. Manual rotation uses
`Account: invalid signature` for a failed ownership-acceptance check. Epoch read failures and
checked arithmetic overflows revert the operation. See the [verifier errors](../oidc/README.md#errors)
for failures while proving.
