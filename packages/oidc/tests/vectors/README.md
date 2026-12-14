# OIDC test vectors

The `.txt` files in this directory are generated, not committed. Generate them before running the
OIDC tests:

```sh
python3 packages/oidc/tests/scripts/generate_vectors.py
```

Without them, every test that loads a vector fails with `"No such file or directory (os error 2)"`,
which tests that expect a panic report as their actual panic data.

The script uses only the Python 3 standard library. It derives every fixture from public,
test-only RSA keys and fixed inputs: the signed tokens, their 864-felt RSA witnesses, the moduli
and the V1 wire vectors that the tests under `src/tests` load by name. It is deterministic and
idempotent. It lists the files it writes in `.generated` and, on the next run, deletes the listed
files it no longer produces; it leaves every other file alone.

Each file holds one felt per line as `0x`-prefixed lowercase hex, the format
`snforge_std::fs::read_txt` reads, so the files carry no header of their own. A token file is the
Cairo serialization of the header and payload segments as `ByteArray`s followed by the
length-prefixed witness. A wire file holds the nonce, the message sender, recipient and payload
length, the 11 payload words and the expected fact.

Nothing pins the files except the tests themselves: they run the signed tokens through the
verifier, test the malformed-padding signature through RSA verification directly, and compare the
wire vectors with hashes computed independently in Cairo. The two
cross-check scripts in `../scripts` read the generated files and are run by hand (see the package
README).
