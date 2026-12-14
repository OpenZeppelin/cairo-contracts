// SPDX-License-Identifier: MIT
// OpenZeppelin Contracts for Cairo v4.0.1 (oidc/src/encoding.cairo)
//
// `to_bytes` is derived from `social_account/src/jwt/parsing.cairo` of the Social-Account
// prototype at commit e1681348afbf5fc55ea410ea7ef93e1df575e969, Copyright (c) 2026 Keep Starknet
// Strange, used under the MIT License. See the package README for the full notice.

const POW120: NonZero<u128> = 0x1000000000000000000000000000000;

pub mod Errors {
    pub const BAD_LENGTH: felt252 = 'B64_BAD_LENGTH';
    pub const BAD_CHAR: felt252 = 'B64_BAD_CHAR';
    pub const BAD_UTF8: felt252 = 'BAD_UTF8';
    pub const BOUND_EXCEEDED: felt252 = 'BOUND_EXCEEDED';
}

/// Decodes one canonical, unpadded base64url segment whose decoded length is at most
/// `decoded_limit` bytes.
///
/// The encoded length is bounded before any byte is decoded. Only the URL alphabet is accepted,
/// with no padding, and the unused low bits of a final partial quantum must be zero, so every byte
/// string has exactly one accepted encoding.
pub(crate) fn decode_segment(encoded: @ByteArray, decoded_limit: usize) -> Span<u8> {
    let len = encoded.len();
    assert(len <= (decoded_limit * 4 + 2) / 3, Errors::BOUND_EXCEEDED);
    let remainder = len % 4;
    assert(remainder != 1, Errors::BAD_LENGTH);
    let mut out = array![];
    let mut acc: u32 = 0;
    let mut count: u32 = 0;
    for byte in to_bytes(encoded) {
        acc = acc * 64 + digit(*byte);
        count += 1;
        if count == 4 {
            let (b0, rest) = DivRem::div_rem(acc, 0x10000);
            let (b1, b2) = DivRem::div_rem(rest, 0x100);
            out.append(b0.try_into().unwrap());
            out.append(b1.try_into().unwrap());
            out.append(b2.try_into().unwrap());
            acc = 0;
            count = 0;
        }
    }
    if remainder == 2 {
        // 12 bits: one byte and four unused bits.
        let (b0, unused) = DivRem::div_rem(acc, 0x10);
        assert(unused == 0, Errors::BAD_LENGTH);
        out.append(b0.try_into().unwrap());
    } else if remainder == 3 {
        // 18 bits: two bytes and two unused bits.
        let (value, unused) = DivRem::div_rem(acc, 0x4);
        assert(unused == 0, Errors::BAD_LENGTH);
        let (b0, b1) = DivRem::div_rem(value, 0x100);
        out.append(b0.try_into().unwrap());
        out.append(b1.try_into().unwrap());
    }
    out.span()
}

/// Returns the bytes of the input `ByteArray`, read word by word from its serialization.
pub(crate) fn to_bytes(input: @ByteArray) -> Span<u8> {
    let mut words: Array<felt252> = array![];
    input.serialize(ref words);
    let mut words = words.span();
    let full_words: usize = (*words.pop_front().unwrap()).try_into().unwrap();
    let mut out: Array<u8> = array![];
    for _ in 0..full_words {
        push_word(ref out, *words.pop_front().unwrap(), 31);
    }
    let pending = *words.pop_front().unwrap();
    let pending_len: usize = (*words.pop_front().unwrap()).try_into().unwrap();
    push_word(ref out, pending, pending_len);
    out.span()
}

/// Appends the `len` low-order bytes of `word`, most significant first.
fn push_word(ref out: Array<u8>, word: felt252, len: usize) {
    let w: u256 = word.into();
    if len > 16 {
        push_bytes(ref out, w.high, len - 16);
        push_bytes(ref out, w.low, 16);
    } else {
        push_bytes(ref out, w.low, len);
    }
}

/// Appends the `len` low-order bytes of `x`, most significant first.
fn push_bytes(ref out: Array<u8>, x: u128, len: usize) {
    // Move the first wanted byte into the top byte of the u128, then peel one byte per round.
    let mut x = x;
    for _ in 0..(16 - len) {
        x = x * 256;
    }
    for _ in 0..len {
        let (b, rem) = DivRem::div_rem(x, POW120);
        out.append(b.try_into().unwrap());
        x = rem * 256;
    }
}

/// Value of each base64url digit by byte, and 255 for every other byte.
const DIGITS: [u8; 256] = [
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
    255, 255, 255, 255, 255, 255, 255, 62, 255, 255, 52, 53, 54, 55, 56, 57, 58, 59, 60, 61, 255,
    255, 255, 255, 255, 255, 255, 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18,
    19, 20, 21, 22, 23, 24, 25, 255, 255, 255, 255, 63, 255, 26, 27, 28, 29, 30, 31, 32, 33, 34, 35,
    36, 37, 38, 39, 40, 41, 42, 43, 44, 45, 46, 47, 48, 49, 50, 51, 255, 255, 255, 255, 255, 255,
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
    255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255, 255,
];

/// Returns the value of one base64url digit, panicking on any other byte.
fn digit(byte: u8) -> u32 {
    let value = *DIGITS.span()[byte.into()];
    assert(value != 255, Errors::BAD_CHAR);
    value.into()
}

/// Panics unless `bytes` is valid UTF-8 as defined by RFC 3629.
///
/// The accepted ranges of each leading byte and its first continuation byte exclude overlong
/// forms, encoded surrogates (U+D800 to U+DFFF) and code points above U+10FFFF.
pub(crate) fn validate_utf8(mut bytes: Span<u8>) {
    while let Some(first) = bytes.pop_front() {
        let c = *first;
        if c < 0x80 {
            continue;
        }
        let (count, low, high): (u32, u8, u8) = if c >= 0xc2 && c <= 0xdf {
            (1, 0x80, 0xbf)
        } else if c == 0xe0 {
            (2, 0xa0, 0xbf)
        } else if c == 0xed {
            (2, 0x80, 0x9f)
        } else if c >= 0xe1 && c <= 0xef {
            (2, 0x80, 0xbf)
        } else if c == 0xf0 {
            (3, 0x90, 0xbf)
        } else if c == 0xf4 {
            (3, 0x80, 0x8f)
        } else if c >= 0xf1 && c <= 0xf3 {
            (3, 0x80, 0xbf)
        } else {
            core::panic_with_felt252(Errors::BAD_UTF8)
        };
        let second = *bytes.pop_front().expect(Errors::BAD_UTF8);
        assert(second >= low && second <= high, Errors::BAD_UTF8);
        for _ in 1..count {
            let next = *bytes.pop_front().expect(Errors::BAD_UTF8);
            assert(next >= 0x80 && next <= 0xbf, Errors::BAD_UTF8);
        }
    }
}
