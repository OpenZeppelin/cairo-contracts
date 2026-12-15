// SPDX-License-Identifier: MIT
// OpenZeppelin Contracts for Cairo v4.0.1 (oidc/src/rsa.cairo)
//
// Derived from `social_account/src/jwt/rsa.cairo` of the Social-Account prototype at commit
// e1681348afbf5fc55ea410ea7ef93e1df575e969, Copyright (c) 2026 Keep Starknet Strange, used under
// the MIT License. See the package README for the full notice.

//! RSA-2048 / SHA-256 (RS256) verification without `core::circuit`.
//!
//! Garaga verifies the same relation through circuits, which compile to the `RangeCheck96`,
//! `AddMod` and `MulMod` builtins that the SNIP-36 prover refuses. This module does the arithmetic
//! with plain `felt252` operations. The witness is compatible with Garaga's
//! `RSA2048SignatureWithHint` serialization: signature, expected message, then the quotient and
//! remainder of each of the 17 modular reductions of `s^65537 mod n` (16 squarings, then one
//! multiplication by `s`). Every value is 24 limbs of 96 bits, low to high.

use core::sha256::compute_sha256_byte_array;
use openzeppelin_interfaces::oidc_recovery::Rsa2048Modulus;
use crate::rsa::unrolled_product::{product, square};

pub(crate) mod unrolled_product;

const LIMBS: usize = 24;
const REDUCTIONS: usize = 17;
/// Signature, expected message and 17 quotient/remainder pairs, each 24 limbs.
const WITNESS_LEN: usize = (2 + 2 * REDUCTIONS) * LIMBS;
const POW32: felt252 = 0x100000000;
const POW96: u128 = 0x1000000000000000000000000;
const POW96_NZ: NonZero<u128> = 0x1000000000000000000000000;
const U96_MAX: felt252 = 0xffffffffffffffffffffffff;
const TOP_LIMB_MAX: u128 = 0xffffffff;
const TOP_BIT: u128 = 0x80000000;


pub mod Errors {
    pub const BAD_RSA_HINT: felt252 = 'BAD_RSA_HINT';
    pub const BAD_SIGNATURE: felt252 = 'BAD_SIGNATURE';
}

/// Panics unless `witness` is exactly one valid `RSA2048SignatureWithHint` for an RS256 signature
/// of `message` under the 2048-bit modulus of `key` with exponent 65537.
///
/// A malformed witness (wrong length, a limb of 2^96 or more, or a top limb out of range) fails
/// with `BAD_RSA_HINT`. A well-formed witness that does not prove a valid signature fails with
/// `BAD_SIGNATURE`, as does a modulus that is even or not exactly 2048 bits.
pub(crate) fn verify(key: Rsa2048Modulus, witness: Span<felt252>, message: @ByteArray) {
    assert(witness.len() == WITNESS_LEN, Errors::BAD_RSA_HINT);
    let mut witness = witness;

    let n = decode_modulus(key);

    let s = read_chunks(ref witness, Errors::BAD_RSA_HINT);
    let expected = read_chunks(ref witness, Errors::BAD_RSA_HINT);
    let m = pkcs1_sha256_limbs(compute_sha256_byte_array(message));
    // As in Garaga, the hinted message must be the encoding of the actual signing input.
    assert(expected == m, Errors::BAD_SIGNATURE);
    check_signature_below_modulus(s, n);

    let mut x = s;
    for i in 0..REDUCTIONS {
        let q = read_chunks(ref witness, Errors::BAD_RSA_HINT);
        let r = read_chunks(ref witness, Errors::BAD_RSA_HINT);
        if i == REDUCTIONS - 1 {
            check_reduction(x, s, q, n, r);
        } else {
            check_square_reduction(x, q, n, r);
        }
        x = r;
    }
    assert(witness.is_empty(), Errors::BAD_RSA_HINT);
    // The full 256-byte EMSA-PKCS1-v1_5 block is compared; the padding is never parsed.
    assert(x == m, Errors::BAD_SIGNATURE);
}

/// Returns the 24 limbs of the registry modulus. Panics with `BAD_SIGNATURE` unless every limb is
/// in range (limbs 22 and 23 zero), the modulus is odd and bit 2047 is set.
pub(crate) fn decode_modulus(key: Rsa2048Modulus) -> Span<felt252> {
    let mut key_words = array![];
    key.serialize(ref key_words);
    let mut key_words = key_words.span();
    let n = read_chunks(ref key_words, Errors::BAD_SIGNATURE);
    assert(to_u128(*n[0]) % 2 == 1, Errors::BAD_SIGNATURE);
    assert(to_u128(*n[21]) >= TOP_BIT, Errors::BAD_SIGNATURE);
    n
}

/// Panics with `BAD_SIGNATURE` unless the signature representative `s` is below `n`.
pub(crate) fn check_signature_below_modulus(s: Span<felt252>, n: Span<felt252>) {
    assert(lt(s, n), Errors::BAD_SIGNATURE);
}

/// Pops one 2048-bit value of 24 limbs. Every limb must be below 2^96, limb 21 below 2^32 and
/// limbs 22 and 23 zero, so that the value is below 2^2048.
pub(crate) fn read_chunks(ref source: Span<felt252>, err: felt252) -> Span<felt252> {
    assert(source.len() >= LIMBS, err);
    let limbs = source.slice(0, LIMBS);
    source = source.slice(LIMBS, source.len() - LIMBS);
    for limb in limbs.slice(0, 21) {
        let value: u128 = (*limb).try_into().expect(err);
        assert(value < POW96, err);
    }
    let top: u128 = (*limbs[21]).try_into().expect(err);
    assert(top <= TOP_LIMB_MAX && *limbs[22] == 0 && *limbs[23] == 0, err);
    limbs
}

/// Panics with `BAD_SIGNATURE` unless `r < n` and `a * b == q * n + r` over the integers.
///
/// With B = 2^96, `read_chunks` checks that the first 22 limbs are below B and the last two
/// are zero. Limb 21 is below 2^32, so every operand is below 2^2048.
/// Each of the 43 product columns sums at most 22 terms below B^2. In a square, doubling
/// the cross-term sum counts each off-diagonal pair twice and the diagonal is added once,
/// so the same bound holds for every partial sum and the full column.
///
/// Starting at zero, a carry below 23B and an extra limb below B give a total below
/// 22B^2 + 24B < 23B^2 < 2^197, below the field modulus (> 2^251). Dividing by B thus
/// gives the exact next carry below 23B. Both sides are below 2^4096 since the operands
/// and r are below 2^2048, so the final carry at B^43 = 2^4128 is zero. Comparing the
/// 43 normalized limbs and the appended carry therefore checks equality over the integers.
pub(crate) fn check_reduction(
    a: Span<felt252>, b: Span<felt252>, q: Span<felt252>, n: Span<felt252>, r: Span<felt252>,
) {
    assert(lt(r, n), Errors::BAD_SIGNATURE);
    check_product_identity(product(a, b).span(), q, n, r);
}

fn check_square_reduction(a: Span<felt252>, q: Span<felt252>, n: Span<felt252>, r: Span<felt252>) {
    assert(lt(r, n), Errors::BAD_SIGNATURE);
    check_product_identity(square(a).span(), q, n, r);
}

fn check_product_identity(
    coeffs: Span<felt252>, q: Span<felt252>, n: Span<felt252>, r: Span<felt252>,
) {
    let lhs = normalize(coeffs, [].span());
    let rhs = normalize(product(q, n).span(), r);
    assert(lhs == rhs, Errors::BAD_SIGNATURE);
}

/// Carries each coefficient (plus the matching limb of `add`, while it has any) into a 96-bit
/// limb; the final carry is appended as the last element.
fn normalize(coeffs: Span<felt252>, mut add: Span<felt252>) -> Array<felt252> {
    let mut out: Array<felt252> = array![];
    let mut carry: felt252 = 0;
    for c in coeffs {
        let extra = match add.pop_front() {
            Some(x) => *x,
            None => 0,
        };
        let v: u256 = (*c + carry + extra).into();
        let (hi, limb) = DivRem::div_rem(v.low, POW96_NZ);
        out.append(limb.into());
        carry = v.high.into() * POW32 + hi.into();
    }
    out.append(carry);
    out
}

fn to_u128(x: felt252) -> u128 {
    x.try_into().unwrap()
}

/// a < b
fn lt(a: Span<felt252>, b: Span<felt252>) -> bool {
    let mut i = LIMBS;
    loop {
        if i == 0 {
            break false;
        }
        i -= 1;
        if *a[i] != *b[i] {
            break to_u128(*a[i]) < to_u128(*b[i]);
        }
    }
}

/// PKCS#1 v1.5 SHA-256 encoding, 256 bytes big endian:
/// `0x00 || 0x01 || 0xFF * 202 || 0x00 || DigestInfo(19) || SHA-256(32)`, as 24 limbs.
/// Same constants as Garaga's `pkcs1_v1_5_sha256_encode`.
fn pkcs1_sha256_limbs(hash: [u32; 8]) -> Span<felt252> {
    let [h0, h1, h2, h3, h4, h5, h6, h7] = hash;
    let (h0, h1, h2, h3): (felt252, felt252, felt252, felt252) = (
        h0.into(), h1.into(), h2.into(), h3.into(),
    );
    let (h4, h5, h6, h7): (felt252, felt252, felt252, felt252) = (
        h4.into(), h5.into(), h6.into(), h7.into(),
    );
    array![
        // Limbs 0 to 3: digest and DigestInfo.
        h5 * 0x10000000000000000 + h6 * POW32 + h7,
        h2 * 0x10000000000000000 + h3 * POW32 + h4,
        0x05000420 * 0x10000000000000000 + h0 * POW32 + h1,
        0x0d0609608648016503040201,
        // Limb 4: DigestInfo start, the 0x00 separator and the first padding bytes.
        0xffffffffffffffff00303130,
        // Limbs 5 to 20: padding.
        U96_MAX,
        U96_MAX,
        U96_MAX,
        U96_MAX,
        U96_MAX,
        U96_MAX,
        U96_MAX,
        U96_MAX,
        U96_MAX,
        U96_MAX,
        U96_MAX,
        U96_MAX,
        U96_MAX,
        U96_MAX,
        U96_MAX,
        U96_MAX,
        // Limb 21: 0x00 0x01 0xFF 0xFF. Limbs 22 and 23 are zero.
        0x0001ffff,
        0,
        0,
    ]
        .span()
}
