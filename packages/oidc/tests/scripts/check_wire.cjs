/* SPDX-License-Identifier: MIT */
// Check the V1 preimages with @scure/starknet, independently of the Python vector generator.
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const { getStarkKey, poseidonHashMany } = require("@scure/starknet");

function fixture(name) {
    return fs.readFileSync(path.join(__dirname, "../vectors", name + ".txt"), "utf8")
        .trim().split(/\s+/).map(BigInt);
}

function ascii(value) {
    return BigInt("0x" + Buffer.from(value, "utf8").toString("hex"));
}

function serializeBytes(string) {
    const bytes = Buffer.from(string);
    const count = Math.floor(bytes.length / 31);
    const fields = [BigInt(count)];
    for (let i = 0; i < count; i++) {
        fields.push(BigInt("0x" + bytes.subarray(i * 31, (i + 1) * 31).toString("hex")));
    }
    const tail = bytes.subarray(31 * count);
    return [...fields, tail.length ? BigInt("0x" + tail.toString("hex")) : 0n, BigInt(tail.length)];
}

const google = "https://accounts.google.com";
const example = "https://issuer.example";

function identity(issuer, aud = "a".repeat(31), sub = "123", pepper = 17n) {
    return poseidonHashMany([
        ...serializeBytes(issuer), ...serializeBytes(aud),
        ...serializeBytes(sub), pepper,
    ]);
}

assert.deepEqual([30, 31, 32].map(n => identity(google, "a".repeat(n))), fixture("packing"));
assert.deepEqual([
    identity(google, "b".repeat(31)), identity(google, "a".repeat(31), "321"),
    identity(google, "a".repeat(31), "123", 18n), identity(example),
], fixture("identity_variants"));
// Stark public keys of the test-only secrets of `KEY_PAIR` and `KEY_PAIR_2` in openzeppelin_testing.
function starkKey(secret) {
    return BigInt(getStarkKey(ascii(secret).toString(16).padStart(64, "0")));
}
const enrollmentKey = starkKey("PRIVATE_KEY");
const recoveryKey = starkKey("PRIVATE_KEY_2");
for (const [name, issuer, verifier, account, generation, counter, oldKey, newKey, anchor] of [
    ["initial_wire", google, 876n, 123n, 0n, 0n, 0n, 7n, 0n],
    ["example_wire", example, 876n, 123n, 0n, 0n, 0n, 7n, 0n],
    ["anchored_wire", google, 876n, 123n, 2n, 3n, 5n, 7n, 29n],
    ["enrollment_wire", google, ascii("OZ_OIDC_VERIFIER_PLACEHOLDER"), 0x50c1a1n, 0n, 0n, 0n, enrollmentKey, 0n],
    ["recovery_wire", google, ascii("OZ_OIDC_VERIFIER_PLACEHOLDER"), 0x50c1a1n, 1n, 1n, enrollmentKey, recoveryKey, 0x7b1c0ffeen],
]) {
    const state = [generation, counter, oldKey, newKey, anchor];
    const nonce = poseidonHashMany([ascii("OZ_OIDC_NONCE_V1"), 83n, account, ...state, 19n]);
    const preimage = [verifier, 0n, 11n, ascii("OZ_OIDC_REC_V1"), 83n, account, identity(issuer), ...state, 3600n, 37n];
    assert.deepEqual([nonce, ...preimage, poseidonHashMany(preimage)], fixture(name));
}
console.log("Verified 7 identity vectors and 5 complete V1 nonce/message/fact vectors.");
