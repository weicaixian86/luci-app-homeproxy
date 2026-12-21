use std::fs;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::process;

use serde_json::{Map, Value};

use crate::util::{b64dec_ucode, urldecode};

type Obj = Map<String, Value>;

fn field<'a>(v: &'a Value, k: &str) -> Option<&'a Value> {
    match v {
        Value::Object(m) => m.get(k),
        _ => None,
    }
}

fn fv(v: &Value, k: &str) -> Value {
    field(v, k).cloned().unwrap_or(Value::Null)
}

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
        Value::Number(n) => n.as_f64().map(|x| x != 0.0 && !x.is_nan()).unwrap_or(false),
        Value::String(s) => !s.is_empty(),
        _ => true,
    }
}

fn has_value(v: Option<&Value>) -> bool {
    match v {
        None => false,
        Some(Value::Null) => false,
        Some(Value::String(s)) => !s.is_empty() && s != "nil",
        _ => true,
    }
}

fn is_empty_uc(v: Option<&Value>) -> bool {
    match v {
        None => true,
        Some(Value::Null) => true,
        Some(Value::Bool(b)) => !*b,
        Some(Value::Number(n)) => n.as_f64().map(|x| x == 0.0).unwrap_or(false),
        Some(Value::String(s)) => s.is_empty() || s == "nil",
        Some(Value::Array(a)) => a.is_empty(),
        Some(Value::Object(m)) => m.is_empty(),
    }
}

fn ucode_json(v: &Value) -> String {
    match v {
        Value::Null => "null".to_string(),
        Value::Bool(b) => b.to_string(),
        Value::Number(n) => n.to_string(),
        Value::String(s) => serde_json::to_string(s).unwrap_or_else(|_| "\"\"".to_string()),
        Value::Array(a) => {
            if a.is_empty() {
                "[ ]".to_string()
            } else {
                format!("[ {} ]", a.iter().map(ucode_json).collect::<Vec<_>>().join(", "))
            }
        }
        Value::Object(m) => {
            if m.is_empty() {
                "{ }".to_string()
            } else {
                format!(
                    "{{ {} }}",
                    m.iter()
                        .map(|(k, v)| format!("{}: {}", serde_json::to_string(k).unwrap_or_default(), ucode_json(v)))
                        .collect::<Vec<_>>()
                        .join(", ")
                )
            }
        }
    }
}

fn fmt_value(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        _ => ucode_json(v),
    }
}

fn to_string_opt(v: Option<&Value>) -> Option<String> {
    let v = v?;
    if !has_value(Some(v)) {
        return None;
    }
    Some(fmt_value(v))
}

fn to_string_value(v: Option<&Value>) -> Value {
    match to_string_opt(v) {
        Some(s) => str_val(&s),
        None => null(),
    }
}

fn bool_to_uci(v: Option<&Value>) -> Value {
    match v {
        Some(Value::Bool(true)) => str_val("1"),
        Some(Value::Bool(false)) => str_val("0"),
        _ => null(),
    }
}

fn normalize_list(v: Option<&Value>) -> Value {
    let v = match v {
        Some(x) if has_value(Some(x)) => x,
        _ => return null(),
    };
    match v {
        Value::Array(_) => v.clone(),
        _ => Value::Array(vec![to_string_value(Some(v))]),
    }
}

fn normalize_alpn(v: Option<&Value>) -> Value {
    let v = match v {
        Some(x) if has_value(Some(x)) => x,
        _ => return null(),
    };
    match v {
        Value::Array(_) => v.clone(),
        Value::String(s) => {
            let items: Vec<Value> = s
                .split(',')
                .map(|x| x.trim().to_string())
                .filter(|x| !x.is_empty())
                .map(|x| Value::String(x))
                .collect();
            if items.is_empty() {
                null()
            } else {
                Value::Array(items)
            }
        }
        _ => Value::Array(vec![to_string_value(Some(v))]),
    }
}

fn normalize_host_list(v: Option<&Value>) -> Value {
    let v = match v {
        Some(x) if has_value(Some(x)) => x,
        _ => return null(),
    };
    match v {
        Value::Array(_) => v.clone(),
        _ => {
            let s = fmt_value(v);
            Value::Array(s.split(',').map(|x| str_val(x)).collect())
        }
    }
}

fn normalize_first(v: Option<&Value>) -> Value {
    let v = match v {
        Some(x) if has_value(Some(x)) => x,
        _ => return null(),
    };
    match v {
        Value::Array(a) => a.first().cloned().unwrap_or(Value::Null),
        _ => to_string_value(Some(v)),
    }
}

fn digits(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|b| b.is_ascii_digit())
}

fn normalize_hysteria_hopping_port_impl(v: Option<&Value>) -> Value {
    let v = match v {
        Some(x) if has_value(Some(x)) => x,
        _ => return null(),
    };
    let s = fmt_value(v);
    let mut ports = Vec::new();
    for part in s.split(',') {
        let p = part.trim();
        if p.is_empty() {
            continue;
        }
        let out = if digits(p) {
            format!("{}:{}", p, p)
        } else {
            p.replace('-', ":")
        };
        ports.push(str_val(&out));
    }
    if ports.is_empty() {
        null()
    } else {
        Value::Array(ports)
    }
}

fn normalize_mihomo_ports(v: Option<&Value>) -> Value {
    let v = match v {
        Some(x) if has_value(Some(x)) => x,
        _ => return null(),
    };
    if let Value::Array(a) = v {
        let out: Vec<Value> = a
            .iter()
            .map(|p| {
                let s = match to_string_opt(Some(p)) {
                    Some(s) => s,
                    None => return null(),
                };
                if digits(&s) {
                    str_val(&format!("{}:{}", s, s))
                } else {
                    str_val(&s.replace('-', ":"))
                }
            })
            .collect();
        return Value::Array(out);
    }
    normalize_hysteria_hopping_port_impl(Some(&Value::String(fmt_value(v))))
}

fn parse_mihomo_speed(v: Option<&Value>) -> Value {
    let s = match to_string_opt(v) {
        Some(s) => s,
        None => return null(),
    };
    let bytes = s.as_bytes();
    let mut start = None;
    for (i, b) in bytes.iter().enumerate() {
        if b.is_ascii_digit() {
            start = Some(i);
            break;
        }
    }
    let start = match start {
        Some(i) => i,
        None => return null(),
    };
    let mut end = start;
    while end < bytes.len() && bytes[end].is_ascii_digit() {
        end += 1;
    }
    match s[start..end].parse::<i64>() {
        Ok(n) => str_val(&n.to_string()),
        Err(_) => null(),
    }
}

fn normalize_packet_encoding(v: Option<&Value>) -> Value {
    let v = match v {
        Some(Value::Null) | None => return null(),
        Some(v) => v,
    };
    let raw = fmt_value(v);
    let raw = raw.trim();
    if raw.is_empty() {
        return null();
    }
    match raw {
        "xudp" | "XUDP" | "xUdp" | "Xudp" => str_val("xudp"),
        "packetaddr" | "PacketAddr" | "packet-addr" | "packet_addr" => str_val("packetaddr"),
        "none" | "None" | "NONE" | "disabled" | "Disabled" | "false" | "False" | "0" | "off" | "Off" => str_val(""),
        _ => null(),
    }
}

fn get_header_host(headers: Option<&Value>) -> Value {
    let headers = match headers {
        Some(v @ Value::Object(_)) => v,
        _ => return null(),
    };
    for key in ["Host", "host", "HOST"] {
        if let Some(v) = field(headers, key) {
            if truthy(v) {
                return v.clone();
            }
        }
    }
    null()
}

fn or_values(a: Option<&Value>, b: Option<&Value>) -> Value {
    if let Some(v) = a {
        if truthy(v) {
            return v.clone();
        }
    }
    b.cloned().unwrap_or(Value::Null)
}

fn apply_transport_opts(config: &mut Obj, proxy: &Value) {
    let network = field(proxy, "network");
    let network_str = match network {
        Some(Value::String(s)) if s == "tcp" => return,
        _ => match to_string_opt(network) {
            Some(s) if has_value(network) && s != "tcp" => s,
            _ => return,
        },
    };
    let empty = Value::Object(Obj::new());
    let ws = field(proxy, "ws-opts").unwrap_or(&empty);
    let grpc = field(proxy, "grpc-opts").unwrap_or(&empty);
    let http_raw = field(proxy, "http-opts").filter(|v| truthy(v));
    let http = http_raw
        .or_else(|| field(proxy, "h2-opts").filter(|v| truthy(v)))
        .unwrap_or(&empty);
    let hu = field(proxy, "http-upgrade-opts").unwrap_or(&empty);
    match network_str.as_str() {
        "ws" => {
            config.insert("transport".into(), str_val("ws"));
            config.insert(
                "ws_path".into(),
                if truthy(field(ws, "path").unwrap_or(&Value::Null)) {
                    to_string_value(field(ws, "path"))
                } else {
                    null()
                },
            );
            config.insert("ws_host".into(), get_header_host(field(ws, "headers")));
            config.insert(
                "websocket_early_data".into(),
                if truthy(field(ws, "early-data").unwrap_or(&Value::Null)) {
                    to_string_value(field(ws, "early-data"))
                } else {
                    null()
                },
            );
            config.insert(
                "websocket_early_data_header".into(),
                if truthy(field(ws, "early-data-header-name").unwrap_or(&Value::Null)) {
                    to_string_value(field(ws, "early-data-header-name"))
                } else {
                    null()
                },
            );
        }
        "grpc" => {
            config.insert("transport".into(), str_val("grpc"));
            let svc = or_values(field(grpc, "grpc-service-name"), field(grpc, "service-name"));
            config.insert("grpc_servicename".into(), to_string_value(Some(&svc)));
        }
        "http" | "h2" => {
            config.insert("transport".into(), str_val("http"));
            config.insert("http_path".into(), normalize_first(field(http, "path")));
            let hh = get_header_host(field(http, "headers"));
            let host = or_values(Some(&hh), field(http, "host"));
            config.insert("http_host".into(), normalize_host_list(Some(&host)));
        }
        "httpupgrade" => {
            config.insert("transport".into(), str_val("httpupgrade"));
            let hh = get_header_host(field(hu, "headers"));
            let host = or_values(Some(&hh), field(hu, "host"));
            config.insert("httpupgrade_host".into(), host);
            config.insert("http_path".into(), normalize_first(field(hu, "path")));
        }
        _ => {}
    }
}

fn urldecode_params(s: &str) -> Map<String, Value> {
    let mut out = Map::new();
    for part in s.split('&') {
        if part.is_empty() {
            continue;
        }
        let (raw_key, raw_val) = match part.find('=') {
            Some(i) => (&part[..i], &part[i + 1..]),
            None => (part, ""),
        };
        if raw_key.is_empty() {
            continue;
        }
        let key = urldecode(raw_key);
        let val = urldecode(raw_val);
        out.insert(key, Value::String(val));
    }
    out
}

fn urlencode(s: &str) -> String {
    let mut out = String::new();
    for b in s.bytes() {
        let ok = b.is_ascii_alphanumeric()
            || matches!(b, b'-' | b'_' | b'.' | b'!' | b'~' | b'*' | b'\'' | b'(' | b')');
        if ok {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{:02X}", b));
        }
    }
    out
}

fn valid_hostname(s: &str) -> bool {
    if s.is_empty() || s.len() > 253 {
        return false;
    }
    if s.starts_with('.') || s.ends_with('.') || s.contains("..") {
        return false;
    }
    s.bytes()
        .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

fn valid_ip4(s: &str) -> bool {
    s.parse::<std::net::Ipv4Addr>().is_ok()
}

fn valid_ip6(s: &str) -> bool {
    s.parse::<std::net::Ipv6Addr>().is_ok()
}

fn valid_host(s: &str) -> bool {
    valid_ip4(s) || valid_ip6(s) || valid_hostname(s)
}

fn valid_port_value(v: &Value) -> bool {
    match v {
        Value::String(s) => digits(s) && s.parse::<u64>().map(|p| p <= 65535).unwrap_or(false),
        Value::Number(n) => {
            n.as_u64().map(|p| p <= 65535).unwrap_or(false)
        }
        _ => false,
    }
}

struct Url {
    hash: Option<String>,
    protocol: String,
    search: Option<String>,
    params: Map<String, Value>,
    port: Option<String>,
    hostname: String,
    pathname: String,
    username: Option<String>,
    password: Option<String>,
}

fn empty_url() -> Url {
    Url {
        hash: None,
        protocol: "http".to_string(),
        search: None,
        params: Map::new(),
        port: None,
        hostname: String::new(),
        pathname: "/".to_string(),
        username: None,
        password: None,
    }
}

fn valid_userinfo_chars(s: &str) -> bool {
    s.bytes()
        .all(|b| (b >= 43 && b <= 95) || (b >= 97 && b <= 122))
}

fn parse_url(input: &str) -> Option<Url> {
    let mut url = input.to_string();
    let mut hash = None;
    if let Some(pos) = url.find('#') {
        if pos + 1 < url.len() {
            hash = Some(url[pos + 1..].to_string());
            url.truncate(pos);
        }
    }

    let mut protocol = None;
    {
        let bytes = url.as_bytes();
        if !bytes.is_empty() && (bytes[0].is_ascii_alphanumeric() || bytes[0] == b'_') {
            let mut i = 1usize;
            while i < bytes.len()
                && (bytes[i].is_ascii_alphanumeric()
                    || matches!(bytes[i], b'+' | b'-' | b'.'))
            {
                i += 1;
            }
            if i >= 2 && i < bytes.len() && bytes[i] == b':' {
                protocol = Some(url[..i].to_string());
                url = url[i + 1..].to_string();
            }
        }
    }

    let mut search = None;
    let mut params = Map::new();
    if let Some(pos) = url.find('?') {
        if pos + 1 < url.len() {
            let q = url[pos + 1..].to_string();
            params = urldecode_params(&q);
            search = Some(q);
            url.truncate(pos);
        }
    }

    let mut hostname = None;
    let mut raw_userinfo = None;
    let mut port = None;
    if let Some(rest) = url.strip_prefix("//") {
        let end = rest.find('/').unwrap_or(rest.len());
        let mut val = rest[..end].to_string();
        url = rest[end..].to_string();

        if let Some(at) = val.find('@') {
            if at > 0 {
                raw_userinfo = Some(val[..at].to_string());
                val = val[at + 1..].to_string();
            }
        }

        if let Some(colon) = val.rfind(':') {
            let tail = &val[colon + 1..];
            if digits(tail) {
                port = Some(tail.to_string());
                val.truncate(colon);
            }
        }

        if valid_ip4(&val)
            || valid_ip6(&val.replace('[', "").replace(']', ""))
            || valid_hostname(&val)
        {
            hostname = Some(val);
        }
    }

    let protocol = protocol?;
    let hostname = hostname?;

    let mut username = None;
    let mut password = None;
    if let Some(mut ui) = raw_userinfo {
        if let Some(colon) = ui.find(':') {
            if colon + 1 < ui.len() {
                password = Some(ui[colon + 1..].to_string());
                ui.truncate(colon);
            }
        }
        if !ui.is_empty() && valid_userinfo_chars(&ui) {
            username = Some(ui);
        } else {
            password = None;
        }
    }

    if port.is_none() {
        port = match protocol.as_str() {
            "http" => Some("80".to_string()),
            "https" => Some("443".to_string()),
            _ => None,
        };
    }

    let pathname = if url.is_empty() {
        "/".to_string()
    } else {
        url
    };

    Some(Url {
        hash,
        protocol,
        search,
        params,
        port,
        hostname,
        pathname,
        username,
        password,
    })
}

impl Url {
    fn host_value(&self) -> Value {
        if self.hostname.is_empty() {
            null()
        } else {
            str_val(&self.hostname)
        }
    }
}

fn hash_or_host(url: &Url) -> Value {
    if let Some(h) = &url.hash {
        let d = urldecode(h);
        if !d.is_empty() {
            return str_val(&d);
        }
    }
    if url.hostname.is_empty() {
        return null();
    }
    str_val(&url.hostname)
}

fn param<'a>(params: &'a Map<String, Value>, k: &str) -> Option<&'a Value> {
    params.get(k)
}

fn urldecode_value(v: Option<&Value>) -> Value {
    match v {
        Some(Value::String(s)) => str_val(&urldecode(s)),
        Some(Value::Null) | None => null(),
        Some(v) => str_val(&urldecode(&fmt_value(v))),
    }
}

fn split_limited(s: &str, sep: char, limit: usize) -> Vec<String> {
    if limit == 0 {
        return Vec::new();
    }
    let mut out = Vec::new();
    let mut rest = s;
    loop {
        if out.len() + 1 >= limit {
            out.push(rest.to_string());
            break;
        }
        match rest.find(sep) {
            Some(i) => {
                out.push(rest[..i].to_string());
                rest = &rest[i + sep.len_utf8()..];
            }
            None => {
                out.push(rest.to_string());
                break;
            }
        }
    }
    out
}

fn split_string_value(v: &Value, sep: char) -> Value {
    match v.as_str() {
        Some(s) => Value::Array(s.split(sep).map(str_val).collect()),
        None => null(),
    }
}

struct Parser {
    with_utls: bool,
    with_quic: bool,
    logs: Vec<String>,
    pins: u64,
    quic: Vec<String>,
}

impl Parser {
    fn log(&mut self, msg: String) {
        self.logs.push(msg);
    }

    fn note_skipped_quic(&mut self, type_name: &Value, node_name: Value) -> Option<Value> {
        let tn = match type_name {
            Value::Null => "?".to_string(),
            v => fmt_value(v),
        };
        let nn = match node_name {
            Value::Null => "?".to_string(),
            v => fmt_value(&v),
        };
        self.quic.push(format!("{}（{}）", nn, tn));
        None
    }

    fn tls_insecure_param(&mut self, params: &Map<String, Value>) -> Value {
        if let Some(v) = param(params, "insecure") {
            if v.as_str() == Some("1") {
                return str_val("1");
            }
        }
        if let Some(v) = param(params, "allowInsecure") {
            if v.as_str() == Some("1") {
                return str_val("1");
            }
        }
        if !is_empty_uc(params.get("pinSHA256")) {
            self.pins += 1;
            return str_val("1");
        }
        str_val("0")
    }

    fn parse_mihomo_proxy(&mut self, proxy: &Value) -> Option<Value> {
        if !matches!(proxy, Value::Object(_)) {
            return None;
        }
        let ptype = match field(proxy, "type").and_then(Value::as_str) {
            Some(s) => s.to_string(),
            None => return None,
        };
        let tls_sni = or_values(field(proxy, "servername"), field(proxy, "sni"));
        let tls_fingerprint = or_values(
            field(proxy, "client-fingerprint"),
            field(proxy, "fingerprint"),
        );
        let tls_insecure = {
            let scv = field(proxy, "skip-cert-verify");
            let insecure = field(proxy, "insecure");
            let allow = field(proxy, "allowInsecure");
            if scv == Some(&Value::Bool(true))
                || insecure.and_then(Value::as_str) == Some("1")
                || allow == Some(&Value::Bool(true))
                || allow.and_then(Value::as_str) == Some("1")
            {
                str_val("1")
            } else if scv == Some(&Value::Bool(false))
                || insecure.and_then(Value::as_str) == Some("0")
                || allow == Some(&Value::Bool(false))
                || allow.and_then(Value::as_str) == Some("0")
            {
                str_val("0")
            } else {
                null()
            }
        };
        let mut c = Obj::new();
        let pname = fv(proxy, "name");
        let pserver = fv(proxy, "server");
        match ptype.as_str() {
            "anytls" => {
                let fp_raw = or_values(
                    field(proxy, "client-fingerprint"),
                    field(proxy, "fingerprint"),
                );
                let mut anytls_fp = to_string_value(Some(&fp_raw));
                if anytls_fp.as_str() == Some("none")
                    || anytls_fp.as_str() == Some("disable")
                    || anytls_fp.as_str() == Some("disabled")
                {
                    anytls_fp = null();
                } else if !has_value(Some(&anytls_fp)) {
                    anytls_fp = str_val("chrome");
                }
                c.insert("label".into(), pname.clone());
                c.insert("type".into(), str_val("anytls"));
                c.insert("address".into(), pserver.clone());
                c.insert("port".into(), to_string_value(field(proxy, "port")));
                c.insert("password".into(), fv(proxy, "password"));
                c.insert("tls".into(), str_val("1"));
                c.insert(
                    "tls_sni".into(),
                    or_values(Some(&tls_sni), field(proxy, "peer")),
                );
                c.insert("tls_alpn".into(), normalize_alpn(field(proxy, "alpn")));
                c.insert("tls_insecure".into(), tls_insecure.clone());
                c.insert(
                    "tls_utls".into(),
                    if self.with_utls { anytls_fp } else { null() },
                );
                c.insert(
                    "anytls_idle_session_check_interval".into(),
                    to_string_value(field(proxy, "idle-session-check-interval")),
                );
                c.insert(
                    "anytls_idle_session_timeout".into(),
                    to_string_value(field(proxy, "idle-session-timeout")),
                );
                c.insert(
                    "anytls_min_idle_session".into(),
                    to_string_value(field(proxy, "min-idle-session")),
                );
                c.insert(
                    "tcp_fast_open".into(),
                    if field(proxy, "tfo") == Some(&Value::Bool(true)) {
                        str_val("1")
                    } else {
                        null()
                    },
                );
            }
            "vmess" => {
                c.insert("label".into(), pname.clone());
                c.insert("type".into(), str_val("vmess"));
                c.insert("address".into(), pserver.clone());
                c.insert("port".into(), to_string_value(field(proxy, "port")));
                c.insert("uuid".into(), fv(proxy, "uuid"));
                c.insert(
                    "vmess_alterid".into(),
                    if has_value(field(proxy, "alterId")) {
                        to_string_value(field(proxy, "alterId"))
                    } else {
                        null()
                    },
                );
                c.insert("vmess_encrypt".into(), fv(proxy, "cipher"));
                c.insert(
                    "packet_encoding".into(),
                    normalize_packet_encoding(Some(&or_values(
                        field(proxy, "packet-encoding"),
                        field(proxy, "packetEncoding"),
                    ))),
                );
                c.insert(
                    "tls".into(),
                    if field(proxy, "tls") == Some(&Value::Bool(true)) {
                        str_val("1")
                    } else {
                        str_val("0")
                    },
                );
                c.insert("tls_sni".into(), tls_sni.clone());
                c.insert("tls_alpn".into(), normalize_alpn(field(proxy, "alpn")));
                c.insert("tls_insecure".into(), tls_insecure.clone());
                c.insert(
                    "tls_utls".into(),
                    if self.with_utls {
                        tls_fingerprint.clone()
                    } else {
                        null()
                    },
                );
                c.insert(
                    "tcp_fast_open".into(),
                    if field(proxy, "tfo") == Some(&Value::Bool(true)) {
                        str_val("1")
                    } else {
                        null()
                    },
                );
                apply_transport_opts(&mut c, proxy);
            }
            "hysteria2" => {
                if !self.with_quic {
                    let name = or_values(field(proxy, "name"), field(proxy, "server"));
                    return self.note_skipped_quic(&fv(proxy, "type"), name);
                }
                c.insert("label".into(), pname.clone());
                c.insert("type".into(), str_val("hysteria2"));
                c.insert("address".into(), pserver.clone());
                c.insert("port".into(), to_string_value(field(proxy, "port")));
                c.insert("password".into(), fv(proxy, "password"));
                c.insert(
                    "hysteria_hopping_port".into(),
                    normalize_mihomo_ports(field(proxy, "ports")),
                );
                c.insert(
                    "hysteria_down_mbps".into(),
                    parse_mihomo_speed(field(proxy, "down")),
                );
                c.insert(
                    "hysteria_up_mbps".into(),
                    parse_mihomo_speed(field(proxy, "up")),
                );
                c.insert("hysteria_obfs_type".into(), fv(proxy, "obfs"));
                c.insert(
                    "hysteria_obfs_password".into(),
                    fv(proxy, "obfs-password"),
                );
                c.insert("tls".into(), str_val("1"));
                c.insert("tls_sni".into(), tls_sni.clone());
                c.insert("tls_alpn".into(), normalize_alpn(field(proxy, "alpn")));
                c.insert("tls_insecure".into(), tls_insecure.clone());
                c.insert(
                    "tcp_fast_open".into(),
                    if field(proxy, "tfo") == Some(&Value::Bool(true)) {
                        str_val("1")
                    } else {
                        null()
                    },
                );
            }
            "hysteria" => {
                if !self.with_quic {
                    let name = or_values(field(proxy, "name"), field(proxy, "server"));
                    return self.note_skipped_quic(&fv(proxy, "type"), name);
                }
                let auth_type = if truthy(field(proxy, "auth-str").unwrap_or(&null())) {
                    str_val("string")
                } else if truthy(field(proxy, "auth").unwrap_or(&null())) {
                    str_val("base64")
                } else {
                    null()
                };
                c.insert("label".into(), pname.clone());
                c.insert("type".into(), str_val("hysteria"));
                c.insert("address".into(), pserver.clone());
                c.insert("port".into(), to_string_value(field(proxy, "port")));
                c.insert(
                    "hysteria_hopping_port".into(),
                    normalize_mihomo_ports(field(proxy, "ports")),
                );
                c.insert("hysteria_protocol".into(), fv(proxy, "protocol"));
                c.insert("hysteria_auth_type".into(), auth_type);
                c.insert(
                    "hysteria_auth_payload".into(),
                    or_values(field(proxy, "auth-str"), field(proxy, "auth")),
                );
                c.insert("hysteria_obfs_password".into(), fv(proxy, "obfs"));
                c.insert(
                    "hysteria_down_mbps".into(),
                    parse_mihomo_speed(field(proxy, "down")),
                );
                c.insert(
                    "hysteria_up_mbps".into(),
                    parse_mihomo_speed(field(proxy, "up")),
                );
                c.insert("tls".into(), str_val("1"));
                c.insert("tls_sni".into(), tls_sni.clone());
                c.insert("tls_alpn".into(), normalize_alpn(field(proxy, "alpn")));
                c.insert("tls_insecure".into(), tls_insecure.clone());
                c.insert(
                    "tcp_fast_open".into(),
                    if field(proxy, "tfo") == Some(&Value::Bool(true)) {
                        str_val("1")
                    } else {
                        null()
                    },
                );
            }
            "vless" => {
                let reality = field(proxy, "reality-opts");
                let has_reality = reality.map(truthy).unwrap_or(false);
                c.insert("label".into(), pname.clone());
                c.insert("type".into(), str_val("vless"));
                c.insert("address".into(), pserver.clone());
                c.insert("port".into(), to_string_value(field(proxy, "port")));
                c.insert("uuid".into(), fv(proxy, "uuid"));
                c.insert("vless_flow".into(), fv(proxy, "flow"));
                c.insert(
                    "packet_encoding".into(),
                    normalize_packet_encoding(Some(&or_values(
                        field(proxy, "packet-encoding"),
                        field(proxy, "packetEncoding"),
                    ))),
                );
                c.insert(
                    "tls".into(),
                    if field(proxy, "tls") == Some(&Value::Bool(true)) || has_reality {
                        str_val("1")
                    } else {
                        str_val("0")
                    },
                );
                c.insert("tls_sni".into(), tls_sni.clone());
                c.insert("tls_alpn".into(), normalize_alpn(field(proxy, "alpn")));
                c.insert("tls_insecure".into(), tls_insecure.clone());
                c.insert(
                    "tls_utls".into(),
                    if self.with_utls {
                        tls_fingerprint.clone()
                    } else {
                        null()
                    },
                );
                c.insert(
                    "tls_reality".into(),
                    if has_reality { str_val("1") } else { str_val("0") },
                );
                c.insert(
                    "tls_reality_public_key".into(),
                    if has_reality {
                        field(reality.unwrap(), "public-key").cloned().unwrap_or(Value::Null)
                    } else {
                        null()
                    },
                );
                c.insert(
                    "tls_reality_short_id".into(),
                    if has_reality {
                        field(reality.unwrap(), "short-id").cloned().unwrap_or(Value::Null)
                    } else {
                        null()
                    },
                );
                c.insert(
                    "tcp_fast_open".into(),
                    if field(proxy, "tfo") == Some(&Value::Bool(true)) {
                        str_val("1")
                    } else {
                        null()
                    },
                );
                apply_transport_opts(&mut c, proxy);
            }
            "trojan" => {
                c.insert("label".into(), pname.clone());
                c.insert("type".into(), str_val("trojan"));
                c.insert("address".into(), pserver.clone());
                c.insert("port".into(), to_string_value(field(proxy, "port")));
                c.insert("password".into(), fv(proxy, "password"));
                c.insert(
                    "tls".into(),
                    if field(proxy, "tls") == Some(&Value::Bool(false)) {
                        str_val("0")
                    } else {
                        str_val("1")
                    },
                );
                c.insert("tls_sni".into(), tls_sni.clone());
                c.insert("tls_alpn".into(), normalize_alpn(field(proxy, "alpn")));
                c.insert("tls_insecure".into(), tls_insecure.clone());
                c.insert(
                    "tls_utls".into(),
                    if self.with_utls {
                        tls_fingerprint.clone()
                    } else {
                        null()
                    },
                );
                c.insert(
                    "tcp_fast_open".into(),
                    if field(proxy, "tfo") == Some(&Value::Bool(true)) {
                        str_val("1")
                    } else {
                        null()
                    },
                );
                apply_transport_opts(&mut c, proxy);
            }
            "ss" => {
                let ss_plugin = match field(proxy, "plugin") {
                    Some(Value::String(s)) if s == "simple-obfs" => str_val("obfs-local"),
                    Some(v) => v.clone(),
                    None => null(),
                };
                c.insert("label".into(), pname.clone());
                c.insert("type".into(), str_val("shadowsocks"));
                c.insert("address".into(), pserver.clone());
                c.insert("port".into(), to_string_value(field(proxy, "port")));
                c.insert(
                    "shadowsocks_encrypt_method".into(),
                    fv(proxy, "cipher"),
                );
                c.insert("password".into(), fv(proxy, "password"));
                c.insert("shadowsocks_plugin".into(), ss_plugin);
                c.insert(
                    "shadowsocks_plugin_opts".into(),
                    fv(proxy, "plugin-opts"),
                );
                c.insert(
                    "udp_over_tcp".into(),
                    bool_to_uci(field(proxy, "udp-over-tcp")),
                );
                c.insert(
                    "udp_over_tcp_version".into(),
                    to_string_value(field(proxy, "udp-over-tcp-version")),
                );
                c.insert(
                    "tcp_fast_open".into(),
                    if field(proxy, "tfo") == Some(&Value::Bool(true)) {
                        str_val("1")
                    } else {
                        null()
                    },
                );
            }
            "ssr" => {
                let name = or_values(field(proxy, "name"), field(proxy, "server"));
                self.log(format!("跳过不支持的 ssr 节点：{}。", fmt_value(&name)));
                return None;
            }
            "shadowtls" => {
                c.insert("label".into(), pname.clone());
                c.insert("type".into(), str_val("shadowtls"));
                c.insert("address".into(), pserver.clone());
                c.insert("port".into(), to_string_value(field(proxy, "port")));
                c.insert("password".into(), fv(proxy, "password"));
                let mut version = or_values(
                    field(proxy, "version"),
                    field(proxy, "shadow-tls-version"),
                );
                if !truthy(&version) {
                    version = Value::Number(1.into());
                }
                c.insert("shadowtls_version".into(), to_string_value(Some(&version)));
                c.insert("tls".into(), str_val("1"));
                c.insert("tls_sni".into(), tls_sni.clone());
                c.insert("tls_alpn".into(), normalize_alpn(field(proxy, "alpn")));
                c.insert("tls_insecure".into(), tls_insecure.clone());
                c.insert(
                    "tls_utls".into(),
                    if self.with_utls {
                        tls_fingerprint.clone()
                    } else {
                        null()
                    },
                );
                c.insert(
                    "tcp_fast_open".into(),
                    if field(proxy, "tfo") == Some(&Value::Bool(true)) {
                        str_val("1")
                    } else {
                        null()
                    },
                );
            }
            "socks5" | "socks" | "socks4" | "socks4a" => {
                let ver = if ptype == "socks4a" {
                    "4a"
                } else if ptype == "socks4" {
                    "4"
                } else {
                    "5"
                };
                c.insert("label".into(), pname.clone());
                c.insert("type".into(), str_val("socks"));
                c.insert("address".into(), pserver.clone());
                c.insert("port".into(), to_string_value(field(proxy, "port")));
                c.insert("username".into(), fv(proxy, "username"));
                c.insert("password".into(), fv(proxy, "password"));
                c.insert("socks_version".into(), str_val(ver));
                c.insert(
                    "tls".into(),
                    if field(proxy, "tls") == Some(&Value::Bool(true)) {
                        str_val("1")
                    } else {
                        str_val("0")
                    },
                );
                c.insert("tls_sni".into(), tls_sni.clone());
                c.insert("tls_insecure".into(), tls_insecure.clone());
                c.insert(
                    "tls_utls".into(),
                    if self.with_utls {
                        tls_fingerprint.clone()
                    } else {
                        null()
                    },
                );
                c.insert(
                    "tcp_fast_open".into(),
                    if field(proxy, "tfo") == Some(&Value::Bool(true)) {
                        str_val("1")
                    } else {
                        null()
                    },
                );
            }
            "http" => {
                c.insert("label".into(), pname.clone());
                c.insert("type".into(), str_val("http"));
                c.insert("address".into(), pserver.clone());
                c.insert("port".into(), to_string_value(field(proxy, "port")));
                c.insert("username".into(), fv(proxy, "username"));
                c.insert("password".into(), fv(proxy, "password"));
                c.insert(
                    "tls".into(),
                    if field(proxy, "tls") == Some(&Value::Bool(true)) {
                        str_val("1")
                    } else {
                        str_val("0")
                    },
                );
                c.insert("tls_sni".into(), tls_sni.clone());
                c.insert("tls_insecure".into(), tls_insecure.clone());
                c.insert(
                    "tls_utls".into(),
                    if self.with_utls {
                        tls_fingerprint.clone()
                    } else {
                        null()
                    },
                );
                c.insert(
                    "tcp_fast_open".into(),
                    if field(proxy, "tfo") == Some(&Value::Bool(true)) {
                        str_val("1")
                    } else {
                        null()
                    },
                );
            }
            "tuic" => {
                if !self.with_quic {
                    let name = or_values(field(proxy, "name"), field(proxy, "server"));
                    return self.note_skipped_quic(&fv(proxy, "type"), name);
                }
                let mut hb = fv(proxy, "heartbeat-interval");
                if has_value(Some(&hb)) {
                    hb = Value::Number(
                        hb.as_i64()
                            .or_else(|| {
                                fmt_value(&hb).trim().parse::<i64>().ok()
                            })
                            .unwrap_or(0)
                            .into(),
                    );
                    if hb.as_i64().unwrap_or(0) >= 1000 {
                        hb = Value::Number((hb.as_i64().unwrap_or(0) / 1000).into());
                    }
                }
                c.insert("label".into(), pname.clone());
                c.insert("type".into(), str_val("tuic"));
                c.insert("address".into(), pserver.clone());
                c.insert("port".into(), to_string_value(field(proxy, "port")));
                c.insert("uuid".into(), fv(proxy, "uuid"));
                c.insert(
                    "password".into(),
                    or_values(field(proxy, "password"), field(proxy, "token")),
                );
                c.insert(
                    "tuic_congestion_control".into(),
                    fv(proxy, "congestion-controller"),
                );
                c.insert("tuic_udp_relay_mode".into(), fv(proxy, "udp-relay-mode"));
                c.insert(
                    "tuic_udp_over_stream".into(),
                    bool_to_uci(field(proxy, "udp-over-stream")),
                );
                c.insert(
                    "tuic_enable_zero_rtt".into(),
                    bool_to_uci(field(proxy, "zero-rtt-handshake")),
                );
                c.insert(
                    "tuic_heartbeat".into(),
                    if has_value(Some(&hb)) {
                        to_string_value(Some(&hb))
                    } else {
                        null()
                    },
                );
                c.insert("tls".into(), str_val("1"));
                c.insert(
                    "tls_sni".into(),
                    if truthy(field(proxy, "disable-sni").unwrap_or(&null())) {
                        null()
                    } else {
                        tls_sni.clone()
                    },
                );
                c.insert("tls_alpn".into(), normalize_alpn(field(proxy, "alpn")));
                c.insert("tls_insecure".into(), tls_insecure.clone());
                c.insert(
                    "tcp_fast_open".into(),
                    if field(proxy, "tfo") == Some(&Value::Bool(true)) {
                        str_val("1")
                    } else {
                        null()
                    },
                );
            }
            "ssh" => {
                c.insert("label".into(), pname.clone());
                c.insert("type".into(), str_val("ssh"));
                c.insert("address".into(), pserver.clone());
                c.insert("port".into(), to_string_value(field(proxy, "port")));
                c.insert("username".into(), fv(proxy, "username"));
                c.insert("password".into(), fv(proxy, "password"));
                c.insert("ssh_client_version".into(), fv(proxy, "client-version"));
                c.insert("ssh_host_key".into(), normalize_list(field(proxy, "host-key")));
                c.insert(
                    "ssh_host_key_algo".into(),
                    normalize_list(field(proxy, "host-key-algorithms")),
                );
                c.insert(
                    "ssh_priv_key".into(),
                    normalize_list(field(proxy, "private-key")),
                );
                c.insert(
                    "ssh_priv_key_pp".into(),
                    fv(proxy, "private-key-passphrase"),
                );
                c.insert(
                    "tcp_fast_open".into(),
                    if field(proxy, "tfo") == Some(&Value::Bool(true)) {
                        str_val("1")
                    } else {
                        null()
                    },
                );
            }
            "wireguard" => {
                let mut wg = Vec::new();
                if has_value(field(proxy, "ip")) {
                    wg.push(to_string_value(field(proxy, "ip")));
                }
                if has_value(field(proxy, "ipv6")) {
                    wg.push(to_string_value(field(proxy, "ipv6")));
                }
                c.insert("label".into(), pname.clone());
                c.insert("type".into(), str_val("wireguard"));
                c.insert("address".into(), pserver.clone());
                c.insert("port".into(), to_string_value(field(proxy, "port")));
                c.insert(
                    "wireguard_local_address".into(),
                    if wg.is_empty() { null() } else { Value::Array(wg) },
                );
                c.insert("wireguard_private_key".into(), fv(proxy, "private-key"));
                c.insert(
                    "wireguard_peer_public_key".into(),
                    fv(proxy, "public-key"),
                );
                c.insert(
                    "wireguard_pre_shared_key".into(),
                    fv(proxy, "pre-shared-key"),
                );
                c.insert(
                    "wireguard_reserved".into(),
                    normalize_list(field(proxy, "reserved")),
                );
                c.insert("wireguard_mtu".into(), to_string_value(field(proxy, "mtu")));
                let ka = or_values(
                    field(proxy, "persistent-keepalive"),
                    Some(&or_values(
                        field(proxy, "persistent-keepalive-interval"),
                        field(proxy, "keepalive"),
                    )),
                );
                c.insert(
                    "wireguard_persistent_keepalive_interval".into(),
                    to_string_value(Some(&ka)),
                );
            }
            _ => return None,
        }
        Some(Value::Object(c))
    }

    fn apply_sing_box_tls(&self, config: &mut Obj, outbound: &Value) {
        let tls = match field(outbound, "tls") {
            Some(v @ Value::Object(_)) => v,
            _ => return,
        };
        config.insert(
            "tls".into(),
            if field(tls, "enabled") == Some(&Value::Bool(false)) {
                str_val("0")
            } else {
                str_val("1")
            },
        );
        config.insert(
            "tls_sni".into(),
            field(tls, "server_name").cloned().unwrap_or(Value::Null),
        );
        config.insert(
            "tls_insecure".into(),
            bool_to_uci(field(tls, "insecure")),
        );
        config.insert("tls_alpn".into(), normalize_alpn(field(tls, "alpn")));
        let utls_fp = if self.with_utls {
            field(tls, "utls")
                .and_then(|u| field(u, "fingerprint"))
                .cloned()
                .unwrap_or(Value::Null)
        } else {
            null()
        };
        config.insert("tls_utls".into(), utls_fp);
        let reality = field(tls, "reality");
        let has_reality = reality.map(truthy).unwrap_or(false);
        config.insert(
            "tls_reality".into(),
            if has_reality { str_val("1") } else { str_val("0") },
        );
        config.insert(
            "tls_reality_public_key".into(),
            if has_reality {
                field(reality.unwrap(), "public_key")
                    .cloned()
                    .unwrap_or(Value::Null)
            } else {
                null()
            },
        );
        config.insert(
            "tls_reality_short_id".into(),
            if has_reality {
                field(reality.unwrap(), "short_id")
                    .cloned()
                    .unwrap_or(Value::Null)
            } else {
                null()
            },
        );
    }

    fn apply_sing_box_transport(&self, config: &mut Obj, outbound: &Value) {
        let transport = match field(outbound, "transport") {
            Some(v @ Value::Object(_)) => v,
            _ => return,
        };
        config.insert(
            "transport".into(),
            field(transport, "type").cloned().unwrap_or(Value::Null),
        );
        match field(transport, "type").and_then(Value::as_str) {
            Some("ws") => {
                config.insert(
                    "ws_path".into(),
                    field(transport, "path").cloned().unwrap_or(Value::Null),
                );
                config.insert(
                    "ws_host".into(),
                    get_header_host(field(transport, "headers")),
                );
                config.insert(
                    "websocket_early_data".into(),
                    to_string_value(field(transport, "max_early_data")),
                );
                config.insert(
                    "websocket_early_data_header".into(),
                    field(transport, "early_data_header_name")
                        .cloned()
                        .unwrap_or(Value::Null),
                );
            }
            Some("grpc") => {
                config.insert(
                    "grpc_servicename".into(),
                    field(transport, "service_name")
                        .cloned()
                        .unwrap_or(Value::Null),
                );
            }
            Some("http") => {
                config.insert("http_path".into(), normalize_first(field(transport, "path")));
                let hh = get_header_host(field(transport, "headers"));
                let host = or_values(Some(&hh), field(transport, "host"));
                config.insert("http_host".into(), normalize_host_list(Some(&host)));
                config.insert(
                    "http_method".into(),
                    field(transport, "method").cloned().unwrap_or(Value::Null),
                );
            }
            Some("httpupgrade") => {
                let hh = get_header_host(field(transport, "headers"));
                let host = or_values(Some(&hh), field(transport, "host"));
                config.insert("httpupgrade_host".into(), host);
                config.insert("http_path".into(), normalize_first(field(transport, "path")));
            }
            _ => {}
        }
    }

    fn parse_sing_box_outbound(&mut self, outbound: &Value) -> Option<Value> {
        if !matches!(outbound, Value::Object(_)) {
            return None;
        }
        let port = to_string_value(Some(&or_values(
            field(outbound, "server_port"),
            field(outbound, "port"),
        )));
        let mut c = Obj::new();
        let label = field(outbound, "tag").cloned().unwrap_or(Value::Null);
        let server = field(outbound, "server").cloned().unwrap_or(Value::Null);
        match field(outbound, "type").and_then(Value::as_str) {
            Some("anytls") => {
                c.insert("label".into(), label.clone());
                c.insert("type".into(), str_val("anytls"));
                c.insert("address".into(), server.clone());
                c.insert("port".into(), port.clone());
                c.insert("password".into(), fv(outbound, "password"));
                c.insert("tls".into(), str_val("1"));
            }
            Some("vmess") => {
                c.insert("label".into(), label.clone());
                c.insert("type".into(), str_val("vmess"));
                c.insert("address".into(), server.clone());
                c.insert("port".into(), port.clone());
                c.insert("uuid".into(), fv(outbound, "uuid"));
                c.insert(
                    "vmess_alterid".into(),
                    to_string_value(field(outbound, "alter_id")),
                );
                c.insert(
                    "vmess_encrypt".into(),
                    field(outbound, "security").cloned().unwrap_or(Value::Null),
                );
                c.insert(
                    "packet_encoding".into(),
                    field(outbound, "packet_encoding")
                        .cloned()
                        .unwrap_or(Value::Null),
                );
            }
            Some("vless") => {
                c.insert("label".into(), label.clone());
                c.insert("type".into(), str_val("vless"));
                c.insert("address".into(), server.clone());
                c.insert("port".into(), port.clone());
                c.insert("uuid".into(), fv(outbound, "uuid"));
                c.insert(
                    "vless_flow".into(),
                    field(outbound, "flow").cloned().unwrap_or(Value::Null),
                );
                c.insert(
                    "packet_encoding".into(),
                    field(outbound, "packet_encoding")
                        .cloned()
                        .unwrap_or(Value::Null),
                );
            }
            Some("trojan") => {
                c.insert("label".into(), label.clone());
                c.insert("type".into(), str_val("trojan"));
                c.insert("address".into(), server.clone());
                c.insert("port".into(), port.clone());
                c.insert("password".into(), fv(outbound, "password"));
                c.insert("tls".into(), str_val("1"));
            }
            Some("shadowsocks") => {
                c.insert("label".into(), label.clone());
                c.insert("type".into(), str_val("shadowsocks"));
                c.insert("address".into(), server.clone());
                c.insert("port".into(), port.clone());
                c.insert(
                    "shadowsocks_encrypt_method".into(),
                    field(outbound, "method").cloned().unwrap_or(Value::Null),
                );
                c.insert("password".into(), fv(outbound, "password"));
                c.insert(
                    "shadowsocks_plugin".into(),
                    field(outbound, "plugin").cloned().unwrap_or(Value::Null),
                );
                c.insert(
                    "shadowsocks_plugin_opts".into(),
                    field(outbound, "plugin_opts")
                        .cloned()
                        .unwrap_or(Value::Null),
                );
            }
            Some("shadowtls") => {
                c.insert("label".into(), label.clone());
                c.insert("type".into(), str_val("shadowtls"));
                c.insert("address".into(), server.clone());
                c.insert("port".into(), port.clone());
                c.insert("password".into(), fv(outbound, "password"));
                let mut version = or_values(
                    field(outbound, "version"),
                    Some(&Value::Number(1.into())),
                );
                if !truthy(&version) {
                    version = Value::Number(1.into());
                }
                c.insert(
                    "shadowtls_version".into(),
                    to_string_value(Some(&version)),
                );
                c.insert("tls".into(), str_val("1"));
            }
            Some("hysteria") => {
                c.insert("label".into(), label.clone());
                c.insert("type".into(), str_val("hysteria"));
                c.insert("address".into(), server.clone());
                c.insert("port".into(), port.clone());
                c.insert(
                    "hysteria_hopping_port".into(),
                    field(outbound, "server_ports")
                        .cloned()
                        .unwrap_or(Value::Null),
                );
                let auth_str = field(outbound, "auth_str");
                let auth = field(outbound, "auth");
                c.insert(
                    "hysteria_auth_type".into(),
                    if truthy(auth_str.unwrap_or(&null())) {
                        str_val("string")
                    } else if truthy(auth.unwrap_or(&null())) {
                        str_val("base64")
                    } else {
                        null()
                    },
                );
                c.insert(
                    "hysteria_auth_payload".into(),
                    or_values(auth_str, auth),
                );
                c.insert("hysteria_obfs_password".into(), fv(outbound, "obfs"));
                c.insert(
                    "hysteria_down_mbps".into(),
                    to_string_value(field(outbound, "down_mbps")),
                );
                c.insert(
                    "hysteria_up_mbps".into(),
                    to_string_value(field(outbound, "up_mbps")),
                );
                c.insert("tls".into(), str_val("1"));
            }
            Some("hysteria2") => {
                c.insert("label".into(), label.clone());
                c.insert("type".into(), str_val("hysteria2"));
                c.insert("address".into(), server.clone());
                c.insert("port".into(), port.clone());
                c.insert("password".into(), fv(outbound, "password"));
                c.insert(
                    "hysteria_hopping_port".into(),
                    field(outbound, "server_ports")
                        .cloned()
                        .unwrap_or(Value::Null),
                );
                c.insert(
                    "hysteria_down_mbps".into(),
                    to_string_value(field(outbound, "down_mbps")),
                );
                c.insert(
                    "hysteria_up_mbps".into(),
                    to_string_value(field(outbound, "up_mbps")),
                );
                let obfs = field(outbound, "obfs");
                c.insert(
                    "hysteria_obfs_type".into(),
                    obfs.and_then(|o| field(o, "type")).cloned().unwrap_or(Value::Null),
                );
                c.insert(
                    "hysteria_obfs_password".into(),
                    obfs
                        .and_then(|o| field(o, "password"))
                        .cloned()
                        .unwrap_or(Value::Null),
                );
                c.insert("tls".into(), str_val("1"));
            }
            Some("tuic") => {
                c.insert("label".into(), label.clone());
                c.insert("type".into(), str_val("tuic"));
                c.insert("address".into(), server.clone());
                c.insert("port".into(), port.clone());
                c.insert("uuid".into(), fv(outbound, "uuid"));
                c.insert("password".into(), fv(outbound, "password"));
                c.insert(
                    "tuic_congestion_control".into(),
                    field(outbound, "congestion_control")
                        .cloned()
                        .unwrap_or(Value::Null),
                );
                c.insert(
                    "tuic_udp_relay_mode".into(),
                    field(outbound, "udp_relay_mode")
                        .cloned()
                        .unwrap_or(Value::Null),
                );
                c.insert(
                    "tuic_udp_over_stream".into(),
                    bool_to_uci(field(outbound, "udp_over_stream")),
                );
                c.insert(
                    "tuic_enable_zero_rtt".into(),
                    bool_to_uci(field(outbound, "zero_rtt_handshake")),
                );
                c.insert(
                    "tuic_heartbeat".into(),
                    to_string_value(field(outbound, "heartbeat")),
                );
                c.insert("tls".into(), str_val("1"));
            }
            Some("socks") => {
                c.insert("label".into(), label.clone());
                c.insert("type".into(), str_val("socks"));
                c.insert("address".into(), server.clone());
                c.insert("port".into(), port.clone());
                c.insert("username".into(), fv(outbound, "username"));
                c.insert("password".into(), fv(outbound, "password"));
                c.insert(
                    "socks_version".into(),
                    or_values(field(outbound, "version"), Some(&str_val("5"))),
                );
            }
            Some("http") => {
                c.insert("label".into(), label.clone());
                c.insert("type".into(), str_val("http"));
                c.insert("address".into(), server.clone());
                c.insert("port".into(), port.clone());
                c.insert("username".into(), fv(outbound, "username"));
                c.insert("password".into(), fv(outbound, "password"));
            }
            Some("ssh") => {
                c.insert("label".into(), label.clone());
                c.insert("type".into(), str_val("ssh"));
                c.insert("address".into(), server.clone());
                c.insert("port".into(), port.clone());
                c.insert(
                    "username".into(),
                    or_values(field(outbound, "user"), field(outbound, "username")),
                );
                c.insert("password".into(), fv(outbound, "password"));
                c.insert(
                    "ssh_client_version".into(),
                    field(outbound, "client_version")
                        .cloned()
                        .unwrap_or(Value::Null),
                );
                c.insert(
                    "ssh_host_key".into(),
                    normalize_list(field(outbound, "host_key")),
                );
                c.insert(
                    "ssh_host_key_algo".into(),
                    normalize_list(field(outbound, "host_key_algorithms")),
                );
                c.insert(
                    "ssh_priv_key".into(),
                    normalize_list(field(outbound, "private_key")),
                );
                c.insert(
                    "ssh_priv_key_pp".into(),
                    field(outbound, "private_key_passphrase")
                        .cloned()
                        .unwrap_or(Value::Null),
                );
            }
            Some("wireguard") => {
                c.insert("label".into(), label.clone());
                c.insert("type".into(), str_val("wireguard"));
                c.insert("address".into(), server.clone());
                c.insert("port".into(), port.clone());
                c.insert(
                    "wireguard_local_address".into(),
                    normalize_list(Some(&or_values(
                        field(outbound, "local_address"),
                        field(outbound, "address"),
                    ))),
                );
                c.insert(
                    "wireguard_private_key".into(),
                    fv(outbound, "private_key"),
                );
                c.insert(
                    "wireguard_peer_public_key".into(),
                    fv(outbound, "peer_public_key"),
                );
                c.insert(
                    "wireguard_pre_shared_key".into(),
                    fv(outbound, "pre_shared_key"),
                );
                c.insert(
                    "wireguard_reserved".into(),
                    normalize_list(field(outbound, "reserved")),
                );
                c.insert(
                    "wireguard_mtu".into(),
                    to_string_value(field(outbound, "mtu")),
                );
                c.insert(
                    "wireguard_persistent_keepalive_interval".into(),
                    to_string_value(field(outbound, "persistent_keepalive_interval")),
                );
            }
            _ => return None,
        }
        if !is_empty_uc(Some(&Value::Object(c.clone()))) {
            self.apply_sing_box_tls(&mut c, outbound);
            self.apply_sing_box_transport(&mut c, outbound);
            c.insert(
                "tcp_fast_open".into(),
                bool_to_uci(field(outbound, "tcp_fast_open")),
            );
            c.insert(
                "tcp_multi_path".into(),
                bool_to_uci(field(outbound, "tcp_multi_path")),
            );
            c.insert(
                "udp_fragment".into(),
                bool_to_uci(field(outbound, "udp_fragment")),
            );
        }
        Some(Value::Object(c))
    }

    fn node_missing_fields(config: &Obj) -> Vec<String> {
        let ctype = config
            .get("type")
            .and_then(Value::as_str)
            .unwrap_or("");
        let need: Vec<&str> = match ctype {
            "vless" | "vmess" | "tuic" => vec!["uuid"],
            "trojan" | "hysteria2" | "anytls" => vec!["password"],
            "shadowsocks" => vec!["shadowsocks_encrypt_method", "password"],
            _ => Vec::new(),
        };
        let mut missing = Vec::new();
        for f in need {
            if is_empty_uc(config.get(f)) {
                missing.push(f.to_string());
            }
        }
        if config.get("tls_reality").and_then(Value::as_str) == Some("1")
            && is_empty_uc(config.get("tls_reality_public_key"))
        {
            missing.push("tls_reality_public_key".to_string());
        }
        missing
    }
}

fn parse_uri(parser: &mut Parser, node: &Value) -> Option<Value> {
    let mut config = match node {
        Value::Object(_) => {
            match field(node, "nodetype").and_then(Value::as_str) {
                Some("mihomo") => return parser.parse_mihomo_proxy(node),
                Some("sing-box") => return parser.parse_sing_box_outbound(node),
                Some("sip008") => {
                    let mut c = Obj::new();
                    c.insert("label".into(), fv(node, "remarks"));
                    c.insert("type".into(), str_val("shadowsocks"));
                    c.insert("address".into(), fv(node, "server"));
                    c.insert("port".into(), fv(node, "server_port"));
                    c.insert(
                        "shadowsocks_encrypt_method".into(),
                        fv(node, "method"),
                    );
                    c.insert("password".into(), fv(node, "password"));
                    c.insert("shadowsocks_plugin".into(), fv(node, "plugin"));
                    c.insert(
                        "shadowsocks_plugin_opts".into(),
                        fv(node, "plugin_opts"),
                    );
                    Some(Value::Object(c))
                }
                _ => None,
            }
        }
        Value::String(raw) => parse_uri_string(parser, raw),
        _ => None,
    };

    if let Some(Value::Object(c)) = config.as_mut() {
        if !c.is_empty() {
            let address_val = c.get("address").cloned().unwrap_or(Value::Null);
            if truthy(&address_val) {
                let cleaned = match &address_val {
                    Value::String(s) => str_val(&s.replace('[', "").replace(']', "")),
                    other => other.clone(),
                };
                c.insert("address".into(), cleaned);
            }
            let address = c.get("address").cloned().unwrap_or(Value::Null);
            let port = c.get("port").cloned().unwrap_or(Value::Null);
            let host_ok = match &address {
                Value::String(s) => valid_host(s),
                Value::Number(_) => valid_host(&fmt_value(&address)),
                _ => false,
            };
            if !host_ok || !valid_port_value(&port) {
                let ctype = c.get("type").cloned().unwrap_or(Value::Null);
                let label = c.get("label").cloned().unwrap_or(Value::Null);
                let label_s = if truthy(&label) { fmt_value(&label) } else { "NULL".to_string() };
                parser.log(format!(
                    "跳过无效的 {} 节点：{}。",
                    fmt_value(&ctype),
                    label_s
                ));
                return None;
            } else if !truthy(c.get("label").unwrap_or(&Value::Null)) {
                let address_s = fmt_value(&address);
                let label = if valid_ip6(&address_s) {
                    format!("[{}]:{}", address_s, fmt_value(&port))
                } else {
                    format!("{}:{}", address_s, fmt_value(&port))
                };
                c.insert("label".into(), str_val(&label));
            }

            let missing = Parser::node_missing_fields(c);
            if !missing.is_empty() {
                let ctype = c.get("type").cloned().unwrap_or(Value::Null);
                let label = c.get("label").cloned().unwrap_or(Value::Null);
                let label_s = if truthy(&label) { fmt_value(&label) } else { "NULL".to_string() };
                parser.log(format!(
                    "跳过字段不全的 {} 节点 {}：缺少 {}（生成内核配置会失败）。",
                    fmt_value(&ctype),
                    label_s,
                    missing.join("、")
                ));
                return None;
            }
        }
    }
    let _ = &mut config;
    config
}

fn parse_uri_string(parser: &mut Parser, raw: &str) -> Option<Value> {
    let trimmed = raw.trim();
    let parts: Vec<&str> = trimmed.split("://").collect();
    let scheme = parts.first().copied().unwrap_or("");
    let rest = parts.get(1).copied().unwrap_or("");
    let mut c = Obj::new();
    match scheme {
        "anytls" => {
            let url = parse_url(&format!("http://{}", rest)).unwrap_or_else(empty_url);
            let mut fp = or_values(param(&url.params, "fp"), param(&url.params, "fingerprint"));
            if fp.as_str() == Some("none")
                || fp.as_str() == Some("disable")
                || fp.as_str() == Some("disabled")
            {
                fp = null();
            } else if !has_value(Some(&fp)) {
                fp = str_val("chrome");
            }
            c.insert(
                "label".into(),
                url.hash
                    .as_ref()
                    .map(|h| str_val(&urldecode(h)))
                    .unwrap_or(Value::Null),
            );
            c.insert("type".into(), str_val("anytls"));
            c.insert("address".into(), url.host_value());
            c.insert(
                "port".into(),
                url.port
                    .as_ref()
                    .map(|p| str_val(p))
                    .unwrap_or(Value::Null),
            );
            c.insert(
                "password".into(),
                url.username
                    .as_ref()
                    .map(|u| str_val(&urldecode(u)))
                    .unwrap_or(Value::Null),
            );
            c.insert("tls".into(), str_val("1"));
            c.insert(
                "tls_insecure".into(),
                parser.tls_insecure_param(&url.params),
            );
            c.insert(
                "tls_sni".into(),
                param(&url.params, "sni").cloned().unwrap_or(Value::Null),
            );
            c.insert(
                "tls_utls".into(),
                if parser.with_utls { fp } else { null() },
            );
        }
        "http" | "https" => {
            let url = parse_url(&format!("http://{}", rest)).unwrap_or_else(empty_url);
            c.insert(
                "label".into(),
                url.hash
                    .as_ref()
                    .map(|h| str_val(&urldecode(h)))
                    .unwrap_or(Value::Null),
            );
            c.insert("type".into(), str_val("http"));
            c.insert("address".into(), url.host_value());
            c.insert(
                "port".into(),
                url.port
                    .as_ref()
                    .map(|p| str_val(p))
                    .unwrap_or(Value::Null),
            );
            c.insert(
                "username".into(),
                url.username
                    .as_ref()
                    .filter(|u| truthy(&str_val(u)))
                    .map(|u| str_val(&urldecode(u)))
                    .unwrap_or(Value::Null),
            );
            c.insert(
                "password".into(),
                url.password
                    .as_ref()
                    .filter(|u| truthy(&str_val(u)))
                    .map(|u| str_val(&urldecode(u)))
                    .unwrap_or(Value::Null),
            );
            c.insert(
                "tls".into(),
                if scheme == "https" { str_val("1") } else { str_val("0") },
            );
        }
        "hysteria" => {
            let url = parse_url(&format!("http://{}", rest)).unwrap_or_else(empty_url);
            let node_name = hash_or_host(&url);
            if !parser.with_quic
                || (param(&url.params, "protocol")
                    .map(truthy)
                    .unwrap_or(false)
                    && param(&url.params, "protocol").and_then(Value::as_str) != Some("udp"))
            {
                if !parser.with_quic {
                    return parser.note_skipped_quic(&str_val("hysteria"), node_name);
                }
                parser.log(format!(
                    "Skipping unsupported hysteria node: {}（传输方式不支持）.",
                    fmt_value(&node_name)
                ));
                return None;
            }
            c.insert(
                "label".into(),
                url.hash
                    .as_ref()
                    .map(|h| str_val(&urldecode(h)))
                    .unwrap_or(Value::Null),
            );
            c.insert("type".into(), str_val("hysteria"));
            c.insert("address".into(), url.host_value());
            c.insert(
                "port".into(),
                url.port
                    .as_ref()
                    .map(|p| str_val(p))
                    .unwrap_or(Value::Null),
            );
            c.insert(
                "hysteria_hopping_port".into(),
                normalize_hysteria_hopping_port_impl(param(&url.params, "mport")),
            );
            c.insert(
                "hysteria_protocol".into(),
                param(&url.params, "protocol")
                    .cloned()
                    .unwrap_or_else(|| str_val("udp")),
            );
            c.insert(
                "hysteria_auth_type".into(),
                if param(&url.params, "auth").map(truthy).unwrap_or(false) {
                    str_val("string")
                } else {
                    null()
                },
            );
            c.insert(
                "hysteria_auth_payload".into(),
                param(&url.params, "auth").cloned().unwrap_or(Value::Null),
            );
            c.insert(
                "hysteria_obfs_password".into(),
                param(&url.params, "obfsParam")
                    .cloned()
                    .unwrap_or(Value::Null),
            );
            c.insert(
                "hysteria_down_mbps".into(),
                param(&url.params, "downmbps")
                    .cloned()
                    .unwrap_or(Value::Null),
            );
            c.insert(
                "hysteria_up_mbps".into(),
                param(&url.params, "upmbps")
                    .cloned()
                    .unwrap_or(Value::Null),
            );
            c.insert("tls".into(), str_val("1"));
            c.insert(
                "tls_insecure".into(),
                parser.tls_insecure_param(&url.params),
            );
            c.insert(
                "tls_sni".into(),
                param(&url.params, "peer").cloned().unwrap_or(Value::Null),
            );
            c.insert(
                "tls_alpn".into(),
                param(&url.params, "alpn").cloned().unwrap_or(Value::Null),
            );
        }
        "hysteria2" | "hy2" => {
            let url = parse_url(&format!("http://{}", rest)).unwrap_or_else(empty_url);
            let node_name = hash_or_host(&url);
            if !parser.with_quic {
                return parser.note_skipped_quic(&str_val(scheme), node_name);
            }
            c.insert(
                "label".into(),
                url.hash
                    .as_ref()
                    .map(|h| str_val(&urldecode(h)))
                    .unwrap_or(Value::Null),
            );
            c.insert("type".into(), str_val("hysteria2"));
            c.insert("address".into(), url.host_value());
            c.insert(
                "port".into(),
                url.port
                    .as_ref()
                    .map(|p| str_val(p))
                    .unwrap_or(Value::Null),
            );
            let pass = url.username.as_ref().and_then(|u| {
                if !u.is_empty() {
                    let combined = match &url.password {
                        Some(p) if !p.is_empty() => format!("{}:{}", u, p),
                        _ => u.clone(),
                    };
                    Some(str_val(&urldecode(&combined)))
                } else {
                    None
                }
            });
            c.insert("password".into(), pass.unwrap_or(Value::Null));
            c.insert(
                "hysteria_hopping_port".into(),
                normalize_hysteria_hopping_port_impl(param(&url.params, "mport")),
            );
            c.insert(
                "hysteria_obfs_type".into(),
                param(&url.params, "obfs").cloned().unwrap_or(Value::Null),
            );
            c.insert(
                "hysteria_obfs_password".into(),
                param(&url.params, "obfs-password")
                    .cloned()
                    .unwrap_or(Value::Null),
            );
            c.insert("tls".into(), str_val("1"));
            c.insert(
                "tls_insecure".into(),
                parser.tls_insecure_param(&url.params),
            );
            c.insert(
                "tls_sni".into(),
                param(&url.params, "sni").cloned().unwrap_or(Value::Null),
            );
        }
        "socks" | "socks4" | "socks4a" | "socks5" | "socsk5" | "socks5h" => {
            let url = parse_url(&format!("http://{}", rest)).unwrap_or_else(empty_url);
            let version = if scheme == "socks4a" {
                "4a"
            } else if scheme.contains('4') {
                "4"
            } else {
                "5"
            };
            c.insert(
                "label".into(),
                url.hash
                    .as_ref()
                    .map(|h| str_val(&urldecode(h)))
                    .unwrap_or(Value::Null),
            );
            c.insert("type".into(), str_val("socks"));
            c.insert("address".into(), url.host_value());
            c.insert(
                "port".into(),
                url.port
                    .as_ref()
                    .map(|p| str_val(p))
                    .unwrap_or(Value::Null),
            );
            c.insert(
                "username".into(),
                url.username
                    .as_ref()
                    .filter(|u| !u.is_empty())
                    .map(|u| str_val(&urldecode(u)))
                    .unwrap_or(Value::Null),
            );
            c.insert(
                "password".into(),
                url.password
                    .as_ref()
                    .filter(|u| !u.is_empty())
                    .map(|u| str_val(&urldecode(u)))
                    .unwrap_or(Value::Null),
            );
            c.insert("socks_version".into(), str_val(version));
        }
        "ss" => {
            let mut rest_owned = rest.to_string();
            let s_parts: Vec<&str> = rest.split('#').collect();
            let mut s_label = String::new();
            if s_parts.len() <= 2 {
                if s_parts.len() == 2 {
                    s_label = format!("#{}", urlencode(s_parts[1]));
                }
                if let Some(dec) = b64dec_ucode(s_parts[0]) {
                    if !dec.is_empty() {
                        rest_owned = format!("{}{}", dec, s_label);
                    }
                }
            }
            let url = parse_url(&format!("http://{}", rest_owned)).unwrap_or_else(empty_url);
            let userinfo: Vec<Value> = if url.username.as_ref().map(|u| !u.is_empty()).unwrap_or(false)
                && url.password.as_ref().map(|p| !p.is_empty()).unwrap_or(false)
            {
                vec![
                    str_val(url.username.as_ref().unwrap()),
                    str_val(&urldecode(url.password.as_ref().unwrap())),
                ]
            } else if url.username.as_ref().map(|u| !u.is_empty()).unwrap_or(false) {
                let decoded = b64dec_ucode(&urldecode(url.username.as_ref().unwrap()));
                decoded
                    .map(|s| s.splitn(2, ':').map(|x| str_val(x)).collect())
                    .unwrap_or_default()
            } else {
                Vec::new()
            };
            let mut ss_plugin = null();
            let mut ss_plugin_opts = null();
            if url.search.as_ref().map(|s| !s.is_empty()).unwrap_or(false)
                && param(&url.params, "plugin").map(truthy).unwrap_or(false)
            {
                let plugin = param(&url.params, "plugin").unwrap();
                let info = split_limited(&fmt_value(plugin), ';', 2);
                let mut p0 = info.first().cloned().unwrap_or_default();
                if p0 == "simple-obfs" {
                    p0 = "obfs-local".to_string();
                }
                ss_plugin = str_val(&p0);
                if info.len() > 1 {
                    ss_plugin_opts = str_val(&info[1]);
                }
            }
            c.insert(
                "label".into(),
                url.hash
                    .as_ref()
                    .map(|h| str_val(&urldecode(h)))
                    .unwrap_or(Value::Null),
            );
            c.insert("type".into(), str_val("shadowsocks"));
            c.insert("address".into(), url.host_value());
            c.insert(
                "port".into(),
                url.port
                    .as_ref()
                    .map(|p| str_val(p))
                    .unwrap_or(Value::Null),
            );
            c.insert(
                "shadowsocks_encrypt_method".into(),
                userinfo.first().cloned().unwrap_or(Value::Null),
            );
            c.insert(
                "password".into(),
                userinfo.get(1).cloned().unwrap_or(Value::Null),
            );
            c.insert("shadowsocks_plugin".into(), ss_plugin);
            c.insert("shadowsocks_plugin_opts".into(), ss_plugin_opts);
        }
        "trojan" => {
            let url = parse_url(&format!("http://{}", rest)).unwrap_or_else(empty_url);
            let ptype = param(&url.params, "type").cloned().unwrap_or(Value::Null);
            c.insert(
                "label".into(),
                url.hash
                    .as_ref()
                    .map(|h| str_val(&urldecode(h)))
                    .unwrap_or(Value::Null),
            );
            c.insert("type".into(), str_val("trojan"));
            c.insert("address".into(), url.host_value());
            c.insert(
                "port".into(),
                url.port
                    .as_ref()
                    .map(|p| str_val(p))
                    .unwrap_or(Value::Null),
            );
            c.insert(
                "password".into(),
                url.username
                    .as_ref()
                    .map(|u| str_val(&urldecode(u)))
                    .unwrap_or(Value::Null),
            );
            c.insert(
                "transport".into(),
                if ptype.as_str() == Some("tcp") { null() } else { ptype.clone() },
            );
            c.insert("tls".into(), str_val("1"));
            c.insert(
                "tls_insecure".into(),
                parser.tls_insecure_param(&url.params),
            );
            c.insert(
                "tls_sni".into(),
                param(&url.params, "sni").cloned().unwrap_or(Value::Null),
            );
            match ptype.as_str() {
                Some("grpc") => {
                    c.insert(
                        "grpc_servicename".into(),
                        param(&url.params, "serviceName")
                            .cloned()
                            .unwrap_or(Value::Null),
                    );
                }
                Some("ws") => {
                    c.insert(
                        "ws_host".into(),
                        if param(&url.params, "host").map(truthy).unwrap_or(false) {
                            urldecode_value(param(&url.params, "host"))
                        } else {
                            null()
                        },
                    );
                    c.insert(
                        "ws_path".into(),
                        if param(&url.params, "path").map(truthy).unwrap_or(false) {
                            urldecode_value(param(&url.params, "path"))
                        } else {
                            null()
                        },
                    );
                    let ws_path = c.get("ws_path").cloned().unwrap_or(Value::Null);
                    if ws_path.as_str().map(|s| s.contains("?ed=")).unwrap_or(false) {
                        let s = ws_path.as_str().unwrap();
                        let mut sp = s.split("?ed=");
                        let first = sp.next().unwrap_or("").to_string();
                        let second = sp.next().unwrap_or("").to_string();
                        c.insert(
                            "websocket_early_data_header".into(),
                            str_val("Sec-WebSocket-Protocol"),
                        );
                        c.insert("websocket_early_data".into(), str_val(&second));
                        c.insert("ws_path".into(), str_val(&first));
                    }
                }
                _ => {}
            }
        }
        "tuic" => {
            let url = parse_url(&format!("http://{}", rest)).unwrap_or_else(empty_url);
            if !parser.with_quic {
                let node_name = hash_or_host(&url);
                return parser.note_skipped_quic(&str_val("tuic"), node_name);
            }
            c.insert(
                "label".into(),
                url.hash
                    .as_ref()
                    .map(|h| str_val(&urldecode(h)))
                    .unwrap_or(Value::Null),
            );
            c.insert("type".into(), str_val("tuic"));
            c.insert("address".into(), url.host_value());
            c.insert(
                "port".into(),
                url.port
                    .as_ref()
                    .map(|p| str_val(p))
                    .unwrap_or(Value::Null),
            );
            c.insert(
                "uuid".into(),
                url.username
                    .as_ref()
                    .map(|u| str_val(u))
                    .unwrap_or(Value::Null),
            );
            c.insert(
                "password".into(),
                url.password
                    .as_ref()
                    .filter(|p| !p.is_empty())
                    .map(|p| str_val(&urldecode(p)))
                    .unwrap_or(Value::Null),
            );
            c.insert(
                "tuic_congestion_control".into(),
                param(&url.params, "congestion_control")
                    .cloned()
                    .unwrap_or(Value::Null),
            );
            c.insert(
                "tuic_udp_relay_mode".into(),
                param(&url.params, "udp_relay_mode")
                    .cloned()
                    .unwrap_or(Value::Null),
            );
            c.insert("tls".into(), str_val("1"));
            c.insert(
                "tls_insecure".into(),
                parser.tls_insecure_param(&url.params),
            );
            c.insert(
                "tls_sni".into(),
                param(&url.params, "sni").cloned().unwrap_or(Value::Null),
            );
            c.insert(
                "tls_alpn".into(),
                if param(&url.params, "alpn").map(truthy).unwrap_or(false) {
                    Value::Array(
                        urldecode(&fmt_value(param(&url.params, "alpn").unwrap()))
                            .split(',')
                            .map(|x| str_val(x))
                            .collect(),
                    )
                } else {
                    null()
                },
            );
        }
        "vless" => {
            let url = parse_url(&format!("http://{}", rest)).unwrap_or_else(empty_url);
            let ptype = param(&url.params, "type").cloned().unwrap_or(Value::Null);
            let node_name = hash_or_host(&url);
            if ptype.as_str() == Some("kcp") {
                parser.log(format!(
                    "跳过不支持的 vless 节点：{}。",
                    fmt_value(&node_name)
                ));
                return None;
            }
            if ptype.as_str() == Some("quic") {
                let quic_sec = param(&url.params, "quicSecurity");
                let bad_sec = quic_sec
                    .map(truthy)
                    .unwrap_or(false)
                    && quic_sec.and_then(Value::as_str) != Some("none");
                if bad_sec || !parser.with_quic {
                    if !parser.with_quic {
                        return parser.note_skipped_quic(&str_val("vless"), node_name);
                    }
                    parser.log(format!(
                        "Skipping unsupported vless node: {}（传输方式不支持）.",
                        fmt_value(&node_name)
                    ));
                    return None;
                }
            }
            let security = param(&url.params, "security").and_then(Value::as_str);
            c.insert(
                "label".into(),
                url.hash
                    .as_ref()
                    .map(|h| str_val(&urldecode(h)))
                    .unwrap_or(Value::Null),
            );
            c.insert("type".into(), str_val("vless"));
            c.insert("address".into(), url.host_value());
            c.insert(
                "port".into(),
                url.port
                    .as_ref()
                    .map(|p| str_val(p))
                    .unwrap_or(Value::Null),
            );
            c.insert(
                "uuid".into(),
                url.username
                    .as_ref()
                    .map(|u| str_val(u))
                    .unwrap_or(Value::Null),
            );
            c.insert(
                "transport".into(),
                if ptype.as_str() == Some("tcp") { null() } else { ptype.clone() },
            );
            c.insert(
                "tls".into(),
                if matches!(security, Some("tls" | "xtls" | "reality")) {
                    str_val("1")
                } else {
                    str_val("0")
                },
            );
            c.insert(
                "tls_insecure".into(),
                parser.tls_insecure_param(&url.params),
            );
            c.insert(
                "tls_sni".into(),
                param(&url.params, "sni").cloned().unwrap_or(Value::Null),
            );
            c.insert(
                "tls_alpn".into(),
                if param(&url.params, "alpn").map(truthy).unwrap_or(false) {
                    Value::Array(
                        urldecode(&fmt_value(param(&url.params, "alpn").unwrap()))
                            .split(',')
                            .map(|x| str_val(x))
                            .collect(),
                    )
                } else {
                    null()
                },
            );
            c.insert(
                "tls_reality".into(),
                if security == Some("reality") { str_val("1") } else { str_val("0") },
            );
            c.insert(
                "tls_reality_public_key".into(),
                if param(&url.params, "pbk").map(truthy).unwrap_or(false) {
                    urldecode_value(param(&url.params, "pbk"))
                } else {
                    null()
                },
            );
            c.insert(
                "tls_reality_short_id".into(),
                param(&url.params, "sid").cloned().unwrap_or(Value::Null),
            );
            c.insert(
                "tls_utls".into(),
                if parser.with_utls {
                    param(&url.params, "fp").cloned().unwrap_or(Value::Null)
                } else {
                    null()
                },
            );
            c.insert(
                "vless_flow".into(),
                if matches!(security, Some("tls" | "reality")) {
                    param(&url.params, "flow").cloned().unwrap_or(Value::Null)
                } else {
                    null()
                },
            );
            c.insert(
                "packet_encoding".into(),
                normalize_packet_encoding(Some(&or_values(
                    param(&url.params, "packetEncoding"),
                    param(&url.params, "packet-encoding"),
                ))),
            );
            match ptype.as_str() {
                Some("grpc") => {
                    c.insert(
                        "grpc_servicename".into(),
                        param(&url.params, "serviceName")
                            .cloned()
                            .unwrap_or(Value::Null),
                    );
                }
                Some("http") | Some("tcp") => {
                    if ptype.as_str() == Some("http")
                        || param(&url.params, "headerType").and_then(Value::as_str)
                            == Some("http")
                    {
                        c.insert(
                            "http_host".into(),
                            if param(&url.params, "host").map(truthy).unwrap_or(false) {
                                Value::Array(
                                    urldecode(&fmt_value(param(&url.params, "host").unwrap()))
                                        .split(',')
                                        .map(|x| str_val(x))
                                        .collect(),
                                )
                            } else {
                                null()
                            },
                        );
                        c.insert(
                            "http_path".into(),
                            if param(&url.params, "path").map(truthy).unwrap_or(false) {
                                urldecode_value(param(&url.params, "path"))
                            } else {
                                null()
                            },
                        );
                    }
                }
                Some("httpupgrade") => {
                    c.insert(
                        "httpupgrade_host".into(),
                        if param(&url.params, "host").map(truthy).unwrap_or(false) {
                            urldecode_value(param(&url.params, "host"))
                        } else {
                            null()
                        },
                    );
                    c.insert(
                        "http_path".into(),
                        if param(&url.params, "path").map(truthy).unwrap_or(false) {
                            urldecode_value(param(&url.params, "path"))
                        } else {
                            null()
                        },
                    );
                }
                Some("ws") => {
                    c.insert(
                        "ws_host".into(),
                        if param(&url.params, "host").map(truthy).unwrap_or(false) {
                            urldecode_value(param(&url.params, "host"))
                        } else {
                            null()
                        },
                    );
                    c.insert(
                        "ws_path".into(),
                        if param(&url.params, "path").map(truthy).unwrap_or(false) {
                            urldecode_value(param(&url.params, "path"))
                        } else {
                            null()
                        },
                    );
                    let ws_path = c.get("ws_path").cloned().unwrap_or(Value::Null);
                    if ws_path.as_str().map(|s| s.contains("?ed=")).unwrap_or(false) {
                        let s = ws_path.as_str().unwrap();
                        let mut sp = s.split("?ed=");
                        let first = sp.next().unwrap_or("").to_string();
                        let second = sp.next().unwrap_or("").to_string();
                        c.insert(
                            "websocket_early_data_header".into(),
                            str_val("Sec-WebSocket-Protocol"),
                        );
                        c.insert("websocket_early_data".into(), str_val(&second));
                        c.insert("ws_path".into(), str_val(&first));
                    }
                }
                _ => {}
            }
        }
        "vmess" => {
            if trimmed.contains('&') {
                parser.log("跳过不支持的 vmess 格式。".to_string());
                return None;
            }
            let decoded = match b64dec_ucode(rest) {
                Some(s) => s,
                None => {
                    parser.log("跳过不支持的 vmess 格式。".to_string());
                    return None;
                }
            };
            let uri: Value = match serde_json::from_str(&decoded) {
                Ok(v @ Value::Object(_)) => v,
                _ => {
                    parser.log("跳过不支持的 vmess 格式。".to_string());
                    return None;
                }
            };
            if fmt_value(&fv(&uri, "v")) != "2" {
                parser.log("跳过不支持的 (null) 格式。".to_string());
                return None;
            }
            let net = field(&uri, "net").cloned().unwrap_or(Value::Null);
            if net.as_str() == Some("kcp") {
                let name = or_values(field(&uri, "ps"), field(&uri, "add"));
                parser.log(format!(
                    "跳过不支持的 (null) 节点：{}。",
                    fmt_value(&name)
                ));
                return None;
            }
            if net.as_str() == Some("quic") {
                let utype = field(&uri, "type");
                let upath = field(&uri, "path");
                let bad = (utype.map(truthy).unwrap_or(false)
                    && utype.and_then(Value::as_str) != Some("none"))
                    || truthy(upath.unwrap_or(&null()))
                    || !parser.with_quic;
                if bad {
                    if !parser.with_quic {
                        let name = or_values(field(&uri, "ps"), field(&uri, "add"));
                        return parser.note_skipped_quic(&null(), name);
                    }
                    let name = or_values(field(&uri, "ps"), field(&uri, "add"));
                    parser.log(format!(
                        "Skipping unsupported (null) node: {}（传输方式不支持）.",
                        fmt_value(&name)
                    ));
                    return None;
                }
            }
            c.insert(
                "label".into(),
                if field(&uri, "ps").map(truthy).unwrap_or(false) {
                    urldecode_value(field(&uri, "ps"))
                } else {
                    null()
                },
            );
            c.insert("type".into(), str_val("vmess"));
            c.insert(
                "address".into(),
                field(&uri, "add").cloned().unwrap_or(Value::Null),
            );
            c.insert(
                "port".into(),
                field(&uri, "port").cloned().unwrap_or(Value::Null),
            );
            c.insert(
                "uuid".into(),
                field(&uri, "id").cloned().unwrap_or(Value::Null),
            );
            c.insert(
                "vmess_alterid".into(),
                field(&uri, "aid").cloned().unwrap_or(Value::Null),
            );
            c.insert(
                "vmess_encrypt".into(),
                or_values(field(&uri, "scy"), Some(&str_val("auto"))),
            );
            c.insert("vmess_global_padding".into(), str_val("1"));
            c.insert(
                "packet_encoding".into(),
                normalize_packet_encoding(Some(&or_values(
                    field(&uri, "packetEncoding"),
                    field(&uri, "packet-encoding"),
                ))),
            );
            c.insert(
                "transport".into(),
                if net.as_str() == Some("tcp") { null() } else { net.clone() },
            );
            c.insert(
                "tls".into(),
                if field(&uri, "tls").and_then(Value::as_str) == Some("tls") {
                    str_val("1")
                } else {
                    str_val("0")
                },
            );
            c.insert(
                "tls_sni".into(),
                or_values(field(&uri, "sni"), field(&uri, "host")),
            );
            c.insert(
                "tls_alpn".into(),
                if field(&uri, "alpn").map(truthy).unwrap_or(false) {
                    split_string_value(field(&uri, "alpn").unwrap(), ',')
                } else {
                    null()
                },
            );
            c.insert(
                "tls_utls".into(),
                if parser.with_utls {
                    field(&uri, "fp").cloned().unwrap_or(Value::Null)
                } else {
                    null()
                },
            );
            match net.as_str() {
                Some("grpc") => {
                    c.insert(
                        "grpc_servicename".into(),
                        field(&uri, "path").cloned().unwrap_or(Value::Null),
                    );
                }
                Some("h2") | Some("tcp") => {
                    if net.as_str() == Some("h2")
                        || field(&uri, "type").and_then(Value::as_str) == Some("http")
                    {
                        c.insert("transport".into(), str_val("http"));
                        c.insert(
                            "http_host".into(),
                            if field(&uri, "host").map(truthy).unwrap_or(false) {
                                split_string_value(field(&uri, "host").unwrap(), ',')
                            } else {
                                null()
                            },
                        );
                        c.insert(
                            "http_path".into(),
                            field(&uri, "path").cloned().unwrap_or(Value::Null),
                        );
                    }
                }
                Some("httpupgrade") => {
                    c.insert(
                        "httpupgrade_host".into(),
                        field(&uri, "host").cloned().unwrap_or(Value::Null),
                    );
                    c.insert(
                        "http_path".into(),
                        field(&uri, "path").cloned().unwrap_or(Value::Null),
                    );
                }
                Some("ws") => {
                    c.insert(
                        "ws_host".into(),
                        field(&uri, "host").cloned().unwrap_or(Value::Null),
                    );
                    c.insert(
                        "ws_path".into(),
                        field(&uri, "path").cloned().unwrap_or(Value::Null),
                    );
                    let ws_path = c.get("ws_path").cloned().unwrap_or(Value::Null);
                    if ws_path.as_str().map(|s| s.contains("?ed=")).unwrap_or(false) {
                        let s = ws_path.as_str().unwrap();
                        let mut sp = s.split("?ed=");
                        let first = sp.next().unwrap_or("").to_string();
                        let second = sp.next().unwrap_or("").to_string();
                        c.insert(
                            "websocket_early_data_header".into(),
                            str_val("Sec-WebSocket-Protocol"),
                        );
                        c.insert("websocket_early_data".into(), str_val(&second));
                        c.insert("ws_path".into(), str_val(&first));
                    }
                }
                _ => {}
            }
        }
        _ => return None,
    }
    Some(Value::Object(c))
}

pub fn run(args: &[String]) -> i32 {
    let input_path = match args.first() {
        Some(p) => p,
        None => {
            eprintln!("usage: homeproxy-native parse-nodes <nodes_file> <with_utls> <with_quic>");
            return 2;
        }
    };
    let with_utls = args.get(1).map(|s| s == "1").unwrap_or(false);
    let with_quic = args.get(2).map(|s| s == "1").unwrap_or(false);
    let raw = match fs::read_to_string(input_path) {
        Ok(s) => s,
        Err(e) => {
            eprintln!("cannot read {}: {}", input_path, e);
            return 3;
        }
    };
    let nodes: Value = match serde_json::from_str(&raw) {
        Ok(v) => v,
        Err(e) => {
            eprintln!("invalid nodes json: {}", e);
            return 4;
        }
    };
    let list = match &nodes {
        Value::Array(a) => a.clone(),
        _ => Vec::new(),
    };
    let mut records = Vec::new();
    for node in list {
        let outcome = catch_unwind(AssertUnwindSafe(|| {
            let mut parser = Parser {
                with_utls,
                with_quic,
                logs: Vec::new(),
                pins: 0,
                quic: Vec::new(),
            };
            let config = if is_empty_uc(Some(&node)) {
                None
            } else {
                parse_uri(&mut parser, &node)
            };
            (parser, config)
        }));
        let mut rec = Obj::new();
        match outcome {
            Ok((parser, config)) => {
                rec.insert(
                    "config".into(),
                    config.unwrap_or(Value::Null),
                );
                rec.insert(
                    "logs".into(),
                    Value::Array(parser.logs.into_iter().map(Value::String).collect()),
                );
                rec.insert("pins".into(), Value::Number(parser.pins.into()));
                rec.insert(
                    "quic".into(),
                    Value::Array(parser.quic.into_iter().map(Value::String).collect()),
                );
                rec.insert("error".into(), Value::Null);
            }
            Err(_) => {
                rec.insert("config".into(), Value::Null);
                rec.insert("logs".into(), Value::Array(Vec::new()));
                rec.insert("pins".into(), Value::Number(0u64.into()));
                rec.insert("quic".into(), Value::Array(Vec::new()));
                rec.insert("error".into(), str_val("native parser failure"));
            }
        }
        records.push(Value::Object(rec));
    }
    let mut out = Obj::new();
    out.insert("records".into(), Value::Array(records));
    match serde_json::to_string(&Value::Object(out)) {
        Ok(s) => {
            println!("{}", s);
            0
        }
        Err(_) => {
            eprintln!("cannot encode result");
            5
        }
    }
}

#[allow(dead_code)]
fn _exit_unused() {
    process::exit(0);
}
