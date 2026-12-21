use serde_json::{Map, Value};
use std::process::{Command, Stdio};

const DEFAULT_TIMEOUT_MS: i64 = 2500;
const DEFAULT_PROBE_URL: &str = "https://cp.cloudflare.com/generate_204";

fn uri_escape(s: &str) -> String {
    const HEX: &[u8; 16] = b"0123456789ABCDEF";
    let mut out = String::new();
    for &b in s.as_bytes() {
        if b.is_ascii_alphanumeric() || b == b'-' || b == b'_' || b == b'.' || b == b'~' {
            out.push(b as char);
        } else {
            out.push('%');
            out.push(HEX[(b >> 4) as usize] as char);
            out.push(HEX[(b & 0x0f) as usize] as char);
        }
    }
    out
}

fn trim_ucode(s: &str) -> &str {
    if let Some(pos) = s.as_bytes().iter().position(|&b| b == 0) {
        s[..pos].trim()
    } else {
        s.trim()
    }
}

fn parse_delay(raw: &str) -> Value {
    let text = trim_ucode(raw);
    if text.is_empty() || text == "nil" {
        return Value::Null;
    }
    match serde_json::from_str::<Value>(text) {
        Ok(Value::Object(obj)) => obj.get("delay").cloned().unwrap_or(Value::Null),
        _ => Value::Null,
    }
}

fn timeout_ms(payload: &Map<String, Value>) -> i64 {
    match payload.get("timeout_ms") {
        Some(Value::Number(n)) => n
            .as_i64()
            .or_else(|| n.as_u64().map(|u| u.min(i64::MAX as u64) as i64))
            .or_else(|| n.as_f64().map(|f| f.trunc() as i64))
            .unwrap_or(DEFAULT_TIMEOUT_MS),
        _ => DEFAULT_TIMEOUT_MS,
    }
}

pub fn run_one(payload: &Value) -> Result<Value, String> {
    let p = payload
        .as_object()
        .ok_or_else(|| "payload is not an object".to_string())?;
    let tag = p
        .get("tag")
        .and_then(Value::as_str)
        .ok_or_else(|| "tag is missing".to_string())?;
    let cfg = p
        .get("cfg")
        .and_then(Value::as_str)
        .ok_or_else(|| "cfg is missing".to_string())?;
    let probe_url = p
        .get("probe_url")
        .and_then(Value::as_str)
        .unwrap_or(DEFAULT_PROBE_URL);
    let tm = timeout_ms(p);
    let url = format!(
        "http://127.0.0.1:9095/proxies/{}/delay?timeout={}&url={}",
        uri_escape(tag),
        tm,
        uri_escape(probe_url)
    );
    let output = Command::new("curl")
        .arg("-s")
        .arg("-m")
        .arg("8")
        .arg("--config")
        .arg(cfg)
        .arg(&url)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .output();
    match output {
        Ok(o) => Ok(parse_delay(&String::from_utf8_lossy(&o.stdout))),
        Err(_) => Ok(Value::Null),
    }
}

pub fn run_batch(payload: &Value) -> Result<Value, String> {
    let p = payload
        .as_object()
        .ok_or_else(|| "payload is not an object".to_string())?;
    let nodes = match p.get("nodes").and_then(Value::as_array) {
        Some(n) if !n.is_empty() => n,
        _ => return Ok(Value::Object(Map::new())),
    };
    let cfg = p
        .get("cfg")
        .and_then(Value::as_str)
        .ok_or_else(|| "cfg is missing".to_string())?;
    let probe_url = p
        .get("probe_url")
        .and_then(Value::as_str)
        .unwrap_or(DEFAULT_PROBE_URL);
    let url_enc = uri_escape(probe_url);
    let tm = timeout_ms(p);
    let curl_secs = (tm / 1000) + 4;

    let mut children: Vec<Option<std::process::Child>> = Vec::with_capacity(nodes.len());
    for node in nodes {
        let Some(tag) = node.as_str() else {
            children.push(None);
            continue;
        };
        let url = format!(
            "http://127.0.0.1:9095/proxies/{}/delay?timeout={}&url={}",
            uri_escape(tag),
            tm,
            url_enc
        );
        let child = Command::new("curl")
            .arg("-s")
            .arg("-m")
            .arg(curl_secs.to_string())
            .arg("--config")
            .arg(cfg)
            .arg(&url)
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .ok();
        children.push(child);
    }

    let mut out = Map::new();
    for (node, child) in nodes.iter().zip(children.into_iter()) {
        let Some(tag) = node.as_str() else {
            continue;
        };
        let delay = match child {
            Some(c) => match c.wait_with_output() {
                Ok(output) => {
                    let raw = String::from_utf8_lossy(&output.stdout);
                    parse_delay(&raw)
                }
                Err(_) => Value::Null,
            },
            None => Value::Null,
        };
        out.insert(tag.to_string(), delay);
    }
    Ok(Value::Object(out))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn escapes_like_ucode_uri_escape() {
        assert_eq!(uri_escape("a b+c/d?e&f=g#h"), "a%20b%2Bc%2Fd%3Fe%26f%3Dg%23h");
        assert_eq!(uri_escape("!*'()~._-"), "%21%2A%27%28%29~._-");
    }

    #[test]
    fn parses_delay_only_from_object() {
        assert_eq!(parse_delay("{\"delay\":123}\n"), serde_json::json!(123));
        assert_eq!(parse_delay("{\"delay\":null}"), Value::Null);
        assert_eq!(parse_delay("[]"), Value::Null);
        assert_eq!(parse_delay(""), Value::Null);
    }
}
