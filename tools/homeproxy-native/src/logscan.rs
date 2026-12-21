use serde_json::{Map, Number, Value};

fn as_i64(v: &Value) -> Option<i64> {
    let n = v.as_number()?;
    if let Some(i) = n.as_i64() {
        Some(i)
    } else if let Some(u) = n.as_u64() {
        Some(u as i64)
    } else {
        n.as_f64().map(|f| f as i64)
    }
}

fn is_alpha(b: u8) -> bool {
    b.is_ascii_alphabetic()
}

fn has_level(line: &[u8]) -> bool {
    for word in [b"WARN".as_slice(), b"ERROR".as_slice()] {
        let mut i = 0usize;
        while i + word.len() <= line.len() {
            if &line[i..i + word.len()] == word {
                let before = i == 0 || !is_alpha(line[i - 1]);
                let after = i + word.len() == line.len() || !is_alpha(line[i + word.len()]);
                if before && after {
                    return true;
                }
            }
            i += 1;
        }
    }
    line.windows(6).any(|w| w == b"[WARN]") || line.windows(7).any(|w| w == b"[ERROR]")
}

pub fn count_business_failures(payload: &Value) -> Result<Value, String> {
    let p = payload
        .as_object()
        .ok_or_else(|| "payload is not an object".to_string())?;
    let lines = p
        .get("lines")
        .and_then(Value::as_array)
        .ok_or_else(|| "lines is not an array".to_string())?;
    let members = p
        .get("members")
        .and_then(Value::as_array)
        .ok_or_else(|| "members is not an array".to_string())?;

    let mut out: Map<String, Value> = Map::new();
    if members.is_empty() {
        return Ok(Value::Object(out));
    }
    for line in lines {
        let Some(line) = line.as_str() else {
            continue;
        };
        let bytes = line.as_bytes();
        if !has_level(bytes) || !line.contains("outbound/") {
            continue;
        }
        for m in members {
            let Some(tag) = m.as_str() else {
                continue;
            };
            let needle = format!("[{tag}]");
            if line.contains(&needle) {
                let n = out.get(tag).and_then(as_i64).unwrap_or(0) + 1;
                out.insert(tag.to_string(), Value::Number(Number::from(n)));
                break;
            }
        }
    }
    Ok(Value::Object(out))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn counts_first_matching_member_only() {
        let out = count_business_failures(&json!({
            "lines": [
                "+0800 2026-01-01 ERROR [id 1] outbound/vmess[abc] connection failed",
                "+0800 2026-01-01 WARN outbound/trojan[abcd] failed",
                "INFO outbound/vmess[abc] connected",
                "+0800 2026-01-01 ERROR [WARN] outbound/vmess[abc] failed"
            ],
            "members": ["abc", "abcd"]
        }))
        .unwrap();
        assert_eq!(out, json!({"abc": 2, "abcd": 1}));
    }
}
