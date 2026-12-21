use serde_json::{Map, Value};
use std::fs;

use crate::util::b64dec_ucode;

fn null() -> Value {
    Value::Null
}

fn str_val(s: &str) -> Value {
    Value::String(s.to_string())
}

fn truthy(v: &Value) -> bool {
    match v {
        Value::Null => false,
        Value::Bool(b) => *b,
        Value::Number(n) => n.as_f64().map(|x| x != 0.0).unwrap_or(false),
        Value::String(s) => !s.is_empty() && s != "nil",
        Value::Array(_) | Value::Object(_) => true,
    }
}

fn has_len(v: Option<&Value>) -> bool {
    match v {
        Some(Value::String(s)) => !s.is_empty(),
        Some(Value::Array(a)) => !a.is_empty(),
        Some(Value::Object(o)) => !o.is_empty(),
        _ => false,
    }
}

fn is_real_outbound_type(t: Option<&Value>) -> bool {
    matches!(
        t.and_then(Value::as_str),
        Some(
            "anytls"
                | "vmess"
                | "vless"
                | "trojan"
                | "shadowsocks"
                | "shadowtls"
                | "hysteria"
                | "hysteria2"
                | "tuic"
                | "socks"
                | "http"
                | "ssh"
                | "wireguard"
        )
    )
}

fn trim_ascii_ws(s: &str) -> &str {
    let s = s.split('\0').next().unwrap_or(s);
    s.trim_matches(|c: char| c.is_ascii_whitespace())
}

fn strip_yaml_quotes(value: &str) -> String {
    let value = trim_ascii_ws(value);
    let chars: Vec<char> = value.chars().collect();
    if chars.len() >= 2
        && ((chars[0] == '"' && chars[chars.len() - 1] == '"')
            || (chars[0] == '\'' && chars[chars.len() - 1] == '\''))
    {
        chars[1..chars.len() - 1].iter().collect()
    } else {
        value.to_string()
    }
}

fn split_top_level(s: &str, separator: char) -> Vec<String> {
    let mut items = Vec::new();
    let mut current = String::new();
    let mut quote: Option<char> = None;
    let mut depth: i32 = 0;

    for ch in s.chars() {
        if let Some(q) = quote {
            current.push(ch);
            if ch == q {
                quote = None;
            }
            continue;
        }

        if ch == '"' || ch == '\'' {
            quote = Some(ch);
            current.push(ch);
            continue;
        }

        if ch == '[' || ch == '{' {
            depth += 1;
        } else if ch == ']' || ch == '}' {
            depth -= 1;
        }

        if ch == separator && depth == 0 {
            items.push(trim_ascii_ws(&current).to_string());
            current.clear();
        } else {
            current.push(ch);
        }
    }

    if !trim_ascii_ws(&current).is_empty() {
        items.push(trim_ascii_ws(&current).to_string());
    }

    items
}

fn parse_yaml_key_value(line: &str) -> Option<(String, String)> {
    let idx = line.find(':')?;
    if idx == 0 {
        return None;
    }
    let key = strip_yaml_quotes(trim_ascii_ws(&line[..idx]));
    let value = trim_ascii_ws(&line[idx + 1..]).to_string();
    Some((key, value))
}

fn parse_yaml_value(value: &str) -> Value {
    let value = trim_ascii_ws(value);
    if value.is_empty() || value == "null" || value == "~" {
        return null();
    }

    if value.starts_with('[') && value.ends_with(']') {
        let inner = &value[1..value.len() - 1];
        let mut arr = Vec::new();
        for item in split_top_level(inner, ',') {
            arr.push(parse_yaml_value(&item));
        }
        return Value::Array(arr);
    }

    if value.starts_with('{') && value.ends_with('}') {
        let inner = &value[1..value.len() - 1];
        let mut obj = Map::new();
        for part in split_top_level(inner, ',') {
            if let Some((key, val)) = parse_yaml_key_value(&part) {
                obj.insert(key, parse_yaml_value(&val));
            }
        }
        return Value::Object(obj);
    }

    let value = strip_yaml_quotes(value);
    if value == "true" {
        return Value::Bool(true);
    }
    if value == "false" {
        return Value::Bool(false);
    }
    str_val(&value)
}

fn yaml_indent(line: &str) -> usize {
    line.chars().take_while(|c| c.is_whitespace()).count()
}

fn is_top_level_yaml_key(line: &str) -> bool {
    let Some(rest) = line.strip_suffix(':') else {
        return false;
    };
    !rest.is_empty()
        && rest
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-')
}

fn set_at_path(root: &mut Value, path: &[String], key: &str, value: Value) {
    let mut cur = root;
    for segment in path {
        let Some(obj) = cur.as_object_mut() else {
            return;
        };
        cur = obj.entry(segment.clone()).or_insert_with(|| Value::Object(Map::new()));
    }
    if let Some(obj) = cur.as_object_mut() {
        obj.insert(key.to_string(), value);
    }
}

fn parse_mihomo_yaml(text: &str) -> Option<Vec<Value>> {
    if text.is_empty() || text == "nil" {
        return None;
    }

    let mut in_proxies = false;
    let mut proxies: Vec<Value> = Vec::new();
    let mut current: Option<Value> = None;
    let mut stack: Vec<(usize, Vec<String>)> = Vec::new();

    for raw_line in text.split('\n') {
        let raw_line = raw_line.strip_suffix('\r').unwrap_or(raw_line);
        let line = trim_ascii_ws(raw_line);

        if line.is_empty() || line.starts_with('#') {
            continue;
        }

        if line == "proxies:" {
            in_proxies = true;
            continue;
        }
        if !in_proxies {
            continue;
        }

        if yaml_indent(raw_line) == 0 && is_top_level_yaml_key(line) {
            break;
        }

        let mut item_line = line;
        if line.starts_with('-') {
            if let Some(cur) = current.take() {
                proxies.push(cur);
            }

            current = Some(Value::Object(Map::new()));
            stack = vec![(yaml_indent(raw_line), Vec::new())];
            item_line = line[1..].trim_start_matches(|c: char| c.is_whitespace());

            if item_line.is_empty() {
                continue;
            }

            if item_line.starts_with('{') && item_line.ends_with('}') {
                let mut obj = parse_yaml_value(item_line);
                if let Some(map) = obj.as_object_mut() {
                    map.insert("nodetype".to_string(), str_val("mihomo"));
                }
                current = Some(obj);
                stack = vec![(yaml_indent(raw_line), Vec::new())];
                continue;
            }
        }

        if current.is_none() {
            continue;
        }

        let Some((key, value)) = parse_yaml_key_value(item_line) else {
            continue;
        };

        let indent = yaml_indent(raw_line);
        while stack.len() > 1 && indent <= stack[stack.len() - 1].0 {
            stack.pop();
        }

        let parent_path = stack[stack.len() - 1].1.clone();
        if value.is_empty() {
            if let Some(root) = current.as_mut() {
                set_at_path(root, &parent_path, &key, Value::Object(Map::new()));
            }
            let mut child_path = parent_path;
            child_path.push(key);
            stack.push((indent, child_path));
        } else if let Some(root) = current.as_mut() {
            set_at_path(root, &parent_path, &key, parse_yaml_value(&value));
        }
    }

    if let Some(cur) = current {
        proxies.push(cur);
    }

    for proxy in proxies.iter_mut() {
        if let Some(obj) = proxy.as_object_mut() {
            obj.insert("nodetype".to_string(), str_val("mihomo"));
        }
    }

    if proxies.is_empty() {
        None
    } else {
        Some(proxies)
    }
}

fn normalize_base64_text(input: &str) -> String {
    let mut s = input
        .chars()
        .filter(|c| *c != '\u{feff}' && !matches!(c, '\r' | '\n' | '\t' | ' '))
        .map(|c| match c {
            '-' => '+',
            '_' => '/',
            other => other,
        })
        .collect::<String>();

    let rem = s.len() % 4;
    if rem == 2 {
        s.push_str("==");
    } else if rem == 3 {
        s.push('=');
    }
    s
}

fn try_base64_decode(input: &str) -> Option<String> {
    let normalized = normalize_base64_text(input);
    for candidate in [input.to_string(), normalized] {
        if candidate.is_empty() {
            continue;
        }
        if let Some(out) = b64dec_ucode(&candidate) {
            let trimmed = trim_ascii_ws(&out);
            if !trimmed.is_empty() {
                return Some(trimmed.to_string());
            }
        }
    }
    None
}

fn decode_base64_str(input: &str) -> Option<String> {
    if input.is_empty() || input == "nil" {
        return None;
    }
    b64dec_ucode(input)
}

fn starts_with_ci(s: &str, prefix: &str) -> bool {
    s.len() >= prefix.len() && s.as_bytes()[..prefix.len()].eq_ignore_ascii_case(prefix.as_bytes())
}

fn is_doctype_html(s: &str) -> bool {
    let Some(rest) = s.strip_prefix("<!DOCTYPE").or_else(|| {
        if starts_with_ci(s, "<!DOCTYPE") {
            Some(&s["<!DOCTYPE".len()..])
        } else {
            None
        }
    }) else {
        return false;
    };
    let trimmed = rest.trim_start_matches(|c: char| c.is_ascii_whitespace());
    trimmed.len() < rest.len() && starts_with_ci(trimmed, "html")
}

fn is_html_tag(s: &str) -> bool {
    starts_with_ci(s, "<html")
        && matches!(
            s.as_bytes().get("<html".len()),
            Some(b'>' | b's' | b'S')
        )
}

fn set_nodetype(nodes: &mut [Value], nodetype: &str) {
    for node in nodes.iter_mut() {
        if let Some(obj) = node.as_object_mut() {
            obj.insert("nodetype".to_string(), str_val(nodetype));
        }
    }
}

fn set_nodetype_checked(nodes: &mut [Value], nodetype: &str) -> Option<()> {
    for node in nodes.iter_mut() {
        match node {
            Value::Object(obj) => {
                obj.insert("nodetype".to_string(), str_val(nodetype));
            }
            Value::Array(_) => {}
            _ => return None,
        }
    }
    Some(())
}

fn first_has_fields(nodes: &[Value], fields: &[&str]) -> bool {
    let Some(Value::Object(first)) = nodes.first() else {
        return false;
    };
    fields
        .iter()
        .all(|field| first.get(*field).map(truthy).unwrap_or(false))
}

fn try_parse_json_nodes(body: &str) -> Option<Vec<Value>> {
    let parsed = serde_json::from_str::<Value>(body).ok()?;

    if let Some(obj) = parsed.as_object() {
        if let Some(Value::Array(servers)) = obj.get("servers") {
            let mut nodes = servers.clone();
            if first_has_fields(&nodes, &["server", "method"]) {
                set_nodetype_checked(&mut nodes, "sip008")?;
            }
            return Some(nodes);
        }
        if let Some(Value::Array(proxies)) = obj.get("proxies") {
            let mut nodes = proxies.clone();
            set_nodetype_checked(&mut nodes, "mihomo")?;
            return Some(nodes);
        }
        if let Some(Value::Array(outbounds)) = obj.get("outbounds") {
            let mut nodes: Vec<Value> = outbounds
                .iter()
                .filter(|ob| {
                    ob.as_object()
                        .map(|o| is_real_outbound_type(o.get("type")))
                        .unwrap_or(false)
                })
                .cloned()
                .collect();
            set_nodetype(&mut nodes, "sing-box");
            return Some(nodes);
        }
        return Some(Vec::new());
    }

    if let Some(arr) = parsed.as_array() {
        let mut nodes = arr.clone();
        if first_has_fields(&nodes, &["server", "method"]) {
            set_nodetype_checked(&mut nodes, "sip008")?;
        } else if first_has_fields(&nodes, &["type", "server"]) {
            set_nodetype_checked(&mut nodes, "sing-box")?;
        }
        return Some(nodes);
    }

    Some(Vec::new())
}

fn parse_subscription_nodes(body: &str) -> Vec<Value> {
    if let Some(nodes) = try_parse_json_nodes(body) {
        return nodes;
    }

    let nodes = parse_mihomo_yaml(body).unwrap_or_default();
    if nodes.is_empty() {
        let decoded = decode_base64_str(body);
        if let Some(decoded) = decoded.as_deref() {
            if let Some(decoded_nodes) = parse_mihomo_yaml(decoded) {
                if !decoded_nodes.is_empty() {
                    return decoded_nodes;
                }
            }
            if !decoded.is_empty() {
                let replaced = decoded.replace(' ', "_");
                let trimmed = trim_ascii_ws(&replaced);
                return trimmed.split('\n').map(str_val).collect();
            }
        }
    }

    nodes
}

#[derive(Clone)]
struct FormatInfo {
    format: String,
    nodes: usize,
    unusable: bool,
}

fn raw_key_colon(line: &str, key: &str) -> bool {
    let Some(rest) = line.strip_prefix(key) else {
        return false;
    };
    rest.trim_start_matches(|c: char| c.is_ascii_whitespace())
        .starts_with(':')
}

fn line_has_key(line: &str, key: &str) -> bool {
    raw_key_colon(
        line.trim_start_matches(|c: char| c.is_ascii_whitespace()),
        key,
    )
}

fn raw_starts_top_key(line: &str) -> bool {
    let bytes = line.as_bytes();
    let mut i = 0;
    while i < bytes.len()
        && (bytes[i].is_ascii_alphanumeric() || matches!(bytes[i], b'_' | b'-'))
    {
        i += 1;
    }
    if i == 0 {
        return false;
    }
    while i < bytes.len() && bytes[i].is_ascii_whitespace() {
        i += 1;
    }
    bytes.get(i) == Some(&b':')
}

fn classify(s: &str) -> Option<FormatInfo> {
    if s.is_empty() || s == "nil" {
        return None;
    }

    let head = trim_ascii_ws(s).chars().next();
    if matches!(head, Some('{') | Some('[')) {
        let parsed = serde_json::from_str::<Value>(s).ok();
        if let Some(Value::Object(obj)) = parsed.as_ref() {
            if let Some(Value::Array(outbounds)) = obj.get("outbounds") {
                let mut typed = 0;
                let mut protocolled = 0;
                let mut real_nodes = 0;
                for ob in outbounds {
                    let Some(o) = ob.as_object() else {
                        continue;
                    };
                    let ob_type = o.get("type");
                    if has_len(ob_type) {
                        typed += 1;
                        if is_real_outbound_type(ob_type) && has_len(o.get("server")) {
                            real_nodes += 1;
                        }
                    }
                    if has_len(o.get("protocol")) {
                        protocolled += 1;
                    }
                }
                if typed > 0 {
                    return Some(FormatInfo {
                        format: "sing-box".into(),
                        nodes: real_nodes,
                        unusable: false,
                    });
                }
                if protocolled > 0 {
                    return Some(FormatInfo {
                        format: "v2ray-config".into(),
                        nodes: 0,
                        unusable: true,
                    });
                }
                return Some(FormatInfo {
                    format: "sing-box(no-node)".into(),
                    nodes: 0,
                    unusable: true,
                });
            }
            if let Some(Value::Array(proxies)) = obj.get("proxies") {
                return Some(FormatInfo {
                    format: "clash-json".into(),
                    nodes: proxies.len(),
                    unusable: false,
                });
            }
            if let Some(Value::Array(servers)) = obj.get("servers") {
                return Some(FormatInfo {
                    format: "sip008".into(),
                    nodes: servers.len(),
                    unusable: false,
                });
            }
            if obj.get("type").map(truthy).unwrap_or(false)
                && obj.get("server").map(truthy).unwrap_or(false)
            {
                return Some(FormatInfo {
                    format: "sing-box".into(),
                    nodes: 1,
                    unusable: false,
                });
            }
        }
        if let Some(Value::Array(arr)) = parsed.as_ref() {
            let n = arr
                .iter()
                .filter(|item| {
                    item.as_object()
                        .map(|o| {
                            o.get("type").map(truthy).unwrap_or(false)
                                || o.get("server").map(truthy).unwrap_or(false)
                        })
                        .unwrap_or(false)
                })
                .count();
            return Some(FormatInfo {
                format: "node-array".into(),
                nodes: n,
                unusable: false,
            });
        }
        return None;
    }

    let has_proxies = s
        .split('\n')
        .any(|line| line_has_key(line, "proxies") || line_has_key(line, "proxy-groups"));
    if has_proxies {
        let mut n = 0;
        let mut in_proxies = false;
        for line in s.split('\n') {
            let trimmed_line = trim_ascii_ws(line);
            if raw_key_colon(line, "proxies") {
                in_proxies = true;
                continue;
            }
            if in_proxies && raw_starts_top_key(line) {
                break;
            }
            if in_proxies {
                let t = trimmed_line;
                if let Some(rest) = t.strip_prefix('-') {
                    let mut rest = rest.trim_start_matches(|c: char| c.is_whitespace());
                    if let Some(r) = rest.strip_prefix('{') {
                        rest = r.trim_start_matches(|c: char| c.is_whitespace());
                    }
                    let is_named = |prefix: &str| {
                        rest.strip_prefix(prefix)
                            .map(|tail| {
                                tail.trim_start_matches(|c: char| c.is_whitespace())
                                    .starts_with(':')
                            })
                            .unwrap_or(false)
                    };
                    if is_named("name") || is_named("type") {
                        n += 1;
                    }
                }
            }
        }
        return Some(FormatInfo {
            format: "clash-yaml".into(),
            nodes: n,
            unusable: false,
        });
    }

    let known_schemes = [
        "vmess",
        "vless",
        "trojan",
        "ss",
        "ssr",
        "hysteria",
        "hysteria2",
        "hy2",
        "tuic",
        "anytls",
        "socks",
        "socks5",
    ];
    let mut proxy_uris = 0;
    for line in s.split('\n') {
        let line = trim_ascii_ws(line);
        if let Some((scheme, _)) = line.split_once("://") {
            if known_schemes
                .iter()
                .any(|known| scheme.eq_ignore_ascii_case(known))
            {
                proxy_uris += 1;
            }
        }
    }
    if proxy_uris > 0 {
        return Some(FormatInfo {
            format: "uri-list".into(),
            nodes: proxy_uris,
            unusable: false,
        });
    }

    None
}

fn detect_subscription_format(body: &str) -> Value {
    let empty_format = || {
        let mut o = Map::new();
        o.insert("format".into(), str_val("empty"));
        o.insert("ok".into(), Value::Bool(false));
        o.insert("nodes".into(), Value::Number(0.into()));
        Value::Object(o)
    };

    if body.is_empty() || body == "nil" {
        return empty_format();
    }

    let text = trim_ascii_ws(body);
    if text.is_empty() {
        return empty_format();
    }

    if is_doctype_html(text) || is_html_tag(text) {
        let mut o = Map::new();
        o.insert("format".into(), str_val("html"));
        o.insert("ok".into(), Value::Bool(false));
        o.insert("nodes".into(), Value::Number(0.into()));
        return Value::Object(o);
    }

    let stripped: String = text
        .chars()
        .filter(|c| *c != '\u{feff}' && !matches!(c, '\r' | '\n' | '\t' | ' '))
        .collect();
    let looks_b64 = !stripped.is_empty()
        && stripped
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '/' | '=' | '_' | '-'))
        && !stripped.starts_with('{')
        && !stripped.starts_with('[');

    let mut decoded: Option<String> = if looks_b64 {
        try_base64_decode(text)
    } else {
        None
    };

    if let Some(d) = decoded.as_deref() {
        if is_doctype_html(d) {
            decoded = None;
        }
    }

    if let Some(d) = decoded.clone() {
        let trimmed_first = d.trim_start_matches(|c: char| c.is_whitespace());
        let first_ok = !trimmed_first.starts_with('{') && !trimmed_first.starts_with('[');
        let scheme_like = d
            .split_once("://")
            .map(|(scheme, _)| {
                !scheme.is_empty()
                    && scheme
                        .chars()
                        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '.' | '-'))
            })
            .unwrap_or(false);
        let yaml_like = d.split('\n').any(|line| {
            let t = line.trim_start_matches(|c: char| c.is_whitespace());
            t.starts_with("proxies:") || t.starts_with("proxy-groups:")
        });
        let stripped_decoded: String = d
            .chars()
            .filter(|c| !matches!(c, '\r' | '\n' | '\t' | ' '))
            .collect();
        let all_b64 = !stripped_decoded.is_empty()
            && stripped_decoded
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, '+' | '/' | '=' | '_' | '-'));
        if first_ok && !scheme_like && !yaml_like && all_b64 {
            if let Some(twice) = try_base64_decode(&d) {
                if !twice.is_empty() && !is_doctype_html(&twice) {
                    decoded = Some(twice);
                }
            }
        }
    }

    let direct = classify(text);
    if let Some(info) = direct.as_ref() {
        if info.nodes > 0 {
            let mut o = Map::new();
            o.insert("format".into(), str_val(&info.format));
            o.insert("ok".into(), Value::Bool(true));
            o.insert("nodes".into(), Value::Number(info.nodes.into()));
            return Value::Object(o);
        }
    }

    let via_base64 = decoded.as_deref().and_then(classify);
    if let Some(info) = via_base64.as_ref() {
        if info.nodes > 0 {
            let mut o = Map::new();
            o.insert("format".into(), str_val(&format!("base64-{}", info.format)));
            o.insert("ok".into(), Value::Bool(true));
            o.insert("nodes".into(), Value::Number(info.nodes.into()));
            return Value::Object(o);
        }
    }

    let with_no_node = |info: FormatInfo| -> Value {
        let fmt = if info.format.is_empty() {
            "unknown".to_string()
        } else {
            info.format.clone()
        };
        let mut o = Map::new();
        if info.unusable || fmt.ends_with("(no-node)") {
            o.insert("format".into(), str_val(&fmt));
        } else {
            o.insert("format".into(), str_val(&format!("{}(no-node)", fmt)));
        }
        o.insert("ok".into(), Value::Bool(false));
        o.insert("nodes".into(), Value::Number(0.into()));
        Value::Object(o)
    };

    if let Some(info) = direct {
        return with_no_node(info);
    }
    if let Some(info) = via_base64 {
        return with_no_node(FormatInfo {
            format: format!("base64-{}", info.format),
            nodes: 0,
            unusable: info.unusable,
        });
    }

    let mut o = Map::new();
    o.insert("format".into(), str_val("unknown"));
    o.insert("ok".into(), Value::Bool(false));
    o.insert("nodes".into(), Value::Number(0.into()));
    Value::Object(o)
}

fn read_body_file(path: &str) -> Result<String, i32> {
    match fs::read(path) {
        Ok(bytes) => Ok(String::from_utf8_lossy(&bytes).into_owned()),
        Err(_) => Err(1),
    }
}

pub fn run_detect(args: &[String]) -> i32 {
    let Some(path) = args.first() else {
        return 2;
    };
    let body = match read_body_file(path) {
        Ok(body) => body,
        Err(code) => return code,
    };
    println!("{}", detect_subscription_format(&body));
    0
}

pub fn run_parse(args: &[String]) -> i32 {
    let Some(path) = args.first() else {
        return 2;
    };
    let body = match read_body_file(path) {
        Ok(body) => body,
        Err(code) => return code,
    };
    let nodes = parse_subscription_nodes(&body);
    println!(
        "{}",
        serde_json::to_string(&Value::Array(nodes)).unwrap_or_else(|_| "[]".to_string())
    );
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn yaml_proxy_list_parses_nested_maps() {
        let yaml = "proxies:\n  - name: a\n    type: ss\n    ws-opts:\n      path: /x\n    alpn: [h2, http/1.1]\nproxy-groups:\n  - name: g\n    type: select\n";
        let nodes = parse_mihomo_yaml(yaml).unwrap();
        assert_eq!(nodes.len(), 1);
        let obj = nodes[0].as_object().unwrap();
        assert_eq!(obj.get("name"), Some(&str_val("a")));
        assert_eq!(obj.get("nodetype"), Some(&str_val("mihomo")));
        assert_eq!(obj["ws-opts"]["path"], str_val("/x"));
        assert_eq!(obj["alpn"], serde_json::json!(["h2", "http/1.1"]));
    }

    #[test]
    fn detects_and_parses_uri_base64() {
        let body = "dmxlc3M6Ly9hYmNAZXhhbXBsZS5jb206NDQzP3R5cGU9d3Mmc2VjdXJpdHk9dGxzI2E=\n";
        let info = detect_subscription_format(body);
        assert_eq!(info["ok"], Value::Bool(true));
        assert_eq!(info["format"], str_val("base64-uri-list"));
        assert_eq!(parse_subscription_nodes(body).len(), 1);
    }
}
