use base64::engine::general_purpose::STANDARD;
use base64::Engine;

pub fn b64enc(s: &str) -> String {
    STANDARD.encode(s.as_bytes())
}

pub fn b64dec_ucode(s: &str) -> Option<String> {
    let trimmed = s.trim();
    if trimmed.is_empty() {
        return None;
    }
    let mut raw: Vec<u8> = trimmed
        .bytes()
        .map(|b| match b {
            b'_' => b'/',
            b'-' => b'+',
            _ => b,
        })
        .collect();
    let pad = raw.len() % 4;
    if pad != 0 {
        raw.extend(std::iter::repeat(b'=').take(4 - pad));
    }
    let decoded = STANDARD.decode(&raw).ok()?;
    Some(String::from_utf8_lossy(&decoded).into_owned())
}

pub fn urldecode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(hi), Some(lo)) = (hex(bytes[i + 1]), hex(bytes[i + 2])) {
                out.push((hi << 4) | lo);
                i += 3;
                continue;
            }
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

fn hex(b: u8) -> Option<u8> {
    match b {
        b'0'..=b'9' => Some(b - b'0'),
        b'a'..=b'f' => Some(b - b'a' + 10),
        b'A'..=b'F' => Some(b - b'A' + 10),
        _ => None,
    }
}
