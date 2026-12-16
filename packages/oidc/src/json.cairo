// SPDX-License-Identifier: MIT
// OpenZeppelin Contracts for Cairo v4.0.1 (oidc/src/json.cairo)

use core::num::traits::{CheckedAdd, CheckedMul};
use crate::encoding::{Errors as EncodingErrors, validate_utf8};

/// Decoded length bound of the `kid` header member, in bytes.
const MAX_KID_LEN: usize = 128;
/// Allows an HTTPS issuer with a tenant UUID and versioned path while bounding the bytes
/// copied into the registry lookup and identity hash.
const MAX_ISS_LEN: usize = 120;
/// Decoded length bound of the `aud` claim, in bytes.
const MAX_AUD_LEN: usize = 512;
/// Decoded length bound of the `sub` claim, in bytes.
const MAX_SUB_LEN: usize = 255;
/// Deepest accepted nesting of a skipped value. The top-level object is depth 0.
const MAX_DEPTH: u32 = 4;

pub mod Errors {
    pub const BAD_HEADER: felt252 = 'BAD_HEADER';
    pub const MISSING_CLAIM: felt252 = 'MISSING_CLAIM';
    pub const BAD_ISSUER: felt252 = 'BAD_ISSUER';
    pub const BAD_PAYLOAD: felt252 = 'BAD_PAYLOAD';
    pub const BAD_NBF: felt252 = 'BAD_NBF';
    pub const NOT_FLAT: felt252 = 'NOT_FLAT';
    pub const BAD_AZP: felt252 = 'BAD_AZP';
}

/// Which members an object consumes.
#[derive(Copy, Drop, PartialEq)]
enum Profile {
    /// Top-level header object: consumes `alg` and `kid`, rejects `crit`, holds only scalars.
    Header,
    /// Top-level payload object: consumes the V1 claims.
    Payload,
    /// Any object inside a skipped member: consumes nothing.
    Nested,
}

#[derive(Default, Drop)]
struct Members {
    alg: Option<Span<u8>>,
    kid: Option<Span<u8>>,
    iss: Option<Span<u8>>,
    aud: Option<Span<u8>>,
    sub: Option<Span<u8>>,
    nonce: Option<Span<u8>>,
    iat: Option<u64>,
    exp: Option<u64>,
    nbf: Option<u64>,
    /// Whether `azp` was seen: its value is validated but not used.
    azp: Option<()>,
}

/// The payload claims the verifier uses after parsing.
#[derive(Drop)]
pub(crate) struct Claims {
    /// Normalized issuer for both the registry lookup and the identity hash.
    pub iss: ByteArray,
    pub aud: ByteArray,
    pub sub: ByteArray,
    pub nonce: ByteArray,
    pub exp: u64,
}

/// Maps Google's legacy issuer to its HTTPS spelling and preserves every other issuer verbatim.
fn normalize_issuer(input: Span<u8>) -> ByteArray {
    assert(!input.is_empty() && input.len() <= MAX_ISS_LEN, Errors::BAD_ISSUER);
    let mut iss: ByteArray = "";
    for byte in input {
        assert(*byte >= 0x21 && *byte <= 0x7e, Errors::BAD_ISSUER);
        iss.append_byte(*byte);
    }
    if iss == "accounts.google.com" {
        "https://accounts.google.com"
    } else {
        iss
    }
}

/// Parses a decoded protected header and returns its `kid`.
///
/// The header is one flat object without whitespace or trailing bytes. `alg` and `kid` appear
/// exactly once as unescaped strings, `alg` is `RS256` and `kid` is 1 to 128 bytes. A member named
/// `crit` is rejected; any other member, including one whose name repeats, is skipped as validated
/// JSON without interpretation, so the cost stays linear in the header.
pub(crate) fn parse_header(bytes: Span<u8>) -> ByteArray {
    let m = parse(bytes, Profile::Header);
    assert(to_bytes(m.alg.expect(Errors::BAD_HEADER)) == "RS256", Errors::BAD_HEADER);
    let kid = m.kid.expect(Errors::BAD_HEADER);
    assert(!kid.is_empty(), Errors::BAD_HEADER);
    assert(kid.len() <= MAX_KID_LEN, EncodingErrors::BOUND_EXCEEDED);
    to_bytes(kid)
}

/// Parses a decoded payload and returns the claims the verifier uses.
///
/// `iss`, `aud`, `sub`, `nonce`, `exp` and `iat` are required; `azp` and `nbf` are optional. Each
/// consumed claim appears at most once, at the top level, as an unescaped string or an unsigned
/// decimal `u64`. `iss` is 1 to 120 bytes of printable ASCII without spaces. The registry decides
/// which issuers have active keys. `aud` (at most 512 bytes), `sub` (at most 255 bytes) and `azp`
/// are nonempty printable ASCII. Timestamps satisfy `iat < exp` and `nbf <= iat`. Any other member,
/// top-level or nested and including one whose name repeats, is skipped as validated JSON.
/// Nothing skipped is read, so the cost stays linear in the payload.
pub(crate) fn parse_payload(bytes: Span<u8>) -> Claims {
    let m = parse(bytes, Profile::Payload);
    let iss = normalize_issuer(m.iss.expect(Errors::MISSING_CLAIM));
    let aud = m.aud.expect(Errors::MISSING_CLAIM);
    let sub = m.sub.expect(Errors::MISSING_CLAIM);
    assert(aud.len() <= MAX_AUD_LEN && sub.len() <= MAX_SUB_LEN, EncodingErrors::BOUND_EXCEEDED);
    printable(aud, Errors::BAD_PAYLOAD);
    printable(sub, Errors::BAD_PAYLOAD);
    let iat = m.iat.expect(Errors::MISSING_CLAIM);
    let exp = m.exp.expect(Errors::MISSING_CLAIM);
    assert(iat < exp, Errors::BAD_PAYLOAD);
    if let Some(nbf) = m.nbf {
        assert(nbf <= iat, Errors::BAD_NBF);
    }
    Claims {
        iss,
        aud: to_bytes(aud),
        sub: to_bytes(sub),
        nonce: to_bytes(m.nonce.expect(Errors::MISSING_CLAIM)),
        exp,
    }
}

/// Validates the whole document as UTF-8, then parses it as exactly one object.
fn parse(mut input: Span<u8>, profile: Profile) -> Members {
    validate_utf8(input);
    let err = if profile == Profile::Header {
        Errors::BAD_HEADER
    } else {
        Errors::BAD_PAYLOAD
    };
    let mut m = Default::default();
    object(ref input, profile, 0, err, ref m);
    assert(input.is_empty(), err);
    m
}

fn peek(input: Span<u8>) -> u8 {
    if input.is_empty() {
        0
    } else {
        *input.at(0)
    }
}

fn take(ref input: Span<u8>, wanted: u8, err: felt252) {
    assert(*input.pop_front().expect(err) == wanted, err);
}

fn to_bytes(input: Span<u8>) -> ByteArray {
    let mut out: ByteArray = "";
    for byte in input {
        out.append_byte(*byte);
    }
    out
}

fn printable(input: Span<u8>, err: felt252) {
    assert(!input.is_empty(), err);
    for b in input {
        assert(*b >= 0x20 && *b <= 0x7e, err);
    }
}

fn digit(c: u8) -> bool {
    c >= '0' && c <= '9'
}

fn hex(c: u8) -> bool {
    digit(c) || (c >= 'A' && c <= 'F') || (c >= 'a' && c <= 'f')
}

/// Lexes one JSON string and returns its raw content between the quotes.
///
/// Only this lexer interprets quotes, so text inside a string is never read as a member. Raw
/// bytes below 0x20 are rejected. With `escapes`, each escape sequence must be valid and a `\u`
/// escape needs four hex digits (surrogate pairing is not checked); without it, any backslash is
/// rejected.
fn string_value(ref input: Span<u8>, escapes: bool, err: felt252) -> Span<u8> {
    take(ref input, '"', err);
    let start = input;
    loop {
        let c = *input.pop_front().expect(err);
        if c == '"' {
            break;
        }
        assert(c >= 0x20, err);
        if c == '\\' {
            assert(escapes, err);
            let e = *input.pop_front().expect(err);
            if e == 'u' {
                for _ in 0..4_u32 {
                    assert(hex(*input.pop_front().expect(err)), err);
                }
            } else {
                assert(
                    e == '"'
                        || e == '\\'
                        || e == '/'
                        || e == 'b'
                        || e == 'f'
                        || e == 'n'
                        || e == 'r'
                        || e == 't',
                    err,
                );
            }
        }
    }
    start.slice(0, start.len() - input.len() - 1)
}

/// Reads a consumed string claim: flat, unescaped.
fn claim_string(ref input: Span<u8>, err: felt252) -> Span<u8> {
    assert(peek(input) != '[' && peek(input) != '{', Errors::NOT_FLAT);
    string_value(ref input, false, err)
}

fn digits(ref input: Span<u8>, err: felt252) {
    assert(digit(peek(input)), err);
    while digit(peek(input)) {
        let _ = input.pop_front();
    }
}

fn integer_part(ref input: Span<u8>, err: felt252) {
    if peek(input) == '0' {
        let _ = input.pop_front();
    } else {
        digits(ref input, err);
    }
}

/// Reads a consumed numeric claim: `0` or a nonzero digit followed by digits, within `u64`.
fn timestamp(ref input: Span<u8>, err: felt252) -> u64 {
    assert(peek(input) != '[' && peek(input) != '{', Errors::NOT_FLAT);
    let start = input;
    integer_part(ref input, err);
    let mut value: u64 = 0;
    for b in start.slice(0, start.len() - input.len()) {
        value = value
            .checked_mul(10)
            .and_then(|v: u64| v.checked_add((*b - '0').into()))
            .expect(err);
    }
    value
}

/// Skips one number of the RFC 8259 grammar.
fn skip_number(ref input: Span<u8>, err: felt252) {
    if peek(input) == '-' {
        let _ = input.pop_front();
    }
    integer_part(ref input, err);
    if peek(input) == '.' {
        let _ = input.pop_front();
        digits(ref input, err);
    }
    let e = peek(input);
    if e == 'E' || e == 'e' {
        let _ = input.pop_front();
        let sign = peek(input);
        if sign == '-' || sign == '+' {
            let _ = input.pop_front();
        }
        digits(ref input, err);
    }
}

/// Packs a member name of at most five bytes into a felt for matching consumed names, or returns
/// zero. Raw bytes below 0x20 never reach here, so the packing is injective on those names.
fn short_name(name: Span<u8>) -> felt252 {
    if name.len() > 5 {
        return 0;
    }
    let mut key = 0;
    for b in name {
        key = key * 256 + (*b).into();
    }
    key
}

/// Parses one object at `depth` (the top-level object is depth 0).
///
/// Member names are unescaped strings. Claims are consumed only by the `Header` and `Payload`
/// profiles, that is, only from the top-level object, and each consumed claim appears there at most
/// once. Every other member, including one whose name repeats, is skipped as validated JSON:
/// nothing skipped is read, so names are never compared with each other and the cost stays linear
/// in the input.
fn object(ref input: Span<u8>, profile: Profile, depth: u32, err: felt252, ref m: Members) {
    take(ref input, '{', err);
    if peek(input) == '}' {
        let _ = input.pop_front();
        return;
    }
    loop {
        let key = short_name(string_value(ref input, false, err));
        take(ref input, ':', err);
        if profile == Profile::Header && key == 'alg' {
            put(ref m.alg, claim_string(ref input, err), err);
        } else if profile == Profile::Header && key == 'kid' {
            put(ref m.kid, claim_string(ref input, err), err);
        } else if profile == Profile::Header && key == 'crit' {
            core::panic_with_felt252(Errors::BAD_HEADER);
        } else if profile == Profile::Payload {
            match key {
                'iss' => put(ref m.iss, claim_string(ref input, err), err),
                'aud' => put(ref m.aud, claim_string(ref input, err), err),
                'sub' => put(ref m.sub, claim_string(ref input, err), err),
                'nonce' => put(ref m.nonce, claim_string(ref input, err), err),
                'azp' => put(
                    ref m.azp,
                    printable(claim_string(ref input, Errors::BAD_AZP), Errors::BAD_AZP),
                    err,
                ),
                'exp' => put(ref m.exp, timestamp(ref input, err), err),
                'iat' => put(ref m.iat, timestamp(ref input, err), err),
                'nbf' => put(ref m.nbf, timestamp(ref input, err), err),
                _ => skip_value(ref input, profile, depth, err, ref m),
            }
        } else {
            skip_value(ref input, profile, depth, err, ref m);
        }
        let delimiter = *input.pop_front().expect(err);
        if delimiter == '}' {
            break;
        }
        assert(delimiter == ',', err);
    }
}

/// Stores a consumed claim after its value is read, failing with `err` if it was already stored.
fn put<T, +Drop<T>>(ref slot: Option<T>, value: T, err: felt252) {
    assert(slot.is_none(), err);
    slot = Some(value);
}

/// Skips one value of any JSON type, validating its syntax. A nested object or array is one level
/// deeper than the object holding the member.
fn skip_value(ref input: Span<u8>, profile: Profile, depth: u32, err: felt252, ref m: Members) {
    let c = peek(input);
    if c == '{' || c == '[' {
        // Header members are always scalar. Nested values may reach depth 4.
        assert(profile != Profile::Header, Errors::NOT_FLAT);
        assert(depth < MAX_DEPTH, EncodingErrors::BOUND_EXCEEDED);
        if c == '{' {
            object(ref input, Profile::Nested, depth + 1, err, ref m);
        } else {
            let _ = input.pop_front();
            if peek(input) == ']' {
                let _ = input.pop_front();
                return;
            }
            loop {
                skip_value(ref input, Profile::Nested, depth + 1, err, ref m);
                let delimiter = *input.pop_front().expect(err);
                if delimiter == ']' {
                    break;
                }
                assert(delimiter == ',', err);
            };
        }
    } else if c == '"' {
        string_value(ref input, true, err);
    } else if c == 't' || c == 'f' || c == 'n' {
        let word: ByteArray = if c == 't' {
            "true"
        } else if c == 'f' {
            "false"
        } else {
            "null"
        };
        for b in word {
            take(ref input, b, err);
        }
    } else {
        skip_number(ref input, err);
    }
}
