// SPDX-License-Identifier: MIT
// OpenZeppelin Contracts for Cairo v4.0.1 (oidc/src/tests/test_rsa.cairo)

use openzeppelin_interfaces::oidc_recovery::Rsa2048Modulus;
use crate::rsa::unrolled_product::{product, square};
use crate::rsa::{
    check_reduction, check_signature_below_modulus, decode_modulus, read_chunks, verify,
};
use super::common::{Token, fixture, modulus, replace_word, token};

fn check(t: Token, witness: Span<felt252>) {
    let input = t.header + "." + t.payload;
    verify(modulus(), witness, @input);
}

fn integer(low: felt252, top: felt252) -> Span<felt252> {
    let mut words = array![low];
    for _ in 1..21_u32 {
        words.append(0);
    }
    words.append_span(array![top, 0, 0].span());
    words.span()
}

#[test]
fn test_rsa_ranges_and_remainder_just_below_n() {
    // (n-1)*1 = 0*n + (n-1), including maximal low and high limbs.
    let mut maximal = integer(0xffffffffffffffffffffffff, 0xffffffff);
    assert_eq!(read_chunks(ref maximal, 'BAD_RSA_HINT').len(), 24);
    let mut n = fixture("modulus");
    let mut r = replace_word(n, 0, *n.at(0) - 1);
    let mut one = integer(1, 0);
    let mut zero = integer(0, 0);
    let rem = read_chunks(ref r, 'BAD_RSA_HINT');
    check_reduction(
        rem,
        read_chunks(ref one, 'BAD_RSA_HINT'),
        read_chunks(ref zero, 'BAD_RSA_HINT'),
        read_chunks(ref n, 'BAD_RSA_HINT'),
        rem,
    );
}

#[test]
fn test_native_vector_with_leading_zero_signature() {
    // The generator checks the original 256-octet signature against the public exponent.
    let t = token("initial");
    let high: u32 = (*t.witness.at(21)).try_into().unwrap();
    assert!(high < 0x1000000);
    let w = t.witness;
    check(t, w);
}

#[test]
#[should_panic(expected: 'BAD_RSA_HINT')]
fn test_trailing_witness() {
    let t = token("initial");
    let mut words = array![];
    words.append_span(t.witness);
    words.append(0);
    check(t, words.span());
}

#[test]
#[should_panic(expected: 'BAD_RSA_HINT')]
fn test_truncated_witness() {
    let t = token("initial");
    let w = t.witness.slice(0, t.witness.len() - 1);
    check(t, w);
}

/// `witness` with a different expected-message low limb, still in range.
fn wrong_expected_message(witness: Span<felt252>) -> Span<felt252> {
    let low = *witness.at(24);
    replace_word(witness, 24, if low == 0 {
        1
    } else {
        0
    })
}

#[test]
#[should_panic(expected: 'BAD_RSA_HINT')]
fn test_long_witness_is_rejected_before_the_expected_message() {
    // The length check comes first, so an 865-felt witness fails as a malformed witness even
    // though its expected message is also wrong.
    let t = token("initial");
    let mut words = array![];
    words.append_span(wrong_expected_message(t.witness));
    words.append(0);
    check(t, words.span());
}

#[test]
#[should_panic(expected: 'BAD_RSA_HINT')]
fn test_short_witness_is_rejected_before_the_expected_message() {
    let t = token("initial");
    let w = wrong_expected_message(t.witness);
    check(t, w.slice(0, w.len() - 1));
}

fn key(name: ByteArray) -> Rsa2048Modulus {
    let mut words = fixture(name);
    Serde::deserialize(ref words).unwrap()
}

/// Runs every reduction of `witness` under `n` and checks that the chain reaches the expected
/// block, without the modulus and signature range checks of `verify`.
fn assert_consistent_chain(n: Span<felt252>, witness: Span<felt252>) {
    let mut n = n;
    let n = read_chunks(ref n, 'BAD_RSA_HINT');
    let mut witness = witness;
    let s = read_chunks(ref witness, 'BAD_RSA_HINT');
    let expected = read_chunks(ref witness, 'BAD_RSA_HINT');
    let mut x = s;
    for i in 0..17_u32 {
        let q = read_chunks(ref witness, 'BAD_RSA_HINT');
        let r = read_chunks(ref witness, 'BAD_RSA_HINT');
        check_reduction(x, if i == 16 {
            s
        } else {
            x
        }, q, n, r);
        x = r;
    }
    assert!(witness.is_empty());
    assert_eq!(x, expected);
}

#[test]
fn test_isolating_witnesses_have_consistent_reductions() {
    // The witnesses below fail only their dedicated input check.
    let expected = token("initial").witness.slice(24, 24);
    for name in array!["even_modulus", "short_modulus"] {
        let witness = fixture(format!("{name}_witness"));
        assert_eq!(witness.slice(24, 24), expected);
        assert_consistent_chain(fixture(name), witness);
    }
    let above = fixture("signature_above_modulus");
    assert_eq!(above.slice(24, 24), expected);
    assert_consistent_chain(fixture("modulus"), above);
}

#[test]
fn test_signature_just_below_modulus_passes_range_check() {
    let mut n = fixture("modulus");
    let mut below = replace_word(n, 0, *n.at(0) - 1);
    let n = read_chunks(ref n, 'BAD_RSA_HINT');
    check_signature_below_modulus(read_chunks(ref below, 'BAD_RSA_HINT'), n);
}

#[test]
#[should_panic(expected: 'BAD_SIGNATURE')]
fn test_signature_equal_modulus() {
    // With s = n every reduction is 0, so only a direct check isolates the range rule.
    let mut n = fixture("modulus");
    let n = read_chunks(ref n, 'BAD_RSA_HINT');
    check_signature_below_modulus(n, n);
}

#[test]
#[should_panic(expected: 'BAD_SIGNATURE')]
fn test_incorrect_pkcs1_padding() {
    let t = token("bad_padding");
    let w = t.witness;
    check(t, w);
}

// Pins branch: verify / exact first square / r equals n / it rejects before the next record
// Verifies: INV-2
#[test]
#[should_panic(expected: 'BAD_SIGNATURE')]
fn test_remainder_equals_modulus() {
    let t = token("initial");
    // s = 1 + 3 * 2^1022 and n = s^2, so the first square is exact with q = 0 and r = n.
    // The next record holds an out-of-range word, so only the strict bound gives BAD_SIGNATURE.
    let s = replace_word(integer(1, 0), 10, 0xc000000000000000);
    let n = replace_word(integer(1, 0x90000000), 10, 0x18000000000000000);
    let mut key_words = n;
    let key: Rsa2048Modulus = Serde::deserialize(ref key_words).unwrap();
    let mut w = array![];
    w.append_span(s);
    w.append_span(t.witness.slice(24, 24));
    w.append_span(integer(0, 0));
    w.append_span(n);
    let tail = t.witness.slice(96, t.witness.len() - 96);
    w.append_span(replace_word(tail, 0, 0x1000000000000000000000000));
    let input = t.header + "." + t.payload;
    verify(key, w.span(), @input);
}

#[test]
#[should_panic(expected: 'BAD_SIGNATURE')]
fn test_incorrect_quotient() {
    let t = token("initial");
    let w = replace_word(t.witness, 48, *t.witness.at(48) + 1);
    check(t, w);
}

// Pins branch: verify / correct final remainder / wrong last quotient / it rejects the product
// Verifies: INV-2
#[test]
#[should_panic(expected: 'BAD_SIGNATURE')]
fn test_incorrect_final_quotient() {
    let t = token("initial");
    // The low word of the last quotient: after the signature and the hinted block, then 16 squares.
    let index = 48 + 16 * 48;
    let alternate = if *t.witness.at(index) == 0 {
        1
    } else {
        0
    };
    let w = replace_word(t.witness, index, alternate);
    check(t, w);
}

#[test]
#[should_panic(expected: 'BAD_SIGNATURE')]
fn test_changed_signature() {
    let t = token("initial");
    let w = replace_word(t.witness, 0, *t.witness.at(0) + 1);
    check(t, w);
}

#[test]
#[should_panic(expected: 'BAD_RSA_HINT')]
fn test_q_low_out_of_range() {
    let t = token("initial");
    let w = replace_word(t.witness, 48, 0x1000000000000000000000000);
    check(t, w);
}

#[test]
#[should_panic(expected: 'BAD_RSA_HINT')]
fn test_r_low_out_of_range() {
    let t = token("initial");
    let w = replace_word(t.witness, 72, 0x1000000000000000000000000);
    check(t, w);
}

#[test]
#[should_panic(expected: 'BAD_RSA_HINT')]
fn test_low_limb_not_u128() {
    // A limb that does not even fit in 128 bits.
    let t = token("initial");
    let w = replace_word(t.witness, 48, 0x100000000000000000000000000000000);
    check(t, w);
}

#[test]
#[should_panic(expected: 'BAD_RSA_HINT')]
fn test_top_limb_not_u128() {
    let t = token("initial");
    let w = replace_word(t.witness, 69, 0x100000000000000000000000000000000);
    check(t, w);
}

#[test]
#[should_panic(expected: 'BAD_RSA_HINT')]
fn test_q_high_out_of_range() {
    let t = token("initial");
    let w = replace_word(t.witness, 69, 0x100000000);
    check(t, w);
}

#[test]
#[should_panic(expected: 'BAD_RSA_HINT')]
fn test_r_high_out_of_range() {
    let t = token("initial");
    let w = replace_word(t.witness, 93, 0x100000000);
    check(t, w);
}

#[test]
#[should_panic(expected: 'BAD_RSA_HINT')]
fn test_q_limb22_out_of_range() {
    let t = token("initial");
    let w = replace_word(t.witness, 70, 0x1);
    check(t, w);
}

#[test]
#[should_panic(expected: 'BAD_RSA_HINT')]
fn test_r_limb23_out_of_range() {
    let t = token("initial");
    let w = replace_word(t.witness, 95, 0x1);
    check(t, w);
}

#[test]
#[should_panic(expected: 'BAD_SIGNATURE')]
fn test_even_registry_modulus() {
    // Every reduction of the witness holds under the even 2048-bit modulus and the chain reaches
    // the expected block, so only the odd-modulus check can reject it.
    let t = token("initial");
    verify(key("even_modulus"), fixture("even_modulus_witness"), @(t.header + "." + t.payload));
}

#[test]
#[should_panic(expected: 'BAD_SIGNATURE')]
fn test_short_registry_modulus() {
    // Every reduction of the witness holds under the odd 2047-bit modulus and the chain reaches
    // the expected block, so only the top-bit check can reject it.
    let t = token("initial");
    verify(key("short_modulus"), fixture("short_modulus_witness"), @(t.header + "." + t.payload));
}

#[test]
#[should_panic(expected: 'BAD_SIGNATURE')]
fn test_other_registry_modulus() {
    let t = token("initial");
    let mut w = replace_word(fixture("modulus"), 0, 3);
    let key = Serde::deserialize(ref w).unwrap();
    verify(key, t.witness, @(t.header + "." + t.payload));
}

#[test]
#[should_panic(expected: 'BAD_SIGNATURE')]
fn test_valid_reductions_ending_in_bad_padding() {
    // The supplied expected block is correct. The recovered block is not.
    let t = token("bad_padding");
    let good = token("initial");
    let mut w = array![];
    w.append_span(t.witness.slice(0, 24));
    w.append_span(good.witness.slice(24, 24));
    w.append_span(t.witness.slice(48, t.witness.len() - 48));
    check(t, w.span());
}

#[test]
#[should_panic(expected: 'BAD_SIGNATURE')]
fn test_signature_greater_than_modulus() {
    // s + n for the valid signature s: every reduction holds and the chain reaches the expected
    // block, so only the `s < n` check can reject it.
    let t = token("initial");
    let w = fixture("signature_above_modulus");
    check(t, w);
}

#[test]
fn test_square_matches_product_at_maximal_limbs() {
    let mut words = array![];
    words.append_span([0xffffffffffffffffffffffff; 21].span());
    words.append_span([0xffffffff, 0, 0].span());
    let mut words = words.span();
    let a = read_chunks(ref words, 'BAD_RSA_HINT');
    assert_eq!(square(a), product(a, a));
}

#[test]
fn test_maximal_carry_columns() {
    // For n=2^2048-1, (n-1)^2=(n-2)n+1 with maximal interior columns.
    let mut words = array![];
    for _ in 0..21_u32 {
        words.append(0xffffffffffffffffffffffff);
    }
    words.append_span(array![0xffffffff, 0, 0].span());
    let mut n = words.span();
    let mut a = replace_word(n, 0, *n.at(0) - 1);
    let mut q = replace_word(n, 0, *n.at(0) - 2);
    let mut r = integer(1, 0);
    let a = read_chunks(ref a, 'BAD_RSA_HINT');
    check_reduction(
        a,
        a,
        read_chunks(ref q, 'BAD_RSA_HINT'),
        read_chunks(ref n, 'BAD_RSA_HINT'),
        read_chunks(ref r, 'BAD_RSA_HINT'),
    );
}

#[test]
#[should_panic(expected: 'BAD_SIGNATURE')]
fn test_non_reduced_exact_product() {
    // The integer equality 3*5=0*15+15 holds, so only r<n can reject it.
    let mut a = integer(3, 0);
    let mut b = integer(5, 0);
    let mut q = integer(0, 0);
    let mut n = integer(15, 0);
    let n = read_chunks(ref n, 'BAD_RSA_HINT');
    check_reduction(
        read_chunks(ref a, 'BAD_RSA_HINT'),
        read_chunks(ref b, 'BAD_RSA_HINT'),
        read_chunks(ref q, 'BAD_RSA_HINT'),
        n,
        n,
    );
}

#[test]
#[should_panic(expected: 'BAD_RSA_HINT')]
fn test_signature_limb_out_of_range() {
    let t = token("initial");
    let w = replace_word(t.witness, 0, 0x1000000000000000000000000);
    check(t, w);
}

#[test]
#[should_panic(expected: 'BAD_RSA_HINT')]
fn test_expected_message_limb23_nonzero() {
    let t = token("initial");
    let w = replace_word(t.witness, 47, 1);
    check(t, w);
}

#[test]
#[should_panic(expected: 'BAD_SIGNATURE')]
fn test_hinted_message_differs_from_signing_input() {
    // A well-formed expected message that is not the encoding of the signing input.
    let t = token("initial");
    let w = replace_word(t.witness, 24, *t.witness.at(24) + 1);
    check(t, w);
}

fn modulus_with(index: usize, value: felt252) -> Rsa2048Modulus {
    let mut w = replace_word(fixture("modulus"), index, value);
    Serde::deserialize(ref w).unwrap()
}

#[test]
fn test_registry_modulus_serde_layout() {
    // Garaga 1.1.0 writes w0 through w5, each in limb0 through limb3 order, without a length.
    let key = Rsa2048Modulus {
        chunks: [
            [1, 2, 3, 4], [11, 12, 13, 14], [21, 22, 23, 24], [31, 32, 33, 34], [41, 42, 43, 44],
            [51, 52, 53, 54],
        ],
    };
    let mut words = array![];
    key.serialize(ref words);
    assert_eq!(
        words,
        array![
            1, 2, 3, 4, 11, 12, 13, 14, 21, 22, 23, 24, 31, 32, 33, 34, 41, 42, 43, 44, 51, 52, 53,
            54,
        ]
    );
    words.append(99);
    let mut input = words.span();
    let decoded: Rsa2048Modulus = Serde::deserialize(ref input).unwrap();
    assert_eq!(decoded.chunks, key.chunks);
    assert_eq!(input, array![99].span());
}

#[test]
#[should_panic(expected: 'BAD_SIGNATURE')]
fn test_registry_modulus_limb_at_2_pow_96() {
    decode_modulus(modulus_with(20, 0x1000000000000000000000000));
}

#[test]
fn test_registry_modulus_decodes_to_its_limbs() {
    assert_eq!(decode_modulus(modulus()), fixture("modulus"));
}

#[test]
fn test_registry_modulus_with_only_bit_2047_in_top_limb_decodes() {
    // The smallest top limb of a 2048-bit modulus.
    decode_modulus(modulus_with(21, 0x80000000));
}

#[test]
#[should_panic(expected: 'BAD_SIGNATURE')]
fn test_registry_modulus_largest_2047_bit_top_limb() {
    decode_modulus(modulus_with(21, 0x7fffffff));
}

#[test]
#[should_panic(expected: 'BAD_SIGNATURE')]
fn test_registry_modulus_even() {
    decode_modulus(modulus_with(0, 2));
}

#[test]
#[should_panic(expected: 'BAD_SIGNATURE')]
fn test_registry_modulus_limb22_nonzero() {
    // Rejected while decoding the key, before any witness value is read.
    decode_modulus(modulus_with(22, 1));
}

#[test]
#[should_panic(expected: 'BAD_SIGNATURE')]
fn test_registry_modulus_limb23_nonzero() {
    decode_modulus(modulus_with(23, 1));
}

#[test]
#[should_panic(expected: 'BAD_SIGNATURE')]
fn test_registry_modulus_top_limb_out_of_range() {
    decode_modulus(modulus_with(21, 0x100000000));
}

#[test]
#[should_panic(expected: 'BAD_RSA_HINT')]
fn test_short_value() {
    let mut words = integer(1, 0).slice(0, 23);
    read_chunks(ref words, 'BAD_RSA_HINT');
}
