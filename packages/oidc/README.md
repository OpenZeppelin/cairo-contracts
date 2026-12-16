## OIDC Recovery Verifier

> **Experimental.** In SNIP-36 Phase 1, only L2 consensus verifies the client proof.
> Do not use this for significant funds until the Starknet OS and L1 verify the proof in Phase 2.

`openzeppelin_oidc` provides the verifier and executor for
[OIDC recovery](../account/README.md#oidc-recovery). It has no Garaga dependency.
Account hosts use the shared ABI in `openzeppelin_interfaces::oidc_recovery`.

- `OidcRecoveryVerifier.prove_oidc_recovery` verifies an RS256 ID token for any issuer with
  an active registry key for the signed `kid`. Only the configured executor may call it.
  It emits one L2-to-L1 message to address zero attesting a key transition for one account.
- `ProverExecutor` is a keyless account for local SNIP-36 proving. Anyone can submit one
  `prove_oidc_recovery` call to a transaction-supplied target. It requires V3 or query V3,
  nonempty resource bounds, zero prices and zero tip. Execution requires caller address zero.
  The wallet sets the L2 gas amount to cover validation and execution.
- `openzeppelin_interfaces` defines `IOidcRecoveryVerifier`, `Rsa2048Modulus` and
  `IJwkRegistryReader`. The external registry implements `get_key(iss, kid) -> Rsa2048Modulus`
  and `revocation_count() -> u64`.

> **WARNING:** Prove recovery locally through the pinned executor. Never send
> `prove_oidc_recovery` calldata, which contains the user's ID token and pepper, to an RPC for
> submission, simulation or fee estimation: that discloses both directly. The first SNIP-36 proof
> mode has no zero-knowledge guarantee, so treat every recipient of the proof as potentially able
> to learn the token and pepper. That includes the payer, relayer and RPC the wallet chooses, and
> the gateway, mempool peers and consensus nodes the transaction propagates to. With the `email`
> scope, the token, and so the witness, also carries the user's e-mail address. The proof facts and
> the settled account state reveal neither.

### Trust model

- Roles: the wallet operator owns the Google OAuth client and its Google Cloud project, runs the
  pepper service and hosts the sign-in and signing origin. It may be one operator shared by many
  dApps, which integrate through its origin, or a single integrator with its own client and pepper
  service; both use the same classes. The registry administrator governs the issuer-key registry the
  verifier pins and is a separate role. An intact wallet gives a dApp no owner key, token or pepper.
- Recovery can replace the key that controls the entire account. Whoever can obtain a Google token
  for the original audience (OAuth client ID) with a nonce it chose, and the pepper, chooses the key
  a recovery binds. That includes the holder of the Google account or session and, wherever their
  flows can deliver such a token, every authorized origin and redirect URI of the OAuth client and
  every client in the same Google Cloud project (see below). Keep the client's origins and the
  project under the wallet operator's sole control. A compromised wallet build can obtain such a
  token when a user opens it. The wallet generates and keeps the new key itself, constructs the
  token nonce itself and accepts only OAuth responses bound to a sign-in it started. It never
  proves for a key or nonce supplied from outside: a dApp that supplied the key could supply the
  acceptance signature and become the owner, immediately on a keyless account, while the token and
  pepper never leave the wallet.
- The recovery delay protects only the queued, proof-based replacement of an installed key. A wallet
  build or origin that can use the stored owner key acts as the owner at once: it can transfer
  assets and call `set_public_key`, `cancel_recovery`, `set_verifier`, `retire_recovery` or
  `upgrade` without a token or delay. Canceling a recovery started through a compromised
  origin needs an independent alert and a copy of the key outside that origin.
- The identity commits to `aud`, which names the audience, not the OAuth client that requested the
  token. The verifier accepts an `azp` different from `aud`, and Google issues such tokens to OAuth
  clients in the same Google Cloud project as the audience. Every OAuth client in that project must
  therefore be controlled by the wallet operator.
- Recovery is as sound as L2 consensus verification of the SNIP-36 proof. The account checks
  membership of the expected message hash in the authenticated proof facts supplied by Starknet.
  Ethereum settlement of the resulting state does not independently verify the client proof in this
  deployment model. See the [SNIP-36
  proposal](https://community.starknet.io/t/snip-36-in-protocol-proof-verification/116123).
- The registry administrator, or anyone who can add a key or upgrade the registry, can start a
  proof-based recovery of an account whose verifier pins that registry, given the account's identity
  inputs and pepper. Where a delay applies, the installed owner can still cancel. A per-dApp
  deployment that reuses the shared verifier still trusts this administrator. Operate the registry
  through the registry administrator's multisig, with a timelock on key additions and on registry
  upgrades. Give a separate fast revoker the power to revoke only. Publish the registry
  administrator, the revoker, the timelock delay and the registry address to integrators.
- `get_key` returns only the modulus and the verifier fixes the exponent at 65537, so the registry
  must validate the provider's original JWK at ingestion: `kty` is `RSA`, the modulus is odd and
  exactly 2048 bits, and the exponent is exactly 65537. Both getters must be read-only, make no
  external call, and return the same value for every caller and transaction at a given committed
  state.
- The registry must maintain a monotonic global revocation epoch. An emergency revocation advances
  the epoch and bars that key material under every identifier. Proofs and queued recoveries made
  under the old epoch then fail on every account whose verifier reads that registry.
- Routine retirement leaves the epoch unchanged. It prevents new proofs against states where the key
  is inactive, but proofs made under the retired key still settle within their age and expiry bounds
  while the account state they bind is unchanged, and queued recoveries still finalize within their
  window. If retired key material is later found compromised, revoking it must still advance the
  epoch and bar the material under every identifier.
- Preserve the epoch, the record of revoked key material and past bindings across registry upgrades.
  Rebind an identifier that ever held a key to different key material only in a transaction that
  advances the epoch.
- The wallet operator must keep the original pepper available. Losing it prevents a fresh recovery
  sign-in for users who have lost their key, across the dApps served by that operator. A recovery
  already queued can still finalize with its queued key while its epoch, replaced key and window
  remain valid and the registry answers the epoch read, so check `pending_recovery()` before
  treating an account as unrecoverable. The pepper service sees the link between each identity it
  serves and its address. Settlement data alone does not identify the Google user.
- The OAuth client ID is part of every identity. Replacing it changes `aud` and therefore the
  identity commitment, so a user who has lost their Stark key cannot start a fresh recovery once
  tokens for the original audience cannot be obtained. A recovery already queued can still finalize
  as described for the pepper above. Keep the original audience usable for existing enrollments. If
  it must be retired, each owner should deploy a new account with the new identity, move the
  assets and retire recovery on the old account while they can still sign.
- The pepper service must release the pepper only for a separate sign-in whose nonce is `pepper-v1.`
  followed by a single-use challenge the service issued, never for the recovery sign-in. That pepper
  sign-in token cannot satisfy the recovery nonce check, so it cannot be used for recovery. This
  covers only that token: a separate recovery token disclosed to the service stays valid for the
  transition its nonce binds.

### Release gate

Deploy the registry and `ProverExecutor` first. The executor takes no arguments.
`OidcRecoveryVerifier.constructor(registry, executor)` stores both nonzero addresses for
the lifetime of the verifier. Check `registry()` and `executor()` after deployment.
Neither contract has an owner or upgrade path.

Pass `[identity, verifier]` to the account preset. The owner can select a new verifier
with `set_verifier`. Wallets need the original verifier to derive the counterfactual
account address. See [Social login deployments](../../RELEASING.md#social-login-deployments).

The registry starts with Google only. Adding an issuer is a registry operation. Before
adding a provider, the registry administrator must verify that it returns the requested
`nonce` verbatim, uses RSA-2048 with exponent 65537 and keeps `sub` stable for each OAuth
client. Apple's `sub` changes when an app moves to another developer team. Test real tokens
against the [token profile](#token-profile) or users may be locked out. Exclude providers
whose operators can mint tokens for arbitrary users, including IAM tenants such as Auth0
or Cognito. Emergency revocation must advance the global epoch.

### Wire profile V1

`prove_oidc_recovery(header_b64, payload_b64, signature_with_hint, pepper, account, generation,
recovery_nonce, current_key, new_key, anchor, blinder)`:

- `header_b64` and `payload_b64` are the first two segments of the token, exactly as issued.
- `signature_with_hint` uses Garaga's `RSA2048SignatureWithHint` layout of 864 felts. It contains the
  signature, expected message and 17 quotient and remainder pairs. Each value uses 24 limbs of
  96 bits, low to high. Garaga 1.1.0's `rsa2048Sha256CalldataBuilder(signature, messageBytes,
  modulus, false)` appends the signed message as a Cairo `ByteArray`. Build `messageBytes` from
  the exact segments joined with `.` and pass only the first 864 felts of the builder output.
  Before building it, require the token's third segment to be canonical unpadded base64url that
  decodes to exactly 256 bytes, and convert those bytes, leading zero bytes included, to the
  signature integer. The integer witness does not carry the wire length, so the verifier cannot
  check it.
- `anchor` is zero when `recovery_state()` reports `anchor_block == 0`. Otherwise use the
  hash of that block. Settlement requires that hash to be available and nonzero.

`H` is Cairo `poseidon_hash_span` and `B` is Cairo `ByteArray` serialization. For lookup and identity,
normalize `accounts.google.com` to `https://accounts.google.com` and preserve all other issuers
verbatim. The pepper service must return the same nonzero, unpredictable pepper for each
canonical `(iss, aud, sub)` across devices. With a service-wide pepper, any user who learns it
can link other known Google subjects to their onchain identity commitments.

| Value | Definition |
| --- | --- |
| Identity | `H(B(iss) ++ B(aud) ++ B(sub) ++ [pepper])`, which must be nonzero |
| Nonce claim | Canonical hex of `H(['OZ_OIDC_NONCE_V1', chain_id, account, generation, recovery_nonce, current_key, new_key, anchor, blinder])`. Use `0x`, lowercase digits and no leading zeros. Zero is `0x0`. `blinder` is a fresh, secret, random nonzero value for each new authorization. |
| `valid_until` | `exp - exp % 900` in seconds. Settlement requires `block_timestamp < valid_until`. |
| Message payload | `['OZ_OIDC_REC_V1', chain_id, account, identity, generation, recovery_nonce, current_key, new_key, anchor, valid_until, revocation_epoch]` |
| Expected proof fact | `H([verifier, 0, 11] ++ payload)` for the account's current verifier, zero recipient and 11-felt payload |
| Recovery acceptance | Stark signature `[r, s]` from `new_key` over `H(['OZ_OIDC_ACCEPT_V1', chain_id, account, generation, recovery_nonce, current_key, new_key])` |

The account expects a SNIP-36 envelope ordered as `proof_version`, `program_variant`,
`program_hash`, `output_version`, `base_block`, `base_block_hash`, `config_hash`, `message_hashes`.
The base block is a `u64` and message hashes are a length-prefixed `Span<felt252>`. The other
fields are felts. The program variant must be `VIRTUAL_SNOS` and the output version must be
`VIRTUAL_SNOS0`. The protocol admits only proof version `PROOF1` or `PROOF2`, an allowlisted
program hash, the virtual OS config hash and a base block at least ten blocks old whose hash it
checks; the account leaves those checks to the protocol. Attach both the client proof and its
proof facts to the payer's settlement invoke.

### Token profile

- Both segments are canonical unpadded base64url, the header at most 512 decoded bytes and the
  payload at most 2048, and decode to valid UTF-8 (RFC 3629).
- Each is one compact JSON object (no whitespace between tokens, no trailing bytes) with
  unescaped member names. Claims are read only from the top-level object, and each claim the
  verifier reads appears there at most once. Every other member is skipped as validated JSON and
  may repeat a name; skipped members may nest objects and arrays to depth 4 (the top-level object
  is depth 0). Objects and arrays have no member or element limit beyond the segment size.
- Header: `alg` is `RS256`, `kid` is a 1 to 128 byte unescaped string, `crit` is rejected and no
  value is nested.
- Payload requires `iss`, `aud`, `sub`, `nonce`, `exp` and `iat`. `iss` must be 1 to 120 bytes
  of printable ASCII without spaces (`0x21` through `0x7e`). Claim strings must be unescaped.
  `aud` (at most 512 bytes), `sub` (at most 255 bytes) and optional `azp` are nonempty printable
  ASCII. `exp`, `iat` and optional `nbf` are unsigned decimal `u64` without leading zeros, with
  `iat < exp` and `nbf <= iat` when present. This orders the issuer's times only: settlement
  checks the block timestamp against the coarse expiry and not against `nbf`. The identity commits
  to `aud`. The verifier checks
  the shape of `azp` and imposes no client allowlist, so a client in the audience's Google Cloud
  project can obtain tokens it accepts (see the trust model).
- The modulus is odd and exactly 2048 bits, and the exponent is 65537.

The verifier uses `iss`, `aud`, `sub`, `nonce`, `exp` and `iat`, and optionally `azp` and `nbf`.
Google's OpenID Connect guide requires the scope to begin with `openid` and include `profile`,
`email` or both. Request `openid email` for the recovery sign-in and do not request `profile`:
`profile` adds name and picture claims, for which Google's pages state no length limit, and a
payload over 2048 bytes fails with `BOUND_EXCEEDED`. Google documents `sub` as at most 255 ASCII
characters.

### Errors

| Error | Cause |
| --- | --- |
| `ZERO_REGISTRY`, `ZERO_EXECUTOR` | Zero registry or executor address at deployment |
| `INVALID_CALLER` | Caller is not the pinned executor |
| `BOUND_EXCEEDED` | A segment, `kid`, `aud`, `sub` or the nesting depth exceeds its bound |
| `B64_BAD_LENGTH`, `B64_BAD_CHAR` | Segment length, unused bits or alphabet not canonical base64url |
| `BAD_UTF8` | Decoded segment is not valid UTF-8 |
| `BAD_HEADER` | Malformed header, wrong `alg`, empty, missing or repeated `kid`, repeated `alg`, or a `crit` member |
| `BAD_PAYLOAD` | Malformed payload JSON, a repeated `iss`, `aud`, `sub`, `nonce`, `exp`, `iat`, `nbf` or `azp`, invalid claim encoding or `iat >= exp` |
| `NOT_FLAT` | Nested header value or nested consumed payload claim |
| `MISSING_CLAIM` | A required claim is absent |
| `BAD_ISSUER` | Parsed `iss` is empty, exceeds 120 bytes or contains a byte outside `0x21` through `0x7e` |
| `BAD_AZP`, `BAD_NBF` | Invalid `azp` string or `nbf` after `iat` |
| `UNKNOWN_KID` | Registry ABI requires this for an unknown or inactive key |
| `BAD_RSA_HINT` | Witness is not exactly one well-formed `RSA2048SignatureWithHint` |
| `BAD_SIGNATURE` | Witness does not prove a valid signature, or the modulus is malformed |
| `NONCE_MISMATCH` | `nonce` claim differs from the canonical nonce for the arguments |
| `ZERO_PEPPER`, `ZERO_IDENTITY` | Zero pepper or identity |

The executor uses the following errors.

| Error | Cause |
| --- | --- |
| `ONE_CALL_ONLY` | Call count differs from one |
| `PROVE_OIDC_RECOVERY_ONLY` | The call has a different selector |
| `V3_ONLY` | Transaction version is neither V3 nor query V3 |
| `NO_BOUNDS` | Resource bounds are empty |
| `NO_TIP` | Tip is nonzero |
| `VIRTUAL_ONLY` | A resource price is nonzero |
| `DIRECT_ONLY` | Execution caller is nonzero |

### Prover compatibility

The [local regression check](src/tests/common.cairo) limits execution to 80% of the virtual
OS cap of 1,110,000,000 Sierra gas. With `snforge` 0.64.0 `--tracked-resource cairo-steps`,
a signed token of typical size took 1,090,043 steps in a test that checks its valid signature
and then rejects its nonce. The bounds test took 5,588,332 steps for the largest accepted token
and two tokens rejected over the bounds.
Both counts cover whole tests including setup and exclude virtual OS overhead.

The typical test already exceeds the small-proof circuit's trace size of `2^20` (1,048,576).
Plan for the large-proof path until a real prover run measures a single proof, including virtual
OS overhead, and sets the step budget.

The verifier checks RSA reductions with field arithmetic. The 24-felt modulus and 864-felt
witness retain Garaga's wire layout. To inspect builtins, compile the release classes with
`universal-sierra-compiler compile-contract`. `prove_oidc_recovery` uses `range_check` and
`poseidon`. The verifier getters and both executor entry points use only `range_check`.

### Tests and vectors

The [integration tests](src/tests/test_integration.cairo) deploy the executor, verifier,
registry fixture and account preset. They inject the resulting message hash into proof facts
to exercise first installation and delayed recovery.
The [interface tests](../interfaces/src/tests/test_oidc_recovery.cairo) check the interface ID
and the serialized field order of both recovery views.

The [test vectors](tests/vectors/README.md) and their manifest are checked in. CI regenerates
them and checks for changes. See the [regeneration instructions](../../CONTRIBUTING.md#oidc-verification-sources)
when changing a fixture or the unrolled RSA product.

To cross-check the vectors manually against independent implementations, run these scripts from
`packages/oidc` with Node.js 24 and `NODE_PATH` pointing to an existing `node_modules` directory.

```sh
NODE_PATH=<node_modules with @scure/starknet@1.1.0> node tests/scripts/check_wire.cjs
NODE_PATH=<node_modules with garaga@1.1.0> node tests/scripts/check_garaga_hint.cjs
```

### Attribution

The RSA verification, the executor and the byte extraction are derived from the
[Social-Account prototype](https://github.com/keep-starknet-strange/Social-Account/tree/e1681348afbf5fc55ea410ea7ef93e1df575e969)
by Keep Starknet Strange, whose identity formula, hint format and executor restrictions this package keeps. The prototype
is distributed under the following license:

```text
MIT License

Copyright (c) 2026 Keep Starknet Strange

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
