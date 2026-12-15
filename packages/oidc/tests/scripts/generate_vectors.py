# SPDX-License-Identifier: MIT
"""Generate the public test-only RSA witnesses and V1 wire vectors.

Uses only the Python 3 standard library. Writes every fixture to `../vectors`, deterministically,
and deletes any `.txt` file there that it no longer produces."""
import base64
import hashlib
import json
import math
from pathlib import Path

OUT = Path(__file__).resolve().parents[1] / "vectors"
# Public fixture factors from one locally generated RSA-2048 key; never use this key for signing.
P = int(
    "d37bd14e44f8d6df811c47aaf83e643aab46fc822f17f97d18d5ddba6a926afd"
    "81c779291a8bbc0c31145b1d7d73173146221620336b155aa4818f588d91f5527"
    "29c7dc9195ce4d196647a6177a34e515358b5350e65c23e0814829f58dc3dfca914"
    "bd9848260578bbea2c7183ef623e3cfbb8f7b27af236f399ef2a8526fe9b", 16)
Q = int(
    "ccf60695858bd515692e42a51f910130e5e0aab6492ab24abc6b17f9e6765c2"
    "2aed650075147522604c6d18a675f0a3fc82e1e0088203dba6cd1ef8abc2f0c294"
    "cb4c7fe4c97fedcba7adf328d3ce6afd0a83d7ef3f5258a2097b8494f839cf2dae"
    "df880a3621784f0a0f0c78f865c031cf89412920d6357b155e2ea4a943355", 16)
E = 65537


def private_key(p, q):
    """`(n, p, q, d mod p - 1, d mod q - 1, q^-1 mod p)` with `d = E^-1 mod lcm(p - 1, q - 1)`."""
    d = pow(E, -1, math.lcm(p - 1, q - 1))
    return p * q, p, q, d % (p - 1), d % (q - 1), pow(q, -1, p)


KEY = private_key(P, Q)
N = KEY[0]
FIELD = 2**251 + 17 * 2**192 + 1
ISS = "https://accounts.google.com"
LEGACY_ISS = "accounts.google.com"
EXAMPLE_ISS = "https://issuer.example"
CHAIN, ACCOUNT, PEPPER, VERIFIER, EPOCH = 83, 123, 17, 876, 37
# Stark curve, for the public key of the test-only secret 'PRIVATE_KEY' used by
# `openzeppelin_testing::constants::stark::KEY_PAIR`.
STARK_BETA = 0x6f21413efbe40de150e596d72f7a8c5609ad26c15c915c1f4cdfcb99cee9e89
STARK_G = (0x1ef15c18599971b7beced415a40f0c7deacfd9b0d1819e03d723d8bc943cfca,
           0x5668060aa49730b7be4801df46ec62de53ecd11abe43a32873000c36e8dc1f)
# Account address of the end-to-end tests, and the fixed sender of their wire vectors. The tests
# settle with the preset's configured verifier, so only these vectors depend on this sender.
E2E_ACCOUNT = 0x50c1a1
E2E_VERIFIER = int.from_bytes(b"OZ_OIDC_VERIFIER_PLACEHOLDER", "big")
# Block hash of the first installation's block, the anchor of the delayed recovery vector.
E2E_ANCHOR = 0x7b1c0ffee


def felt(data):
    return int.from_bytes(data, "big")


def byte_array(data):
    words, tail = divmod(len(data), 31)
    return [words, *(felt(data[i*31:(i+1)*31]) for i in range(words)), felt(data[words*31:]), tail]


def poseidon(words):
    # Starknet Hades permutation, rate 2, capacity 1, Poseidon hash_many padding.
    constants = [felt(hashlib.sha256(f"Hades{i}".encode()).digest()) % FIELD for i in range(273)]
    padded = [*words, 1]
    padded += [0] * (len(padded) % 2)
    a = b = c = 0
    for i in range(0, len(padded), 2):
        a += padded[i]
        b += padded[i + 1]
        for j in range(91):
            a, b, c = ((x + k) % FIELD for x, k in zip((a, b, c), constants[3*j:3*j+3]))
            if j < 4 or j >= 87:
                a, b = pow(a, 3, FIELD), pow(b, 3, FIELD)
            c = pow(c, 3, FIELD)
            a, b, c = (3*a+b+c) % FIELD, (a-b+c) % FIELD, (a+b-2*c) % FIELD
    return a


def stark_public_key(secret):
    def add(p, q):
        if p is None:
            return q
        if q is None:
            return p
        if p[0] == q[0]:
            if (p[1] + q[1]) % FIELD == 0:
                return None
            slope = (3 * p[0] * p[0] + 1) * pow(2 * p[1], -1, FIELD)
        else:
            slope = (q[1] - p[1]) * pow(q[0] - p[0], -1, FIELD)
        x = (slope * slope - p[0] - q[0]) % FIELD
        return x, (slope * (p[0] - x) - p[1]) % FIELD
    assert (STARK_G[1] ** 2 - STARK_G[0] ** 3 - STARK_G[0] - STARK_BETA) % FIELD == 0
    result, point = None, STARK_G
    while secret:
        if secret & 1:
            result = add(result, point)
        point, secret = add(point, point), secret >> 1
    return result[0]


def is_probable_prime(n):
    # Miller-Rabin with fixed bases: deterministic, so the derived fixtures are reproducible.
    if n < 2:
        return False
    small = (2, 3, 5, 7, 11, 13, 17, 19, 23, 29, 31, 37, 41, 43, 47, 53, 59, 61, 67, 71)
    for p in small:
        if n % p == 0:
            return n == p
    d, r = n - 1, 0
    while d % 2 == 0:
        d, r = d // 2, r + 1
    for a in small:
        x = pow(a, d, n)
        if x in (1, n - 1):
            continue
        for _ in range(r - 1):
            x = pow(x, 2, n)
            if x == n - 1:
                break
        else:
            return False
    return True


def test_prime(label, top):
    """Deterministic test-only 1024-bit prime starting with the bits of `top`, with p - 1
    coprime to 65537."""
    shift = 1024 - top.bit_length()
    seed = felt(hashlib.sha256(label.encode()).digest())
    candidate = (top << shift) | (seed % (1 << (shift - 2))) | 1
    while not (is_probable_prime(candidate) and (candidate - 1) % 65537 != 0):
        candidate += 2
    return candidate


def segment(obj):
    # Non-ASCII text is written as raw UTF-8, as issuers do, not as `\u` escapes. A string is
    # taken as the JSON text itself.
    text = obj if isinstance(obj, str) else json.dumps(obj, separators=(",", ":"), ensure_ascii=False)
    return base64.urlsafe_b64encode(text.encode()).rstrip(b"=")


def limbs(value):
    assert 0 <= value < 2**2048
    return [(value >> (96*i)) % 2**96 for i in range(24)]


EMITTED = set()


def emit(name, words):
    EMITTED.add(f"{name}.txt")
    (OUT / f"{name}.txt").write_text("".join(f"{word:#x}\n" for word in words))


# Second test-only key, bound to kid "second-key" by the registry fixture, with public factors.
OTHER_P, OTHER_Q = test_prime("oz-oidc second-key p", 0b11), test_prime("oz-oidc second-key q", 0b11)
OTHER_KEY = private_key(OTHER_P, OTHER_Q)
OTHER_N = OTHER_KEY[0]

# The example issuer uses the same kid as the initial token but its own test-only key.
EXAMPLE_KEY = private_key(test_prime("oz-oidc example p", 0b11),
                          test_prime("oz-oidc example q", 0b11))


def rsa_hint(s, block, n):
    """Garaga RSA2048SignatureWithHint words: s, the expected block, then 16 squarings and one
    multiplication by s, each as a quotient and remainder modulo n."""
    hint = limbs(s) + limbs(block)
    value = s
    for step in range(17):
        q, value = divmod(value * (value if step < 16 else s), n)
        hint.extend(limbs(q) + limbs(value))
    assert value == block
    return hint


def pkcs1_block(signed):
    """The 256-byte EMSA-PKCS1-v1_5 SHA-256 encoding of `signed`, as an integer."""
    return felt(b"\x00\x01" + b"\xff"*202 + b"\x00"
                + bytes.fromhex("3031300d060960864801650304020105000420")
                + hashlib.sha256(signed).digest())


def rsa_root(key, block):
    """`block^d mod n` for a `private_key`, by the Chinese remainder theorem, checked against the
    public exponent."""
    n, p, q, dp, dq, q_inv = key
    sp, sq = pow(block, dp, p), pow(block, dq, q)
    s = sq + q * (q_inv * (sp - sq) % p)
    assert pow(s, E, n) == block
    return s


def sign(key, signed):
    """RS256 (RSASSA-PKCS1-v1_5 with SHA-256) signature of `signed` under `key`, as an integer."""
    return rsa_root(key, pkcs1_block(signed))


def initial_payload():
    """Claims of the `initial` vector, which proves `transition(0)` of the Cairo tests."""
    nonce = poseidon([felt(b"OZ_OIDC_NONCE_V1"), CHAIN, ACCOUNT, 0, 0, 0, 7, 0, 19])
    return dict(iss=ISS, sub="123", aud="a"*31, iat=1700, exp=3601, nonce=hex(nonce), nbf=1700,
                azp="mobile")


def padded(obj, length):
    """Adds a `pad` member so that the compact JSON encoding is exactly `length` bytes."""
    obj = dict(obj, pad="")
    obj["pad"] = "x" * (length - len(json.dumps(obj, separators=(",", ":"))))
    assert len(json.dumps(obj, separators=(",", ":"))) == length
    return obj


def literals(prefix, name, suffix, length):
    """`prefix`, then members or elements `name` + `null` separated by commas, then `suffix`, as
    many as fit in exactly `length` bytes, with the last few widened to `false` to fill the rest."""
    item = name + "null"
    count = (length - len(prefix) - len(suffix) + 1) // (len(item) + 1)
    widened = length - len(prefix) - len(suffix) - (count * (len(item) + 1) - 1)
    assert 0 <= widened <= count
    items = [item] * (count - widened) + [name + "false"] * widened
    text = prefix + ",".join(items) + suffix
    assert len(text) == length
    json.loads(text)
    return text


def signed_token(name, header_obj, payload_obj, key=None):
    """Emits a token fixture signed with `key` (the main test key by default)."""
    key = key or KEY
    header, body = segment(header_obj), segment(payload_obj)
    signed = header + b"." + body
    hint = rsa_hint(sign(key, signed), pkcs1_block(signed), key[0])
    emit(name, [*byte_array(header), *byte_array(body), len(hint), *hint])


def consistent_witness(name, modulus_bits_top, label, block, even=False):
    """Emits a modulus and a witness whose every reduction is consistent under that modulus.

    The modulus is the product of two deterministic primes, doubled when `even`. Only the
    verifier's modulus shape checks can reject the witness."""
    p, q = test_prime(label + " p", modulus_bits_top), test_prime(label + " q", modulus_bits_top)
    n = p * q * (2 if even else 1)
    d = pow(E, -1, math.lcm(p - 1, q - 1))
    s = pow(block, d, n)
    assert pow(s, E, n) == block
    emit(name, limbs(n))
    emit(name + "_witness", rsa_hint(s, block, n))
    return n


def identity(iss, aud=b"a"*31, sub=b"123", pepper=PEPPER):
    normalized = ISS if iss == LEGACY_ISS else iss
    return poseidon([*byte_array(normalized.encode()), *byte_array(aud), *byte_array(sub), pepper])


def vector(name, anchor, reverse=False, corrupt_padding=False, account=ACCOUNT, new_key=7,
           verifier=VERIFIER, state=None, iss=ISS, key=KEY):
    if state is None:
        state = (0, 0, 0) if anchor == 0 else (2, 3, 5)
    transition = [CHAIN, account, *state, new_key, anchor]
    nonce = poseidon([felt(b"OZ_OIDC_NONCE_V1"), *transition, 19])
    payload = dict(iss=iss, sub="123", aud="a"*31,
                   iat=1700, exp=3601, nonce=hex(nonce), nbf=1700, azp="mobile", seq=0)
    header = segment(dict(alg="RS256", kid="test-key"))
    # Find a signature below 2^2040, whose 256-byte encoding starts with a zero octet. Keep the
    # same underlying claims (including seq) for the reordered vector, which signs a different
    # JSON serialization.
    while True:
        original = header + b"." + segment(payload)
        if sign(key, original) < 2**2040:
            break
        payload["seq"] += 1
    if name == "leading_zero_nonce":
        payload["nonce"] = "0x0" + payload["nonce"][2:]
    if name == "pepper_nonce":
        payload["nonce"] = "pepper-v1." + payload["nonce"]
    if name == "unused_claim":
        payload["name"] = "Different display name"
    if name == "utf8_display_name":
        # Skipped claims in raw UTF-8: a 2-byte, a 3-byte and a 4-byte character (U+1F600, bytes
        # F0 9F 98 80), then the lowest and highest scalar of every lead-byte class.
        payload["name"] = "Zo\u00e9 \u20ac \U0001F600"
        payload["given_name"] = ("\u0080\u07ff \u0800\u0fff \u1000\ucfff \ud000\ud7ff "
                                 "\ue000\uffff \U00010000\U0003ffff \U00040000\U000fffff "
                                 "\U00100000\U0010ffff")
    if name == "same_bucket":
        payload["exp"] = 4499
    if name == "number_forms":
        # A skipped claim holding every RFC 8259 exponent and sign form, written raw below.
        payload["num"] = "NUMBERS"
    if reverse:
        payload = dict(reversed(payload.items()))
    body = segment(payload)
    if name == "number_forms":
        text = json.dumps(payload, separators=(",", ":"), ensure_ascii=False)
        text = text.replace('"NUMBERS"', "[1E2,1E+2,1E-2,1e2,1e+2,1e-2,-0,0.5,-1.25E-3]")
        body = base64.urlsafe_b64encode(text.encode()).rstrip(b"=")
    signed = header + b"." + body
    s, block = sign(key, signed), pkcs1_block(signed)
    if corrupt_padding:
        # Byte 127 of the block, inside the 0xff padding, becomes 0xfe.
        block -= 1 << (8 * (255 - 127))
        s = rsa_root(key, block)
    hint = rsa_hint(s, block, key[0])
    emit(name, [*byte_array(header), *byte_array(body), len(hint), *hint])
    message = [felt(b"OZ_OIDC_REC_V1"), CHAIN, account, identity(iss), *transition[2:], 3600, EPOCH]
    assert len(message) == 11
    if name in ("initial", "anchored", "example", "enrollment", "recovery"):
        emit(name + "_wire", [nonce, verifier, 0, len(message), *message, poseidon([verifier, 0, 11, *message])])
    return s, block


if __name__ == "__main__":
    OUT.mkdir(exist_ok=True)
    emit("modulus", limbs(N))
    emit("other_modulus", limbs(OTHER_N))
    emit("example_modulus", limbs(EXAMPLE_KEY[0]))
    for name in ("leading_zero_nonce", "pepper_nonce", "unused_claim", "same_bucket",
                 "utf8_display_name", "number_forms"):
        vector(name, 0)
    initial_signature, initial_block = vector("initial", 0)
    vector("reordered", 0, reverse=True)
    vector("anchored", 29, iss=LEGACY_ISS)
    vector("example", 0, iss=EXAMPLE_ISS, key=EXAMPLE_KEY)
    vector("bad_padding", 0, corrupt_padding=True)
    first_key = stark_public_key(felt(b"PRIVATE_KEY"))
    vector("enrollment", 0, account=E2E_ACCOUNT, new_key=first_key, verifier=E2E_VERIFIER)
    # After the first installation: generation 1, recovery nonce 1, current key `first_key`.
    vector("recovery", E2E_ANCHOR, account=E2E_ACCOUNT, verifier=E2E_VERIFIER,
           new_key=stark_public_key(felt(b"PRIVATE_KEY_2")), state=(1, 1, first_key), iss=LEGACY_ISS)
    # RSA input checks, each isolated by an otherwise consistent witness for `initial`.
    # s + N: every reduction holds and the chain reaches the block, so only `s < n` can reject.
    emit("signature_above_modulus", rsa_hint(initial_signature + N, initial_block, N))
    even = consistent_witness("even_modulus", 0b1, "oz-oidc even modulus", initial_block, True)
    assert even % 2 == 0 and even.bit_length() == 2048
    short = consistent_witness("short_modulus", 0b1, "oz-oidc short modulus", initial_block)
    assert short % 2 == 1 and short.bit_length() == 2047
    # The same claims as `initial`, signed by the second key under its own identifier.
    signed_token("second_key", dict(alg="RS256", kid="second-key"), initial_payload(), OTHER_KEY)
    # Segments at and one byte over the verifier's decoded bounds, signed by the test key. The
    # token at the bounds is the most expensive accepted construction found, proving the `initial`
    # message: the header repeats the member `"":null`, and the payload holds only the required
    # claims and an array of `null`, the literal whose skipping costs the most per byte.
    header = dict(alg="RS256", kid="test-key")
    required = {k: v for k, v in initial_payload().items() if k not in ("azp", "nbf")}
    signed_token("signed_header_512_payload_2048",
                 literals(json.dumps(header, separators=(",", ":"))[:-1] + ",", '"":', "}", 512),
                 literals(json.dumps(required, separators=(",", ":"))[:-1] + ',"o":[', "", "]}", 2048))
    signed_token("signed_header_513", padded(header, 513), initial_payload())
    signed_token("signed_payload_2049", header, padded(initial_payload(), 2049))
    for label, budget in (("header", 512), ("payload", 2048)):
        for length in (budget, budget + 1):
            obj = (dict(alg="RS256", kid="test-key") if label == "header" else
                   dict(iss=ISS, aud="a", sub="s", nonce="0x1", iat=0, exp=1))
            obj["pad"] = ""
            obj["pad"] = "x" * (length - len(json.dumps(obj, separators=(",", ":"))))
            emit(f"{label}_{length}", byte_array(segment(obj)))
    emit("packing", [identity(ISS, aud=b"a"*length) for length in (30, 31, 32)])
    emit("identity_variants", [
        identity(ISS, aud=b"b"*31), identity(ISS, sub=b"321"), identity(ISS, pepper=18),
        identity(EXAMPLE_ISS),
    ])
    # Remove fixtures that an earlier run generated and this run no longer produces.
    manifest = OUT / ".generated"
    previous = set(manifest.read_text().split()) if manifest.exists() else set()
    for stale in previous - EMITTED:
        if Path(stale).name == stale:
            (OUT / stale).unlink(missing_ok=True)
    manifest.write_text("".join(f"{name}\n" for name in sorted(EMITTED)))
