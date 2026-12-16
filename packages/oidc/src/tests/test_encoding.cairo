// SPDX-License-Identifier: MIT
// OpenZeppelin Contracts for Cairo v4.0.1 (oidc/src/tests/test_encoding.cairo)

use openzeppelin_testing::declare_and_deploy;
use crate::encoding::{decode_segment, to_bytes, validate_utf8};
use crate::json::{parse_header, parse_payload};
use crate::tests::common::{as_span, fixture};

#[starknet::interface]
trait IUtf8Probe<T> {
    fn validate(self: @T, bytes: Span<u8>);
}

#[starknet::contract]
mod Utf8Probe {
    use super::{IUtf8Probe, validate_utf8};
    #[storage]
    struct Storage {}
    #[abi(embed_v0)]
    impl ProbeImpl of IUtf8Probe<ContractState> {
        fn validate(self: @ContractState, bytes: Span<u8>) {
            validate_utf8(bytes);
        }
    }
}

/// Each lead-byte class of the validator: its lowest and highest lead byte and the accepted
/// range of each continuation byte.
fn utf8_classes() -> Array<(u8, u8, Span<(u8, u8)>)> {
    let any = (0x80, 0xbf);
    array![
        (0xc2, 0xdf, array![any].span()), (0xe0, 0xe0, array![(0xa0, 0xbf), any].span()),
        (0xe1, 0xec, array![any, any].span()), (0xed, 0xed, array![(0x80, 0x9f), any].span()),
        (0xee, 0xef, array![any, any].span()), (0xf0, 0xf0, array![(0x90, 0xbf), any, any].span()),
        (0xf1, 0xf3, array![any, any, any].span()),
        (0xf4, 0xf4, array![(0x80, 0x8f), any, any].span()),
    ]
}

/// `lead` followed by the lowest accepted value of every continuation byte, except that
/// continuation `position` is `value`.
fn utf8_sequence(lead: u8, ranges: Span<(u8, u8)>, position: usize, value: u8) -> Span<u8> {
    let mut bytes = array![lead];
    for i in 0..ranges.len() {
        let (low, _) = *ranges.at(i);
        bytes.append(if i == position {
            value
        } else {
            low
        });
    }
    bytes.span()
}

#[test]
#[feature("safe_dispatcher")]
fn test_utf8_continuation_bounds_of_every_lead_class() {
    let probe = IUtf8ProbeSafeDispatcher {
        contract_address: declare_and_deploy("Utf8Probe", array![]),
    };
    for (first, last, ranges) in utf8_classes() {
        for lead in array![first, last] {
            for position in 0..ranges.len() {
                let (low, high) = *ranges.at(position);
                // The lowest and highest accepted values pass; one below and one above fail.
                validate_utf8(utf8_sequence(lead, ranges, position, low));
                validate_utf8(utf8_sequence(lead, ranges, position, high));
                for value in array![low - 1, high + 1] {
                    let bytes = utf8_sequence(lead, ranges, position, value);
                    let error = probe.validate(bytes).unwrap_err();
                    assert_eq!(*error.at(0), 'BAD_UTF8', "{:?}", bytes);
                }
            }
        }
    }
    // The bytes just outside the lead classes, also when followed by enough continuation bytes
    // for a three- or four-byte sequence.
    for bytes in array![
        array![0xc1, 0xbf].span(), array![0xf5, 0x80, 0x80, 0x80].span(), array![0x80].span(),
        array![0x80, 0x80, 0x80].span(), array![0x80, 0x80, 0x80, 0x80].span(),
        array![0xc1, 0xbf, 0xbf].span(), array![0xc0, 0x80, 0x80, 0x80].span(),
    ] {
        assert_eq!(*probe.validate(bytes).unwrap_err().at(0), 'BAD_UTF8', "{:?}", bytes);
    }
}

fn encoded(name: ByteArray) -> ByteArray {
    let mut words = fixture(name);
    Serde::deserialize(ref words).unwrap()
}

#[test]
fn test_canonical_quanta_and_url_alphabet() {
    assert!(decode_segment(@"", 1).is_empty());
    assert_eq!(decode_segment(@"AA", 1), array![0].span());
    assert_eq!(decode_segment(@"-_8", 2), array![251, 255].span());
    assert_eq!(decode_segment(@"____", 3), array![255, 255, 255].span());
}

#[test]
fn test_utf8_scalar_boundaries() {
    validate_utf8(
        array![
            0, 0x7f, 0xc2, 0x80, 0xdf, 0xbf, 0xe0, 0xa0, 0x80, 0xed, 0x9f, 0xbf, 0xee, 0x80, 0x80,
            0xef, 0xbf, 0xbf, 0xf0, 0x90, 0x80, 0x80, 0xf4, 0x8f, 0xbf, 0xbf
        ]
            .span(),
    );
}

#[test]
fn test_encoded_header_and_payload_at_limit() {
    assert_eq!(parse_header(decode_segment(@encoded("header_512"), 512)), "test-key");
    assert_eq!(parse_payload(decode_segment(@encoded("payload_2048"), 2048)).sub, "s");
}

#[test]
#[should_panic(expected: 'B64_BAD_LENGTH')]
fn test_mod_four_one() {
    decode_segment(@"A", 3);
}

#[test]
#[should_panic(expected: 'B64_BAD_CHAR')]
fn test_padding() {
    decode_segment(@"AA==", 3);
}

#[test]
#[should_panic(expected: 'B64_BAD_CHAR')]
fn test_standard_plus() {
    decode_segment(@"+w", 3);
}

#[test]
#[should_panic(expected: 'B64_BAD_CHAR')]
fn test_standard_slash() {
    decode_segment(@"/w", 3);
}

#[test]
#[should_panic(expected: 'B64_BAD_LENGTH')]
fn test_nonzero_four_unused_bits() {
    decode_segment(@"AB", 3);
}

#[test]
#[should_panic(expected: 'B64_BAD_LENGTH')]
fn test_nonzero_two_unused_bits() {
    decode_segment(@"AAB", 3);
}

#[test]
#[should_panic(expected: 'BOUND_EXCEEDED')]
fn test_header_over_limit() {
    decode_segment(@encoded("header_513"), 512);
}

#[test]
#[should_panic(expected: 'BOUND_EXCEEDED')]
fn test_payload_over_limit() {
    decode_segment(@encoded("payload_2049"), 2048);
}

#[test]
#[should_panic(expected: 'BAD_UTF8')]
fn test_overlong() {
    validate_utf8(array![192, 128].span());
}

#[test]
#[should_panic(expected: 'BAD_UTF8')]
fn test_surrogate() {
    validate_utf8(array![237, 160, 128].span());
}

#[test]
#[should_panic(expected: 'BAD_UTF8')]
fn test_above_unicode_max() {
    validate_utf8(array![244, 144, 128, 128].span());
}

#[test]
#[should_panic(expected: 'BAD_UTF8')]
fn test_truncated() {
    validate_utf8(array![240, 144, 128].span());
}

#[test]
#[should_panic(expected: 'BAD_UTF8')]
fn test_truncated_after_leading_byte() {
    validate_utf8(array![0xc2].span());
}

#[test]
#[should_panic(expected: 'BAD_UTF8')]
fn test_later_continuation_below_range() {
    // The second byte is valid; only the third is checked against 0x80.
    validate_utf8(array![0xe2, 0x82, 0x7f].span());
}

#[test]
#[should_panic(expected: 'BAD_UTF8')]
fn test_later_continuation_above_range() {
    validate_utf8(array![0xe2, 0x82, 0xc0].span());
}

#[test]
#[should_panic(expected: 'BAD_UTF8')]
fn test_stray_continuation() {
    validate_utf8(array![128].span());
}

#[test]
#[should_panic(expected: 'BAD_UTF8')]
fn test_bad_continuation() {
    validate_utf8(array![194, 127].span());
}

fn sequence(count: usize) -> Span<u8> {
    let mut bytes = array![];
    for i in 0..count {
        bytes.append(((7 * i + 3) % 256).try_into().unwrap());
    }
    bytes.span()
}

#[test]
fn test_decode_across_byte_array_words() {
    // 62, 63 and 64 characters span three `ByteArray` words and all three final quantum sizes.
    let prefix: ByteArray = "AwoRGB8mLTQ7QklQV15lbHN6gYiPlp2kq7K5wMfO1dzj6vH4_wYNFBsiKTA3Pg";
    assert_eq!(decode_segment(@prefix, 46), sequence(46));
    assert_eq!(
        decode_segment(@"AwoRGB8mLTQ7QklQV15lbHN6gYiPlp2kq7K5wMfO1dzj6vH4_wYNFBsiKTA3PkU", 47),
        sequence(47)
    );
    assert_eq!(
        decode_segment(@"AwoRGB8mLTQ7QklQV15lbHN6gYiPlp2kq7K5wMfO1dzj6vH4_wYNFBsiKTA3PkVM", 48),
        sequence(48)
    );
}

#[test]
fn test_to_bytes_word_boundaries() {
    let lengths: Array<u32> = array![0, 1, 15, 16, 17, 30, 31, 32, 62, 63];
    for len in lengths {
        let mut value: ByteArray = "";
        for i in 0..len {
            value.append_byte((255 - i).try_into().unwrap());
        }
        assert_eq!(to_bytes(@value), as_span(value.clone()));
    }
}

#[test]
#[should_panic(expected: 'BOUND_EXCEEDED')]
fn test_bound_checked_before_alphabet() {
    // Four characters may decode to at most three bytes; the length is rejected before decoding.
    decode_segment(@"!!!!", 2);
}

#[test]
#[should_panic(expected: 'BAD_UTF8')]
fn test_payload_with_invalid_utf8_in_skipped_string() {
    let mut payload: ByteArray =
        "{\"iss\":\"accounts.google.com\",\"sub\":\"s\",\"aud\":\"a\",\"nonce\":\"0x1\",\"iat\":1,\"exp\":2,\"name\":\"";
    payload.append_byte(0xed);
    payload.append_byte(0xa0);
    payload.append_byte(0x80);
    payload.append(@"\"}");
    parse_payload(as_span(payload));
}
