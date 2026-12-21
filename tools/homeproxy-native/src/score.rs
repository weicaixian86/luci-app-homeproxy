use serde_json::{Map, Number, Value};
use std::fs;
use std::time::{SystemTime, UNIX_EPOCH};

const BASE_ALPHA: f64 = 0.20;
const BASE_MIN_SAMPLES: f64 = 3.0;
const SPIKE_FACTOR: f64 = 3.0;
const BASE_MAX_STEP_UP: f64 = 1.25;
const RECOVER_FACTOR: f64 = 1.2;
const RECOVER_SUCCESSES: f64 = 2.0;
const LOSS_MIN_SAMPLES: f64 = 3.0;
const DEGRADE_INDEX_BASE: f64 = 0.5;
const DEGRADE_MAX_FAILS: f64 = 3.0;
const DEGRADE_PENALTY_MAX: f64 = 1.5;
const DEGRADE_TIME_DECAY: i64 = 15 * 60;
const SAMPLE_DECAY_HALF: i64 = 20 * 60;
const W_DELAY: f64 = 0.30;
const W_LOSS: f64 = 0.30;
const W_JITTER: f64 = 0.0;
const LATENCY_CURVE_K: f64 = 0.3;
const JITTER_MIN_SAMPLES: usize = 3;
const BIZ_FAIL_PENALTY: f64 = 0.5;
const BIZ_FAIL_MAX_COUNT: f64 = 3.0;
const BIZ_FAIL_DECAY: i64 = 15 * 60;
const SPEED_MAX_PENALTY: f64 = 10.0 / 90.0;
const SPEED_MIN_SAMPLES: usize = 3;
const SPEED_COVERAGE_MIN: f64 = 0.5;
const SPEED_REF_FLOOR: f64 = (512 * 1024) as f64;
const SPEED_REF_CEIL: f64 = (32 * 1024 * 1024) as f64;
const QUICK_FACTOR: f64 = 1.5;
const QUICK_MIN_BAD_DELAY: f64 = 500.0;
const QUICK_FALLBACK_RANKS: usize = 3;

#[derive(Clone, Copy, Debug)]
enum Num {
    I(i64),
    F(f64),
}

impl Num {
    fn to_f64(self) -> f64 {
        match self {
            Num::I(v) => v as f64,
            Num::F(v) => v,
        }
    }
}

fn num_of(v: &Value) -> Option<Num> {
    let Value::Number(n) = v else {
        return None;
    };
    if n.is_i64() {
        n.as_i64().map(Num::I)
    } else if n.is_u64() {
        n.as_u64().map(|v| Num::I(v as i64))
    } else {
        n.as_f64().map(Num::F)
    }
}

fn num_value(n: Num) -> Value {
    match n {
        Num::I(v) => Value::Number(Number::from(v)),
        Num::F(v) => Number::from_f64(v)
            .map(Value::Number)
            .unwrap_or(Value::Null),
    }
}

fn truthy(v: Option<&Value>) -> bool {
    match v {
        None | Some(Value::Null) | Some(Value::Bool(false)) => false,
        Some(Value::Number(n)) => n.as_f64().map(|x| x != 0.0).unwrap_or(false),
        Some(Value::String(s)) => !s.is_empty(),
        Some(Value::Array(_)) | Some(Value::Object(_)) => true,
        Some(Value::Bool(true)) => true,
    }
}

fn add(a: Num, b: Num) -> Num {
    match (a, b) {
        (Num::I(x), Num::I(y)) => Num::I(x.wrapping_add(y)),
        _ => Num::F(a.to_f64() + b.to_f64()),
    }
}

fn sub(a: Num, b: Num) -> Num {
    match (a, b) {
        (Num::I(x), Num::I(y)) => Num::I(x.wrapping_sub(y)),
        _ => Num::F(a.to_f64() - b.to_f64()),
    }
}

fn clamp_cmp(a: Num, b: Num) -> std::cmp::Ordering {
    a.to_f64()
        .partial_cmp(&b.to_f64())
        .unwrap_or(std::cmp::Ordering::Less)
}

fn get_num(map: &Map<String, Value>, key: &str) -> Result<Option<Num>, String> {
    match map.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(v) => num_of(v)
            .map(Some)
            .ok_or_else(|| format!("non-numeric field: {key}")),
    }
}

fn get_num_default(map: &Map<String, Value>, key: &str, default: Num) -> Result<Num, String> {
    Ok(get_num(map, key)?.unwrap_or(default))
}

fn now_secs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

fn reliability_loss_inner(map: &Map<String, Value>) -> Result<Num, String> {
    let eff_ok = get_num_default(map, "rel_ok", Num::I(0))?.to_f64() * 1.0;
    let eff_fail = get_num_default(map, "rel_fail", Num::I(0))?.to_f64() * 1.0;
    let eff_total = eff_ok + eff_fail;
    if eff_total >= LOSS_MIN_SAMPLES {
        return Ok(Num::F(eff_fail / (eff_total * 1.0)));
    }
    let ok_cnt = get_num_default(map, "ok_cnt", Num::I(0))?;
    let fail_cnt = get_num_default(map, "fail_cnt", Num::I(0))?;
    let total = add(ok_cnt, fail_cnt);
    if total.to_f64() >= LOSS_MIN_SAMPLES {
        Ok(Num::F(fail_cnt.to_f64() / (total.to_f64() * 1.0)))
    } else {
        Ok(Num::I(0))
    }
}

fn update_baseline_inner(state: &Value, success: bool, delay: Option<&Value>, now: i64) -> Result<Value, String> {
    let mut out = state.clone();
    let map = out
        .as_object_mut()
        .ok_or_else(|| "state is not an object".to_string())?;
    let delay_num = match delay {
        None | Some(Value::Null) => None,
        Some(v) => Some(num_of(v).ok_or_else(|| "delay is not numeric".to_string())?),
    };
    let success = success && delay_num.is_some();
    if success {
        let delay = delay_num.unwrap();
        let delay_f = delay.to_f64();
        let base = get_num(map, "base")?;
        let base_n = get_num(map, "base_n")?;
        let bootstrap = match (base, base_n) {
            (Some(_), Some(bn)) => bn.to_f64() < BASE_MIN_SAMPLES,
            _ => true,
        };
        if bootstrap {
            let prev_sum = add(get_num_default(map, "base_sum", Num::I(0))?, delay);
            map.insert("base_sum".to_string(), num_value(prev_sum));
            let bn = add(get_num_default(map, "base_n", Num::I(0))?, Num::I(1));
            map.insert("base_n".to_string(), num_value(bn));
            let base_val = Num::F(prev_sum.to_f64() / (bn.to_f64() * 1.0));
            map.insert("base".to_string(), num_value(base_val));
        } else if let Some(base) = base {
            if !(delay_f > base.to_f64() * SPIKE_FACTOR) {
                let mut nb = base.to_f64() * (1.0 - BASE_ALPHA) + delay_f * BASE_ALPHA;
                let cap = base.to_f64() * BASE_MAX_STEP_UP;
                if nb > cap {
                    nb = cap;
                }
                map.insert("base".to_string(), num_value(Num::F(nb)));
            }
        }
        let nb = get_num(map, "base")?;
        if truthy(map.get("deg")) {
            if let Some(nb) = nb {
                if delay_f <= nb.to_f64() * RECOVER_FACTOR {
                    let ok = add(get_num_default(map, "deg_ok", Num::I(0))?, Num::I(1));
                    map.insert("deg_ok".to_string(), num_value(ok));
                    if ok.to_f64() >= RECOVER_SUCCESSES {
                        map.insert("deg".to_string(), num_value(Num::I(0)));
                        map.insert("deg_ok".to_string(), num_value(Num::I(0)));
                        map.insert("deg_fail_n".to_string(), num_value(Num::I(0)));
                        map.insert("deg_since".to_string(), num_value(Num::I(0)));
                    }
                } else {
                    map.insert("deg_ok".to_string(), num_value(Num::I(0)));
                }
            } else {
                map.insert("deg_ok".to_string(), num_value(Num::I(0)));
            }
        }
    } else {
        if !truthy(map.get("deg")) {
            map.insert("deg".to_string(), num_value(Num::I(1)));
            map.insert("deg_since".to_string(), num_value(Num::I(now)));
        }
        let n = add(get_num_default(map, "deg_fail_n", Num::I(0))?, Num::I(1));
        map.insert("deg_fail_n".to_string(), num_value(n));
        map.insert("deg_ok".to_string(), num_value(Num::I(0)));
    }
    Ok(out)
}

fn compute_score_inner(
    st: &Value,
    speed: Option<&Value>,
    speed_ref: &Value,
    now: Num,
) -> Result<Num, String> {
    if !truthy(Some(st)) {
        return Ok(Num::I(999));
    }
    let map = st
        .as_object()
        .ok_or_else(|| "state is not an object".to_string())?;
    if !truthy(map.get("ok")) {
        return Ok(Num::I(999));
    }
    let Some(delay) = get_num(map, "delay")? else {
        return Ok(Num::I(999));
    };

    let mut nd = delay.to_f64() / 2000.0;
    if nd > 1.0 {
        nd = 1.0;
    }
    nd = (1.0 + LATENCY_CURVE_K * nd).ln() / (1.0 + LATENCY_CURVE_K).ln();
    let loss = reliability_loss_inner(map)?.to_f64();
    let mut sc = W_DELAY * nd + W_LOSS * loss;

    if let Some(Value::Array(hist)) = map.get("hist") {
        if hist.len() >= JITTER_MIN_SAMPLES {
            let first = num_of(&hist[0]).ok_or_else(|| "hist is not numeric".to_string())?;
            let mut mx = first;
            let mut mn = first;
            for v in hist.iter().skip(1) {
                let n = num_of(v).ok_or_else(|| "hist is not numeric".to_string())?;
                if n.to_f64() > mx.to_f64() {
                    mx = n;
                }
                if n.to_f64() < mn.to_f64() {
                    mn = n;
                }
            }
            let jb = match get_num(map, "base")? {
                Some(base) => base.to_f64(),
                None => (mx.to_f64() + mn.to_f64()) / 2.0,
            };
            if jb > 0.0 {
                let mut jn = (mx.to_f64() - mn.to_f64()) / (jb * 1.0);
                if jn > 1.0 {
                    jn = 1.0;
                }
                sc += W_JITTER * jn;
            }
        }
    }

    if truthy(map.get("deg")) {
        let mut fn_val = get_num_default(map, "deg_fail_n", Num::I(1))?.to_f64();
        if fn_val < 1.0 {
            fn_val = 1.0;
        }
        let n = fn_val.min(DEGRADE_MAX_FAILS);
        let mut pen = DEGRADE_INDEX_BASE * n;
        if pen > DEGRADE_PENALTY_MAX {
            pen = DEGRADE_PENALTY_MAX;
        }
        let mut since = get_num_default(map, "deg_since", Num::I(0))?;
        if since.to_f64() == 0.0 {
            since = get_num_default(map, "ts", Num::I(0))?;
        }
        let age = if since.to_f64() > 0.0 {
            sub(now, since)
        } else {
            Num::I(0)
        };
        if age.to_f64() > 0.0 {
            let exp = div_int_or_float(age, DEGRADE_TIME_DECAY);
            pen *= 0.5f64.powf(exp.to_f64());
        }
        sc += pen;
    }

    let ts = get_num_default(map, "ts", Num::I(0))?;
    if ts.to_f64() > 0.0 {
        let sample_age = sub(now, ts);
        if sample_age.to_f64() > 0.0 {
            let exp = div_int_or_float(sample_age, SAMPLE_DECAY_HALF);
            let w = 0.5f64.powf(exp.to_f64());
            sc = sc * w + 0.5 * (1.0 - w);
        }
    }

    let speed_num = match speed {
        None | Some(Value::Null) => None,
        Some(v) => Some(num_of(v).ok_or_else(|| "speed is not numeric".to_string())?),
    };
    let speed_ref_num = num_of(speed_ref).ok_or_else(|| "speed_ref is not numeric".to_string())?;
    if let Some(sp) = speed_num {
        if sp.to_f64() > 0.0 && speed_ref_num.to_f64() > 0.0 {
            let mut ns = sp.to_f64() / (speed_ref_num.to_f64() * 1.0);
            if ns > 1.0 {
                ns = 1.0;
            }
            sc -= SPEED_MAX_PENALTY * ns;
        }
    }

    let biz_n = get_num_default(map, "biz_n", Num::I(0))?;
    let biz_ts = get_num_default(map, "biz_ts", Num::I(0))?;
    if biz_n.to_f64() > 0.0 && biz_ts.to_f64() > 0.0 {
        let bn = biz_n.to_f64().min(BIZ_FAIL_MAX_COUNT);
        let mut bpen = BIZ_FAIL_PENALTY * bn;
        let bage = sub(now, biz_ts);
        if bage.to_f64() > 0.0 {
            let exp = div_int_or_float(bage, BIZ_FAIL_DECAY);
            bpen *= 0.5f64.powf(exp.to_f64());
        }
        sc += bpen;
    }

    Ok(Num::F(sc))
}

fn div_int_or_float(age: Num, divisor: i64) -> Num {
    match age {
        Num::I(v) => Num::I(v / divisor),
        Num::F(v) => Num::F(v / divisor as f64),
    }
}

fn member_rank_score_inner(
    st: &Value,
    speed: Option<&Value>,
    speed_ref: &Value,
    has_speed: bool,
    now: Num,
) -> Result<Num, String> {
    let speed_num = match speed {
        None | Some(Value::Null) => None,
        Some(v) => Some(num_of(v).ok_or_else(|| "speed is not numeric".to_string())?),
    };
    if has_speed && speed_num.map(|n| n.to_f64() > 0.0).unwrap_or(false) {
        compute_score_inner(st, speed, speed_ref, now)
    } else {
        compute_score_inner(st, None, &Value::Number(Number::from(0)), now)
    }
}

fn quick_probe_bad_inner(st: &Value, delay: Option<&Value>) -> Result<Value, String> {
    let delay_num = match delay {
        None | Some(Value::Null) => None,
        Some(v) => Some(num_of(v).ok_or_else(|| "delay is not numeric".to_string())?),
    };
    let Some(delay) = delay_num else {
        return Ok(Value::Bool(true));
    };
    if !truthy(Some(st)) {
        return Ok(st.clone());
    }
    let Some(map) = st.as_object() else {
        return Ok(Value::Bool(false));
    };
    let Some(base) = get_num(map, "base")? else {
        return Ok(Value::Bool(false));
    };
    Ok(Value::Bool(
        delay.to_f64() >= QUICK_MIN_BAD_DELAY
            && delay.to_f64() > base.to_f64() * QUICK_FACTOR,
    ))
}

fn compute_speed_ref_for_inner(members: &Value, speeds: &Value) -> Result<Value, String> {
    let members = members
        .as_array()
        .ok_or_else(|| "members is not an array".to_string())?;
    let speeds = speeds
        .as_object()
        .ok_or_else(|| "speeds is not an object".to_string())?;
    let mut vals: Vec<Num> = Vec::new();
    for tag in members {
        let tag = tag
            .as_str()
            .ok_or_else(|| "member is not a string".to_string())?;
        let Some(v) = speeds.get(tag) else {
            continue;
        };
        if matches!(v, Value::Null) {
            continue;
        }
        let n = num_of(v).ok_or_else(|| "speed is not numeric".to_string())?;
        if n.to_f64() > 0.0 {
            vals.push(n);
        }
    }
    if vals.len() < SPEED_MIN_SAMPLES {
        return Ok(Value::Number(Number::from(0)));
    }
    if !members.is_empty() && (vals.len() as f64) < (members.len() as f64) * SPEED_COVERAGE_MIN {
        return Ok(Value::Number(Number::from(0)));
    }
    vals.sort_by(|a, b| clamp_cmp(*a, *b));
    let mut idx = ((vals.len() as i64 * 9 + 9) / 10) - 1;
    if idx < 0 {
        idx = 0;
    }
    if idx >= vals.len() as i64 {
        idx = vals.len() as i64 - 1;
    }
    let mut refv = vals[idx as usize];
    if refv.to_f64() < SPEED_REF_FLOOR {
        refv = Num::I(SPEED_REF_FLOOR as i64);
    }
    if refv.to_f64() > SPEED_REF_CEIL {
        refv = Num::I(SPEED_REF_CEIL as i64);
    }
    Ok(num_value(refv))
}

fn expand_score_members_inner(
    tags: &Value,
    proxies: &Value,
    score_tags: &Value,
    depth: Num,
) -> Result<Value, String> {
    let tags_arr = tags
        .as_array()
        .ok_or_else(|| "tags is not an array".to_string())?;
    let proxies_map = proxies
        .as_object()
        .ok_or_else(|| "proxies is not an object".to_string())?;
    let score_tags_arr = score_tags
        .as_array()
        .ok_or_else(|| "score_tags is not an array".to_string())?;
    let mut out: Vec<Value> = Vec::new();
    for t in tags_arr {
        let tag = t
            .as_str()
            .ok_or_else(|| "tag is not a string".to_string())?;
        let mut expanded = false;
        if depth.to_f64() < 4.0 {
            if let Some(sub) = proxies_map.get(tag) {
                if let Some(all) = sub.get("all").and_then(Value::as_array) {
                    if !all.is_empty() && score_tags_arr.iter().any(|x| x == t) {
                        let nested = expand_score_members_inner(
                            &Value::Array(all.clone()),
                            proxies,
                            score_tags,
                            Num::I(depth.to_f64() as i64 + 1),
                        )?;
                        if let Value::Array(nested) = nested {
                            for x in nested {
                                if !out.contains(&x) {
                                    out.push(x);
                                }
                            }
                        }
                        expanded = true;
                    }
                }
            }
        }
        if !expanded && !out.contains(t) {
            out.push(t.clone());
        }
    }
    Ok(Value::Array(out))
}

fn quick_group_rank_inner(payload: &Value) -> Result<Value, String> {
    let p = object_payload(payload)?;
    let tag = p
        .get("tag")
        .and_then(Value::as_str)
        .ok_or_else(|| "tag is not a string".to_string())?;
    let proxies = p.get("proxies").cloned().unwrap_or(Value::Null);
    let score_groups = p.get("score_groups").cloned().unwrap_or(Value::Null);
    let state = p.get("state").cloned().unwrap_or(Value::Null);
    let active = p.get("active").cloned().unwrap_or(Value::Null);
    let now = payload_now(p)?;

    let proxies_map = proxies
        .as_object()
        .ok_or_else(|| "proxies is not an object".to_string())?;
    let Some(all) = proxies_map
        .get("proxies")
        .and_then(Value::as_object)
        .and_then(|m| m.get(tag))
        .and_then(Value::as_object)
        .and_then(|m| m.get("all"))
    else {
        return Ok(Value::Array(Vec::new()));
    };
    if !all.as_array().map(|a| !a.is_empty()).unwrap_or(false) {
        return Ok(Value::Array(Vec::new()));
    }

    let members = expand_score_members_inner(all, &proxies, &score_groups, Num::I(0))?;
    let active_map = active
        .as_object()
        .ok_or_else(|| "active is not an object".to_string())?;
    let speeds = active_map
        .get("speeds")
        .ok_or_else(|| "active.speeds is missing".to_string())?;
    let speeds_map = speeds
        .as_object()
        .ok_or_else(|| "active.speeds is not an object".to_string())?;
    let speed_ref = compute_speed_ref_for_inner(&members, speeds)?;
    let has_speed = !speeds_map.is_empty();
    let state_members = state.get("members").and_then(Value::as_object);

    struct Ranked {
        name: String,
        delay: Num,
        rank: Num,
    }

    let mut list: Vec<Ranked> = Vec::new();
    let members_arr = members
        .as_array()
        .ok_or_else(|| "members is not an array".to_string())?;
    for name in members_arr {
        let name = name
            .as_str()
            .ok_or_else(|| "member is not a string".to_string())?;
        let Some(st) = state_members.and_then(|m| m.get(name)) else {
            continue;
        };
        if !truthy(Some(st)) {
            continue;
        }
        let Some(st_map) = st.as_object() else {
            continue;
        };
        if !truthy(st_map.get("ok")) {
            continue;
        }
        let Some(delay_v) = st_map.get("delay") else {
            continue;
        };
        if matches!(delay_v, Value::Null) {
            continue;
        }
        let delay = num_of(delay_v).ok_or_else(|| "delay is not numeric".to_string())?;
        let rank = member_rank_score_inner(
            st,
            speeds_map.get(name),
            &speed_ref,
            has_speed,
            now,
        )?;
        list.push(Ranked {
            name: name.to_string(),
            delay,
            rank,
        });
    }
    list.sort_by(|a, b| {
        clamp_cmp(a.rank, b.rank).then_with(|| clamp_cmp(a.delay, b.delay))
    });
    Ok(Value::Array(
        list.into_iter()
            .take(QUICK_FALLBACK_RANKS)
            .map(|x| Value::String(x.name))
            .collect(),
    ))
}

fn object_payload<'a>(payload: &'a Value) -> Result<&'a Map<String, Value>, String> {
    payload
        .as_object()
        .ok_or_else(|| "payload is not an object".to_string())
}

fn payload_num(payload: &Map<String, Value>, key: &str, default: Num) -> Result<Num, String> {
    get_num_default(payload, key, default)
}

fn payload_now(payload: &Map<String, Value>) -> Result<Num, String> {
    for key in ["now", "now_ts"] {
        if let Some(v) = payload.get(key) {
            if !matches!(v, Value::Null) {
                return num_of(v).ok_or_else(|| format!("{key} is not numeric"));
            }
        }
    }
    Ok(Num::I(now_secs()))
}

pub fn run(args: &[String]) -> i32 {
    let Some(op) = args.first() else {
        return 2;
    };
    let Some(path) = args.get(1) else {
        return 2;
    };
    let raw = match fs::read_to_string(path) {
        Ok(raw) => raw,
        Err(_) => return 1,
    };
    let payload: Value = match serde_json::from_str(&raw) {
        Ok(v) => v,
        Err(_) => return 1,
    };
    let out = match op.as_str() {
        "compute-score" => (|| -> Result<Value, String> {
            let p = object_payload(&payload)?;
            let st = p.get("state").cloned().unwrap_or(Value::Null);
            let speed = p.get("speed");
            let speed_ref = p.get("speed_ref").cloned().unwrap_or(Value::Null);
            let now = payload_now(p)?;
            Ok(num_value(compute_score_inner(&st, speed, &speed_ref, now)?))
        })(),
        "member-rank-score" => (|| -> Result<Value, String> {
            let p = object_payload(&payload)?;
            let st = p.get("state").cloned().unwrap_or(Value::Null);
            let speed = p.get("speed");
            let speed_ref = p.get("speed_ref").cloned().unwrap_or(Value::Null);
            let has_speed = truthy(p.get("has_speed"));
            let now = payload_now(p)?;
            Ok(num_value(member_rank_score_inner(
                &st,
                speed,
                &speed_ref,
                has_speed,
                now,
            )?))
        })(),
        "update-baseline" => (|| -> Result<Value, String> {
            let p = object_payload(&payload)?;
            let st = p.get("state").cloned().unwrap_or(Value::Null);
            let success = truthy(p.get("success"));
            let delay = p.get("delay");
            let now = payload_now(p)?;
            let now_i = now.to_f64() as i64;
            let state = update_baseline_inner(&st, success, delay, now_i)?;
            let mut o = Map::new();
            o.insert("state".to_string(), state);
            Ok(Value::Object(o))
        })(),
        "reliability-loss" => (|| -> Result<Value, String> {
            let p = object_payload(&payload)?;
            let st = p.get("state").cloned().unwrap_or(Value::Null);
            let map = st
                .as_object()
                .ok_or_else(|| "state is not an object".to_string())?;
            Ok(num_value(reliability_loss_inner(map)?))
        })(),
        "quick-probe-bad" => (|| -> Result<Value, String> {
            let p = object_payload(&payload)?;
            let st = p.get("state").cloned().unwrap_or(Value::Null);
            let delay = p.get("delay");
            let mut o = Map::new();
            o.insert("value".to_string(), quick_probe_bad_inner(&st, delay)?);
            Ok(Value::Object(o))
        })(),
        "compute-speed-ref" => (|| -> Result<Value, String> {
            let p = object_payload(&payload)?;
            let members = p.get("members").cloned().unwrap_or(Value::Null);
            let speeds = p.get("speeds").cloned().unwrap_or(Value::Null);
            compute_speed_ref_for_inner(&members, &speeds)
        })(),
        "expand-members" => (|| -> Result<Value, String> {
            let p = object_payload(&payload)?;
            let tags = p.get("tags").cloned().unwrap_or(Value::Null);
            let proxies = p.get("proxies").cloned().unwrap_or(Value::Null);
            let score_groups = p.get("score_groups").cloned().unwrap_or(Value::Null);
            let depth = payload_num(p, "depth", Num::I(0))?;
            expand_score_members_inner(&tags, &proxies, &score_groups, depth)
        })(),
        "count-biz-failures" => crate::logscan::count_business_failures(&payload),
        "load-active-speeds" => crate::speeds::load_active_speeds(&payload),
        "probe-batch" => crate::probe::run_batch(&payload),
        "probe-one" => crate::probe::run_one(&payload).map(|v| {
            let mut o = Map::new();
            o.insert("value".to_string(), v);
            Value::Object(o)
        }),
        "quick-group-rank" => quick_group_rank_inner(&payload),
        _ => {
            eprintln!("unknown score op: {op}");
            return 64;
        }
    };
    match out {
        Ok(value) => {
            match serde_json::to_string(&value) {
                Ok(text) => println!("{text}"),
                Err(_) => return 1,
            }
            0
        }
        Err(err) => {
            eprintln!("score-eval: {err}");
            1
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn loss_uses_recent_counts_then_total() {
        assert_eq!(
            reliability_loss_inner(json!({"rel_ok": 2.0, "rel_fail": 2.0}).as_object().unwrap())
                .unwrap()
                .to_f64(),
            0.5
        );
        assert_eq!(
            reliability_loss_inner(json!({"ok_cnt": 0, "fail_cnt": 0}).as_object().unwrap())
                .unwrap()
                .to_f64(),
            0.0
        );
    }

    #[test]
    fn score_matches_expected_shape() {
        let st = json!({"ok": true, "delay": 100, "ok_cnt": 3, "fail_cnt": 0, "ts": 1000});
        let score = compute_score_inner(&st, None, &json!(0), Num::I(1000)).unwrap();
        assert!(score.to_f64() > 0.0 && score.to_f64() < 1.0);
    }

    #[test]
    fn quick_group_rank_orders_members() {
        let payload = json!({
            "proxies": {
                "proxies": {
                    "G": {"type": "Selector", "all": ["A", "B", "C", "D"]},
                    "A": {"type": "Shadowsocks"},
                    "B": {"type": "Shadowsocks"},
                    "C": {"type": "Vmess"},
                    "D": {"type": "Trojan"}
                }
            },
            "score_groups": ["G"],
            "tag": "G",
            "state": {
                "members": {
                    "A": {"ok": true, "delay": 120, "base": 100, "ok_cnt": 5, "fail_cnt": 0, "ts": 1699999980},
                    "B": {"ok": true, "delay": 80, "base": 80, "ok_cnt": 5, "fail_cnt": 0, "ts": 1699999980},
                    "C": {"ok": true, "delay": 300, "base": 100, "ok_cnt": 1, "fail_cnt": 4, "ts": 1699999980},
                    "D": {"ok": false, "delay": 50, "base": 50, "ok_cnt": 0, "fail_cnt": 3, "ts": 1699999980}
                }
            },
            "active": {"speeds": {}},
            "now_ts": 1700000000
        });
        assert_eq!(
            quick_group_rank_inner(&payload).unwrap(),
            json!(["B", "A", "C"])
        );
    }
}
