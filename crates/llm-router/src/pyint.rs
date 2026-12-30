//! CPython `int()` syntax for the small set of bases used by the shim.
//!
//! Python integers are arbitrary precision.  Keep the normalized digits rather
//! than forcing them through a machine integer; callers choose checked or
//! saturating conversion according to whether the value is a count, a body
//! length, or a drain sign.

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct PythonInt {
    negative: bool,
    /// Canonical digits in `base`, without sign, prefix, or underscores.
    /// Leading zeroes are removed; zero is always "0".
    digits: String,
    base: u32,
}

impl PythonInt {
    pub fn from_i64(value: i64) -> Self {
        Self {
            negative: value < 0,
            digits: value.unsigned_abs().to_string(),
            base: 10,
        }
    }

    pub fn is_negative(&self) -> bool {
        self.negative && self.digits != "0"
    }

    /// Exact conversion when the value fits the destination type.
    pub fn to_i64_checked(&self) -> Option<i64> {
        self.to_i128_checked()?.try_into().ok()
    }

    /// Conversion for drain/VRAM comparisons.  Python's unbounded integer is
    /// saturated only at the machine-integer boundary; invalid syntax never
    /// reaches this method.
    pub fn to_i64_saturating(&self) -> i64 {
        let Ok(value) = self.to_i128_saturating().try_into() else {
            return if self.is_negative() {
                i64::MIN
            } else {
                i64::MAX
            };
        };
        value
    }

    pub fn to_i128_saturating(&self) -> i128 {
        let Some(value) = self.to_i128_checked() else {
            return if self.is_negative() {
                i128::MIN
            } else {
                i128::MAX
            };
        };
        value
    }

    pub fn to_i128_checked(&self) -> Option<i128> {
        let magnitude = u128::from_str_radix(&self.digits, self.base).ok()?;
        if self.is_negative() {
            let minimum_magnitude = 1u128 << 127;
            if magnitude > minimum_magnitude {
                return None;
            }
            if magnitude == minimum_magnitude {
                Some(i128::MIN)
            } else {
                Some(-(magnitude as i128))
            }
        } else if magnitude > i128::MAX as u128 {
            None
        } else {
            Some(magnitude as i128)
        }
    }

    pub fn to_usize_checked(&self) -> Option<usize> {
        if self.is_negative() {
            return None;
        }
        usize::from_str_radix(&self.digits, self.base).ok()
    }

    /// Positive values too large for usize remain length-delimited rather than
    /// silently becoming close-delimited.
    pub fn to_usize_saturating(&self) -> Option<usize> {
        if self.is_negative() {
            return None;
        }
        Some(self.to_usize_checked().unwrap_or(usize::MAX))
    }
}

/// Parse `int(text, base)` for base 10 or 16.  This includes Python's optional
/// sign, surrounding whitespace, single underscores between digits, and the
/// hexadecimal `0x` prefix (including the permitted `0x_` form).
pub fn parse_python_int(text: &str, base: u32) -> Option<PythonInt> {
    assert!(base == 10 || base == 16);
    let trimmed = text.trim();
    if trimmed.is_empty() {
        return None;
    }
    let (negative, mut rest) = match trimmed.as_bytes()[0] {
        b'-' => (true, &trimmed[1..]),
        b'+' => (false, &trimmed[1..]),
        _ => (false, trimmed),
    };
    if rest.is_empty() {
        return None;
    }

    let hexadecimal_prefix = base == 16
        && rest.len() >= 2
        && rest.as_bytes()[0] == b'0'
        && matches!(rest.as_bytes()[1], b'x' | b'X');
    if hexadecimal_prefix {
        rest = &rest[2..];
        // Python permits one underscore immediately after a base prefix.
        if rest.starts_with('_') {
            rest = &rest[1..];
        }
    }
    if rest.is_empty() {
        return None;
    }

    let chars: Vec<char> = rest.chars().collect();
    let mut digits = String::with_capacity(chars.len());
    let mut previous_was_digit = false;
    for (index, &c) in chars.iter().enumerate() {
        if c == '_' {
            if index == 0
                || index + 1 == chars.len()
                || !previous_was_digit
                || chars[index + 1].to_digit(base).is_none()
            {
                return None;
            }
            previous_was_digit = false;
            continue;
        }
        c.to_digit(base)?;
        digits.push(c);
        previous_was_digit = true;
    }
    if !previous_was_digit {
        return None;
    }

    let first_nonzero = digits.find(|c| c != '0');
    let digits = match first_nonzero {
        Some(index) => digits[index..].to_string(),
        None => "0".to_string(),
    };
    Some(PythonInt {
        negative,
        digits,
        base,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn python_integer_grammar() {
        assert_eq!(
            parse_python_int("  +1_0\n", 10).unwrap().to_i64_checked(),
            Some(10)
        );
        assert_eq!(
            parse_python_int("0x_5", 16).unwrap().to_i64_checked(),
            Some(5)
        );
        assert_eq!(
            parse_python_int("+0X_5", 16).unwrap().to_i64_checked(),
            Some(5)
        );
        assert_eq!(
            parse_python_int("5_0", 16).unwrap().to_i64_checked(),
            Some(0x50)
        );
        for invalid in ["_1", "1_", "1__0", "0x__5", "0x_", "  ", "+"] {
            assert!(
                parse_python_int(invalid, if invalid.starts_with("0x") { 16 } else { 10 })
                    .is_none(),
                "{invalid}"
            );
        }
    }

    #[test]
    fn arbitrary_precision_values_are_retained() {
        let large = parse_python_int("123456789012345678901234567890", 10).unwrap();
        assert_eq!(large.to_i64_checked(), None);
        assert_eq!(large.to_i64_saturating(), i64::MAX);
        let negative = parse_python_int("-123456789012345678901234567890", 10).unwrap();
        assert_eq!(negative.to_i64_saturating(), i64::MIN);
        assert!(negative.is_negative());
        assert!(!parse_python_int("-0", 10).unwrap().is_negative());
    }
}
