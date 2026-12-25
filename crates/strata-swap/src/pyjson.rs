//! A JSON serializer that matches CPython's `json.dumps(obj)` byte-for-byte
//! for the shapes this shim emits — default separators `(", ", ": ")`,
//! `ensure_ascii=True`, Python's float repr. The live Python shim's own
//! responses are scraped by nothing, but the metrics JSON and the Prometheus
//! text are compared against each other by hand during deploys, and the
//! swap/metrics payloads feed Grafana panels whose value formatting was
//! tuned against the Python output.
//!
//! Object key order is preserved (the config uses `preserve_order`, and
//! Python dicts keep insertion order), which serde_json's default map does
//! not.

use std::fmt::Write as _;

/// A JSON value that keeps its object key order.
pub enum Json {
    Null,
    Bool(bool),
    Int(i64),
    /// Any f64 — including integral ones, which Python renders "X.0".
    Float(f64),
    /// An integer outside i64/u64, or one whose exact text must survive a
    /// Python json.loads/json.dumps round trip.
    RawNumber(String),
    Str(String),
    Arr(Vec<Json>),
    Obj(Vec<(String, Json)>),
}

impl From<bool> for Json {
    fn from(v: bool) -> Json {
        Json::Bool(v)
    }
}
impl From<i64> for Json {
    fn from(v: i64) -> Json {
        Json::Int(v)
    }
}
impl From<u32> for Json {
    fn from(v: u32) -> Json {
        Json::Int(v as i64)
    }
}
impl From<usize> for Json {
    fn from(v: usize) -> Json {
        Json::Int(v as i64)
    }
}
impl From<f64> for Json {
    fn from(v: f64) -> Json {
        Json::Float(v)
    }
}
impl From<&str> for Json {
    fn from(v: &str) -> Json {
        Json::Str(v.to_string())
    }
}
impl From<String> for Json {
    fn from(v: String) -> Json {
        Json::Str(v)
    }
}
impl<T: Into<Json>> From<Option<T>> for Json {
    fn from(v: Option<T>) -> Json {
        match v {
            Some(t) => t.into(),
            None => Json::Null,
        }
    }
}
impl<T: Into<Json>> From<Vec<T>> for Json {
    fn from(v: Vec<T>) -> Json {
        Json::Arr(v.into_iter().map(Into::into).collect())
    }
}

struct NonfiniteMarkers {
    nan: String,
    infinity: String,
    negative_infinity: String,
}

fn from_value_inner(v: &serde_json::Value, markers: Option<&NonfiniteMarkers>) -> Json {
    match v {
        serde_json::Value::Null => Json::Null,
        serde_json::Value::Bool(b) => Json::Bool(*b),
        serde_json::Value::Number(n) => {
            let text = n.to_string();
            if text.contains(['.', 'e', 'E']) {
                // Python parses a JSON float to a binary float, then dumps its
                // normalized representation (including Infinity for overflow).
                Json::Float(n.as_f64().unwrap_or_else(|| text.parse().unwrap_or(0.0)))
            } else if text == "-0" {
                // Python's int('-0') is 0, and json.dumps emits "0".
                Json::Int(0)
            } else if let Some(i) = n.as_i64() {
                Json::Int(i)
            } else {
                // Python ints are arbitrary precision. Keep the source text
                // rather than rounding a large integer through f64.
                Json::RawNumber(text)
            }
        }
        serde_json::Value::String(s) => {
            if let Some(m) = markers {
                if s == &m.nan {
                    return Json::Float(f64::NAN);
                }
                if s == &m.infinity {
                    return Json::Float(f64::INFINITY);
                }
                if s == &m.negative_infinity {
                    return Json::Float(f64::NEG_INFINITY);
                }
            }
            Json::Str(s.clone())
        }
        serde_json::Value::Array(a) => a
            .iter()
            .map(|item| from_value_inner(item, markers))
            .collect::<Vec<_>>()
            .into(),
        serde_json::Value::Object(m) => {
            let mut out = Vec::with_capacity(m.len());
            for (k, val) in m {
                out.push((k.clone(), from_value_inner(val, markers)));
            }
            Json::Obj(out)
        }
    }
}

/// Convert a serde_json value (what metrics.rs builds) into our Json.
pub fn from_value(v: &serde_json::Value) -> Json {
    from_value_inner(v, None)
}

/// Parse with the parts of CPython's `json.loads` that serde_json does not
/// accept: arbitrary-size integers and the non-standard NaN/Infinity values.
/// The latter are temporarily replaced by collision-free string markers outside
/// JSON strings, then converted back to the corresponding f64 values.
pub fn parse_python(text: &str) -> Option<Json> {
    let (sanitized, markers) = sanitize_nonfinite(text);
    let value = serde_json::from_str::<serde_json::Value>(&sanitized).ok()?;
    Some(from_value_inner(&value, Some(&markers)))
}

fn sanitize_nonfinite(input: &str) -> (String, NonfiniteMarkers) {
    let mut next = 0u32;
    let mut make_marker = |kind: &str| loop {
        let candidate = format!("__strata_swap_{kind}_{next}__");
        next += 1;
        if !input.contains(&candidate) {
            return candidate;
        }
    };
    let markers = NonfiniteMarkers {
        nan: make_marker("nan"),
        infinity: make_marker("infinity"),
        negative_infinity: make_marker("negative_infinity"),
    };

    let bytes = input.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0usize;
    let mut in_string = false;
    while i < bytes.len() {
        let b = bytes[i];
        if in_string {
            out.push(b);
            if b == b'\\' && i + 1 < bytes.len() {
                i += 1;
                out.push(bytes[i]);
            } else if b == b'"' {
                in_string = false;
            }
            i += 1;
            continue;
        }
        match b {
            b'"' => {
                in_string = true;
                out.push(b);
                i += 1;
            }
            b'N' if bytes[i..].starts_with(b"NaN") => {
                out.extend_from_slice(format!("\"{}\"", markers.nan).as_bytes());
                i += 3;
            }
            b'I' if bytes[i..].starts_with(b"Infinity") => {
                out.extend_from_slice(format!("\"{}\"", markers.infinity).as_bytes());
                i += 8;
            }
            b'-' if bytes[i..].starts_with(b"-Infinity") => {
                out.extend_from_slice(format!("\"{}\"", markers.negative_infinity).as_bytes());
                i += 9;
            }
            _ => {
                out.push(b);
                i += 1;
            }
        }
    }
    (
        String::from_utf8(out).expect("JSON input remains UTF-8"),
        markers,
    )
}

/// Python's `json.dumps` of one value (default separators `", "`, `": "`).
pub fn dumps(v: &Json) -> String {
    let mut s = String::new();
    write_value(&mut s, v, false);
    s
}

/// Python's `json.dumps(v, separators=(",", ":"))` — the alias body rewrite
/// in strata-swap.py uses exactly this. ensure_ascii still applies.
pub fn dumps_compact(v: &Json) -> String {
    let mut s = String::new();
    write_value(&mut s, v, true);
    s
}

fn write_value(s: &mut String, v: &Json, compact: bool) {
    let item_sep = if compact { "," } else { ", " };
    let kv_sep = if compact { ":" } else { ": " };
    match v {
        Json::Null => s.push_str("null"),
        Json::Bool(true) => s.push_str("true"),
        Json::Bool(false) => s.push_str("false"),
        Json::Int(i) => {
            let _ = write!(s, "{i}");
        }
        Json::RawNumber(n) => s.push_str(n),
        Json::Float(f) => s.push_str(&py_float(*f)),
        Json::Str(t) => write_string(s, t),
        Json::Arr(a) => {
            s.push('[');
            for (i, item) in a.iter().enumerate() {
                if i > 0 {
                    s.push_str(item_sep);
                }
                write_value(s, item, compact);
            }
            s.push(']');
        }
        Json::Obj(o) => {
            s.push('{');
            for (i, (k, val)) in o.iter().enumerate() {
                if i > 0 {
                    s.push_str(item_sep);
                }
                write_string(s, k);
                s.push_str(kv_sep);
                write_value(s, val, compact);
            }
            s.push('}');
        }
    }
}

/// Python's `json.dumps(float)` — the repr algorithm:
/// - scientific notation when |v| >= 1e16 or 0 < |v| < 1e-4, with a signed
///   two-digit-minimum exponent ("1e+16", "1.5e-07")
/// - otherwise fixed notation with a trailing ".0" for integral values
///
/// Rust's `{}` gives the shortest round-trip decimal in fixed notation and
/// `{:e}` the same digits in scientific notation, so both branches reuse
/// them and only re-format the exponent.
fn py_float(v: f64) -> String {
    if v.is_nan() {
        return "NaN".into();
    }
    if v.is_infinite() {
        return if v > 0.0 {
            "Infinity".into()
        } else {
            "-Infinity".into()
        };
    }
    let av = v.abs();
    if av >= 1e16 || (av != 0.0 && av < 1e-4) {
        // e.g. format!("{:e}", 1e16) == "1e16", format!("{:e}", 1.5e-7) ==
        // "1.5e-7" — mantissa already shortest round-trip, sign included.
        let sci = format!("{v:e}");
        let (mant_full, exp) = sci.split_once('e').unwrap();
        let neg = mant_full.starts_with('-');
        let mant = mant_full.trim_start_matches('-');
        let e: i32 = exp.parse().unwrap_or(0);
        let esign = if e >= 0 { '+' } else { '-' };
        format!(
            "{}{mant}e{}{:02}",
            if neg { "-" } else { "" },
            esign,
            e.abs()
        )
    } else {
        // Display never uses scientific notation and always round-trips
        // shortest; Python only adds the ".0" that integral values lack.
        let s = format!("{v}");
        if s.contains('.') {
            s
        } else {
            format!("{s}.0")
        }
    }
}

fn write_string(s: &mut String, t: &str) {
    s.push('"');
    for c in t.chars() {
        match c {
            '"' => s.push_str("\\\""),
            '\\' => s.push_str("\\\\"),
            '\n' => s.push_str("\\n"),
            '\r' => s.push_str("\\r"),
            '\t' => s.push_str("\\t"),
            '\u{08}' => s.push_str("\\b"),
            '\u{0c}' => s.push_str("\\f"),
            c if (c as u32) < 0x20 => {
                let _ = write!(s, "\\u{:04x}", c as u32);
            }
            // ensure_ascii=True: everything non-ASCII becomes \uXXXX
            c if (c as u32) > 0x7f => {
                let cp = c as u32;
                if cp > 0xffff {
                    // surrogate pair
                    let hi = 0xd800 + ((cp - 0x10000) >> 10);
                    let lo = 0xdc00 + ((cp - 0x10000) & 0x3ff);
                    let _ = write!(s, "\\u{hi:04x}\\u{lo:04x}");
                } else {
                    let _ = write!(s, "\\u{cp:04x}");
                }
            }
            c => s.push(c),
        }
    }
    s.push('"');
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn separators_and_order() {
        let v = Json::Obj(vec![
            ("b".into(), Json::Int(1)),
            ("a".into(), Json::Str("x".into())),
        ]);
        assert_eq!(dumps(&v), r#"{"b": 1, "a": "x"}"#);
    }

    #[test]
    fn compact_separators() {
        let v = Json::Obj(vec![
            ("b".into(), Json::Int(1)),
            ("a".into(), Json::Arr(vec![Json::Str("é".into())])),
        ]);
        assert_eq!(dumps_compact(&v), r#"{"b":1,"a":["\u00e9"]}"#);
    }

    #[test]
    fn floats_match_python() {
        // Python: json.dumps(0.0) -> '0.0', json.dumps(1.5) -> '1.5'
        assert_eq!(dumps(&Json::Float(0.0)), "0.0");
        assert_eq!(dumps(&Json::Float(1.5)), "1.5");
        // Python: json.dumps(1e16) -> '1e+16'
        assert_eq!(dumps(&Json::Float(1e16)), "1e+16");
        // Python: json.dumps(0.0001) -> '0.0001', 1e-5 -> '1e-05'
        assert_eq!(dumps(&Json::Float(0.0001)), "0.0001");
        assert_eq!(dumps(&Json::Float(1e-5)), "1e-05");
        // Python: json.dumps(-0.0) -> '-0.0'
        assert_eq!(dumps(&Json::Float(-0.0)), "-0.0");
        // Python: json.dumps(float('inf')) -> 'Infinity'
        assert_eq!(dumps(&Json::Float(f64::INFINITY)), "Infinity");
        assert_eq!(dumps(&Json::Float(f64::NEG_INFINITY)), "-Infinity");
    }

    #[test]
    fn ensure_ascii() {
        assert_eq!(dumps(&Json::Str("é".into())), r#""\u00e9""#);
        assert_eq!(dumps(&Json::Str("\u{1f600}".into())), r#""\ud83d\ude00""#);
    }

    #[test]
    fn from_value_preserves_order_and_int_float_split() {
        let v: serde_json::Value =
            serde_json::from_str(r#"{"a": 1, "b": 2.5, "c": [true, null]}"#).unwrap();
        let j = from_value(&v);
        // serde_json with preserve_order keeps the source order
        assert_eq!(dumps(&j), r#"{"a": 1, "b": 2.5, "c": [true, null]}"#);
    }

    #[test]
    fn python_numbers_round_trip_without_rounding() {
        let cases = [
            (
                "123456789012345678901234567890",
                "123456789012345678901234567890",
            ),
            (
                "-123456789012345678901234567890",
                "-123456789012345678901234567890",
            ),
            ("1e400", "Infinity"),
            ("NaN", "NaN"),
            ("Infinity", "Infinity"),
            ("-Infinity", "-Infinity"),
            ("-0", "0"),
            ("1e-400", "0.0"),
        ];
        for (input, expected) in cases {
            let value = parse_python(&format!("{{\"n\":{input}}}")).unwrap();
            assert_eq!(dumps_compact(&value), format!("{{\"n\":{expected}}}"));
        }
    }

    #[test]
    fn nonfinite_words_inside_strings_are_untouched() {
        let value = parse_python(r#"{"s":"NaN Infinity -Infinity"}"#).unwrap();
        assert_eq!(dumps_compact(&value), r#"{"s":"NaN Infinity -Infinity"}"#);
    }
}
