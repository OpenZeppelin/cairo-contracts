# OIDC test vectors

The `.txt` vectors and their `.generated` manifest are checked in, so the OIDC tests can run
directly after checkout. When changing a fixture, edit the inputs in
[`generate_vectors.py`](../scripts/generate_vectors.py) and regenerate from the repository root.

```sh
python3 packages/oidc/tests/scripts/generate_vectors.py
git status --short packages/oidc/tests/vectors
```

Review and include the regenerated files with your changes. CI reruns the generator and fails
on any diff or untracked file in this directory.

The script uses only the Python 3 standard library. It derives every fixture from public,
test-only RSA keys and fixed inputs: the signed tokens, their 864-felt RSA witnesses, the moduli
and the V1 wire vectors that the tests under `src/tests` load by name. It writes the filenames
in sorted order to `.generated`. Each run removes only files that the previous manifest listed
and the generator no longer produces.

Each `.txt` file holds one felt per line as `0x`-prefixed lowercase hex, the format
`snforge_std::fs::read_txt` reads, so the files carry no header of their own. A token file is the
Cairo serialization of the header and payload segments as `ByteArray`s followed by the
length-prefixed witness. A wire file holds the nonce, the message sender, recipient and payload
length, the 11 payload words and the expected fact.

The Google fixtures use both issuer spellings and share the HTTPS form for identity and key
lookup. The `example` token uses `https://issuer.example` and its own test key with the same
`kid` as `initial`. The two tokens share the audience, subject and pepper. Their identities
differ in `initial_wire` and `example_wire` because the issuer is part of the identity hash.

The Cairo tests run the signed tokens through the verifier, check the malformed-padding signature
through RSA verification directly, and compare the wire vectors with independently computed hashes.
See the [package README](../../README.md#tests-and-vectors) for the two manual cross-checks.
