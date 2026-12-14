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

`OidcRecoveryComponent` consumes a [V1 recovery proof fact](../oidc/README.md#wire-profile-v1) and
a two-felt signature from the proposed Stark key. Anyone can submit `recover_owner` with those
authorizations. First installation and zero-delay recovery install the key immediately. A delayed
recovery replaces any unfinalized queued entry, even one past its `ready_at` or `expires_at`, and
starts a fresh delay: `recover_owner` checks the proof against live state, so an existing entry
never blocks a fresh proof. A replacement emits `OidcRecoveryCanceled` and then
`OidcRecoveryQueued` in the same transaction; an owner cancellation that clears a queued entry emits
`OidcRecoveryCanceled` alone. Anyone can call `finalize_recovery` with the queued key at any time from `ready_at` through
`expires_at`, inclusive, while the generation and verifier epoch are current. Finalization needs no
fresh proof or token.

`recovery_state()` returns `(identity, generation, recovery_nonce, anchor_block)`.
`pending_recovery()` returns `(new_key, ready_at, expires_at, epoch)`, with four zeros for an empty
queue. Expired and revoked entries remain visible until cleared or replaced. Compare the entry with
the block timestamp and the verifier's `revocation_epoch()` at the same block.

An accepted `recover_owner`, `cancel_recovery()`, `retire_recovery()` and a host's class replacement
each increase the recovery nonce by one. Each owner-key change (an immediate recovery, a
finalization or a manual rotation) increases the generation by one. A finalization or a manual
rotation leaves the nonce unchanged; an immediate recovery is an accepted `recover_owner`, so it
increases both.
All of them set the anchor block to the current block. `OidcRecoveryCanceled` is emitted whenever
any of these clears a queued entry, except finalization, so a manual rotation can emit it while
advancing only the generation. Do not infer the nonce from events: read the next nonce, generation
and anchor block from `recovery_state()`. The revocation epoch belongs to the verifier's registry:
proofs and queued entries made under an older epoch fail.

The owner can send self-calls to `cancel_recovery` or `retire_recovery`. Cancellation clears the
queue and invalidates outstanding proofs even when the queue is empty. The same owner key and
generation stay installed. Retirement also clears the identity permanently under a compatible class.
Manual key rotation uses the standard account ownership-acceptance signature, clears the queue and
advances the generation. An unused SRC9 authorization signed by a displaced key may become
executable again if that key is reinstalled and its caller, execution-window, nonce and signature
checks still pass. See the [trust model](../oidc/README.md#trust-model) before enabling recovery.

The wallet generates and keeps the new key itself, constructs the recovery nonce itself and accepts
only OAuth responses bound to a sign-in it started. It never proves for a key or nonce supplied from
outside: a dApp that supplied the key could also supply the acceptance signature and become the
owner, immediately on a keyless account, while the token and pepper never leave the wallet.

The owner key signs every request with full authority, including owner management. A wallet that
signs requests for dApps, whether shared across dApps or run by a single integrator, must never sign
a raw or opaque hash for a dApp. It must refuse dApp-originated invokes and SRC9 outside executions
that call the account itself for `set_public_key`, `setPublicKey`, `cancel_recovery`,
`retire_recovery` or `upgrade`, including nested calls and SNIP-12 typed data shaped as an SRC9
message. Session keys are not part of this library yet; per-transaction signing works without them.

#### Preset

`OidcRecoveryAccountUpgradeable` combines Stark-curve signing, SRC9 v2 outside execution and owner
recovery. The canonical address is the wallet's rule: a UDC deployment with the identity as the
salt and sole constructor argument and `not_from_zero = false`. The contracts do not enforce the
salt. Derive and check the canonical address under every published enrollment class, including
classes retired from new enrollment. The address does not depend on the deployer, so anyone can
deploy the preset for a known identity, and such a deployment starts without a key. Use an
account that has an installed key. Otherwise install the first key under the single currently
active class: resume at its canonical address if an ownerless account with matching identity,
zero counters and anchor, and an empty queue is there, or deploy one. Ignore ownerless accounts
under other classes; anyone can create them. The enrollment class hash is
part of the address derivation. The preset starts with key zero and has no `__validate_deploy__`
entry point. Native transaction and SRC9 validation require an installed key.

A payer the wallet chooses can deploy and call `recover_owner` in one invoke carrying the SNIP-36
proof and its facts. The first key installs immediately. Later recoveries wait 48 hours and can be
finalized during the following seven days, including both endpoints. The proof base block can be at
most 1,000 blocks old when the recovery transaction executes, so leave time for inclusion.
The delay protects only this queued path. Monitor
`OidcRecoveryQueued` with an alert the signing origin does not control, so an owner with a copy of
the key outside that origin can cancel an unexpected recovery before it finalizes.

The owner can upgrade through an authorized self-call. The preset clears the queue, advances
the recovery nonce and updates the anchor before replacing its class. A zero class hash reverts
with `Class hash cannot be zero`. Upgrade to compatible classes that preserve the signer and
recovery storage and enforce the same host requirements. The class enrolls only at deployment.
An account that never enrolled under a compatible recovery class keeps identity zero when
upgraded into it, so `recover_owner` fails with `OidcRecovery: retired` and `IOidcRecovery` is not
registered, and it signs only with a key the previous class left in `Account_public_key`, which
`EthAccountUpgradeable` does not use. Do not upgrade an account class without compatible
recovery state into `OidcRecoveryAccountUpgradeable`. An account that returns from a compatible
recovery class keeps its enrollment.

The class fixes the verifier, the verifier fixes the registry and the executor, and the token profile, the proof-output markers and the maximum proof age are fixed with them. Only the owner key can move an account to another class:

| Change | Owner with the key | Owner without the key, nothing queued | Recovery already queued |
| --- | --- | --- | --- |
| The registry stops answering | Keeps signing and can upgrade to a class whose verifier uses another registry | Cannot recover | Cannot finalize: finalization reads the epoch through the verifier |
| The revoker advances the epoch | Unaffected | Proves again under the new epoch | Fails with `OidcRecovery: revoked`; queue it again with a new proof |
| The verifier, the executor or the token profile must change | Upgrades to a class that pins the replacement | Can recover only while the pinned verifier and executor still accept its token | Finalizes while the registry answers |
| The network changes the proof-output markers or stops accepting the V1 proofs | Unaffected | Cannot recover on this class | Finalizes while the registry answers |
| Proving takes longer than the maximum proof age allows | Can upgrade to a class with a longer limit | Cannot recover | Unaffected |
| The OAuth client, the pepper or the hosted origin is lost | Keeps signing; after losing the origin, only with an independent copy of the key or another signing path | Cannot start a recovery | Finalizes while the registry answers |

A queued recovery finalizes only while its epoch, generation and window stay valid. No contract mechanism restores recovery for an owner without the key. Announce such a change early enough for owners who can still sign to upgrade or export their key.

The preset exposes
[`OidcRecoveryAccountUpgradeableABI`](../presets/src/interfaces/oidc_recovery_account.cairo),
including `IOidcRecovery`. See the [trust model](../oidc/README.md#trust-model) and
[release gate](../../RELEASING.md#social-login-deployments).

#### Custom accounts

- Compose `AccountComponent`, `SRC5Component` and `OidcRecoveryComponent`. In the constructor,
  call `account.initializer(0)` and `oidc_recovery.initializer(identity)` once with a nonzero
  identity. The latter registers `IOIDC_RECOVERY_ID` with SRC5 and reverts with
  `OidcRecovery: initialized` once an identity was enrolled or retired or the owner generation
  or recovery nonce advanced. Use block numbers above zero for
  activation because zero is the uninitialized anchor sentinel.
- Embed `OidcRecoveryImpl`, `PublicKeyImpl` and `PublicKeyCamelImpl` from `OidcRecoveryComponent`.
  Use the individual native account implementations for validation and execution. Keep the native
  key setters, `AccountMixinImpl`, and direct calls to `AccountComponent::_set_public_key` out of
  the host, so every owner change advances the generation and updates the freshness anchor. On
  Scarb 2.21.0, embedding a native setter or getter impl next to the component's fails to compile
  with a duplicate entry point; embedding it instead of the component's compiles, so this remains
  a requirement on the host.
- Implement `ImmutableConfig` with a qualified, fixed verifier. The configuration check rejects only
  a zero verifier, a delay above `2^32` seconds, a finalization window of zero or above `2^32`
  seconds and a maximum proof age below ten blocks. Those bounds are not deployment guidance: a
  one-second window can fall between two blocks, and a ten-block proof age leaves a single eligible
  inclusion height, so either can leave a user who lost their key unable to recover. Size both for
  the target network's block cadence, proving time and submission latency before declaring the
  class; the preset's seven-day window and 1,000-block proof age are the reference. Preserve the
  eight `OidcRecovery_*` storage fields and their types in compatible classes.
- Restrict owner management to owner-authorized self-calls. Bind any delegated authority to the
  owner generation and prevent it from reaching owner management or class replacement, including
  through self-calls. Route OIDC recovery storage writes through the component. Before every class
  replacement, call `_invalidate_authorizations()` and emit `Upgraded` on success.

#### Recovery errors

| Error constant | Revert reason | Condition |
| --- | --- | --- |
| `RECOVERY_RETIRED` | `OidcRecovery: retired` | Recovery or retirement after retirement |
| `INVALID_IDENTITY` | `OidcRecovery: invalid identity` | Zero identity at enrollment |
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
| `STALE_PENDING_RECOVERY` | `OidcRecovery: stale pending` | Live owner generation differs from the queued generation |
| `ANCHOR_NOT_AVAILABLE` | `OidcRecovery: anchor missing` | Stored anchor block hash is unavailable or zero |
| `INVALID_CONFIG` | `OidcRecovery: invalid config` | Immutable configuration violates the enrollment bounds |
| `ALREADY_INITIALIZED` | `OidcRecovery: initialized` | Initializer called after enrollment, retirement, a key rotation or a recovery nonce advance |

Owner actions can also revert with `Account: unauthorized`. Manual rotation uses
`Account: invalid signature` for a failed ownership-acceptance check. Epoch read failures and
checked arithmetic overflows revert the operation. See the [verifier errors](../oidc/README.md#errors)
for failures while proving.
