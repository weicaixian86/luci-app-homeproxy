use std::collections::{BTreeMap, HashMap, HashSet};
use std::env;
use std::fs;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::Path;
use std::process::Command;
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const DEFAULT_PORT: u16 = 9090;
const DEFAULT_INTERVAL: u64 = 2;
const DEFAULT_RETAIN: i64 = 300;
const DEFAULT_OUTPUT: &str = "/var/run/homeproxy/topology-history.json";
const MAX_FLOWS: usize = 8192;
const MAX_GROUPS: usize = 200;

#[derive(Default)]
struct Args {
    once: bool,
    port: Option<u16>,
    output: Option<String>,
    interval: Option<u64>,
    retain: Option<i64>,
}

struct Config {
    port: u16,
    secret: String,
    output: String,
    interval: u64,
    retain: i64,
    once: bool,
}

struct Connection {
    id: String,
    rule: String,
    chain: String,
}

struct Flow {
    id: String,
    rule: String,
    chain: String,
    active: bool,
    last_seen: i64,
}

#[derive(Default, Clone, Copy)]
struct Counts {
    active: u64,
    retained: u64,
}

struct GroupCount {
    name: String,
    active: u64,
    retained: u64,
}

struct Snapshot {
    updated: i64,
    last_success: Option<i64>,
    window_secs: i64,
    active: u64,
    retained: u64,
    closed: u64,
    api_ok: bool,
    error: Option<String>,
    by_chain: Vec<GroupCount>,
    by_rule: Vec<GroupCount>,
}

struct Collector {
    flows: HashMap<String, Flow>,
    last_success: Option<i64>,
}

impl Collector {
    fn new() -> Self {
        Self {
            flows: HashMap::new(),
            last_success: None,
        }
    }

    fn sample(&mut self, port: u16, secret: &str, retain: i64) -> Snapshot {
        let now = unix_now();
        let retain = retain.max(0);
        let mut seen = HashSet::new();
        let mut error = None;
        let mut api_ok = false;

        match fetch_connections(port, secret) {
            Ok(connections) => {
                api_ok = true;
                self.last_success = Some(now);
                for connection in connections {
                    seen.insert(connection.id.clone());
                    if let Some(flow) = self.flows.get_mut(&connection.id) {
                        flow.rule = connection.rule;
                        flow.chain = connection.chain;
                        flow.active = true;
                        flow.last_seen = now;
                    } else {
                        self.flows.insert(
                            connection.id.clone(),
                            Flow {
                                id: connection.id,
                                rule: connection.rule,
                                chain: connection.chain,
                                active: true,
                                last_seen: now,
                            },
                        );
                    }
                }
                for flow in self.flows.values_mut() {
                    if flow.active && !seen.contains(&flow.id) {
                        flow.active = false;
                    }
                }
            }
            Err(message) => error = Some(message),
        }

        self.flows
            .retain(|_, flow| flow.active || now - flow.last_seen <= retain);
        if self.flows.len() > MAX_FLOWS {
            let mut ordered: Vec<(bool, i64, String)> = self
                .flows
                .iter()
                .map(|(id, flow)| (flow.active, flow.last_seen, id.clone()))
                .collect();
            ordered.sort_by_key(|(active, last_seen, _)| (*active, *last_seen));
            for (_, _, id) in ordered.into_iter().take(self.flows.len() - MAX_FLOWS) {
                self.flows.remove(&id);
            }
        }

        let active = self.flows.values().filter(|flow| flow.active).count() as u64;
        let retained = self.flows.len() as u64;
        Snapshot {
            updated: now,
            last_success: self.last_success,
            window_secs: retain,
            active,
            retained,
            closed: retained - active,
            api_ok,
            error,
            by_chain: group_counts(&self.flows, |flow| flow.chain.clone()),
            by_rule: group_counts(&self.flows, |flow| {
                if flow.rule.is_empty() {
                    "final".to_string()
                } else {
                    flow.rule.clone()
                }
            }),
        }
    }
}

fn parse_args() -> Args {
    let mut args = Args::default();
    let mut values = env::args().skip(1);
    while let Some(arg) = values.next() {
        match arg.as_str() {
            "--once" => args.once = true,
            "--port" => args.port = values.next().and_then(|value| value.parse().ok()),
            "--output" => args.output = values.next(),
            "--interval" => args.interval = values.next().and_then(|value| value.parse().ok()),
            "--retain" => args.retain = values.next().and_then(|value| value.parse().ok()),
            _ => {}
        }
    }
    args
}

fn env_number<T: std::str::FromStr>(name: &str) -> Option<T> {
    env::var(name).ok().and_then(|value| value.parse().ok())
}

fn uci_get(key: &str) -> String {
    match Command::new("uci").args(["-q", "get", key]).output() {
        Ok(output) if output.status.success() => {
            String::from_utf8_lossy(&output.stdout).trim().to_string()
        }
        _ => String::new(),
    }
}

fn controller_port(controller: &str) -> u16 {
    controller
        .rsplit(':')
        .next()
        .and_then(|value| value.trim().parse().ok())
        .unwrap_or(DEFAULT_PORT)
}

fn load_config() -> Config {
    let args = parse_args();
    let controller = uci_get("homeproxy.clash_api.external_controller");
    let port = env_number("HP_CLASH_PORT")
        .or(args.port)
        .unwrap_or_else(|| controller_port(&controller));
    let secret =
        env::var("HP_CLASH_SECRET").unwrap_or_else(|_| uci_get("homeproxy.clash_api.secret"));
    let output = env::var("HP_TOPOLOGY_OUT")
        .ok()
        .or(args.output)
        .filter(|value| !value.is_empty())
        .unwrap_or_else(|| DEFAULT_OUTPUT.to_string());
    let interval = env_number("HP_TOPOLOGY_INTERVAL")
        .or(args.interval)
        .unwrap_or(DEFAULT_INTERVAL)
        .max(1);
    let retain = env_number("HP_TOPOLOGY_RETAIN")
        .or(args.retain)
        .unwrap_or(DEFAULT_RETAIN)
        .max(0);
    Config {
        port,
        secret,
        output,
        interval,
        retain,
        once: args.once,
    }
}

fn unix_now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_secs() as i64)
        .unwrap_or(0)
}

#[derive(Clone)]
enum Json {
    Null,
    Bool(bool),
    Number(String),
    String(String),
    Array(Vec<Json>),
    Object(BTreeMap<String, Json>),
}

impl Json {
    fn get(&self, key: &str) -> Option<&Json> {
        match self {
            Json::Object(map) => map.get(key),
            _ => None,
        }
    }

    fn as_array(&self) -> Option<&[Json]> {
        match self {
            Json::Array(items) => Some(items),
            _ => None,
        }
    }

    fn as_object(&self) -> Option<&BTreeMap<String, Json>> {
        match self {
            Json::Object(map) => Some(map),
            _ => None,
        }
    }

    #[cfg(test)]
    fn as_str(&self) -> Option<&str> {
        match self {
            Json::String(text) => Some(text),
            _ => None,
        }
    }
}

struct JsonParser<'a> {
    data: &'a [u8],
    pos: usize,
}

fn parse_json(input: &str) -> Result<Json, String> {
    let mut parser = JsonParser {
        data: input.as_bytes(),
        pos: 0,
    };
    parser.skip_space();
    let value = parser.value()?;
    parser.skip_space();
    if parser.pos != parser.data.len() {
        return Err("json: trailing data".to_string());
    }
    Ok(value)
}

impl<'a> JsonParser<'a> {
    fn skip_space(&mut self) {
        while self.pos < self.data.len() && self.data[self.pos].is_ascii_whitespace() {
            self.pos += 1;
        }
    }

    fn peek(&self) -> Option<u8> {
        self.data.get(self.pos).copied()
    }

    fn take(&mut self) -> Option<u8> {
        let byte = self.peek()?;
        self.pos += 1;
        Some(byte)
    }

    fn expect(&mut self, expected: u8) -> Result<(), String> {
        match self.take() {
            Some(byte) if byte == expected => Ok(()),
            _ => Err(format!("json: expected {}", expected as char)),
        }
    }

    fn value(&mut self) -> Result<Json, String> {
        self.skip_space();
        match self.peek() {
            Some(b'{') => self.object(),
            Some(b'[') => self.array(),
            Some(b'"') => self.string().map(Json::String),
            Some(b't') => self.literal("true", Json::Bool(true)),
            Some(b'f') => self.literal("false", Json::Bool(false)),
            Some(b'n') => self.literal("null", Json::Null),
            Some(b'-') | Some(b'0'..=b'9') => self.number(),
            _ => Err("json: unexpected value".to_string()),
        }
    }

    fn literal(&mut self, text: &str, value: Json) -> Result<Json, String> {
        if self.data[self.pos..].starts_with(text.as_bytes()) {
            self.pos += text.len();
            Ok(value)
        } else {
            Err("json: bad literal".to_string())
        }
    }

    fn object(&mut self) -> Result<Json, String> {
        self.expect(b'{')?;
        self.skip_space();
        let mut map = BTreeMap::new();
        if self.peek() == Some(b'}') {
            self.pos += 1;
            return Ok(Json::Object(map));
        }
        loop {
            self.skip_space();
            let key = self.string()?;
            self.skip_space();
            self.expect(b':')?;
            let value = self.value()?;
            map.insert(key, value);
            self.skip_space();
            match self.take() {
                Some(b',') => continue,
                Some(b'}') => break,
                _ => return Err("json: bad object".to_string()),
            }
        }
        Ok(Json::Object(map))
    }

    fn array(&mut self) -> Result<Json, String> {
        self.expect(b'[')?;
        self.skip_space();
        let mut items = Vec::new();
        if self.peek() == Some(b']') {
            self.pos += 1;
            return Ok(Json::Array(items));
        }
        loop {
            items.push(self.value()?);
            self.skip_space();
            match self.take() {
                Some(b',') => continue,
                Some(b']') => break,
                _ => return Err("json: bad array".to_string()),
            }
        }
        Ok(Json::Array(items))
    }

    fn string(&mut self) -> Result<String, String> {
        self.expect(b'"')?;
        let mut output = String::new();
        let mut raw_start = self.pos;
        loop {
            let byte = self
                .peek()
                .ok_or_else(|| "json: unterminated string".to_string())?;
            if byte == b'"' {
                output.push_str(
                    std::str::from_utf8(&self.data[raw_start..self.pos])
                        .map_err(|error| format!("json: {error}"))?,
                );
                self.pos += 1;
                return Ok(output);
            }
            if byte == b'\\' {
                output.push_str(
                    std::str::from_utf8(&self.data[raw_start..self.pos])
                        .map_err(|error| format!("json: {error}"))?,
                );
                self.pos += 1;
                let escape = self.take().ok_or_else(|| "json: bad escape".to_string())?;
                match escape {
                    b'"' => output.push('"'),
                    b'\\' => output.push('\\'),
                    b'/' => output.push('/'),
                    b'b' => output.push('\u{0008}'),
                    b'f' => output.push('\u{000c}'),
                    b'n' => output.push('\n'),
                    b'r' => output.push('\r'),
                    b't' => output.push('\t'),
                    b'u' => output.push(self.unicode_escape()?),
                    _ => return Err("json: bad escape".to_string()),
                }
                raw_start = self.pos;
                continue;
            }
            self.pos += 1;
        }
    }

    fn hex4(&mut self) -> Result<u32, String> {
        if self.pos + 4 > self.data.len() {
            return Err("json: short unicode escape".to_string());
        }
        let text = std::str::from_utf8(&self.data[self.pos..self.pos + 4])
            .map_err(|error| format!("json: {error}"))?;
        let value = u32::from_str_radix(text, 16).map_err(|error| format!("json: {error}"))?;
        self.pos += 4;
        Ok(value)
    }

    fn unicode_escape(&mut self) -> Result<char, String> {
        let mut code = self.hex4()?;
        if (0xD800..=0xDBFF).contains(&code) {
            self.expect(b'\\')?;
            self.expect(b'u')?;
            let low = self.hex4()?;
            if !(0xDC00..=0xDFFF).contains(&low) {
                return Err("json: bad surrogate".to_string());
            }
            code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00);
        }
        char::from_u32(code).ok_or_else(|| "json: bad codepoint".to_string())
    }

    fn number(&mut self) -> Result<Json, String> {
        let start = self.pos;
        while let Some(byte) = self.peek() {
            if byte.is_ascii_digit() || matches!(byte, b'-' | b'+' | b'.' | b'e' | b'E') {
                self.pos += 1;
            } else {
                break;
            }
        }
        let text = std::str::from_utf8(&self.data[start..self.pos])
            .map_err(|error| format!("json: {error}"))?;
        if text.is_empty() {
            return Err("json: bad number".to_string());
        }
        Ok(Json::Number(text.to_string()))
    }
}

fn value_string(value: Option<&Json>) -> String {
    match value {
        Some(Json::String(text)) => text.clone(),
        Some(Json::Number(number)) => number.clone(),
        Some(Json::Bool(flag)) => flag.to_string(),
        _ => String::new(),
    }
}

fn clip(value: String, limit: usize) -> String {
    value.chars().take(limit).collect()
}

fn parse_connections(payload: &str) -> Result<Vec<Connection>, String> {
    let root = parse_json(payload)?;
    let items = root
        .get("connections")
        .and_then(Json::as_array)
        .ok_or_else(|| "missing connections".to_string())?;
    let mut connections = Vec::new();
    for item in items {
        let Some(object) = item.as_object() else {
            continue;
        };
        let metadata = object.get("metadata").and_then(Json::as_object);
        let source = value_string(metadata.and_then(|meta| meta.get("sourceIP")));
        let mut destination = value_string(metadata.and_then(|meta| meta.get("host")));
        if destination.is_empty() {
            destination = value_string(metadata.and_then(|meta| meta.get("destinationIP")));
        }
        let start = value_string(object.get("start"));
        let rule = clip(value_string(object.get("rule")), 512);
        let chain = object
            .get("chains")
            .and_then(Json::as_array)
            .and_then(|chains| chains.first())
            .map(|value| clip(value_string(Some(value)), 256))
            .unwrap_or_default();
        let mut id = clip(value_string(object.get("id")), 256);
        if id.is_empty() {
            id = clip(format!("{source}|{destination}|{start}|{rule}"), 256);
        }
        if id.is_empty() {
            continue;
        }
        connections.push(Connection { id, rule, chain });
    }
    Ok(connections)
}

fn fetch_connections(port: u16, secret: &str) -> Result<Vec<Connection>, String> {
    let payload = http_get(port, secret, "/connections")?;
    parse_connections(&payload)
}

fn http_get(port: u16, secret: &str, path: &str) -> Result<String, String> {
    let address = SocketAddr::from(([127, 0, 0, 1], port));
    let mut stream = TcpStream::connect_timeout(&address, Duration::from_secs(3))
        .map_err(|error| format!("connect: {error}"))?;
    stream.set_read_timeout(Some(Duration::from_secs(5))).ok();
    stream.set_write_timeout(Some(Duration::from_secs(3))).ok();
    let authorization = if secret.is_empty() {
        String::new()
    } else {
        format!("Authorization: Bearer {secret}\r\n")
    };
    let request = format!(
        "GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nAccept: application/json\r\n{authorization}Connection: close\r\n\r\n"
    );
    stream
        .write_all(request.as_bytes())
        .map_err(|error| format!("write: {error}"))?;
    let mut response = Vec::new();
    stream
        .read_to_end(&mut response)
        .map_err(|error| format!("read: {error}"))?;

    let split = response
        .windows(4)
        .position(|window| window == b"\r\n\r\n")
        .ok_or_else(|| "http: missing headers".to_string())?;
    let head = String::from_utf8_lossy(&response[..split]);
    let body = &response[split + 4..];
    let status = head.lines().next().unwrap_or("");
    if !status.contains(" 200 ") {
        return Err(format!("http: {}", status.trim()));
    }
    let lower = head.to_ascii_lowercase();
    if lower.contains("transfer-encoding: chunked") {
        return decode_chunked(body)
            .and_then(|bytes| String::from_utf8(bytes).map_err(|error| format!("utf8: {error}")));
    }
    let mut length = None;
    for line in head.lines() {
        if let Some((name, value)) = line.split_once(':') {
            if name.eq_ignore_ascii_case("content-length") {
                length = value.trim().parse::<usize>().ok();
            }
        }
    }
    let bytes = match length {
        Some(length) if body.len() >= length => &body[..length],
        Some(_) => return Err("http: short body".to_string()),
        None => body,
    };
    String::from_utf8(bytes.to_vec()).map_err(|error| format!("utf8: {error}"))
}

fn decode_chunked(body: &[u8]) -> Result<Vec<u8>, String> {
    let mut decoded = Vec::new();
    let mut index = 0;
    loop {
        let line_end = body[index..]
            .windows(2)
            .position(|window| window == b"\r\n")
            .map(|offset| index + offset)
            .ok_or_else(|| "chunk: missing size".to_string())?;
        let line = String::from_utf8_lossy(&body[index..line_end]);
        let size_text = line.split(';').next().unwrap_or("").trim();
        let size =
            usize::from_str_radix(size_text, 16).map_err(|error| format!("chunk: {error}"))?;
        index = line_end + 2;
        if size == 0 {
            break;
        }
        if index + size > body.len() {
            return Err("chunk: short body".to_string());
        }
        decoded.extend_from_slice(&body[index..index + size]);
        index += size;
        if body.get(index..index + 2) != Some(b"\r\n") {
            return Err("chunk: missing separator".to_string());
        }
        index += 2;
    }
    Ok(decoded)
}

fn group_counts<F>(flows: &HashMap<String, Flow>, key: F) -> Vec<GroupCount>
where
    F: Fn(&Flow) -> String,
{
    let mut grouped: BTreeMap<String, Counts> = BTreeMap::new();
    for flow in flows.values() {
        let name = key(flow);
        if name.is_empty() {
            continue;
        }
        let counts = grouped.entry(name).or_default();
        counts.retained += 1;
        if flow.active {
            counts.active += 1;
        }
    }
    let mut rows: Vec<GroupCount> = grouped
        .into_iter()
        .map(|(name, counts)| GroupCount {
            name,
            active: counts.active,
            retained: counts.retained,
        })
        .collect();
    rows.sort_by(|left, right| {
        right
            .retained
            .cmp(&left.retained)
            .then_with(|| left.name.cmp(&right.name))
    });
    rows.truncate(MAX_GROUPS);
    rows
}

fn quote_json(value: &str) -> String {
    let mut output = String::from("\"");
    for character in value.chars() {
        match character {
            '"' => output.push_str("\\\""),
            '\\' => output.push_str("\\\\"),
            '\n' => output.push_str("\\n"),
            '\r' => output.push_str("\\r"),
            '\t' => output.push_str("\\t"),
            '\u{0008}' => output.push_str("\\b"),
            '\u{000c}' => output.push_str("\\f"),
            character if (character as u32) < 0x20 => {
                output.push_str(&format!("\\u{:04x}", character as u32));
            }
            character => output.push(character),
        }
    }
    output.push('"');
    output
}

fn append_groups(output: &mut String, groups: &[GroupCount]) {
    output.push('[');
    for (index, group) in groups.iter().enumerate() {
        if index > 0 {
            output.push(',');
        }
        output.push_str(&format!(
            "{{\"name\":{},\"active\":{},\"retained\":{}}}",
            quote_json(&group.name),
            group.active,
            group.retained
        ));
    }
    output.push(']');
}

fn snapshot_json(snapshot: &Snapshot) -> String {
    let mut output = String::new();
    output.push_str("{\"version\":1");
    output.push_str(&format!(",\"updated\":{}", snapshot.updated));
    output.push_str(",\"last_success\":");
    match snapshot.last_success {
        Some(value) => output.push_str(&value.to_string()),
        None => output.push_str("null"),
    }
    output.push_str(&format!(",\"window_secs\":{}", snapshot.window_secs));
    output.push_str(&format!(",\"active\":{}", snapshot.active));
    output.push_str(&format!(",\"retained\":{}", snapshot.retained));
    output.push_str(&format!(",\"closed\":{}", snapshot.closed));
    output.push_str(&format!(",\"api_ok\":{}", snapshot.api_ok));
    output.push_str(",\"error\":");
    match &snapshot.error {
        Some(error) => output.push_str(&quote_json(error)),
        None => output.push_str("null"),
    }
    output.push_str(",\"by_chain\":");
    append_groups(&mut output, &snapshot.by_chain);
    output.push_str(",\"by_rule\":");
    append_groups(&mut output, &snapshot.by_rule);
    output.push_str("}\n");
    output
}

fn write_snapshot(path: &str, snapshot: &Snapshot) -> Result<(), String> {
    if let Some(parent) = Path::new(path).parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent).map_err(|error| format!("mkdir: {error}"))?;
        }
    }
    let temporary = format!("{path}.tmp.{}", std::process::id());
    fs::write(&temporary, snapshot_json(snapshot)).map_err(|error| format!("write: {error}"))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(&temporary, fs::Permissions::from_mode(0o600)).ok();
    }
    fs::rename(&temporary, path).map_err(|error| format!("rename: {error}"))
}

fn main() {
    let config = load_config();
    let mut collector = Collector::new();
    let mut last_error = None;

    loop {
        let snapshot = collector.sample(config.port, &config.secret, config.retain);
        if snapshot.api_ok {
            if last_error.take().is_some() {
                eprintln!("clash api recovered");
            }
        } else if snapshot.error != last_error {
            if let Some(error) = snapshot.error.as_deref() {
                eprintln!("clash api: {error}");
            }
            last_error = snapshot.error.clone();
        }
        if let Err(error) = write_snapshot(&config.output, &snapshot) {
            eprintln!("snapshot: {error}");
        }
        if config.once {
            break;
        }
        thread::sleep(Duration::from_secs(config.interval));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decodes_chunked_body() {
        let body = b"4\r\nWiki\r\n5\r\npedia\r\n0\r\n\r\n";
        assert_eq!(decode_chunked(body).unwrap(), b"Wikipedia");
    }

    #[test]
    fn parses_connections_and_chain() {
        let payload = r#"{"connections":[{"id":"a","metadata":{"sourceIP":"10.0.0.2","host":"example.com"},"chains":["node","group"],"rule":"rule-set(test)"}]}"#;
        let connections = parse_connections(payload).unwrap();
        assert_eq!(connections.len(), 1);
        assert_eq!(connections[0].id, "a");
        assert_eq!(connections[0].chain, "node");
        assert_eq!(connections[0].rule, "rule-set(test)");
    }

    #[test]
    fn parses_escaped_unicode() {
        let value = parse_json(r#""\u9999\u6e2f \ud83c\uddfa\ud83c\uddf8""#).unwrap();
        assert_eq!(value.as_str().unwrap(), "香港 🇺🇸");
    }

    #[test]
    fn groups_active_and_retained_counts() {
        let flows = HashMap::from([
            (
                "a".to_string(),
                Flow {
                    id: "a".to_string(),
                    rule: "rule-a".to_string(),
                    chain: "node-a".to_string(),
                    active: true,
                    last_seen: 1,
                },
            ),
            (
                "b".to_string(),
                Flow {
                    id: "b".to_string(),
                    rule: "rule-a".to_string(),
                    chain: "node-b".to_string(),
                    active: false,
                    last_seen: 1,
                },
            ),
        ]);
        let rows = group_counts(&flows, |flow| flow.chain.clone());
        assert_eq!(rows.len(), 2);
        assert_eq!(rows[0].name, "node-a");
        assert_eq!(rows[0].active, 1);
        assert_eq!(rows[0].retained, 1);
        assert_eq!(rows[1].name, "node-b");
        assert_eq!(rows[1].active, 0);
        assert_eq!(rows[1].retained, 1);
    }
}
