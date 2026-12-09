# OIDC test vectors

Generated files. Do not edit them by hand.

`../scripts/generate_vectors.py` writes every `.txt` file in this directory from a public,
test-only RSA key: the signed tokens, their 864-felt RSA witnesses and the V1 wire vectors that
the tests under `src/tests` load by name. Each file holds one felt per line, which is the format
`snforge_std::fs::read_txt` reads, so the files carry no header of their own.

The generator is deterministic. CI reruns it and fails on any difference, so review a change to
these files by reviewing the generator. To regenerate:

```sh
python3 packages/oidc/tests/scripts/generate_vectors.py
```

The script needs Python 3 with `cryptography`. See the package README for the two scripts that
cross-check the vectors against independent implementations.
