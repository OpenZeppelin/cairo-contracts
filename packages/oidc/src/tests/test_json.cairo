// SPDX-License-Identifier: MIT
// OpenZeppelin Contracts for Cairo v4.0.1 (oidc/src/tests/test_json.cairo)

use openzeppelin_testing::declare_and_deploy;
use crate::json::{Claims, parse_header, parse_payload};
use crate::tests::common::{as_span, repeat};
use crate::verifier::identity;

#[starknet::interface]
trait IProfileProbe<T> {
    fn parse(self: @T, header: bool, input: ByteArray);
}

#[starknet::contract]
mod ProfileProbe {
    use super::{IProfileProbe, as_span, parse_header, parse_payload};
    #[storage]
    struct Storage {}
    #[abi(embed_v0)]
    impl ProbeImpl of IProfileProbe<ContractState> {
        fn parse(self: @ContractState, header: bool, input: ByteArray) {
            if header {
                parse_header(as_span(input));
            } else {
                parse_payload(as_span(input));
            }
        }
    }
}

fn probe() -> IProfileProbeSafeDispatcher {
    IProfileProbeSafeDispatcher { contract_address: declare_and_deploy("ProfileProbe", array![]) }
}

#[feature("safe_dispatcher")]
fn rejects(p: IProfileProbeSafeDispatcher, header: bool, input: ByteArray, expected: felt252) {
    let error = p.parse(header, input.clone()).unwrap_err();
    assert_eq!(*error.at(0), expected, "input {}", input);
}

fn payload(iat: ByteArray, exp: ByteArray, extra: ByteArray) -> ByteArray {
    "{\"iss\":\"accounts.google.com\",\"sub\":\"s\",\"aud\":\"a\",\"nonce\":\"0x1\",\"iat\":"
        + iat
        + ",\"exp\":"
        + exp
        + extra
        + "}"
}

fn with_extra(extra: ByteArray) -> ByteArray {
    payload("1", "2", extra)
}

fn identity_json(iss: ByteArray, aud: ByteArray, sub: ByteArray) -> ByteArray {
    "{\"iss\":\""
        + iss
        + "\",\"aud\":\""
        + aud
        + "\",\"sub\":\""
        + sub
        + "\",\"iat\":1,\"exp\":2,\"nonce\":\"0x1\"}"
}

fn ids(iss: ByteArray, aud: ByteArray, sub: ByteArray) -> Claims {
    parse_payload(as_span(identity_json(iss, aud, sub)))
}

#[test]
fn test_optional_claims_and_nested_skipped_values() {
    let extra: ByteArray =
        ",\"name\":\"\\\",\\\"sub\\\":\\\"x\\\\\\\",\\\"nonce\\\":\\\"0x1\",\"azp\":\"mobile\",\"nbf\":1,\"skip\":[{\"sub\":\"evil\",\"aud\":[{\"nonce\":\"other\"}]}],\"num\":-1.5e+2,\"surrogate\":\"\\uD800\",\"sibling\":{\"sub\":null},\"arrays\":[true,false,{},[]]";
    let claims = parse_payload(as_span(with_extra(extra)));
    assert_eq!(claims.sub, "s");
    assert_eq!(claims.aud, "a");
    assert_eq!(claims.nonce, "0x1");
    assert_eq!(claims.exp, 2);
    assert_eq!(parse_payload(as_span(with_extra(",\"nbf\":0"))).exp, 2);
}

#[test]
fn test_second_consumed_member_is_rejected_with_the_profile_error() {
    let p = probe();
    let header = "{\"alg\":\"RS256\",\"kid\":\"k\"";
    rejects(p, true, header.clone() + ",\"alg\":\"RS256\"}", 'BAD_HEADER');
    rejects(p, true, header + ",\"kid\":\"k\"}", 'BAD_HEADER');
    // Each second occurrence repeats a valid value, so only the repetition is rejected.
    let seconds: Array<ByteArray> = array![
        ",\"iss\":\"accounts.google.com\"", ",\"aud\":\"a\"", ",\"sub\":\"s\"",
        ",\"nonce\":\"0x1\"", ",\"exp\":2", ",\"iat\":1", ",\"nbf\":1,\"nbf\":1",
        ",\"azp\":\"a\",\"azp\":\"a\"",
    ];
    for second in seconds {
        rejects(p, false, with_extra(second), 'BAD_PAYLOAD');
    }
    // A second occurrence whose value fails a check made while reading it reports that error.
    rejects(p, false, with_extra(",\"azp\":\"a\",\"azp\":1"), 'BAD_AZP');
    rejects(p, false, with_extra(",\"sub\":{}"), 'NOT_FLAT');
    // Issuer validation follows parsing, so a duplicate takes precedence over an empty issuer.
    rejects(p, false, with_extra(",\"iss\":\"\""), 'BAD_PAYLOAD');
}

#[test]
fn test_repeated_skipped_members_are_accepted() {
    let header = "{\"typ\":\"JWT\",\"alg\":\"RS256\",\"typ\":1,\"kid\":\"k\"}";
    assert_eq!(parse_header(as_span(header)), "k");
    let claims = parse_payload(
        as_span(
            with_extra(",\"x\":1,\"x\":\"y\",\"o\":{\"k\":1,\"k\":{\"k\":2,\"k\":2}},\"o\":[]"),
        ),
    );
    assert_eq!(claims.aud, "a");
    assert_eq!(claims.sub, "s");
    assert_eq!(claims.nonce, "0x1");
    assert_eq!(claims.exp, 2);
}

#[test]
fn test_nested_members_named_like_claims_are_not_consumed() {
    let claims = parse_payload(
        as_span(
            with_extra(
                ",\"x\":{\"sub\":\"other\",\"aud\":\"b\",\"exp\":9},\"y\":[{\"sub\":\"t\",\"sub\":\"u\"}]",
            ),
        ),
    );
    assert_eq!(claims.aud, "a");
    assert_eq!(claims.sub, "s");
    assert_eq!(claims.exp, 2);
}

#[test]
fn test_header_and_claim_bounds_and_google_spellings() {
    let kid = repeat(107, 128);
    assert_eq!(
        parse_header(
            as_span("{\"alg\":\"RS256\",\"kid\":\"" + kid.clone() + "\",\"typ\":\"JWT\"}")
        ),
        kid
    );
    let aud = repeat(97, 512);
    let sub = repeat(115, 255);
    let short = ids("accounts.google.com", aud.clone(), sub.clone());
    let long = ids("https://accounts.google.com", aud, sub);
    assert_eq!(short.iss, long.iss);
    assert_eq!(identity(@short, 17), identity(@long, 17));
    assert_eq!(
        parse_payload(
            as_span(
                payload(
                    "18446744073709551614", "18446744073709551615", ",\"nbf\":18446744073709551614"
                )
            )
        )
            .exp,
        0xffffffffffffffff
    );
}

#[test]
fn test_invalid_header_profile() {
    let p = probe();
    rejects(p, true, "{\"alg\":\"RS256\",\"kid\":\"a\",\"crit\":null}", 'BAD_HEADER');
    rejects(p, true, "{\"alg\":\"none\",\"kid\":\"x\"}", 'BAD_HEADER');
    rejects(p, true, "{\"alg\":\"RS256\",\"kid\":\"\"}", 'BAD_HEADER');
    rejects(p, true, "{\"alg\":\"RS256\"}", 'BAD_HEADER');
    rejects(p, true, "{\"kid\":\"k\"}", 'BAD_HEADER');
    rejects(p, true, "{\"alg\":\"RS256\",\"kid\":\"x\",\"skip\":[]}", 'NOT_FLAT');
    rejects(p, true, "{\"alg\":\"RS256\",\"kid\":\"x\",\"skip\":{}}", 'NOT_FLAT');
    rejects(p, true, "{\"alg\":\"RS256\",\"kid\":{}}", 'NOT_FLAT');
    rejects(p, true, "{\"a\\u006cg\":\"RS256\",\"kid\":\"x\"}", 'BAD_HEADER');
    rejects(p, true, "{\"alg\":\"R\\u0053256\",\"kid\":\"k\"}", 'BAD_HEADER');
    rejects(p, true, "{\"alg\":\"RS256\",\"kid\":\"\\u006b\"}", 'BAD_HEADER');
    rejects(p, true, "{\"alg\":\"RS256\", \"kid\":\"k\"}", 'BAD_HEADER');
    rejects(p, true, "{\"alg\":\"RS256\",\"kid\":\"k\"}{}", 'BAD_HEADER');
    rejects(p, true, "{\"alg\":\"RS256\",\"kid\":\"" + repeat(107, 129) + "\"}", 'BOUND_EXCEEDED');
    rejects(p, true, "{\"alg\":256,\"kid\":\"k\"}", 'BAD_HEADER');
    rejects(p, true, "{\"alg\":\"RS256\",\"kid\":7}", 'BAD_HEADER');
    rejects(p, true, "", 'BAD_HEADER');
}

#[test]
fn test_structural_bytes_are_checked() {
    // Each expected `{`, `:` and opening quote is compared, not merely consumed.
    let p = probe();
    rejects(p, true, "[\"alg\":\"RS256\",\"kid\":\"k\"}", 'BAD_HEADER');
    rejects(p, true, "{\"alg\";\"RS256\",\"kid\":\"k\"}", 'BAD_HEADER');
    rejects(p, true, "{\"alg\":\"RS256\",xkid\":\"k\"}", 'BAD_HEADER');
    rejects(p, true, "{\"alg\":xRS256\",\"kid\":\"k\"}", 'BAD_HEADER');
    // Member and element separators are compared too.
    rejects(p, true, "{\"alg\":\"RS256\";\"kid\":\"k\"}", 'BAD_HEADER');
    rejects(p, false, with_extra(",\"o\":{\"a\":1;\"b\":2}"), 'BAD_PAYLOAD');
    rejects(p, false, with_extra(",\"o\":[1;2]"), 'BAD_PAYLOAD');
}

#[test]
fn test_every_json_escape_is_accepted_in_skipped_strings() {
    // One skipped member per escape, so that rejecting any single escape fails this test.
    let escapes: Array<ByteArray> = array![
        "\\\"", "\\\\", "\\/", "\\b", "\\f", "\\n", "\\r", "\\t", "\\u00aF",
    ];
    for escape in escapes {
        parse_payload(as_span(with_extra(",\"x\":\"" + escape + "\"")));
    }
}

#[test]
fn test_digit_hex_and_control_byte_class_boundaries() {
    // The first and last member of each class is accepted.
    for value in array!["0", "9", "\"\\u09AF\"", "\"\\uafAF\"", "\" \""] {
        parse_payload(as_span(with_extra(",\"x\":" + value)));
    }
    // The byte just outside each end of each class is rejected: `/` and `:` around the digits,
    // `@`, `G`, a backtick and `g` around the hex letters, and 0x1f below the raw string bytes.
    let p = probe();
    for value in array!["1/", "1:", "/", ":"] {
        rejects(p, false, with_extra(",\"x\":" + value), 'BAD_PAYLOAD');
    }
    for digit in array!["/", ":", "@", "G", "`", "g"] {
        rejects(p, false, with_extra(",\"x\":\"\\u000" + digit + "\""), 'BAD_PAYLOAD');
    }
    rejects(p, false, with_extra(",\"x\":\"a" + repeat(0x1f, 1) + "\""), 'BAD_PAYLOAD');
}

#[test]
fn test_number_grammar_alternatives() {
    // RFC 8259 section 6: each alternative of the sign, integer, fraction and exponent parts is
    // accepted on its own, in a skipped member.
    for value in array![
        "1E2", "1E+2", "1E-2", "1e2", "1e+2", "1e-2", "-1", "-0", "0", "10", "0.5", "-1.25E-3",
    ] {
        parse_payload(as_span(with_extra(",\"x\":" + value)));
    }
    let p = probe();
    for value in array![
        "1E", "1E+", "1Ee2", "1e", "1e-", "1E++2", "+1", "--1", "-", "01", "-01", ".5", "1.",
        "1.e2", "1.5.2",
    ] {
        rejects(p, false, with_extra(",\"x\":" + value), 'BAD_PAYLOAD');
    }
}

#[test]
fn test_literal_alternatives() {
    for value in array!["true", "false", "null"] {
        parse_payload(as_span(with_extra(",\"x\":" + value)));
    }
    let p = probe();
    for value in array!["True", "fals", "falsE", "nul", "nulll", "t"] {
        rejects(p, false, with_extra(",\"x\":" + value), 'BAD_PAYLOAD');
    }
}

#[test]
fn test_input_ending_inside_a_value_is_rejected_with_the_profile_error() {
    let p = probe();
    let truncated: Array<ByteArray> = array![
        "{\"iss\":\"accounts.google", "{\"x\":\"\\", "{\"x\":\"\\u00", "{\"iss\":\"a\"",
        "{\"x\":[1",
    ];
    for input in truncated {
        rejects(p, false, input, 'BAD_PAYLOAD');
    }
}

#[test]
fn test_header_member_names_are_skipped_outside_the_header() {
    // `alg`, `kid` and `crit` are consumed only from the header object. In the payload, at the
    // top level or nested, they are skipped like any other member, whatever their value.
    let extras: Array<ByteArray> = array![
        ",\"alg\":1", ",\"kid\":{\"a\":[1]}", ",\"crit\":[\"exp\"]", ",\"alg\":\"\\u0041\"",
        ",\"o\":{\"alg\":2,\"kid\":null,\"crit\":true}",
    ];
    for extra in extras {
        parse_payload(as_span(with_extra(extra)));
    }
}

#[test]
fn test_header_skips_other_members() {
    // Any other member, including payload claim names and escaped values, is not interpreted.
    let header = "{\"typ\":\"J\\u0057T\",\"iss\":1,\"x5t\":null,\"alg\":\"RS256\",\"kid\":\"k\"}";
    assert_eq!(parse_header(as_span(header)), "k");
}

#[test]
fn test_invalid_skipped_members() {
    let p = probe();
    rejects(p, false, with_extra(",\"nest\":[{\"a\":[{\"b\":[]}]}]"), 'BOUND_EXCEEDED');
    rejects(p, false, with_extra(",\"o\":[{\"\\u0061\":1}]"), 'BAD_PAYLOAD');
    rejects(p, false, with_extra(",\"o\":[1,]"), 'BAD_PAYLOAD');
    rejects(p, false, with_extra(",\"flag\":tru"), 'BAD_PAYLOAD');
    rejects(p, false, with_extra(",\"x\":01"), 'BAD_PAYLOAD');
    rejects(p, false, with_extra(",\"x\":1."), 'BAD_PAYLOAD');
    rejects(p, false, with_extra(",\"x\":-1E+"), 'BAD_PAYLOAD');
    rejects(p, false, with_extra(",\"x\":\"\\u12\""), 'BAD_PAYLOAD');
    rejects(p, false, with_extra(",\"x\":\"\\u123G\""), 'BAD_PAYLOAD');
    rejects(p, false, with_extra(",\"x\":\"\\x\""), 'BAD_PAYLOAD');
    rejects(p, false, with_extra(",\"x\":\"a\nb\""), 'BAD_PAYLOAD');
    rejects(p, false, with_extra(", \"x\":true"), 'BAD_PAYLOAD');
}

#[test]
fn test_timestamp_grammar_and_order() {
    let p = probe();
    for invalid in array!["", "01", "+1", "-1", "1.5", "1e1", "18446744073709551616", "\"1\""] {
        rejects(p, false, payload(invalid.clone(), "2", ""), 'BAD_PAYLOAD');
        rejects(p, false, payload("1", invalid.clone(), ""), 'BAD_PAYLOAD');
        rejects(p, false, payload("1", "2", ",\"nbf\":" + invalid), 'BAD_PAYLOAD');
    }
    rejects(p, false, payload("2", "2", ""), 'BAD_PAYLOAD');
    rejects(p, false, payload("3", "2", ""), 'BAD_PAYLOAD');
    rejects(p, false, with_extra(",\"nbf\":2"), 'BAD_NBF');
}

#[test]
fn test_consumed_claims_and_required_fields() {
    let p = probe();
    rejects(p, false, with_extra(",\"azp\":\"\""), 'BAD_AZP');
    rejects(p, false, with_extra(",\"azp\":\"\\u0061\""), 'BAD_AZP');
    rejects(p, false, with_extra(",\"azp\":1"), 'BAD_AZP');
    rejects(p, false, with_extra(",\"azp\":{}"), 'NOT_FLAT');
    rejects(p, false, with_extra(",\"azp\":\"" + repeat(0x7f, 1) + "\""), 'BAD_AZP');
    rejects(p, false, with_extra(",\"\\u0065xp\":1"), 'BAD_PAYLOAD');
    rejects(
        p,
        false,
        "{\"iss\":\"accounts.google.com\",\"aud\":\"a\",\"iat\":1,\"exp\":2,\"nonce\":\"0x1\"}",
        'MISSING_CLAIM',
    );
    rejects(
        p,
        false,
        "{\"iss\":\"accounts.google.com\",\"sub\":\"s\",\"iat\":1,\"exp\":2,\"nonce\":\"0x1\"}",
        'MISSING_CLAIM',
    );
    rejects(
        p,
        false,
        "{\"iss\":\"accounts.google.com\",\"sub\":\"s\",\"aud\":\"a\",\"exp\":2,\"nonce\":\"0x1\"}",
        'MISSING_CLAIM',
    );
    rejects(
        p,
        false,
        "{\"iss\":\"accounts.google.com\",\"sub\":\"s\",\"aud\":\"a\",\"iat\":1,\"nonce\":\"0x1\"}",
        'MISSING_CLAIM',
    );
    rejects(
        p,
        false,
        "{\"sub\":\"s\",\"aud\":\"a\",\"iat\":1,\"exp\":2,\"nonce\":\"0x1\"}",
        'MISSING_CLAIM',
    );
    rejects(
        p,
        false,
        "{\"iss\":\"accounts.google.com\",\"sub\":\"s\",\"aud\":\"a\",\"iat\":1,\"exp\":2}",
        'MISSING_CLAIM',
    );
    rejects(p, false, with_extra("") + "x", 'BAD_PAYLOAD');
    rejects(p, false, "{\"sub\":{}}", 'NOT_FLAT');
    rejects(p, false, "{\"exp\":[]}", 'NOT_FLAT');
    // Both opening brackets are reported as nesting, for string and numeric claims.
    rejects(p, false, "{\"sub\":[]}", 'NOT_FLAT');
    rejects(p, false, "{\"exp\":{}}", 'NOT_FLAT');
    rejects(p, true, "{\"alg\":\"RS256\",\"kid\":[]}", 'NOT_FLAT');
}

#[test]
fn test_issuer_character_and_length_limits() {
    assert_eq!(ids("!", "a", "s").iss, "!");
    // Both endpoints of the allowed character range, with case preserved at 120 bytes.
    let issuer = "!" + repeat('A', 118) + "~";
    assert_eq!(ids(issuer.clone(), "a", "s").iss, issuer);
    let p = probe();
    for invalid in array!["", repeat('a', 121), "a b", repeat(0x7f, 1)] {
        rejects(p, false, identity_json(invalid, "a", "s"), 'BAD_ISSUER');
    }
}

#[test]
fn test_identity_claim_character_and_length_limits() {
    let p = probe();
    rejects(p, false, identity_json("accounts.google.com", repeat(97, 513), "s"), 'BOUND_EXCEEDED');
    rejects(
        p, false, identity_json("accounts.google.com", "a", repeat(115, 256)), 'BOUND_EXCEEDED',
    );
    for invalid in array!["", repeat(0x7f, 1), repeat(0xc3, 1) + repeat(0xa9, 1)] {
        rejects(
            p, false, identity_json("accounts.google.com", invalid.clone(), "s"), 'BAD_PAYLOAD',
        );
        rejects(p, false, identity_json("accounts.google.com", "a", invalid), 'BAD_PAYLOAD');
    }
    // Both ends of the printable range are accepted in `aud`, `sub` and `azp`.
    let claims = ids("accounts.google.com", " ~", "~ ");
    assert_eq!(claims.aud, " ~");
    assert_eq!(claims.sub, "~ ");
    parse_payload(as_span(with_extra(",\"azp\":\" ~\"")));
}

#[test]
fn test_depth_counts_objects_and_arrays_alike() {
    let p = probe();
    // Depth 4 with objects only, and with arrays only, is accepted.
    let objects = parse_payload(as_span(with_extra(",\"o\":{\"a\":{\"b\":{\"c\":{}}}}")));
    assert_eq!(objects.sub, "s");
    let arrays = parse_payload(as_span(with_extra(",\"o\":[[[[]]]]")));
    assert_eq!(arrays.sub, "s");
    // Depth 5 with objects only, and with arrays only, is rejected.
    rejects(p, false, with_extra(",\"o\":{\"a\":{\"b\":{\"c\":{\"d\":{}}}}}"), 'BOUND_EXCEEDED');
    rejects(p, false, with_extra(",\"o\":[[[[[]]]]]"), 'BOUND_EXCEEDED');
}
