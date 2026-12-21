use crate::util::{b64dec_ucode, b64enc, urldecode};
use regex::{Regex, RegexBuilder};
use serde_json::{json, Value};
use std::collections::HashSet;
use std::fs;

struct Keyword {
    raw: String,
    re: Option<Regex>,
}

pub fn run(args: &[String]) -> i32 {
    let body_file = match args.first() {
        Some(v) => v,
        None => return 2,
    };
    let mode = args
        .get(1)
        .map(String::as_str)
        .filter(|v| !v.is_empty())
        .unwrap_or("blacklist");
    let kw_file = match args.get(2) {
        Some(v) => v,
        None => return 2,
    };

    let body = match fs::read(body_file) {
        Ok(v) if !v.is_empty() => String::from_utf8_lossy(&v).into_owned(),
        _ => return 3,
    };
    let kw_raw = fs::read(kw_file)
        .map(|v| String::from_utf8_lossy(&v).into_owned())
        .unwrap_or_default();
    let out = filter_body(&body, mode, &kw_raw);
    print!("{out}");
    0
}

pub fn filter_body(body: &str, mode: &str, kw_raw: &str) -> String {
    let keywords = parse_keywords(kw_raw);
    let (body, info_line) = split_info_line(body);
    if let Some(out) = normalize_json(body, info_line, mode, &keywords) {
        return out;
    }

    let decoded = b64dec_ucode(body);
    let text = match decoded {
        Some(ref v) if v.contains("://") => v.as_str(),
        _ => body,
    };

    if is_yaml(text) {
        let filtered = filter_yaml_proxies(text, mode, &keywords);
        if filtered.dropped > 0 && filtered.kept == 0 {
            return "__HP_FILTER_EMPTY__".to_string();
        }
        return b64enc(&filtered.text);
    }

    let text_norm = text.replace('\r', "");
    let mut kept: Vec<&str> = Vec::new();
    for raw in text_norm.split('\n') {
        let raw = raw.trim();
        if raw.is_empty() {
            continue;
        }

        let mut names: Vec<String> = vec![raw.to_string()];
        if let Some(hash_i) = raw.find('#') {
            names.push(urldecode(&raw[hash_i + 1..]));
        }
        if let Some(rest) = raw.strip_prefix("vmess://") {
            if let Some(inner) = b64dec_ucode(rest) {
                match serde_json::from_str::<Value>(&inner) {
                    Ok(Value::Object(obj)) => {
                        for key in ["ps", "remarks", "name"] {
                            if let Some(v) = obj.get(key).and_then(value_string) {
                                if !v.is_empty() {
                                    names.push(v);
                                }
                            }
                        }
                    }
                    _ => names.push(inner),
                }
            }
        }

        let hit = names.iter().any(|n| name_matches(Some(n), &keywords));
        let keep = match mode {
            "whitelist" => hit,
            "blacklist" => !hit,
            _ => true,
        };
        if keep {
            kept.push(raw);
        }
    }

    let out = kept.join("\n");
    if out.is_empty() {
        "__HP_FILTER_EMPTY__".to_string()
    } else {
        b64enc(&out)
    }
}

fn parse_keywords(raw: &str) -> Vec<Keyword> {
    let mut out = Vec::new();
    for line in raw.replace('\r', "").split('\n') {
        let line = line.trim();
        if line.is_empty() {
            continue;
        }
        for part in line.split('|') {
            let part = part.trim();
            if !part.is_empty() {
                out.push(Keyword {
                    raw: part.to_string(),
                    re: compile_keyword(part),
                });
            }
        }
    }
    out
}

fn compile_keyword(kw: &str) -> Option<Regex> {
    RegexBuilder::new(kw)
        .case_insensitive(true)
        .build()
        .ok()
        .or_else(|| Regex::new(kw).ok())
}

fn escape_regex_literal(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        if "\\^$.|?*+()[]{}".contains(c) {
            out.push('\\');
        }
        out.push(c);
    }
    out
}

fn substr_matches(hay: &str, needle: &str) -> bool {
    if needle.is_empty() || hay.is_empty() {
        return false;
    }
    match compile_keyword(&escape_regex_literal(needle)) {
        Some(re) => re.is_match(hay),
        None => hay.contains(needle),
    }
}

fn name_matches(name: Option<&str>, keywords: &[Keyword]) -> bool {
    let Some(name) = name else {
        return false;
    };
    let decoded = urldecode(name);
    for kw in keywords {
        if let Some(re) = &kw.re {
            if re.is_match(&decoded) || re.is_match(name) {
                return true;
            }
        } else if substr_matches(&decoded, &kw.raw) || substr_matches(name, &kw.raw) {
            return true;
        }
    }
    false
}

fn ucode_json(v: &Value) -> String {
    match v {
        Value::Object(map) => {
            if map.is_empty() {
                return "{ }".to_string();
            }
            let parts: Vec<String> = map
                .iter()
                .map(|(k, v)| {
                    format!(
                        "{}: {}",
                        serde_json::to_string(k).unwrap_or_default(),
                        ucode_json(v)
                    )
                })
                .collect();
            format!("{{ {} }}", parts.join(", "))
        }
        Value::Array(arr) => {
            if arr.is_empty() {
                return "[ ]".to_string();
            }
            let parts: Vec<String> = arr.iter().map(ucode_json).collect();
            format!("[ {} ]", parts.join(", "))
        }
        _ => serde_json::to_string(v).unwrap_or_default(),
    }
}

fn value_string(v: &Value) -> Option<String> {
    match v {
        Value::String(s) => Some(s.clone()),
        Value::Number(n) => Some(n.to_string()),
        Value::Bool(b) => Some(b.to_string()),
        Value::Null => None,
        _ => None,
    }
}

fn split_info_line(body: &str) -> (&str, &str) {
    if let Some(nl) = body.find('\n') {
        if nl > 0 && body[..5.min(nl)].eq("uploa") {
            return (&body[nl + 1..], &body[..nl]);
        }
    }
    (body, "")
}

fn normalize_json(
    body: &str,
    info_line: &str,
    mode: &str,
    keywords: &[Keyword],
) -> Option<String> {
    let trimmed = body.trim();
    let mut parsed = if trimmed.starts_with('{') {
        serde_json::from_str::<Value>(trimmed).ok()
    } else {
        None
    };

    if parsed.is_none() {
        if let Some(decoded) = b64dec_ucode(body) {
            let decoded_trimmed = decoded.trim();
            if decoded_trimmed.starts_with('{') {
                parsed = serde_json::from_str::<Value>(decoded_trimmed).ok();
            }
        }
    }

    let Value::Object(root) = parsed? else {
        return None;
    };
    let Value::Array(outbounds) = root.get("outbounds")? else {
        return None;
    };

    let mut kept = Vec::new();
    let mut dropped = 0usize;
    for ob in outbounds {
        let Value::Object(obj) = ob else {
            continue;
        };
        let Some(Value::String(kind)) = obj.get("type") else {
            continue;
        };
        if matches!(
            kind.as_str(),
            "selector" | "urltest" | "direct" | "block" | "dns"
        ) {
            continue;
        }
        let tag = obj.get("tag").and_then(value_string);
        let hit = name_matches(tag.as_deref(), keywords);
        if mode == "blacklist" && hit {
            dropped += 1;
            continue;
        }
        if mode == "whitelist" && !hit {
            continue;
        }
        let mut obj = obj.clone();
        obj.remove("domain_resolver");
        if let Some(Value::Object(tls)) = obj.get_mut("tls") {
            tls.remove("domain_resolver");
        }
        kept.push(Value::Object(obj));
    }

    if !kept.is_empty() {
        let norm = ucode_json(&json!({ "outbounds": kept }));
        let plain = if info_line.is_empty() {
            norm
        } else {
            format!("{info_line}\n{norm}")
        };
        return Some(b64enc(&plain));
    }
    if dropped > 0 {
        return Some("__HP_FILTER_EMPTY__".to_string());
    }
    None
}

fn is_yaml(text: &str) -> bool {
    for line in text.replace('\r', "").split('\n') {
        let t = line.trim();
        if yaml_section(t, "proxies") || yaml_section(t, "proxy-groups") {
            return true;
        }
    }
    false
}

fn yaml_section(line: &str, key: &str) -> bool {
    let Some(rest) = line.strip_prefix(key) else {
        return false;
    };
    rest.trim_start().starts_with(':')
}

fn yaml_indent(line: &str) -> usize {
    line.as_bytes().iter().take_while(|b| **b == b' ').count()
}

fn yaml_unquote(s: &str) -> String {
    let s = s.trim();
    let chars: Vec<char> = s.chars().collect();
    if chars.len() >= 2 {
        let a = chars[0];
        let b = chars[chars.len() - 1];
        if (a == '"' && b == '"') || (a == '\'' && b == '\'') {
            return chars[1..chars.len() - 1].iter().collect();
        }
    }
    s.to_string()
}

fn yaml_name_value(s: &str) -> String {
    let s = s.trim();
    let chars: Vec<char> = s.chars().collect();
    let Some(&first) = chars.first() else {
        return String::new();
    };
    if first == '"' || first == '\'' {
        let mut out = String::new();
        let mut i = 1;
        while i < chars.len() {
            let c = chars[i];
            if first == '"' && c == '\\' {
                if i + 1 < chars.len() {
                    out.push(chars[i + 1]);
                }
                i += 2;
                continue;
            }
            if c == first {
                return out;
            }
            out.push(c);
            i += 1;
        }
        return out;
    }
    let end = chars
        .iter()
        .position(|c| *c == ',' || *c == '}')
        .unwrap_or(chars.len());
    chars[..end].iter().collect::<String>().trim().to_string()
}

fn yaml_entry_name(block: &[&str], entry_indent: usize) -> Option<String> {
    for line in block {
        let ind = yaml_indent(line);
        if ind != entry_indent && ind != entry_indent + 2 {
            continue;
        }
        let t = line.trim();
        let bytes = t.as_bytes();
        let mut i = 0;
        while i < bytes.len() {
            if !bytes[i..].starts_with(b"name:") {
                i += 1;
                continue;
            }
            let prev = if i > 0 { bytes[i - 1] } else { 0 };
            if i == 0 || prev == b'{' || prev == b',' || prev == b' ' || prev == b'\t' {
                let v = yaml_name_value(&t[i + 5..]);
                if !v.is_empty() {
                    return Some(v);
                }
            }
            i += 1;
        }
    }
    None
}

fn yaml_list_item_value(line: &str) -> Option<String> {
    let t = line.trim();
    let mut chars = t.chars();
    if chars.next() != Some('-') {
        return None;
    }
    match chars.next() {
        Some(c) if c.is_whitespace() => {}
        _ => return None,
    }
    let v = t[1..].trim_start();
    let first = v.chars().next();
    if matches!(first, Some('"') | Some('\'')) {
        return Some(yaml_unquote(v));
    }
    let v = match v.find(" #") {
        Some(i) => &v[..i],
        None => v,
    };
    Some(v.trim().to_string())
}

struct YamlFiltered {
    text: String,
    kept: i32,
    dropped: usize,
}

fn filter_yaml_proxies(text: &str, mode: &str, keywords: &[Keyword]) -> YamlFiltered {
    if mode == "disabled" {
        return YamlFiltered {
            text: text.to_string(),
            kept: -1,
            dropped: 0,
        };
    }

    let normalized = text.replace('\r', "");
    let lines: Vec<&str> = normalized.split('\n').collect();
    let Some(start) = lines
        .iter()
        .position(|l| l.starts_with("proxies") && yaml_section(l.trim(), "proxies"))
    else {
        return YamlFiltered {
            text: text.to_string(),
            kept: -1,
            dropped: 0,
        };
    };

    let mut out: Vec<&str> = lines[..=start].to_vec();
    let mut entries: Vec<Vec<&str>> = Vec::new();
    let mut entry: Option<Vec<&str>> = None;
    let mut entry_indent: Option<usize> = None;
    let mut i = start + 1;

    while i < lines.len() {
        let line = lines[i];
        let ind = yaml_indent(line);
        if ind == 0 && yaml_top_key(line) {
            break;
        }
        if yaml_list_start(line) && (entry_indent.is_none() || Some(ind) == entry_indent) {
            if entry_indent.is_none() {
                entry_indent = Some(ind);
            }
            if let Some(prev) = entry.take() {
                entries.push(prev);
            }
            entry = Some(vec![line]);
            i += 1;
            continue;
        }
        if let Some(ref mut cur) = entry {
            cur.push(line);
        } else {
            out.push(line);
        }
        i += 1;
    }
    if let Some(last) = entry.take() {
        entries.push(last);
    }

    let indent = entry_indent.unwrap_or(0);
    let mut dropped_names: HashSet<String> = HashSet::new();
    let mut dropped = 0usize;
    let mut kept = 0usize;
    for e in &entries {
        let name = yaml_entry_name(e, indent);
        let hit = name
            .as_deref()
            .map(|n| name_matches(Some(n), keywords))
            .unwrap_or(false);
        let keep = match mode {
            "whitelist" => hit,
            "blacklist" => !hit,
            _ => true,
        };
        if keep {
            out.extend(e.iter().copied());
            kept += 1;
        } else {
            dropped += 1;
            if let Some(n) = name {
                dropped_names.insert(n);
            }
        }
    }
    while i < lines.len() {
        out.push(lines[i]);
        i += 1;
    }

    if dropped > 0 {
        out.retain(|line| match yaml_list_item_value(line) {
            Some(ref name) => !dropped_names.contains(name),
            None => true,
        });
    }

    YamlFiltered {
        text: out.join("\n"),
        kept: kept as i32,
        dropped,
    }
}

fn yaml_top_key(line: &str) -> bool {
    let bytes = line.as_bytes();
    let mut i = 0;
    while i < bytes.len()
        && (bytes[i].is_ascii_alphanumeric() || bytes[i] == b'_' || bytes[i] == b'-')
    {
        i += 1;
    }
    if i == 0 {
        return false;
    }
    while i < bytes.len() && bytes[i].is_ascii_whitespace() {
        i += 1;
    }
    i < bytes.len() && bytes[i] == b':'
}

fn yaml_list_start(line: &str) -> bool {
    let bytes = line.as_bytes();
    let mut i = 0;
    while i < bytes.len() && bytes[i].is_ascii_whitespace() {
        i += 1;
    }
    i + 1 < bytes.len() && bytes[i] == b'-' && bytes[i + 1].is_ascii_whitespace()
}

#[cfg(test)]
mod tests {
    use super::filter_body;

    const KW: &str = include_str!("../tests/fixtures/filter-sub/keywords.txt");

    #[test]
    fn matches_ucode_baseline() {
        let cases: [(&str, &str, &[u8]); 15] = [
            (
                include_str!("../tests/fixtures/filter-sub/uri_plain.body"),
                "blacklist",
                include_bytes!("../tests/fixtures/filter-sub/expected/uri_plain_blacklist.out"),
            ),
            (
                include_str!("../tests/fixtures/filter-sub/uri_base64.body"),
                "blacklist",
                include_bytes!("../tests/fixtures/filter-sub/expected/uri_base64_blacklist.out"),
            ),
            (
                include_str!("../tests/fixtures/filter-sub/uri_plain.body"),
                "whitelist",
                include_bytes!("../tests/fixtures/filter-sub/expected/uri_plain_whitelist.out"),
            ),
            (
                include_str!("../tests/fixtures/filter-sub/json_plain.body"),
                "blacklist",
                include_bytes!("../tests/fixtures/filter-sub/expected/json_plain_blacklist.out"),
            ),
            (
                include_str!("../tests/fixtures/filter-sub/json_base64.body"),
                "blacklist",
                include_bytes!("../tests/fixtures/filter-sub/expected/json_base64_blacklist.out"),
            ),
            (
                include_str!("../tests/fixtures/filter-sub/json_plain.body"),
                "whitelist",
                include_bytes!("../tests/fixtures/filter-sub/expected/json_plain_whitelist.out"),
            ),
            (
                include_str!("../tests/fixtures/filter-sub/json_all_filtered.body"),
                "blacklist",
                include_bytes!("../tests/fixtures/filter-sub/expected/json_all_filtered.out"),
            ),
            (
                include_str!("../tests/fixtures/filter-sub/info_json.body"),
                "blacklist",
                include_bytes!("../tests/fixtures/filter-sub/expected/info_json_blacklist.out"),
            ),
            (
                include_str!("../tests/fixtures/filter-sub/yaml.body"),
                "blacklist",
                include_bytes!("../tests/fixtures/filter-sub/expected/yaml_blacklist.out"),
            ),
            (
                include_str!("../tests/fixtures/filter-sub/yaml_base64.body"),
                "blacklist",
                include_bytes!("../tests/fixtures/filter-sub/expected/yaml_base64_blacklist.out"),
            ),
            (
                include_str!("../tests/fixtures/filter-sub/yaml.body"),
                "whitelist",
                include_bytes!("../tests/fixtures/filter-sub/expected/yaml_whitelist.out"),
            ),
            (
                include_str!("../tests/fixtures/filter-sub/yaml_inline.body"),
                "blacklist",
                include_bytes!("../tests/fixtures/filter-sub/expected/yaml_inline_blacklist.out"),
            ),
            (
                include_str!("../tests/fixtures/filter-sub/yaml_all_filtered.body"),
                "blacklist",
                include_bytes!("../tests/fixtures/filter-sub/expected/yaml_all_filtered.out"),
            ),
            (
                include_str!("../tests/fixtures/filter-sub/disabled.body"),
                "disabled",
                include_bytes!("../tests/fixtures/filter-sub/expected/disabled_yaml.out"),
            ),
            (
                include_str!("../tests/fixtures/filter-sub/all_filtered_uri.body"),
                "blacklist",
                include_bytes!("../tests/fixtures/filter-sub/expected/all_filtered_uri.out"),
            ),
        ];

        for (index, (body, mode, expected)) in cases.iter().enumerate() {
            let actual = filter_body(body, mode, KW);
            assert_eq!(
                actual.as_bytes(),
                *expected,
                "fixture case {index} ({mode})"
            );
        }
    }
}
