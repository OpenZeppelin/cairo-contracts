/* SPDX-License-Identifier: MIT */
// Check that the RSA witness fixtures are exactly the `RSA2048SignatureWithHint` calldata that
// the Garaga 1.1.0 SDK (`rsa2048Sha256CalldataBuilder`) produces for the same token, signature and
// modulus: 16 token witnesses and the 2 malformed-modulus witnesses. The builder refuses the other
// two RSA fixtures: `bad_padding` (the recovered block is not the expected message) and
// `signature_above_modulus` (the signature is not below the modulus); the generator's integer
// arithmetic produces those. Run with NODE_PATH pointing at an installation of `garaga@1.1.0`.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const { init, rsa2048Sha256CalldataBuilder } = require("garaga");

function fixture(name) {
    return fs.readFileSync(path.join(__dirname, "../vectors", name + ".txt"), "utf8")
        .trim().split(/\s+/).map(BigInt);
}

function fromLimbs(limbs) {
    return limbs.reduce((n, limb, i) => n | (limb << (96n * BigInt(i))), 0n);
}

// Reads one Cairo `ByteArray` Serde encoding and returns its bytes.
function readByteArray(words) {
    const count = Number(words.shift());
    const parts = [];
    for (let i = 0; i < count; i++) {
        parts.push(Buffer.from(words.shift().toString(16).padStart(62, "0"), "hex"));
    }
    const pending = words.shift();
    const pendingLen = Number(words.shift());
    if (pendingLen > 0) {
        parts.push(Buffer.from(pending.toString(16).padStart(2 * pendingLen, "0"), "hex"));
    }
    return Buffer.concat(parts);
}

(async () => {
    await init();
    const main = fromLimbs(fixture("modulus"));
    const second = fromLimbs(fixture("other_modulus"));
    const tokens = [
        ...["initial", "reordered", "anchored", "leading_zero_nonce", "pepper_nonce",
            "unused_claim", "same_bucket", "utf8_display_name", "number_forms",
            "enrollment", "recovery",
            "signed_header_512_payload_2048", "signed_header_513", "signed_payload_2049"]
            .map(name => [name, main]),
        ["second_key", second],
        ["example", fromLimbs(fixture("example_modulus"))],
    ];
    const names = tokens.map(([name]) => name);
    for (const [name, n] of tokens) {
        const words = fixture(name);
        const header = readByteArray(words);
        const payload = readByteArray(words);
        const len = Number(words.shift());
        assert.equal(len, 864);
        assert.equal(words.length, 864);
        const signature = fromLimbs(words.slice(0, 24));
        const message = Buffer.concat([header, Buffer.from("."), payload]);
        const calldata = rsa2048Sha256CalldataBuilder(signature, new Uint8Array(message), n, false)
            .map(BigInt);
        // The builder appends the signed message as a `ByteArray` after the 864-felt
        // `RSA2048SignatureWithHint`. The verifier requires the hint span to be fully consumed,
        // so a client passes only the first 864 felts.
        assert.deepEqual(calldata.slice(0, 864), words, name);
        const tail = calldata.slice(864);
        assert.deepEqual(readByteArray(tail), message, name);
        assert.equal(tail.length, 0, name);
    }
    // The witnesses that isolate the verifier's modulus checks are what the builder produces under
    // the malformed modulus, which it does not validate.
    const initial = fixture("initial");
    const message = Buffer.concat([readByteArray(initial), Buffer.from("."), readByteArray(initial)]);
    for (const name of ["even_modulus", "short_modulus"]) {
        const words = fixture(name + "_witness");
        const calldata = rsa2048Sha256CalldataBuilder(
            fromLimbs(words.slice(0, 24)), new Uint8Array(message), fromLimbs(fixture(name)), false,
        ).map(BigInt);
        assert.deepEqual(calldata.slice(0, 864), words, name);
    }
    console.log(`Verified ${names.length} token witnesses and 2 malformed-modulus witnesses ` +
        "against Garaga rsa2048Sha256CalldataBuilder.");
})().catch((e) => {
    console.error(e);
    process.exit(1);
});
