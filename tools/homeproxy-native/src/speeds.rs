use serde_json::{Map, Number, Value};
use std::fs;

fn parse_int_prefix(s: &str) -> Option<i64> {
    let bytes = s.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() && bytes[i].is_ascii_whitespace() {
        i += 1;
    }
    let mut neg = false;
    if i < bytes.len() && (bytes[i] == b'+' || bytes[i] == b'-') {
        neg = bytes[i] == b'-';
        i += 1;
    }
    let start = i;
    while i < bytes.len() && bytes[i].is_ascii_digit() {
        i += 1;
    }
    if i == start {
        return None;
    }
    let text = std::str::from_utf8(&bytes[start..i]).ok()?;
    let value: i128 = text.parse().ok()?;
    let value = if neg { -value } else { value };
    Some(value.clamp(i64::MIN as i128, i64::MAX as i128) as i64)
}

enum UcodeInt {
    Value(i64),
    Invalid,
}

fn ucode_int(v: Option<&Value>) -> UcodeInt {
    match v {
        None | Some(Value::Null) => UcodeInt::Value(0),
        Some(Value::Bool(b)) => UcodeInt::Value(if *b { 1 } else { 0 }),
        Some(Value::Number(n)) => {
            if let Some(i) = n.as_i64() {
                UcodeInt::Value(i)
            } else if let Some(u) = n.as_u64() {
                UcodeInt::Value(u.min(i64::MAX as u64) as i64)
            } else if let Some(f) = n.as_f64() {
                if f.is_nan() || f.is_infinite() {
                    UcodeInt::Invalid
                } else {
                    UcodeInt::Value(f.trunc() as i64)
                }
            } else {
                UcodeInt::Value(0)
            }
        }
        Some(Value::String(s)) => match parse_int_prefix(s) {
            Some(i) => UcodeInt::Value(i),
            None => UcodeInt::Invalid,
        },
        Some(_) => UcodeInt::Invalid,
    }
}

fn value_gt_zero(v: &Value) -> bool {
    match v {
        Value::Number(n) => n.as_f64().map(|f| f > 0.0).unwrap_or(false),
        Value::Bool(b) => *b,
        Value::String(s) => parse_int_prefix(s).map(|i| i > 0).unwrap_or_else(|| {
            s.trim()
                .parse::<f64>()
                .map(|f| f > 0.0)
                .unwrap_or(false)
        }),
        _ => false,
    }
}

fn empty_result() -> Value {
    let mut out = Map::new();
    out.insert("updated".to_string(), Value::Number(Number::from(0)));
    out.insert("speeds".to_string(), Value::Object(Map::new()));
    out.insert("tried".to_string(), Value::Object(Map::new()));
    Value::Object(out)
}

pub fn load_active_speeds(payload: &Value) -> Result<Value, String> {
    let p = payload
        .as_object()
        .ok_or_else(|| "payload is not an object".to_string())?;
    let path = p.get("path").and_then(Value::as_str);
    let Some(path) = path else {
        return Ok(empty_result());
    };
    let raw = match fs::read(path) {
        Ok(v) => v,
        Err(_) => return Ok(empty_result()),
    };
    let data: Value = match serde_json::from_slice(&raw) {
        Ok(v) => v,
        Err(_) => return Ok(empty_result()),
    };
    let Some(obj) = data.as_object() else {
        return Ok(empty_result());
    };
    let Some(members) = obj.get("members").and_then(Value::as_object) else {
        return Ok(empty_result());
    };
    let updated = match ucode_int(obj.get("updated")) {
        UcodeInt::Value(v) => v,
        UcodeInt::Invalid => return Ok(empty_result()),
    };
    if updated == 0 {
        return Ok(empty_result());
    }
    let now = p
        .get("now_ts")
        .and_then(|v| v.as_f64())
        .ok_or_else(|| "now_ts is missing".to_string())?;
    let ttl = p.get("ttl").and_then(|v| v.as_f64()).unwrap_or(86400.0);
    if now - updated as f64 > ttl {
        return Ok(empty_result());
    }

    let mut speeds = Map::new();
    let mut tried = Map::new();
    for (tag, m) in members {
        let Some(m) = m.as_object() else {
            continue;
        };
        tried.insert(tag.clone(), Value::Number(Number::from(1)));
        let ok = matches!(m.get("ok"), Some(Value::Bool(true)));
        if !ok {
            continue;
        }
        let speed = m.get("speed").filter(|v| !v.is_null());
        if let Some(speed) = speed {
            if value_gt_zero(speed) {
                speeds.insert(tag.clone(), speed.clone());
            }
        }
    }

    let mut out = Map::new();
    out.insert("updated".to_string(), Value::Number(Number::from(updated)));
    out.insert("speeds".to_string(), Value::Object(speeds));
    out.insert("tried".to_string(), Value::Object(tried));
    Ok(Value::Object(out))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_int_prefix_like_ucode() {
        assert_eq!(parse_int_prefix("   -12abc"), Some(-12));
        assert_eq!(parse_int_prefix("1.9"), Some(1));
        assert_eq!(parse_int_prefix("bad"), None);
    }
}
