#!/bin/sh
# Static + behavioural checks for luci-app-homeproxy.
#
# Runs everything that can be verified without an OpenWrt SDK:
#   - JavaScript syntax            (node --check)
#   - shell syntax                 (sh -n)
#   - JSON / workflow YAML         (python)
#   - ucode syntax, approximated   (strip imports + wrap + node --check)
#   - gettext catalog consistency  (tools/tests/pocheck.py)
#   - log level filtering          (tools/tests/log_level.test.cjs)
#   - Makefile conffiles exist     (packaging guard)
#   - routing-node DOM behaviour   (tools/tests/routing_pin.test.cjs, needs jsdom)
#
# Usage:
#   sh tools/tests/run.sh
#   NODE=/path/to/node PY=python3 sh tools/tests/run.sh
#
# Missing optional tooling is reported as SKIP, never as a failure, so the same
# script works on a bare dev box and on the CI runner.

set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
PKG="$ROOT/luci-app-homeproxy"
NODE=${NODE:-node}
PY=${PY:-python3}

# OpenWrt runs /bin/sh = busybox ash and GitHub's ubuntu runner uses dash. A
# script can pass `bash -n` locally and still die at parse time in CI (and on
# the router), so prefer the strictest POSIX shell available here instead of
# whatever `sh` happens to be. Git Bash maps `sh` to bash — never trust it.
SHN=dash
command -v dash >/dev/null 2>&1 || SHN=sh

FAILED=0
CHECKS=0
FAILLIST=''

section() { printf '\n== %s ==\n' "$1"; }
ok()      { CHECKS=$((CHECKS + 1)); printf '  OK   %s\n' "$1"; }
bad()     {
	CHECKS=$((CHECKS + 1))
	FAILED=$((FAILED + 1))
	printf '  FAIL %s\n' "$1"
	FAILLIST="$FAILLIST
  - $1"
	# Surface it where it is actually readable: the run's summary page and the
	# annotation list, not just deep inside the step log.
	[ -z "${GITHUB_ACTIONS:-}" ] || printf '::error::%s\n' "$1"
}
skip()    { printf '  SKIP %s\n' "$1"; }

if ! command -v "$NODE" >/dev/null 2>&1; then
	printf 'run.sh: node not found (set NODE=/path/to/node)\n' >&2
	exit 2
fi

WORK=$(mktemp -d 2>/dev/null) || WORK="$ROOT/.tests-tmp"
mkdir -p "$WORK" 2>/dev/null
trap 'rm -rf "$WORK"' EXIT INT TERM

# 自检脚本自己必须能被 dash 解析。CI 与 OpenWrt 上 /bin/sh 是 dash/ash，本地
# Git Bash 的 sh 是 bash —— bash 专属语法（进程替换 <(...)、[[ ]]、数组）在
# 本地一路绿灯，到 CI 却在校验到那一行时 `Syntax error: "(" unexpected`，
# 前面已经打印的 200 多条 OK 全部作废，还容易误以为是某条断言跑了没通过。
# dash 的解析在子进程里进行，自己解析失败不影响父进程继续跑，所以这条能报出来。
if [ "$SHN" = "dash" ]; then
	if dash -n "$0" 2>"$WORK/dashself"; then
		ok "tools/tests/run.sh parses under dash (what CI actually runs)"
	else
		bad "tools/tests/run.sh uses bash-only syntax and cannot run under dash: $(head -2 "$WORK/dashself" | tr '\n' ' ')"
	fi
else
	skip "dash is unavailable, so run.sh cannot verify itself against CI's shell"
fi

# ---------------------------------------------------------------- JavaScript
section "JavaScript syntax"
find "$PKG/htdocs" -type f -name '*.js' | sort > "$WORK/js.list"
while IFS= read -r f; do
	[ -n "$f" ] || continue
	if "$NODE" --check "$f" >"$WORK/node.err" 2>&1; then
		ok "${f#$ROOT/}"
	else
		bad "${f#$ROOT/}  <- $(head -2 "$WORK/node.err" | tr '\n' ' ')"
	fi
done < "$WORK/js.list"

# -------------------------------------------------------------------- shell
section "Shell syntax"
{
	find "$PKG/root" -type f -name '*.sh'
	[ -f "$PKG/root/etc/init.d/homeproxy" ] && printf '%s\n' "$PKG/root/etc/init.d/homeproxy"
	# uci-defaults scripts carry no extension but are plain POSIX shell.
	find "$PKG/root/etc/uci-defaults" -type f 2>/dev/null
	# 工具栏里的脚本（run.sh 自己、以及临时排查用的 *.sh）同样会跑在
	# dash / busybox ash 下，必须一起过 -n；漏掉自己正是 0.2.12 那次
	# 「本地全绿、CI 解析期报 Syntax error」的直接原因。
	find "$ROOT/tools/tests" -type f -name '*.sh' 2>/dev/null
} | sort > "$WORK/sh.list"
while IFS= read -r f; do
	[ -n "$f" ] || continue
	if "$SHN" -n "$f" >"$WORK/sh.err" 2>&1; then
		ok "${f#$ROOT/}"
	else
		bad "${f#$ROOT/}  <- $(head -2 "$WORK/sh.err" | tr '\n' ' ')"
	fi
done < "$WORK/sh.list"

# --------------------------------------------------------------------- JSON
section "JSON"
if "$PY" -c 'import json' >/dev/null 2>&1; then
	find "$PKG/root" -type f -name '*.json' | sort > "$WORK/json.list"
	while IFS= read -r f; do
		[ -n "$f" ] || continue
		if "$PY" -c 'import json,sys; json.load(open(sys.argv[1], encoding="utf-8"))' "$f" >"$WORK/json.err" 2>&1; then
			ok "${f#$ROOT/}"
		else
			bad "${f#$ROOT/}  <- $(tail -1 "$WORK/json.err")"
		fi
	done < "$WORK/json.list"
else
	skip "python json module unavailable"
fi

# --------------------------------------------------------------------- YAML
section "Workflow YAML"
if "$PY" -c 'import yaml' >/dev/null 2>&1; then
	find "$ROOT/.github/workflows" -type f \( -name '*.yml' -o -name '*.yaml' \) | sort > "$WORK/yaml.list"
	while IFS= read -r f; do
		[ -n "$f" ] || continue
		if "$PY" -c 'import yaml,sys; yaml.safe_load(open(sys.argv[1], encoding="utf-8"))' "$f" >"$WORK/yaml.err" 2>&1; then
			ok "${f#$ROOT/}"
		else
			bad "${f#$ROOT/}  <- $(tail -1 "$WORK/yaml.err")"
		fi
	done < "$WORK/yaml.list"
else
	skip "PyYAML unavailable (pip install pyyaml)"
fi

# -------------------------------------------------------------------- ucode
section "ucode syntax (approximated)"
# 括号平衡必须单独查，不能只依赖 node --check：0.2.4 就是从这里漏出去的。
# `update_subscriptions.uc:1583` 多了一个 `)`（删掉「手动（经代理）」分支时
# 开括号少了、结尾的 `)` 没跟着删），设备上 ucode 直接
# `Syntax error: Unexpected token / Expecting ';'`，整个订阅脚本跑不起来。
# node 之所以没报，是因为文件里的 `import {` 是多行的、ucparse 当时只剥单行
# import，残留的 import 让 Node 把整份文件当 ESM —— 于是这个语句级错误
# 从头到尾没被检查。ucbalance.py 用词法级扫描，不看任何解析器的模式。
if "$PY" "$ROOT/tools/tests/ucbalance.py" \
	"$PKG/root/etc/homeproxy/scripts/"*.uc \
	"$PKG/root/usr/share/rpcd/ucode/"* \
	>"$WORK/ucbal.out" 2>"$WORK/ucbal.err"; then
	ok "balanced delimiters in every ucode source"
else
	bad "unbalanced delimiters  <- $(head -1 "$WORK/ucbal.err")"
fi

"$PY" "$ROOT/tools/tests/ucparse.py" "$WORK/uc" \
	"$PKG/root/etc/homeproxy/scripts/homeproxy.uc" \
	"$PKG/root/etc/homeproxy/scripts/update_subscriptions.uc" \
	"$PKG/root/etc/homeproxy/scripts/generate_client.uc" \
	"$PKG/root/etc/homeproxy/scripts/migrate_config.uc" \
	"$PKG/root/etc/homeproxy/scripts/filter_sub.uc" \
	"$PKG/root/usr/share/rpcd/ucode/luci.homeproxy" \
	>"$WORK/uc.raw" 2>"$WORK/uc.err"
uc_rc=$?
# Defensive CR strip: any helper that writes text files on Windows may emit
# CRLF, which would glue a CR onto every filename.
tr -d '\r' < "$WORK/uc.raw" > "$WORK/uc.list" 2>/dev/null || cp "$WORK/uc.raw" "$WORK/uc.list"
if [ "$uc_rc" -ne 0 ]; then
	bad "ucparse.py  <- $(tail -1 "$WORK/uc.err")"
else
	while IFS= read -r f; do
		[ -n "$f" ] || continue
		label=$(basename "$f" .js)
		if "$NODE" --check "$f" >"$WORK/ucn.err" 2>&1; then
			ok "$label"
		else
			bad "$label  <- $(tail -1 "$WORK/ucn.err")"
		fi
	done < "$WORK/uc.list"
fi

# ------------------------------------------------- ucode 方言（JS 惯性的雷）
# ucode 不是 JS：没有 Math/JSON/Object/Array/String/Number 这些包装对象
#（用了报 "left side of . operator is not an object"，rpcd 再折叠成
# Command failed: Unknown error）。这类写法在 JS 里完全合法，ucparse/node
# --check 一定放行，只能在这里剥掉注释与字符串后整篇扫一遍（注释里允许
# 出现这些词作警示文字，所以要先剥再扫）。
#
# 2026-10-26 真机（iStoreOS）实测四条：
#   * **`undefined` 不是关键字**，只是一个普通标识符；在 **.uc 模块**（有
#     import、按闭包编译）里读它直接抛 `access to undeclared variable
#     undefined`。0.2.03 在 packet_encoding 归一函数里写了
#     `value === undefined` 与 `config.packet_encoding === undefined`，异常
#     被 parse_uri 每节点的 try/catch 吞成一行 `Skipping unparsable node
#     entry`，**vless + vmess 整批消失**（hy2/trojan/anytls 不经过该函数，
#     毫发无损）。设备日志实证：`Successfully fetched 14 nodes of total 31`
#     而 vless 计数为 0。
#     ⚠️ `ucode -e` 探针验不出这条：`-e` 在全局作用域跑，读 `undefined`
#     不抛（`o.missing === undefined` 返回 true），会给出**假阴性**。当日
#     就是被这个假阴性误导，把已经正确的修复撤回了一轮。
#   * `var a = 1` => `Syntax error: Unexpected token`（报错位置指向 `var`
#     后面那个标识符）—— 这台设备的 ucode 只认 let/const。后果最彻底：
#     整份文件编译不过、一个节点都更新不了，而静态校验看不出来。
#   * `lc("AB")` => ab、`uc("ab")` => AB —— 这两个**都存在可用**（原记录
#     说「lc 不是全局函数」是错的）。仍然一并禁掉：项目里没人需要它们。
#   * `"xudp" in ["xudp","XUDP"]` => true —— `in` 对数组是**值匹配**，不是
#     JS 的键匹配，白名单可以放心写（generate_client.uc 的
#     `routing_mode in [...]` 一直有效）。
section "ucode dialect (no JS habits, no var)"
if "$PY" - "$PKG" <<'PYUC' 2>"$WORK/ucdialect.err"; then
import re, sys
from pathlib import Path
root = Path(sys.argv[1]) / 'root'
BAD = re.compile(r'\b(lc|uc|var|undefined|Math|JSON|Object|Array|String|Number)\b')
hits = []
for f in sorted(root.rglob('*.uc')) + sorted((root / 'usr/share/rpcd/ucode').glob('*')):
    if not f.is_file():
        continue
    src = f.read_text(encoding='utf-8', errors='replace')
    out = []
    i, n, in_blk, in_line, q = 0, len(src), False, False, None
    while i < n:
        c = src[i]
        nxt = src[i+1] if i + 1 < n else ''
        if q:
            if c == '\\': i += 2; continue
            if c == q: q = None
            i += 1; continue
        if in_blk:
            if c == '*' and nxt == '/': in_blk = False; i += 2; continue
            i += 1; continue
        if in_line:
            if c == '\n': in_line = False; out.append(c)
            i += 1; continue
        if c == '/' and nxt == '*': in_blk = True; i += 2; continue
        if c == '/' and nxt == '/': in_line = True; i += 2; continue
        if c in ('\'', '"', '`'): q = c; i += 1; continue
        out.append(c); i += 1
    code = ''.join(out)
    for ln, line in enumerate(code.split('\n'), 1):
        if BAD.search(line):
            hits.append('%s (code line %s): %s' % (f.name, ln, line.strip()[:70]))
if hits:
    print('\n'.join(hits[:10]), file=sys.stderr)
    sys.exit(1)
PYUC
	ok "ucode files contain no JS-only globals (lc/uc/var/undefined/Math/JSON/…)"
else
	bad "ucode uses JS habits that throw on device ($(head -1 "$WORK/ucdialect.err" | cut -c1-80))"
fi

# ------------------------------------------------------- rpcd regex portability
# rpcd 里的 match()/replace() 走 C 的 regcomp/regexec，不是 JS 引擎。
# 踩过的坑：/^([0-9]+)(\.([0-9]+))?$/ 直接抛
#   Repetition not preceded by valid expression
# 整条 DNS 延迟测试因此全失败，界面上还只剩一串英文。这里守住三类写法。
section "rpcd regex portability"
HP_UC="$PKG/root/usr/share/rpcd/ucode/luci.homeproxy"

# 只看代码行：注释里会引用这些坏写法作为反例，不能算命中。
regex_hits() {
	grep -nE "$1" "$HP_UC" 2>/dev/null \
		| grep -vE '^[0-9]+:[[:space:]]*(\*|//|#)' \
		|| true
}

hits=$(regex_hits '(match|replace)\(.*\)\?')
if [ -n "$hits" ]; then
	bad "optional group (?...) in match()/replace(): $(printf '%s' "$hits" | head -1)"
else
	ok "no optional-group regex in match()/replace()"
fi

hits=$(regex_hits '(match|replace)\(.*\(\?:')
if [ -n "$hits" ]; then
	bad "non-capturing group (?:...) in match()/replace(): $(printf '%s' "$hits" | head -1)"
else
	ok "no non-capturing group in match()/replace()"
fi

hits=$(regex_hits '(match|replace)\(.*\\[sdwSDW]')
if [ -n "$hits" ]; then
	bad "PCRE-only escape in match()/replace(): $(printf '%s' "$hits" | head -1)"
else
	ok "no PCRE-only escapes in match()/replace()"
fi

# ------------------------------------------------ connection check parity
# 「服务状态 → 连接检查」必须与 passwall 同口径，否则同一个网络下两边的
# 数字没法比（曾出现 homeproxy 明显偏低）：
#   1. 端点用 favicon.ico / generate_204，不用站点首页
#      —— www.aliyun.com 的 HEAD 会被 WAF 直接回 403；
#   2. curl 不带 -L
#      —— 跟随重定向后 time_pretransfer / time_starttransfer 变成整条
#         重定向链的累计值，算出的「请求延迟」不是同一个量；
#   3. 指标仍是 (time_starttransfer - time_pretransfer) * 1000。
section "connection check parity (passwall)"

if grep -q -- '-skL' "$HP_UC"; then
	bad "connection_check follows redirects (curl -L); Passwall does not"
else
	ok "connection_check does not follow redirects (matches Passwall)"
fi

for probe in 'www.aliyun.com/favicon.ico' \
             'www.google.com/generate_204' \
             'github.com/favicon.ico' \
             'www.youtube.com/generate_204'; do
	if grep -q "$probe" "$HP_UC"; then
		ok "probe endpoint $probe"
	else
		bad "probe endpoint missing or changed: $probe"
	fi
done

if grep -q 'time_pretransfer' "$HP_UC" && grep -q 'time_starttransfer' "$HP_UC"; then
	ok "connection_check uses pretransfer/starttransfer metric"
else
	bad "connection_check metric changed (time_pretransfer/time_starttransfer)"
fi

if grep -q "'/usr/sbin/curl'" "$HP_UC"; then
	ok "curl lookup includes /usr/sbin/curl"
else
	bad "curl lookup misses /usr/sbin/curl (iStoreOS)"
fi

# ------------------------------------------- urltest probe URL default
# urltest 的探测地址决定「哪些节点算可用」。旧默认是
# https://www.gstatic.com/generate_204，而 www.gstatic.com 恰好在本项目的
# china_list（直连域名表）里，且实测有节点能通 google.com/generate_204 却
# 对 gstatic 失败/超时 —— 这些节点在面板上就一直显示「不通」，用户以为
# 节点坏了（0.2.9 现场）。2026-12-06 二次定稿：默认改成 cp.cloudflare.com 的
# generate_204（google 国内直连不稳，会把可用节点判成超时），并让生成器在
# 段里没有 urltest_url 时也显式写这一条，避免内核默认值与 UI 默认值分岔。
section "urltest probe URL default"

CLIENT_JS="$PKG/htdocs/luci-static/resources/view/homeproxy/client.js"
GEN_UC="$PKG/root/etc/homeproxy/scripts/generate_client.uc"

if grep -q "so.default = 'https://cp.cloudflare.com/generate_204'" "$CLIENT_JS" \
   && grep -q "so.placeholder = 'https://cp.cloudflare.com/generate_204'" "$CLIENT_JS"; then
	ok "the Test URL field defaults to cp.cloudflare.com/generate_204"
else
	bad "the Test URL field does not default to the stable cloudflare probe URL"
fi

if grep -q "length(cfg.urltest_url ?? '') ? cfg.urltest_url : 'https://cp.cloudflare.com/generate_204'" "$GEN_UC"; then
	ok "generate_client falls back to the same URL when a group has no urltest_url"
else
	bad "a group without urltest_url silently inherits the core default, so the two defaults can drift apart"
fi

if grep -q 'https://www.gstatic.com/generate_204' "$CLIENT_JS" "$GEN_UC"; then
	bad "gstatic is back as the urltest URL (it is in china_list and misjudges nodes)"
else
	ok "no gstatic URL left in the urltest defaults"
fi

# score_nodes.uc 必须复用第一个显式配置的 routing_node.urltest_url，缺省才回退
# cloudflare；否则用户自定义后，评分器与内核健康检查仍是两套口径。
SCORE_UC="$PKG/root/etc/homeproxy/scripts/score_nodes.uc"
if grep -q "PROBE_URL_DEFAULT = 'https://cp.cloudflare.com/generate_204'" "$SCORE_UC" \
   && grep -q "uci.foreach('homeproxy', 'routing_node'" "$SCORE_UC" \
   && grep -q 'return url ?? PROBE_URL_DEFAULT;' "$SCORE_UC" \
   && grep -q 'uri_escape(score_probe_url())' "$SCORE_UC" \
   && grep -q 'enc, tm, probe_url_enc' "$SCORE_UC"; then
	ok "score_nodes reuses routing_node.urltest_url with the same cloudflare fallback"
else
	bad "score_nodes probe URL ignores urltest_url or drifted from the shared default"
fi

# 全量探测：budget 必须 = n（全量），不能再用 2*sqrt(n)+6 只测子集，否则面板
# 大量节点沿用旧样本、看起来像「超时/失败」。
if grep -q 'let budget = n;' "$SCORE_UC" \
   && ! grep -q 'int(sqrt(n)) \* 2 + 6' "$SCORE_UC"; then
	ok "score_nodes probes every member each round (full budget, no stale-sample gaps)"
else
	bad "score_nodes still probes only a subset: most nodes keep stale samples and look dead"
fi

# quick 故障切换：先测本组排行前三候选（跳过当前节点），健康才切；三人都异常才全量。
if grep -q 'const QUICK_FALLBACK_RANKS = 3;' "$SCORE_UC" \
   && grep -q 'function quick_group_rank' "$SCORE_UC" \
   && grep -q 'function quick_apply_fallbacks' "$SCORE_UC" \
   && grep -q 'batch_probe_map(probe_nodes, QUICK_PROBE_TIMEOUT_MS)' "$SCORE_UC" \
   && grep -q 'name === incumbent' "$SCORE_UC" \
   && grep -q 'if (fallback.unresolved > 0)' "$SCORE_UC" \
   && grep -q 'state.quick_cd\[tag\] = 0;' "$SCORE_UC"; then
	ok "quick failover probes ranked top-3 candidates and only falls back to a full score when all fail"
else
	bad "quick failover still jumps straight to a full score or switches to an unverified candidate"
fi

# 快速候选与完整评分必须共用 member_rank_score 的原始成本分；快速排行不能
# 再经过展示层 90 分制、速度取整和质量分截断，否则两套顺序可能相反。
if grep -q 'function member_rank_score' "$SCORE_UC" \
   && grep -q 'rank: member_rank_score(st, speeds\[name\] ?? null, speed_ref, has_speed, now_ts)' "$SCORE_UC" \
   && grep -q 'quick_group_rank(proxies, score_groups, tag, state, active, now_ts)' "$SCORE_UC" \
   && grep -q 'return a.rank - b.rank;' "$SCORE_UC" \
   && ! grep -q 'let base = int(q \* 0.9 + 0.5);' "$SCORE_UC"; then
	ok "quick candidates and full scoring share the same raw rank score"
else
	bad "quick candidate ranking still uses the rounded/clamped display score"
fi

# 改默认值只对「新建的段」生效 —— 老配置升级后仍是 gstatic/180，等于修复
# 根本没送到用户手上。迁移脚本必须在安装/升级时把**仍然是旧默认值**的段搬过来，
# 而用户自己填过的地址/间隔一律不动（按值匹配，不按段名猜）。
MIG_UC="$PKG/root/etc/homeproxy/scripts/migrate_config.uc"
if grep -q "old_urltest_url = 'https://www.gstatic.com/generate_204'" "$MIG_UC" \
   && grep -q "cfg.urltest_interval === '180'" "$MIG_UC" \
   && grep -q "uci.get(uciconfig, ucimain, 'main_urltest_interval')\|main_urltest_interval', 'main_udp_urltest_interval'" "$MIG_UC"; then
	ok "upgrade migrates the old gstatic/180 defaults, and only those"
else
	bad "existing configs keep the gstatic URL and 180 s interval after upgrade"
fi

# 探测间隔 180 → 300 秒：面板一次测速就对 48 个节点做完整 TLS+HTTP，7 个分组
# 每 180 秒再各来一轮（92 个成员），两批叠在一起会互相挤占、把延迟抬上去。
# 三处 interval 都要是 300：主出站 TCP / 主出站 UDP / 每个路由分组。
if [ "$(grep -c "= '300'" "$CLIENT_JS")" -ge 3 ] \
   && ! grep -q "= '180'" "$CLIENT_JS"; then
	ok "every Test interval default is 300 s (main TCP, main UDP, per-group)"
else
	bad "a Test interval still defaults to 180 s: probe bursts will overlap the panel's own test"
fi

# ------------------------------------------------- pinSHA256 证书指纹
# 链接里的 `pinSHA256` 是**证书**指纹，机场用它正因为自己发的是旧式 CN 证书；
# Go 1.15+ 直接拒绝这种证书（x509: certificate relies on legacy Common Name
# field），而 sing-box 只有 `certificate_public_key_sha256`（**公钥**指纹），
# 两者数值不同、无法映射。不处理 → 这类节点在 homeproxy 上永远连不上
# （0.2.9 现场：[YU] 香港专线01/02 全部失败，mihomo 验指纹所以正常）。
section "hy2 pinSHA256 maps to insecure, with a log line"

SUB_UC="$PKG/root/etc/homeproxy/scripts/update_subscriptions.uc"
if grep -q 'function tls_insecure_param' "$SUB_UC" \
   && grep -q 'params?.pinSHA256' "$SUB_UC" \
   && [ "$(grep -c 'tls_insecure: tls_insecure_param(params),' "$SUB_UC")" -ge 6 ]; then
	ok "every URI branch routes tls_insecure through tls_insecure_param()"
else
	bad "a URI branch still reads params.insecure directly: pinSHA256 nodes stay unreachable"
fi

if grep -q '个节点带 pinSHA256' "$SUB_UC"; then
	ok "nodes that had to skip certificate verification are named in the log"
else
	bad "certificate verification is disabled silently: no way to audit the downgrade"
fi

# mihomo 的裸 `fingerprint` 是 uTLS 指纹，不能当证书引脚用。
if grep -q "proxy.fingerprint" "$SUB_UC" \
   && ! grep -q "!isEmpty(proxy.fingerprint)" "$SUB_UC"; then
	ok "mihomo fingerprint (uTLS) is not mistaken for a certificate pin"
else
	bad "mihomo fingerprint is treated as a certificate pin: normal nodes get marked insecure"
fi

# ------------------------------------------ dns test ICMP fallback contract
# 端口探测失败后会回退 ICMP。这时必须把「为什么失败」一起带回前端：
# 只回 { result:true, kind:'ping' } 的话，界面就是一个绿色毫秒数 +
# tooltip 里的 ICMP 字样，和「该协议握手正常」在视觉上完全一样 ——
# 0.1.21 现场三个 DoH 全部回退 ICMP 却没人察觉，就是这么发生的。
section "dns test ICMP fallback is labelled"

if grep -q 'probe_failed' "$HP_UC"; then
	ok "rpcd marks the ICMP fallback with probe_failed"
else
	bad "rpcd drops the reason when falling back to ICMP (probe_failed missing)"
fi

if grep -q 'error: probe_error' "$HP_UC"; then
	ok "rpcd returns the humanized probe error on ICMP fallback"
else
	bad "ICMP fallback does not return a humanized error"
fi

if grep -q 'hp-lat-warn' "$PKG/htdocs/luci-static/resources/view/homeproxy/client.js" \
   && grep -q 'hp-lat-warn' "$PKG/htdocs/luci-static/resources/homeproxy.js"; then
	ok "client renders (and styles) a marker for the ICMP fallback"
else
	bad "client does not distinguish an ICMP fallback from a real handshake result"
fi

# ------------------------------------------- core timezone (Go vs POSIX)
# sing-box is Go: it only understands a TZif path or an IANA name. OpenWrt's
# /etc/TZ holds a POSIX rule ("CST-8"), which Go silently rejects, so the core
# logged in UTC — eight hours behind every other source and, because the merged
# timeline sorts on the stamp text, in the wrong order too. init.d must hand it
# a zone Go can read and record the outcome for the log view.
section "core timezone (Go needs TZif, not POSIX)"

INITD="$PKG/root/etc/init.d/homeproxy"

if grep -q 'tz_setup_core' "$INITD" && ! grep -q 'TZ"=$tz_value' "$INITD"; then
	ok "init.d resolves a zone Go can actually use"
else
	bad "init.d still passes a POSIX TZ string (Go ignores it => core logs in UTC)"
fi

# procd keeps one "env" object per instance: a second procd_set_param env call
# would silently drop the first one's variables (TZ or QUIC_GO_DISABLE_GSO).
if [ "$(grep -c '^[[:space:]]*procd_set_param env' "$INITD")" = 2 ] \
   && ! grep -qF '&& procd_set_param env' "$INITD"; then
	ok "TZ and QUIC_GO_DISABLE_GSO share a single env call"
else
	bad "TZ / QUIC_GO_DISABLE_GSO are passed in two env calls (procd keeps only the last)"
fi

TZDIR="$WORK/tz"
mkdir -p "$TZDIR"
sed -n '/^tz_local_offset()/,/^}/p;/^tz_be32()/,/^}/p;/^tz_write_fixed()/,/^}/p;/^tz_is_tzif()/,/^}/p' "$INITD" > "$TZDIR/fn.sh"

tz_wrote=0
sh -c ". '$TZDIR/fn.sh'; tz_write_fixed '$TZDIR/zone' 28800" 2>/dev/null && tz_wrote=1
if [ "$tz_wrote" = 1 ] && [ "$(wc -c < "$TZDIR/zone" 2>/dev/null)" = 54 ] \
   && [ "$(head -c 4 "$TZDIR/zone" 2>/dev/null)" = TZif ]; then
	ok "fixed-offset TZif is generated (54 bytes, valid magic)"
else
	bad "fixed-offset TZif generation failed (printf escapes not expanded?)"
fi

# The bytes have to be a real TZif, not just the right length: feed them back
# into an independent parser and compare the offset.
tz_off="$("$PY" - "$TZDIR/zone" <<'PY_TZ'
import datetime, sys, zoneinfo
with open(sys.argv[1], 'rb') as handle:
    zone = zoneinfo.ZoneInfo.from_file(handle, key='core')
ref = datetime.datetime(2026, 7, 1, 12, 0, tzinfo=datetime.timezone.utc)
print(int(zone.utcoffset(ref).total_seconds()))
PY_TZ
)" 2>/dev/null
# Windows python writes CRLF even to a pipe; command substitution only strips
# the LF, so the offset would arrive as "28800\r" and never compare equal.
tz_off=$(printf '%s' "$tz_off" | tr -d '\r')
case "$tz_off" in
	28800) ok "generated TZif parses back as +08:00" ;;
	'')    skip "cannot validate TZif (python zoneinfo unavailable)" ;;
	*)     bad "generated TZif parses back as '$tz_off' (expected 28800)" ;;
esac

# /etc/localtime is normally a symlink into /tmp. On raw OpenWrt images without
# tzdata it is left dangling, and on some vendor images it is a zero-byte
# placeholder. Either way "-f" alone is not enough: Go would reject the file,
# fall back to UTC, and the marker would still say "local" — the 8-hour bug
# coming back with no warning at all.
tz_chk() { sh -c ". '$TZDIR/fn.sh'; tz_is_tzif '$1' && echo yes || echo no" 2>/dev/null; }
if [ "$(tz_chk "$TZDIR/zone")" = yes ]; then
	ok "TZif check accepts the generated zone"
else
	bad "TZif check rejects the zone file it just generated"
fi
printf 'CST-8' > "$TZDIR/posix"
: > "$TZDIR/empty"
if [ "$(tz_chk "$TZDIR/posix")" = no ] && [ "$(tz_chk "$TZDIR/empty")" = no ] \
   && [ "$(tz_chk "$TZDIR/missing")" = no ]; then
	ok "TZif check rejects POSIX-string / empty / missing zone paths"
else
	bad "a bogus /etc/localtime would be accepted (core silently goes back to UTC)"
fi

# A bare IANA name is NOT a safe fallback: this core carries no time/tzdata, so
# Go would land on UTC while the marker says "local" and the log view stops
# shifting. Only the ":<path>" form may be exported.
if grep -qF 'CORE_TZ="$zn"' "$INITD"; then
	bad "init.d falls back to a bare IANA name (marker would lie: local vs real UTC)"
else
	ok "no bare IANA-name fallback (marker always matches the core's clock)"
fi

# /etc/localtime 是 → /tmp/localtime 的符号链接时，jail 里的 /tmp 是另一份
# tmpfs：只挂链接本身等于挂了一条断链，Go 打不开就静默回 UTC，而标记仍写
# local。链接目标必须一起挂进去。
if grep -q 'readlink -f /etc/localtime' "$INITD" \
   && [ "$(grep -c 'LOCALTIME_TARGET' "$INITD")" -ge 3 ]; then
	ok "the /etc/localtime symlink target is mounted into the jail too"
else
	bad "jail mounts only the /etc/localtime symlink (its target is invisible => UTC)"
fi

LOG_JS="$PKG/htdocs/luci-static/resources/view/homeproxy/log.js"
# 0.1.28 把读文件 / 切记录 / 合并 / 渲染搬进了共用模块：运行日志、插件日志、
# 内核日志三个面板各传一份来源清单，解析和渲染只有这一份实现。
LOGVIEW="$PKG/htdocs/luci-static/resources/homeproxy/logview.js"
# LuCI 的 L.require() 用 Class.isSubclass() 校验工厂的返回值：必须是
# baseclass.extend() 出来的构造器，普通对象在新版 LuCI 上直接抛
# `TypeError: "<name>" factory yields invalid constructor`，日志页整页打不开
# （0.1.28 就是这么挂的）。
# 导出必须走 HP_CLASS（注入的 baseclass，取不到时退回 L.Class）：包里的 JS
# 是压缩过的单行，`'require baseclass';` 这条字符串指令不一定还留在源码里，
# 所以不能只认 baseclass 一条路。typeof 守卫也不能省——没被注入时直接引用
# 未声明的 baseclass 会抛 ReferenceError。
if grep -q '^return HP_CLASS.extend({$' "$LOGVIEW" \
   && grep -q "typeof baseclass !== 'undefined'" "$LOGVIEW" \
   && grep -q 'L.Class' "$LOGVIEW"; then
	ok "logview.js exports a LuCI class (require() rejects a plain object)"
else
	bad "logview.js returns a plain object: newer LuCI refuses it, the log page never opens"
fi

if grep -q 'core_tz' "$LOGVIEW" && grep -q 'shiftTs' "$LOGVIEW" \
   && grep -q 'core: true' "$LOG_JS"; then
	ok "log view puts the core's stamps on the local clock"
else
	bad "log view would keep two clocks (core_tz marker not consumed)"
fi

# 标记文件与六个日志都靠 fs.read_direct 读，而它走 /cgi-bin/cgi-download ——
# 和 ubus 的 file.read **同一套 ACL**。名单里漏一个就是 403，前端
# `.catch(() => 0)` 会把它当成「老版本没有标记」：偏移 0 → 内核日志停在 UTC，
# 比其它五个源整整差 8 小时，界面上却一句提示都没有（而且测试里的 fs 是桩，
# 永远读得到，只有 ACL 这一层是桩测不到的）。core_tz 就是这么漏的。
ACL_JSON="$PKG/root/usr/share/rpcd/acl.d/luci-app-homeproxy.json"
acl_missing=""
for acl_f in $(sed -n "s/.*{ file: '\([^']*\)'.*/\1/p" "$LOG_JS"); do
	grep -q "\"/var/run/homeproxy/$acl_f.log\"" "$ACL_JSON" || acl_missing="$acl_missing $acl_f.log"
done
grep -q '"/var/run/homeproxy/core_tz"' "$ACL_JSON" || acl_missing="$acl_missing core_tz"
if [ -z "$acl_missing" ]; then
	ok "ACL grants read on every file the log view opens (six logs + core_tz)"
else
	bad "ACL does not grant read on:$acl_missing (403 → blank box / core clock 8h off)"
fi

# fs.read_direct 走 /cgi-bin/cgi-download，而 cgi-io 的下载小应用有**两道**
# 授权：先查会话有没有 scope=cgi-io / object=download / function=read 的授权
# （缺了回 403 "Download permission denied"），**之后**才轮到上面那份 file
# 名单（缺路径回的是另一句 "Access to path denied by ACL"）。只配文件路径、
# 不配 cgi-io:download 时六个日志全部 403——0.1.28 现场正是这句报错；之前
# 一直没被发现是因为更早的 bug（页面根本打不开）把它盖住了。上游的惯例
# 是各 app 在自己的 ACL 里声明（luci-mod-status 就带 "cgi-io": [ "exec" ]）。
if "$PY" - "$ACL_JSON" <<'PYACL' 2>/dev/null; then
import json, sys
acl = json.load(open(sys.argv[1], encoding='utf-8'))['luci-app-homeproxy']
assert acl['read'].get('cgi-io') == ['download'], 'read.cgi-io != [download]'
PYACL
	ok "ACL grants cgi-io download (fs.read_direct needs it BEFORE the file list)"
else
	bad "ACL lacks cgi-io:download — every read_direct 403s with 'Download permission denied'"
fi

# ------------------------------------------------ unified log view (levels)
# All four levels share ONE poll registration, so the 5 s cadence cannot vary
# by level. Two things around it are easy to break: the level has to reach
# the client config section, and a rebuild of the scroller must not throw the
# reader back to line 1.
section "unified log view (levels + refresh)"

lv="$(sed -n '/const level_choices = {/,/};/p' "$LOG_JS" \
	| sed -n 's/^[[:space:]]*\([a-z]*\)[[:space:]]*:.*/\1/p' | sort | tr '\n' ' ')"
if [ "$lv" = "debug error info warn " ]; then
	ok "level choices are exactly debug/info/warn/error"
else
	bad "level choices are '$lv' (sing-box accepts debug/info/warn/error)"
fi

# 两个日志面板（插件日志 / 内核日志）各注册自己的轮询，间隔都来自日志设置。
# 间隔写死在前端就等于「设置页改了没反应」。
if [ "$(grep -c "key: 'log-" "$LOG_JS")" = 2 ] \
   && grep -q 'callSettings' "$LOGVIEW" \
   && ! grep -qE "pollAdd\('log-[a-z-]*', refresh, *[0-9]" "$LOG_JS"; then
	ok "each log panel registers one poll, interval comes from 日志设置"
else
	bad "log refresh interval is hardcoded (or a panel registers twice)"
fi

if grep -q "uci.set('homeproxy', 'config', 'log_level'" "$LOG_JS" \
   && ! grep -q "uci.set('homeproxy', 'server', 'log_level'" "$LOG_JS"; then
	ok "level change commits to the client section only"
else
	bad "level change misses the client section or still writes the removed server section"
fi

# 「内核日志级别：」要 save + apply，就得拿到 form.Map。LuCI 调 `o.render()`
# 时**不保证**把 map 带在参数里（jsdom 里 ctx 干脆是 undefined），而面板自己
# 也拿不到 view 实例 —— 只写 `ctx.map.save()` 会在真改级别时抛
# `Cannot read properties of undefined (reading 'save')`。所以由 renderTabs
# 从 `L.bind(renderTabs, this)` 绑进来的 view 上取，再显式传给面板。
if grep -q 'const map = (ctx && ctx.map) ? ctx.map : (this && this.map)' "$LOG_JS" \
   && grep -q 'build(ctx, retune, map)' "$LOG_JS" \
   && grep -q 'function renderCorePanel(ctx, onSaved, map)' "$LOG_JS"; then
	ok "the core level switch can reach form.Map (renderTabs passes it down)"
else
	bad "the core level switch relies on ctx.map alone (undefined => save throws)"
fi

if grep -q 'function scrollState' "$LOGVIEW" && grep -q 'restoreScroll(scroll)' "$LOGVIEW"; then
	ok "reader keeps their scroll position across a rebuild"
else
	bad "every rebuild jumps back to the oldest line (new lines are at the bottom)"
fi

if grep -q 'refresh(true)' "$LOG_JS"; then
	ok "level switch re-filters even with auto refresh paused"
else
	bad "level switch is ignored while auto refresh is off"
fi

# The dropdown only offers four levels, but uci can carry anything (hand-edit,
# restored backup). sing-box rejects an unknown "log.level" at check time and
# then the whole service refuses to start — so the generator whitelists it.
for gen in generate_client.uc; do
	path="$PKG/root/etc/homeproxy/scripts/$gen"
	if grep -q "log_level_uci == 'debug'" "$path" \
	   && grep -q "log_level_uci == 'error'" "$path" \
	   && grep -q "? log_level_uci : 'warn'" "$path"; then
		ok "$gen whitelists log level before it reaches sing-box"
	else
		bad "$gen passes log_level verbatim (a stray value stops the core from starting)"
	fi
done

# 内核日志级别的默认值有**五处**来源，必须一致，否则会出现「页面显示警告、内核其实
# 按 info 写」或反之：两个生成器（uci 为空时的 || 值）、迁移脚本（空值时的默认值 +
# 旧默认 info 的一次性改写）、logview.js（下拉的兜底）、**包内模板
# root/etc/config/homeproxy**（首装时 uci-defaults 直接把它拷进 /etc/config）。
# info 级别把**每条连接**都写进 /var/run（tmpfs）里的内核日志，实测 30 秒 122 行、
# 约 350 KB/天，小内存设备会被吃掉可观 RAM，所以默认 warn。
#
# 模板这一条是 2026-10-31 补上的：e23fc05 只改了另外四处，模板两处仍是 info，
# 而首装时模板先落地、让 migrate_config 的 isEmpty 判定不成立 —— 结果新装设备
# 照样按 info 跑，页面显示「信息」（用户现场反馈）。断言缺一条就等于漏改一处。
lvl_bad=''
grep -q "log_level') || 'warn'" "$PKG/root/etc/homeproxy/scripts/generate_client.uc" || lvl_bad="$lvl_bad client-default"
grep -q ": 'warn'" "$PKG/htdocs/luci-static/resources/homeproxy/logview.js" || lvl_bad="$lvl_bad ui-clamp"
# 迁移脚本里 'warn' 一共出现 2 次：isEmpty 分支 ×1 + 旧默认 info 的一次性改写 ×1。
[ "$(grep -c "'log_level', 'warn'" "$PKG/root/etc/homeproxy/scripts/migrate_config.uc")" = "2" ] || lvl_bad="$lvl_bad migrate-default"
# 一次性迁移必须带留痕字段，否则每次升级都会把用户自己选的 info 改回去。
grep -q "log_level_seeded" "$PKG/root/etc/homeproxy/scripts/migrate_config.uc" || lvl_bad="$lvl_bad migrate-no-seed-flag"
if [ -z "$lvl_bad" ]; then
	ok "the core log level defaults to warn in every source (info writes every connection to tmpfs)"
else
	bad "the core log level default disagrees across sources:$lvl_bad (the page and the core would not match)"
fi

# 包内模板单独一条：它是首装时**最先**落地的来源，uci-defaults 把模板拷进
# /etc/config 之后 migrate_config 的 isEmpty 就不成立了 —— 模板写了 info，后面
# 所有 warn 默认值全部失效（2026-10-31 用户现场反馈，e23fc05 漏改的就是这里）。
# 模板必须在 warn，且一处 info 都不许留。
tpl_bad=''
[ "$(grep -c "option log_level 'warn'" "$PKG/root/etc/config/homeproxy")" = "1" ] || tpl_bad="warn-count"
if grep -q "option log_level 'info'" "$PKG/root/etc/config/homeproxy"; then
	tpl_bad="$tpl_bad leftover-info"
fi
if [ -z "$tpl_bad" ]; then
	ok "the packaged config template defaults log_level to warn too (it wins over migrate_config on first install)"
else
	bad "the packaged config template still carries the old log level:$tpl_bad (a fresh install would run at info)"
fi

# A source that simply has no file yet (service never started, panel never
# updated) is the normal state of half the sources. It used to add one
# "Log file does not exist." row per missing file — indistinguishable from a
# real log line and useless because it never named the file. Now: absent is
# silent, a genuine read failure names the file.
if grep -q "missing ? null" "$LOGVIEW" && grep -q "src.file + '.log'" "$LOGVIEW"; then
	ok "missing log files are silent; real read errors name the file"
else
	bad "missing log files still render as rows (or errors are unnamed)"
fi

# "Clean log" walks the frontend's log_sources, but the rpcd call has its own
# whitelist. When a source is added to the view and not to the whitelist the
# call rejects with 'illegal type' and L.resolveDefault() hides it — the
# button looks fine while one file is never cleared. Keep the two lists equal.
UCODE="$PKG/root/usr/share/rpcd/ucode/luci.homeproxy"
log_srcs="$(sed -n "s/^[[:space:]]*{ file: '\([^']*\)'.*/\1/p" "$LOG_JS" \
	| sort | tr '\n' ' ')"
clean_wl="$(sed -n "/log_clean: {/,/return { result: true }/p" "$UCODE" \
	| sed -n "s/.*in \[\(.*\)\].*/\1/p" | tr -d "'" | tr ',' '\n' \
	| sed 's/^[[:space:]]*//; s/[[:space:]]*$//' | grep -v '^$' | sort | tr '\n' ' ')"
if [ -n "$log_srcs" ] && [ "$log_srcs" = "$clean_wl" ]; then
	ok "log_clean whitelist matches the merged log sources"
else
	bad "log_clean whitelist '$clean_wl' != log sources '$log_srcs' (Clean log no-ops on one)"
fi

# 0.1.28：显示不再按条数截断。以前是「最多 1000 行 + 一句红字」——文件里
# 明明有更早的记录、界面上却看不到，而且「能看多少」和「文件能长多大」是两个
# 互不相干的数字。现在只有一个上限：日志文件本身的大小（日志设置里可改）。
if ! grep -q 'LOG_MAX_LINES' "$LOGVIEW" && ! grep -q 'flat.splice' "$LOGVIEW" \
   && ! grep -q 'only the last %s lines' "$LOGVIEW"; then
	ok "the log box shows every line in the file (no line-count cap)"
else
	bad "the log box still truncates by line count (size limit should be the only cap)"
fi

# Download logs are event logs: a handful of lines per run, never big enough
# for the size-based rotation of the main logs, so entries from weeks ago sat
# in the file and showed up below today's lines — which reads as "the date is
# wrong". They now rotate on their own (smaller) budget.
CL_LOG="$PKG/root/etc/homeproxy/scripts/clean_log.sh"
if grep -q "core_download.log" "$CL_LOG" \
   && grep -q "panel_download.log" "$CL_LOG" \
   && grep -q "ruleset_download.log" "$CL_LOG"; then
	ok "download logs are rotated as well (no month-old lines in today's view)"
else
	bad "download logs never rotate (old downloads linger in /var/run)"
fi

# ── 日志页：四个选项卡 + 日志设置（0.1.28）──────────────────────────────────
# 需求：页面本身是「运行日志」，页面里再挂三个二级选项卡（日志设置 /
#   插件日志 / 内核日志），排成一行灰色按钮，点中的那个高亮（参考用户给的结构图）；
#   日志设置能改刷新时间与日志文件大小上限（数字 1–999 + 单位 KB / MB）；
#   显示不再限制条数，改为限制文件大小；
#   插件日志 / 内核日志不分级别、全部显示。
section "log tabs + log settings (0.1.28)"

RPCD="$PKG/root/usr/share/rpcd/ucode/luci.homeproxy"
MENU="$PKG/root/usr/share/luci/menu.d/luci-app-homeproxy.json"

# 侧栏/顶部页签里只剩「运行日志」一项：LuCI 的菜单只有两级，挂第三级侧栏
# 根本不渲染，所以三个二级选项卡画在页面里。0.1.28 初版做成了三个平级菜单项，
# 用户看到的正是这个问题（三个选项卡跟运行日志并排，而不是在它下面）。
if ! grep -q 'homeproxy/log_settings\|homeproxy/log_plugin\|homeproxy/log_core' "$MENU"; then
	ok "sidebar has one log entry: the other three are tabs, not menu items"
else
	bad "the three tabs are separate menu entries (they must live under 运行日志)"
fi

for f in log_settings log_plugin log_core; do
	if [ -e "$PKG/htdocs/luci-static/resources/view/homeproxy/$f.js" ]; then
		bad "view $f.js still exists (the four tabs live in log.js)"
	fi
done
ok "the three old log views are gone (one page, three sub-tabs)"

tabs="$(sed -n '/^const TABS = \[/,/^\];/p' "$LOG_JS" \
	| sed -n "s/.*id: '\([a-z]*\)'.*/\1/p" | tr '\n' ' ')"
if [ "$tabs" = "settings plugin core " ]; then
	ok "panel order is 日志设置 → 插件日志 → 内核日志"
else
	bad "panel order is '$tabs' (0.1.28 末版：三个二级选项卡，没有 runtime 面板)"
fi

# 这一排就是这一页的全部内容：页面本身（顶部那个「运行日志」页签）**没有**
# 自己的面板。0.1.28 末版把「六个文件合并 + 两个下拉」那一屏去掉了 —— 它和
# 下面三屏重复，而把默认面板改成插件日志之后它就没有任何入口了。
# 判据：不能有 base: true / SUB_TABS（那是「运行日志 = 页面本身」的旧写法），
# 而且要显式声明 DEFAULT_TAB 并默认激活它。
if ! grep -q 'base: true' "$LOG_JS" && ! grep -q 'SUB_TABS' "$LOG_JS" \
   && [ "$(grep -c 'TABS\.forEach' "$LOG_JS")" = 1 ] \
   && grep -q "DEFAULT_TAB = 'plugin'" "$LOG_JS" \
   && grep -q 'activate(DEFAULT_TAB)' "$LOG_JS"; then
	ok "the strip holds the three sub-tabs and opens on 插件日志"
else
	bad "the log page does not open on 插件日志 (or 运行日志 still has its own panel)"
fi

# 两个日志面板都是 lazy：只有当前显示的那个轮询。否则每点过一个选项卡就多
# 一个定时器，六个日志文件每轮被读两遍 —— /var/run 是内存盘。
if [ "$(grep -c 'lazy: true' "$LOG_JS")" = 2 ] \
   && grep -q 'typeof prev.page.stop' "$LOG_JS"; then
	ok "only the visible tab polls (hidden panels are stopped)"
else
	bad "every panel keeps polling after its tab is left (wasted reads on tmpfs)"
fi

# 两个日志面板都**不许有任何过滤器**（0.1.28 末版：插件日志的「显示：」下拉
# 也删了）。一旦哪个面板开始过滤，「文件里有、界面上没有」就又出现了。
PLUGIN_FN="$(sed -n '/^function renderPluginPanel/,/^}/p' "$LOG_JS")"
CORE_FN="$(sed -n '/^function renderCorePanel/,/^}/p' "$LOG_JS")"
case "$PLUGIN_FN$CORE_FN" in
	*filter:*|*log_view*|*hp_log_view*) bad "a log panel filters by view or level (rows would disappear)" ;;
	*) ok "both log panels pass no filter: every level is shown" ;;
esac

# 用户要求：插件日志 / 内核日志 框底下那行「每 N 秒刷新。· 先点击日志区域…」
# 不要。两个面板都得显式传 hint: false；运行日志页不传（保持有提示）。
if [ "$(printf '%s' "$PLUGIN_FN$CORE_FN" | grep -c 'hint: false')" = 2 ] \
   && grep -q "o.hint === false" "$LOGVIEW"; then
	ok "plugin/core panels drop the refresh hint line"
else
	bad "the refresh/Ctrl+A hint still shows under the plugin or core log"
fi

# 唯一剩下的下拉是「内核日志级别：」，它必须在内核日志那一屏（会改配置并
# 重启内核）。插件日志顶栏一个 select 都不许有。
if printf '%s' "$CORE_FN" | grep -q "_('Core log level:')" \
   && ! printf '%s' "$CORE_FN" | grep -q "_('Show:')" \
   && ! printf '%s' "$PLUGIN_FN" | grep -qE "_\('Core log level:'\)|<select|E\('select'" ; then
	ok "内核日志级别 sits on 内核日志; the plugin panel has no dropdown at all"
else
	bad "a dropdown is on the wrong panel (or the plugin panel grew one)"
fi

# 顶栏的孩子必须是**一维**数组：LuCI 的 E() 不会摊平嵌在 children 里的数组，
# 不是节点就一律 createTextNode(child) —— Array.toString() 把每个元素都变成
# `[object HTMLDivElement]`，界面上就多出一串
# `[object HTMLDivElement],[object HTMLDivElement]`（0.1.28 现场：o.head 是
# 两个 div）。判据：head 必须先 concat 成一维，且不能再原样嵌进 children。
if grep -q 'const topbar = \[\].concat(o.head || \[\])' "$LOGVIEW" \
   && ! grep -q '(o.head || \[\]),' "$LOGVIEW"; then
	ok "the log top bar gets a flat child list (a nested array becomes [object …])"
else
	bad "o.head is nested inside E() children: LuCI prints [object HTMLDivElement]"
fi

# 用户 0.1.28 现场（红框）：选项卡与内容之间那片空白。顶栏原来单独是一个
# cbi-section、日志框是另一个 —— section 自带的外边距/边框叠在中间，没传
# head 时顶栏还整条空着。现在两者在同一个 .hp-log-panel 里，容器自己不是
# cbi-section，顶栏只在真有控件时才建。jsdom 那两个测试是同一判据的运行期
# 版本（负例实测：容器 class 加回 cbi-section → 立刻红）。
if ! grep -q "class': 'cbi-section" "$LOGVIEW" \
   && grep -q "E('div', { 'class': 'hp-log-panel' }, panel)" "$LOGVIEW" \
   && grep -q 'if (topbar.length)' "$LOGVIEW"; then
	ok "the top bar and the log box share one container (no blank strip)"
else
	bad "the log top bar is a separate cbi-section again (a blank strip appears)"
fi

# 用户 0.1.28：警告 / 错误行要上色。判定与过滤器共用 isWarnRecord /
# isErrorRecord，所以「错误视图里看到的那几条」在「全部」里也一定是红的。
if grep -q 'recordSeverity' "$LOGVIEW" && grep -q 'hp-log-warn' "$LOGVIEW" \
   && grep -q 'hp-log-error' "$LOGVIEW"; then
	ok "warning/error rows are coloured (same predicate as the filter)"
else
	bad "warning/error rows have no colour class"
fi

# 用户 0.1.28：插件日志 / 内核日志里的**每一行**都要有时间戳，还要有
# [INFO] / [ERROR] 这样的标记。内核原本写裸的 `INFO router: …`，插件那四份
# 日志连 token 都没有 —— 所以两者都在渲染时补：`时间戳 [级别] 正文`。
# 三条一起检，缺一条就会退化成「有的行有标记、有的行没有」：
#   ① 首行由 firstLineOf() 统一拼（时间戳 + 级别 + 正文）；
#   ② 级别标记与颜色/过滤同源（recordTag 走 recordSeverity，不另写一套正则）；
#   ③ 正文里那个裸 token 与 "+0000 " 前缀必须被掐掉，否则 `INFO [INFO] …`。
if grep -q 'function firstLineOf' "$LOGVIEW" && grep -q 'firstLineOf(rec)' "$LOGVIEW" \
   && grep -q 'function recordTag' "$LOGVIEW" && grep -qF 'tail.slice(lm ? lm[0].length : 0)' "$LOGVIEW" \
   && ! grep -q 'body = line.replace' "$LOGVIEW"; then
	ok "every row gets a timestamp and a bracketed level tag (one source of truth)"
else
	bad "log rows do not carry a uniform '<ts> [LEVEL] ' prefix"
fi

# 刷新间隔 2–120 秒：注册轮询、设置页夹取、rpcd 夹取必须是同一个范围，
# 否则「界面填 300」会在下一层被悄悄改成别的值。
if grep -q 'refresh_min: 2, refresh_max: 120' "$RPCD" \
   && grep -q 'REFRESH_MIN = 2' "$LOGVIEW" && grep -q 'REFRESH_MAX = 120' "$LOGVIEW" \
   && [ "$(grep -c 'REFRESH_MIN, REFRESH_MAX' "$LOGVIEW")" -ge 2 ]; then
	ok "the refresh interval is 2–120 s in the UI, the poller and rpcd"
else
	bad "the refresh interval range differs between UI, poller and rpcd"
fi

# 设置必须写在 /etc/homeproxy/log.conf，不能进 uci：uci commit 会改
# /etc/config/homeproxy 的 mtime → procd 的 config.change → reload_service，
# 也就是「为了改个刷新间隔把隧道重启一次」。所以只切出设置面板来检。
printf '%s\n' "$(sed -n '/^function renderSettingsPanel/,/^}/p' "$LOG_JS")" > "$WORK/logset.fn.js"
if ! grep -q 'uci\.' "$WORK/logset.fn.js" && grep -q 'logview.saveSettings' "$WORK/logset.fn.js"; then
	ok "log settings never touch uci (a commit would restart the core)"
else
	bad "log settings go through uci: saving them reloads (stop+start) the service"
fi

# 用户 0.1.28：「日志大小上限」被拆成了两行（数字一行、单位一行），中间夹着
# 别的行时看不出是一件事。现在同一个 .hp-logset-row 里既有数字框也有单位下拉。
if [ "$(grep -c 'hp-logset-row' "$WORK/logset.fn.js")" = 2 ] \
   && ! grep -q 'Log size limit unit' "$LOG_JS"; then
	ok "size limit + unit share one row (no separate unit row)"
else
	bad "the size limit is still split over two rows"
fi

if grep -q 'log_settings_save' "$RPCD" && grep -q '/log.conf' "$RPCD" \
   && grep -q 'mv -f' "$RPCD"; then
	ok "rpcd writes log.conf atomically (no half-written file at the 180s boundary)"
else
	bad "rpcd has no log_settings_save / writes log.conf in place"
fi

# 单位只有 KB / MB 两档（GB 已按用户要求移除），三处必须同时认识：前端下拉、
# rpcd 的换算表、轮转脚本的 case 分支。少一处就是「界面选 1 MB、实际按 1 KiB 轮转」。
# 同时断言 GB 已经彻底消失，没人能把它偷偷加回来。
if grep -q "UNIT_BYTES" "$LOGVIEW" && grep -q "KB:" "$LOGVIEW" && grep -q "MB:" "$LOGVIEW" \
   && ! grep -q "GB:" "$LOGVIEW" \
   && grep -q "LOG_UNITS" "$RPCD" && grep -q "KB:" "$RPCD" \
   && ! grep -q "LOG_UNITS.GB" "$RPCD" \
   && grep -q 'KB|kb' "$CL_LOG" && ! grep -q 'GB|gb' "$CL_LOG" \
   && grep -q 'logSizeRange' "$RPCD" && grep -q 'size_max: 999' "$RPCD"; then
	ok "only KB / MB remain (GB is gone from the UI, rpcd and clean_log.sh)"
else
	bad "the unit list drifted: GB is still present somewhere, or KB/MB is missing"
fi

if grep -q 'LOG_CONF' "$CL_LOG" && grep -q 'resolve_limit' "$CL_LOG" \
   && [ "$(grep -c 'resolve_limit' "$CL_LOG")" -ge 2 ]; then
	ok "clean_log.sh re-reads the size limit on every round (no restart needed)"
else
	bad "clean_log.sh reads the limit once: a new value only applies after a restart"
fi

# 功能性验证：把三个函数切出来，按真实的 log.conf 计算阈值。这一项防的是
# 「写的是 1 MB、实际按 1 KB 轮转」这种只在设备上才看得见的偏差。
CL_FN="$WORK/cleanlog.fn.sh"
sed -n '/^log_conf_get()/,/^}/p;/^resolve_limit()/,/^}/p' "$CL_LOG" > "$CL_FN"
cat > "$WORK/cleanlog.probe.sh" <<'PROBE'
NAME=homeproxy
RUN_DIR=/var/run/homeproxy
LOG_CONF="$1"
MIN_SIZE=1
MAX_SIZE=999
uci() { return 1; }
. "$CL_FN"
resolve_limit
printf '%s' "$log_max_bytes"
PROBE

cl_probe() {
	printf '%s\n' "$2" > "$WORK/cleanlog.conf"
	CL_FN="$CL_FN" sh "$WORK/cleanlog.probe.sh" "$WORK/cleanlog.conf" 2>/dev/null | tr -d '\r'
}

case "$(cl_probe mb 'size=1
unit=MB')" in
	1048576) ok "log.conf size=1 unit=MB means 1 MiB (what the UI shows)" ;;
	*) bad "log.conf size=1 unit=MB does not become 1 MiB" ;;
esac

case "$(cl_probe kb 'size=512
unit=KB')" in
	524288) ok "log.conf size=512 unit=KB means 512 KiB" ;;
	*) bad "the KB unit is ignored (threshold would be 512 MiB)" ;;
esac

case "$(cl_probe kbmax 'size=1200
unit=KB')" in
	1022976) ok "anything past 999 KB is clamped to the 999 ceiling (1200 -> 999 KiB)" ;;
	*) bad "size=1200 unit=KB is not clamped to 999 (the field allows 1-999)" ;;
esac

case "$(cl_probe mbmax 'size=2048
unit=MB')" in
	1047527424) ok "anything past 999 MB is clamped to 999 MiB" ;;
	*) bad "size=2048 unit=MB is not clamped (a tmpfs log would eat the RAM)" ;;
esac

case "$(cl_probe legacy_gb 'size=2
unit=GB')" in
	2097152) ok "a legacy unit=GB in log.conf is read as MB (2 -> 2 MiB)" ;;
	*) bad "a legacy GB value is still treated as GiB (GB was removed from the UI)" ;;
esac

case "$(cl_probe zero 'size=0
unit=MB')" in
	1048576) ok "a zero size is clamped to 1 MB (the number floor is 1)" ;;
	*) bad "size=0 would leave the log with no room at all" ;;
esac

: > "$WORK/cleanlog.conf"
case "$(CL_FN="$CL_FN" sh "$WORK/cleanlog.probe.sh" "$WORK/cleanlog.conf" 2>/dev/null | tr -d '\r')" in
	1048576) ok "an install without log.conf falls back to 1 MiB" ;;
	*) bad "no log.conf and no uci value does not fall back to 1 MiB" ;;
esac


# ----------------------------------------------------------------- catalog
section "gettext catalog"
"$PY" "$ROOT/tools/tests/pocheck.py" > "$WORK/po.out" 2>&1
case $? in
	0)  ok "po/zh_Hans/homeproxy.po consistent with JS sources"; sed 's/^/       /' "$WORK/po.out" | tail -9 ;;
	2)  skip "polib unavailable (pip install polib)" ;;
	*)  bad "po/zh_Hans/homeproxy.po has problems"; sed 's/^/       /' "$WORK/po.out" | tail -25 ;;
esac

# po2lmo（本地/设备热更新用）：必须能把 PO 编出结构合法、索引升序、值在界内且
# UTF-8 合法的 .lmo。正式构建走 SDK 的 po2lmo，这里守的是「本地工具与它等价」。
# 固化了 tools/po2lmo.py 之后，凡是改了 po 又忘了设备热更的人，这条会拦住。
if [ -f "$ROOT/tools/po2lmo.py" ]; then
	if "$PY" "$ROOT/tools/po2lmo.py" verify "$PKG/po/zh_Hans/homeproxy.po" > "$WORK/lmo.out" 2>&1; then
		ok "tools/po2lmo.py builds a structurally valid .lmo from the PO"; sed 's/^/       /' "$WORK/lmo.out" | tail -2
	else
		bad "tools/po2lmo.py produced an invalid .lmo"; sed 's/^/       /' "$WORK/lmo.out" | tail -20
	fi
else
	bad "tools/po2lmo.py is missing: local/.lmo hot-updates have no reproducible builder"
fi

# ---------------------------------------------------------------- conffiles
section "Makefile conffiles"
awk '/^define Package\/luci-app-homeproxy\/conffiles/{on=1; next} on && /^endef/{exit} on && /^\//{print}' \
	"$PKG/Makefile" > "$WORK/conffiles.list" 2>/dev/null
if [ -s "$WORK/conffiles.list" ]; then
	while IFS= read -r p; do
		[ -n "$p" ] || continue
		if [ -e "$PKG/root$p" ]; then
			ok "conffiles $p"
		else
			bad "conffiles $p does not exist in the package tree"
		fi
	done < "$WORK/conffiles.list"
else
	skip "no conffiles block found"
fi

# ---------------------------------------------------------- config guard
section "config guard (config wiped on upgrade)"
# 0.2.5 装机实测：apk 用包内默认模板覆盖了 /etc/config/homeproxy（72242 字节、
# 90 个节点 → 2795 字节、0 个节点），5 条订阅一次丢光。Makefile 的 conffiles
# 只声明了 /etc/config/homeproxy，apk 侧本应留成 .apk-new，实际没有；根因未定位。
# 所以加一道与包管理器行为无关的保险，三条要求：
#   ① start_service 每次成功启动刷新备份（/etc/homeproxy/config.uci.bak）；
#   ② postinst 末尾：当前配置没有任何 node 段、备份里有 → 还原并留 .apk-new；
#   ③ **没有节点的配置永远不能覆盖备份**——否则第一次被覆盖时备份也跟着变默认
#      模板，保险反过来变成帮凶。这一条是整段测试里最要紧的。
GUARD="$PKG/root/etc/homeproxy/scripts/config_guard.sh"
if [ -f "$GUARD" ]; then
	GC="$WORK/guard"; rm -rf "$GC"; mkdir -p "$GC"
	printf "config homeproxy 'config'\n\toption main_node 'n1'\n\nconfig node 'n1'\n\toption type 'vless'\n" >"$GC/good"
	printf "config homeproxy 'config'\n\toption main_node 'n1'\n" >"$GC/default"
	gc() { HP_CONFIG="$GC/homeproxy" HP_CONFIG_BAK="$GC/config.uci.bak" HP_LOG="$GC/log" sh "$GUARD" "$1"; }

	cp "$GC/good" "$GC/homeproxy"
	gc backup
	if [ -f "$GC/config.uci.bak" ] && grep -q "^config node" "$GC/config.uci.bak"; then
		ok "backup: a config that has node sections is saved"
	else
		bad "backup: nothing saved although the config has node sections"
	fi

	cp "$GC/default" "$GC/homeproxy"
	gc backup
	if grep -q "^config node" "$GC/config.uci.bak"; then
		ok "backup: a config without nodes never overwrites the good backup"
	else
		bad "backup: the default template overwrote the good backup (the guard becomes the accomplice)"
	fi

	gc restore
	if [ "$(grep -c '^config node' "$GC/homeproxy")" = "1" ] && [ -f "$GC/homeproxy.apk-new" ]; then
		ok "restore: a wiped config is restored, the wiped copy kept as .apk-new"
	else
		bad "restore: the wiped config was not restored from the backup"
	fi

	gc restore
	if [ "$(grep -c '^config node' "$GC/homeproxy")" = "1" ]; then
		ok "restore: running twice is harmless"
	else
		bad "restore: a second run damaged the restored config"
	fi

	# 用 mv 而不是 rm：某些环境把 rm 换成了安全删除的壳，路径判定失败时会静默
	# 不删，于是「没有备份」这一条变成假通过。
	mv -f "$GC/config.uci.bak" "$GC/config.uci.bak.off"
	gc restore
	if [ "$(grep -c '^config node' "$GC/homeproxy")" = "1" ]; then
		ok "restore: no backup means no change"
	else
		bad "restore: it touched the config although there was no backup"
	fi
else
	bad "scripts/config_guard.sh is missing: an apk upgrade can wipe /etc/config/homeproxy silently"
fi

if grep -q 'config_guard.sh restore' "$PKG/Makefile" 2>/dev/null \
   && grep -q 'config_guard.sh" backup' "$PKG/root/etc/init.d/homeproxy" 2>/dev/null; then
	ok "config guard is wired into postinst (restore) and start_service (backup)"
else
	bad "config guard is not wired: postinst never restores, or start_service never backs up"
fi

# 备份必须排在 start_service 的早退判定之前。现场就有这种配置：custom 路由
# 模式、91 个节点，但 default_outbound 为空 → outbound_node=nil → start_service
# 直接 return。备份若留在函数末尾，这种配置永远不会有备份，装包时
# config_guard restore 也无从还原。同理，内核校验失败那一次同样需要备份。
BAK_LINE=$(grep -n 'config_guard.sh" backup' "$PKG/root/etc/init.d/homeproxy" | head -1 | cut -d: -f1)
EARLY_LINE=$(grep -n 'local outbound_node' "$PKG/root/etc/init.d/homeproxy" | head -1 | cut -d: -f1)
if [ -n "$BAK_LINE" ] && [ -n "$EARLY_LINE" ] && [ "$BAK_LINE" -lt "$EARLY_LINE" ]; then
	ok "the config backup happens before start_service can return early"
else
	bad "the config backup sits after the early return: a config with nodes but no outbound would never be backed up"
fi

# ------------------------------------------------- same_scripts --check contract
# fetch_rulesets.sh 的 --check 输出是 init.d 依赖的契约（见需求书十.13）。
# 用 stub uci 跑真实脚本，确认段名扫描、排除原因、统计行都正确。
# 这一项能直接抓到两类曾经把现场变成黑洞的回归：
#   · awk 里写 /* */ 注释 → "unterminated regexp" → 输出为空（伪装成「没有规则集」）
#   · 依赖 awk -F'[.=]' 正则 FS → 某些 BusyBox 构建下一条段名都提取不到
section "Ruleset --check contract"
RS="$PKG/root/etc/homeproxy/scripts/fetch_rulesets.sh"
# stub 目录必须用 POSIX 路径：Git Bash 下 mktemp 与 $TMPDIR 都会给出
# "C:/.../Temp/xxx" 这种带盘符的路径，放进 PATH 后命令查找直接失败
# （uci: command not found），于是 --check 输出为空、看起来像「扫描不到
# 规则集」——测试自己先踩一次坑。优先用 /tmp，不存在时才回落到 TMPDIR。
rs_tmp=/tmp
[ -d "$rs_tmp" ] || rs_tmp="${TMPDIR:-/tmp}"
RS_STUB="$rs_tmp/hp-rs-stub.$$"
RS_CONF="$rs_tmp/hp-rs-conf.$$"
rm -rf "$RS_STUB" "$RS_CONF" 2>/dev/null
mkdir -p "$RS_STUB" 2>/dev/null

# 固定样本：4 段启用且远程（其中 1 段没写 enabled，应当按「启用」算）、
# 1 段显式 enabled=0、1 段 type=local。
RS_DATA='homeproxy.config=homeproxy
homeproxy.rs_cn=ruleset
homeproxy.rs_cn.enabled=1
homeproxy.rs_cn.type=remote
homeproxy.rs_gfw=ruleset
homeproxy.rs_gfw.enabled=1
homeproxy.rs_gfw.type=remote
homeproxy.rs_legacy=ruleset
homeproxy.rs_legacy.type=remote
homeproxy.rs_off=ruleset
homeproxy.rs_off.enabled=0
homeproxy.rs_off.type=remote
homeproxy.rs_local=ruleset
homeproxy.rs_local.enabled=1
homeproxy.rs_local.type=local'

if [ -f "$RS" ]; then
	cat > "$RS_STUB/uci" <<'STUB'
#!/bin/sh
[ "${1:-}" = "-q" ] && shift
cmd="${1:-}"; shift 2>/dev/null || true
case "$cmd" in
show)
	[ "${STUB_SHOW_EMPTY:-0}" = "1" ] && exit 0
	printf '%s\n' "$STUB_DATA"
	;;
get)
	[ "${STUB_GET_EMPTY:-0}" = "1" ] && exit 1
	case "${1:-}" in
	*.enabled)
		case "${1:-}" in
		*rs_cn.enabled|*rs_gfw.enabled|*rs_local.enabled) echo 1 ;;
		*rs_off.enabled) echo 0 ;;
		*) exit 1 ;;
		esac
		;;
	*.type)
		case "${1:-}" in
		*rs_local.type) echo local ;;
		*) echo remote ;;
		esac
		;;
	*.tag)
		case "${1:-}" in
		*rs_cn.tag) echo geosite-cn ;;
		*rs_gfw.tag|*rs_legacy.tag) echo geosite-gfw ;;
		*) echo geosite-x ;;
		esac
		;;
	*.format) echo binary ;;
	*.url) echo https://example.com/x.srs ;;
	*) exit 1 ;;
	esac
	;;
esac
STUB
	chmod +x "$RS_STUB/uci"

	# 文件兜底用的 /etc/config/homeproxy 等价物
	{
		echo "config homeproxy 'config'"
		# 与真实配置同形的一段：libuci 支持多行单引号值（parse.c 里
		# "Multi-line str value"），订阅用量 subinfo_* 就是以这种形式落盘的。
		# 文件兜底解析必须原样扛住——否则一段订阅用量就会让它后面的
		# 规则集全部扫不到，而那恰恰是线上最常见的配置形态。
		echo "config homeproxy 'subscription'"
		echo "	option user_agent 'Wget/1.21 (HomeProxy, like v2rayN)'"
		echo "	option subinfo_xdefault '{"
		echo '	"upload": 1, "download": 2,'
		echo '	"total": 3'
		echo "}'"
		echo "config ruleset 'rs_cn'"
		echo "	option enabled '1'"
		echo "	option type 'remote'"
		echo "config ruleset 'rs_gfw'"
		echo "	option enabled '1'"
		echo "	option type 'remote'"
		echo "config ruleset 'rs_legacy'"
		echo "	option type 'remote'"
		echo "config ruleset 'rs_off'"
		echo "	option enabled '0'"
		echo "	option type 'remote'"
		echo "config ruleset 'rs_local'"
		echo "	option enabled '1'"
		echo "	option type 'local'"
	} > "$RS_CONF"

	run_rs_check() {
		PATH="$RS_STUB:$PATH" STUB_DATA="$RS_DATA" CONF_FILE="$RS_CONF" \
			STUB_SHOW_EMPTY="${1:-0}" STUB_GET_EMPTY="${2:-0}" \
			HP_RULESET_DIR="$WORK/rs.ruleset" \
			sh "$RS" --check 2>"$WORK/rs.err"
	}

	rs_out="$(run_rs_check 0 0)"
	rs_rc=$?
	rs_one="$(printf '%s' "$rs_out" | tr '\n' '|')"

	if [ -s "$WORK/rs.err" ]; then
		bad "ruleset --check writes nothing to stderr  <- $(tr '\n' ' ' < "$WORK/rs.err" | head -c 200)"
	else
		ok "ruleset --check writes nothing to stderr"
	fi

	case "$rs_out" in
	*sections=5*) ok "ruleset --check reports sections=5" ;;
	*) bad "ruleset --check reports sections=5  <- got: $rs_one" ;;
	esac
	# rs_legacy 没写 enabled，必须算「启用」（与界面 Flag 的 default 一致），
	# 于是应纳入下载的段是 rs_cn / rs_gfw / rs_legacy 三段。
	case "$rs_out" in
	*total=3\ missing=3*) ok "ruleset --check treats unset enabled as enabled" ;;
	*) bad "ruleset --check treats unset enabled as enabled  <- got: $rs_one" ;;
	esac
	case "$rs_out" in
	*"skip rs_local reason=type=local"*) ok "ruleset --check explains local type" ;;
	*) bad "ruleset --check explains local type  <- got: $rs_one" ;;
	esac
	case "$rs_out" in
	*"skip rs_off reason=enabled=0"*) ok "ruleset --check explains disabled section" ;;
	*) bad "ruleset --check explains disabled section  <- got: $rs_one" ;;
	esac
	if [ "$rs_rc" -eq 1 ]; then
		ok "ruleset --check exits 1 when copies are missing"
	else
		bad "ruleset --check exits 1 when copies are missing  <- rc=$rs_rc"
	fi

	# uci 完全读不出来时（show 空、get 失败）必须靠 /etc/config 兜底，
	# 且结论与正常路径完全一致 —— 这条防的是「接口改版/输出异常 ⇒ 一条
	# 规则集都扫不到 ⇒ 日志谎报『没有已启用的远程规则集』」。
	rs_out2="$(run_rs_check 1 1)"
	rs_two="$(printf '%s' "$rs_out2" | tr '\n' '|')"
	case "$rs_out2" in
	*sections=5\ total=3\ missing=3*)
		ok "ruleset --check falls back to /etc/config when uci is unusable" ;;
	*)
		bad "ruleset --check falls back to /etc/config when uci is unusable  <- got: $rs_two" ;;
	esac

	# 多行单引号值（subinfo_*）不得把兜底解析带偏：上面这些 sections=5
	# 断言是在带多行值的 fixture 上跑出来的，这里再单独断言一次，避免以后
	# 有人「简化」fixture 时把这条覆盖悄悄弄丢。
	case "$rs_out2" in
	*sections=5*) ok "ruleset --check survives multi-line option values" ;;
	*) bad "ruleset --check survives multi-line option values  <- got: $rs_two" ;;
	esac

	# PATH 里彻底没有 uci（不是「有但报错」）：必须只留一行 warn 当证据，
	# 结论仍来自 /etc/config，且不得刷满屏 command not found。
	# 0.1.19 现场最可能就是这一类：init.d 从不设置 PATH，uci 找不到，
	# 所有调用又都带 2>/dev/null，于是「21 条规则集」变成「一条都没有」。
	rs_out3="$(PATH=/usr/bin:/bin STUB_DATA="$RS_DATA" CONF_FILE="$RS_CONF" \
		HP_RULESET_DIR="$WORK/rs.ruleset" \
		sh "$RS" --check 2>"$WORK/rs3.err")"
	rs_three="$(printf '%s' "$rs_out3" | tr '\n' '|')"
	case "$rs_out3" in
	*"warn uci_missing source=file"*)
		ok "ruleset --check reports uci_missing when PATH has no uci" ;;
	*)
		bad "ruleset --check reports uci_missing when PATH has no uci  <- got: $rs_three" ;;
	esac
	case "$rs_out3" in
	*sections=5\ total=3\ missing=3*)
		ok "ruleset --check still resolves sections without uci" ;;
	*)
		bad "ruleset --check still resolves sections without uci  <- got: $rs_three" ;;
	esac
	if [ -s "$WORK/rs3.err" ]; then
		bad "no uci must not spam stderr  <- $(tr '\n' ' ' < "$WORK/rs3.err" | head -c 160)"
	else
		ok "no uci must not spam stderr"
	fi

	# --only 的价值在于「现场照着界面按」：界面上看到的是 tag（geosite-cn），
	# 段名却是 ruleset_geosite_cn。0.1.21 现场照 tag 敲，在解析阶段就被判成
	# 「缺少参数」exit 2（旧模式串只放行 [A-Za-z0-9_]），根本走不到 tag 反查。
	# log_msg 非 tty 时不回显，写入 $RUN_DIR/ruleset_download.log，所以断言
	# 同时看 stdout 和日志两种落点。
	#
	# 每次调用都给一个**全新的运行目录**（HP_RUN_DIR）：CI 里 stdout 是管道，
	# 这些消息只会进日志；而如果去共用 /var/run/homeproxy 或 /tmp/homeproxy
	# 里那份历史日志，开发机上只要跑过一次就永远为真，全新机器上却必然拿不到
	# —— 这正是「本地 92 全过、CI 挂 3 项」的那 3 项。
	RS_SEQ=0
	rs_log=""
	# 注意：rs_only 必须放在 $( ) 里调用，子 shell 的变量不会回传，所以
	# 「本次调用的日志路径」在父 shell 里推进（rs_next），rs_only 只读它。
	rs_next() {
		RS_SEQ=$((RS_SEQ + 1))
		rs_log="$WORK/run.$RS_SEQ/ruleset_download.log"
		mkdir -p "${rs_log%/*}"
	}
	rs_only() {
		PATH="$RS_STUB:$PATH" STUB_DATA="$RS_DATA" CONF_FILE="$RS_CONF" \
			HP_RUN_DIR="${rs_log%/*}" HP_RULESET_DIR="${rs_log%/*}/ruleset" sh "$RS" "$@" 2>&1
	}
	rs_saw() {
		printf '%s' "$1" | grep -q -- "$2" && return 0
		[ -f "$rs_log" ] && grep -q -- "$2" "$rs_log" 2>/dev/null && return 0
		return 1
	}

	rs_next
	rs_o="$(rs_only --check --only geosite-cn)"
	if rs_saw "$rs_o" 'sections=5'; then
		ok "--only accepts a hyphenated tag (arg parser)"
	else
		bad "--only accepts a hyphenated tag (arg parser)  <- got: $(printf '%s' "$rs_o" | tr '\n' '|' | head -c 160)"
	fi

	rs_next
	rs_o="$(rs_only --only geosite-cn --budget 0)"
	rs_rc=$?
	if rs_saw "$rs_o" "是 tag，对应段名 rs_cn"; then
		ok "--only resolves a unique tag to its section"
	else
		bad "--only resolves a unique tag to its section  <- got: $(printf '%s' "$rs_o" | tr '\n' '|' | head -c 200)"
	fi
	if [ "$rs_rc" -eq 0 ]; then
		ok "--only with --budget 0 returns 0 without any download"
	else
		bad "--only with --budget 0 returns 0 without any download  <- rc=$rs_rc"
	fi

	rs_next
	rs_o="$(rs_only --only geosite-gfw --budget 0)"
	rs_rc=$?
	if rs_saw "$rs_o" "命中 2 个规则集段"; then
		ok "--only rejects a tag matching several sections"
	else
		bad "--only rejects a tag matching several sections  <- got: $(printf '%s' "$rs_o" | tr '\n' '|' | head -c 200)"
	fi
	if [ "$rs_rc" -eq 2 ]; then
		ok "--only ambiguous tag exits 2"
	else
		bad "--only ambiguous tag exits 2  <- rc=$rs_rc"
	fi

	rs_next
	rs_o="$(rs_only --only no-such-rule --budget 0)"
	rs_rc=$?
	if rs_saw "$rs_o" "段名与 tag 都对不上"; then
		ok "--only says both section and tag were tried"
	else
		bad "--only says both section and tag were tried  <- got: $(printf '%s' "$rs_o" | tr '\n' '|' | head -c 200)"
	fi

	rs_next
	rs_o="$(rs_only --only --force)"
	rs_rc=$?
	if [ "$rs_rc" -eq 2 ]; then
		ok "--only without a value still exits 2"
	else
		bad "--only without a value still exits 2  <- rc=$rs_rc"
	fi

	rm -rf "$RS_STUB" "$RS_CONF" 2>/dev/null
else
	bad "fetch_rulesets.sh is missing from the package tree"
fi


# ------------------------------------------------- section enable semantics
section "Section enable semantics"

# 「界面勾选 ⇒ 后端必须当成启用」这条语义只有一个实现点：homeproxy.uc 的
# isSectionEnabled()。任何脚本再自己写 `enabled === '1'`，只要 UCI 里没有
# 这个键（旧版本建的段、备份还原、手工编辑），就会出现「界面显示启用、
# 后端当成关闭」——规则集一条都不下载、出站不进生成配置，日志里却没有
# 任何异常。下面的断言就是为了不再退回去。
HP_UC="$PKG/root/etc/homeproxy/scripts/homeproxy.uc"
GC_UC="$PKG/root/etc/homeproxy/scripts/generate_client.uc"
RS_SH="$PKG/root/etc/homeproxy/scripts/fetch_rulesets.sh"

case "$(grep -c 'export function isSectionEnabled' "$HP_UC" 2>/dev/null)" in
1) ok "homeproxy.uc exports isSectionEnabled" ;;
*) bad "homeproxy.uc exports isSectionEnabled" ;;
esac

case "$(grep -c 'isSectionEnabled' "$GC_UC" 2>/dev/null)" in
''|0) bad "generate_client.uc uses isSectionEnabled" ;;
*) ok "generate_client.uc uses isSectionEnabled" ;;
esac

gc_strict="$(grep -cE "\.enabled (===|!==) '1'" "$GC_UC" 2>/dev/null)"
case "$gc_strict" in
0) ok "generate_client.uc has no strict enabled gate" ;;
*) bad "generate_client.uc has no strict enabled gate  <- found $gc_strict" ;;
esac

# ------------------------------------------------ routing_mode default parity
# routing_mode 没写过时（全新安装 / 从旧版升上来 / 手写 /etc/config/homeproxy），
# 生成器 generate_client.uc:66 取 'bypass_mainland_china'：按大陆白名单生成三个
# 内置规则集、并生成 clash_api（:1709）。三处读这个选项的地方必须用同一个缺省：
#   · 生成器  :66                 → 'bypass_mainland_china'
#   · 前端   client.js:693        → 'bypass_mainland_china'
#   · rpcd   DEFAULT_ROUTING_MODE → 同上（三处 uci.get 都引用它）
# rpcd 曾写成 `|| ''`，于是配置缺这一项时它按「谁都不认识的模式」回答：规则集
# 返回 {}、面板 enabled=false。前端拿到空集读成「没有要下的东西」→ 绿「已下载」，
# 而内核其实正在加载三个 .srs。结论与磁盘实况相反，且只在缺该选项的机器上出现。
section "routing_mode default parity (generator / frontend / rpcd)"
RPCD_UC="$PKG/root/usr/share/rpcd/ucode/luci.homeproxy"

case "$(grep -cF "|| 'bypass_mainland_china'" "$GC_UC" 2>/dev/null)" in
''|0) bad "generate_client.uc no longer defaults routing_mode to bypass_mainland_china" ;;
*) ok "generate_client.uc defaults routing_mode to bypass_mainland_china" ;;
esac

case "$(grep -cF "|| 'bypass_mainland_china'" "$CLIENT_JS" 2>/dev/null)" in
''|0) bad "client.js no longer defaults routing_mode to bypass_mainland_china" ;;
*) ok "client.js defaults routing_mode to bypass_mainland_china" ;;
esac

case "$(grep -cF "const DEFAULT_ROUTING_MODE = 'bypass_mainland_china';" "$RPCD_UC" 2>/dev/null)" in
''|0) bad "rpcd has no DEFAULT_ROUTING_MODE constant" ;;
*) ok "rpcd declares DEFAULT_ROUTING_MODE = bypass_mainland_china" ;;
esac

# 所有读 routing_mode 的地方都必须走那个常量：残留的 `|| ''` 会重新引入假绿，
# 而它在一份「写了 routing_mode」的配置上看不出任何差别。
stray="$(grep -n "routing_mode') || ''" "$RPCD_UC" 2>/dev/null | grep -v '^[0-9]*:[[:space:]]*\*' || true)"
if [ -n "$stray" ]; then
	bad "rpcd still reads routing_mode with an empty-string default: $(printf '%s' "$stray" | head -1)"
else
	ok "every rpcd routing_mode read uses DEFAULT_ROUTING_MODE"
fi

rpcd_sites="$(grep -cF "|| DEFAULT_ROUTING_MODE)" "$RPCD_UC" 2>/dev/null)"
case "$rpcd_sites" in
''|0) bad "rpcd never uses DEFAULT_ROUTING_MODE" ;;
3)   ok "rpcd reads routing_mode through DEFAULT_ROUTING_MODE (3 call sites)" ;;
*)   bad "rpcd routing_mode call sites changed ($rpcd_sites, expected 3): a new reader must reuse the constant too" ;;
esac

case "$(grep -c 'section_enabled' "$RS_SH" 2>/dev/null)" in
''|0) bad "fetch_rulesets.sh gates on section_enabled" ;;
*) ok "fetch_rulesets.sh gates on section_enabled" ;;
esac

# 旧的严格门（正文里写成 enabled 必须等于 "1"）不得再出现：用固定串匹配，
# 避免把引号逃进模式里。
rs_strict="$(grep -cF '"$CONF.$sec.enabled")" = "1"' "$RS_SH" 2>/dev/null)"
case "$rs_strict" in
0) ok "fetch_rulesets.sh has no strict enabled gate" ;;
*) bad "fetch_rulesets.sh has no strict enabled gate  <- found $rs_strict" ;;
esac

# -------------------------------------------------------------- poll registry
section "Poll registry (hp.pollAdd)"
"$NODE" "$ROOT/tools/tests/poll_registry.test.cjs" > "$WORK/poll.out" 2>&1
if [ $? -eq 0 ]; then
	ok "poll_registry.test.cjs"
else
	bad "poll_registry.test.cjs"
	sed 's/^/       /' "$WORK/poll.out" | tail -20
fi

# --------------------------------------------------------- UCI section order
section "UCI reorder survives option deletes"
"$NODE" "$ROOT/tools/tests/uci_reorder.test.cjs" > "$WORK/ucireorder.out" 2>&1
if [ $? -eq 0 ]; then
	ok "uci_reorder.test.cjs"
else
	bad "uci_reorder.test.cjs"
	sed 's/^/       /' "$WORK/ucireorder.out" | tail -25
fi

# 这些字段只在当前路由/代理模式之外隐藏，切回原模式仍需使用原值；不能给所有
# depends 字段一刀切加 retain（弹窗中随 action 切换的字段仍应正常清理）。
section "Inactive routing fields retain their configured values"
retain_ok=1
grep -A10 -F "o = s.taboption('routing', form.ListValue, 'main_node'" "$CLIENT_JS" | grep -q 'o.retain = true;' || retain_ok=0
grep -A12 -F "o = s.taboption('routing', form.ListValue, 'main_udp_node'" "$CLIENT_JS" | grep -q 'o.retain = true;' || retain_ok=0
grep -A14 -F "so = ss.option(form.ListValue, 'tcpip_stack'" "$CLIENT_JS" | grep -q 'so.retain = true;' || retain_ok=0
grep -A12 -F "so = ss.option(form.Value, 'udp_timeout', _('UDP NAT expiration time')" "$CLIENT_JS" | grep -q 'so.retain = true;' || retain_ok=0
grep -A13 -F "o = s.taboption('routing', form.Value, 'dns_server'" "$CLIENT_JS" | grep -q 'o.retain = true;' || retain_ok=0
grep -A11 -F "o = s.taboption('routing', form.Value, 'china_dns_server'" "$CLIENT_JS" | grep -q 'o.retain = true;' || retain_ok=0
grep -A8 -F "o = s.taboption('routing', form.Flag, 'ebpf_bypass_private'" "$CLIENT_JS" | grep -q 'o.retain = true;' || retain_ok=0
for option in lan_global_proxy_ipv4_ips lan_global_proxy_ipv6_ips lan_global_proxy_mac_addrs; do
	grep -A3 -F "'$option'" "$CLIENT_JS" | grep -q 'so.retain = true;' || retain_ok=0
done
for option in _proxy_domain_list _direct_domain_list; do
	grep -A6 -F "form.TextValue, '$option'" "$CLIENT_JS" | grep -q 'so.retain = true;' || retain_ok=0
done
if [ "$retain_ok" -eq 1 ]; then
	ok "all 12 cross-mode routing, DNS, LAN and domain-list fields survive inactive saves"
else
	bad "an inactive cross-mode field can still be deleted on save"
fi

# --------------------------------------------------------- status card states
# 状态行五个框里只有后三个是动态的，其中「面板状态」「规则集状态」还有第三态
# 「不适用」。逐模式对照生成器：
#   面板   只在 custom / bypass_mainland_china 生成（generate_client.uc:1709），
#          其余三种模式没有面板可下，显示灰色「-」。
#   规则集 只有 proxy_mainland_china / global 一条都不生成，显示灰色「-」；
#          custom 查用户 config ruleset 段（:1655），bypass_mainland_china 查
#          geoip-cn / geosite-cn / geosite-noncn（:1558、:1579），gfwlist 查
#          geosite-noncn（:1579）—— 这三种都必须真检测，因为那些内置 .srs 缺失
#          时内核一样起不来（生成器写成 type: remote，启动时同步下载）。
# 旧行为有两处错：非 custom 模式一律显示灰色「-」（漏掉了 bypass/gfwlist 的内置
# 规则集，内核缺文件也不报），更早则是灰字「未下载」——既像故障又催用户去下一
# 个该模式下根本不会有的东西（2026-10-31 用户反馈）。而 rpcd 侧只遍历 config
# ruleset，非 custom 返回 {}，前端把空集读成「没有要下的东西」→ 绿「已下载」，
# 结论与磁盘实况相反。所以「适用性」抽成纯函数 statusApplies()（逐模式断言），
# rpcd 侧对应 builtinRuleSets()（逐模式断言，并交叉校验两边表一致）。
# 这里真跑那几个函数（client.js 是 LuCI 模块，切出纯函数段求值），而不是
# 只 grep 字符串：灰字「未下载」同样能被 grep 到，只有执行才分得清。
section "Status card (applicable / not applicable)"
"$NODE" "$ROOT/tools/tests/status_card.test.cjs" > "$WORK/statuscard.out" 2>&1
if [ $? -eq 0 ]; then
	ok "status_card.test.cjs"
	sed 's/^/       /' "$WORK/statuscard.out" | tail -3
else
	bad "status_card.test.cjs"
	sed 's/^/       /' "$WORK/statuscard.out" | tail -25
fi

# ------------------------------------------------------- rule-set file status
# 规则集页的「状态」列由 ruleset_status 的 exists/valid/size/mtime 拼出来。
# 这里真跑那个纯函数（luci.homeproxy 是 rpcd 插件不能 require，切段求值），
# 并注入一份「stat 与 lstat 结论不同」的假 fs —— 因为原缺陷在 diff 里看不出来：
# 元数据用 lstat（链接自身，几十字节）、魔数用 readfile（跟随链接读目标）。
# 两侧描述的是不同对象，页面会给内核正在正常加载的规则集显示
# 「1 B · 三天前」，同时 valid=true。只有执行才分得清取的是哪一个。
# 同一份测试还逐模式断言 builtinRuleSets()（bypass→三项、gfwlist→一项、
# custom/proxy_mainland_china/global→空），并交叉校验它与前端 RULESET_MODES
# 是同一张表 —— 两边分属不同文件、不同语言，只有断言能防止它们各自漂移
# （漂移是静默的：一边报文件、另一边显示「-」，或反过来）。
section "Rule-set local file status (stat vs lstat)"
"$NODE" "$ROOT/tools/tests/ruleset_status.test.cjs" > "$WORK/rulesetstatus.out" 2>&1
if [ $? -eq 0 ]; then
	ok "ruleset_status.test.cjs"
	sed 's/^/       /' "$WORK/rulesetstatus.out" | tail -3
else
	bad "ruleset_status.test.cjs"
	sed 's/^/       /' "$WORK/rulesetstatus.out" | tail -25
fi

# ------------------------------------------------------- latency probe clock
# monotonicMs() 把 /proc/uptime 转毫秒。内核只打两位小数（2072.81 1987.41），
# 旧代码把小数部分取到行尾连第二个字段一起 int() 掉，厘秒当毫秒用 —— 237 实测
# 272 ms RTT 显示 28 ms、29 ms 显示 3 ms。这里真跑切出来的函数，避免只靠 grep。
section "Latency probe clock (/proc/uptime)"
"$NODE" "$ROOT/tools/tests/latency_clock.test.cjs" > "$WORK/latencyclock.out" 2>&1
if [ $? -eq 0 ]; then
	ok "latency_clock.test.cjs"
	sed 's/^/       /' "$WORK/latencyclock.out" | tail -3
else
	bad "latency_clock.test.cjs"
	sed 's/^/       /' "$WORK/latencyclock.out" | tail -25
fi

# -------------------------------------------------------------- DOM behaviour
# The four dropdown levels, exercised against a real log slice: the pure part of
# log.js is sliced out and evaluated (log.js cannot be require'd).
section "Log level filtering (frontend)"
"$NODE" "$ROOT/tools/tests/log_level.test.cjs" > "$WORK/loglevel.out" 2>&1
if [ $? -eq 0 ]; then
	ok "log_level.test.cjs"
	sed 's/^/       /' "$WORK/loglevel.out" | tail -4
else
	bad "log_level.test.cjs"
	sed 's/^/       /' "$WORK/loglevel.out" | tail -25
fi

section "Routing-node table DOM"
"$NODE" "$ROOT/tools/tests/routing_pin.test.cjs" > "$WORK/dom.out" 2>&1
case $? in
	0)  ok "routing_pin.test.cjs"; sed 's/^/       /' "$WORK/dom.out" | tail -6 ;;
	*)  if grep -q '^SKIP' "$WORK/dom.out"; then
			skip "jsdom unavailable (npm install jsdom)"
		else
			bad "routing_pin.test.cjs"; sed 's/^/       /' "$WORK/dom.out" | tail -30
		fi
		;;
esac

# Node latency test: 未保存并应用的节点不打 RPC（显示「请先保存并应用」而不是
# 误报 invalid_node），以及单点多个「测试」时在浏览器侧串行排队，避免 rpcd
# 被 system() 独占后后面的请求耗过 20 秒 rpc 超时变成 invalid_response。
section "Node latency test (staged guard / client queue)"
"$NODE" "$ROOT/tools/tests/node_latency_state.test.cjs" > "$WORK/nodelatency.out" 2>&1
if [ $? -eq 0 ]; then
	ok "node_latency_state.test.cjs"
	sed 's/^/       /' "$WORK/nodelatency.out" | tail -3
else
	bad "node_latency_state.test.cjs"
	sed 's/^/       /' "$WORK/nodelatency.out" | tail -25
fi

# RP 临时核心是在主核心进程之外拉起的另一个 sing-box。eBPF local 按进程身份
# 判断是否劫持，不降权就会把「到节点服务器」的连接再次送进主代理，临时 Clash
# API 的 delay 只见 5 秒超时；现场已用 UID 65534 的同一份最小配置验证成功。
# 身份必须与订阅直连抓取一致：eBPF `exclude_uid` 的 65534 + nft DNS 豁免的
# skgid 9911。目录也要交给该身份，否则临时核心无法写 log/cache。
section "RP latency probe identity (eBPF/nft bypass)"
RPCD_RP="$PKG/root/usr/share/rpcd/ucode/luci.homeproxy"
if grep -q 'const RP_PROBE_UID = 65534' "$RPCD_RP" \
   && grep -q 'const RP_PROBE_GID = 9911' "$RPCD_RP" \
   && grep -q 'chmod 0711' "$RPCD_RP" \
   && grep -q 'chown -R %d:%d' "$RPCD_RP" \
   && grep -q -- '-S -b -m -p' "$RPCD_RP" \
   && grep -q -- '-c %d:%d' "$RPCD_RP" \
   && grep -q 'su_cmd' "$RPCD_RP" \
   && grep -q 'SUBSCRIPTION_FETCH_UID = 65534' "$HP_UC" \
   && grep -q 'SUBSCRIPTION_FETCH_GID = 9911' "$HP_UC"; then
	ok "RP probe drops to UID 65534 / GID 9911 before exec (matches eBPF exclude_uid and nft skgid)"
else
	bad "RP probe no longer drops privileges to the eBPF/nft exclusion identity"
fi

# Import share-links modal: 空文本域时「导入」按钮禁用（纯空白也算空），
# 直接触发也不能静默关掉弹窗，要给出警告提示。
section "Link import button (disabled when empty)"
"$NODE" "$ROOT/tools/tests/link_import_button.test.cjs" > "$WORK/linkimport.out" 2>&1
if [ $? -eq 0 ]; then
	ok "link_import_button.test.cjs"
	sed 's/^/       /' "$WORK/linkimport.out" | tail -3
else
	bad "link_import_button.test.cjs"
	sed 's/^/       /' "$WORK/linkimport.out" | tail -25
fi

# 策略组的「订阅机场」多选框里，「自建节点」作为一个伪机场出现：勾选即整包
# 纳入所有无 grouphash 的节点；生成器按同一哨兵收集，订阅清理不得删掉它。
section "Self-built nodes as a policy-group airport"
"$NODE" "$ROOT/tools/tests/self_built_group.test.cjs" > "$WORK/selfbuilt.out" 2>&1
if [ $? -eq 0 ]; then
	ok "self_built_group.test.cjs"
	sed 's/^/       /' "$WORK/selfbuilt.out" | tail -3
else
	bad "self_built_group.test.cjs"
	sed 's/^/       /' "$WORK/selfbuilt.out" | tail -25
fi

section "Traffic topology helpers (frontend)"
"$NODE" "$ROOT/tools/tests/topology_view.test.cjs" > "$WORK/topologyview.out" 2>&1
if [ $? -eq 0 ]; then
	ok "topology_view.test.cjs"
	sed 's/^/       /' "$WORK/topologyview.out" | tail -3
else
	bad "topology_view.test.cjs"
	sed 's/^/       /' "$WORK/topologyview.out" | tail -25
fi

section "Simulated traffic flow helpers (sim_flow)"
"$NODE" "$ROOT/tools/tests/sim_flow.test.cjs" > "$WORK/simflow.out" 2>&1
if [ $? -eq 0 ]; then
	ok "sim_flow.test.cjs"
	sed 's/^/       /' "$WORK/simflow.out" | tail -3
else
	bad "sim_flow.test.cjs"
	sed 's/^/       /' "$WORK/simflow.out" | tail -25
fi

# ------------------------------------------------------ unified log rendering
# Renders the real log view under jsdom and fires one poll tick. This is the
# only check that would have caught a `shift` that fell out of scope between two
# .then callbacks: the promise chain rejected at request time, the box kept its
# "Collecting data..." spinner, and the page looked permanently unloaded.
section "Unified log rendering (jsdom)"
"$NODE" "$ROOT/tools/tests/logview_render.test.cjs" > "$WORK/logview.out" 2>&1
case $? in
	0)  ok "logview_render.test.cjs"; sed 's/^/       /' "$WORK/logview.out" | tail -3 ;;
	*)  if grep -q '^SKIP' "$WORK/logview.out"; then
			skip "jsdom unavailable (npm install jsdom)"
		else
			bad "logview_render.test.cjs"; sed 's/^/       /' "$WORK/logview.out" | tail -30
		fi
		;;
esac

# 四个选项卡是同一页里的东西：切走要停轮询、切回来不能变成空白。0.1.28 初版
# 把它们做成了三个独立菜单项（跟运行日志平级），这里真跑一遍 log.js 的
# renderTabs()，只有运行期才能验证「节点复用 / 轮询开关」这两件事。
section "Log tabs (jsdom)"
"$NODE" "$ROOT/tools/tests/logtabs_render.test.cjs" > "$WORK/logtabs.out" 2>&1
case $? in
	0)  ok "logtabs_render.test.cjs"; sed 's/^/       /' "$WORK/logtabs.out" | tail -3 ;;
	*)  if grep -q '^SKIP' "$WORK/logtabs.out"; then
			skip "jsdom unavailable (npm install jsdom)"
		else
			bad "logtabs_render.test.cjs"; sed 's/^/       /' "$WORK/logtabs.out" | tail -30
		fi
		;;
esac

# ------------------------------------------- CI 环境本身能否真跑这两个 DOM 测试
# 三个 jsdom 测试都有「装不上就 SKIP、退出码 0」的自我保护，这本来是防止 npm
# 抽风把 Lint 变红；但也意味着 **CI 上可能一次都没跑过而面板全绿**。jsdom >= 27
# 依赖 undici 7，undici 7 用到 node 22.15+ 才有的 zlib zstd 接口 —— Node 20 上
# require('jsdom') 直接抛 "Cannot read properties of undefined (reading 'bind')"，
# 于是 DOM 测试静默跳过（0.1.24 那个 `shift` 掉出作用域的 bug 正是靠它们才
# 抓到的）。反过来，jsdom 不钉版本时 npm 会自动升到新版，某个版本的 DOM 行为
# 差异又能把 Lint 变红（jsdom 26 的 InvalidCharacterError 就是这么来的）。
# 所以这两件事必须写死并被断言守住。
section "CI 环境（jsdom DOM 测试真的会跑）"

LINT_YML="$ROOT/.github/workflows/lint.yml"
if [ -f "$LINT_YML" ]; then
	if grep -qE "jsdom@[0-9]+\.[0-9]+" "$LINT_YML"; then
		ok "lint.yml pins the jsdom version"
	else
		bad "lint.yml installs an unpinned jsdom (a version bump can turn Lint red)"
	fi

	nv=$(grep -oE "node-version: *'[0-9]+'" "$LINT_YML" | grep -oE "[0-9]+" | head -1)
	if [ -n "$nv" ] && [ "$nv" -ge 22 ]; then
		ok "lint.yml runs Node >= 22"
	else
		bad "lint.yml runs Node ${nv:-?}: jsdom >= 27 cannot load there, both DOM tests silently skip"
	fi

	if grep -q 'cargo test --locked --manifest-path tools/homeproxy-native/Cargo.toml' "$LINT_YML" \
	   && ! grep -q 'topology-collector' "$LINT_YML"; then
		ok "lint.yml runs the native Rust test suite and no longer references the removed collector"
	else
		bad "lint.yml native Rust test wiring drifted or still references the removed collector"
	fi

	if [ "$(grep -c "tools/homeproxy-native/\*\*" "$LINT_YML")" -eq 2 ] \
	   && ! grep -q 'tools/topology-collector' "$LINT_YML"; then
		ok "Rust source changes trigger push and pull-request CI"
	else
		bad "Rust source paths are missing from push/pull-request CI triggers or still include the removed collector"
	fi
else
	skip "lint.yml not present"
fi

# ------------------------------------------------ detached launcher (no nohup)
# iStoreOS 等精简 BusyBox **不带 nohup**（现场 `nohup: not found`，前台 shell
# 得到 Done(127)）。规则集下载曾用 `nohup ... &` 启动，于是 ubus 返回成功、
# 后台进程根本不存在：日志里一行规则集都没有，ruleset_download.log 也从未
# 生成。必须守住：
#   1. rpcd / init.d / 下载脚本里不得再出现裸 nohup 启动；
#   2. fetch_rulesets.sh 必须自带 --detach（忽略 SIGHUP + 后台 + 重定向）；
#   3. --detach 必须「启动器立刻返回，子进程继续跑」；
#   4. 日志写不进文件时必须降级到 stderr，不许静默。
section "detached launcher (no nohup)"

RS="$PKG/root/etc/homeproxy/scripts/fetch_rulesets.sh"
INITD="$PKG/root/etc/init.d/homeproxy"

hits=$(grep -nE 'nohup[[:space:]]+"?/(bin|usr/bin)/sh' "$HP_UC" 2>/dev/null | head -1)
if [ -n "$hits" ]; then
	bad "ucode starts background job via nohup (absent on iStoreOS): $hits"
else
	ok "ucode does not start background jobs via nohup"
fi

# update_core_async.sh 是有 `command -v nohup` 守卫的例外，其余脚本不许出现。
hits=$(grep -rn 'nohup' "$PKG/root/etc/init.d/homeproxy" "$RS" 2>/dev/null | grep -v '^[^:]*:[0-9]*:[[:space:]]*#' | grep -vE '不依赖|不能用|没有 nohup|no nohup|not found' | head -1)
if [ -n "$hits" ]; then
	bad "shell launches background job via nohup: $hits"
else
	ok "shell scripts do not launch background jobs via nohup"
fi

if grep -q -- '--detach' "$RS" && grep -q "trap '' HUP" "$RS"; then
	ok "fetch_rulesets.sh self-detaches (--detach + HUP ignored)"
else
	bad "fetch_rulesets.sh lacks --detach self-detach support"
fi

if grep -q "trap '' HUP" "$INITD"; then
	ok "init.d background ruleset pass ignores SIGHUP"
else
	bad "init.d background ruleset pass may be killed by SIGHUP"
fi

# 功能性验证：启动器必须立刻返回（0 秒级），下载在后台继续。
t0=$(date +%s)
/bin/sh "$RS" --detach --check >/dev/null 2>&1
rc=$?
t1=$(date +%s)
if [ "$rc" -eq 0 ] && [ $((t1 - t0)) -le 3 ]; then
	ok "--detach returns immediately (rc=0, $((t1 - t0))s)"
else
	bad "--detach did not return promptly (rc=$rc, $((t1 - t0))s)"
fi

if grep -q '>&2' "$RS"; then
	ok "log_msg falls back to stderr when the log file is unwritable"
else
	bad "log_msg can fail silently (no stderr fallback)"
fi

# ------------------------------------------- save&apply ruleset sync audit
# 0.1.22 现场教训：「保存并应用」触发规则集下载的整条链路曾有四个静默点，
# 任何一个断掉，用户看到的现象都一模一样 —— 点了没反应、两处日志都空白：
#   ① rpcd 的 ruleset_sync 带 --quiet，脚本跑没跑 logread 无从知晓；
#   ② ruleset_download.log 不在日志页的来源列表里，rpcd 脱管下载的明细
#      只有 SSH 能看；
#   ③ ruleset_download.log 不在 ACL 读名单里，就算挂上来源也读不到；
#   ④ 前端对 callRulesetSync 的拒绝 .catch(() => {}) 一吞（升级后 rpcd
#      未重启 → Method not found 正是最常见形态），界面毫无提示。
section "save&apply ruleset sync audit"

RPCD="$PKG/root/usr/share/rpcd/ucode/luci.homeproxy"
ACL="$PKG/root/usr/share/rpcd/acl.d/luci-app-homeproxy.json"
CJS="$PKG/htdocs/luci-static/resources/view/homeproxy/client.js"
LOGJS="$PKG/htdocs/luci-static/resources/view/homeproxy/log.js"

if grep -q 'fetch_rulesets.sh --detach --quiet' "$RPCD"; then
	bad "rpcd ruleset_sync runs the download with --quiet (syslog stays blind)"
else
	ok "rpcd ruleset_sync drops --quiet (every step reaches logread)"
fi

# ---------------------------------------- 缓存设置页签的标题不要改回长名字
# 2026-10-31 用户现场：页签名「持久化缓存设置」既长，又和页内的「持久化 DNS
# 缓存」选项撞词，改成「缓存设置 / Cache Settings」。po 侧由 pocheck 兜底
# （源码里出现而 catalog 缺条目即红），这里再钉一次意图，避免同步上游或
# 随手重构时被回滚成旧文案。
if grep -q "s.tab('cache', _('Cache Settings'))" "$CJS"; then
	ok "the cache tab is titled \"Cache Settings\" (short label, not \"Persistent ...\")"
else
	bad "the cache tab title drifted from \"Cache Settings\""
fi

# ------------------------------ 状态行五个值格的字重必须一致（且为粗体）
# 2026-10-31 两轮反馈：先是「内核状态一格被强制 700、其余继承主题 400」→ 统一
# 为不加粗；用户复看后要求整行都用粗体。判据钉在共用选择器上：五格共用的
# `#homeproxy_status_panel input` 规则必须带 font-weight: 600。删掉它、或者
# 只给某一格单独加，都会让这一行重新变成「一格粗一格细」。
if sed -n '/#homeproxy_status_panel input {/,/^}/p' "$CJS" | grep -q 'font-weight: 600'; then
	ok "the five status values share one bold weight (font-weight: 600)"
else
	bad "the status values lost their shared bold weight (row goes back to mixed weights)"
fi

# ------------------------------------------------ 「立即更新」不得同步阻塞 rpcd
# 2026-10-31 现场：点规则集页的「立即更新」，再切顶部「运行日志」，页面整片
# 空白十来秒。根因不是日志 —— 是 ruleset_update 用 ucode 的 system() **同步**
# 跑 fetch_rulesets.sh（预算 90 秒），而 system() 阻塞整个 rpcd 进程，uci 对象
# 也在同一个进程里；日志页 render() 第一句 form.Map 就是 uci.load()，于是整页
# 排在下载后面。实测：ruleset_update 跑 10 秒期间 `ubus call uci get` 排队
# 9.17 秒，而 procd 的 service list 仍 0.00 秒（不同进程，排除网络因素）；
# 浏览器侧对照组 311ms 渲染、实验组 10321ms 且前 10 秒 innerText 长度为 0。
#
# 判据三条，缺一条就会退化成「界面卡死但没人发现」：
#   ① 后台派生（命令行以 `2>&1 &` 结尾，且 stdio 全部重定向）—— 少了它
#      system() 会一直等到下载结束；
#   ② 退出码落盘（ruleset_update.rc）+ ruleset_update_poll —— 少了它前端
#      无从知道成功还是失败，只能靠 mtime 猜；
#   ③ 前端真的在轮询（callRulesetUpdatePoll）—— 少了它按钮会永远停在
#      「更新中…」。
section "ruleset update must not block rpcd"

ru_body="$(sed -n '/^\truleset_update: {/,/^\truleset_update_poll: {/p' "$RPCD")"

if printf '%s' "$ru_body" | grep -q '2>&1 &'; then
	ok "rpcd ruleset_update forks the download instead of waiting for it"
else
	bad "rpcd ruleset_update runs fetch_rulesets.sh synchronously (blocks rpcd; every page, the log page included, freezes for up to the 90s budget)"
fi

if printf '%s' "$ru_body" | grep -q 'ruleset_update.rc'; then
	ok "rpcd ruleset_update records the download exit code for the frontend"
else
	bad "rpcd ruleset_update does not persist the exit code (the frontend cannot tell success from failure)"
fi

if printf '%s' "$ru_body" | grep -q 'started: true'; then
	ok "rpcd ruleset_update answers with started, not with a download result"
else
	bad "rpcd ruleset_update still claims to return the download result (it can only start a background job now)"
fi

if grep -q 'ruleset_update_poll' "$RPCD" && grep -q 'callRulesetUpdatePoll' "$CJS"; then
	ok "the frontend polls ruleset_update_poll for the real outcome"
else
	bad "the frontend never polls ruleset_update_poll (the Update now button would stay disabled forever)"
fi

if grep -q 'POLL_MS' "$CJS"; then
	ok "the frontend re-checks the background job on a timer, with a deadline"
else
	bad "the frontend has no polling interval / deadline for the background update"
fi

# --------------------------------------------------- 「更新面板」不得同步阻塞 rpcd
# 同一个坑的第二处：clash_api_update_panel 里的 fetch_panel.sh 预算是 **900 秒**，
# 同步 system() 会把 rpcd 堵上 15 分钟（比规则集那条更久）。判据与上面同构：
# 后台派生 + 退出码落盘 + 前端轮询；另外 args 必须声明 background/skip_fetch，
# 否则 rpcd 不会把这两个参数交给 call()，前端传了也白传。
section "panel update must not block rpcd"

pan_body="$(sed -n '/^\tclash_api_update_panel: {/,/^\tclash_api_install_panel: {/p' "$RPCD")"

if printf '%s' "$pan_body" | grep -q '2>&1 &'; then
	ok "rpcd clash_api_update_panel forks fetch_panel.sh instead of waiting for it"
else
	bad "rpcd clash_api_update_panel runs fetch_panel.sh synchronously (900s budget; rpcd, and every page behind it, freezes)"
fi

if printf '%s' "$pan_body" | grep -q 'background'; then
	ok "rpcd clash_api_update_panel takes a background flag (sync path kept for the skip_fetch fallback)"
else
	bad "rpcd clash_api_update_panel has no background flag"
fi

if printf '%s' "$pan_body" | grep -q 'skip_fetch'; then
	ok "rpcd clash_api_update_panel can skip the local fetch when falling back to the Clash API"
else
	bad "rpcd clash_api_update_panel would re-run the 900s local mirror chain before the Clash API fallback"
fi

if printf '%s' "$pan_body" | grep -q 'panel_fetch.rc'; then
	ok "rpcd clash_api_update_panel records the fetch exit code for the frontend"
else
	bad "rpcd clash_api_update_panel does not persist the exit code (no way to tell success from failure)"
fi

if grep -q 'panel_fetch_poll' "$RPCD" && grep -q 'callPanelFetchPoll' "$CJS"; then
	ok "the frontend polls panel_fetch_poll for the real outcome"
else
	bad "the frontend never polls panel_fetch_poll (Update panel would report success the moment it starts)"
fi

# 「更新面板」必须真的重下。fetch_panel.sh:210 在 index.html 存在且没带
# --force 时直接跳过（rc=0），于是按钮变成空操作却照报成功 —— 2026-10-31
# 实测 index.html 的 mtime 停在 10-29 就是这么来的。自动补齐（only_if_missing）
# 才应该保持「有就跳过」。
if printf '%s' "$pan_body" | grep -qF "only_if_missing === true) ? '' : ' --force'"; then
	ok "Update panel forces a re-download while the save&apply top-up stays skip-if-present"
else
	bad "Update panel never passes --force to fetch_panel.sh (with the panel already installed it is a no-op that still reports success)"
fi

# --------------------------------------------------- 「检查更新」不得同步阻塞 rpcd
# 同一个坑的第三处，也是最晚被发现的一处：resources_update 一直同步跑
# update_resources.sh，而**它调起的脚本两个 curl 原先一个超时参数都没有**。
# 2026-11-01 在 237（0.3.10 正式包）实测：
#   · 空闲 `ubus call uci get` 20 次最大 0.010 秒；
#   · resources_update 运行期间同一条 uci get 要 0.540 秒（54 倍），
#     对照组 package_get_version 0.000 秒；
#   · 那还只是 GitHub API 限流的快速失败分支（该设备 github_token 为空，
#     连点几次就撞 429）；成功分支要下 1.4 MB（cncidr.txt 实测 0.78 秒）；
#   · 无超时的后果已对照证明：`--connect-timeout 3` 打 httpbin.org/delay/5
#     仍跑 6.01 秒，只有 `--max-time 3` 才 3.01 秒截断 —— 持续时间由对端
#     决定。叠加 /etc/config/rpcd 的 `option timeout 30`，最坏是 30 秒内
#     所有 LuCI 页面排队（form.Map 第一件事是 uci.load，uci 与 rpcd 同进程）。
# 判据与 ruleset_update / clash_api_update_panel 同构，缺一条就会退化：
#   ① 后台派生（`2>&1 &`）② 退出码落盘 + resources_update_poll
#   ③ 前端真的在轮询 ④ 脚本里每个 curl 都带 --max-time
section "resource list update must not block rpcd"

# STATUS_JS 在后面的「真机全功能走查」小节才定义（:24xx），这里自己取一次：
# 本段在它之前执行，直接引用会 unbound（run.sh 开了 set -u）。
RES_STATUS_JS="$PKG/htdocs/luci-static/resources/view/homeproxy/status.js"
res_body="$(sed -n '/^\tresources_update: {/,/^\tresources_update_poll: {/p' "$RPCD")"

if printf '%s' "$res_body" | grep -q '2>&1 &'; then
	ok "rpcd resources_update forks update_resources.sh instead of waiting for it"
else
	bad "rpcd resources_update runs update_resources.sh synchronously (blocks rpcd: 0.540s vs 0.010s idle, up to the rpcd 30s ceiling on a slow mirror)"
fi

if printf '%s' "$res_body" | grep -q 'resources_update_\${type}.rc'; then
	ok "rpcd resources_update records the exit code per list for the frontend"
else
	bad "rpcd resources_update does not persist the exit code (success / failure / already-running / up-to-date become indistinguishable)"
fi

if printf '%s' "$res_body" | grep -q 'started: true'; then
	ok "rpcd resources_update answers with started, not with a download result"
else
	bad "rpcd resources_update still claims to return the download result (it can only start a background job now)"
fi

if grep -q 'resources_update_poll' "$RPCD" && grep -q 'callResUpdatePoll' "$RES_STATUS_JS"; then
	ok "the status page polls resources_update_poll for the real outcome"
else
	bad "the status page never polls resources_update_poll (the Check update button would report success the moment it starts)"
fi

if grep -q 'DEADLINE_MS' "$RES_STATUS_JS" && grep -q 'POLL_MS' "$RES_STATUS_JS"; then
	ok "the status page re-checks the background job on a timer, with a deadline"
else
	bad "the status page has no polling interval / deadline for the background resource update"
fi

# 白名单必须在 rpcd 侧，不能只靠脚本的 `case "$1"`：脚本走 `*)` 分支时是
# 「打印 Usage + exit 1」，前端会把 exit 1 翻译成「更新失败」，而真正的原因
# 是参数非法 —— 两件事不该共用一句话（0.3.10 巡检时 `type:"bogus"` 就是这样
# 回了一个 status:1 + 空 log）。
if printf '%s' "$res_body" | grep -qF "index(['china_ip4', 'china_ip6', 'gfw_list', 'china_list'], type)"; then
	ok "rpcd resources_update rejects unknown list names before shelling out"
else
	bad "rpcd resources_update only checks for an empty type: a bogus name reaches the script and surfaces as a plain 'Update failed.'"
fi

# 脚本里**每个** curl 都要有 --max-time。只判「存在 max-time」会漏掉新加的
# 请求；这里数 curl 调用数与 --max-time 出现次数，要求一一对应。
# 注释行必须先剔掉：本文件里解释这条坑的注释本身就写着
# `curl --connect-timeout 3 …` / `curl --max-time 3 …`，不剔会把注释当成调用
# （0.3.10 第一次跑就撞上：3 caps for 6 curls）。
RES_SH="$PKG/root/etc/homeproxy/scripts/update_resources.sh"
RES_CODE=$(grep -vE '^[[:space:]]*#' "$RES_SH")
RES_CURLS=$(printf '%s\n' "$RES_CODE" | grep -c 'curl ')
RES_MAXT=$(printf '%s\n' "$RES_CODE" | grep -c -- '--max-time')
if [ "$RES_CURLS" -gt 0 ] && [ "$RES_MAXT" -ge "$RES_CURLS" ]; then
	ok "every curl in update_resources.sh has a hard --max-time ($RES_MAXT/$RES_CURLS)"
else
	bad "update_resources.sh has a curl without --max-time ($RES_MAXT caps for $RES_CURLS curls): the request can hang for as long as the server wants"
fi

# 互斥的清理必须只动「自己建成的锁」。原来的 cleanup 只看 `LOCK_DIR` 非空就
# `rm -rf`，而 `LOCK_DIR` 在抢锁**之前**就赋值了 —— 抢锁失败的一方在 return 2
# 时走 EXIT trap，把**持有者**的锁目录删掉，互斥形同虚设。现场（237，0.3.10）
# 连点两次「Check update」：日志里出现两条 `Local version:`，两个实例都进了
# 下载流程，后一个把前一个的临时文件 mv 走 → `[CHINA_LIST] Update failed.`。
# 判据：cleanup 里判的是 LOCK_HELD，而不是 LOCK_DIR 是否非空。
# ⚠️ 这里必须用 grep -F：`if [ -n "$LOCK_HELD" ]` 里的 `[` 在 BRE 里是**字符类
# 开头**，`grep -q 'if [ -n "$LOCK_HELD" ]'` 实际只匹配「`if ` + 集合里任一字
# 符」，于是把 LOCK_HELD 换成 LOCK_DIR 也照样命中 —— 恒真断言。反向实验当场
# 抓到（exp1 改成 LOCK_DIR 后仍然 ALL PASSED）。
RES_CLEANUP=$(sed -n '/^cleanup() {/,/^}/p' "$RES_SH")
if printf '%s\n' "$RES_CLEANUP" | grep -qF 'if [ -n "$LOCK_HELD" ]' \
   && ! printf '%s\n' "$RES_CLEANUP" | grep -qF -- '-n "$LOCK_DIR"'; then
	ok "the resource update lock is only released by the process that actually took it"
else
	bad "the losing side of the resource lock deletes the winner's lock on exit (mutual exclusion collapses: two updates run at once and one reports 'Update failed.')"
fi

if grep -q 'LOCK_HELD=1' "$RES_SH"; then
	ok "taking the resource lock is recorded in LOCK_HELD (fresh and stale-lock paths both set it)"
else
	bad "nothing records whether this run owns the lock, so cleanup cannot tell its own lock from someone else's"
fi

# 临时文件必须按 LIST_FILE 命名。china_ip4 与 china_ip6 下载的是**同一个**
# cncidr.txt，而锁按 LIST_FILE 分（两者互不排斥）→ 并发时往同一个
# /var/run/homeproxy/cncidr.txt 里写，后写完的把文件 mv 走，前一个的 mv 落空。
# 现场（237，0.3.10）并发跑：ip4 rc=1「Update failed.」，ip6 rc=0，ip4 的 .ver
# 停在旧值 —— 看起来像「这台机器下不了 ip4 列表」。
if grep -q 'local TMP_FILE="\$RUN_DIR/\$LIST_FILE\.\${REPO_FILE}"' "$RES_SH" \
   && ! grep -q -- '-o "\$RUN_DIR/\$REPO_FILE"' "$RES_SH"; then
	ok "each list downloads into its own temp file (china_ip4 / china_ip6 no longer share cncidr.txt)"
else
	bad "china_ip4 and china_ip6 still download into the same temp file: running them together makes one report 'Update failed.' and leaves its .ver stale"
fi

# 权限必须归一成 644。rpcd 的 umask 是 0077（实测 /proc/<rpcd pid>/status），
# 它派生的 shell 里 curl 建的临时文件是 0600，mv 之后这个模式就落到
# resources/*.txt 上；而安装基线与 cron（umask 0022）写出来的是 0644。
# 同一份资源两种权限，取决于谁触发更新 —— 排查时会被误读成「文件被人动过」。
if grep -qE 'chmod 644 .*RESOURCES_DIR' "$RES_SH"; then
	ok "updated resource files are normalised to 0644 whatever umask rpcd runs with"
else
	bad "resource files keep rpcd's umask 0077 (0600) after an update, diverging from the 0644 install baseline"
fi

# ------------------------------------------------- 连点两次不得提前判「已结束」
# 缺陷 D：resources_update 每次调用都无条件 `unlink(rc_file)` 再派生，而
# resources_update_poll 把「rc 文件不存在」当成「还在跑」。单次调用时这个约定
# 成立，连点两次就崩 —— 第二个实例抢锁失败、立刻 exit 2 并写了自己的 rc，
# poll 读到那个 2 就报「已结束」，而第一个实例还在下载。
# 现场（237，0.3.10，china_list 约 4 秒）的时间线：
#   T+1.2  poll#1 running=true  rc=null  进程存活=30366
#   T+2.4  poll#2 running=false rc=2     进程存活=30366   ← 已判「结束」
#   T+4.8  poll#4 running=false rc=0     进程存活=否     ← 才是真实结果
# 修法：与内核更新 / 订阅更新同构 —— 落 pid 文件、用 kill -0 判存活，rc 只
# 回答「怎么结束的」。修后实测同一场景 poll#1~#7 全 running=true，到
# poll#8（进程存活=否）才 running=false rc=0。
section "a second resource update click must not end the first one early"

# ① 「谁在跑」必须由 pid 决定，所以必须真的写了 pid 文件。
if printf '%s' "$res_body" | grep -q 'resources_update_${type}.pid'; then
	ok "rpcd resources_update records the pid of the job it spawned"
else
	bad "rpcd resources_update spawns a job but records no pid: 'is it still running' can only be guessed from the rc file"
fi

# ② 判存活的辅助函数必须存在，且用的是 kill -0（不是「文件在不在」）。
RES_RUNNING_FN=$(sed -n '/^function resourcesUpdateRunning/,/^}/p' "$RPCD")
if printf '%s\n' "$RES_RUNNING_FN" | grep -q 'kill -0' \
   && printf '%s\n' "$RES_RUNNING_FN" | grep -q 'resources_update_${type}.pid'; then
	ok "rpcd tells 'still running' from the pid (kill -0), not from the presence of the rc file"
else
	bad "rpcd decides 'still running' from the rc file alone: a second click writes its own rc=2 immediately and the first job is reported finished two seconds before it is"
fi

# ③ 启动前必须先判「已有任务在跑」，否则第二次调用照样会 unlink 掉第一个的状态。
#    判据取的是 resourcesUpdateRunning(type) 出现在 unlink 之前 —— 顺序是本质，
#    只判「函数被调用过」会让「先 unlink 再判」的写法混过去。
#    ⚠️ 必须匹配**带分号的完整语句**、不能用 `grep -n 'unlink(rc_file)'`：
#    上面那段解释缺陷的注释里就写着 `unlink(rc_file)`（无反引号外还有别的
#    字符），第一次写成 grep 时它命中了注释所在的第 30 行，而 guard 在第 36
#    行，于是断言把「正确的顺序」判成了反的 —— 反向实验没做，先撞上的是
#    正例误报。注释行不是代码，行号必须只在代码行之间比较。
RES_UPDATE_BODY=$(sed -n '/^\tresources_update: {/,/^\tresources_update_poll: {/p' "$RPCD")
RES_GUARD_LINE=$(printf '%s\n' "$RES_UPDATE_BODY" | awk 'index($0, "if (resourcesUpdateRunning(type))") { print NR; exit }')
RES_UNLINK_LINE=$(printf '%s\n' "$RES_UPDATE_BODY" | awk 'index($0, "unlink(rc_file);") { print NR; exit }')
if [ -n "$RES_GUARD_LINE" ] && [ -n "$RES_UNLINK_LINE" ] && [ "$RES_GUARD_LINE" -lt "$RES_UNLINK_LINE" ]; then
	ok "rpcd resources_update checks for a running job before it touches the previous run's state"
else
	bad "rpcd resources_update clears the previous run's rc before checking whether a job is still running: the second click wipes the first one's state and poll reports it finished early"
fi

# ④ 已有任务在跑时必须回报 running，不能报「启动失败」。
if printf '%s' "$RES_UPDATE_BODY" | grep -q 'started: false' \
   && printf '%s' "$RES_UPDATE_BODY" | grep -q 'running: true'; then
	ok "rpcd resources_update answers {started:false, running:true} when a job is already in flight"
else
	bad "rpcd resources_update cannot report 'already running': the second click either spawns a duplicate or looks like a failed start"
fi

# ⑤ poll 里 rc 是纯数字但进程还活着时，不得回 running=false。
#    这是缺陷 D 的**直接**症状所在的那一行，必须单独判。
RES_POLL_BODY=$(sed -n '/^\tresources_update_poll: {/,/^\t},/p' "$RPCD")
if printf '%s' "$RES_POLL_BODY" | grep -q 'if (resourcesUpdateRunning(type))' \
   && printf '%s' "$RES_POLL_BODY" | grep -q 'running: true, rc: null'; then
	ok "rpcd resources_update_poll keeps reporting running while the job's pid is alive (rc alone is not the verdict)"
else
	bad "rpcd resources_update_poll trusts a numeric rc even when the pid is still alive: a losing second instance's rc=2 ends the first job early in the UI"
fi

# ⑥ 前端必须把 running=true 也当成「继续轮询」。只认 started=true 的话，
#    第二个标签页 / 刷新后再点会显示「Update failed.」，而下载其实在跑。
if grep -qF 'ret.started === true || ret.running === true' "$RES_STATUS_JS"; then
	ok "the status page keeps polling when rpcd answers 'already running' instead of 'started'"
else
	bad "the status page only polls on started=true: clicking Check update again while a job runs shows 'Update failed.' even though the download is in progress"
fi

# 审计行两处都要写：syslog（logread / 系统级排查）+ ruleset_download.log
# （日志页读的就是它）。0.2.2 把原来裸的 `logger -t homeproxy ruleset_sync`
# 换成了 rulesetLog()，所以这里判据也跟着改为「rulesetLog 的实现里同时有
# logger 与 ruleset_download.log」——只判其中一处会让另一种退化溜过去。
if sed -n '/function rulesetLog/,/^}/p' "$RPCD" | grep -q 'logger -t homeproxy' \
   && sed -n '/function rulesetLog/,/^}/p' "$RPCD" | grep -q 'ruleset_download.log'; then
	ok "rpcd ruleset audit line reaches both syslog and ruleset_download.log"
else
	bad "rpcd ruleset audit line is half-blind (needs logread AND ruleset_download.log)"
fi

# 0.2.2 现场：用户手工在 /etc/config/homeproxy 里加了 3 条规则集，点「保存
# 并应用」后插件日志一行规则集都没有、核心仍「未在进行」。原因有两层：
#   ① 审计行只进 syslog（logger），日志页读的 ruleset_download.log 里没有，
#      于是「rpcd 没被调用」与「脚本没起来」在界面上完全一样；
#   ② LuCI 的 apply 只看它自己页面里的表单：手工改配置文件时页面与磁盘一致
#      → rpcd 回 204 → 不派发 uci-applied、不触发 luci-reload，服务根本不重载。
# 现在的口径（用户定稿）：不管配置有没有变更，「保存并应用」都必须
# 重载服务 + 重新检查内核/面板/规则集。
if grep -q 'function rulesetLog' "$RPCD" \
   && grep -q 'ruleset_download.log.*rulesetLog\|rulesetLog(' "$RPCD" \
   && sed -n '/function rulesetLog/,/^}/p' "$RPCD" | grep -q 'ruleset_download.log'; then
	ok "rpcd ruleset audit line lands in ruleset_download.log (log page sees it)"
else
	bad "the ruleset audit line only goes to syslog: the log page stays empty"
fi

# 「保存并应用」必须无条件「提交配置 + 规则集同步 + reload 服务」，而且
# **每个能点保存并应用的页面都要有**。0.2.2 现场：这三步只写在 client.js，
# node.js 原先完全没有钩子 —— 用户在节点页点保存并应用，照样什么都不发生。
# 现在统一由 hp.afterSaveApply()（homeproxy.js）提供。
HPJS="$PKG/htdocs/luci-static/resources/homeproxy.js"
AFTER_SAVE="$(sed -n '/\tafterSaveApply(ctx/,/^\t},/p' "$HPJS")"
if sed -n '/\tafterSaveApply(ctx/,/^\t},/p' "$HPJS" | grep -q "callRcInit('homeproxy', 'reload')" \
   && sed -n '/\tafterSaveApply(ctx/,/^\t},/p' "$HPJS" | grep -q 'ruleset_sync'; then
	ok "hp.afterSaveApply does both steps: ruleset sync + unconditional reload"
else
	bad "hp.afterSaveApply misses one of the two steps (sync / reload)"
fi

# 两个可保存的页面都必须挂上这个钩子，少一个就有一页「点了没反应」。
missing_views=""
for v in client node; do
	# 各 view 的 `return view.extend({` 都在行首、无缩进；从这里截到文件尾再找钩子。
	sed -n '/^return view.extend({/,$p' "$PKG/htdocs/luci-static/resources/view/homeproxy/$v.js" \
		| grep -q 'hp\.afterSaveApply' || missing_views="$missing_views $v.js"
done
if [ -z "$missing_views" ]; then
	ok "client / node both route save&apply through hp.afterSaveApply"
else
	bad "these views have no save&apply hook:$missing_views (clicking it does nothing)"
fi

if grep -q '"/var/run/homeproxy/ruleset_download.log"' "$ACL"; then
	ok "ACL grants read on ruleset_download.log"
else
	bad "ACL lacks ruleset_download.log (log page would show it as missing)"
fi

if grep -q "file: 'ruleset_download'" "$LOGJS"; then
	ok "log page reads ruleset_download.log directly"
else
	bad "log page cannot show the ruleset download log (detached path invisible)"
fi

if printf '%s' "$AFTER_SAVE" | grep -q 'catch((e)'; then
	ok "frontend surfaces ruleset_sync request failures"
else
	bad "frontend swallows ruleset_sync rejections (.catch(() => {}))"
fi

# 0.1.23 现场：整段「保存并应用 → 规则集同步」其实从未执行过。
# 它被写成 `m.handleSaveApply = ...`（m 是 form.Map），外面还套了
# `typeof m.handleSaveApply === 'function'`；而 handleSaveApply 只存在于
# **view** 上（luci.js 的 view 基类，footer 按钮 createHandlerFn(this, ...)
# 绑的也是 view），form.Map 没有这个方法 → 判断恒假。
if grep -qE '^[[:space:]]*m\.handleSaveApply[[:space:]]*=' "$CJS"; then
	bad "Save&Apply hook is attached to form.Map (dead code: Map has no handleSaveApply)"
else
	ok "Save&Apply hook is not attached to form.Map"
fi

if grep -qE "^	handleSaveApply: function\(" "$CJS"; then
	ok "Save&Apply hook lives on the view definition"
else
	bad "view has no handleSaveApply override (Save&Apply cannot trigger anything)"
fi

if grep -q 'hp.afterSaveApply(this, view.prototype' "$CJS"; then
	ok "view hook delegates to hp.afterSaveApply (stock save+apply still runs)"
else
	bad "view hook would skip save+apply (base implementation not called)"
fi

# apply 成功、页面 reload 之前 LuCI 会派发 uci-applied；这是唯一能保证
# 「commit 已完成」的时机。轮询 uci.changes() 会与页面 reload 赛跑。
# 公共方法里必须先拿到配置提交的结果，再往下同步规则集与 reload：
# 顺序反了就会读着旧配置去下载。
if printf '%s' "$AFTER_SAVE" | grep -q 'const saved = base' \
   && printf '%s' "$AFTER_SAVE" | grep -q 'Promise.resolve(saved)'; then
	ok "ruleset sync waits for the config commit before it runs"
else
	bad "ruleset sync does not wait for apply to finish (reads stale config)"
fi

# 0.1.24 现场：uci-applied **不是每次保存并应用都派发**。ui.js 的 apply()
# POST admin/uci/apply_rollback，rpcd 侧「没有任何待提交变更」时回 204，
# LuCI 走 "There are no changes to apply" 分支 —— 不派发事件、不触发
# luci-reload、页面也不刷新。于是「SSH 里删了规则集文件、界面什么都没改、
# 想靠保存并应用补回来」这个最常见场景两条腿全不动，与 0.1.23 的死代码
# 表现完全一致。必须有定时兜底。
# 0.2.2 定稿：**完全不依赖 uci-applied**。LuCI 在「无待提交变更」时压根不派发
# 它（手工改配置文件后最常见），现在点保存并应用就直接做完同步 + reload。
if printf '%s' "$AFTER_SAVE" | grep -q 'ruleset_sync' \
   && ! printf '%s' "$AFTER_SAVE" | grep -q "addEventListener('uci-applied'"; then
	ok "save&apply no longer waits for uci-applied (fires unconditionally)"
else
	bad "ruleset sync depends on uci-applied alone: LuCI skips it on a no-change apply (HTTP 204)"
fi

# 75 = 脚本让路（另一个下载在跑）。把它当失败弹红色警告是假警报。
if printf '%s' "$AFTER_SAVE" | grep -q 'ret.rc === 75'; then
	ok "ruleset sync treats \"already running\" (rc=75) as success"
else
	bad "ruleset sync reports rc=75 (another download in progress) as a failure"
fi

# 包安装后的菜单刷新：LuCI 的菜单树缓存在 /tmp/luci-modulecache（**目录**）里，
# 只 `rm -f /tmp/luci-indexcache*` 删不掉它；uhttpd 不重启也不会重扫 menu.d。
# 少任一步，apk/opkg 装完侧栏里就没有本插件（deploy/install.sh 走的是
# rm -rf + uhttpd restart，所以这条路径长期没人踩到）。
# 判据只用**非注释行**：说明文字里也会出现这两个词，按行号比顺序会被注释带偏。
POSTINST="$(sed -n '/^define Package\/luci-app-homeproxy\/postinst$/,/^endef$/p' "$PKG/Makefile")"
POST_CMDS="$(printf '%s\n' "$POSTINST" | sed 's/^[[:space:]]*//' | grep -v '^#')"
POST_RM_LINE="$(printf '%s\n' "$POST_CMDS" | grep -n 'rm -rf /tmp/luci-indexcache' | head -1 | cut -d: -f1)"
POST_UH_LINE="$(printf '%s\n' "$POST_CMDS" | grep -n 'init.d/uhttpd restart' | head -1 | cut -d: -f1)"

if printf '%s\n' "$POST_CMDS" | grep -q 'rm -rf /tmp/luci-indexcache.*luci-modulecache' \
   && [ -n "$POST_UH_LINE" ]; then
	ok "postinst drops /tmp/luci-modulecache and restarts uhttpd"
else
	bad "postinst leaves LuCI's menu cache stale: no HomeProxy entry after apk/opkg install"
fi

if [ -n "$POST_RM_LINE" ] && [ -n "$POST_UH_LINE" ] && [ "$POST_RM_LINE" -lt "$POST_UH_LINE" ]; then
	ok "postinst clears the cache before restarting uhttpd (rescan on start)"
else
	bad "postinst restarts uhttpd before dropping the cache (the old menu tree is re-read)"
fi


# init.d 侧自登记：postinst 被跳过或 ucitrack 被清空时，服务启动一次就能补回。
# 判据不用「前 N 行」——那几个行数是随着注释增减而漂的（改一次顺序就假红），
# 而是取 start_service() 里**第一个 return 之前**的全部内容。
INIT="$PKG/root/etc/init.d/homeproxy"
SS_HEAD="$(sed -n '/^start_service()/,/^}/p' "$INIT" | awk '/^[[:space:]]*return/{exit} {print}')"
if grep -q 'hp_ucitrack_register' "$INIT" \
   && printf '%s\n' "$SS_HEAD" | grep -q 'hp_ucitrack_register'; then
	ok "init.d re-registers ucitrack on every start (idempotent)"
else
	bad "init.d never self-heals the ucitrack entry"
fi

# 后端兜底：没有 procd 实例时 procd_add_reload_trigger 不生效，
# 只能靠 ucitrack 让 /sbin/luci-reload 主动调 init 脚本。
TRACK_UCI="$PKG/root/etc/uci-defaults/luci-homeproxy"
if grep -q 'ucitrack' "$TRACK_UCI" && grep -q 'ucitrack' "$PKG/Makefile"; then
	ok "ucitrack entry is registered (install + uci-defaults)"
else
	bad "no ucitrack entry: Save&Apply cannot reload the service without a procd instance"
fi

# 面板供应商卡片的「更新」按钮（PUT /providers/proxies/{name}）最终落到
# update_provider.sh。内核执行它时只要 /bin/sh 起来了就立刻回 204，脚本内部
# 任何提前退出都不会反馈给面板 —— 现象就是「按钮点了没反应」。所以：一不许
# 依赖外部 lock/flock（不是「没有」——iStoreOS 上 /bin/lock、/usr/bin/flock 都有，
# 而是这套写法既不释放锁、也保护不到后续步骤），二不许用 set -e 把失败变成静默
# 退出，三必须每步写主日志。
PROV="$PKG/root/etc/homeproxy/scripts/update_provider.sh"
if grep -vE '^[[:space:]]*#' "$PROV" | grep -qE '(^|[;[:space:]&|])(lock|flock)[[:space:]]'; then
	bad "update_provider.sh calls the external lock/flock command (absent on BusyBox, wrong syntax anyway)"
else
	ok "update_provider.sh never shells out to lock/flock"
fi

if grep -q 'mkdir "$LOCK_DIR"' "$PROV"; then
	ok "update_provider.sh serialises updates with an atomic mkdir lock"
else
	bad "update_provider.sh has no mkdir lock (two updates can clobber each other)"
fi

if grep -qE '^set -e' "$PROV"; then
	bad "update_provider.sh runs under set -e (a failure exits silently; the panel already got 204)"
else
	ok "update_provider.sh keeps failures visible (no blanket set -e)"
fi

if grep -q '机场更新完成' "$PROV" && grep -q '机场更新失败' "$PROV"; then
	ok "update_provider.sh logs both outcomes to the main log"
else
	bad "update_provider.sh does not log success/failure (a dead update looks identical to a working one)"
fi

if grep -q 'command -v ucode' "$PROV"; then
	ok "update_provider.sh runs the ucode updater through ucode (no exec bit needed)"
else
	bad "update_provider.sh execs the .uc file directly (a 644 script fails with Permission denied after the kernel already returned 204)"
fi

# 内置资源（china_ip4 / china_ip6 / gfw_list / china_list）走的是
# update_resources.sh，它和 update_provider.sh 犯过同一个错：用 `if ! lock -n …`
# 当互斥，而且**从不释放**（没有 `lock -u`、没有任何清理）。注意 `lock` 在这台
# 机器上是存在的（/bin/lock + /usr/bin/flock），`lock -n <新路径>` 也确实返回 0，
# 所以失败不是「命令不存在」也不是语法错 —— 是**锁文件残留**：只要某一次拿锁后
# 中途失败（curl 取不到 release tag、下载失败就 return 1），锁文件就永久留在
# /var/run 里，此后每次都是 rc=2「A task is already running.」，再也跑不动。
# 现场证据：/etc/homeproxy/resources/ 下文件 mtime 一直是打包日期（Mar 3 2026），
# 四份列表从来没更新过；`ls /var/run/homeproxy/*.lock` 能看到残留。反过来 grep
# 日志查不到这一句**不能证伪**：/var/run 是内存盘，重启即清空。
RES="$PKG/root/etc/homeproxy/scripts/update_resources.sh"
if grep -vE '^[[:space:]]*#' "$RES" | grep -qE '(^|[;[:space:]&|])(lock|flock)[[:space:]]'; then
	bad "update_resources.sh shells out to lock/flock (geodata never updates, log says \"A task is already running\")"
else
	ok "update_resources.sh never shells out to lock/flock"
fi

if grep -q 'mkdir "$LOCK_DIR"' "$RES"; then
	ok "update_resources.sh uses an atomic mkdir lock"
else
	bad "update_resources.sh has no mkdir lock (or still relies on the external lock command)"
fi

# cron 侧必须把 update_resources.sh 的 **rc=3（已是最新）当成功**，并把输出落日志。
# 否则「已是最新」天天被记成「更新失败」——238 现场 03:00 的
# `china_ip4/china_ip6 更新失败` 全是误报（手动跑返回 latest → rc=3），
# 而失败时又因为没重定向，真正原因（限流/超时）全被丢掉。
CRON_SH="$PKG/root/etc/homeproxy/scripts/update_crond.sh"
if grep -q '\[ "\$rc" = "3" \]' "$CRON_SH" \
   && grep -q 'update_resources.sh" "\$i" >>"\$LOG_FILE" 2>&1' "$CRON_SH"; then
	ok "cron treats resource rc=3 (already latest) as success and logs the reason"
else
	bad "cron misreports 'already latest' as failure and/or drops the update output"
fi

# 升级兼容（0.1.25 现场）：旧版用 **同名文件** 当锁（`lock -n` 创建、从不释放），
# 新版用的是 **同名目录**。升级后那个文件还留在 /var/run（内存盘，重启才清）里
# 挡路 → mkdir 恒失败 → 日志照样是「A task is already running.」，用户会以为
# 修复没生效，只能靠重启。两个脚本都必须先识别「存在但不是目录」再删掉。
for f in "$PROV" "$RES"; do
	if grep -q '\[ ! -d "\$LOCK_DIR" \]' "$f"; then
		ok "$(basename "$f") clears the stale lock FILE left by <= 0.1.24"
	else
		bad "$(basename "$f") cannot recover from the old lock file: the fix only works after a reboot"
	fi
done

# ── 时区继承（0.1.25 现场：修 Go 时区时引入的副作用）────────────────────────
# 内核为了让 Go 拿到正确时区，给自己设了 `TZ=:/var/run/homeproxy/core.zone`
# —— 那是 Go 认得的「冒号 + TZif 文件路径」。被内核 exec 出来的子进程会**继承**
# 它，而 ucode 是 C 程序跑在 musl 上，musl 只认 POSIX 串（CST-8）和 IANA 名，
# **不支持任意路径的 TZif**，解析失败会静默回退 UTC。于是面板触发的 [SUBSCRIBE]
# 日志比 [DAEMON] 整整早 8 小时（现场：19:51:52 的 [DAEMON] 后面跟着 11:51:52
# 的 [SUBSCRIBE]；手动在 shell 里跑则是对的，因为那种环境没有 TZ，musl 会读
# /etc/TZ）。「只有面板触发的日志时间错」就是这条继承链的标志。
# 凡是被内核 exec / 被 cron 拉起、且会用 date 或 ucode 写日志的脚本，都必须在
# 用它们之前把 TZ 改回系统时区（优先 /etc/TZ 的 POSIX 串）。
CROND="$PKG/root/etc/homeproxy/scripts/update_crond.sh"
for f in "$PROV" "$CROND" "$RES"; do
	if grep -q 'hp_tz' "$f" && grep -q 'export TZ' "$f" && grep -q '/etc/TZ' "$f"; then
		ok "$(basename "$f") resets the inherited TZ before logging (Go's TZif path is invalid for musl)"
	else
		bad "$(basename "$f") inherits the core's TZ=:<core.zone>; ucode/C logs fall back to UTC (8h behind)"
	fi
done

# 「取不到最新版本号」必须说清原因，不能只有一句 please retry later。四种成因
# （GitHub 未认证限流 / 网络不通 / 仓库不存在 / 返回体结构变了）的处置完全不同，
# 现场连跑四次就撞上限流（60 次/小时/IP），日志却只说「请稍后重试」，只能手工
# curl 才知道真相。日志里必须能看到 API 的 message 与响应片段。
if grep -q 'rate limit' "$RES" && grep -q 'jsonfilter -e "@.message"' "$RES"; then
	ok "update_resources.sh explains why it could not read the latest version"
else
	bad "update_resources.sh still logs a bare 'Failed to get the latest version' (rate limit vs network is indistinguishable)"
fi

# ── 日志框里只放日志（0.1.26：删掉顶部那条「最早/最新/设备当前时间」note）──────
# 0.1.24~0.1.25 在日志框最前面插了一条说明：「日志文件是追加写入的、只按大小轮转…
# 最早 X，最新 Y（设备当前时间 Z）· 点清空日志可清除历史记录」。用户明确要求删掉：
# 日志框是看日志的地方，不是读说明书的地方。而且那句「设备当前时间」在现场比日志行
# 快 8 小时（rpcd 的 system.info.localtime 语义不一致），留着反而误导读者以为日志
# 或设备时钟坏了。只保留 UTC→本地 的换算说明——那是读懂内核行必需的。
# 删 note 后后端 device_time 没有调用者，一并删掉：别留下没人用的死代码（本项目在
# handleSaveApply 上已经踩过一次，那次死了四个版本）。
# 匹配 msgid 原文（而不是日志框里任何一段文字）：正文注释里也会提到这条 note，
# 用宽泛的模式只会把注释本身判成失败。
if grep -q "Log lines stay in write order\|oldest %s, newest" "$LOGJS" \
   || grep -q "Log lines stay in write order\|oldest %s, newest" "$LOGVIEW"; then
	bad "log.js still prints the oldest/newest/device-time note above the log lines"
else
	ok "the log box holds log lines only (no oldest/newest/device-time note)"
fi

# 0.1.28：用户要求删掉「内核日志时间戳原为 UTC（本机没有时区数据），已按本地
# 时区（+08:00）换算显示。」这条说明行。**换算照做**（core_tz + shiftTs 仍在，
# 由上面那条断言守住），但不许再把任何说明插进日志框：note 记录、note 分支、
# .hp-log-note 样式、msgid 原文四样都不该留下——留下任何一样，这段话就会在
# 某个分支里重新冒出来。
if ! grep -q 'hp-log-note' "$LOGVIEW" && ! grep -q 'note: true' "$LOGVIEW" \
   && ! grep -q 'rec\.note' "$LOGVIEW" \
   && ! grep -q 'Kernel log timestamps were in UTC' "$LOGVIEW" \
   && ! grep -q 'Kernel log timestamps were in UTC' "$PKG/po/zh_Hans/homeproxy.po"; then
	ok "the UTC→local note is gone (conversion still happens, silently)"
else
	bad "the core log still prepends the UTC→local explanation"
fi

if grep -q 'device_time' "$RPCD" || grep -q 'device_time' "$LOGVIEW" || grep -q 'device_time' "$LOGJS"; then
	bad "device_time survives without a caller; delete it instead of leaving dead code"
else
	ok "the device_time rpcd method is gone with its only consumer (no dead code)"
fi

# ── 日志页：不再有任何「显示过滤器」（0.1.28 末版） ─────────────────────────
# 旧版有一个「日志级别」下拉（装 sing-box 四级），后来改成「显示：」（全部/
# 事件/警告/错误）。0.1.28 末版两个都删了：插件日志与内核日志一样「原样看
# 全部」，唯一剩下的下拉是内核日志屏那个「内核日志级别：」（它改的是内核
# 写多少，不是这里显示多少）。filterByView / normalizeView / isEventRecord
# 随下拉一起从源码删掉。
if ! grep -qE 'filterByView|normalizeView|isEventRecord|EVENT_LINE_RE|VIEW_KEYS' "$LOGJS" \
   && ! grep -qE 'filterByView|normalizeView|isEventRecord|EVENT_LINE_RE|VIEW_KEYS' "$LOGVIEW" \
   && ! grep -q "log_view" "$LOGJS"; then
	ok "no display filter is left anywhere (both log panels show everything)"
else
	bad "a display filter survived the 0.1.28 末版 cleanup"
fi

# 内核级别的显示名必须是纯中文，界面上不出现 debug/info/warn/error 这些英文。
# 只靠 _() 不够：homeproxy 的 .lmo 没加载时 _() 原样返回英文 msgid，界面就又
# 变回 Debug / Info / Warn / Error —— 所以四个都走 zh(en, _('X'), '中文')
# 兜底，en 与 msgid 逐字一致。括号形式的「调试（debug）」也被否掉（用户要求
# 只看中文，配置里存的原值对操作者没有意义）。
lv_cn=0
for pair in "Debug:调试" "Info:信息" "Warn:警告" "Error:错误"; do
	en="${pair%%:*}"; cn="${pair##*:}"
	if grep -qE "zh\('$en',[[:space:]]*_\('$en'\),[[:space:]]*'$cn'\)" "$LOGJS"; then
		lv_cn=$((lv_cn + 1))
	fi
done
if [ "$lv_cn" = 4 ] && ! grep -qE '（debug）|（info）|（warn）|（error）' "$LOGJS"; then
	ok "core level labels are plain Chinese, no English original appended"
else
	bad "core level labels can fall back to English (Debug / Info / Warn / Error)"
fi

# 顶栏所有控件一律左对齐：「清空日志 / 复制日志」紧跟在「自动刷新」后面，
# 不许用 auto 外边距或右浮动把按钮推到右边（用户明确要求往左靠）。
if ! grep -qE 'margin-left:[[:space:]]*auto|float:[[:space:]]*right' "$LOGVIEW" \
   && awk '/^\.hp-log-topbar \{/,/^\}/' "$LOGVIEW" | grep -q 'justify-content: flex-start'; then
	ok "every control in the log top bar stays left-aligned"
else
	bad "a log top-bar control is pushed to the right (should follow 'auto refresh')"
fi

if ! grep -q "_('Show:')" "$LOGJS" && grep -q "_('Core log level:')" "$LOGJS"; then
	ok "core verbosity is the only dropdown left; 显示 is gone"
else
	bad "the removed 显示 filter is still referenced (or the level dropdown vanished)"
fi

# 插件日志没有级别 token，只认 token 会让插件告警永远染不上色（0.1.28 末版起
# 这套判定只用于上色与 [级别] 标记）。
if grep -q '错误\[:：\]|失败(?!' "$LOGVIEW"; then
	ok "warnings/errors also match the Chinese severity words the scripts actually write"
else
	bad "severity matching ignores the plugin's own 错误/失败 wording"
fi

# 「…已缓存 0，失败 0」是统计不是错误：不加负向前瞻会把每次成功的预下载都
# 标成错误，「错误」视图反而被成功记录淹没。
if grep -q '失败(?!\\s\*\\d)' "$LOGVIEW"; then
	ok "the \"failed 0\" counter in a summary banner is not treated as an error"
else
	bad "a plain 失败 match would mark every successful run as an error"
fi

# 供应商卡片左上角的「测速」按钮 = GET /providers/proxies/{name}/healthcheck，
# 0.4.0 起内核基础升级到 reF1nd v1.14.4-reF1nd：clash proxy-providers 已由
# reF1nd 1.14.4 官方内置（实测 `sing-box check` 一个 providers 配置 rc=0），
# 因此本项目不再携带 002 providers 补丁参与构建；该补丁文件已归档到
# tools/sing-box-patches/archive-1.14.3/ 仅作历史保留。
# 本段断言随之改为「构建目录里只剩 1.14.4 的两个补丁（003 存储选中节点、
# 004 Clash API provider 适配），且 002 不参与」。
PATCHDIR="$ROOT/tools/sing-box-patches"
ACTIVE_PATCHES="$(ls "$PATCHDIR"/*.patch 2>/dev/null | xargs -n1 basename 2>/dev/null | sort | tr '\n' ' ' | sed 's/ *$//')"
EXPECTED_PATCHES="003-add-cache-file-store-selected-1.14.4.patch 004-clashapi-provider-homeproxy.patch"
if [ "$ACTIVE_PATCHES" = "$EXPECTED_PATCHES" ]; then
	ok "exactly the two 1.14.4 patches are active (store_selected + Clash API provider)"
else
	bad "active patch set is not the expected [${EXPECTED_PATCHES}]: [${ACTIVE_PATCHES}]"
fi

# 004 补丁必须同时解决两件事：① 面板「更新机场」回调插件的 update_provider.sh
# （否则只刷新内核 provider，实际路由用的节点不变）；② 单节点测速支持名字里
# 含 "/" 的 provider 节点（否则 `/{proxyName}` 一段永远匹配不到 → 404）。
PATCH4="$PATCHDIR/004-clashapi-provider-homeproxy.patch"
if [ -f "$PATCH4" ] \
   && grep -q 'func runHomeProxyProviderUpdate' "$PATCH4" \
   && grep -q '/etc/homeproxy/scripts/update_provider.sh' "$PATCH4" \
   && grep -q 'provider-update-id' "$PATCH4" \
   && grep -q 'func getProviderProxyDelay' "$PATCH4" \
   && grep -q 'r.Get("/\*", getProviderProxyDelay(server))' "$PATCH4" \
   && grep -q 'func (s \*ProviderRemote) HomeProxyUpdateID' "$PATCH4"; then
	ok "patch 004 wires the panel provider update to update_provider.sh and fixes slash-named delays"
else
	bad "patch 004 no longer provides the provider update hook and/or the slash-tolerant delay route"
fi

# 面板「更新于 X 前」取自 Clash API 的 provider.updatedAt。内核只在**真的 fetch**
# 时才写 lastUpdated：从 initial_path/缓存加载时该字段是零值或旧值，于是插件更新完
# 订阅、种子 mtime 变了，面板仍显示「7 小时前」/「0001-01-01」（237 现场）。
# 修法：补丁 004 的 providerInfo 用种子文件 mtime 覆盖 updatedAt。
if grep -q 'func (s \*ProviderRemote) HomeProxyInitialPath' "$PATCH4" \
   && grep -q 'homeProxySeedPathProvider' "$PATCH4" \
   && grep -q 'os.Stat(seedPath)' "$PATCH4"; then
	ok "patch 004 reports the seed mtime as provider updatedAt (panel 'updated X ago' moves)"
else
	bad "patch 004 does not use the seed mtime: the panel's provider 'updatedAt' stays stale"
fi

# 种子 mtime 必须**无条件**优先，不能写成「比内核 lastUpdated 新才用」。
# 2026-12-18 现场（238）：机场对已过期订阅仍返回 HTTP 200 时，内核把这次 fetch
# 当成成功、把 lastUpdated 写成「现在」；于是种子 mtime（真正的上次成功时刻）
# 永远比它旧，After() 恒为 false，面板永远显示「刚刚」——LX 就是这样显示成
# 「更新于 1 分钟前」，而它其实 12-13 就再没成功过。
# 对照：PKM/LY 的 fetch 直接失败（400/空响应），lastUpdated 不被覆盖，mtime
# 才恰好生效 —— 同一份代码两种表现，正说明不该依赖「谁更新」。
# 实验证据：把种子 mtime 改成 2027-01-01 后面板立刻显示 2027-01-01（链路通），
# 改回 12-13 又变回「刚刚」（判据挡住）；去掉 After() 后 6 个机场的面板时间
# 与种子 mtime 逐一精确对应。
if grep -q 'ModTime().After(updatedAt)' "$PATCH4"; then
	bad "patch 004 only uses the seed mtime when it is newer than the kernel's lastUpdated: a 200-with-expired-body hides the real last-success time"
else
	ok "patch 004 prefers the seed mtime unconditionally (the panel shows the plugin's last success, not the kernel's last fetch attempt)"
fi

# 面板「更新于 X 前」= 种子 mtime（上一条）。因此**任何在「拉取失败」时重写种子
# 的代码都会把这个时间刷成失败时刻** —— 用户看到「刚更新过」，实际是失败。
# 2026-12-18 SNY 现场：日志 17:56 明确 failed，面板显示「更新于 17 分钟前」。
# 根因：rebuild_provider_seed_from_uci() 每次生成配置都会从 uci 重写种子，
# mtime 被反复刷新。修法：只在种子「不存在或没有节点」时才重建。
if sed -n '/^function rebuild_provider_seed_from_uci/,/^}/p' \
      "$PKG/root/etc/homeproxy/scripts/generate_client.uc" \
   | grep -q 'provider_content_has_nodes(provider_seed_path(group_hash))'; then
	ok "the uci-rebuild fallback never overwrites an existing seed (panel 'updatedAt' keeps the last success time)"
else
	bad "the uci-rebuild fallback rewrites the seed on every start: the panel shows the failed-fetch time as 'updated'"
fi

# 订阅更新后必须清掉内核的 bbolt 缓存（2026-12-19 现场，238）：
# 内核的 provider 内容**优先从 cache.db 读**，不是 initial_path。于是「订阅已更新、
# 种子也写对了」之后面板仍显示上一轮的旧节点（SNY 种子是 6 个真节点、HTTP 镜像也
# 返回真节点，面板却还是 4 个「订阅已过期」伪节点；grep 该串在 cache.db 里命中）。
# 单独重启**不能**解决，删掉 cache.db 再启动才行。所以重启前先删缓存。
# ⚠️ 代价：store_selected 的手动选择会一起丢失 —— 这是有意取舍（面板显示与实际
# 不符，比手动选择要重选一次严重得多）。
SUBUC_CACHE="$PKG/root/etc/homeproxy/scripts/update_subscriptions.uc"
if grep -q "uci.get(uciconfig, 'cache', 'path')" "$SUBUC_CACHE" \
   && grep -q '已清除内核缓存' "$SUBUC_CACHE" \
   && grep -q "import { open, readfile, writefile, lstat } from 'fs'" "$SUBUC_CACHE"; then
	ok "a subscription update clears the kernel cache before restarting (the panel stops showing the previous provider)"
else
	bad "a subscription update leaves cache.db alone: the panel keeps showing the previous provider even though the seed was rewritten"
fi

# 上面那条要求 lstat 从 'fs' 导入 —— 这是需求书 §十五-36 记过的坑：
# update_subscriptions.uc 的 import 列表里原本没有 lstat，直接引用会抛
# `Reference error: access to undeclared variable lstat`，而且 ucode -T -c
# **查不出来**（语法合法、运行才炸）。2026-12-19 现场正是这么炸的。
if sed -n "/^import { open, readfile, writefile/,/} from 'fs'/p" "$SUBUC_CACHE" | grep -q 'lstat'; then
	ok "update_subscriptions.uc imports lstat from 'fs' (a missing import only fails at runtime, not in ucode -T -c)"
else
	bad "update_subscriptions.uc uses lstat without importing it: 'Reference error: access to undeclared variable lstat' at runtime"
fi

# 同一个时间戳问题还有第二个来源（真正的主因）：update_provider_mirror.sh 在
# 每次服务启动（init.d 会 --force 跑一遍）都会**无条件重写种子**
# providers/<hash>.sub。修法：写之前 cmp 比一次，内容相同就跳过。
if sed -n '/mkdir -p "\$HP_DIR\/providers"/,/^	fi$/p' \
      "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   | grep -q 'cmp -s'; then
	ok "the mirror script skips rewriting an unchanged seed (failed airports keep their last-success timestamp)"
else
	bad "the mirror script rewrites the seed unconditionally on every start: the panel shows the failed-fetch time"
fi

# 订阅「0 节点」的原因必须分三层（2026-12-18 用户要求）：
#   ① 强判据：机场返回的节点名里明确写过期/续费 → 确定地说「已过期」并摘出原话；
#   ② 启发式兜底：没有关键词但有节点被过滤 → 措辞弱，只说「可能」；
#   ③ 都没有 → 格式/内容问题。
# 只有 ② 而没有 ① 时，「客户端太旧导致无法显示」这类公告会被误报成「订阅已过期」。
# 注意：本段位置早于 L6338 的 USUB 定义，所以用完整路径。
SUBUC="$PKG/root/etc/homeproxy/scripts/update_subscriptions.uc"
if grep -q 'expired_re' "$SUBUC" \
   && grep -q 'expired_hit' "$SUBUC" \
   && grep -q '订阅已过期（机场返回：' "$SUBUC" \
   && grep -q '可能是订阅已过期' "$SUBUC"; then
	ok "a 0-node subscription distinguishes a confirmed expiry (keyword + quoted evidence) from a mere guess"
else
	bad "0-node subscriptions still blame expiry without evidence: 'client too old' notices get misreported as expired"
fi

# 「到期」二字刻意不收进关键词：机场常规公告常写「到期时间：<日期>」，
# 收进来会把正常公告误报成过期（237 探针验证过）。
if ! grep -qE 'const expired_re = .*到期' "$SUBUC"; then
	ok "the expiry keyword list excludes '到期' (a plain '到期时间: …' notice is not an expiry claim)"
else
	bad "the expiry keyword list matches '到期', which also appears in normal 'expiry date' notices"
fi

if [ -f "$PATCHDIR/archive-1.14.3/002-support-clash-proxy-providers-1.14.3-reF1nd.patch" ]; then
	ok "the obsolete 1.14.3 providers patch is archived, not dropped silently"
else
	bad "the 1.14.3 providers patch vanished without being archived"
fi

# 003（store_selected）必须真的把 store_selected 字段加到 CacheFileOptions，并在
# LoadSelected/StoreSelected 上做门控 —— 否则 homeproxy 生成配置里的
# experimental.cache_file.store_selected 会让内核报 unknown field。
PATCH="$PATCHDIR/003-add-cache-file-store-selected-1.14.4.patch"
if grep -q 'StoreSelected bool' "$PATCH" \
   && grep -q 'json:"store_selected,omitempty"' "$PATCH" \
   && grep -q 'if !c.storeSelected' "$PATCH"; then
	ok "the store_selected patch adds the option field and gates loads/stores"
else
	bad "the store_selected patch no longer adds store_selected / does not gate Load/StoreSelected"
fi

# ── eBPF 四种代理模式（local × shared 组合）──────────────────────────────────
# 现场依据：sing-box 1.14.4 的 option/ebpf.go 把枚举写死为
#   local.data_plane  ∈ {cgroup, socket_assign}
#   shared.data_plane ∈ {socket_assign, packet_rewrite}
# 因此"LAN 设备 + 路由器本机都要代理"只有 4 种组合。UI 必须只给这 4 种（排在
# Redirect TCP 之前），默认第 1 种；生成侧必须按模式照搬 data_plane，且
# cgroup_path 只能在 local=cgroup 时下发（否则内核报 "local.cgroup_path requires
# local.data_plane=cgroup" 直接拒绝启动）。
CLIENTJS="$PKG/htdocs/luci-static/resources/view/homeproxy/client.js"
GC="$PKG/root/etc/homeproxy/scripts/generate_client.uc"

ebpf_modes="ebpf_cgroup_shared_socket_assign ebpf_cgroup_shared_packet_rewrite ebpf_socket_assign_shared_socket_assign ebpf_socket_assign_shared_packet_rewrite"
missing_mode=""
for m in $ebpf_modes; do
	grep -q "o.value('$m'" "$CLIENTJS" || missing_mode="$missing_mode $m"
done
if [ -z "$missing_mode" ]; then
	ok "the proxy-mode list offers all four eBPF local/shared combinations"
else
	bad "eBPF proxy modes missing from the dropdown:$missing_mode"
fi

# 默认值必须挂在 `features.with_ebpf` 能力判断后面：旧内核（无该 build tag）
# 选 eBPF 会 `eBPF inbound is not included in this build` → 服务起不来、全屋断网。
# 0.4.0 开发期在 238 上实测踩过（当时内核仍是 1.14.3-reF1nd_0.3.13）。
if grep -q 'if (features.with_ebpf)' "$CLIENTJS" \
   && grep -q "o.default = 'ebpf_cgroup_shared_socket_assign'" "$CLIENTJS" \
   && grep -q "o.default = 'redirect_tproxy'" "$CLIENTJS"; then
	ok "the eBPF default is gated on the core advertising with_ebpf (falls back to redirect_tproxy)"
else
	bad "the eBPF default is unconditional: an old core would fail to start after selecting eBPF"
fi

# 4 个 eBPF 项必须排在 Redirect TCP 之前（用户明确要求的顺序）。
order_ok=1
prev=0
for m in $ebpf_modes; do
	ln=$(grep -n "o.value('$m'" "$CLIENTJS" | head -1 | cut -d: -f1)
	[ -n "$ln" ] || { order_ok=0; break; }
	[ "$ln" -gt "$prev" ] || { order_ok=0; break; }
	prev=$ln
done
redirect_ln=$(grep -n "o.value('redirect', _('Redirect TCP'))" "$CLIENTJS" | head -1 | cut -d: -f1)
if [ "$order_ok" = 1 ] && [ -n "$redirect_ln" ] && [ "$prev" -lt "$redirect_ln" ]; then
	ok "all four eBPF entries are listed before Redirect TCP"
else
	bad "eBPF entries are not all listed before Redirect TCP (order changed)"
fi

# 生成侧必须是"模式→data_plane"的显式映射，而不是残留的单值 'ebpf' 分支或
# 已废弃的 ebpf_local/ebpf_shared 开关。
if grep -q "'ebpf_cgroup_shared_socket_assign':" "$GC" \
   && grep -q "'ebpf_socket_assign_shared_packet_rewrite':" "$GC" \
   && ! grep -q "ebpf_local\b" "$GC" \
   && ! grep -q "ebpf_shared\b" "$GC"; then
	ok "generate_client maps each eBPF mode to its data planes (no leftover on/off switches)"
else
	bad "generate_client still uses the old ebpf on/off switches or lacks the mode map"
fi

# cgroup_path 只能配 local=cgroup：内核在 socket_assign 下会直接报错拒启。
if grep -q "ebpf_spec.local === 'cgroup'" "$GC"; then
	ok "cgroup_path is only emitted when local.data_plane=cgroup"
else
	bad "cgroup_path can leak into a socket_assign config (kernel refuses to start)"
fi

# 235 现场（6.12.103）：只补 kmod-veth 后，eBPF 预检仍 PASS，但实际启动在
# `tc qdisc add ... clsact` 处收到 netlink ENOENT（日志只有 no such file or
# directory）。根因是缺少 sch_ingress（clsact）和 cls_bpf；三个模块都必须由
# 包依赖保证，且生成配置前的自检要能提前发现，而不是让内核 FATAL。
missing_kmod=""
for dep in kmod-veth kmod-sched-core kmod-sched-bpf; do
	grep -q "+$dep" "$PKG/Makefile" || missing_kmod="$missing_kmod $dep"
done
if [ -z "$missing_kmod" ]; then
	ok "Makefile depends on veth and TC eBPF kernel modules"
else
	bad "Makefile is missing kernel module dependencies:$missing_kmod"
fi

if grep -q 'function _hp_kmod_ready' "$GC" \
   && grep -q "_hp_kmod_ready('sch_ingress')" "$GC" \
   && grep -q "_hp_kmod_ready('cls_bpf')" "$GC" \
   && grep -q "_hp_kmod_ready('veth')" "$GC" \
   && grep -q "access('/proc/self/ns/net')" "$GC" \
   && ! grep -q 'modprobe -n' "$GC"; then
	ok "eBPF preflight checks clsact, cls_bpf, veth and netns before starting"
else
	bad "eBPF preflight can pass without clsact/cls_bpf/veth/netns (235 startup would FATAL)"
fi

# shared 数据面：内核 activeSharedInterfaces() 会把「默认路由接口」从
# shared.interface 里删掉，除非 default_interface=true。单网口设备（LAN/WAN 同为
# eth0）因此永远挂不上 shared —— 237 实测日志
#   state=waiting_for_interface, waiting_paths=["shared"]
# 修复后 state=normal 且 active_attachments 含 {"interface":"eth0","role":"shared","mechanism":"tcx"}。
if grep -q 'function default_route_interface' "$GC" \
   && grep -q "readfile('/proc/net/route')" "$GC" \
   && grep -q 'ebpf_interface === default_route_interface()' "$GC" \
   && grep -q 'shared_opt.default_interface = true' "$GC"; then
	ok "shared interface gets default_interface=true when it is the default-route iface"
else
	bad "shared.interface equals the default-route iface without default_interface: LAN hijack never attaches"
fi

# ucode 的 `for (x in array)` 遍历元素而非下标：写成 lines[i] 会拿到 null，
# 导致 helper 永远返回 null、上面那行永不生效（实测踩过）。
if ! awk '/function default_route_interface/{f=1} f{print} f&&/^}/{exit}' "$GC" | grep -q 'lines\[i\]'; then
	ok "default_route_interface iterates array values (ucode for-in yields elements)"
else
	bad "default_route_interface uses lines[i]: in ucode that is null, the helper never matches"
fi

# ntp 不得 detour 到「空 direct」出站：1.14 会报
# "detour to an empty direct outbound makes no sense" 并让时间同步失效（237 实测）。
if ! sed -n '/config\.ntp = {/,/};/p' "$GC" | grep -q "detour:"; then
	ok "ntp does not detour to the empty direct outbound (time sync stays working)"
else
	bad "ntp detours to direct-out: sing-box 1.14 rejects it and NTP never initializes"
fi

if sed -n '/config\.ntp = {/,/};/p' "$GC" | grep -q "domain_resolver: get_resolver(default_outbound_dns)"; then
	ok "ntp resolves through default_outbound_dns (falls back to default-dns when unset)"
else
	bad "ntp is pinned to default-dns: the default_outbound_dns setting is ignored"
fi

if grep -q "ddr_resolver = get_resolver(default_outbound_dns)" "$GC" \
   && grep -q 'server: (ddr_resolver' "$GC"; then
	ok "main_node branch honors default_outbound_dns for route.default_domain_resolver"
else
	bad "main_node branch hardcodes the default domain resolver: default_outbound_dns is ignored"
fi

DS_LINE=$(grep -n 'uci\.foreach(uciconfig, ucidnsserver' "$GC" | head -1 | cut -d: -f1)
MN_LINE=$(grep -n 'if (!isEmpty(main_node))' "$GC" | head -1 | cut -d: -f1)
if [ -n "$DS_LINE" ] && [ -n "$MN_LINE" ] && [ "$DS_LINE" -lt "$MN_LINE" ]; then
	ok "custom DNS servers are defined before the main_node branch (cfg-*-dns is referenceable)"
else
	bad "custom DNS servers are only defined in the custom branch: main_node resolver points at a missing tag"
fi

if grep -q "System DNS (needed to resolve /etc/hosts and dnsmasq local names)" "$CLIENT_JS"; then
	ok "System DNS option mentions /etc/hosts and dnsmasq local names"
else
	bad "System DNS option has no hint about /etc/hosts and dnsmasq local names"
fi

# DoH/DoH3 的 headers 是 DynamicList：LuCI 会把同一个 validate 也绑到
# 「新增标头」输入框上，并在渲染/保存时以空串调用。空串必须放行，否则
# HTTPS 服务器即使不填标头也会被 .cbi-input-invalid 拦住保存（0.4.62 现场）。
section "DNS headers validation (frontend)"
"$NODE" "$ROOT/tools/tests/dns_headers.test.cjs" > "$WORK/dnsheaders.out" 2>&1
if [ $? -eq 0 ]; then
	ok "dns_headers.test.cjs (empty add field passes, malformed header still rejected)"
	sed 's/^/       /' "$WORK/dnsheaders.out" | tail -3
else
	bad "dns_headers.test.cjs (empty add field must not block saving HTTPS DNS servers)"
	sed 's/^/       /' "$WORK/dnsheaders.out" | tail -20
fi

# ── 透明网关的 DNS 链路（192.168.0.23 现场：网关+DNS 指向本机后域名全解析失败）──
# 两个独立缺陷，缺一不可：
#  ① nft 的劫持目标曾是 dnsmasq 的 53（`redirect to :53` = 自环），必须指向
#     homeproxy 自己的 DNS 入口 infra.dns_port（5333）；
#  ② eBPF inbound 的 dns_mode 默认 hijack 会在 netfilter 之前截走发往本机 53 的
#     查询且不转交，实测 respect_policy 仍超时，只有 off 恢复。
FW="$PKG/root/etc/homeproxy/scripts/firewall_post.ut"
if grep -q "dns_port = uci.get(cfgname, 'infra', 'dns_port')" "$FW" \
   && ! grep -q "uci.get('dhcp', '@dnsmasq\[0\]', 'port')" "$FW" \
   && grep -q 'redirect to :{{ dns_port }}' "$FW"; then
	ok "DNS hijack redirects to homeproxy's own dns_port, not back to dnsmasq:53"
else
	bad "DNS hijack still redirects to dnsmasq:53 (self-loop): LAN clients cannot resolve"
fi

# UDP 53 劫持到 5333；**不能**劫持 TCP 53：sing-box 的 dns 入站（type=direct, listen 5333）
# 只处理 UDP DNS，TCP 劫持过去会得到 0 字节应答，反而比不劫持更糟（不劫持时
# dnsmasq 的 TCP 53 可用）。237 实测：TCP 53 redirect 到 5333 后 nc 查询返回 0 字节。
if grep -q "udp dport 53 counter redirect to :{{ dns_port }}" "$FW" \
   && ! grep -q "tcp dport 53" "$FW"; then
	ok "DNS hijack covers UDP 53 only (5333 has no TCP DNS; hijacking TCP would break it)"
else
	bad "DNS hijack touches TCP 53: 5333 cannot answer TCP DNS, so TCP fallback would fail"
fi

if grep -q "ebpf_dns_mode = uci.get(uciconfig, uciinfra, 'ebpf_dns_mode') || 'off'" "$GC" \
   && grep -q 'local_opt.dns_mode = ebpf_dns_mode' "$GC" \
   && grep -q 'shared_opt.dns_mode = ebpf_dns_mode' "$GC"; then
	ok "eBPF dns_mode defaults to off so nft can hand DNS to sing-box's resolver"
else
	bad "eBPF dns_mode not forced off: it silently eats queries to port 53 (no resolution)"
fi

# 出厂配置**不得**默认 eBPF：插件可能先于内核升级落地（或内核下载失败），
# 此时默认 eBPF 会让新装/重置配置的设备一起起不来。出厂用 redirect_tproxy，
# 内核带 with_ebpf 时由 UI 的 o.default 把新选项默认成 eBPF（见上一条断言）。
if grep -q "option proxy_mode 'redirect_tproxy'" "$PKG/root/etc/config/homeproxy"; then
	ok "the shipped default config stays on redirect_tproxy (safe for cores without with_ebpf)"
else
	bad "shipped default proxy_mode is not redirect_tproxy: a core without with_ebpf would fail to start"
fi

# 三处 `|| 'redirect_tproxy'` 兜底必须保持一致：若生成侧回落 eBPF 而防火墙侧回落
# redirect，会同时产生 ebpf inbound 与 redirect nft 规则，两套抢同一批流量。
fb=""
for f in "$GC" "$PKG/root/etc/homeproxy/scripts/firewall_pre.uc" "$PKG/root/etc/homeproxy/scripts/firewall_post.ut"; do
	grep -q "|| 'redirect_tproxy'" "$f" || fb="$fb $(basename "$f")"
done
if [ -z "$fb" ]; then
	ok "generator and both firewall scripts share the same redirect_tproxy fallback"
else
	bad "proxy_mode fallback diverged:$fb (ebpf inbound and redirect rules would both apply)"
fi

# ── reF1nd 1.14.4 配置兼容：proxy_providers 与 experimental 无条件生成 ──────
# 现场依据（238，官方 reF1nd 1.14.4 内核）：生成的配置里若带
# `experimental.clash_api.proxy_providers`，`sing-box check` 直接报
# `unknown field "proxy_providers"`，服务拒绝启动。该字段是已归档的 002 补丁
# 的自定义字段；1.14.4 原生 providers 在顶层且会自行拉订阅，与本插件模型重复。
if ! grep -qE '^[[:space:]]*proxy_providers[[:space:]]*:' "$GC"; then
	ok "the generator no longer emits the 1.14.3-only clash_api.proxy_providers field"
else
	bad "clash_api.proxy_providers is still emitted; reF1nd 1.14.4 rejects it and the service will not start"
fi

# 旧数据结构保留作参考（供后续改用原生 providers 时改造），但不得被调用。
if grep -q '^function build_proxy_providers' "$GC"; then
	ok "the old provider builder is kept as a reference blueprint"
else
	bad "build_proxy_providers was dropped without a replacement plan"
fi

# experimental（clash_api + cache_file）必须**无条件**生成：历史上它被
# `if (routing_mode in ['bypass_mainland_china','custom'])` 包住，导致
# gfwlist / proxy_mainland_china / global 三种路由模式下根本没有 clash_api
# （面板连不上 9095）也没有 cache_file。
if grep -q '^config\.experimental = {' "$GC" \
   && ! grep -qE "^if \(routing_mode in \[" "$GC"; then
	ok "experimental (clash_api + cache_file) is emitted for every routing mode"
else
	bad "experimental is still gated by routing_mode: the panel is dead in some routing modes"
fi

# ── 维护型 workflow 必须「只在 main 上跑 + 有改动才提交」────────────────────
# 现场（2026-11-15）：在功能分支 v1.14.4-reF1nd-clashapi-eBPF 上手动 dispatch
# 维护作业，checkout 到该分支后无条件 `git commit`，工作树干净 → 返回 1 →
# `nothing to commit, working tree clean` → 整个 workflow 报红；更严重的是
# 成功后 `git push -f origin HEAD:main` 会把**功能分支**强推覆盖 main。
WF_BAD=""
for wf in "$ROOT"/.github/workflows/*.yml; do
	grep -q 'git commit' "$wf" || continue
	wfname=$(basename "$wf")
	grep -q 'git status --porcelain' "$wf" || WF_BAD="$WF_BAD $wfname:unconditional-commit"
	grep -qE '^[[:space:]]*git push -f ' "$wf" && WF_BAD="$WF_BAD $wfname:force-push-main"
	grep -q "github.ref_name" "$wf" || WF_BAD="$WF_BAD $wfname:runs-on-any-branch"
	# 门控必须是「步骤级 guard + outputs」，不能是作业级 `if:` —— 后者会让 GitHub
	# 把整个作业显示成灰色的 "skipped"，用户会误当成报错。
	grep -q 'steps.guard.outputs.run' "$wf" || WF_BAD="$WF_BAD $wfname:job-level-if-shows-skipped"
	grep -qE '^ {4}if: github\.' "$wf" && WF_BAD="$WF_BAD $wfname:job-level-if"
done
if [ -z "$WF_BAD" ]; then
	ok "maintenance workflows only run on main and skip the commit when nothing changed"
else
	bad "maintenance workflow risk:$WF_BAD"
fi

# ── IPK 已退场：IPK 面向 OpenWrt 24.10 及更早，内核偏低装不了 eBPF 内核 ────────
# 现场：CI 在 SDK 里编 IPK 时因宿主缺 GNU install 等依赖直接失败（Error 1），
# 且该产物本身在 24.10 上无法启用 eBPF。现只编 APK(25.12)。
BD="$ROOT/.github/workflows/build-deploy.yml"
if ! grep -qE '^\s+ext:\s*ipk\s*$' "$BD" \
   && ! grep -qE '^\s+- name: IPK ' "$BD" \
   && ! grep -q 'luci-app-homeproxy_\*-all\.ipk' "$BD" \
   && grep -qE '^\s+ext:\s*apk\s*$' "$BD"; then
	ok "build workflow builds APK only (IPK / OpenWrt 24.10 dropped: no eBPF kernel)"
else
	bad "build workflow still builds/copies IPK: it fails on SDK host prereqs and cannot run eBPF"
fi

if ! grep -q 'luci-app-homeproxy_\*-all\.ipk' "$ROOT/deploy/install.sh" \
   && grep -q '已不再提供 .ipk' "$ROOT/deploy/install.sh"; then
	ok "install.sh rejects opkg/24.10 and installs only the .apk"
else
	bad "install.sh still references the .ipk package or lacks the 24.10 rejection"
fi

# x86_64 的 amd64 与 amd64v3 必须是两次不同指令集基线的构建，不能是副本。
if grep -qE '^\s+- arch: amd64v3$' "$BD" \
   && grep -qE '^\s+goamd64: v3$' "$BD" \
   && grep -qE '^\s+goamd64: v1$' "$BD" \
   && grep -q 'export GOAMD64=' "$BD" \
   && grep -q "GOAMD64=v3" "$BD" \
   && ! grep -q 'amd64v3 是 amd64 包的字节副本' "$BD" \
   && grep -q 'kernel-variant' "$BD" \
   && grep -q 'for arch in amd64 amd64v3 arm64' "$BD"; then
	ok "CI builds real amd64 (GOAMD64=v1) and amd64v3 (GOAMD64=v3) kernels with separate checksums"
else
	bad "CI still copies amd64 to amd64v3 or misses the GOAMD64 matrix/build metadata check"
fi

# 离线 install.sh 与在线 update_core.sh 必须用 Linux 的 abm 标志检测 LZCNT，
# 且能在停服务前拦住错架构/不支持 v3 的 CPU，不依赖 install(1)。
if grep -q '校验内核二进制与本机 CPU 兼容性' "$ROOT/deploy/install.sh" \
   && grep -q 'kernel-variant' "$ROOT/deploy/install.sh" \
   && grep -q 'for flag in avx avx2 bmi1 bmi2 f16c fma abm movbe xsave' "$ROOT/deploy/install.sh" \
   && grep -q 'for flag in avx avx2 bmi1 bmi2 f16c fma abm movbe xsave' "$ROOT/luci-app-homeproxy/root/etc/homeproxy/scripts/update_core.sh" \
   && grep -q 'for f in avx avx2 bmi1 bmi2 f16c fma abm movbe xsave' "$ROOT/README.md" \
   && ! grep -q 'for flag in avx avx2 bmi1 bmi2 f16c fma lzcnt movbe xsave' "$ROOT/deploy/install.sh" \
   && ! grep -q 'for flag in avx avx2 bmi1 bmi2 f16c fma lzcnt movbe xsave' "$ROOT/luci-app-homeproxy/root/etc/homeproxy/scripts/update_core.sh" \
   && ! grep -q 'for f in avx avx2 bmi1 bmi2 f16c fma lzcnt movbe xsave' "$ROOT/README.md" \
   && grep -q 'if ! ./sing-box version' "$ROOT/deploy/install.sh" \
   && grep -q '^cp -f ./sing-box /usr/bin/sing-box' "$ROOT/deploy/install.sh" \
   && ! grep -q '^install -m 0755 ./sing-box' "$ROOT/deploy/install.sh"; then
	ok "online/offline v3 detection uses Linux abm (LZCNT); offline install.sh preflights before stopping the service and works without install(1)"
else
	bad "v3 detection still checks lzcnt or offline install.sh lacks preflight/uses install(1)"
fi

# 原生计算助手必须随对应架构的一体化 zip 发布；独立 all 架构 apk 不含它，
# 因此脚本必须保留可用的 ucode 回退。
if grep -qE '^  native:$' "$BD" \
   && grep -q 'x86_64-unknown-linux-musl' "$BD" \
   && grep -q 'aarch64-unknown-linux-musl' "$BD" \
   && grep -q 'needs: \[luci, core, native\]' "$BD" \
   && grep -q 'native-bin-' "$BD" \
   && grep -q 'cp -f ./homeproxy-native /usr/bin/homeproxy-native' "$ROOT/deploy/install.sh" \
   && grep -q 'homeproxy-native 2>&1 | grep -q' "$ROOT/deploy/install.sh"; then
	ok "CI builds native helpers for amd64/arm64 and deploy zips install them after preflight"
else
	bad "deploy build lacks the native helper job/artifact or install.sh does not ship and preflight it"
fi

# 拓扑采集器已移除：部署包、安装脚本和文档都不得再包含它。
if ! grep -q 'topology-collector' "$BD" \
   && ! grep -q 'topology-collector' "$ROOT/deploy/install.sh" \
   && ! grep -q 'topology-collector' "$ROOT/deploy/README.md" \
   && ! grep -q 'topology-collector' "$ROOT/README.md"; then
	ok "deploy zips, installer and docs no longer ship the unused topology collector"
else
	bad "the removed topology collector is still referenced by deploy packaging/docs"
fi

if [ ! -e "$ROOT/tools/topology-collector" ]; then
	ok "the topology collector sources are removed from the repository"
else
	bad "the removed topology collector source tree is still present"
fi

FILTER_LEGACY="$PKG/root/etc/homeproxy/scripts/filter_sub_legacy.uc"
FILTER_SUB_FALLBACK="$PKG/root/etc/homeproxy/scripts/filter_sub.uc"
if [ -f "$FILTER_LEGACY" ] \
   && grep -q 'filter_sub_legacy.uc' "$FILTER_SUB_FALLBACK" \
   && grep -q "from 'luci.http'" "$FILTER_LEGACY"; then
	ok "filter_sub falls back to the preserved ucode implementation when the native helper is absent"
else
	bad "filter_sub has no ucode fallback: standalone APK installs would break subscription filtering"
fi

# ── CI 用真内核 check 预生成配置样例（借鉴 honk 的 parser-oracle）─────────────
# 生成器（ucode）与内核 schema 会漂移：store_selected、detour 空 direct、
# dns_mode 这些坑全是"生成的配置内核不认"。fixtures 覆盖两种最易漂移的形态：
# eBPF 全量 + 能力自检回退后的 redirect_tproxy 兜底。
FIX="$ROOT/tools/tests/fixtures"
if ls "$FIX"/client-*.json >/dev/null 2>&1 \
   && [ -f "$FIX/client-ebpf-custom.json" ] \
   && [ -f "$FIX/client-fallback-minimal.json" ]; then
	ok "kernel-check fixtures exist (eBPF full + redirect_tproxy fallback forms)"
else
	bad "no kernel-check fixtures under tools/tests/fixtures: generator/kernel schema drift goes unnoticed"
fi

if grep -q 'Check generated config fixtures against real kernel' "$BD" \
   && grep -q 'for fx in tools/tests/fixtures/\*.json' "$BD" \
   && grep -q 'check -c "\$fx"' "$BD"; then
	ok "CI runs the real kernel's check against every fixture"
else
	bad "CI does not check fixtures with the real kernel: schema drift ships to users"
fi

# fixtures 里的关键字段必须与生成器口径一致（抽查最容易漂移的三个）：
# cache_file.store_selected（补丁003）、providers[].initial_path（种子）、
# ebpf local dns_mode（能力自检回退配套）。
for key in '"store_selected"' '"initial_path"' '"dns_mode"'; do
	grep -q "$key" "$FIX/client-ebpf-custom.json" || bad "fixture client-ebpf-custom.json lost $key (schema drift in fixtures themselves)"
done
ls "$FIX/client-ebpf-custom.json" >/dev/null 2>&1 \
	&& grep -q '"store_selected"' "$FIX/client-ebpf-custom.json" \
	&& grep -q '"initial_path"' "$FIX/client-ebpf-custom.json" \
	&& grep -q '"dns_mode"' "$FIX/client-ebpf-custom.json" \
	&& ok "eBPF fixture carries the drift-prone fields (store_selected/initial_path/dns_mode)"

# ── 综合评分组（对齐 honk 的 Score 语义，sing-box 插件层实现）──────────────
# sing-box 没有原生 Score 组（只有 selector/urltest），用「配套 selector +
# 评分器动态写 default」实现：生成器为每个 urltest 组追加一个
# 「<组名>(综合评分)」selector（成员相同），score_nodes.uc 按
# 「日志失败观测（罚分封顶）+ 有界实测（预算 ceil(sqrt(n))+1）」打分，
# 挑战者 >10% 改善才 PUT 切换 default（在位保护）。
GC="$PKG/root/etc/homeproxy/scripts/generate_client.uc"
SN="$PKG/root/etc/homeproxy/scripts/score_nodes.uc"
LP="$PKG/root/usr/share/rpcd/ucode/luci.homeproxy"

if grep -q "cfg.node === 'score'" "$GC" \
   && grep -q "type: 'selector'" "$GC" \
   && grep -q 'score_tags' "$GC" \
   && ! grep -q "+ '(综合评分)'" "$GC"; then
	ok "generator emits the score selector only for node=='score' groups (explicit work mode)"
else
	bad "generator score-mode branch missing or stale auto-pairing remnant"
fi

if [ -f "$SN" ] \
   && grep -q 'probe_list' "$SN" \
   && grep -q 'TOLERANCE = 0.10' "$SN" \
   && grep -q 'DELAY_FRESH = 10 \* 60' "$SN" \
   && grep -q 'update_baseline' "$SN" \
   && grep -q 'W_JITTER' "$SN" \
   && grep -q 'compute_score' "$SN" \
   && grep -q 'score_nodes.lock' "$SN" \
   && grep -q "cfg.node !== 'score'" "$SN" \
   && grep -q 'score_state.json' "$SN"; then
	ok "scorer carries uci-based score-group detection / tolerance anti-flap / EMA baseline+degrade / jitter dimension / bounded probing / lock / persistence"
else
	bad "scorer missing one of: probe_list, tolerance, fresh window, baseline+degrade, jitter, lock, state file"
fi

# 237 的设备 ucode math 模块不导出 ceil；一旦再次 import，整份评分器会在
# 启动时直接 Reference error（现场表现为基础/速度评分全部静默失败）。
if grep -qE "import \{[^}]*\bceil\b[^}]*\} from 'math'|math_ceil\(" "$SN"; then
	bad "scorer imports/uses math.ceil, which the device ucode does not export"
else
	ok "scorer avoids math.ceil (device ucode math module compatibility)"
fi

if grep -q 'score_group_update' "$LP" \
   && grep -q 'score_nodes.lock' "$LP" \
   && grep -q 'already_running' "$LP"; then
	ok "rpcd exposes score_group_update (async, guarded by the scorer lock)"
else
	bad "rpcd lacks the score_group_update trigger method"
fi

# 主动全量测速：不能再用 /connections 被动采样（空闲好节点会被判成低速）。
# 测速器复制生产 outbounds 交给 nobody 跑 tools fetch，结果写 score_speed.json；
# 评分器只读 24h 内的有效样本，速度项封顶且不影响切换门槛。
SPD="$PKG/root/etc/homeproxy/scripts/score_speedtest.uc"
CRONSH="$PKG/root/etc/homeproxy/scripts/score_cron.sh"
SJ="$PKG/htdocs/luci-static/resources/view/homeproxy/score.js"
if [ -f "$SPD" ] \
   && grep -q 'sing-box tools fetch' "$SPD" \
   && grep -q 'su -s /bin/sh' "$SPD" \
   && grep -q 'score_speed.json' "$SPD" \
   && grep -q 'results.tsv' "$SPD" \
   && grep -q 'score_speedtest.lock' "$SPD"; then
	ok "active speed tester fetches through each node as nobody and persists score_speed.json"
else
	bad "active speed tester missing (fetch-per-node / nobody / result file)"
fi

if ! grep -q 'sample_speeds' "$SN" \
   && grep -q 'load_active_speeds' "$SN" \
   && grep -q 'SPEED_ACTIVE_TTL' "$SN" \
   && grep -q 'st.base_score = sc_base' "$SN" \
   && grep -q 'function member_rank_score' "$SN"; then
	ok "scorer uses cached active speed samples rather than passive connection sampling"
else
	bad "scorer still samples speeds passively or lost the active-speed cache/TTL"
fi

if [ -f "$CRONSH" ] \
   && grep -q '#${CONF}_speed' "$CRONSH" \
   && grep -q '#${CONF}_score' "$CRONSH" \
   && grep -q 'score_speedtest.uc' "$CRONSH" \
   && grep -q 'score_update_interval' "$CRONSH" \
   && grep -q 'ucode -L \$HP/scripts' "$CRONSH" \
   && grep -q '0 \*/$h' "$CRONSH"; then
	ok "score_cron.sh owns both schedules, loads the script module path, and converts minute intervals to valid cron steps"
else
	bad "score_cron.sh missing or incomplete (base/speed cron drift or module path risk)"
fi

# 间隔文本按小时显示：超过 60 分钟且为整小时时显示「N 小时」，60 分钟
# 本身仍显示「60 分钟」，其余仍是分钟。下拉与摘要必须共用同一个格式化
# 函数，否则会出现「下拉写 6 小时、摘要写 360 分钟」的口径分裂。
if grep -q 'const fmtInterval = ' "$SJ" \
   && grep -q 'if (v > 60 && v % 60 === 0)' "$SJ" \
   && grep -q "_('%d h').format(v / 60)" "$SJ" \
   && grep -q "fmtInterval(v) \]" "$SJ" \
   && grep -q 'fmtInterval(iv)' "$SJ" \
   && grep -q 'fmtInterval(s.score_speed_interval)' "$SJ"; then
	ok "intervals above 60 min render as hours, while 60 min stays in minutes and shares one formatter"
else
	bad "hour formatting is missing, or the dropdown and summary use different formats"
fi

# 速度评分默认值按「200 节点也跑得动」定（2026-12-07 用户定稿）：
# 2 MB / 1 线程 / 5 秒 —— 每轮 ≈400 MB，最坏 200×5s ≈ 17 分钟。
# 三处默认值必须一致（测速器、rpcd 读、rpcd 写），否则新装设备会读到
# 「界面显示 2 MB、实际按 10 MB 跑」这种错位，一轮白烧 2 GB。
# 同时数据量必须是下拉（固定档位），避免用户手输 37 MB 这种怪值。
if grep -q "score_speed_threads', '1'" "$SPD" \
   && grep -q "score_speed_size', '2'" "$SPD" \
   && grep -q "score_speed_timeout', '5'" "$SPD" \
   && grep -q "g('score_speed_threads', '1')" "$LP" \
   && grep -q "g('score_speed_size', '2')" "$LP" \
   && grep -q "g('score_speed_timeout', '5')" "$LP" \
   && grep -q 's.score_speed_threads ?? 1' "$LP" \
   && grep -q 's.score_speed_size ?? 2' "$LP" \
   && grep -q 's.score_speed_timeout ?? 5' "$LP" \
   && grep -q 'const SIZE_PRESETS = ' "$SJ" \
   && grep -q 'score_speed_threads: 1,' "$SJ" \
   && grep -q 'score_speed_size: 2, score_speed_timeout: 5' "$SJ"; then
	ok "speed-test defaults are 2 MB / 1 thread / 5 s everywhere, and the size is a preset dropdown"
else
	bad "speed-test defaults drifted between the tester, rpcd and the UI (or the size field is still free-form)"
fi

# 线程下拉必须联动数据量（2026-12-07）：后端每线程至少 256 KB，界面以前固定
# 给 1-8，选 1 MB + 8 线程会被静默降到 4 —— 用户以为设了 8，实际跑 4。
# 联动后下拉里只出现真正会生效的值，被压住时补一句说明。
if grep -q 'const maxThreadsFor = ' "$SJ" \
   && grep -q '(256 \* 1024)' "$SJ" \
   && grep -q 'const syncThreads = ' "$SJ" \
   && grep -q "size.addEventListener('change'" "$SJ" \
   && grep -q 'syncThreads(s.score_speed_threads)' "$SJ" \
   && grep -q 'at most %d threads keep' "$SJ"; then
	ok "the thread dropdown follows the size field (256 KB per stream, same formula as the tester)"
else
	bad "the thread dropdown still offers values the tester would silently clamp"
fi

if grep -q 'score_settings_get' "$LP" \
   && grep -q 'score_settings_set' "$LP" \
   && grep -q 'score_speed_status' "$LP" \
   && grep -q 'score_speed_update' "$LP" \
   && grep -q 'speed_count: speed_n' "$LP" \
   && grep -q 'speed_applied:' "$LP" \
   && grep -q 'score_speed_status' "$SJ" \
   && grep -q 'score_speed_update' "$SJ" \
   && grep -q 'Score every %s' "$SJ" \
   && grep -q 'Speed samples %d/%d' "$SJ"; then
	ok "rpcd + LuCI expose full-test settings, manual speed test, progress and speed-sample coverage"
else
	bad "full-test settings, manual speed-test UI/RPC or speed-sample coverage is not wired through"
fi

# 基础分与速度分分开设置（2026-12-07）：速度分调度从「只有分钟间隔」扩成
# off / interval / daily / weekly。cron 必须能生成定点表达式，且 rpcd 要做
# 白名单校验 —— 否则一个非法 HH:MM 会写进 crontab，cron 直接整表报错。
if grep -q 'score_speed_schedule' "$CRONSH" \
   && grep -q 'cron_at()' "$CRONSH" \
   && grep -q 'daily)' "$CRONSH" \
   && grep -q 'weekly)' "$CRONSH" \
   && grep -q 'score_speed_schedule' "$LP" \
   && grep -q 'invalid_speed_time' "$LP" \
   && grep -q 'invalid_speed_weekday' "$LP" \
   && grep -q "uci.set('homeproxy', 'config', 'score_speed_at'" "$LP" \
   && grep -q 'Every week on a fixed day/time' "$SJ" \
   && grep -q "E('div', { 'class': 'grp' }" "$SJ"; then
	ok "base and speed scores are configured separately, and the speed schedule supports interval / daily / weekly"
else
	bad "speed schedule modes (interval / daily / weekly) are not wired through cron + rpcd + UI"
fi

# 基础评分是必做项（2026-12-07 用户定稿）：UI 下拉不得出现「关闭」，后端把
# 0 视为非法并回落默认 10 分钟，cron 遇到旧配置残留的 0 也要照常登记 —— 三者
# 缺一，升级后就会出现「基础评分静默停跑」。
# 列表里的具体档位可以扩展（2026-12-20 加了 10 分钟），关键是必做、无 0。
if grep -q '\[3, 5, 10, 15, 20, 30, 40, 50, 60\], false' "$SJ" \
   && grep -q 'const ok_base = ' "$LP" \
   && grep -q 'if (!ok_base(base)) base = 10' "$LP" \
   && grep -q '基础评分是必做项' "$CRONSH"; then
	ok "base scoring cannot be turned off (UI has no Off, rpcd rejects 0, cron re-registers a legacy 0)"
else
	bad "base scoring still offers an Off state, or a legacy 0 would silently stop it"
fi

# 基础评分间隔是「循环时间」而不是整点时间（2026-12-09 用户澄清）：
# cron 每分钟调用轻量调度器，按上次完成/启动时间判断是否满 N 分钟；
# 否则 40/50 分钟在 cron 的 */40、*/50 下会变成每小时两次，间隔不均。
PERIODIC="$PKG/root/etc/homeproxy/scripts/score_periodic.sh"
if [ -f "$PERIODIC" ] \
   && grep -q 'score_update_interval' "$PERIODIC" \
   && grep -q '@.finished' "$PERIODIC" \
   && grep -q 'score_periodic.lock' "$PERIODIC" \
   && grep -q 'score_nodes.uc' "$PERIODIC" \
   && grep -q 'int \* 60' "$PERIODIC" \
   && grep -q 'score_periodic.sh' "$CRONSH" \
   && grep -qF '* * * * * sh $HP/scripts/score_periodic.sh' "$CRONSH"; then
	ok "base scoring uses a per-minute cycle scheduler, so 40/50-minute intervals stay true intervals"
else
	bad "base scoring still uses clock-aligned cron steps for 40/50-minute intervals"
fi

# 基础评分探测参数（2026-12-08 用户需求）：批大小 / 失败重试 / 单节点超时。
# UI、rpcd、scorer 三处的键名与默认值必须一致；scorer 必须真的按配置
# 分批并重试，否则界面改了参数也只是摆设。
if grep -q "g('score_probe_batch', '64')" "$LP" \
   && grep -q "g('score_probe_retry', '1')" "$LP" \
   && grep -q "g('score_probe_timeout', '2500')" "$LP" \
   && grep -q 's.score_probe_batch ?? 64' "$LP" \
   && grep -q 's.score_probe_retry ?? 1' "$LP" \
   && grep -q 's.score_probe_timeout ?? 2.5' "$LP" \
   && grep -q "uci.set('homeproxy', 'config', 'score_probe_batch'" "$LP" \
   && grep -q "uci.set('homeproxy', 'config', 'score_probe_retry'" "$LP" \
   && grep -q "uci.set('homeproxy', 'config', 'score_probe_timeout'" "$LP" \
   && grep -q 'function probe_settings()' "$SN" \
   && grep -q 'function batch_probe_chunked(' "$SN" \
   && grep -q 'probe_cfg.batch' "$SN" \
   && grep -q 'probe_cfg.retry, round_deadline' "$SN" \
   && grep -q '(m in batch)' "$SN" \
   && grep -q 'probe_cfg.timeout' "$SN" \
   && grep -q 'batch > 500' "$SN" \
   && grep -q 'probe_batch > 500' "$LP" \
   && grep -q "'max': '500'" "$SJ" \
   && grep -q 'Math.min(500, Math.max(1, parseInt(probeBatch.value, 10)' "$SJ" \
   && grep -q 'score_probe_batch: 64,' "$SJ" \
   && grep -q 'score_probe_retry: 1,' "$SJ" \
   && grep -q 'score_probe_timeout: 2500,' "$SJ" \
   && grep -q "_('Probe batch size')" "$SJ" \
   && grep -q "_('Failure retries')" "$SJ" \
   && grep -q "_('Probe timeout (s)')" "$SJ"; then
	ok "base probe parameters (batch / retries / timeout) are wired through UI + rpcd + scorer"
else
	bad "base probe parameters are missing in one of UI / rpcd / scorer"
fi

# 预计耗时（2026-12-08 用户需求）：基础分和速度分都要在各自设置组内显示，
# 并随批大小/重试/超时/线程/数据量/节点数实时重算，保存后也刷新。
if grep -q 'const baseEstimateEl' "$SJ" \
   && grep -q 'const speedEstimateEl' "$SJ" \
   && grep -q 'const refreshBaseEstimate' "$SJ" \
   && grep -q 'const refreshSpeedEstimate' "$SJ" \
   && grep -q 'const resolveTopology' "$SJ" \
   && grep -q 'estGroupCount \* 5' "$SJ" \
   && grep -q 'estNodeCount \* (t + 2)' "$SJ" \
   && grep -q 'Math.ceil(estNodeCount / batch)' "$SJ" \
   && grep -q '\[probeBatch, probeRetry, probeTimeout\].forEach' "$SJ" \
   && grep -q '\[timeout, threads, size\].forEach' "$SJ" \
   && [ "$(grep -c 'refreshBaseEstimate();' "$SJ")" -ge 3 ] \
   && [ "$(grep -c 'refreshSpeedEstimate();' "$SJ")" -ge 3 ] \
   && grep -q 'Estimated base score duration: %s' "$PKG/po/zh_Hans/homeproxy.po" \
   && grep -q 'Estimated speed score duration (max): %s' "$PKG/po/zh_Hans/homeproxy.po" \
   && grep -q 'about %d s' "$PKG/po/zh_Hans/homeproxy.po"; then
	ok "base/speed estimated durations are shown and refreshed with their inputs"
else
	bad "estimated durations are missing or not wired to inputs/translations"
fi

# 三个手动入口的语义必须严格区分（2026-12-07 用户定稿）：
#   立即全量评分 = 先测速再基础评分（score_full_update）
#   立即基础评分 = 只跑 score_group_update
#   立即速度评分 = 只跑 score_speed_update
# 后端 score_full_update 必须串行（`;` 而不是 `&&`），否则测速全部失败时
# 基础评分会被一起跳过，用户点了「全量」什么都没发生。
if grep -q 'score_full_update:' "$LP" \
   && grep -q 'score_group_update:' "$LP" \
   && grep -q 'score_speed_update:' "$LP" \
   && grep -q "tester + ' --manual >/dev/null 2>&1; '" "$LP" \
   && grep -q "method: 'score_full_update'" "$SJ" \
   && grep -q "wire(fullBtn, 'full')" "$SJ" \
   && grep -q "wire(baseBtn, 'base')" "$SJ" \
   && grep -q "wire(speedBtn, 'speed')" "$SJ"; then
	ok "three manual entry points: full (speed+base), base only, speed only"
else
	bad "the three manual score buttons are not wired to distinct RPCs"
fi

# 100 分拆成「基础分 90 + 速度分 10」（2026-12-07 用户定稿）。三个要点：
#   ① 基础质量分按 0.9 折算成 90 分制，速度分直接取评分器持久化的
#      speed_score（0~10，越快越高）；
#   ② 两段相加才是综合分，不再是「基础分满分 100 + 速度额外加分再截断」；
#   ③ 没有速度样本时 speed_score 为 null（面板显示「—」），不能当 0 分；
#   ④ 后端速度抵扣用 10/90，与面板「基础 90 + 速度 10」同权重，避免
#      「80+10=90」在面板并列、后端却输给「90+0」。
if grep -q 'base_sc = int(q \* 0.9 + 0.5)' "$LP" \
   && grep -q 'base_sc + (speed_sc ?? 0)' "$LP" \
   && grep -q 'const SPEED_MAX_PENALTY = 10.0 / 90.0' "$SN" \
   && grep -q 'st.speed_score = speed_score' "$SN" \
   && grep -q 'speed_score = int(10 \* ns + 0.5)' "$SN" \
   && grep -q 'Base %d/90 + speed %s/10 = %d/100' "$SJ" \
   && grep -q 'no sample' "$SJ"; then
	ok "scores split into base 90 + speed 10 = 100, with matching 10/90 speed weight"
else
	bad "score split is not base-90 + speed-10, or the speed weight is not 10/90"
fi

# 面板「上次基础评分」必须看 finished（只有真正做了基础探测才更新），
# 不能看 state.updated：--speed-only 也会刷新 updated，否则测速后重算会把
# 基础评分时间显示成刚刚。速度时间仍取 score_speed.json 的 updated。
if grep -qF 'const base_updated = int(state.finished ?? 0) || int(state.updated ?? 0);' "$LP" \
   && grep -qF 'updated: base_updated,' "$LP" \
   && ! grep -qF 'updated: state.updated ?? 0,' "$LP"; then
	ok "last base scoring time uses state.finished, so a speed-only run cannot fake it"
else
	bad "last base scoring time still uses state.updated and is refreshed by speed-only runs"
fi

# --speed-only 的边界：不探测、不做状态 GC、不刷新 finished/fingerprint，
# 否则下一轮 --reuse-fresh 会误以为刚做过基础评分而跳过。
if grep -qF '状态 GC 只属于基础评分' "$SN" \
   && grep -qF 'state.finished = time();' "$SN" \
   && grep -qF 'state.fingerprint = state_fp;' "$SN"; then
	ok "speed-only runs do not probe, GC state, or refresh the base-score fingerprint"
else
	bad "speed-only runs mutate base-score state (finished/fingerprint/GC)"
fi

# 业务失败日志游标与 quick 去重/单节点升级的关键实现不能回退。
#   · 游标只消费到最后一个完整换行，避免半行被吃掉；
#   · 同一节点被多个评分组共用时只探一次；
#   · 只有一个节点失败时不能按“系统性故障”退避，必须立即全量切换。
if grep -qF "const last_nl = rindex(data, '\\n');" "$SN" \
   && grep -qF 'state.biz_log = { ino: ino, off: data_off + last_nl + 1 };' "$SN" \
   && grep -qF 'const size_type = type(lst.size);' "$SN" \
   && grep -qF "(size_type !== 'int' && size_type !== 'double' && size_type !== 'number')" "$SN" \
   && grep -qF 'const ino = lst.inode ?? lst.ino ?? 0;' "$SN" \
   && grep -qF 'if (!~index(uniq_nodes, now))' "$SN" \
   && grep -qF 'const _enough = (_checked_n >= 2);' "$SN" \
   && grep -qF '_bn = _bn * math_pow(0.5, (now_ts - _bts) / BIZ_FAIL_DECAY);' "$SN"; then
	ok "log cursor, shared-node quick dedup, single-node escalation, and biz decay are intact"
else
	bad "a regression in log cursor / quick dedup / single-node escalation / biz decay"
fi

# 速度分及时并入排行与切换（2026-12-08 用户定稿）：
#   ① 有有效速度样本时，选优/切换一律用综合分 sc_rank，不再只比基础分；
#   ② 速度是**加分项**：compute_score 里 `sc -= SPEED_MAX_PENALTY * ns`，
#      越快成本越低、排名越高（旧模型只罚不奖，快节点反而输给没测速的）；
#   ③ 没有速度样本时退回纯基础分（与旧行为一致）——靠 active_has_speed 切换口径；
#   ④ 现任评分与选优同一口径（含速度），否则 "best" 和 "incumbent" 不在同一把尺子上；
#   ⑤ 手动测速（score_speed_update）完成后自动补跑一轮评分，排行即时更新，不用等 cron。
if grep -q 'let active_has_speed = (speed_n > 0);' "$SN" \
   && grep -q 'sc -= SPEED_MAX_PENALTY \* ns;' "$SN" \
   && grep -q 'const sc_rank = member_rank_score(st, speeds\[m\] ?? null, speed_ref, active_has_speed, now_ts);' "$SN" \
   && grep -q 'if (sc_rank < best_score)' "$SN" \
   && ! grep -q 'if (sc_base < best_score)' "$SN" \
   && grep -q 'member_rank_score(inc_st, speeds\[incumbent\] ?? null, speed_ref, active_has_speed, now_ts)' "$SN"; then
	ok "switching ranks by total score (base+speed, speed as a bonus) when speed samples exist, else by base score"
else
	bad "switching still ignores the speed score (or speed is still penalty-only)"
fi

# 速度抵扣必须在基础样本新鲜度回摆之后：否则测速跑完时基础样本已过去
# 19 分钟，首轮速度权重被打半折，下一轮基础评分又恢复满权重，排行会跳。
sn_decay_line=$(grep -nF 'sc = sc * w + 0.5 * (1 - w);' "$SN" | head -n1 | cut -d: -f1)
sn_speed_line=$(grep -nF 'sc -= SPEED_MAX_PENALTY * ns;' "$SN" | head -n1 | cut -d: -f1)
if [ -n "$sn_decay_line" ] && [ -n "$sn_speed_line" ] && [ "$sn_decay_line" -lt "$sn_speed_line" ]; then
	ok "speed weight is applied after base-sample freshness decay (not diluted by stale base probes)"
else
	bad "speed discount is applied before freshness decay and gets diluted by stale base samples"
fi

if grep -q 'score_speedtest.uc --manual' "$LP" \
   && grep -q 'score_nodes.uc >/dev/null 2>&1 ) &' "$LP"; then
	ok "a manual speed test is followed by a scoring round so the ranking updates immediately"
else
	bad "manual speed test does not re-score afterwards (ranking would wait for cron)"
fi

# 展示层（score_status / score_group_members）与评分器口径必须一致：
#   总分 = 基础分 + 速度分，逐节点相加；速度分取按组持久化的 speed_scores[组]。
#   不能再要求「全组可用成员都有速度样本」才计入——否则绝大多数组（总有个别
#   节点测速失败）永远显示不出速度分，出现「87+10 但总分仍是 87」的矛盾
#   （2026-12-08 237 现场）。
if grep -q 'sc = base_sc + (speed_sc ?? 0);' "$LP" \
   && grep -qF 'member_speed_score(members_state[x.name], tag)' "$LP" \
   && grep -qF 'member_speed_score(ms[x.name], tag)' "$LP" \
   && ! grep -q 'group_has_speed' "$LP" \
   && ! grep -q 'speed_pen' "$LP"; then
	ok "score total = base + speed per node (no all-members speed gate)"
else
	bad "score total still gates speed on the whole group / reads the removed speed_pen"
fi

# 共享节点的速度分必须按组持久化：同一节点在「香港」「全球」「亚洲」里的
# P90 锚不同，单一 st.speed_score 会被最后处理的组覆盖，面板显示与组内
# 排行不一致。评分器写 speed_scores[组]，展示层按当前组取；旧状态退回
# 单一 speed_score。
if grep -qF 'st.speed_scores[tag] = speed_score;' "$SN" \
   && grep -qF 'delete st.speed_scores[tag];' "$SN" \
   && grep -qF 'function member_speed_score(st, group)' "$LP" \
   && grep -qF 'return map[group] ?? null;' "$LP"; then
	ok "speed scores are stored and read per score group; legacy single value still falls back"
else
	bad "shared nodes overwrite each other's speed score (last group wins)"
fi

# 查看全部弹窗的同分排序（2026-12-08）：同为 0 分的失败节点里，
#   有 24h 内测速样本（近期可用）的必须排在「全挂且无速度」之前，否则
#   「半通+有速度」的蓝框行会沉到「100% 失败、无速度」的红框行后面。
if grep -q 'const _nowts = time();' "$LP" \
   && grep -q 'if (bf !== af) return bf - af;' "$LP" \
   && grep -q 'if (af === 1 && b.speed !== a.speed) return b.speed - a.speed;' "$LP"; then
	ok "failed (score 0) members with a fresh speed sample rank above dead, speed-less ones"
else
	bad "zero-score ordering still buries nodes that have a recent speed sample under dead ones"
fi

# 失败节点也要显示速度分（2026-12-08）：评分器对**所有**成员持久化 speed_score
#   （须在失败 continue 之前），展示层失败分支读取它显示「0+速度分」，不再一律
#   0+0；同时失败节点不得越过可用的 ok 节点（不能被 0+9 顶到能用节点前面）。
sn_ss_line=$(grep -nF 'st.speed_score = speed_score;' "$SN" | head -n1 | cut -d: -f1)
sn_skip_line=$(grep -nF 'if (!st || !st.ok || st.delay == null)' "$SN" | tail -n1 | cut -d: -f1)
if grep -qF 'const fssc = member_speed_score(members_state' "$LP" \
   && grep -qF 'const fssc = member_speed_score(ms' "$LP" \
   && grep -qF 'if (a.ok !== b.ok) return a.ok ? -1 : 1;' "$LP" \
   && grep -qF 'if (st && !st.ok && speed_score === 0)' "$SN" \
   && grep -qF 'member_speed_score(ms[x.name], tag) == null' "$LP" \
   && grep -qF 'x.has_speed = member_speed_score(ms[x.name], tag) != null;' "$LP" \
   && grep -qF 'if (bh !== ah) return bh - ah;' "$LP" \
   && grep -qF 'else if (ms[x.name]?.speed_tried)' "$LP" \
   && grep -qF 'else if (members_state[x.name]?.speed_tried)' "$LP" \
   && grep -qF 'st.speed_tried = (active.tried[m] ?? 0) ? 1 : 0;' "$SN" \
   && [ -n "$sn_ss_line" ] && [ -n "$sn_skip_line" ] && [ "$sn_ss_line" -lt "$sn_skip_line" ]; then
	ok "failed rows show their speed score (0+speed) and never outrank usable nodes"
else
	bad "failed rows still hard-code 0+0, reorder above usable nodes, or scorer skips speed for failed members"
fi

# 文案一致性（2026-12-08）：速度分已参与排行与切换，界面上不能再出现
# 「只影响排行 / 只参与展示 / 不影响切换」这类旧行为描述，避免误导用户。
if ! grep -qE 'ranking only|只影响排行|只参与排行|只参与排行与展示' "$SJ" \
   && ! grep -qE 'ranking only|只影响排行|只参与排行' "$PKG/po/zh_Hans/homeproxy.po" \
   && grep -q 'counted in ranking and switching when measured' "$SJ"; then
	ok "score UI copy reflects that the speed score now feeds ranking and switching"
else
	bad "stale score copy: speed still described as ranking-only / not affecting switching"
fi

# score_settings_set 的 args 必须用「空对象字面量」声明嵌套对象参数：
#   rpcd-mod-ucode 不认 'object' 这个类型名字符串，会退化成 String，于是前端
#   传 {"settings":{...}} 被 ubus 判 Invalid argument（result:[2]），保存永远
#   不落盘（0.4.63 实机 237：uci 里 5 个 score_* 键全空，cron 一直停在默认）。
#   正确写法参考 docker_rpc.uc 的 body: {}。这里锁死不回退。
if grep -q 'args: { settings: {} },' "$LP" \
   && ! grep -q "args: { settings: 'object' }," "$LP"; then
	ok "score_settings_set declares the settings arg as a real object (not the bogus 'object' type)"
else
	bad "score_settings_set arg type regression: nested object will be rejected by rpcd"
fi

# 保存结果必须显式校验 result===true：0.4.63/0.4.64 的前端把 RPC 失败也当成功，
# 页面显示「已保存，定时任务已更新」但 uci 里根本没有新值，用户无法判断是否落盘。
if grep -q 'r.result !== true' "$SJ" \
   && ! grep -q 'callSettingsSet(p), {}' "$SJ"; then
	ok "score settings save only reports success on an explicit result===true"
else
	bad "score settings save still reports success when the RPC fails"
fi

# writeHeaderFile() 的判空不能借用 homeproxy.uc 的 isEmpty()：rpcd 插件没有
# import 它，调用会抛 Reference error；score_status 的 try/catch 会把它吞成
# 「没有任何综合评分组」，于是页面上明明有评分组却显示空提示。
if ! grep -q 'if (isEmpty(path))' "$LP"; then
	ok "rpcd writeHeaderFile uses a native empty check (no unimported isEmpty())"
else
	bad "rpcd calls the unimported isEmpty() helper; every Clash API request dies and score cards stay empty"
fi

# 0.4.41（238 现场：OOM 杀 sing-box → 出站未就绪 → 评分器 --quick 检出大批失败
# → 触发全量 run 自激 → 单轮 3+ 分钟、crond 报 process already running 堆积 →
# CPU/磁盘打满 17 分钟 → uhttpd/sshd 抢不到调度、WebUI/SSH 应用层超时）。
# 两道防线：① 评分器系统性故障退避（run() 退避窗内直接返回 + quick_check 检出
# 高故障比时不触发全量、设 backoff_until）；② core_guard 给内核设 oom_score_adj。
if grep -q 'BACKOFF_SECS' "$SN" \
   && grep -q 'BACKOFF_FAIL_RATIO' "$SN" \
   && grep -q 'backoff_until' "$SN" \
   && grep -q '\[backoff\]' "$SN" \
   && grep -q 'return false;' "$SN"; then
	ok "scorer backs off on systematic-outage (stops the OOM-then-full-score self-amplification)"
else
	bad "scorer lacks systematic-outage backoff: a mass failure still triggers a full scoring storm"
fi

# 0.4.42：退避判据自适应化——旧「≥5 且 ≥60%」在 7 节点设备上 3~4 个瞬抖即误触发，
# 且写死绝对数在小设备（≤4 组）永远够不到 → 保护静默失效。改为：
# ① 全崩 bad_n==checked_n 任意规模都触发；② 稳态 ≥6 且 ≥75%；
# ③ 刚重启（内核年龄<300s）放宽到 ≥50%；④ 退避窗内比例回落立即早解除。
if grep -q 'core_age_secs' "$SN" \
   && grep -q 'BACKOFF_YOUNG_CORE_SECS' "$SN" \
   && grep -q 'BACKOFF_YOUNG_RATIO' "$SN" \
   && grep -q '_bad_n == _checked_n' "$SN" \
   && grep -q '提前解除退避' "$SN"; then
	ok "scorer backoff is adaptive (all-down any scale + 75% steady + 50% on fresh core + early release)"
else
	bad "scorer backoff is not adaptive: fixed thresholds misfire on small devices / short node counts"
fi

# 2026-12-19 237 现场：所有评分组的当前节点都指向已过期的 LX，quick 把
# 6/7 判成系统性故障并退避；旧代码只在 recheck 为真时才试排行候选，退避
# 反而挡住了唯一能恢复的切换（候选 iKuuu 实测 177ms 可用），形成死锁。
# 退避判定为 false 时也必须用 quick_failures 试候选：全部切走就提前解除
# 退避；仍有未解决才维持退避且不触发全量评分。
if grep -q 'const fallback = length(quick_failures)' "$SN" \
   && grep -q '维持系统性故障退避' "$SN" \
   && grep -q '排行候选已切换成功，提前解除系统性故障退避' "$SN" \
   && grep -q '已有排行候选切换成功，出站可用' "$SN" \
   && grep -q '触发全量评分处理剩余' "$SN"; then
	ok "quick failover still tries ranked candidates during backoff (one dead airport cannot deadlock the switch)"
else
	bad "quick failover skips candidates during backoff: a single dead airport keeps every group pinned and blocks recovery"
fi

# ① 退避连续未解决轮数封顶：没有历史候选的组若永远切不走，退避每 3 分钟
#    重设一次就把全量评分永久挡住，第 4 名以后/未采样节点永远没有实测机会。
# ② 年轻内核的「提前解除」与「重新进入」判据必须互斥：早期实现只排除
#    all_down/massive，漏掉 _young_hit，导致同一轮先清后退、持久化与日志相反。
if grep -q 'QUICK_BACKOFF_MAX_ROUNDS' "$SN" \
   && grep -q 'backoff_stuck_rounds' "$SN" \
   && grep -q 'stuck_rounds' "$SN" \
   && grep -q '放行一次全量评分给未采样节点实测机会' "$SN" \
   && grep -q '_young_hit0' "$SN" \
   && grep -q '!_all_down0 && !_massive0 && !_young_hit0' "$SN"; then
	ok "backoff releases after repeated unresolvable rounds and its early-release test excludes the young-core trigger"
else
	bad "backoff can persist forever on groups with no candidates, or the young-core early-release test contradicts the re-entry test"
fi

# 全部恢复（bad_n=0）也属于「故障比例回落」，必须能提前解除已有退避；
# 进入退避仍要求至少一个故障节点，不能在全健康时重新进入。
if grep -qF 'if (_checked_n > 0) {' "$SN" \
   && grep -qF 'if (_bad_n > 0 && (_all_down || _massive || _young_hit)) {' "$SN" \
   && ! grep -qF 'if (_checked_n > 0 && _bad_n > 0) {' "$SN"; then
	ok "backoff early release also runs when every current node is healthy"
else
	bad "a fully healthy quick round still cannot release an existing backoff"
fi

# 完整评分的普通切换与无可用成员兜底都以 API rc==0 为成功门槛；
# 失败不得进入切换统计、冷却或 changes 汇总。
if grep -qF "'[切换失败] %s：%s -> %s（rc=%d），不记录切换与冷却'" "$SN" \
   && grep -qF 'if (rc == 0) {' "$SN" \
   && grep -qF "'[fallback] %s 切到兜底出站 %s 失败（rc=%d）'" "$SN"; then
	ok "full scoring records switches and fallback changes only after a successful Clash API update"
else
	bad "full scoring can report a failed Clash API switch as a successful change"
fi

# 只有准备切换时才复测陈旧挑战者；复测失败必须释放组锁并跳过本次切换，
# 不能写切换统计，也不能凭旧样本直接 api_put。
if grep -qF 'now_ts - (best_st.ts ?? 0) >= DELAY_FRESH' "$SN" \
   && grep -qF 'probe_member(best_tag, QUICK_PROBE_TIMEOUT_MS)' "$SN" \
   && grep -qF 'quick_probe_bad(best_st, confirm_delay)' "$SN" \
   && grep -qF '的陈旧样本复测未通过' "$SN" \
   && grep -qF '陈旧样本复测通过' "$SN"; then
	ok "a stale switch challenger is reverified and rejected when the confirmation probe fails"
else
	bad "full scoring can still switch to a stale challenger without a successful confirmation probe"
fi

CG="$PKG/root/etc/homeproxy/scripts/core_guard.sh"
if grep -q 'oom_score_adj' "$CG" \
   && grep -q 'protect_core_from_oom' "$CG" \
   && grep -q 'OOM_ADJUST' "$CG"; then
	ok "core_guard protects the core with a negative oom_score_adj (survives OOM on low-RAM boxes)"
else
	bad "core_guard does not lower the core's oom_score_adj: OOM still kills sing-box first"
fi

# 方案 D（2026-11-21，237 现场根因链）：
#   ① 原 `type: 'remote'` 直连原始订阅 → 内核自解析，节点名带「机场名/」前缀，
#      provider 结构体无任何过滤字段，机场「❗如果只显示此节点|0.1x」等提示节点
#      直达 /proxies；且 vmess 把节点名编码在链接体内 base64-JSON 的 ps 字段
#      （没有 #fragment），只按 # 过滤会全部漏掉（237 实测 4 个漏网）。
#   ② 改 `type: 'local'` 能过滤干净，但 local **不解析 userinfo 首行**、
#      不产出 subscriptionInfo → 面板流量/到期全空（237 实测）。
#   ③ 定稿：**remote + 本机回环镜像 url**——镜像由 filter_sub.uc 过滤并保留
#      userinfo 首行，内核既拿到过滤后节点，又能解析出完整流量信息。
UPD="$PKG/root/etc/homeproxy/scripts/update_subscriptions.uc"

# ucode 的函数声明不像 JavaScript 那样整体提升：url_log_label 必须先定义再被
# fetch_with_dns_retry 调用，否则真实错误路径抛
# `access to undeclared variable url_log_label`，整轮订阅更新失败（235 实测）。
url_def_line=$(grep -n '^function url_log_label' "$UPD" | head -1 | cut -d: -f1)
url_use_line=$(grep -n 'url_log_label(url)' "$UPD" | awk -F: -v d="$url_def_line" '$1 != d { print $1; exit }')
if [ -n "$url_def_line" ] && [ -n "$url_use_line" ] && [ "$url_def_line" -lt "$url_use_line" ]; then
	ok "url_log_label is defined before its first use (ucode has no function hoisting)"
else
	bad "url_log_label is used before its definition: subscription retry path dies at runtime"
fi

# 同一类前向引用（0.4.52 现场）：parse_yaml_value 调用后定义的
# parse_yaml_inline_object；iKuuu 的 Clash YAML 含 `{name: ..., ...}` 行，
# ucode 抛 access to undeclared variable，整轮订阅更新在最后一家机场前中止。
if ! grep -q 'parse_yaml_inline_object' "$UPD" \
   && awk '/^function parse_yaml_value\(/,/^}/' "$UPD" | grep -q 'obj\[kv.key\] = parse_yaml_value(kv.value)'; then
	ok "inline YAML maps are parsed without a forward function reference"
else
	bad "parse_yaml_value references a later-defined helper: inline-map YAML aborts the update"
fi

# 同一个坑（2026-12-25 现场）：独立 APK 不带 homeproxy-native，格式识别和节点解析
# 会分别回退到 detect_format_legacy_ucode / parse_nodes_legacy_ucode。这两个函数
# 如果排在各自包装函数之后，ucode 在调用时直接抛 access to undeclared variable，
# 整轮订阅更新失败（错误日志就是 Reference error: access to undeclared variable
# detect_format_legacy_ucode）。legacy 实现必须在包装函数之前定义。
for pair in \
	detect_format_legacy_ucode:detect_subscription_format \
	parse_nodes_legacy_ucode:parse_subscription_nodes
do
	legacy=${pair%%:*}
	wrapper=${pair##*:}
	legacy_line=$(grep -n "^function $legacy(" "$UPD" | head -1 | cut -d: -f1)
	wrapper_line=$(grep -n "^function $wrapper(" "$UPD" | head -1 | cut -d: -f1)
	if [ -n "$legacy_line" ] && [ -n "$wrapper_line" ] && [ "$legacy_line" -lt "$wrapper_line" ]; then
		ok "$legacy is defined before $wrapper (native fallback survives a missing helper)"
	else
		bad "$legacy is defined after $wrapper: subscription update dies with access to undeclared variable when homeproxy-native is missing"
	fi
done

if grep -q "type: 'remote'" "$GC" \
   && grep -q 'url: provider_mirror_url(group_hash)' "$GC" \
   && ! grep -q 'url: mirror_ready ? provider_mirror_url(group_hash) : url' "$GC" \
   && grep -q 'initial_path: provider_seed_path(group_hash)' "$GC"; then
	ok "native providers are remote, pointed at the loopback filtered mirror (traffic info survives)"
else
	bad "native providers are not mirror-backed remote (either unfiltered nodes or no traffic info)"
fi

# 抓取持续失败的机场仍要显示旧节点，但镜像缺失时绝不能回退原始订阅：
# 237 LX 种子有 41 个旧节点，原始地址只返回 2 个「过期/续费」提示，内核后台
# 刷新后旧节点全被替换。改为校验镜像内容，无效就从过滤后的旧种子补镜像。
if grep -q 'let mirror_ready = provider_content_has_nodes(provider_mirror_path(group_hash))' "$GC" \
   && grep -q 'let seed_ready = provider_content_has_nodes(provider_seed_path(group_hash))' "$GC" \
   && grep -q 'function rebuild_provider_seed_from_uci' "$GC" \
   && grep -q 'function provider_mirror_from_seed' "$GC" \
   && grep -q 'mirror_ready = provider_mirror_from_seed(group_hash)' "$GC" \
   && grep -q 'seed_ready = rebuild_provider_seed_from_uci(group_hash)' "$GC" \
   && grep -q 'provider_content_has_nodes(tmp_path)' "$GC" \
   && grep -q 'if (!mirror_ready || !seed_ready)' "$GC"; then
	ok "a fetch-failing airport reuses its filtered seed as a loopback mirror instead of exposing the original URL"
else
	bad "a missing provider mirror either hides kept nodes or falls back to the unfiltered original subscription"
fi

# 护栏：cache_file 关只跳过 remote 订阅 provider（自建节点是 inline，不读
# initial_path，照常下发）；机场无节点仍不下发 remote provider。
# （「镜像文件不存在」不再单独构成跳过条件：镜像缺失但旧种子可用时会兜底下发，
#   见上一条；镜像与种子都无节点时下面的 content_has_nodes 校验会拦住。）
if grep -q "if (cache_file_enabled === '0')" "$GC" \
   && grep -q 'if (!has_nodes)' "$GC"; then
	ok "cache_file off skips only remote providers; inline self-built stays"
else
	bad "a remote provider can still be emitted in a state the kernel rejects fatally"
fi

# 0.4.40（238 现场根因）：只有「uci 有节点 + 镜像文件存在」还不够——
# 订阅抓取失败时旧节点被 kept（uci 仍有节点），而镜像/种子文件可能已被
# 写坏/清空，内核加载 provider 报 `no servers found` 后**整个 sing-box 退出**，
# core_guard 再 stop 掉服务 → 整夜宕机。故下发前必须校验文件内容本身含节点。
if grep -q 'function provider_content_has_nodes' "$GC" \
   && grep -q 'provider_content_has_nodes(provider_mirror_path(group_hash))' "$GC" \
   && grep -q 'provider_content_has_nodes(provider_seed_path(group_hash))' "$GC"; then
	ok "a provider is only emitted when its seed/mirror file actually contains parseable nodes"
else
	bad "a broken/empty seed can still be emitted, killing the whole core with 'no servers found'"
fi

# provider 内容校验曾只认 `://`；iKuuu 的 Clash YAML 经 filter_sub base64 包装后
# 没有 `://`，UCI 里已有 39 个节点，provider 仍被跳过，面板只剩 4 家机场。
if grep -q 'function provider_text_has_nodes' "$GC" \
   && grep -q 'in_proxies' "$GC" \
   && grep -q '"outbounds"' "$GC" \
   && grep -q '"servers"' "$GC"; then
	ok "provider content guard also recognizes Clash YAML and sing-box/SIP008 JSON"
else
	bad "provider content guard only recognizes :// lists: YAML/JSON providers silently disappear"
fi

# ── 订阅更新：机场侧 403/401/451 与本地网络故障区分（0.4.53 现场） ──────────
# LY 机场按出口 IP 风控，直连/代理都 403。旧日志只写 `exit=22 … error: 403`，
# 与 DNS 失败/证书错误无法区分，用户会去查本地网络（方向错）。必须有一个
# 专门的判定函数把「机场拒绝访问」单独标出来。
if grep -q 'function rejected_by_airport' "$UPD" \
   && grep -q 'rejected by airport' "$UPD" \
   && grep -q 'error: (401|403|451)' "$UPD"; then
	ok "airport-side 401/403/451 rejections are labelled distinctly from network failures"
else
	bad "403/451 from the airport still looks like a generic network failure"
fi

# ── 订阅更新：kept 的机场带上次成功时间（0.4.53 现场） ──────────────────────
# 机场按时间窗/出口 IP 拦时，只看 (kept) 判断不出「刚失败一次」还是「几天没
# 成功、数据早过期」。汇总行要带上次成功的时间或 never succeeded。
if grep -q "kept, last success" "$UPD" \
   && grep -q "kept, never succeeded" "$UPD"; then
	ok "kept subscriptions report their last successful update time (staleness visible)"
else
	bad "kept subscriptions give no staleness hint: cannot tell a fresh failure from days-stale data"
fi

# ── 订阅更新：正文 MD5 未变则跳过解析，但手动触发必须强制真抓（0.4.53） ──────
# 借鉴 Passwall 的「没有变化，无需更新」：定时任务/自动拉取每轮不必把同内容的
# 正文重新解析、逐节点 diff、重写 uci。但手动/面板按钮点了必须看到刷新，否则
# 用户以为坏了 —— 对应 Passwall 的 `not manual_sub` 守卫。
if grep -q 'function write_body_md5' "$UPD" \
   && grep -q 'function read_body_md5' "$UPD" \
   && grep -q 'read_body_md5(groupHash) === body_md5' "$UPD" \
   && grep -q 'const manual_trigger = (provider_update_trigger || match(cli_source, /手动/))' "$UPD"; then
	ok "unchanged subscription bodies skip re-parsing, but manual/panel triggers always re-fetch"
else
	bad "body-MD5 skip missing, or a manual trigger could be skipped (button appears to do nothing)"
fi

# 「全部正文未变化」必须算成功，不能落到 no-valid-node 的失败分支返回 false
# （否则界面误报失败、cron 记 rc≠0）。
if grep -q 'unchanged > 0 && failed === 0' "$UPD"; then
	ok "an all-unchanged round is treated as success, not as a fetch failure"
else
	bad "an all-unchanged round can be misreported as 'no valid node found' failure"
fi

# 分母必须是订阅总数，不能是 succeeded+failed（未变化的机场两边都不计）。
if grep -q 'const total_subs = length(subscription_urls)' "$UPD" \
   && grep -q 'succeeded, total_subs, failed' "$UPD"; then
	ok "update summary counts unchanged airports in the denominator (total, not succeeded+failed)"
else
	bad "update summary denominator excludes unchanged airports: 'X of Y' undercounts"
fi

# 防回归：get_outbound() 的策略组类型枚举必须包含 score。
# 漏掉 'score' 的现场后果（238，2026-11-22）：routing_node node='score' 的组
# （如「亚洲自动」）作为 routing_rule.outbound 时，get_outbound 会把 'score'
# 当段名去找 tag、取不到、最终被 dangling 兜底改成 direct-out —— 规则明明选了
# 代理组，实际却走直连，且没有任何报错。这类「枚举漏一项 → 静默降级」的 bug
# 极难从 UI 发现，必须有断言守着。
if grep -q "node in \['urltest', 'selector', 'score'\]" "$GC"; then
	ok "get_outbound resolves score policy groups (no silent direct-out downgrade)"
else
	bad "get_outbound's policy-group type list omits 'score': rules targeting score groups silently become direct-out"
fi

# ── 综合评分：业务失败观测（可用性 ≠ 可达性）─────────────────────────────────
# 204 探测只能判「能连」，看不出「连上但目标跑不通」的假活节点。honk 的 Score
# 靠真实业务观测识别这类节点；本插件用内核日志里点名 outbound 的 WARN/ERROR 补
# 这一维。两处必须同时成立，否则要么读错文件（读到插件日志恒空）、要么没有罚分：
#   ① 数据源必须是内核日志 sing-box-c.log（不是插件日志 homeproxy.log）；
#   ② 归因必须用 `[tag]` 精确锚定成员标签（238 实测：真实日志是
#      `outbound/<协议>[<节点tag>]`，抓 outbound/ 后第一段只会拿到协议名
#      hysteria2 —— 旧写法实测命中 0 个真实节点，等于功能不存在）；
#   ③ compute_score 里要有 biz_n/biz_ts 驱动的、按 BIZ_FAIL_MAX_COUNT 封顶 +
#      BIZ_FAIL_DECAY 时间衰减的惩罚项。三处缺一即“看着有、实际不工作”。
if grep -q "const CORE_LOG_FILE = RUN_DIR + '/sing-box-c.log'" "$SN" \
   && grep -q 'function read_core_log_new' "$SN" \
   && grep -q 'function count_business_failures' "$SN" \
   && grep -qF "index(line, '[' + tag + ']')" "$SN"; then
	ok "scorer observes business failures from the core log, attributing by [tag] (real outbound/<proto>[<tag>] format)"
else
	bad "business-failure observation missing / wrong log / parses protocol name instead of node tag (238: hits 0 real nodes)"
fi

if grep -q 'st.biz_n' "$SN" && grep -q 'st.biz_ts' "$SN" \
   && grep -q 'BIZ_FAIL_MAX_COUNT' "$SN" && grep -q 'BIZ_FAIL_DECAY' "$SN"; then
	ok "business failures are capped (BIZ_FAIL_MAX_COUNT) and time-decayed (BIZ_FAIL_DECAY), never a single-ERROR veto"
else
	bad "business-failure penalty is missing its cap/decay (one unrelated ERROR could veto a good node)"
fi

# ── 综合评分：显式故障兜底（对齐 honk 的 final，默认不偷偷直连）─────────────
# 全组成员都不可用时，默认 keep 维持现状、绝不自动直连（避免流量泄漏）；
# 配了 score_fallback 才切 direct/block/指定组，且兜底 tag 必须作为 selector
# 成员下发（否则 PUT 被静默忽略）。三处缺一不可：生成器追加成员、评分器 PUT、
# 客户端 UI 选项。
if grep -q "score_fallback" "$GC" \
   && grep -q "score_fb === 'direct'" "$GC" \
   && grep -q 'function score_fallback_outbound' "$SN" \
   && grep -q "\[fallback\]" "$SN"; then
	ok "score groups fall back explicitly (keep/direct/block/group); keep never auto-connects direct"
else
	bad "explicit score fallback missing: a dead group could silently leak to direct, or never falls back"
fi

if grep -q "option(form.ListValue, 'score_fallback'" "$PKG/htdocs/luci-static/resources/view/homeproxy/client.js"; then
	ok "client exposes the score fallback selector (keep/direct/block/groups)"
else
	bad "client has no score_fallback field: the generator/scorer option is unreachable from the UI"
fi

# ── 综合评分：切换回切统计（对齐 honk 的 switchFlap）────────────────────────
# 防抖不止 tolerance：还要统计「A→B→A」往返，回切 ≥2 次时告警，便于发现阈值/
# 权重需要调整。state.flap 持久化，日志里同时打出 switches/flap 计数。
if grep -q 'state.flap' "$SN" && grep -q 'fg.flap' "$SN" && grep -q 'flap-warn' "$SN"; then
	ok "scorer tracks switch-flap (A→B→A) per group and warns after repeated flapping"
else
	bad "switch-flap tracking missing: repeated A↔B switching goes unnoticed"
fi

# ── 综合评分：业务可靠性 = 30 分钟半衰期的近期加权失败率（非瞬时延迟）─────────
# 旧口径 loss = fail_cnt/(ok_cnt+fail_cnt) 是全生命周期等权比：两个月前的一串
# 失败会永远拖累早已好转的节点，也体现不出「最近是否稳定」。新口径用
# reliability_loss()：rel_ok/rel_fail 按 HALF_LIFE(30min) 半衰期衰减后再比，
# 近期成败占主导、旧战绩自然淡出；有效样本不足时退回全期计数比（冷启动平滑）。
# 三处必须同时成立，否则要么函数没接进 compute_score、要么累计没在探测时更新。
if grep -q 'function reliability_loss' "$SN" \
   && grep -q 'loss = reliability_loss(st, now_ts)' "$SN" \
   && grep -q 'st.rel_ok' "$SN" && grep -q 'st.rel_fail' "$SN" \
   && grep -q 'math_pow(0.5, (now_ts - rls) / HALF_LIFE)' "$SN"; then
	ok "loss is a 30-min half-life weighted business reliability (recency, not lifetime counts)"
else
	bad "business reliability still lifetime-count loss: an old recovered failure penalizes forever"
fi

if grep -q 'compute_score(st, speeds\[m\] ?? null, speed_ref, now_ts)' "$SN" \
   && grep -q 'compute_score(st, null, 0, now_ts)' "$SN" \
   && grep -q 'member_rank_score(inc_st, speeds\[incumbent\] ?? null, speed_ref, active_has_speed, now_ts)' "$SN" \
   && grep -q 'compute_score(st, speed, speed_ref, now_ts)' "$SN"; then
	ok "base, speed and incumbent scoring paths all pass now_ts (reliability decay is time-aware)"
else
	bad "a scoring path omits now_ts: reliability decay would use a wrong age"
fi

# 种子路径必须两边逐字一致，否则内核找不到种子 → 启动同步拉取 → 机场不可达即 FATAL。
if grep -q "sprintf('%s/providers/%s.sub', HP_DIR, group_hash)" "$GC" \
   && grep -q "sprintf('%s/%s.sub', dir, group_hash)" "$UPD" \
   && grep -q "const dir = HP_DIR + '/providers'" "$UPD"; then
	ok "the generator and the updater agree on the provider seed path"
else
	bad "provider seed path differs between generator and updater (the kernel would find no seed)"
fi

if grep -q 'write_provider_seed(groupHash, res, subscription_info)' "$UPD"; then
	ok "a successful subscription update seeds the provider cache"
else
	bad "the updater never writes the provider seed, so providers can never appear"
fi

# 种子必须写「过滤后的正文」（与镜像同一条 filter_sub.uc 命令）：此前写原始
# 正文，uci 39 个、种子 46 个，provider 面板照常显示被拉黑的「免费-日本」。
if grep -q 'function filtered_seed_body' "$UPD" \
   && grep -q 'ucode -S filter_sub.uc' "$UPD" \
   && grep -q 'filtered.empty' "$UPD" \
   && grep -q 'body = filtered.body' "$UPD" \
   && ! grep -q '原样交给内核使用' "$UPD"; then
	ok "provider seeds are written from the keyword-filtered body (same helper as the mirror)"
else
	bad "provider seeds still store raw subscription bodies: the provider panel ignores the blacklist"
fi

# 关键词/模式改了必须让「正文未变化」指纹失效，否则非手动触发永远沿用旧过滤结果。
if grep -q 'function subscription_body_fingerprint' "$UPD" \
   && grep -q '#hp-filter=' "$UPD" \
   && grep -q 'const body_md5 = subscription_body_fingerprint(res)' "$UPD"; then
	ok "the unchanged-body fingerprint includes the filter config (keyword edits take effect next run)"
else
	bad "body fingerprint ignores filter keywords: editing the blacklist does nothing until the body changes"
fi

# 日志里的「%d 个节点」只数 proxies 段：proxy-groups 也是 `- {name: …}`，
# iKuuu 46+11 曾被报成 57，看起来像「多出一批节点没过滤」。
if awk '/Clash \/ mihomo YAML/,/return \{ format: .clash-yaml./' "$UPD" | grep -q 'in_proxies'; then
	ok "clash-yaml node count stops at the proxies section (proxy-groups are not nodes)"
else
	bad "clash-yaml node count scans the whole file: proxy-groups inflate the reported node total"
fi

# 种子首行必须是 `upload=..;download=..;total=..;expire=..`：
# 内核 provider/remote.go 的 decodeContent → parseInfo 只从「内容首行」还原
# 流量/到期（bbolt 的 SavedBinary 并不存 subscriptionInfo）。不写首行 →
# 每次重启供应商页的流量全变 0（237 现场实测：LX/PKM/SNY 重启后全 0）。
if grep -q 'function provider_seed_info_line' "$UPD" \
   && grep -q "'upload', 'download', 'total', 'expire'" "$UPD" \
   && grep -qF 'info_line ? info_line +' "$UPD" \
   && grep -q 'length(payload)' "$UPD"; then
	ok "provider seeds carry a subscription-info first line so traffic survives restarts"
else
	bad "provider seeds lack the info first line: subscriptionInfo resets to 0 on every restart"
fi

# 首行必须来自「合并后」的信息：很多机场只有带 Clash Meta UA 的第二次请求才返回
# subscription-userinfo，用第一次的头写种子会写不出首行（237 现场 LX/PKM/SNY）。
seed_ln=$(grep -n 'write_provider_seed(groupHash, res, subscription_info)' "$UPD" | head -1 | cut -d: -f1)
info_ln=$(grep -n 'subscription_info.updated_at = getTime()' "$UPD" | head -1 | cut -d: -f1)
if [ -n "$seed_ln" ] && [ -n "$info_ln" ] && [ "$seed_ln" -gt "$info_ln" ]; then
	ok "the seed is written after the user info has been merged (no zeros on restart)"
else
	bad "the seed is written before the merged user info is available; restarts would show 0"
fi

# 显式 detour 到「空 direct」会被内核拒绝（common/dialer/detour.go:64），
# 因此 provider 不得再下发 http_client。判据只看 providers 的 push 块
# （rule_set 的 http_client 引用 config.http_clients 的 tag，与本条无关；
#  注释里记录该坑的示例文本也不能误判）。
if ! sed -n '/push(providers, {/,/^\t\t});/p' "$GC" | grep -qE '^[[:space:]]+http_client[[:space:]]*:'; then
	ok "providers do not set an http_client detour (an empty direct detour is rejected by the kernel)"
else
	bad "providers still set http_client: 'detour to an empty direct outbound makes no sense'"
fi

# 补丁是手写的 unified diff：往 + 区加了行却忘了改 hunk 头，git apply 会报
# "corrupt patch"，本地看不出任何问题，等 CI 编译才炸。
if "$PY" "$ROOT/tools/tests/patch_hunks.py" "$ROOT"/tools/sing-box-patches/*.patch >"$WORK/hunks.out" 2>&1; then
	ok "patch hunk headers match their contents ($(tail -1 "$WORK/hunks.out"))"
else
	bad "$(grep -m1 FAIL "$WORK/hunks.out" || tail -1 "$WORK/hunks.out")"
fi

# 定时更新（cron → update_crond.sh → update_subscriptions.uc）必须在主日志里
# 留下可检索的痕迹，否则「到点了到底跑没跑」只能靠猜。
CRON="$PKG/root/etc/homeproxy/scripts/update_crond.sh"
if grep -q '^export PATH=' "$CRON"; then
	ok "update_crond.sh exports a usable PATH (cron has no login shell)"
else
	bad "update_crond.sh relies on cron's minimal PATH (curl/md5sum may be missing)"
fi

if grep -q '\[SCHEDULE\]' "$CRON" && grep -q '定时任务开始' "$CRON" && grep -q '定时任务结束' "$CRON"; then
	ok "update_crond.sh brackets a scheduled run with [SCHEDULE] lines"
else
	bad "update_crond.sh leaves no trace in the main log when cron fires"
fi

if grep -q 'ucode "$SCRIPTS_DIR/update_subscriptions.uc"' "$CRON"; then
	ok "update_crond.sh invokes the subscription updater through ucode"
else
	bad "update_crond.sh execs update_subscriptions.uc directly (silent Permission denied under cron)"
fi

if grep -q 'schedule-run' "$CRON" && grep -q "schedule-run" "$PKG/root/etc/homeproxy/scripts/update_subscriptions.uc"; then
	ok "scheduled runs are tagged so the log can tell cron from a manual click"
else
	bad "the subscription updater cannot tell a scheduled run from a manual one"
fi

SUB_UC="$PKG/root/etc/homeproxy/scripts/update_subscriptions.uc"

# ── ACL 里声明了 "exec" 的脚本，必须真的可执行 ──────────────────────────────
# 0.2.4–0.2.6 的「更新 N 个订阅」按钮是 fs.exec_direct('/etc/homeproxy/scripts/
# update_subscriptions.uc', [...]) —— 直接把脚本当可执行文件交给 rpcd。而
# rpcd 的 file.exec 是 fork + execv：文件没有可执行位时 execv 失败 EACCES，
# 但 **ubus 调用本身仍然成功**（返回 code 127 + stderr），前端拿到的是
# resolve 而不是 reject，于是只走 location.reload()，屏幕上一个字都不报。
# 现场表现就是「点了按钮，转一会儿，页面刷新，节点其实没更新」。
# 0.2.7 起按钮改走 rpcd 的 subscription_update（后台脱管，不再 exec 这个
# 文件），但执行位仍然要保留：update_subscriptions_async.sh 在环境里没有
# ucode 时会退化成直接执行它。两道保险都不许丢。
# git 索引里记的 mode 就是打包后的 mode（luci.mk 用 cp -p 保留）。
ACL_JSON="$PKG/root/usr/share/rpcd/acl.d/luci-app-homeproxy.json"
if git -C "$ROOT" rev-parse --git-dir >/dev/null 2>&1; then
	SUB_MODE=$(git -C "$ROOT" ls-files -s luci-app-homeproxy/root/etc/homeproxy/scripts/update_subscriptions.uc 2>/dev/null | cut -d' ' -f1)
	if grep -q 'update_subscriptions\.uc": \[ "exec" \]' "$ACL_JSON" 2>/dev/null \
	   && [ "$SUB_MODE" = "100755" ]; then
		ok "the subscription updater carries the exec bit that its ACL entry promises"
	else
		bad "the ACL grants exec on update_subscriptions.uc but git records mode ${SUB_MODE:-unknown}: rpcd's execv hits EACCES, the ubus call still succeeds, and the button silently does nothing"
	fi
fi

if grep -q '订阅更新开始：来源' "$SUB_UC" && grep -q '订阅更新完成' "$SUB_UC"; then
	ok "update_subscriptions.uc logs a readable start/finish banner"
else
	bad "update_subscriptions.uc logs neither a start nor a finish banner"
fi

# 每个订阅必须留下「按协议的解析明细」（Node types from <url>: vless=N ...）。
# 0.2.03 现场：「某个协议整批拉不到」时，日志只有「拿到 M 行、解析出 N 个」，
# 谁都看不出是没解析出来还是被过滤了，最后只能一轮一轮装机数 uci 反推。
if grep -q "的节点类型：%s" "$SUB_UC" && grep -q 'type_tally' "$SUB_UC"; then
	ok "update_subscriptions.uc logs a per-protocol parse breakdown for every subscription"
else
	bad "no per-protocol parse breakdown: a whole protocol can vanish without a trace"
fi

# 抓不到正文时必须留下「为什么」（exit code / 字节数 / stderr 首段）。
# 0.2.03 现场：五个订阅在 25 秒内全部失败，日志里只有五行
# `Failed to fetch resources from <url>.`，DNS 失败、TLS 失败、服务器 4xx
# 被 curl -f 吞掉正文、环境里没有下载器（127）四种情况长得一模一样，
# 只能让用户在设备上手动重敲 curl 才能反推 —— 排查纪律 §8：诊断内建。
if grep -q 'exit=%d, bytes=%d, stderr=%s' "$SUB_UC" \
   && grep -q 'response\.exitcode' "$SUB_UC" \
   && grep -q 'size: output\.size' "$PKG/root/etc/homeproxy/scripts/homeproxy.uc"; then
	ok "a failed fetch records exit code, byte count and stderr"
else
	bad "a failed fetch is still a bare 'Failed to fetch': DNS/TLS/4xx/127 are indistinguishable"
fi

# 「通过代理更新订阅」必须真的生效，且顺序是**直连优先、失败才走代理**。
# 0.2.4 之前它是**死开关**：界面上有这一项，但脚本只把 via_proxy 拼进日志
# 文案（`手动（经代理）`），全项目没有一处为它设 http_proxy 或传 -x，勾上和
# 不勾完全一样。而用户现场正是「5 个订阅里 4 个要海外网络」，这条需求一直没
# 被满足。开发中先做过「先代理、失败回退直连」，0.2.4 首发前把顺序反过来：
# 节点全坏时「先代理」等于每条订阅都先撞一次坏节点，而节点坏掉恰恰是最需要
# 重新拉订阅的时候（homeproxy_output_redir 会劫持路由器自身出站）——死锁。
# 要求：① via_proxy=1 时走本地 mixed 入口（infra.mixed_port，现场 5330；
#          mixed-in 在 generate_client.uc 里是无条件创建的，无认证）；
#       ② **直连这一跳先发**，它的调用不带 proxy 参数；拿不到正文才用代理
#           重试（海外机场直连不通就是走这条路）；
#       ③ 两跳都失败时，失败原因要能分别看见，不能只剩一行 `Failed to fetch`；
#       ④ 开关关闭（proxy_url 为 null）时抓取路径与旧版逐字相同（默认路径
#          不许有任何变化，否则连 vless 的验证都会被污染）。
#
# 0.4 起语义改为**互斥**（用户定稿）：勾选 = 只走代理（默认出站/漏网之鱼），
# 不再尝试直连；不勾 = 只走直连。这里断言「两条支路都在、且以 proxy_url 分流」，
# 而不再要求「直连先于代理」（那是旧的两跳回退模型）。
HP_LIB="$PKG/root/etc/homeproxy/scripts/homeproxy.uc"
if grep -q 'function httpFetch(url, ua, timeout, proxy)' "$HP_LIB" \
   && grep -q -e "--proxy', proxy" "$HP_LIB" \
   && grep -q "proxy_url = (via_proxy === '1')" "$SUB_UC" \
   && grep -q "uci.get(uciconfig, 'infra', 'mixed_port')" "$SUB_UC" \
   && grep -q '仅代理模式：本地代理 %s 未在监听' "$SUB_UC" \
   && grep -q 'const direct = fetch_with_dns_retry(url, ua);' "$SUB_UC" \
   && grep -q 'const proxied = fetch_with_dns_retry(url, ua, proxy_url);' "$SUB_UC"; then
	ok "update_via_proxy is wired to the local mixed inbound (proxy-only when on, direct-only when off)"
else
	bad "update_via_proxy is still a dead switch, or the proxy hop is not wired as proxy-only/direct-only"
fi

# 勾选=只走代理、不勾=只走直连：两条分支必须按 proxy_url 分流，且**不允许**
# 出现「直连失败再回退代理」的旧串（Direct fetch failed … Retrying via …）。
if grep -q '%s 已通过 %s 抓取。' "$SUB_UC" \
   && grep -q '%s 经代理抓取失败（%s）。' "$SUB_UC" \
   && grep -q 'response.via_proxy === true ? proxy_url : null' "$SUB_UC" \
   && grep -q '抓取方式：%s。' "$SUB_UC" \
   && ! grep -q 'Direct fetch failed for %s' "$SUB_UC" \
   && ! grep -q 'Retrying %s via %s.' "$SUB_UC"; then
	ok "the two fetch modes are mutually exclusive (checked=proxy-only, unchecked=direct-only)"
else
	bad "fetch modes are not mutually exclusive, or the old direct-then-proxy fallback is still present"
fi

# 0.4.60（237 现场）：直连抓取必须**真正直连**，不能被 eBPF local 数据面劫持进
# 代理出站（否则机场看到的出口是代理节点 IP，被风控拉黑的机场 403；实测 LY：
# 停服务直连 200、服务运行 403，换 UA / Accept-Encoding 都无效）。
# 修法：generate_client.uc 把专用 UID（SUBSCRIPTION_FETCH_UID=nobody 65534）写进
# ebpf.local.exclude_uid；homeproxy.uc / update_provider_mirror.sh 直连时以该 UID
# 运行下载器（su nobody）。
if grep -q 'const SUBSCRIPTION_FETCH_UID = 65534' "$GC" \
   && grep -q 'local_opt.exclude_uid = \[ SUBSCRIPTION_FETCH_UID \]' "$GC" \
   && grep -q 'export const SUBSCRIPTION_FETCH_UID = 65534' "$HP_LIB" \
   && grep -q 'function suWrap(cmd)' "$HP_LIB" \
   && grep -q 'suWrap(body_opt)' "$HP_LIB" \
   && grep -q 'suWrap(direct_wget)' "$HP_LIB"; then
	ok "direct subscription fetch runs as the eBPF-excluded UID (true direct, not hijacked into the proxy)"
else
	bad "direct fetch is still hijacked by the eBPF cgroup: a proxy-IP-banned airport keeps returning 403"
fi

# 镜像刷新脚本也必须对直连抓取用该 UID（否则单机场「更新」按钮链路的镜像刷新会被劫持）。
if grep -q 'UPDATE_VIA_PROXY' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && grep -q 'SU_BIN' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && grep -q '"\$SU_BIN" nobody -s /bin/sh -c' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh"; then
	ok "the mirror refresher fetches direct as the excluded UID too"
else
	bad "the mirror refresher still fetches as root: its direct fetch is hijacked by eBPF"
fi

# URL/UA 作为 su 子 shell 的位置参数传递；旧实现把它们插值到单引号命令里，
# 含 ' 的 URL 直接坏掉，& / $() 还会改变命令语义。
if grep -q 'sh "\$hdr" "\$ua_try" "\$u" "\$FETCH_BODY"' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && ! grep -q -- "-c \"curl .*'\$u'" "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh"; then
	ok "mirror fetch passes URL and UA as positional arguments (no su shell interpolation)"
else
	bad "mirror fetch interpolates URL/UA into su shell code: quotes break fetches and shell metacharacters execute"
fi

# ── 镜像刷新必须按 UA 列表逐个试（2026-12-19 238 现场）─────────────────────
# `subscription.user_agent` 是分号分隔的**列表**（界面：从左到右顺序探测）。
# 镜像脚本原来把整串当一个 UA 发出去，请求头变成
#   User-Agent: sing-box/1.14.4;mihomo/1.18.0;Clash/1.18.0;v2rayN/6.31
# 机场不认识 → LY 返回 403 → 镜像永远刷新不了。表现极具迷惑性：uci 和种子
# 都已过滤干净，镜像却停在旧内容，内核 provider 继续显示本该被过滤的节点
# （用户看到的正是那个 `Expire: 2027-01-04`）。
# 238 实测同一地址：整串 403；sing-box/1.14.4、mihomo/1.18.0、Clash/1.18.0
# 均 200；v2rayN/6.31 403。修好后镜像一次刷新成功（14441 → 263600 字节，
# Expire 消失）。
if grep -q 'handle_ua' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && grep -q 'UA_LIST=' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && grep -q "IFS=';'" "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && grep -q "IFS='|'" "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && grep -Fq 'subscription.ua_$hash' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && grep -q '_fetch_once' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && grep -Fq '用 UA「$LAST_UA」取到正文' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh"; then
	ok "mirror refresh walks the semicolon-separated UA list (remembered UA first) instead of sending it as one header"
else
	bad "mirror refresh sends the whole UA list as a single User-Agent: airports answer 403 and the mirror never refreshes"
fi

# ── UA 记忆的键名必须是完整 32 位 hash（2026-12-20 复查发现）────────────────
# update_subscriptions.uc 的 subscription_ua_option() 返回 'ua_' + group_hash
# （完整 md5）。镜像脚本第一版写成 ua_$(... | cut -c1-16)，永远查不到，
# 记忆 UA 形同虚设（238 实测：ua_d2a7847e1521f37d NOT_FOUND，
# ua_d2a7847e1521f37d05ee6b3cb4fe0053 = sing-box/1.14.4）。
# subinfo_ 才是前 16 位（subscription_info_option 用 substr(md5,0,16)），
# 两者别搞混。
if grep -Fq 'subscription.ua_$hash' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && ! grep -q 'ua_.*cut -c1-16' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh"; then
	ok "the remembered-UA lookup uses the full 32-char hash (same key update_subscriptions writes)"
else
	bad "the remembered-UA lookup truncates the hash to 16 chars: it can never match the key update_subscriptions writes"
fi

# 237 现场（0.4.66）：镜像刷新以 nobody 抓取，却把 -D 响应头和 -o 正文写到
# /var/run/homeproxy（root 0755）。nobody 建不了文件，curl 直接 exit 23，
# 六个机场全部「订阅拉取失败，保留旧镜像」——provider 只能回退到原始订阅，
# 机场正文里的 domain_resolver:"local" 又让内核 provider 更新全部报错。
# 抓取中间文件必须落在 nobody 可写的 /tmp，且每次抓取前清掉旧内容。
if grep -q 'local FETCH_BODY="/tmp/' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && grep -q 'local FETCH_UI="/tmp/' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && grep -q 'local HDR="/tmp/' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && grep -q 'rm -f "\$FETCH_BODY" "\$FETCH_UI" "\$hdr"' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh"; then
	ok "mirror fetch temp files are writable by the excluded UID (no exit 23 on nobody's -D/-o)"
else
	bad "mirror fetch still writes -D/-o under root-only /var/run/homeproxy: nobody gets curl exit 23 and no mirror is ever refreshed"
fi

# 并发刷新（2026-12-19）：每个机场一个子 shell、最多 PARA=5 个同时在跑。
# 关键约束：
# ① 临时文件按 hash 隔离（不同机场不互相覆盖）；
# ② 清理 trap 不能用「local + 内层函数」——BusyBox ash 的内层函数不捕获
#    local 变量，trap 触发时看到的是空全局，临时文件全漏清（237 实测）。
#    清理路径必须在函数体内按 hash 写死展开；
# ③ 并发上限用 wait -n（BusyBox ≥1.36），跑满 PARA 个就等一个完成再补。
if grep -q 'PARA=5' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && grep -q 'handle_airport()' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && grep -q '( handle_airport ' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && grep -q 'wait -n' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && grep -q '/tmp/.hp_mirror_body.\$hash' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && ! grep -q 'rm -f "\$FETCH_BODY" "\$FETCH_UI" "\$HDR"' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh"; then
	ok "mirror refresh is parallel (≤5 at once) with hash-isolated temp files and a working trap"
else
	bad "mirror refresh is either still serial, or its trap uses local vars that BusyBox ash does not capture"
fi

# 删除机场后，/etc/homeproxy 下的镜像/种子/本地副本/正文指纹同样要清。
# 文件名就是订阅 URL 的 md5，当前 subscription_url 是唯一真源。
if grep -q 'cleanup_orphan_files' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && grep -q 'provider-live\.\$\$' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && grep -q 'handle_node_hash' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && grep -q 'providers-local' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && grep -q 'body\.md5' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh"; then
	ok "provider mirror/seed/body cache for a deleted airport is removed"
else
	bad "deleting an airport leaves provider mirror/seed/body files in /etc/homeproxy forever"
fi

# 临时性失败要重试一次，且只重试**这一秒的事**：
#   · exit=6 域名解析失败 —— 点完「保存并应用」立刻更新，正好撞上 stop→start
#     重启 dnsmasq、缓存清空（0.2.6 现场：两条订阅 Could not resolve host，
#     两分钟后的下一轮同样的域名全通）；
#   · HTTP 5xx —— 机场前面的 CDN 或面板抽风（0.2.9 现场：SNY 先报 error: 504
#     / x-cache: Error from cloudfront，随后几轮报 error: 500）。
# 429 绝不能重试：那是机场限流，再打只会把封禁拖长。所以只认 exitcode 6，
# 以及 exitcode 22 且 stderr 里写明 5xx。
# 要求：① 触发条件按上面两种判，不按「所有失败」；② 等 1 秒用 busybox 的
#       sleep（不是 ucode 的 sleep()，单位没有明确写死）；③ 成功/失败都留一行，
#       否则日志里只看到「失败→成功」却不知道中间重试过。
if grep -q 'function transient_failure' "$SUB_UC" \
   && grep -q 'function fetch_with_dns_retry' "$SUB_UC" \
   && grep -q 'exitcode === 6' "$SUB_UC" \
   && grep -q 'exitcode === 22 && match' "$SUB_UC" \
   && grep -q 'error: 50\[0-4\]' "$SUB_UC" \
   && grep -q "system('sleep 1')" "$SUB_UC" \
   && grep -q '%s 遇到临时性失败（%s: %s），1 秒后重试一次。' "$SUB_UC" \
   && grep -q '%s 重试成功。' "$SUB_UC"; then
	ok "a DNS hiccup or a CDN 5xx is retried once instead of failing the airport"
else
	bad "transient failures (DNS / 5xx) still fail the whole airport, or the retry would also fire on 429"
fi

# 分组没有成员时，内核会整个起不来：
#   FATAL: start outbound: start endpoint/urltest[香港自动]: missing outbound and provider tags
# 而启动顺序是「先装防火墙/DNS 劫持、再拉起内核」，于是用户点「清除所有订阅
# 节点」之后（节点 0 个 → 分组空 → 内核 exit 1）整个局域网失去 DNS，连订阅都
# 拉不回来 —— 只能 SSH 进来自救。两道防线：
#   ① generate_client 给空分组兜底一个 direct-out，配置永远合法；
#   ② 启动后用 setsid 拉起 core_guard.sh：15 秒内必须看到内核进程，否则
#      调 /etc/init.d/homeproxy stop 撤掉劫持。三处踩过的坑：不能在启动函数里
#      直接 pgrep（procd 异步拉起，1 秒时进程还没 exec，必然误判）；不能只看
#      内核日志（会被轮转/截断）；不能用 `( … ) &`（init 退出时子 shell 被一起
#      杀掉，检查活不到 15 秒 —— 探针只写到了 start）。
GEN_UC="$PKG/root/etc/homeproxy/scripts/generate_client.uc"
INIT_SH="$PKG/root/etc/init.d/homeproxy"
if grep -q "outbounds: length(urltest_tags) ? urltest_tags : \[ 'direct-out' \]" "$GEN_UC" \
   && grep -q "outbounds: length(selector_tags) ? selector_tags : \[ 'direct-out' \]" "$GEN_UC" \
   && grep -q '^firewall_teardown() {' "$INIT_SH" \
   && [ "$(grep -c 'firewall_teardown' "$INIT_SH")" -ge 2 ] \
   && grep -q 'setsid /bin/sh "$HP_DIR/scripts/core_guard.sh"' "$INIT_SH" \
   && [ -x "$PKG/root/etc/homeproxy/scripts/core_guard.sh" ] \
   && grep -q '自动恢复' "$PKG/root/etc/homeproxy/scripts/core_guard.sh" \
   && grep -q 'MAX_RETRY' "$PKG/root/etc/homeproxy/scripts/core_guard.sh" \
   && grep -q '/etc/init.d/homeproxy restart' "$PKG/root/etc/homeproxy/scripts/core_guard.sh" \
   && grep -q 'homeproxy stop' "$PKG/root/etc/homeproxy/scripts/core_guard.sh"; then
	ok "an empty group falls back to direct, and a core that dies right after start is auto-recovered then torn down"
else
	bad "empty groups can still kill the core, or a dead core leaves the LAN without DNS"
fi

# 运行中修改 table_mark/tproxy_mark/tun_mark 后，stop_service 若按新的 UCI
# 值清理，旧 ip rule/route 会留在原 table 里。启动时把实际应用值写入
# routing-state，停止时优先按它清理。
if grep -q '^ROUTING_STATE=' "$INIT_SH" \
   && grep -q '^routing_state_write() {' "$INIT_SH" \
   && grep -q '^routing_state_get() {' "$INIT_SH" \
   && grep -q 'routing_state_write "$table_mark" "$tproxy_mark" "$tun_mark" "$tun_name"' "$INIT_SH" \
   && grep -q 'routing_state_get table_mark' "$INIT_SH" \
   && grep -q 'rm -f "$ROUTING_STATE"' "$INIT_SH"; then
	ok "routing teardown uses the marks that were actually applied, not the current UCI values"
else
	bad "changing table_mark while running can leave stale ip rules after stop"
fi

# 真机全功能走查（0.2.9）查出的后端问题，各留一条闸门：
#   ① certificate_write 调用了 ucode 里**不存在**的 is_binary() → 抛异常 →
#      rpcd 折叠成 "Unknown error"，上传证书/私钥从来就没成功过；
#   ② resources_update 只回一个数字，界面上一句「更新失败」，真正的原因
#      （GitHub API 限流等）只写在日志里。
RPC_UC="$PKG/root/usr/share/rpcd/ucode/luci.homeproxy"
STATUS_JS="$PKG/htdocs/luci-static/resources/view/homeproxy/status.js"
if grep -q -e "-----BEGIN PRIVATE KEY-----" "$RPC_UC" \
   && ! grep -q "is_binary(filecontent)" "$RPC_UC" \
   && grep -q 'fh.seek(before)' "$RPC_UC" \
   && grep -q 'res.log' "$STATUS_JS"; then
	ok "certificate upload and resource updates report like real features"
else
	bad "a ucode builtin that does not exist or a bare status code still breaks these buttons"
fi

# GitHub token 清空后必须能从 uci 里真正删掉。现场：清空保存后
# /etc/config/homeproxy 仍有 option github_token。后端删除/重启都正常
# （已实测：delete 后重启不回填），问题在前端 —— 密码框渲染时把旧值塞进
# DOM（ui.Textfield 的 setValue 只在 value 非空时才写 DOM），用户"清空"后
# formvalue() 仍读到旧值。修法：显式 rmempty + 不回显明文 + 提供「Clear」按钮
# 直接 uci.remove + commit。
if grep -q "form.Value, 'github_token'" "$STATUS_JS" \
   && awk "/form.Value, 'github_token'/,/^\t\t\treturn node;/" "$STATUS_JS" | grep -q 'o.rmempty = true' \
   && awk "/form.Value, 'github_token'/,/^\t\t\treturn node;/" "$STATUS_JS" | grep -q "input.value = ''" \
   && awk "/form.Value, 'github_token'/,/^\t\t\treturn node;/" "$STATUS_JS" | grep -q "uci.set('homeproxy', 'config', 'github_token', null)"; then
	ok "GitHub token can be cleared (rmempty + no echo + explicit Clear button)"
else
	bad "GitHub token cannot be cleared from the UI: empty save keeps writing the old value back"
fi

# 上传精简/残缺的配置文件后，点「保存并应用」必须按默认值补齐缺失项
# （只补缺失、不覆盖已有值），否则生成器/内核会因缺项行为异常。
# 需求：用户明确要求「以当前 LuCI 界面参数补齐配置文件」。
if grep -q 'ensure_config_defaults' "$RPC_UC" \
   && grep -q 'if (uci.get(.homeproxy., sect, opt) === null)' "$RPC_UC" \
   && grep -q "routing: {" "$RPC_UC" \
   && grep -q "method: 'ensure_config_defaults'" "$HPJS"; then
	ok "save-and-apply fills missing config keys with defaults (only missing, never overwrite)"
else
	bad "missing config keys are not filled on save: an uploaded minimal config stays short"
fi

# 补齐的默认值必须与 generate_client.uc 的兜底值同口径，否则"补齐"后
# 界面显示的和内核实际用的不一致（例如 mixed_port 5330 vs 其他）。
if grep -q "mixed_port: '5330'" "$RPC_UC" \
   && grep -q "uci.get(uciconfig, uciinfra, 'mixed_port') || '5330'" "$GC" \
   && grep -q "proxy_mode: 'redirect_tproxy'" "$RPC_UC" \
   && grep -q "uci.get(uciconfig, ucimain, 'proxy_mode') || 'redirect_tproxy'" "$GC"; then
	ok "filled defaults match the generator's own fallback values"
else
	bad "filled defaults drift from generate_client.uc fallbacks"
fi

# 「默认 DNS 解析策略」选「默认」时 LuCI 会删除 default_strategy；保存并应用触发的
# ensure_config_defaults 不能把它当缺失项补回 ipv4_only，否则刷新页面或在别的标签页
# 再点保存就会回弹成「仅 IPv4」，丢弃 AAAA（issue #7）。
if awk '/const defaults = \{/,/^\t\t\t\};/' "$RPC_UC" | grep -q 'default_strategy'; then
	bad "ensure_config_defaults backfills default_strategy: 'Default' rebounds to IPv4 only"
else
	ok "ensure_config_defaults leaves default_strategy alone ('Default' no longer rebounds)"
fi

# 迁移旧 dns_server.strategy 时，空策略（= 用户选「默认」）不能被写成全局
# default_strategy，否则会留下一个看着像用户显式选择的值。
if grep -q "uci.delete(uciconfig, ucidns, 'default_strategy')" "$MIG_UC"; then
	ok "migrate drops stale default_strategy when the old server strategy is empty"
else
	bad "migrate keeps an empty default_strategy: 'Default' stays pinned to a stale value"
fi

# 一条订阅都没成功时不许重启内核，也不许说 Successfully。
# 旧行为：`need_restart` 恒为 true，机场全挂 / 家里断网时照样 stop+start 一次
# —— 用户看到代理无缘无故断流几秒，节点还一个没变；日志末尾仍然写
# `Successfully updated subscriptions.`，把「一条都没拉到」伪装成成功。
FAIL_LINE=$(grep -n 'if (succeeded === 0)' "$SUB_UC" | cut -d: -f1)
RESTART_LINE=$(grep -n "init_action('homeproxy', 'restart')" "$SUB_UC" | cut -d: -f1)
if [ -n "$FAIL_LINE" ] && [ -n "$RESTART_LINE" ] && [ "$FAIL_LINE" -lt "$RESTART_LINE" ] \
   && grep -q '个订阅全部失败，保持当前配置不变' "$SUB_UC" \
   && grep -q '已更新 %s 个订阅（共 %s 个），%s 个失败' "$SUB_UC" \
   && grep -q 'succeeded++' "$SUB_UC"; then
	ok "a run where every subscription failed leaves the core alone and says so"
else
	bad "an all-failed run still restarts the core and still claims success"
fi


# 读 /proc/net/tcp(6) 的 LISTEN 项（不起子进程、不发包），跳过时留一行原因。
# ⚠️ 同时挡住另一种退化：`--max-time` 必须是整条请求的上限，不是 300 秒。
if grep -q 'function local_proxy_listening' "$SUB_UC" \
   && grep -q '仅代理模式：本地代理 %s 未在监听' "$SUB_UC" \
   && grep -q '/proc/net/tcp6' "$SUB_UC" \
   && grep -q 'fields\[3\] !== .0A.' "$SUB_UC"; then
	ok "a dead local proxy port is detected and the request is skipped"
else
	bad "the local proxy port check is broken: 'kernel is off' could be logged as 'proxy is broken'"
fi

# 现场 2026-12-04 19:12：服务 reload 尚未监听 5330 时点了「更新全部订阅」，
# 6 条订阅在同一秒全被判为“local proxy not listening”，而内核 2 秒后才起。
# Proxy-only 必须短暂等待端口，而不是把“正在启动”当成“代理坏了”。
if grep -q '最多等 15 秒等服务启动' "$SUB_UC" \
   && grep -q 'for (let i = 0; i < 15; i++)' "$SUB_UC" \
   && grep -q '本地代理已就绪，继续' "$SUB_UC"; then
	ok "proxy-only updates wait for a restarting core instead of failing every subscription instantly"
else
	bad "clicking update while the core is restarting still fails every subscription instantly"
fi

if grep -q 'httpFetch(url, ua, 60, proxy)' "$HP_LIB"; then
	ok "one stalled subscription can no longer hold the whole update for five minutes"
else
	bad "the per-request max-time is not 60: a stalled airport can block the update for minutes"
fi

# 「更新 N 个订阅」必须后台执行。脚本要依次抓 N 个订阅、成功后 stop+start
# 一次内核：现场 5 条约 21 秒（抓取 13 + 重启 8），已经贴着 rpcd/ubus 约 30 秒
# 的上限。同步等待的后果是「转很久 → 报一句英文错误 → 页面刷新，而脚本还在
# 后台跑」。要求：① 有脱管包装脚本且带执行位；② 它用 `ucode <脚本>` 起
# update_subscriptions.uc 并传 --source；③ 按钮改走 rpcd 的两个方法 +
# hp.pollAdd 轮询；④ 不再有同步的 exec_direct 调用。
ASYNC_SH="$PKG/root/etc/homeproxy/scripts/update_subscriptions_async.sh"
NODE_JS="$PKG/htdocs/luci-static/resources/view/homeproxy/node.js"
if [ -f "$ASYNC_SH" ] && [ -x "$ASYNC_SH" ] \
   && grep -q 'LuCI「更新全部订阅」按钮' "$ASYNC_SH" \
   && grep -q 'ucode "\$UPDATER_UC"' "$ASYNC_SH" \
   && grep -q 'subscription_update.pid' "$ASYNC_SH"; then
	ok "the subscription updater is launched detached and records pid/rc"
else
	bad "update_subscriptions.uc is still run inline: rpcd's ~30 s ceiling turns a slow airport into a bogus error"
fi

# 普通重启不再反复打机场接口：只有首次安装后（标记文件不存在）的启动才带
# --boot 拉一次；成功由脱管进程写标记，失败不写，下次重启还能重试。定时任务
# 与面板按钮的调用不带 --boot，因此行为完全不变。
if grep -Fq 'BOOT_SUB_MARK=' "$INIT_SH" \
   && grep -Fq '[ ! -f "$BOOT_SUB_MARK" ]' "$INIT_SH" \
   && grep -Fq 'update_subscriptions_async.sh --detach --boot' "$INIT_SH" \
   && grep -Fq 'BOOT_MARK=' "$ASYNC_SH" \
   && grep -Fq '[ "$_arg" = "--boot" ]' "$ASYNC_SH" \
   && grep -Fq 'nohup /bin/sh "$0" "$@"' "$ASYNC_SH" \
   && grep -Fq 'if [ "$rc" = "0" ] && [ "$BOOT_UPDATE" = "1" ]; then' "$ASYNC_SH" \
   && grep -Fq ': > "$BOOT_MARK"' "$ASYNC_SH"; then
	ok "subscriptions are only auto-updated once after install; later restarts keep the marker"
else
	bad "every restart still auto-updates subscriptions, or the one-shot boot marker is never written"
fi

# 保存并应用 / 普通重启不再自动评分（2026-12-05 用户定稿）：评分只留三个入口
# —— 订阅完成后的启动 B（--reuse-fresh 一次）、cron 定时调度、3 分钟 --quick。
# 路径 C（无拉取的普通启动）不得再触发 score_nodes，否则每次保存并应用都在
# 节点内容没变的情况下白打一轮探测、还可能在窗口内来回切换。
if [ "$(grep -c 'score_nodes.uc --reuse-fresh' "$INIT_SH")" = 1 ] \
   && grep -q 'sleep 15; /usr/bin/ucode -L' "$INIT_SH" \
   && grep -Fq '综合评分交给 cron 定时调度，普通重启不触发' "$INIT_SH"; then
	ok "ordinary restarts (save & apply) no longer fire an instant scoring round; boot scoring loads its modules"
else
	bad "save & apply still fires a scoring round although the node list is unchanged, or boot scoring lacks -L"
fi

if grep -q "method: 'subscription_update'" "$NODE_JS" \
   && grep -q "method: 'subscription_update_progress'" "$NODE_JS" \
   && grep -q "hp.pollAdd('subscription-update'" "$NODE_JS" \
   && ! grep -q "exec_direct('/etc/homeproxy/scripts/update_subscriptions.uc'" "$NODE_JS"; then
	ok "the update button starts the job and polls its progress instead of blocking"
else
	bad "the update button still blocks on fs.exec_direct, or no longer polls the background job"
fi

# 清空全部订阅节点不能只写 UCI：旧 provider 仍活在内核里，按钮却已显示
# 「已删除」。保存后必须 apply + reload，与上面的订阅保存按钮同一生命周期。
REMOVE_ALL=$(sed -n "/form.Button, '_remove_subscriptions'/,/Subscriptions settings end/p" "$NODE_JS")
if printf '%s\n' "$REMOVE_ALL" | grep -q 'return this.map.save(null, true).then' \
   && printf '%s\n' "$REMOVE_ALL" | grep -q 'ui.changes.apply(true)' \
   && printf '%s\n' "$REMOVE_ALL" | grep -q "callRCInit('homeproxy', 'reload')"; then
	ok "remove-all applies and reloads so deleted subscription nodes disappear from the running core"
else
	bad "remove-all only saves UCI: the UI says removed while the running core keeps every provider node"
fi

if grep -q 'subscription_update:' "$PKG/root/usr/share/rpcd/ucode/luci.homeproxy" \
   && grep -q 'subscription_update_progress:' "$PKG/root/usr/share/rpcd/ucode/luci.homeproxy"; then
	ok "rpcd exposes subscription_update / subscription_update_progress"
else
	bad "the backend has no subscription_update method: the button's rpc.declare would 404"
fi

# 按钮的 disabled 只在轮询收尾时复位。CBI 是在 onclick 返回的 Promise resolve
# **之后**才把 disabled 清掉的，所以 handler 必须把这个 Promise 一路 return
# 出去；早返回（返回 null）等于「转圈期间按钮又能点」。0.3.9 现场实测：
# T+300ms 变灰+转圈，T+1500ms（RPC 刚回来）就恢复成可点，只剩转圈 —— 连点
# 虽然被后端幂等挡住（10ms 返回 running=true），但防抖形同虚设。
SUB_POLL=$(sed -n '/^function pollSubscriptionUpdate/,/^}$/p' "$NODE_JS")
if grep -q 'return pollSubscriptionUpdate(res.started === true)' "$NODE_JS" \
   && printf '%s\n' "$SUB_POLL" | grep -q 'return new Promise((resolve)' \
   && printf '%s\n' "$SUB_POLL" | grep -q 'resolve(null)'; then
	ok "the update button stays disabled until the poll settles (CBI clears disabled on promise resolve)"
else
	bad "the update button re-enables as soon as the RPC returns: the busy state never covers the update itself"
fi

# 改订阅地址必须迁移机场哈希。URL 是分组身份的来源（md5(URL) 写进节点段的
# grouphash 和每个分组的 subscription_groups），只换地址不换这两处，节点会
# 照常导入、照常出现在「订阅 (X)」页签里，却永远不进任何 outbound 组 ——
# 现场表现是 Clash 面板上那个机场显示 0/0「HTTP」，有流量数据、有节点列表，
# 但一个节点都用不上，且没有任何报错。0.2.7 现场：给 NB 加 ?flag=singbox
# 后正是这个状态（内核的 provider 里 18 个 tag 全部 resolved=0）。
if grep -q 'function migrateSubscriptionHash' "$NODE_JS" \
   && grep -q 'migrateSubscriptionHash(section_id, value)' "$NODE_JS" \
   && grep -q "uci.sections('homeproxy', 'node'" "$NODE_JS" \
   && grep -q "uci.sections('homeproxy', 'routing_node'" "$NODE_JS" \
   && grep -q 'hp.calcStringMD5(cleanUrl(oldUrl))' "$NODE_JS" \
   && grep -q "'subinfo_' + from.slice(0, 16)" "$NODE_JS" \
   && grep -q 'function migrateSubscriptionHashUnsafe' "$NODE_JS" \
   && grep -q 'subscription hash migration skipped' "$NODE_JS"; then
	ok "editing a subscription URL rewrites the old group hash on nodes and groups"
else
	bad "a changed subscription URL leaves nodes orphaned: the dashboard shows the airport as 0/0 with no error"
fi

# 删除机场后，订阅 URL/名称只是列表里的两项；节点、分组里的 hash、ua_<hash>、
# subinfo_<hash16>、subscription_hash_map 都由订阅派生的。以前这些只在下次
# 成功更新订阅时才清，删除后配置里会一直留着旧机场的参数。
if grep -q 'function cleanupRemovedSubscriptions' "$NODE_JS" \
   && grep -q 'cleanupRemovedSubscriptions(section_id, value);' "$NODE_JS" \
   && grep -q "'ua_' + hash" "$NODE_JS" \
   && grep -q "'subinfo_' + hash.slice(0, 16)" "$NODE_JS" \
   && grep -q 'subscription_hash_map' "$NODE_JS" \
   && grep -q "'subscription_groups'" "$NODE_JS"; then
	ok "deleting a subscription immediately drops its derived uci options"
else
	bad "deleting a subscription leaves ua_/subinfo_/hash-map/group references behind until a later update"
fi

# 前端 JS 里不许出现 ucode 的全局函数。0.2.9 现场：改订阅地址后点「保存当前
# 设置」一直转圈、配置根本没写进去 —— 因为 SubscriptionList.write() 里的迁移
# 代码写了 `'subinfo_' + substr(from, 0, 16)`。`substr()` 是 ucode 的内置函数，
# 浏览器里只有 String.prototype.substr，于是抛 ReferenceError：保存中断，
# 界面没有任何提示。node --check 抓不到（语法完全合法），只有真的点一下才会
# 暴露。这里挡住表达式位置上的同类调用（`+ substr(` / `= sprintf(` …）。
if ! grep -qE "[+][[:space:]]*(substr|sprintf|strlen|trim)[[:space:]]*\(" "$NODE_JS"; then
	ok "the subscription form does not call ucode builtins from browser JS"
else
	bad "browser JS calls a ucode-only builtin (substr/sprintf/…): saving the form will throw and hang"
fi

# 上面两条只证明「写成什么样」，证明不了「跑起来对不对」。这个用例把函数真
# 执行一遍：改地址后节点段换 grouphash、分组换勾选、userinfo 键跟着搬；同名
# 同地址重存不写任何东西；内部抛异常也不能把保存带崩。
section "Subscription hash migration (frontend)"
"$NODE" "$ROOT/tools/tests/js_migrate_hash.js" "$NODE_JS" > "$WORK/migrate.out" 2>&1
if [ $? -eq 0 ]; then
	ok "js_migrate_hash.js"
else
	bad "js_migrate_hash.js"
	sed 's/^/       /' "$WORK/migrate.out" | tail -12
fi

# ── UDP 编码（packet_encoding）：节点自己的声明优先于全局默认值 ──────────────
# 0.2.2 现场：vless 节点「拉下来了却用不了」（UDP Blocked）。查下来是解析层
# 的 vless URI 分支**根本没读 packetEncoding**，一律被全局默认值覆盖成 xudp；
# 机场显式写 packetEncoding=none 的节点于是被改成 xudp —— xray 服务端对
# xudp / none 的 UDP 行为不同，TCP 能连、UDP 不通。
# 要求：① 有一套归一函数（表单只认 none / packetaddr / xudp 三档）；
#       ② 四个协议分支（vless URI / vmess JSON / mihomo vless / mihomo vmess）
#          都必须用它读节点自己的声明；
#       ③ 兜底必须区分「没声明」与「显式 none」—— 显式 none 归一后是空串，
#          用 isEmpty() 判会把它当成没声明再覆盖回 xudp（等于没修）。
if grep -q 'function normalize_packet_encoding' "$SUB_UC" \
   && [ "$(grep -c 'normalize_packet_encoding(params.packetEncoding\|normalize_packet_encoding(uri.packetEncoding\|normalize_packet_encoding(proxy\[' "$SUB_UC")" -ge 4 ]; then
	ok "every parser honours the node's own packetEncoding (vless/vmess × uri/mihomo)"
else
	bad "a parser drops packetEncoding: the node falls back to the global xudp (UDP breaks)"
fi

if grep -q "config.packet_encoding === null" "$SUB_UC" \
   && ! sed -n '/config.type in \[.vless., .vmess.\]/,/packet_encoding = packet_encoding/p' "$SUB_UC" | grep -q 'isEmpty(config.packet_encoding)'; then
	ok "the global packet_encoding default cannot overwrite an explicit none"
else
	bad "an explicit packetEncoding=none is overwritten by the global default (isEmpty('') is true)"
fi

INITD="$PKG/root/etc/init.d/homeproxy"
if grep -q '订阅自动更新已登记' "$INITD" && grep -q '未登记 cron' "$INITD"; then
	ok "init.d reports whether the subscription cron entry was registered"
else
	bad "init.d registers the subscription cron silently (an invalid time leaves no clue)"
fi

# ── 下载日志必须写明「谁触发的」（0.1.27） ──────────────────────────────────
# 现场（0.1.26 装机）：ruleset_download.log 只有「共 21 条，预算 600s」，来源
# 只能靠预算秒数反推（600=面板、240=服务启动、900=cron、90=页面按钮）——手动
# 执行撞同一个默认值，而且预算一改这条隐式契约就断，此后没有任何第二条线索。
# 现在由调用方显式传 --source，写进开始/结束横幅。
RS="$PKG/root/etc/homeproxy/scripts/fetch_rulesets.sh"
if grep -q -- '--source' "$RS" && grep -q 'SOURCE=' "$RS" \
   && grep -q '来源=「${SOURCE}」' "$RS"; then
	ok "fetch_rulesets.sh records who triggered the run in its banner (--source)"
else
	bad "fetch_rulesets.sh has no --source: the trigger is only inferable from the budget"
fi

if grep -q -- '--autostart' "$RS" && grep -q 'AUTOSTART' "$RS"; then
	ok "fetch_rulesets.sh can start the service after a pass (--autostart)"
else
	bad "no --autostart: a filled rule-set cache still leaves the plugin not running"
fi

# 判断服务在不在跑不能用 kill -0：某些 shell 对兄弟进程恒失败，会得出
# 「一直没跑完」的错判。
# 只看探测函数本身：脚本里另外用 `kill -0 <pid>` 判**陈旧锁的持有进程是否
# 存活**是标准做法（那是任意 pid，不是后台兄弟 job），不能一概禁止。
probe_body="$(sed -n '/^hp_service_running()/,/^}/p' "$RS")"
if printf '%s' "$probe_body" | grep -q 'ubus call service list' \
   && printf '%s' "$probe_body" | grep -q 'ps ' \
   && ! printf '%s' "$probe_body" | grep -q 'kill -0'; then
	ok "the auto-start probe asks ubus then ps, never kill -0"
else
	bad "the auto-start probe uses kill -0 (unreliable for a sibling job) or has no fallback"
fi

HPUC="$PKG/root/usr/share/rpcd/ucode/luci.homeproxy"
if grep -q -- '--autostart' "$HPUC" && grep -q 'LuCI 保存并应用' "$HPUC"; then
	ok "rpcd names the trigger (LuCI save & apply) and asks for --autostart"
else
	bad "rpcd no longer tells the fetcher that LuCI save & apply triggered it"
fi

if grep -q '规则集页面「立即更新」' "$HPUC"; then
	ok "the per-rule-set update button names itself in the log"
else
	bad "ruleset_update does not pass --source"
fi

if grep -q -- '--source "服务启动（规则集缺失，后台下载）"' "$INIT"; then
	ok "init.d names the start-up pre-fetch as the trigger"
else
	bad "init.d sync_rulesets does not pass --source"
fi

# ── 启动路径上的三个下载：内核、规则集、面板，一律不许同步跑 ──────────────
# start_service 握着 rc.common 的 procd 锁（lock -w，无超时），任何一次慢下载
# 都会让「启动/重载/装包」整体排队。0.2.14 现场：21 条规则集 4 分 10 秒、
# 9 MB 面板 7 分钟以上，用户看到的就是「装完很久没反应」。
if ! sed -n '/^sync_rulesets()/,/^}/p' "$INIT" | grep -qE 'rs_waited|wait "\$rs_pid"|while \[ -f "\$rs_flag"'; then
	ok "rule-set pre-fetch no longer blocks start (it is handed to a background job)"
else
	bad "sync_rulesets still waits for the download while holding the procd lock"
fi

if grep -q -- '--autostart >>"\$LOG_PATH"' "$INIT" \
   && sed -n '/^sync_rulesets()/,/^}/p' "$INIT" | grep -q 'return 1'; then
	ok "the background rule-set job starts the service itself, and start returns early"
else
	bad "a missing rule-set would neither start the service later nor stop start from running the core"
fi

# 内核起来的前提是规则集齐全（local 文件缺失 → 内核 FATAL），所以 start_service
# 必须认这个返回值，否则会带着空规则集去启动内核。
if sed -n '/^start_service()/,/^}/p' "$INIT" | grep -q 'if ! sync_rulesets; then'; then
	ok "start_service stops when the rule-sets are not ready yet"
else
	bad "start_service ignores sync_rulesets and would start the core with missing rule-sets"
fi

# 面板：真正的下载留在 ensure_panel_worker，对外只暴露「检查 + 转后台」。
if grep -q '^ensure_panel_worker()' "$INIT" \
   && sed -n '/^ensure_panel()/,/^}/p' "$INIT" | grep -q 'ensure_panel_worker' \
   && sed -n '/^ensure_panel()/,/^}/p' "$INIT" | grep -q "pgrep -f '\[f\]etch_panel.sh'"; then
	ok "the panel download is a detached worker, and a second caller does not start a duplicate"
else
	bad "ensure_panel still downloads synchronously on the start path"
fi

if ! sed -n '/^ensure_panel()/,/^}/p' "$INIT" | grep -qE 'sleep 2|seq 1 300|--budget 900'; then
	ok "the fast ensure_panel has no waiting loop of its own"
else
	bad "ensure_panel still polls the clash API / runs the 900s download inline"
fi

# 后台下的面板**绝不能**为了走直连去停服务：面板只是一块静态文件，
# 停了服务等于把全屋网络掐断几分钟。现场实测过一次（0.2.14 验证时，
# 后台面板下载触发「临时停止 homeproxy」，代理直接断掉）。
# FP 在下面几个小节才赋值，这里先兜一个默认值（同一路径）。
FP="${FP:-$PKG/root/etc/homeproxy/scripts/fetch_panel.sh}"
if grep -q -- '--no-stop-service' "$FP" \
   && grep -q 'NO_STOP_SERVICE=1' "$FP" \
   && sed -n '/^stop_service_for_direct()/,/^}/p' "$FP" | grep -q 'NO_STOP_SERVICE'; then
	ok "the panel downloader can refuse to stop the service (background runs must not cut traffic)"
else
	bad "a background panel download can still stop homeproxy and cut the user's network"
fi

if [ "$(grep -c -- 'fetch_panel.sh\" --budget 900 --no-stop-service' "$INIT")" -ge 2 ]; then
	ok "every background panel download passes --no-stop-service"
else
	bad "a background panel download would stop the service for a direct link"
fi

# 这里也只是想知道「服务在不在跑」，同样不许走会拿锁的 init.d running。
if ! sed -n '/^stop_service_for_direct()/,/^}/p' "$FP" | grep -q 'init\.d/homeproxy running' \
   && grep -q '^service_running()' "$FP"; then
	ok "the panel downloader checks the running service with pgrep, not init.d"
else
	bad "the panel downloader asks init.d running and can deadlock on the procd lock"
fi

if grep -q -- '--source "定时更新' "$PKG/root/etc/homeproxy/scripts/update_rulesets.sh"; then
	ok "the cron rule-set refresh names itself in the log"
else
	bad "update_rulesets.sh (cron) does not pass --source"
fi

FP="$PKG/root/etc/homeproxy/scripts/fetch_panel.sh"
if grep -q -- '--source' "$FP" && grep -q '来源=「$SOURCE」' "$FP"; then
	ok "fetch_panel.sh records the trigger in panel_download.log"
else
	bad "fetch_panel.sh has no --source"
fi

# ── 面板自愈 reload 必须是「三条件」判定，不能是「服务在跑就 reload」 ──
# 条件：① index.html 在 ② 运行配置还没引用本面板（grep -F panel_dir 落空）
# ③ 服务在跑。只有 ③ 时，配置早就带 external_ui 的设备会被白重启一次内核。
# rpcd 侧必须共用同一判定（panelNeedsReloadForUi），用在「装完面板」那条
# 低频路径上（clash_api_update_panel 的收尾）。
#
# 但状态方法 clash_api_panel_status **不许**调它：本方法被前端按
# pollinterval（默认 5 秒）轮询，而 panelNeedsReloadForUi 每次要 pgrep 一次
# + grep 一次，另加一次 pgrep 判 running —— 三个返回值（referenced /
# running / needsreload）全仓没有任何消费者。删掉前实测每轮 2~3 次 fork 纯白烧。
# 所以这里正反两面都断言：判定函数还在、状态方法里不再引用它。
if grep -q '! grep -F -- "$panel_dir" "$RUN_DIR/sing-box-c.json"' "$PKG/root/etc/homeproxy/scripts/fetch_panel.sh" \
   && grep -q 'function panelNeedsReloadForUi' "$PKG/root/usr/share/rpcd/ucode/luci.homeproxy" \
   && sed -n '/clash_api_panel_status: {/,/^[[:space:]]*},$/p' "$PKG/root/usr/share/rpcd/ucode/luci.homeproxy" | grep -q 'panelNeedsReloadForUi' \
   && grep -q 'homeproxy_panel_status' "$PKG/htdocs/luci-static/resources/view/homeproxy/client.js"; then
	bad "the polled panel_status RPC still runs the pgrep/grep self-heal probe on every poll"
elif grep -q '! grep -F -- "$panel_dir" "$RUN_DIR/sing-box-c.json"' "$PKG/root/etc/homeproxy/scripts/fetch_panel.sh" \
   && grep -q 'function panelNeedsReloadForUi' "$PKG/root/usr/share/rpcd/ucode/luci.homeproxy" \
   && grep -q 'if (panelNeedsReloadForUi(panel_dir))' "$PKG/root/usr/share/rpcd/ucode/luci.homeproxy" \
   && grep -q 'homeproxy_panel_status' "$PKG/htdocs/luci-static/resources/view/homeproxy/client.js"; then
	ok "the panel self-heal reload fires only when the running config lacks the panel, and the polled status RPC stays fork-free"
else
	bad "the panel reload still triggers on every install (or the self-heal probe left the install path)"
fi

# ── 面板换装不许留「空目录窗口」，否则内核会自己下 34 MB 并卡死 API ────
# 内核在 clash-api 开始监听**之前**检查 external_ui；看到空目录就走自带下载
# （单源、直连、无镜像、无重试）。2026-10-30 现场：fetch_panel.sh 先 mv 走旧
# 目录、再拷 12 MB，空窗十几秒，正好撞上内核启动 → clash-api 卡 1188 秒，
# 面板一律「无法访问」（代理本身是通的）。所以必须「先铺新目录、再 rename」。
if grep -q 'new_dir="$panel_dir.new"' "$FP" \
   && grep -q 'mv "$new_dir" "$panel_dir"' "$FP" \
   && ! grep -q 'cp -a "$stage"/. "$panel_dir"/' "$FP"; then
	ok "the panel swap stages next to the target and renames (no empty-directory window)"
else
	bad "the panel swap empties external_ui while copying, so the core may start its own 34 MB download"
fi

# ── 面板：内核既不许自己下载，也不许在缺文件时硬指着 external_ui ────────
# 2026-10-31 三组最小配置实验（需求书 §十五 33）：只要 external_ui 有值而目录为空，
# 内核就会自己去下一次 UI（与给不给 download_url 无关），且这次下载在 Clash API
# 监听之前同步做完 —— 现场卡了 1188 秒。反过来不设 external_ui 时它根本不下载。
GEN="$PKG/root/etc/homeproxy/scripts/generate_client.uc"
if grep -q 'function panel_installed' "$GEN" \
   && grep -q 'external_ui: clash_panel_ok ?' "$GEN" \
   && grep -q 'external_ui_download_url: null,' "$GEN" \
   && ! grep -q 'external_ui_download_url: clash_panel_url' "$GEN"; then
	ok "the core only gets external_ui when the panel is really there, and never a download URL"
else
	bad "the core is pointed at external_ui (or a download URL) that can block the Clash API for minutes"
fi

# 面板装好后必须自动重载一次，否则新配置里的 external_ui 不会生效，/ui/ 一直 404。
FP2="$PKG/root/etc/homeproxy/scripts/fetch_panel.sh"
if grep -q 'setsid /etc/init.d/homeproxy reload' "$FP2" \
   && grep -q 'pgrep -f "\[s\]ing-box run"' "$FP2" \
   && grep -q 'init.d/homeproxy reload' "$PKG/root/usr/share/rpcd/ucode/luci.homeproxy"; then
	ok "installing the panel reloads the service so /ui/ starts working without a manual restart"
else
	bad "a freshly installed panel stays unreachable until someone restarts the service by hand"
fi

# ── 下载顺序：原地址走代理优先，代理不可用才用镜像直连 ─────────────────
# 两个脚本（面板 fetch_panel.sh / 内核 update_core.sh）必须同一套语义：
# 候选条目带 P/D 前缀，P 只在第一轮出现，第二轮 dirct 前先停服务撤掉 tproxy。
UCORE="$PKG/root/etc/homeproxy/scripts/update_core.sh"

# P 必须排在 D 前面 —— 按行号比，别去拼 "printf 'D|%s\n' ..." 这种带引号、
# 反斜杠和 $ 的模式串，转义层数一多就变成匹配 "%sn"，白红一轮。
P_LINE=$(grep -n "printf 'P|%s" "$FP" | head -n1 | cut -d: -f1)
D_LINE=$(grep -n "printf 'D|%s" "$FP" | head -n1 | cut -d: -f1)
if [ -n "$P_LINE" ] && [ -n "$D_LINE" ] && [ "$P_LINE" -lt "$D_LINE" ]; then
	ok "the panel download lists the proxy-first candidate before any mirror"
else
	bad "the panel download still tries mirrors before the proxy"
fi

# 直连轮里镜像必须排在原地址前面：直连 github.com 实测只有 60~80 KB/s 且易断，
# 放前面会把整个预算耗光（真机实测 5 分钟才下到 5 MB）。
MIRROR_D_LINE=$(grep -n "printf 'D|%s" "$FP" | grep 'gh-proxy\.com' | head -n1 | cut -d: -f1)
ORIGIN_D_LINE=$(grep -n "printf 'D|%s" "$FP" | grep 'direct"$' | tail -n1 | cut -d: -f1)
if [ -n "$MIRROR_D_LINE" ] && [ -n "$ORIGIN_D_LINE" ] && [ "$MIRROR_D_LINE" -lt "$ORIGIN_D_LINE" ]; then
	ok "the panel direct round tries the mirror before the bare GitHub URL"
else
	bad "the panel direct round would start with a slow direct GitHub download"
fi

# 代理必须真的传进 curl/wget；只写注释不传参等于没做。
if grep -q -- '--proxy "$via_proxy"' "$FP" && grep -q 'http_proxy="$via_proxy"' "$FP" \
   && grep -q -- '--proxy "$via_proxy"' "$UCORE"; then
	ok "both downloaders actually pass the proxy to curl and wget"
else
	bad "the proxy endpoint is resolved but never passed to the downloader"
fi

# 代理不可用时「直连」必须是真直连：服务在跑时先停掉（tproxy 会把镜像请求
# 也劫持到当前节点，节点坏了等于所有镜像一起坏）。
#
# 这里原写成 `grep -q ... <(sed -n ...)`，进程替换是 bash 语法：本地 Git Bash
# 的 sh 就是 bash，一路绿灯；CI 与设备上是 dash，解析到这一行直接
# `Syntax error: "(" unexpected` 并让整份自检 exit 2 —— 前面 200 多条 OK 全白跑。
# POSIX 写法：先取到文本存进变量，再喂给 grep。
CLEANUP_BODY="$(sed -n '/^cleanup()/,/^}/p' "$FP")"
if grep -q 'stop_service_for_direct' "$FP" \
   && grep -q '/etc/init.d/homeproxy stop' "$FP" \
   && printf '%s\n' "$CLEANUP_BODY" | grep -q 'restore_service_after_direct'; then
	ok "the panel download stops the service for a real direct link and restores it via trap"
else
	bad "the panel direct round is not a real direct connection (or never restores the service)"
fi

# 没配 mixed_port（老配置 / uci 读不到）时必须跳过代理那条，不能卡住。
if grep -qF '[ -z "$via_proxy" ] && continue' "$FP" \
   && grep -qF '[ -z "$via_proxy" ] && continue' "$UCORE"; then
	ok "a missing mixed_port makes both scripts skip the proxy candidate"
else
	bad "a missing mixed_port would stall the download on a dead proxy"
fi

# 内核缺失（服务根本起不来）正是最需要镜像的时刻。0.2.12 现场：core 文件
# 不在 /usr/bin，服务未运行 → core_direct_retry 直接 return 1 → 四个镜像一次
# 都没试，设备在「无内核」状态下每 6 秒重试一轮、12 分钟 41 次全部只打
# github 直连（rc7），只能人工 SSH 传内核。这一轮必须无条件执行。
if grep -q '不停服务，直接走镜像直连再试一轮' "$UCORE" \
   && ! sed -n '/^core_direct_retry()/,/^}/p' "$UCORE" | grep -q '不再重试'; then
	ok "a missing core still falls back to the mirrors (service down is not a reason to give up)"
else
	bad "the core retry still bails out when the service is not running, so nothing can fetch a missing core"
fi

# 「服务在不在跑」**不能**问 `init.d running`：rc.common 的每个动作都要拿
# procd 锁（lock -w，无超时）。0.2.14 现场：内核缺失 → 后台下载 → 去问
# running，恰好有 procd 触发器发起的 start 握着锁，两边永久互等：一个
# `init.d running` 挂了 10 分钟、三个 start 排在后面，内核装好了也起不来。
if ! sed -n '/^core_direct_retry()/,/^}/p' "$UCORE" | grep -q 'init\.d/homeproxy running' \
   && grep -q '^service_running()' "$UCORE" \
   && sed -n '/^service_running()/,/^}/p' "$UCORE" | grep -q 'pgrep'; then
	ok "the retry asks about the running service with pgrep, not via the locked init.d"
else
	bad "the retry calls init.d running, which blocks on the procd lock and deadlocks against start"
fi

# 下载结束后的自动启动也要让路：rc.common 的锁没有超时，两个 start 撞在
# 一起会互相等到天荒地老。
if sed -n '/^core_direct_restore()/,/^}/p' "$UCORE" | grep -q 'other_start_running'; then
	ok "the post-download start yields when another start is already running"
else
	bad "the post-download start can deadlock against a concurrent start"
fi

# 两轮的账必须分开：否则汇总行会把经代理的失败写成「直连：github.com=rc7」，
# 看起来像镜像全挂、实际镜像根本没被测过。
BUCKET_LINE=$(grep -n 'DOWNLOAD_ATTEMPTS_PROXIED="$DOWNLOAD_ATTEMPTS"' "$UCORE" | head -n1 | cut -d: -f1)
DIRECT_LINE=$(grep -n 'download_file "$url" "$out" asset direct' "$UCORE" | head -n1 | cut -d: -f1)
if [ -n "$BUCKET_LINE" ] && [ -n "$DIRECT_LINE" ] && [ "$BUCKET_LINE" -lt "$DIRECT_LINE" ]; then
	ok "the proxied round is filed under its own label before the direct round starts"
else
	bad "the proxied round's failures would be reported as direct-link failures"
fi

# 一个 reality 节点没带 fp 就能让整个客户端实例起不来
# （FATAL initialize outbound[N]: uTLS is required by reality client）。
# 生成器必须补默认指纹，否则「少一个字段」= 整机断网。
if grep -q "node.type === 'anytls' || (node.tls === '1' && node.tls_reality === '1')" \
   "$PKG/root/etc/homeproxy/scripts/generate_client.uc"; then
	ok "a reality node without fp gets a default uTLS fingerprint (one node cannot break the config)"
else
	bad "a reality node without fp would emit reality without utls and the whole core refuses to start"
fi

# last-start 必须在所有早退分支之前写：它是 reload 风暴守卫的判据。只在启动
# 成功那一刻写，启动一失败就永远不前进 → 守卫失效 → procd 每 6 秒重启一轮。
LS_LINE=$(grep -n 'date +%s >"$RUN_DIR/last-start"' "$INIT" | head -n1 | cut -d: -f1)
ENSURE_LINE=$(grep -n 'CORE_SCRIPT" check' "$INIT" | head -n1 | cut -d: -f1)
if [ -n "$LS_LINE" ] && [ -n "$ENSURE_LINE" ] && [ "$LS_LINE" -lt "$ENSURE_LINE" ]; then
	ok "the reload-storm watermark is written before any early return (a failed start still advances it)"
else
	bad "a failed start never advances last-start, so the reload-storm guard stops working"
fi

# 「UI 下载节点」下拉已删除：它只作用于 sing-box 内建的 /upgrade/ui，
# 对 fetch_panel.sh 这条真正在用的路径毫无作用，留着只会误导。
if grep -q 'external_ui_download_detour' "$PKG/htdocs/luci-static/resources/view/homeproxy/client.js"; then
	bad "the dead 'UI download detour' dropdown is still in the panel settings"
else
	ok "the dead 'UI download detour' dropdown is gone from the panel settings"
fi

# 下载地址下拉里每个面板只留一条（GitHub 原地址）。之前同一份 Zashboard
# 列了 gh-proxy / ghproxy.net / 直连三条，看起来像三个不同面板，实际只是
# 同一个文件的三条路径 —— 而这三条现在由脚本自动选。
if grep -q "so.value('https://gh-proxy.com/" "$PKG/htdocs/luci-static/resources/view/homeproxy/client.js"; then
	bad "the UI download list still offers mirror-prefixed duplicates of the same dashboard"
else
	ok "the UI download list offers exactly one entry per dashboard"
fi

# 老配置里存的是带前缀的地址：load 时先剥掉前缀再匹配，否则会退化成「自定义」。
if grep -q 'stripPanelMirror' "$PKG/htdocs/luci-static/resources/view/homeproxy/client.js" \
   && grep -q 'const value = stripPanelMirror(uci.get' "$PKG/htdocs/luci-static/resources/view/homeproxy/client.js"; then
	ok "an old mirror-prefixed panel URL still shows up as its named preset"
else
	bad "an old mirror-prefixed panel URL would fall back to the Custom entry"
fi

# 「终端里敲 reload 就该真的重载」：登录 shell 直接 exec 时 $PPID 就是 shell，
# 之前落到「未识别」→ 按 mtime 判定 → 配置没变就跳过，与约定不符。
if grep -q '终端手动执行（登录 shell）' "$INIT" \
   && grep -q '\*终端手动执行\*' "$INIT"; then
	ok "a reload typed in an interactive shell is treated as a manual request"
else
	bad "a reload typed in an interactive shell may be skipped as unidentified"
fi

# 但被 shell 包一层执行（ash -c '...'）不能算手动：有脚本循环这么调的话，
# force=1 会把服务带成重载风暴。
if grep -q 'shell 包装调用' "$INIT"; then
	ok "a shell-wrapped reload is not forced (storm guard still applies)"
else
	bad "a shell-wrapped reload would be forced and could storm"
fi

# ── 配置文件管理：固定目录、白名单文件名、校验后切换 ─────────────────────
# 需求：/etc/config/ 下只认 homeproxy-* 命名；默认配置改名 homeproxy-default
# 且不进上传列表；切换前必须校验，格式错误不能覆盖当前配置；普通 LuCI
# 保存要写回当前选中的配置文件。
PROFILE_SH="$PKG/root/etc/homeproxy/scripts/config_profile.sh"
PROFILE_VIEW="$PKG/htdocs/luci-static/resources/view/homeproxy/configfile.js"
PROFILE_MENU="$PKG/root/usr/share/luci/menu.d/luci-app-homeproxy.json"

if [ -f "$PROFILE_SH" ] && grep -q 'PROFILE_DIR="/etc/config"' "$PROFILE_SH" \
   && grep -q 'homeproxy-default' "$PROFILE_SH"; then
	ok "configuration profiles live in /etc/config and the default is homeproxy-default"
else
	bad "configuration profiles do not use the fixed /etc/config directory or default name"
fi

# 文件名白名单必须在，且必须挡掉 homeproxy-back（apk 保留的旧文件）。
if grep -qF '*[!A-Za-z0-9._-]*' "$PROFILE_SH" \
   && grep -q 'homeproxy-back' "$PROFILE_SH"; then
	ok "profile names are whitelisted and apk's homeproxy-back is refused"
else
	bad "profile filenames are not whitelisted (path traversal or homeproxy-back would slip through)"
fi

# 切换/上传前都必须先校验：validate_file 被 switch 与 upload 两个分支调用。
if grep -q '^validate_file()' "$PROFILE_SH" \
   && sed -n '/^switch)/,/^;;/p' "$PROFILE_SH" | grep -q 'validate_file' \
   && sed -n '/^upload)/,/^;;/p' "$PROFILE_SH" | grep -q 'validate_file'; then
	ok "switching and uploading both validate the UCI file before touching the active config"
else
	bad "a broken profile could replace the active configuration without being validated"
fi

# 写盘必须是「临时文件 + mv」：BusyBox 上直接覆盖被中断会留下半截配置。
if grep -q 'atomic_copy()' "$PROFILE_SH" \
   && sed -n '/^atomic_copy()/,/^}/p' "$PROFILE_SH" | grep -q 'mv -f'; then
	ok "profile writes go through a temp file and rename (no half-written config)"
else
	bad "profile writes overwrite the target in place and can be left half-written"
fi

# 写入失败（典型是 overlay 写满）时，cp 留下的半截 .tmp.<pid> 必须清掉：
# 否则下一次 list 会把它当成一个合法配置显示在下拉里。
if sed -n '/^atomic_copy()/,/^}/p' "$PROFILE_SH" \
   | grep -Fq 'cp "$src" "$tmp" 2>/dev/null || { rm -f "$tmp"; return 1; }'; then
	ok "a failed profile copy removes its half-written temp file"
else
	bad "a failed profile copy leaves a homeproxy-*.tmp.* file behind"
fi

if grep -q 'isProfileName(line, false)' "$PKG/root/usr/share/rpcd/ucode/luci.homeproxy" \
   && grep -q '无法读取配置文件列表' "$PKG/root/usr/share/rpcd/ucode/luci.homeproxy"; then
	ok "profile list failures are reported as errors, not as fake configuration files"
else
	bad "profile list still turns its own error text into a selectable profile"
fi

if grep -q 'state.result === false' "$PROFILE_VIEW" \
   && grep -q 'loadError' "$PROFILE_VIEW"; then
	ok "the configuration page shows a profile-list failure instead of a fake entry"
else
	bad "the configuration page does not render profile-list errors"
fi

for method in config_profile_list config_profile_read config_profile_check \
              config_profile_switch config_profile_upload config_profile_delete; do
	if ! grep -q "${method}:" "$PKG/root/usr/share/rpcd/ucode/luci.homeproxy"; then
		bad "rpcd is missing ${method}"
	fi
done
if grep -q 'config_profile_list:' "$PKG/root/usr/share/rpcd/ucode/luci.homeproxy" \
   && grep -q 'config_profile_read:' "$PKG/root/usr/share/rpcd/ucode/luci.homeproxy" \
   && grep -q 'config_profile_switch:' "$PKG/root/usr/share/rpcd/ucode/luci.homeproxy" \
   && grep -q 'config_profile_upload:' "$PKG/root/usr/share/rpcd/ucode/luci.homeproxy" \
   && grep -q 'config_profile_delete:' "$PKG/root/usr/share/rpcd/ucode/luci.homeproxy"; then
	ok "rpcd exposes list / read / check / switch / upload / delete for configuration profiles"
else
	bad "rpcd does not expose the full configuration profile API"
fi

# 上传必须落到固定临时文件（ACL 已授写），名字由 RPC 参数决定而不是路径拼接。
if grep -q "/tmp/homeproxy_profile.tmp" "$PROFILE_SH" \
   && grep -q "/tmp/homeproxy_profile.tmp" "$PKG/root/usr/share/rpcd/acl.d/luci-app-homeproxy.json"; then
	ok "profile uploads land in the ACL-approved fixed temp file"
else
	bad "profile uploads use a path that the ACL does not allow (or an unsanitised one)"
fi

if grep -q 'homeproxy/configfile' "$PROFILE_MENU" \
   && grep -q '切换并应用' "$PROFILE_VIEW" \
   && grep -q 'uploadToTemp' "$PROFILE_VIEW"; then
	ok "the configuration-file tab exists before Service Status, with its own switch button"
else
	bad "the configuration-file tab or its explicit switch/apply button is missing"
fi

# ── 上传不许用 ui.uploadFile(path, node) ───────────────────────────────
# 它的第二个参数是「进度显示节点」，不是文件输入框。传一个 input 进去不会报错，
# 但函数发现「没有文件」就弹出自带的「请选择要上传的文件」对话框，逼用户再选
# 一次，第一次选的文件被丢掉（0.3.3 现场：点上传文件 → 选好 → 点打开 → 又弹框）。
# 三处上传（配置文件 / 证书 / 面板 ZIP）统一走 hp.uploadToTemp → cgi-upload。
if ! grep -rq 'ui.uploadFile(' "$PKG/htdocs/luci-static/resources" \
   && grep -q 'cgi-upload' "$PKG/htdocs/luci-static/resources/homeproxy.js" \
   && [ "$(grep -c 'this\.uploadToTemp(\|hp\.uploadToTemp(' "$PKG/htdocs/luci-static/resources/homeproxy.js" "$PROFILE_VIEW" 2>/dev/null | awk -F: '{s+=$2} END {print s}')" -ge 3 ]; then
	ok "all uploads POST to cgi-upload themselves instead of opening a second file dialog"
else
	bad "an upload still calls ui.uploadFile, which pops its own 'select the file' dialog and drops the chosen file"
fi

# 普通 LuCI 保存必须写回当前选中的配置文件，否则切过去的配置会被悄悄丢掉。
if grep -q 'config_profile.sh.*sync' "$INIT" \
   && grep -q 'current_profile' "$PROFILE_SH"; then
	ok "ordinary LuCI saves sync the active configuration back to the selected profile"
else
	bad "ordinary LuCI saves are not tied to the selected profile (edits would be lost on switch)"
fi

# 这个脚本与 config_guard.sh 一样是 644、一律用 `sh` 调用。守卫若写成
# `[ -x ... ]`，整条同步会**永远不执行**而且不留任何痕迹（真机踩过）。
if grep -q '\[ -f "$HP_DIR/scripts/config_profile.sh" \] && sh' "$INIT" \
   && ! grep -q '\[ -x "$HP_DIR/scripts/config_profile.sh" \]' "$INIT"; then
	ok "the start-path profile sync is guarded by -f, not -x (a 644 script would never run)"
else
	bad "the profile sync uses -x on a 644 script, so it silently never runs"
fi

# 手工改坏的配置（段名带 `-`、少引号、同名 option）不会让任何一步报错：uci 只是
# 静默跳过坏段，生成出来的配置里一个节点都不剩，而空配置对 `sing-box check` 完全
# 合法 —— 服务照样「已启动」，用户只看到所有节点都连不上，日志一句错误都没有
# （2026-10-30 现场：`config node 'homeproxy-test'` 让整份配置失效）。生成前必须
# 先整份解析一遍，把 uci 的行号写进日志。
if grep -q 'uci show "\$CONF"' "$INIT" \
   && grep -q 'UCI 语法错误' "$INIT" \
   && sed -n '/^start_service()/,/^}/p' "$INIT" | grep -q 'uci show "\$CONF"'; then
	ok "a broken UCI config is reported instead of silently generating an empty one"
else
	bad "a UCI parse error still yields a node-less config: no proxy, no log line"
fi

# 上传名的输入框不能预填示例（`placeholder: homeproxy-123` 看起来就像已经填好
# 的文件名，用户点上传会以为名字已定）；命名规则改由说明文字承担。
if ! grep -q "'placeholder'" "$PROFILE_VIEW" \
   && grep -q 'must be named homeproxy-<your-name>' "$PROFILE_VIEW"; then
	ok "the upload name field carries no pre-filled example; the hint states the homeproxy-* rule"
else
	bad "the upload name field is still pre-filled with an example (or the naming rule is unstated)"
fi

# UCI 配置没有扩展名：文件选择器一旦设 accept，Windows 上「打开」对话框就只剩
# 「自定义文件 (*.conf;*.uci)」，无后缀的 homeproxy 备份直接看不见（`*/*` 会被
# 浏览器折叠掉，放不了行）。所以这里必须不设 accept。
if ! grep -q "'accept'" "$PROFILE_VIEW" \
   && grep -q "'type': 'file'" "$PROFILE_VIEW"; then
	ok "the upload picker accepts every file (UCI configs have no extension)"
else
	bad "the upload picker filters by extension, so extension-less UCI configs are invisible"
fi

# 上传只留一个动作：点「上传文件」打开文件选择框，选完立刻上传，名字取自文件名
# （只切 .conf/.uci 这类真扩展名，homeproxy-0.2.15 的 .15 保留）。页面上不再有
# 名称输入框，也没有第二个「上传」按钮 —— 之前那两个框和两个按钮让人不知道先填谁。
if grep -q "uploadFile.addEventListener('click', () => fileInput.click())" "$PROFILE_VIEW" \
   && grep -q 'uploadProfile(name)' "$PROFILE_VIEW" \
   && ! grep -q 'nameInput' "$PROFILE_VIEW"; then
	ok "one upload button: picking a file uploads it right away, name taken from the file"
else
	bad "upload still needs a separate name box or a second button"
fi

# 上传必须挡大小：真实的 UCI 配置几十 KB，不设上限时误选一个镜像/日志就会被
# 写进 /etc/config（overlay 在 flash 上），写满之后连 uci commit 都会失败。
if grep -q '1048576' "$PROFILE_SH" \
   && grep -q 'size > 1048576' "$PROFILE_VIEW"; then
	ok "uploads are capped at 1 MB on both the page and the script"
else
	bad "upload has no size cap (a mis-picked file would land in /etc/config)"
fi


# 跑 uci show，通过才替换激活配置；失败时下拉必须退回当前生效的那个，
# 否则界面停在一个「看起来已选中、其实没生效」的选项上。
if ! grep -q '检查配置' "$PROFILE_VIEW" \
   && grep -q 'select.value = current' "$PROFILE_VIEW" \
   && sed -n '/^switch)/,/^;;/p' "$PROFILE_SH" | grep -q 'validate_file'; then
	ok "switch-and-apply validates first and rolls the selector back when it fails"
else
	bad "the check button is gone but apply neither validates nor rolls the selector back"
fi

# 删除必须是「按文件行 + 二次确认」，不能再有贴着选下拉的「删除选中配置」：
# 那种按钮一歪手就把另一份配置删了，而且删掉只能重新上传。
# 匹配时带上 `_(`：只禁掉那枚按钮本身，注释里提到它的名字不算犯规。
if ! grep -q "_('删除选中配置')" "$PROFILE_VIEW" \
   && grep -q 'ui.showModal(' "$PROFILE_VIEW" \
   && grep -q 'callDelete' "$PROFILE_VIEW"; then
	ok "delete is a per-file action behind a confirmation dialog"
else
	bad "delete is either missing per-file or still a one-click button next to the selector"
fi

# 每个已上传的配置都要能下载出来（备份/搬机器都用得上）：rpcd 回内容，
# 前端用 Blob + a[download] 落盘，文件名由界面决定。
if grep -q 'config_profile_read:' "$PKG/root/usr/share/rpcd/ucode/luci.homeproxy" \
   && grep -q 'callRead' "$PROFILE_VIEW" \
   && grep -q "download: name" "$PROFILE_VIEW"; then
	ok "each uploaded profile can be downloaded as a file"
else
	bad "uploaded profiles cannot be downloaded (no read RPC or no download link)"
fi

# 删除确认框里的两个按钮也必须用 cbi-button：只写 `btn` 会和页面其它按钮不同高
# （`btn` 是 LuCI 的 bootstrap 基线，cbi-button 自带 padding 与边框）。
if [ "$(grep -c "'class': 'cbi-button" "$PROFILE_VIEW")" -ge 5 ] \
   && ! grep -q "'class': 'btn'" "$PROFILE_VIEW"; then
	ok "dialog buttons share the cbi-button style used by the page buttons"
else
	bad "a dialog button still uses the bare btn class and will not line up"
fi

# 「上传文件」「刷新列表」「下载」统一成蓝色动作按钮（cbi-button-action）：这一页上
# 灰色默认按钮看着不像能点，用户明确要求这三个跟「切换并应用」一样是蓝色。
if [ "$(grep -c "'class': 'cbi-button cbi-button-action'" "$PROFILE_VIEW")" -ge 3 ]; then
	ok "upload / refresh / download share the blue action style"
else
	bad "one of upload / refresh / download is still a grey default button"
fi

# 标题下那段「管理 HomeProxy 配置文件…普通设置仍用右下角保存并应用…」用户要求去掉：
# 它是纯说明，占掉一整行，而下拉与按钮本身已经把用法摆出来了。
if ! grep -q 'Manage HomeProxy configuration files' "$PROFILE_VIEW"; then
	ok "no how-to paragraph under the page title"
else
	bad "the how-to paragraph under the page title is back"
fi

# 「状态」标签与「当前配置文件：xxx」都已去掉：当前配置在下面的下拉里就看得到，
# 再写一行只是重复；那一行只留一句校验说明（用户明确要求）。
if ! grep -q "_('Status')" "$PROFILE_VIEW" \
   && ! grep -q 'Current configuration file' "$PROFILE_VIEW"; then
	ok "the status row no longer repeats what the selector already shows"
else
	bad "a separate status row duplicates the active profile the selector shows"
fi

# 下拉的选中项必须靠 value 设定：把 `selected: false` 交给 E() 会写出
# selected="false"，而 HTML 里属性存在就算选中 —— 所有 option 都成选中态，
# 刷新后停下来的那一项不是当前配置（0.3.1 现场：状态写 default、下拉停 0.2.15）。
if grep -q 'select.value = current' "$PROFILE_VIEW" \
   && ! grep -q 'selected: name === current' "$PROFILE_VIEW"; then
	ok "the selector starts on the active profile (set by value, not by an attribute)"
else
	bad "the selector relies on a selected attribute that E() writes even when false"
fi

# LuCI 的 E() 不会跳过 null 子节点，它被当成文本节点渲染成字面 "null"（0.3.1
# 现场：「使用中」那一行的删除按钮位置就印着 null）。条件子节点只能用数组 push。
# 判据看结构而不是 grep 关键字：注释里提到这个写法时不该误报。
if grep -q 'const cells = \[' "$PROFILE_VIEW" \
   && grep -q 'cells.push(E(' "$PROFILE_VIEW"; then
	ok "conditional cells are pushed into an array (E would print a null child verbatim)"
else
	bad "a null child would render as the literal text null on the page"
fi

# 切换失败必须在主日志里留下原因（uci 的 Parse error 带 line/byte）：只闪一条
# 通知，页面一刷新就什么都不剩，用户只能反复重试。
if grep -q 'function profileLog' "$PKG/root/usr/share/rpcd/ucode/luci.homeproxy" \
   && sed -n '/config_profile_switch:/,/^[[:space:]]*},/p' "$PKG/root/usr/share/rpcd/ucode/luci.homeproxy" | grep -q '配置文件切换失败'; then
	ok "a failed profile switch writes its reason to the main log, not just a notification"
else
	bad "a failed profile switch leaves nothing in the log"
fi

# ── QUIC 不支持的节点：一次汇总，不再逐节点写两行 ────────────────────────
# 0.2.12 现场：内核文件不在 /usr/bin → rpcd 的 features 读不到任何 tag →
# 订阅里 18 个 hysteria2 节点被丢掉，而每个节点写两行日志（36 行噪音），
# 真正有用的「内核不可用」反而被埋掉，用户以为要重编内核。
if grep -q 'function note_skipped_quic' "$SUB_UC" \
   && [ "$(grep -c 'return note_skipped_quic(' "$SUB_UC")" -ge 8 ]; then
	ok "nodes dropped for missing QUIC support are collected, not logged one by one"
else
	bad "each QUIC node still writes its own two log lines (noise buries the real cause)"
fi

if ! grep -v '^[[:space:]]*\*' "$SUB_UC" | grep -q 'Please rebuild sing-box'; then
	ok "the misleading 'Please rebuild sing-box with QUIC support' line is gone"
else
	bad "the log still tells users to rebuild sing-box when the real cause may be a missing core"
fi

if grep -q '跳过 %d 个需要 QUIC 的节点' "$SUB_UC" \
   && grep -q 'isEmpty(sing_features.version)' "$SUB_UC"; then
	ok "the QUIC summary names the real reason (kernel missing) and lists the nodes once"
else
	bad "the QUIC skip summary cannot tell 'kernel missing' from 'built without QUIC'"
fi

# 失败原因必须排除「提示：…」这类建议性文案，否则真因被顶掉（0.2.13 现场
# 被引去查 NTP）。启动路径现在不下载了，这段逻辑落在异步启动器里：下载失败
# 时把具体原因写进 core_update.out，面板读的就是它。
if grep -q "grep -v '提示：'" "$PKG/root/etc/homeproxy/scripts/update_core_async.sh" \
   && grep -q "printf 'failed: %s" "$PKG/root/etc/homeproxy/scripts/update_core_async.sh"; then
	ok "the download failure reason prefers the concrete failure over the NTP hint"
else
	bad "the download failure reason can surface a hint line instead of the real cause"
fi

# ── 启动路径不许等内核下载（0.2.13 现场：apk 安装被卡 10 分钟）─────────
# start_service 只能做「本地就绪检查」，一旦缺内核就转后台，绝不能同步跑
# ensure（那会真的下 26 MB，期间还握着 procd 锁，面板点什么都在排队）。
if ! sed -n '/^start_service()/,/^}/p' "$INIT" | grep -q 'CORE_SCRIPT" ensure'; then
	ok "the start path never runs a synchronous core download"
else
	bad "start_service still blocks on the 26 MB core download while holding the procd lock"
fi

if sed -n '/^start_service()/,/^}/p' "$INIT" | grep -q 'CORE_SCRIPT" check' \
   && grep -q 'core=ready' "$PKG/root/etc/homeproxy/scripts/update_core.sh" \
   && grep -q 'core=unsupported' "$PKG/root/etc/homeproxy/scripts/update_core.sh"; then
	ok "the start path asks a local-only 'check' and can tell ready / missing / unsupported"
else
	bad "there is no local core check, so start must guess or download"
fi

# ── 后台派生必须关掉 procd 锁的 fd（1000）────────────────────────────
# init.d 的每个动作都在 procd 锁里跑，那把锁的 fd 是 1000（procd_lock 里 exec）。
# fd 会被后台子进程继承：父进程退出后锁仍被握着，之后所有 start / stop / reload
# 都卡在阻塞的 flock 上（最长十几分钟，表象是「点了没反应、日志一行不写」）。
# 更糟的是 update_core_async.sh 下完内核会回调 init.d start，那是在等自己继承
# 的那把锁 → 自锁，服务永远起不来（2026-10-30 设备实验证实继承成立）。
# 所以每处 `… &` 派生都要先 `exec 1000>&-`，两边数量必须一一对上。
spawns=$(grep -cE '(^|[^&])&[[:space:]]*\)?[[:space:]]*$' "$INIT")
lock_closers=$(grep 'exec 1000>&-' "$INIT" | grep -vc '^[[:space:]]*#')
if [ "$spawns" -gt 0 ] && [ "$spawns" -eq "$lock_closers" ] \
   && grep -q '1000>&- 2>/dev/null; prefetch_panel' "$INIT" \
   && grep -q '1000>&- 2>/dev/null; setsid' "$INIT"; then
	ok "every background spawn in init.d closes the procd lock fd (1000) first"
else
	bad "a background child inherits the procd lock fd, so later start/reload block ($spawns spawns vs $lock_closers closers)"
fi

# 下载一律走 HTTP/1.1：这些镜像/代理链路里 HTTP/2 会以 rc=92（stream error）
# 断流 —— 2026-10-30 现场 ghproxy.net 就是这样失败，日志里只写「返回码 92」。
# 每个 curl -fsSL 都必须带 --http1.1（HEAD 探测也带上，否则进度恒为「已下载 N」）。
h11_bad=''
for s in update_core fetch_panel fetch_rulesets; do
	f="$PKG/root/etc/homeproxy/scripts/$s.sh"
	# 逐个「curl -fsSL + 续行」块检查，不能只数总数：HEAD 那几条也带 http1.1，
	# 用「总数 >= GET 数」的话，删掉某一条 GET 的仍会假绿（试过，确实假的）。
	miss=$(grep -A1 'curl -fsSL' "$f" | awk '
		BEGIN { blk = "" }
		/^--$/ { if (blk !~ /--http1\.1/) n++; blk = ""; next }
		{ blk = blk $0 "\n" }
		END { if (blk !~ /--http1\.1/) n++; printf "%d", n + 0 }')
	[ "${miss:-0}" = "0" ] || h11_bad="$h11_bad $s($miss)"
done
if [ -z "$h11_bad" ]; then
	ok "every curl download forces HTTP/1.1 (HTTP/2 mirrors die with rc=92)"
else
	bad "a curl download can still negotiate HTTP/2 and fail with rc=92:$h11_bad"
fi

# ── cron 选择器必须单行，且字段名是「更新时间」 ──────────────────────────
# 两行版（星期一行 + 「更新时间(每天)」一行）看起来像两个独立字段，「(每天)」
# 还会和用户选中的「每周一」互相矛盾——2026-10-31 按用户要求合并回一行。
# 机制本身（alignCronEditorRow / watchCronEditorRow）随之删除，旧标题串不得回来；
# 新说明文字把「单条更新 + 2~3 秒重连 + 间隔 1~3 分钟」透给用户。
if ! grep -q 'alignCronEditorRow\|watchCronEditorRow\|Update time (daily)' "$PKG/htdocs/luci-static/resources/homeproxy.js" \
   && grep -q "'update_interval', _('Update time')" "$PKG/htdocs/luci-static/resources/view/homeproxy/client.js" \
   && grep -q 'leave 1-3 minutes between rule-sets' "$PKG/htdocs/luci-static/resources/view/homeproxy/client.js"; then
	ok "the cron selector is one row labelled Update time, with the per-slot description"
else
	bad "the cron selector split-row layout or its old labels came back"
fi

# ── 规则集定时更新必须「单条 + 只落盘、零断网」───────────────────────
# 21 条各配各的时刻时，每条更新完都重载内核 = 21 次断流。2026-11-21 用户
# 决定改为零断网：单条模式只下载落盘（--only），不 touch、不 reload——新
# .srs 待下次手动「重载服务」（界面按钮走 rpcd caller → force=1 永远执行，
# 不怕配置没变被跳过）或重启服务时生效。旧格式（不带段名）保留全量 +
# restart 兼容行为。
URS="$PKG/root/etc/homeproxy/scripts/update_rulesets.sh"
if grep -q "'\$update_time' '\$section'" "$INIT" \
   && grep -q '\--only "\$RULESET_SECTION"' "$URS" \
   && grep -q '不重载内核、不断网' "$URS" \
   && ! grep -q 'touch /etc/config/homeproxy' "$URS" \
   && ! grep -q 'reload </dev/null' "$URS" \
   && grep -q 'restart' "$URS"; then
	ok "the rule-set cron updates one rule-set per slot to disk only (zero downtime)"
else
	bad "the rule-set cron single-slot update regressed to reload/restart (network interruption)"
fi

# ── autostart 不能自指 / 不能在失败时启动 ──────────────────────────────
# fetch_rulesets.sh --autostart 在脚本内部回调 init.d start；而 init.d 用
# `pgrep -f fetch_rulesets.sh` 判断「是否已有任务在跑」，命中的正是调用者自己
# → 判定「已有任务在跑」→ 谁都不再下载，服务永久停着（2026-10-30 现场：
# geosite-apple / geosite-gfw 遇上 HTTP 000，autostart 报 rc=0，内核 8 分钟没起）。
# 两道闸：autostart 只在 failed=0 时执行；init.d 的 pgrep 排除 $$ 与 $PPID。
if grep -q 'AUTOSTART" = "1" \] && \[ "$failed" = "0"' "$PKG/root/etc/homeproxy/scripts/fetch_rulesets.sh" \
   && grep -q 'grep -vx -e "\$\$" -e "\$PPID"' "$INIT"; then
	ok "the rule-set autostart is skipped on failure and never counts its own caller as a running task"
else
	bad "a failed rule-set download still triggers a start that hits its own pgrep and stalls everything"
fi

# 让路兜底：init.d 的 sync_rulesets 看到有 fetch_rulesets.sh 在跑就 return 1
# （本次启动直接返回，不建 procd 实例），指望下载方 --autostart 拉起服务。
# 但 cron 的两条路径（update_rulesets.sh）都不带 --autostart，单条模式更是只
# 落盘不重启 —— 于是「cron 正在下载 → 用户重启/开机 → init.d 让路」会让服务
# 永久停着，没有任何人再 start。update_rulesets.sh 必须在下载成功后自己兜底。
URS2="$PKG/root/etc/homeproxy/scripts/update_rulesets.sh"
if grep -q 'hp_core_running' "$URS2" \
   && grep -q '让路兜底' "$URS2" \
   && grep -q '\[ "$rc" = "0" \] && ! hp_core_running' "$URS2" \
   && grep -q '/etc/init.d/homeproxy start' "$URS2"; then
	ok "a cron rule-set update starts the service itself when init.d yielded to it and nobody else would"
else
	bad "init.d can yield to a cron rule-set download that never starts the service, leaving it stopped forever"
fi

# core_guard 单例：start_service 每次启动都派生一个 guard，guard 失败又调
# init.d restart（= stop + start）→ 再派生一个，坏配置下按 2^n 增长，而每个
# guard 都有权 init.d stop，互相踩。必须有 pid 文件单例。
CGUARD="$PKG/root/etc/homeproxy/scripts/core_guard.sh"
if grep -q 'GUARD_PID_FILE' "$CGUARD" \
   && grep -q 'guard_is_alive' "$CGUARD" \
   && grep -q 'guard_cleanup' "$CGUARD" \
   && sed -n '/^if guard_is_alive; then/,/^fi$/p' "$CGUARD" | grep -q 'exit 0'; then
	ok "core_guard is a singleton, so its own restart retries cannot multiply into 2^n guards"
else
	bad "every core_guard retry spawns another guard; they fight and each may stop the service"
fi

# 面板下载让路必须用专用退出码 75（不能 exit 0）：调用方把 rc=0 当「下载成功」
# 弹「Successfully updated.」，而真正在下载的那个任务可能随后失败。
# 三个消费方（前端轮询、rpcd 同步路径、init.d ensure_panel）都必须认得 75，
# 且都不能因 75 回落到 Clash API（两份同时写 panel_dir）。
FPANEL="$PKG/root/etc/homeproxy/scripts/fetch_panel.sh"
UC="$PKG/root/etc/homeproxy/scripts/update_core.sh"
if grep -q 'exit 75' "$FPANEL" \
   && grep -q 'ps.rc === 75' "$PKG/htdocs/luci-static/resources/view/homeproxy/client.js" \
   && grep -q 'fetch_rc === 75' "$HPUC" \
   && grep -q 'panel_rc" -eq 75' "$INIT"; then
	ok "a panel download that yields to another task reports rc=75, and no caller mistakes it for success or refetches"
else
	bad "a yielding panel download still reports success, or a caller treats 75 as failure and starts a second download"
fi

# D) 单条规则集定时更新必须看下载结果：旧版不看 rc 就写「已更新 X」，
#    失败（网络不通 / URL 404）时日志照样宣布成功，只能靠文件 mtime 猜。
if grep -q '规则集定时更新：已更新 ${RULESET_SECTION}' "$URS2" \
   && sed -n '/规则集定时更新：已更新/,+3p' "$URS2" | grep -q '更新失败' \
   && sed -n '/^if \[ -n "\$RULESET_SECTION" \]; then$/,/^else$/p' "$URS2" | grep -q '\[ "\$rc" = "0" \]'; then
	ok "a single rule-set cron update reports failure instead of claiming success when the download failed"
else
	bad "a failed single rule-set update still logs '已更新', so success cannot be told from failure"
fi

# E) 全量规则集更新失败时不能清缓存 + restart：清缓存会抹掉 store_selected
#    手动选择；那次 restart 又会走 start_service → 规则集缺失 → 转后台 return 1，
#    等于把本来在跑的服务停掉，而下载刚刚失败、后台多半也补不上。
if sed -n '/^else$/,/^fi$/p' "$URS2" | grep -q '\[ "\$rc" != "0" \]' \
   && sed -n '/下载阶段失败/,+2p' "$URS2" | grep -q '不清缓存、不重启服务'; then
	ok "a failed full rule-set update neither clears cache.db nor restarts the service"
else
	bad "a failed full rule-set update still clears the cache and restarts, which can leave the service stopped"
fi

# F) 没走过 CI 的包（REFIND_TAG 仍是内核源码 tag）拼出的资产名必然 404。
#    必须明确拒绝并说明原因，而不是让用户对着「返回码 22 / HTTP 404」猜网络。
if grep -q '^ci_metadata_injected()' "$UC" \
   && sed -n '/^fetch_core_asset()/,/^}/p' "$UC" | grep -q 'ci_metadata_injected' \
   && sed -n '/^fetch_core_asset()/,/^}/p' "$UC" | grep -q '未注入发布标签'; then
	ok "a package built without CI metadata refuses the core download with a clear reason instead of 404ing"
else
	bad "a non-CI package still builds an impossible asset name and only reports generic 404s"
fi

# G) ensure 让路时持锁者不一定带 --start-after（面板按钮走 update，不带）。
#    那种情况下内核装好了却没人 start，服务一直停着 —— 必须自己兜底。
if sed -n '/^\t\tensure)$/,/^\t\t\t;;/p' "$UC" | grep -q '让路兜底' \
   && sed -n '/^\t\tensure)$/,/^\t\t\t;;/p' "$UC" | grep -q 'core_ready && core_variant_matches && ! service_running'; then
	ok "a yielding core ensure starts the service itself when the lock holder will not"
else
	bad "ensure yields to an update that never starts the service, leaving it stopped"
fi

# H) 面板下载与内核下载各自会 stop 服务走真直连，两边的 other_start_running()
#    只看 init.d start、互相看不见 → 交叉打断（两边各 start 一次，后者重启前者）。
#    两边都必须先看一眼对方在不在跑。
if sed -n '/^panel_download_running()/,/^}/p' "$UC" | grep -q 'etch_panel' \
   && sed -n '/^core_direct_retry()/,/^}/p' "$UC" | grep -q 'panel_download_running' \
   && sed -n '/^core_download_running()/,/^}/p' "$FPANEL" | grep -q 'pdate_core' \
   && sed -n '/^stop_service_for_direct()/,/^}/p' "$FPANEL" | grep -q 'core_download_running'; then
	ok "the panel and core downloaders see each other before stopping the service, so neither cuts the other off"
else
	bad "panel and core downloads stop the service blindly and can abort each other's transfer"
fi

# 三个后台 worker（内核 / 规则集 / 面板）收尾都会回调 init.d start 或 stop，所以
# 它们必须在入口就把继承来的锁 fd 关掉。只看 init.d 里的 `( … ) &` 不够：
# `start_core_download_in_background` 是**直接**调 update_core_async.sh --detach
# （不是 `&`），0.3.4 就漏在这条路径上 —— 内核下载 26 MB 期间锁被它占着，reload
# 全排队，下完回调 start 又等自己继承的锁 → 自锁，服务永远起不来（237 现场）。
worker_missing=''
for s in update_core_async fetch_rulesets fetch_panel; do
	grep -q 'exec 1000>&-' "$PKG/root/etc/homeproxy/scripts/$s.sh" || worker_missing="$worker_missing $s"
done
if [ -z "$worker_missing" ]; then
	ok "every background worker closes the inherited procd lock fd on entry"
else
	bad "a worker keeps the inherited procd lock fd:$worker_missing (start/reload block while it runs)"
fi

# 内核下载失败后 10 分钟内不再自动重试：用户网络不通时，每次「保存并应用」
# 都等于一次 reload，会把 26–34 MB 重新拉一遍，日志被刷满、流量白耗。
# 手动「更新内核」按钮不走这条路径（rpcd 直接 --detach），退避挡不住主动重试。
if sed -n '/^start_core_download_in_background()/,/^}/p' "$INIT" | grep -q 'core_update.rc' \
   && sed -n '/^start_core_download_in_background()/,/^}/p' "$INIT" | grep -q 'rc_age' \
   && sed -n '/^start_core_download_in_background()/,/^}/p' "$INIT" | grep -q 'lt 600'; then
	ok "a failed core download is not retried on every reload (10 minute backoff)"
else
	bad "every save-and-apply retries the 26 MB core download while the network is down"
fi

# check 必须是纯本地：分支里不许出现下载动作。
if ! sed -n '/^\t\tcheck)/,/^\t\t\t;;/p' "$PKG/root/etc/homeproxy/scripts/update_core.sh" \
   | grep -qE 'download_file|curl|wget|ensure_core'; then
	ok "the core check never touches the network (no curl / download_file inside)"
else
	bad "update_core.sh check performs a network operation"
fi

# 缺内核时转后台：启动器必须带 --start-after，下完自己把服务拉起来。
if grep -q 'start_core_download_in_background' "$INIT" \
   && sed -n '/^start_core_download_in_background()/,/^}/p' "$INIT" | grep -q -- '--detach --source "$src" --start-after'; then
	ok "a missing core is handed to the detached downloader, which starts the service afterwards"
else
	bad "a missing core is not handed to the background downloader (start would still block)"
fi

# 参数必须原样透传给 detach 出去的 worker，否则 --start-after 会被吞掉。
if sed -n '/--detach/,/^fi$/p' "$PKG/root/etc/homeproxy/scripts/update_core_async.sh" \
   | grep -q 'no /bin/sh "$0" "$@"\|/bin/sh "$0" "$@"'; then
	ok "the detached launcher passes its arguments through to the worker"
else
	bad "the detach stage drops --source / --start-after"
fi

if grep -q -- '--start-after' "$PKG/root/etc/homeproxy/scripts/update_core_async.sh" \
   && grep -q 'init.d/homeproxy start' "$PKG/root/etc/homeproxy/scripts/update_core_async.sh"; then
	ok "the background downloader starts the service itself once the core is in place"
else
	bad "the background downloader never starts the service, so the user must click again"
fi
# 启动服务必须**直接执行** init.d（它的 shebang 是 `#!/bin/sh /etc/rc.common`）。
# 写成 `sh /etc/init.d/homeproxy start` 会跳过 shebang：rc.common 没被 source，
# 函数定义完就结束，退出码 0 却什么都没做 —— 服务静默不启动、日志一行都没有。
if ! grep -q 'sh /etc/init.d/homeproxy start' "$PKG/root/etc/homeproxy/scripts/update_core_async.sh" \
   && grep -qE '^[[:space:]]*/etc/init.d/homeproxy start' "$PKG/root/etc/homeproxy/scripts/update_core_async.sh"; then
	ok "the post-download start executes init.d directly, so rc.common actually dispatches"
else
	bad "the post-download start bypasses the shebang and silently does nothing"
fi

if [ "$(grep -c -- '--source' "$INIT")" -ge 2 ] && grep -q 'LuCI「更新面板」按钮' "$HPUC"; then
	ok "every panel download caller names itself"
else
	bad "some panel download caller still runs without --source"
fi

UC="$PKG/root/etc/homeproxy/scripts/update_core.sh"
if grep -q -- '--source' "$UC" && grep -q '来源=${source}' "$UC"; then
	ok "update_core.sh records the trigger in core_download.log"
else
	bad "update_core.sh has no --source"
fi

# 离线包装好内核之后，正在跑的「内核缺失→后台下载」不能再白跑：
#  1) install.sh 停服务时先杀掉 /var/run/homeproxy/core_update.pid 指的任务并清状态文件；
#  2) update_core() 候选循环里每轮先复查 core_ready && core_variant_matches，就绪即 return 0。
if grep -q 'core_update.pid' "$ROOT/deploy/install.sh" \
   && sed -n '/^curl.*download\|core_update\.pid/,/^fi$/p' "$ROOT/deploy/install.sh" | grep -q 'kill'; then
	ok "install.sh stops a leftover core download task before deploying the offline core"
else
	bad "install.sh leaves a previously started background core download running after the offline core is installed"
fi

# 【顺序是硬要求】铺内核必须早于 apk 安装。
# 238 现场（0.4.72，2026-12-18 07:46）：apk 安装 luci-app-homeproxy 时会执行包内
# pre-deinstall / post-install，它们会 stop/start 服务；此刻 /usr/bin/sing-box 还
# 不存在 → start 里 check 返回 core=missing → 转后台下载 26–34 MB，而这份内核
# 马上就被 install.sh 铺好。现场证据：/usr/bin/sing-box 的 Birth 是 07:48:25
#（下载装的），install.sh 却在 07:46:32 就已 start；下载跑完还覆盖了内核。
# 判据：install.sh 里 `cp -f ./sing-box /usr/bin/sing-box` 的行号必须小于
#      `$PKG_INSTALL "$PKG_FILE"` 的行号。
INS="$ROOT/deploy/install.sh"
CP_LINE=$(grep -n '^cp -f \./sing-box /usr/bin/sing-box' "$INS" | head -n1 | cut -d: -f1)
PKG_LINE=$(grep -n '\$PKG_INSTALL "\$PKG_FILE"' "$INS" | head -n1 | cut -d: -f1)
case "$CP_LINE$PKG_LINE" in
	''|*[!0-9]*) bad "cannot locate the core copy / apk install lines in install.sh" ;;
	*)
		if [ "$CP_LINE" -lt "$PKG_LINE" ]; then
			ok "install.sh deploys the core before installing the apk, so the package scripts' start sees core=ready"
		else
			bad "install.sh installs the apk before the core is in place: the package scripts' start then triggers a needless 26-34 MB download"
		fi
		;;
esac

# apk 安装后必须再清一次残留下载：包脚本在极端情况下仍可能派生出一次下载
#（例如 apk 把 /usr/bin/sing-box 当作非本包文件清掉）。函数必须被调用两次。
if grep -q '^hp_kill_core_download()' "$INS" \
   && [ "$(grep -c '^hp_kill_core_download$' "$INS")" -ge 2 ]; then
	ok "install.sh re-checks for a leftover core download after the apk install too"
else
	bad "install.sh only clears the leftover core download once, so the apk step can still leave one running"
fi

if sed -n '/^update_core()/,/^}/p' "$UC" | grep -q 'core_ready && core_variant_matches' \
   && sed -n '/^update_core()/,/^}/p' "$UC" | grep -q 'was_ready'; then
	ok "update_core re-checks core_ready during the candidate loop and stops once the core is ready"
else
	bad "update_core keeps downloading even after the core becomes ready (offline install raced it)"
fi

# 「就绪即停」只对「开始时还没就绪」的下载生效：面板「更新内核」按钮是强制重下，
# 内核已就绪也必须照下，否则按钮点了没反应。
if sed -n '/^update_core()/,/^}/p' "$UC" | grep -q '\[ "$was_ready" = "0" \] && core_ready'; then
	ok "the ready-bailout in update_core still lets the manual 'update core' button force a re-download"
else
	bad "the ready-bailout would make the manual core-update button a no-op when the core is already current"
fi

# 一次 curl 可能跑几十分钟，只在候选轮次之间复查来不及：进度轮询里也必须能中断，
# 并且用返回码 3 把「没必要下了」和「下载失败」区分开，别再去试下一个候选。
if sed -n '/^download_file()/,/^}/p' "$UC" | grep -q 'CORE_BAILOUT' \
   && sed -n '/^download_file()/,/^}/p' "$UC" | grep -q 'return 3' \
   && sed -n '/^fetch_core_asset()/,/^}/p' "$UC" | grep -q 'return 3' \
   && sed -n '/^download_and_install_impl()/,/^}/p' "$UC" | grep -q 'return 3'; then
	ok "an in-flight core download is aborted mid-transfer once the offline install supplies the core"
else
	bad "the core download keeps running for minutes after the offline install already supplied the core"
fi

if grep -q 'LuCI「更新内核」按钮' "$PKG/root/etc/homeproxy/scripts/update_core_async.sh"; then
	ok "the LuCI core-update button names itself in the log"
else
	bad "update_core_async.sh does not pass --source"
fi

# 镜像列表里放过两个已经注销的域名（hub.gitmirror.com / github.moeyy.xyz）：
# 每次下载都要白等一次 NXDOMAIN，日志里留下 `返回码 6`，用户会以为是自己
# 路由器 DNS 坏了。2026-10-28 现场 nslookup 实测两个域名都是 NXDOMAIN。
# 只判赋值那一行：注释里会提到这些域名（说明它们为什么被移除）。
MIRROR_LINE="$(grep '^GH_PROXY_PREFIXES=' "$UC" | head -n1)"
case "$MIRROR_LINE" in
	*hub.gitmirror.com*|*github.moeyy.xyz*)
		bad "the core mirror list still holds a dead domain (NXDOMAIN since 2026-10-28)" ;;
	*gh-proxy.com*)
		ok "the core mirror list no longer holds the dead domains" ;;
	*)
		bad "GH_PROXY_PREFIXES is missing or unrecognised" ;;
esac

if grep -q '^GH_PROXY_PREFIXES="https://gh-proxy\.com/ https://ghproxy\.net/' "$UC"; then
	ok "the two mirrors measured reachable lead the core download list"
else
	bad "the core download list does not lead with the mirrors that actually work"
fi

# 全源失败时，真正的原因常常是「当前代理节点已失效」而不是镜像挂了：
# 服务运行时路由器自身出站被 tproxy 劫持，curl 拿到的不是直连。
# 这时必须停一次服务（firewall_teardown 撤掉劫持）再用真直连重试一轮。
if grep -q 'core_direct_retry' "$UC" \
   && grep -q '/etc/init\.d/homeproxy stop' "$UC" \
   && grep -q 'core_direct_retry "$asset_url"' "$UC"; then
	ok "a fully failed core download retries over a real direct link (service stopped first)"
else
	bad "core download never falls back to a genuine direct connection"
fi

if grep -q 'core_direct_restore' "$UC" && grep -q '/etc/init\.d/homeproxy start' "$UC"; then
	ok "the service is restarted no matter how the direct retry ends"
else
	bad "the service stays stopped after a direct retry"
fi

# 失败收口必须带上每个源的返回码（6=域名解析失败、28=超时、22=HTTP 4xx/5xx），
# 只写「下载失败」用户分不清是自家网络坏了还是镜像失效。
if grep -q 'DOWNLOAD_ATTEMPTS' "$UC" \
   && grep -q 'rc${rc}/http${LAST_HTTP:-000}' "$UC" \
   && grep -q '所有源都不可用' "$UC"; then
	ok "a failed core download lists every source with its return code"
else
	bad "a failed core download reports only a bare 'download failed'"
fi

# 「启用 UPX 压缩」默认关闭；关闭 -> 未压缩，开启 -> UPX。保存并应用时
# 按开关切换形态，即使版本相同也切换；老配置缺项仍按关闭处理。
if grep -q "option core_upx '0'" "$PKG/root/etc/config/homeproxy" \
   && grep -q "form.Flag, 'core_upx'" "$CJS" \
   && sed -n "/form.Flag, 'core_upx'/,+3p" "$CJS" | grep -q 'o.default = o.disabled' \
   && sed -n '/^core_upx_enabled()/,/^}/p' "$UC" | grep -q '\[ -z "\$v" \] && v=0'; then
	ok "UPX compression is unchecked by default and defaults to the uncompressed core"
else
	bad "UPX compression is not disabled by default, not exposed, or ignores explicit 1"
fi

# 安装必须同目录暂存再 mv，且空间不足时返回 2；不能再把 /tmp 里的解压文件
# 直接跨文件系统 mv 到 overlay（234 现场就是这样把内核截断的）。
if grep -q '^CORE_INSTALL_MARGIN=' "$UC" \
   && sed -n '/^extract_and_install()/,/^}/p' "$UC" | grep -q 'return 2' \
   && ! sed -n '/^extract_and_install()/,/^}/p' "$UC" | grep -q 'mv -f "$bin" "$CORE_BIN"'; then
	ok "core install prechecks space and stages the binary on the target filesystem before replacing"
else
	bad "core install can still truncate the existing core when the target filesystem is full"
fi

# 开关是“选哪个内核形态”，不是“空间不足时才回退 UPX”：关闭只下未压缩，
# 开启只下 -upx，失败保留现有内核。
if grep -q '^core_variant_wanted()' "$UC" \
   && grep -q '^core_installed_variant()' "$UC" \
   && sed -n '/^download_and_install_impl()/,/^}/p' "$UC" | grep -q 'upx_asset_for_asset' \
   && grep -q '未压缩内核安装成功' "$UC" \
   && grep -q 'UPX 压缩内核安装成功' "$UC" \
   && ! grep -q '自动改用 UPX 压缩内核' "$UC"; then
	ok "the checkbox selects the downloaded core variant instead of only falling back on low space"
else
	bad "the core updater still treats UPX as a fallback instead of the selected variant"
fi

# 版本已就绪但形态不符时，check 必须能区分；只有保存并应用/手动重载才切换，
# 避免默认关闭时每次开机都重下未压缩内核。
if grep -q 'core=variant' "$UC" \
   && grep -q 'HP_CORE_SYNC_VARIANT' "$INIT" \
   && grep -q 'start_core_download_in_background "保存并应用（切换内核压缩形态）" 1' "$INIT"; then
	ok "Save & Apply forces a same-version core variant switch without retrying on every boot"
else
	bad "core variant changes are not tied to Save & Apply / manual reload"
fi

if sed -n '/^download_and_install()/,/^}/p' "$UC" | grep -q 'clear_cache'; then
	ok "the downloaded core archive cache is cleared after install finishes"
else
	bad "the core archive cache is left behind after install"
fi

if grep -q 'CORE_SHA256_AMD64_UPX' "$UC" \
   && grep -q '\*-linux-amd64-musl-upx.tar.gz' "$UC" \
   && grep -q 'musl-upx.tar.gz' .github/workflows/build-deploy.yml \
   && grep -q 'upx -9 --no-progress' .github/workflows/build-deploy.yml; then
	ok "release builds a checksummed UPX core so devices do not need a local upx binary"
else
	bad "UPX core assets or their built-in checksums are not wired into the release"
fi

# 新版 LuCI 主题给 .cbi-value 加了 18px 下外边距，比 0.4.49 时代松很多。
# 客户端设置页必须用 .homeproxy-client-form 作用域收回行距，且只影响本页；
# 不许改全局 .cbi-value，否则其它插件/弹窗一起变形。
if grep -q '.homeproxy-client-form .cbi-value {' "$CJS" \
   && sed -n '/\.homeproxy-client-form \.cbi-value {/,/}/p' "$CJS" | grep -q 'margin-bottom: 10px' \
   && sed -n '/\.homeproxy-client-form \.cbi-value {/,/}/p' "$CJS" | grep -q 'line-height: 1.4' \
   && sed -n '/\.homeproxy-client-form \.cbi-value-description {/,/}/p' "$CJS" | grep -q 'line-height: 1.25' \
   && grep -q "node.classList.add('homeproxy-client-form')" "$CJS" \
   && ! grep -q '^\.cbi-value {' "$CJS"; then
	ok "client settings clamp the new theme's .cbi-value spacing inside the page scope only"
else
	bad "client settings still inherit the new theme's 18px .cbi-value spacing or leak the override globally"
fi

# 客户端设置页不得再给 #maincontent 加宽（hp-wide-container）：此前只有这一页
# 通栏、其余一级选项卡被新主题锁在 1180px，观感不一致（2026-12-05 用户反馈）。
# 按用户要求统一为 iStoreOS 其它插件的默认 1180px 居中容器。
# （断言见下方「客户端页内容区宽度」小节，避免重复。）

# SectionValue 会生成 .cbi-value > .cbi-section 包一层。外层的下外边距和
# 内层 section-node 的下内边距会一起压在最后一个真实设置项后面，让下一个
# 顶层开关（例如「启用 UPX 压缩」）前面凭空多出约 24px。后续如果换主题或
# 重构渲染逻辑，这两个标记和规则必须一起保留，否则缝隙会回来。
if grep -q "section.parentElement.classList.add('hp-sectionvalue')" "$CJS" \
   && sed -n '/\.homeproxy-client-form \.cbi-value\.hp-sectionvalue {/,/}/p' "$CJS" | grep -q 'margin-bottom: 0' \
   && sed -n '/\.homeproxy-client-form \.cbi-value\.hp-sectionvalue > \.cbi-section > \.cbi-section-node {/,/}/p' "$CJS" | grep -q 'padding-bottom: 0'; then
	ok "SectionValue wrappers keep only the inner row gap instead of doubling it"
else
	bad "SectionValue wrappers still add their own bottom gap after the last setting row"
fi

# ── 客户端页内容区宽度：与其它一级选项卡一致（2026-12-05 用户定稿）──────
# 早期曾用 hp-wide-container 让本页通栏；后来发现这导致「只有客户端设置一页
# 通栏、其余页被新主题锁 1180px」。用户要求统一：本页不再加宽，沿用主题默认
# 1180px 居中容器。此断言由下方「客户端页不得再加 hp-wide-container」覆盖，
# 这里只确认旧的加宽逻辑（add / observer）已彻底移除。
if ! grep -q "classList.add('hp-wide-container')" "$CJS" \
   && ! grep -q 'maincontent.hpWideObserver' "$CJS"; then
	ok "client page width logic removed (uses the default 1180px container like other tabs)"
else
	bad "client page still ships the old hp-wide-container logic"
fi

# ── 轮询回调离开页面必须自注销（2026-12-05 用户反馈「其它页卡几秒」） ────────
# LuCI 是 SPA，换页只替换 DOM 不注销 poll 回调：client-status（每周期 3 个
# RPC）、日志面板（每周期读 4~6 个文件）都会变成孤儿循环，把 rpcd 占住。
# 两处都必须有「锚元素不在文档里就自注销」的守卫；routing-node-status 早已带守卫。
if grep -q "getElementById('homeproxy_status_panel'" "$CJS" \
   && grep -q 'let statusMounted = false' "$CJS" \
   && grep -q "hp.pollRemove('client-status')" "$CJS" \
   && grep -q 'let mounted = false' "$LOGVIEW" \
   && grep -q 'setTimeout(stop, 0)' "$LOGVIEW" \
   && grep -q "join('/') !== requestPath" "$NODE_JS" \
   && grep -q "hp.pollRemove('subscription-update')" "$NODE_JS"; then
	ok "orphaned poll callbacks unregister themselves once their page DOM is gone"
else
	bad "a poll callback keeps firing (RPC storm) after its page is torn down"
fi

# ── 日志页：同一刷新周期去重（避免每个日志文件被读两遍导致切页卡顿）─────────
# LuCI Poll.start() 注册后会立即同步跑一轮 refresh，而 logview.start() 又手动
# refresh(true) 一次，两次挨着触发 → 4~5 个日志文件各读两遍（8~10 个
# cgi-download 请求），大文件时点「运行日志」明显卡（2026-12-05 用户反馈）。
# 用 in-flight Promise 把同一瞬间的重复刷新合并成一次。
if grep -q 'let inflight = null' "$LOGVIEW" \
   && grep -q 'if (inflight)' "$LOGVIEW" \
   && grep -q 'return inflight' "$LOGVIEW" \
   && grep -q 'inflight = null' "$LOGVIEW"; then
	ok "log panel coalesces concurrent refreshes (each log file read once, not twice)"
else
	bad "log panel double-reads every log file per refresh: switching to 运行日志 is slow on large logs"
fi

# 策略组/规则/DNS 表列多时，名称列会被压成几个汉字宽，中文标签逐字换行
# （现场截图：「默认代理置顶」排成竖排）。名称格必须 nowrap，让表格按最长
# 名称分配宽度；仍只在本页作用域内生效。
if sed -n '/\.homeproxy-client-form \.cbi-section-table td\.cbi-section-table-titles {/,/}/p' "$CJS" | grep -q 'white-space: nowrap'; then
	ok "the table name/label column stays on one line instead of wrapping per character"
else
	bad "the table name/label column can still be squeezed into vertical single characters"
fi

# 名称列和表头都不允许换行；策略组标签也必须单行。宽屏下不能把内容区
# 继续锁宽挤表格（2026-12-05 起完全不设上限：argon 不锁宽，锁宽的主题
# 由 hp-wide-container 解除）；窄屏下表格按内容取宽并在表格区域内横向滚动。
if sed -n '/\.homeproxy-client-form \.cbi-section-table th,/,/}/p' "$CJS" | grep -q 'white-space: nowrap' \
   && sed -n '/\.homeproxy-client-form \.cbi-section-table \.hp-chip-list-5 {/,/}/p' "$CJS" | grep -q 'flex-wrap: nowrap' \
   && sed -n '/\.homeproxy-client-form \.cbi-section-table \.hp-chip-list-5 {/,/}/p' "$CJS" | grep -q 'max-width: none' \
   && sed -n '/\.homeproxy-client-form \.cbi-tblsection {/,/}/p' "$CJS" | grep -q 'overflow-x: auto' \
   && sed -n '/\.homeproxy-client-form \.cbi-section-table {/,/}/p' "$CJS" | grep -q 'width: max-content' \
   && grep -q '@media (max-width: 1600px)' "$CJS" \
   && grep -q 'max-width: 220px' "$CJS"; then
	ok "client tables keep headers and chip labels single-line (nowrap / horizontal scroll inside the 1180px container)"
else
	bad "the client page's table headers or chip labels can still wrap"
fi

if sed -n '/\.cbi-section-create-row {/,/}/p' "$CJS" | grep -q 'flex-wrap: nowrap' \
   && sed -n '/\.cbi-section-create-row > \.cbi-section-create-name {/,/}/p' "$CJS" | grep -q 'flex: 0 1 340px' \
   && sed -n '/\.cbi-section-create-row > \.cbi-button-add {/,/}/p' "$CJS" | grep -q 'height: 38px' \
   && sed -n '/\.cbi-section-create-name::placeholder {/,/}/p' "$CJS" | grep -q 'opacity: .65' \
   && grep -q "input.placeholder = _('Name')" "$CJS" \
   && grep -q "input.setAttribute('aria-label', _('Name'))" "$CJS"; then
	ok "the add box is a compact composer with a shorter name field and a same-row button"
else
	bad "the add box still stretches the name field across the table and wraps the button"
fi

# 手机端 LuCI 会给带 data-title 的单元格生成列名伪元素。策略组表已有表头，
# 每个复选框上方再重复一遍「启用」会把行撑成两行、浪费宽度。
if grep -Fq '.homeproxy-client-form .cbi-tblsection > .cbi-section-table td[data-title]::before' "$CJS" \
   && sed -n '/td\[data-title\]::before {/,/}/p' "$CJS" | grep -q 'display: none'; then
	ok "mobile table cells do not repeat the column label above each checkbox"
else
	bad "mobile table cells still repeat the \"启用\" label above every checkbox"
fi

# 「默认出站（漏网之鱼）」下拉里那个 nil 选项其实是整个插件的总开关：选它
# start_service 直接 return 1，插件完全不运行。旧文案 `Disable (the service)`
# 被读成「禁用漏网之鱼这条规则」，于是用户配好一堆规则却发现插件不起来。
CJS2="$PKG/htdocs/luci-static/resources/view/homeproxy/client.js"
if grep -q "'nil', _('Stop the plugin')" "$CJS2" \
   && grep -q 'stops the service entirely' "$CJS2"; then
	ok "the default-outbound nil option says plainly that it stops the whole plugin"
else
	bad "the \"Disable\" default-outbound option still hides that it stops the service"
fi

# 订阅：批量按钮、单个机场按钮、定时任务，以前在日志里都只写「手动」。
#
# 这条判据原来只 grep `exists(ARGV)`，于是**实现有、行为死**也照样绿：
# ucode 的 exists 是编译期形式，只认当前作用域声明过的标识符，对运行期
# 注入的全局 ARGV 恒为 false（237 现场，2026-11-01：同一时刻 exists=false、
# type=array、length=2）。整段分支被跳过，cli_source 永远是空串，面板按钮
# 触发的更新在日志里写成「手动（终端/SSH）」，0.3.9 白挂了一个版本。
# 所以这里把那段守卫原样抽出来、真跑一次：有 ucode 就必须解析出给定的值。
SUB="$PKG/root/etc/homeproxy/scripts/update_subscriptions.uc"
ARGV_OUT='(no ucode)'
if command -v ucode >/dev/null 2>&1; then
	ARGV_PROBE="$WORK/argv_probe.uc"
	{ sed -n "/^let cli_source = '';/,/^}$/p" "$SUB"
	  printf '%s\n' 'printf("%s", cli_source);'
	} > "$ARGV_PROBE"
	ARGV_OUT=$(ucode "$ARGV_PROBE" --source 'SELFTEST-SOURCE' 2>&1)
fi

# 只在**代码行**里找：注释里提到 exists(ARGV) 是为了解释它为什么不能用，
# 不能把注释也算成「还在用」（第一版就因此假红了一次）。
if grep -vE '^[[:space:]]*(#|\*|/[/*])' "$SUB" | grep -q 'exists(ARGV)'; then
	bad "update_subscriptions.uc guards ARGV with exists(), a compile-time form that is always false for the runtime global"
elif ! grep -q "type(ARGV) === 'array'" "$SUB" \
   || ! grep -q "argv\[i\] === '--source'" "$SUB" \
   || ! grep -q 'cli_source ||' "$SUB"; then
	bad "update_subscriptions.uc does not read --source from ARGV: the trigger cannot be told apart"
elif [ "$ARGV_OUT" = 'SELFTEST-SOURCE' ]; then
	ok "update_subscriptions.uc reads --source from ARGV (guard executed, not just grepped)"
elif [ "$ARGV_OUT" = '(no ucode)' ]; then
	ok "update_subscriptions.uc reads --source from ARGV (text check only: no ucode in this environment)"
else
	bad "the extracted ARGV guard printed '$ARGV_OUT' instead of the --source value (exists()/type() guard broken)"
fi

# 429 是机场限流，不是「这条路不通」：旧版「直连被限流后立刻换代理再打一次」
# 已在 0.4 的互斥模型里移除（勾选=只代理、不勾=只直连，没有跨模式重试）。
# 这里仍要钉住 rate_limited() 本身判得对，且失败汇总行仍据此区分「限流」与
# 「路由不通」，否则限流会被误报为代理/直连故障，引导用户去查错方向。
RATE_OUT='(no ucode)'
if command -v ucode >/dev/null 2>&1; then
	RATE_PROBE="$WORK/rate_probe.uc"
	{
		printf '%s\n' 'function isEmpty(v) { return v == null || length(v) == 0; }'
		sed -n '/^function rate_limited/,/^}$/p' "$SUB"
		printf '%s\n' 'let bad = 0;'
		printf '%s\n' 'function chk(name, r, want) { const got = rate_limited(r); if (got !== want) { printf("FAIL %s got=%s want=%s\n", name, got, want); bad++; } }'
		printf '%s\n' 'chk("429", { body: "", exitcode: 22, headers: "curl: (22) The requested URL returned error: 429" }, true);'
		printf '%s\n' 'chk("503", { body: "", exitcode: 22, headers: "curl: (22) The requested URL returned error: 503" }, false);'
		printf '%s\n' 'chk("dns", { body: "", exitcode: 6, headers: "Could not resolve host" }, false);'
		printf '%s\n' 'chk("body", { body: "dm1lc3M6Ly8=", exitcode: 0, headers: "" }, false);'
		printf '%s\n' 'chk("429body", { body: "error", exitcode: 22, headers: "curl: (22) err 429" }, false);'
		printf '%s\n' 'printf("bad=%d\n", bad);'
	} > "$RATE_PROBE"
	RATE_OUT=$(ucode "$RATE_PROBE" 2>&1)
fi

if grep -Fq 'function rate_limited(response)' "$SUB" \
   && grep -Fq "match(response.headers ?? '', /error: 429/)" "$SUB" \
   && grep -Fq 'rate_limited(response)' "$SUB" \
   && { [ "$RATE_OUT" = 'bad=0' ] || [ "$RATE_OUT" = '(no ucode)' ]; }; then
	ok "429 is still classified by rate_limited() and surfaces in the failure summary"
else
	bad "the 429 classification regressed, or the rate_limited probe disagreed: $RATE_OUT"
fi

# 0.2.7 起按钮不再自己 exec 脚本（改成 rpcd 起脱管进程），触发来源的字符串
# 随之搬进 update_subscriptions_async.sh —— 判据跟着实现走，否则会假红。
if grep -q 'LuCI「更新全部订阅」按钮' "$PKG/root/etc/homeproxy/scripts/update_subscriptions_async.sh"; then
	ok "the \"update N subscriptions\" button names itself in the log"
else
	bad "the batch subscription update button still logs as a bare 手动"
fi

if grep -q -- '--source "定时任务' "$PKG/root/etc/homeproxy/scripts/update_crond.sh" \
   && grep -q -- '--source "面板单个机场' "$PKG/root/etc/homeproxy/scripts/update_provider.sh"; then
	ok "cron and the per-airport button both name themselves"
else
	bad "subscription triggers are not all named in the log"
fi

# 面板「单机场更新」的取 id 路径必须有两条：补丁 004 把 md5(订阅URL) 写进
# /var/run/homeproxy/provider-update-id 后**不带参数** exec 脚本，所以脚本
# 除了 $1 还必须回落到读请求文件。237 现场两连击：
#   · 只读 $1 → `提供者标识非法（''）` → 面板按钮点了没反应；
#   · 用 `tr -d '[:space:]'` 去空白 → BusyBox tr 把 a/c/e/s/p 一起删，
#     32 位 hash 削成 28 位 → `标识长度不是 32 位`。
UPD_SH="$PKG/root/etc/homeproxy/scripts/update_provider.sh"
if grep -q 'REQUEST_FILE="\$RUN_DIR/provider-update-id"' "$UPD_SH" \
   && grep -q '\[ -s "\$REQUEST_FILE" \]' "$UPD_SH" \
   && grep -q 'tr -d' "$UPD_SH"; then
	ok "update_provider.sh falls back to the request file written by the panel"
else
	bad "update_provider.sh only reads \$1: the panel's update button silently does nothing"
fi

if ! grep -q "tr -d '\[:space:\]'" "$UPD_SH"; then
	ok "update_provider.sh does not use tr '[:space:]' (BusyBox deletes a/c/e/s/p)"
else
	bad "update_provider.sh uses tr '[:space:]': BusyBox mangles the 32-byte hash"
fi

# 「只更新一个机场」必须由**来源**决定，不能只看 provider-update-id 在不在。
# 历史 bug：该文件写进去后没人删，于是点过一次单机场更新，之后每次 cron 都只
# 更新那一个机场 —— 238 现场 03:00 定时任务日志「共 1 个订阅」，只更了 LX，
# 其余 3 个机场永远不更新。
UPD_UC="$PKG/root/etc/homeproxy/scripts/update_subscriptions.uc"
if grep -q 'provider_update_trigger' "$UPD_UC" \
   && grep -q 'match(cli_source, /面板单个机场/)' "$UPD_UC" \
   && grep -q "rm -f ' + RUN_DIR + '/provider-update-id'" "$UPD_UC"; then
	ok "only the panel single-airport path filters by update id; stale ids are cleared"
else
	bad "update id filtering is not scoped to the panel path: cron would update a single airport"
fi

# 面板「单机场更新」的标识有两种形态，必须都认。
# 004 补丁写的是 **provider.url** 的 md5；而 provider.url 在镜像就位后是
# `http://127.0.0.1:8595/<grouphash>.sub`（方案 D，见 generate_client.uc），
# 它的 md5 与 grouphash 不等。237 现场（0.4.59，2026-12-06 15:03）：面板点 LY，
# 日志 `Provider 92f3b6ec… does not match any subscription.`，而
# 92f3b6ec… = md5('http://127.0.0.1:8595/d2a7847e….sub')，LY 真实 hash 是
# d2a7847e… —— 六个机场的单机场更新全部 rc=1。
if grep -q 'function provider_identity_hashes' "$UPD_UC" \
   && grep -q 'function subscription_matches_identity' "$UPD_UC" \
   && grep -q "http://127.0.0.1:%d/%s.sub" "$UPD_UC" \
   && grep -q 'subscription_matches_identity(url, provider_update_id)' "$UPD_UC"; then
	ok "panel update id accepts both the subscription hash and the loopback mirror hash"
else
	bad "panel update id only matches md5(subscription url): every per-airport update fails once the mirror exists"
fi

# 镜像端口的唯一来源：generate_client.uc 用 8595，本脚本的标识推导也必须一致。
if grep -q '127.0.0.1:8595' "$PKG/root/etc/homeproxy/scripts/generate_client.uc" \
   && grep -q 'PROVIDER_MIRROR_PORT = 8595' "$UPD_UC"; then
	ok "mirror port 8595 is consistent between generate_client.uc and the update id"
else
	bad "mirror port drifted between generate_client.uc and update_subscriptions.uc"
fi

# ── 订阅更新：成功才允许碰服务（0.2.2 用户定稿） ────────────────────────────
# 「更新成功应该会重载服务，更新不成功不应该影响当前服务」。旧版两处违反：
#   · 下载前就 stop（所谓绕过自身代理），失败再 start 回来——失败也断流一次；
#   · [FATAL ERROR] 兜底无条件 stop+start——更新崩了还把正在跑的代理重启一遍。
# 现在服务必须全程活着：main() 里只许成功路径末尾那一处 stop+start；下载前
# 的 stop 与失败路径里的 start/stop 全部不允许出现。
SUB_RESTART_HITS=$(grep -c "init_action('homeproxy', 'restart')" "$SUB")
SUB_STOP_HITS=$(grep -c "init_action('homeproxy', 'stop')" "$SUB")
SUB_START_HITS=$(grep -c "init_action('homeproxy', 'start')" "$SUB")
if [ "$SUB_RESTART_HITS" = 1 ] && [ "$SUB_STOP_HITS" = 0 ] && [ "$SUB_START_HITS" = 0 ] \
   && ! grep -q "log('Stopping service...')" "$SUB" \
   && ! grep -q "log('Starting service...')" "$SUB" \
   && sed -n '/^\tif (need_restart)/,/^\t}/p' "$SUB" | grep -q "init_action"; then
	ok "subscription update touches the service only on success (one restart)"
else
	bad "a failed subscription update can stop or restart the running service ($SUB_RESTART_HITS restart / $SUB_STOP_HITS stop / $SUB_START_HITS start)"
fi

# ── 订阅更新：没有主节点时自动挑一个（0.2.5 现场实测） ───────────────────────
# 两种配置会走到这里：
#   ① 从备份恢复的旧配置：`config` 段里连 main_node 这个选项都不存在。
#   ② 全新安装：出厂模板里是显式的 `option main_node 'nil'`，客户端页那个
#      ListValue 的 default 也是 'nil'，用户一保存表单就会被写进去。
# 第 90 行 `|| 'nil'` 把两者都归一成 'nil'，而 isEmpty('nil') 为真 —— 整个
# if 块被跳过，日志里没有 'Main node is gone' 也没有 'No available node'，
# 直接就是 Restarting service。结果是节点全拉到了、内核也起来了，但 client
# 配置里没有代理出站，流量还是直连。
# 判据必须看 uci 原始值；显式 'nil' 只在「更新前一个节点都没有」时才接管
# —— 那时用户没节点可选，不可能是主动禁用。
SUB_AUTO_LINE=$(grep -n '未设置主节点，自动选择' "$SUB" | head -1 | cut -d: -f1)
SUB_RAW_LINE=$(grep -n 'const declared_main_node' "$SUB" | head -1 | cut -d: -f1)
SUB_GUARD_LINE=$(grep -n 'if (!isEmpty(main_node))' "$SUB" | head -1 | cut -d: -f1)
SUB_BEFORE_LINE=$(grep -n 'let nodes_before = 0' "$SUB" | head -1 | cut -d: -f1)
if [ -n "$SUB_AUTO_LINE" ] && [ -n "$SUB_RAW_LINE" ] && [ -n "$SUB_GUARD_LINE" ] \
   && [ -n "$SUB_BEFORE_LINE" ] \
   && [ "$SUB_BEFORE_LINE" -lt "$SUB_AUTO_LINE" ] \
   && [ "$SUB_RAW_LINE" -lt "$SUB_AUTO_LINE" ] && [ "$SUB_AUTO_LINE" -lt "$SUB_GUARD_LINE" ] \
   && grep -q "declared_main_node === null || declared_main_node === ''" "$SUB" \
   && grep -q "declared_main_node === 'nil' && nodes_before === 0" "$SUB"; then
	ok "a config with no main_node gets one picked automatically (raw uci value, not the 'nil' fallback)"
else
	bad "main_node is still judged after being folded into 'nil': a fresh install can end up with nodes but no outbound"
fi

# 出厂模板写的是 'nil'，光靠「选项缺失」覆盖不了全新安装，必须单独覆盖。
if grep -q "nodes_before === 0" "$SUB"; then
	ok "a fresh install (template 'nil', zero nodes before) gets a main node on the first import"
else
	bad "the template's explicit 'nil' is never taken over: a fresh install keeps going out directly"
fi

# `uci.get_first(config, section, option)` 取的是「第一个段的某个 option 值」，
# 不是段名；原先只传两个参数，拿不到 node 段名。这段一直没被执行过，现在自动
# 选节点会走到它，所以必须确认已换成 foreach。
if grep -v -e '^[[:space:]]*\*' -e '/\*' "$SUB" | grep -q 'uci\.get_first('; then
	bad "still calling uci.get_first() with two arguments: it returns an option value, not a section name"
else
	ok "the first node section is taken via uci.foreach, not the misused uci.get_first()"
fi

# 规则集的定时更新以前只有 fetch_rulesets.sh 的几行输出，没有自己的首尾横幅，
# 「到底有没有按点跑」只能靠文件 mtime 猜。
RSCRON="$PKG/root/etc/homeproxy/scripts/update_rulesets.sh"
if grep -q '规则集定时更新开始' "$RSCRON" && grep -q '规则集定时更新结束' "$RSCRON" \
   && grep -q 'CRON_EXPR' "$RSCRON"; then
	ok "the cron rule-set refresh writes its own start/end banner with the cron expression"
else
	bad "no banner for the scheduled rule-set refresh: nothing shows it ever ran"
fi

if grep -q "update_rulesets.sh '\$update_time'" "$INIT"; then
	ok "the crontab entry passes the cron expression to the script"
else
	bad "the crontab entry does not pass the expression: the log cannot say which schedule fired"
fi

# 用户规则集只在 custom 模式下被内核引用（generate_client.uc 的 ruleset
# foreach 整段在 `else if (!isEmpty(default_outbound))` 分支里，而
# default_outbound 只在 custom 分支被赋值）。其它模式仍登记 cron 的话，
# 每小时会全量重下全部规则集、再 reload 一次内核：白烧流量 + 一个断流窗口。
#
# 三面都要断言，少一面就等于没钉住：
#   ① 判断存在，且比较的是 custom；
#   ② 判断**排在 enabled/auto_update/type 之前** —— 顺序反了不影响功能，
#      但会让「模式不对」这条早退被前面几个条件挡住，读代码的人会以为
#      模式判断只是对已启用规则集的额外过滤；
#   ③ 非 custom 时留一行总账：setup_auto_update_cron 的 sed 已经把旧的
#      _autosetup 行全删了，不留痕就分不清「按设计没登记」和「登记失败」。
if grep -q 'routing_mode" = "custom" \] || return' "$INIT" \
   && grep -q '用户规则集只在 custom 模式下被内核引用' "$INIT"; then
	ok "rule-set cron is registered only in custom mode (the only mode that references them)"
else
	bad "rule-set cron is still registered in modes that never reference the rule-sets"
fi

# 顺序：模式判断必须出现在 add_ruleset_cron 内的第一个 enabled 取值之前。
cron_mode_line=$(sed -n '/^add_ruleset_cron() {/,/^}/p' "$INIT" | grep -n 'routing_mode" = "custom"' | head -1 | cut -d: -f1)
cron_enabled_line=$(sed -n '/^add_ruleset_cron() {/,/^}/p' "$INIT" | grep -n 'config_get_bool enabled' | head -1 | cut -d: -f1)
if [ -n "$cron_mode_line" ] && [ -n "$cron_enabled_line" ] && [ "$cron_mode_line" -lt "$cron_enabled_line" ]; then
	ok "the mode gate precedes every per-section condition in add_ruleset_cron"
else
	bad "the mode gate sits after the per-section conditions (found mode=$cron_mode_line enabled=$cron_enabled_line)"
fi

if grep -q '规则集定时更新未登记：routing_mode=' "$INIT"; then
	ok "skipping the rule-set cron in non-custom mode is logged (not silently dropped)"
else
	bad "the cron skip is silent: it looks identical to a failed registration"
fi

# 界面上曾并排放着「重载服务」和「重启服务」：本插件的 reload_service() 就是
# stop + start，rc.common 的 restart 也是 stop + start，两者等价（sing-box 不
# 支持热重载配置），留两个只是让人纠结该点哪个 —— 去掉 restart。
if grep -q "'Reload Service'" "$CJS2" \
   && ! grep -q "'Restart Service'" "$CJS2" \
   && ! grep -q "callRCInit('homeproxy', 'restart')" "$CJS2"; then
	ok "only one service action button remains (reload), no duplicate restart"
else
	bad "the panel still offers a restart button that does exactly what reload does"
fi

# ── 服务启停事件必须可追溯（0.1.27） ────────────────────────────────────────
# 以前主日志只有「sing-box x 已启动 / 服务已停止」，看不出是开机自启、LuCI
# 保存并应用、界面按钮、cron 还是脚本内部调用的 —— 而这些场景排查方向完全
# 不同（「保存并应用没重载」和「启动失败」表面一模一样）。
if grep -q 'hp_caller()' "$INIT" && grep -q 'hp_event()' "$INIT"; then
	ok "init.d can name the caller of a start/stop/reload"
else
	bad "no caller attribution: service start/stop lines cannot say who asked"
fi

if grep -q 'hp_event "服务启动"' "$INIT" && grep -q 'hp_event "服务停止"' "$INIT" \
   && grep -q 'hp_event "服务重载"' "$INIT"; then
	ok "start, stop and reload each write a [DAEMON] event line"
else
	bad "service lifecycle events are not all logged"
fi

# 启动被拒（没配节点/内核缺失/配置校验失败）也必须留下痕迹，否则
# 「启动被拒」和「根本没人启动」在主日志里长得一样。
if printf '%s\n' "$SS_HEAD" | grep -q 'hp_event "服务启动"'; then
	ok "the start event is written before any early return"
else
	bad "the start event comes after early returns: a refused start leaves no trace"
fi

# rc.common 在 source 本文件之前已经 shift 2，顶层 $1 是动作后面多带的参数
# （通常为空），动作本身在它的 $action 里。只读 $1 的现场表现：每条事件行都
# 写成「命令=未标注」，于是「开机自启」和「保存并应用」又变得一模一样。
if grep -q 'HP_ACTION="${action' "$INIT"; then
	ok "the action is read from rc.common's \$action, not the shifted \$1"
else
	bad "HP_ACTION reads \$1, which rc.common already shifted away: every event says 未标注"
fi

# 时钟必须在第一行日志之前校正。现场故障：开机后主日志第一条写成 6 天前的
# 17:15:04（RTC 停在上次关机），NTP 几秒后才把时间改对，日志里留下一道断崖。
ss_pos_wait=$(sed -n '/^start_service()/,/^}/p' "$INIT" | grep -n 'wait_for_time_sync' | head -1 | cut -d: -f1)
ss_pos_evt=$(sed -n '/^start_service()/,/^}/p' "$INIT" | grep -n 'hp_event "服务启动"' | head -1 | cut -d: -f1)
if [ -n "$ss_pos_wait" ] && [ -n "$ss_pos_evt" ] && [ "$ss_pos_wait" -lt "$ss_pos_evt" ]; then
	ok "the clock is corrected before the first startup line is stamped"
else
	bad "the startup line is written before the clock is corrected"
fi

# 只按年份判「离谱」抓不到「年份正常、差几天」的 RTC 时间，所以开机窗口内
# （uptime 小）必须无条件试一次校时。
if grep -q 'uptime_seconds()' "$INIT" && grep -q 'booted_ago" -lt 300' "$INIT" \
   && grep -q 'ntp_kick' "$INIT"; then
	ok "a fresh boot re-syncs even when the year looks plausible"
else
	bad "a plausible-looking but stale boot clock is never corrected"
fi

# 事件行必须带开机时长：时间戳不可信时，它是唯一能把日志换算回真实时刻的线索。
if grep -qF '开机 $((booted / 60))' "$INIT"; then
	ok "the event line names the uptime, so a wrong timestamp can be converted"
else
	bad "the event line cannot be placed in time when the clock is wrong"
fi

# ── 重载风暴防护 ────────────────────────────────────────────────────────────
# 现场（iStoreOS x86）：面板在「未运行 / 运行中」之间每 3~5 秒跳一次，主日志
# 连着几分钟不间断地「服务重载 → 停止 → 启动」。这些 reload 一次都不是用户点
# 的 —— 是 service_triggers() 注册的 procd 触发器在反复调用（config.change /
# WAN 口 up），而每次 reload 里的 fw4 reload 与 dnsmasq restart 又会把触发器
# 点着，自己踩自己。判定只能靠「这次重载有没有带来新配置」。
if sed -n '/^start_service()/,/^}/p' "$INIT" | grep -q 'last-start'; then
	ok "start stamps when it finished, so a later reload can tell it is redundant"
else
	bad "no start stamp: every trigger-driven reload looks legitimate"
fi

if sed -n '/^reload_service()/,/^}/p' "$INIT" | grep -q '跳过重复重载' \
   && grep -q 'stat -c %Y "/etc/config/$CONF"' "$INIT" \
   && grep -q '\.reload-skips' "$INIT"; then
	ok "reload skips a repeat that carries no config change (storm guard)"
else
	bad "reload storms are unguarded: stop/start can loop forever"
fi

# 跳过日志必须按**时间**节流，不能按次数。0.2.12 现场风暴峰值约 100 次/秒，
# 「每 200 次记一行」结果是每 2 秒一行、几分钟 4.5 万条，面板翻半屏都是同一句。
if grep -q '\.reload-skips-ts' "$INIT" \
   && ! sed -n '/^reload_service()/,/^}/p' "$INIT" | grep -q '% 200'; then
	ok "skip logging is throttled by time, not by a count modulo"
else
	bad "skip logging is still throttled by occurrence count, which floods during a storm"
fi

# 完全相同的日志连续出现时合并成一条并计次（主日志与面板日志同一套）。
if grep -q '^log_dedup_write()' "$INIT" \
   && sed -n '/^log() {/,/^}/p' "$INIT" | grep -q 'log_dedup_write' \
   && sed -n '/panel_log() {/,/^\t}/p' "$INIT" | grep -q 'log_dedup_write'; then
	ok "identical log lines are merged with a count (main log and panel log share it)"
else
	bad "repeated log lines are written one by one and bury the real errors"
fi

# 只合并逐字相同的行：不许做数字归一，否则 rc7 / rc28、不同节点名会被吞掉。
if sed -n '/^log_dedup_write() {/,/^}/p' "$INIT" | grep -q '\[ "$prev" = "$text" \]' \
   && ! sed -n '/^log_dedup_write() {/,/^}/p' "$INIT" | grep -q 'sed '; then
	ok "log merging keys on the exact text, so different rc codes are never folded together"
else
	bad "log merging normalises the text and can silently swallow distinct errors"
fi

# 被合并掉的面板日志不能再送 syslog，否则面板「运行日志」还是刷屏。
if sed -n '/panel_log() {/,/^\t}/p' "$INIT" | grep -q '|| return 0'; then
	ok "a merged panel log line is not forwarded to syslog either"
else
	bad "panel log lines are forwarded to syslog even when merged"
fi

# 0.2.1 现场（3500+ 次/分钟的事件风暴）：旧守卫带「距上次启动 ≤30 秒才跳过」
# 的时间窗，窗口一过就放行一次真重载，面板于是每 30~40 秒「未运行/运行中」
# 循环一次、永不收敛。无配置变更的触发器重载必须**不限时**地跳过——带新配置
# 的重载靠 mtime > last-start 判定，不靠时间，所以去掉窗口不会误伤保存并应用。
# 判据只看跳过条件那一小段（`if [ "$force" = "0" ] … then`）：里面不许再出现
# 30 秒窗或 now-last_start 比较。别用宽泛的 grep——重入保护的 300 秒陈旧判定
# 和日志文案里的「距上次启动 X 秒」都会误中。
SKIP_COND="$(sed -n '/^reload_service()/,/^}/p' "$INIT" | sed -n '/if \[ "\$force" = "0" \]/,/then/p')"
case "$SKIP_COND" in
	*"-le 30"*|*"now - last_start"*)
		bad "the storm guard has a time window: a long storm still leaks real reloads" ;;
	*)	ok "a no-change reload is skipped no matter how long ago the start was" ;;
esac

# 界面按钮 / SSH 手敲必须永远执行，否则用户点「重载服务」会被自己的防护吞掉。
if sed -n '/^reload_service()/,/^}/p' "$INIT" | grep -q 'force=1'; then
	ok "a user-requested reload is never suppressed by the storm guard"
else
	bad "the storm guard can swallow a manual reload"
fi

# 重入标记必须写时刻而不是空文件：空标记读不出数字，会被判成「刚重载过」，
# 把服务永久锁死在「点了重载也不动」。
if grep -q 'date +%s >"$RUN_DIR/.reloading"' "$INIT"; then
	ok "the reload marker carries a timestamp, so it cannot lock the service"
else
	bad "the reload marker is empty: a leftover file would skip every later reload"
fi

# procd 既负责开机拉起，也负责按触发器调 reload。以前两种都写「系统启动」，
# 一个每 4 秒重载一次的循环在日志里看起来就像「设备在反复重启」。
if sed -n '/^hp_caller()/,/^}/p' "$INIT" | grep -q 'uptime_seconds' \
   && grep -q 'procd 触发器' "$INIT"; then
	ok "a procd-triggered reload is named as such, not reported as a boot"
else
	bad "procd trigger reloads are still reported as 系统启动（procd/开机自启）"
fi

# 接口触发器带上区分参数，日志才说得出「是 WAN 口 up 还是配置变更」。
if grep -q 'reload wan-up' "$INIT"; then
	ok "the WAN trigger marks the reload, so the log names the trigger"
else
	bad "interface and config triggers are indistinguishable in the log"
fi

# NTP 在服务跑起来之后才同步上时，日志里会出现一道时间断崖；不解释一句就会被
# 当成「混进了旧日志」。
if grep -q '系统时钟在运行中被校正' "$INIT"; then
	ok "a runtime clock correction is called out instead of looking like stale rows"
else
	bad "a clock jump is silent: old-dated rows look like leftover log content"
fi

if grep -q '内核进程已退出' "$INIT"; then
	ok "a core exit (including a crash) is recorded in the main log"
else
	bad "nothing is written when the core process exits"
fi

if grep -q '已注册实例' "$INIT"; then
	ok "the start line says which instance registered (client)"
else
	bad "the start line does not say which core instances came up"
fi

# ── 自动附加 ?flag=singbox（需求第 51 条）────────────────────────────────
# 机场按 UA / 查询参数决定返回哪种格式：用户填的地址给 base64、节点少一截，
# 追加 ?flag=singbox 才给 sing-box 专用 JSON（2026-10-28 实测 SNY 11→31、
# PKM 31→37、YU 56→82）。但不能无脑加（NB 实测 24→24 不认这个参数），
# 更不能改写 uci 里的地址——md5(原始 url) 是节点归属键，改了整批节点会
# 重新归属、面板立刻 0/0（0.2.9 第 39 条事故）。
NODEJS="$PKG/htdocs/luci-static/resources/view/homeproxy/node.js"
if grep -A 6 "form.Flag, 'auto_flag'" "$NODEJS" | grep -q "o.default = '1'"; then
	ok "the auto-flag switch exists and defaults to enabled"
else
	bad "the auto-flag switch is missing or does not default to enabled"
fi

# rmempty=false 是这条开关能不能关掉的关键：少了它，取消勾选会把键整个
# 删掉，脚本读不到就按「开启」处理，用户看到的是「关了还在加参数」。
if grep -A 6 "form.Flag, 'auto_flag'" "$NODEJS" | grep -q 'o.rmempty = false'; then
	ok "unchecking the auto-flag switch persists an explicit 0"
else
	bad "the auto-flag switch deletes its key on uncheck, so it can never be disabled"
fi

if grep -q "auto_flag_option = uci.get(uciconfig, ucisubscription, 'auto_flag')" "$SUB_UC" \
   && grep -q 'function auto_flag_enabled' "$SUB_UC"; then
	ok "subscription updates read the auto-flag switch"
else
	bad "subscription updates ignore the auto-flag switch"
fi

# 老配置里没有这个键：必须按开启处理，否则这次改动对老用户完全不生效。
if grep -q 'if (isEmpty(auto_flag_option))' "$SUB_UC" \
   && grep -q 'return true;' "$SUB_UC"; then
	ok "a config without the auto-flag key is treated as enabled"
else
	bad "a missing auto-flag key would silently disable the feature"
fi

if grep -q 'choose_subscription_body(url, res)' "$SUB_UC"; then
	ok "the subscription body goes through the flag probe before parsing"
else
	bad "the flag probe is never applied to the fetched body"
fi

# 用户自己已经写了 flag：既不重复加也不再探测。
if grep -q "index(url, 'flag=') >= 0" "$SUB_UC"; then
	ok "a URL that already carries flag= is left alone"
else
	bad "the probe would append a second flag= to a hand-written URL"
fi

# 已经是 JSON 说明机场按 sing-box 格式给了，不该再白抓一次。
if grep -q "head === '{' || head === '\[" "$SUB_UC"; then
	ok "a body that is already JSON skips the extra probe request"
else
	bad "the probe fires even when the airport already returns JSON"
fi

# 只有节点数确实变多才采用；没变多就静默丢弃（NB 那类不认参数的机场）。
if grep -q 'if (length(alternative_nodes) <= length(nodes))' "$SUB_UC"; then
	ok "the flagged body is only used when it actually parses into more nodes"
else
	bad "the probe would adopt a flagged body that is not better"
fi

# 判据必须「真解析一遍」，绝不能数正文里 `"type"` 出现几次：WS 这家机场的
# sing-box 格式是空壳（outbounds 里只有 selector / urltest / direct，一个
# 节点都没有），字面上却有 9 个 "type"，而它的默认格式只有 4 个真节点。
# 粗数会得到 9 > 4 的假阳，把能用的 4 个换成 0 个 —— 2026-10-28 真机翻车。
if grep -q 'function parse_subscription_nodes' "$SUB_UC" \
   && ! grep -q 'body_node_count' "$SUB_UC"; then
	ok "the probe compares real parsed node counts, not a raw token count"
else
	bad "the probe compares a raw token count and can prefer an empty sing-box shell"
fi

# 探测时已经解析过的正文要复用，别为了比较再解析一遍。
if grep -q 'const chosen = choose_subscription_body(url, res)' "$SUB_UC" \
   && grep -q 'let nodes = chosen.nodes ?? parse_subscription_nodes(res)' "$SUB_UC"; then
	ok "the chosen body is parsed once and reused"
else
	bad "the chosen body is parsed twice (or never)"
fi

# 日志要说清「哪个订阅被自动加了参数」，所以必须带订阅名 + 域名，且是中文。
if grep -q '自动附加 ?flag=singbox 后 %d 个' "$SUB_UC" \
   && grep -q 'subscription_display_name(url), url_host_part(url)' "$SUB_UC"; then
	ok "the log names the subscription and its host when the flag is applied"
else
	bad "the log does not say which subscription got the flag"
fi

# 界面上显示的地址必须还是用户填的那个：脚本不许往 subscription_url 写回。
if grep -q "uci.set(uciconfig, ucisubscription, 'subscription_url'" "$SUB_UC"; then
	bad "the updater rewrites subscription_url, which breaks the node group hashes"
else
	ok "subscription_url in uci is never rewritten by the updater"
fi

# ── 重启服务：必须用 restart，不能 stop 紧跟 start ──────────────────────
# 每次 init_action 都是一次独立的 init.d 调用，各自去抢 rc.common 的 procd
# 锁（lock -w，没有超时）。只要 procd 触发器或面板同时在跑，stop 就无限等锁：
# 2026-10-28 现场卡在「Restarting service...」5 分钟，ps 里 stop 与 start
# 并存，只能 kill。restart 由 rc.common 在同一进程里 stop+start，只取一次锁。
if grep -q "init_action('homeproxy', 'restart')" "$SUB_UC"; then
	ok "the subscription updater restarts the service in one shot (no lock race)"
else
	bad "the subscription updater calls stop and start separately (deadlocks on the procd lock)"
fi

if grep -q "init_action('homeproxy', 'stop')" "$SUB_UC" \
   || grep -q "init_action('homeproxy', 'start')" "$SUB_UC"; then
	bad "the subscription updater still issues a separate stop/start"
else
	ok "no separate stop/start calls are left in the updater"
fi

# ── 0 节点时 DNS 不能指向不存在的出站 ───────────────────────────────────
# 清空节点后 dns.final 指向的自定义 DoH，detour 是「默认代理」，而那个
# selector 已不存在 → 整个局域网解析不了任何域名（nslookup 只回 No answer），
# 订阅也就永远拉不回来。生成器必须把所有悬空引用指回 direct-out。
GEN_JS="$PKG/root/etc/homeproxy/scripts/generate_client.uc"
if grep -q 'function ensure_outbound_refs' "$GEN_JS" \
   && grep -q 'ensure_outbound_refs(config)' "$GEN_JS"; then
	ok "the client generator repairs dangling outbound references"
else
	bad "a config without nodes keeps DNS/route refs to outbounds that do not exist"
fi

# 三处引用都要覆盖：route.final、route.rules[].outbound、dns.servers[].detour。
if grep -q "config.route.final = 'direct-out'" "$GEN_JS" \
   && grep -q "rule.outbound = 'direct-out'" "$GEN_JS" \
   && grep -q "server.detour = 'direct-out'" "$GEN_JS"; then
	ok "route final, rule targets and DNS detours all fall back to direct-out"
else
	bad "the reference repair misses route rules or DNS detours"
fi

# 修复必须发生在写盘之前，否则改的是内存里的副本、落盘的还是坏配置。
if awk '/ensure_outbound_refs\(config\);/{f=1} /writefile\(RUN_DIR \+ .\/sing-box-c.json/{print (f?"ok":"late")}' "$GEN_JS" | grep -q '^ok$'; then
	ok "the repair runs before the config is written to /var/run"
else
	bad "the repair runs after the config was already written"
fi

# 订阅分享链接：socks5:// 是标准写法，不能只认 socks5h://；socks4a 也不能被
# 归成 socks4（生成器会按 4 而不是 4a 下发）。
if grep -q "case 'socks5':" "$SUB_UC" \
   && grep -q "uri\[0\] === 'socks4a'" "$SUB_UC"; then
	ok "standard socks5:// links parse, and socks4a keeps its 4a version"
else
	bad "socks5:// is not recognized or socks4a is downgraded to socks4"
fi

# ShadowTLS 是节点页已有的类型，订阅解析也必须覆盖 Clash/Mihomo 和 sing-box
# 两种来源；否则机场下发的 ShadowTLS 节点会被静默丢弃。
if [ "$(grep -c "case 'shadowtls':" "$SUB_UC")" -ge 2 ] \
   && grep -q "shadowtls_version: to_string(proxy.version || proxy\['shadow-tls-version'\] || 1)" "$SUB_UC" \
   && grep -q "shadowtls_version: to_string(outbound.version || 1)" "$SUB_UC"; then
	ok "ShadowTLS nodes import from both Clash/Mihomo and sing-box JSON"
else
	bad "ShadowTLS nodes are still dropped by the subscription parser"
fi

# ── ucode 脚本禁止误用 JS 独有数组方法（2026-12-05 现场） ───────────────────
# P6b 曾写成 skipped_blacklist_names.slice(0, 5)：ucode 的数组没有 .slice()，
# 运行到第一个命中黑名单的机场就抛 `Type error: left-hand side is not a
# function`，整轮订阅更新中断 —— 表现为「所有机场都失败」，让人误以为是机场
# 风控/网络问题。CI 没有 ucode 运行环境，只能做静态检查：.uc 里出现
# arr.slice()/splice()/push()/pop()/map()/filter()/forEach()/includes()/sort()
# 这类「点号调用」基本必错（ucode 用全局 slice()/filter()/push()/index() 等）。
# 排除 uci.foreach( 与明显的对象方法（如 str.split 是 ucode 支持的字符串方法）。
UC_BAD=$(grep -nE '\.(slice|splice|forEach|includes|concat|reverse|find)\(' \
	"$PKG"/root/etc/homeproxy/scripts/*.uc 2>/dev/null | grep -v 'uci\.foreach(' | head -5)
if [ -z "$UC_BAD" ]; then
	ok "ucode scripts avoid JS-only array methods (no '.slice()' etc.)"
else
	bad "a .uc script uses a JS-only array method (ucode will throw 'left-hand side is not a function')"
	sed 's/^/       /' <<EOF
$UC_BAD
EOF
fi
# P6b 的黑名单汇总必须用 ucode 的全局 slice(arr, start, len)，不能是点号调用。
if grep -q "slice(skipped_blacklist_names, 0, 5)" "$SUB_UC" \
   && ! grep -q "skipped_blacklist_names.slice(" "$SUB_UC"; then
	ok "blacklist summary slices with the ucode global slice(), not arr.slice()"
else
	bad "blacklist summary uses arr.slice() — ucode arrays have no such method, update aborts"
fi

# ── filter_sub.uc：完整 sing-box 配置的规范化（2026-12-05 237 现场致命 bug）──
# 有的机场对某些 UA 直接返回一整份 sing-box 配置（顶层 dns/inbounds/outbounds/
# route）。这种正文里的节点带 "domain_resolver":"local"，而本机 DNS 里没有叫
# 'local' 的服务器 —— 新内核(0.4.57)启动即 FATAL `domain resolver not found:
# local`，服务起不来、综合评分拿不到 /proxies（表现为「一直不评分」）。
# 判据从「同时有 outbounds 和 dns」放宽为「有 outbounds 数组」（2026-12-18）：
# 纯节点列表 {outbounds:[...]}（NB 就是）原来会被排除在外，落到「一行一个链接」
# 分支后关键词永远匹配不上 —— 黑名单对这类订阅完全失效。
# filter_sub.uc 必须识别这种输入、只取 outbounds 真节点、剥掉 domain_resolver。
FILTER_SUB="$PKG/root/etc/homeproxy/scripts/filter_sub.uc"
FILTER_RS="$ROOT/tools/homeproxy-native/src/filter.rs"
if grep -q 'filter-sub' "$FILTER_SUB" \
   && grep -q 'obj.remove("domain_resolver")' "$FILTER_RS" \
   && grep -q 'tls.remove("domain_resolver")' "$FILTER_RS" \
   && grep -q '"selector" | "urltest" | "direct" | "block" | "dns"' "$FILTER_RS" \
   && grep -q 'root.get("outbounds")' "$FILTER_RS"; then
	ok "filter_sub normalizes full sing-box configs (strips domain_resolver, keeps only node outbounds)"
else
	bad "filter_sub passes full sing-box configs through unchanged: nodes keep domain_resolver:local and the core crashes with 'domain resolver not found: local'"
fi

# ── filter_sub.uc：Clash YAML 必须按条目过滤（2026-12-19 237 现场）─────────────
# 用户追问「更新完成为何不显示节点数/过滤关键词是否真正生效」：YAML 分支原样
# 透传，uci 已过滤 39 个而种子里仍是 46 个（7 个「免费-日本1..7」照常出现在
# zashboard）。现按 proxy 条目块整块删除，并清掉 proxy-groups 的悬空引用。
if grep -q 'fn filter_yaml_proxies' "$FILTER_RS" \
   && grep -q 'fn yaml_entry_name' "$FILTER_RS" \
   && grep -q 'dropped_names.contains(name)' "$FILTER_RS" \
   && grep -q 'filtered.dropped > 0 && filtered.kept == 0' "$FILTER_RS" \
   && grep -q 'b64enc(&filtered.text)' "$FILTER_RS" \
   && ! grep -q 'b64enc(replace(text' "$FILTER_RS"; then
	ok "Clash YAML is filtered block-wise (dropped proxies and their group refs never reach providers)"
else
	bad "Clash YAML is still passed through unfiltered: blacklisted nodes reappear in the provider and zashboard"
fi

# ── 关键词匹配必须大小写不敏感，且三个分支同一口径（2026-12-19 238 现场）──────
# 用户问「238 红框这个节点是正常的吗」：红框是 LY 的公告节点 `Expire: 2027-01-04`
# （机场把订阅到期日做成一个真能连的 trojan 节点）。用户关键词里明明有 `EXPIRE`
# 却没过滤掉 —— 因为 regexp() 默认区分大小写，`EXPIRE` 匹配不到 `Expire`。
# 实测（238）：裸 `Expire` 能过滤、`expire`/`EXPIRE`/`eXpIrE` 全部漏过。
# 另一个更隐蔽的坑：URI 列表分支原来自己写 `index(nm, kw) >= 0` 子串比较，
# 根本没走 name_matches()，于是同一个关键词在 JSON/YAML 订阅里生效、在 URI
# 订阅里失效。现在三条分支统一走 name_matches()，并统一用 compile_keyword()。
if grep -q 'fn compile_keyword' "$FILTER_RS" \
   && grep -q 'case_insensitive(true)' "$FILTER_RS" \
   && grep -q 'fn substr_matches' "$FILTER_RS" \
   && grep -q 'fn escape_regex_literal' "$FILTER_RS" \
   && ! grep -q 'index(nm, kw) >= 0' "$FILTER_RS" \
   && grep -q 'name_matches(tag.as_deref(), keywords)' "$FILTER_RS" \
   && grep -q 'name_matches(Some(n), keywords)' "$FILTER_RS" \
   && grep -q 'names.iter().any(|n| name_matches(Some(n), &keywords))' "$FILTER_RS" \
   && grep -q 'function compile_keyword' "$SUB_UC" \
   && grep -q "regexp(kw, 'i')" "$SUB_UC" \
   && grep -q 'function substr_matches' "$SUB_UC"; then
	ok "keyword filtering is case-insensitive and shared by the JSON, YAML and URI branches"
else
	bad "keyword filtering is case-sensitive, or the URI branch bypasses name_matches(): one keyword works for some airports but not others"
fi

# filter_check() 必须吞掉单条关键词的异常：一条坏正则不能炸掉整轮订阅更新。
# filter_sub.uc 一直有 try/catch，update_subscriptions.uc 此前没有，两处口径不一致。
if awk '/^function filter_check\(/,/^}/' "$SUB_UC" | grep -q 'catch (e) { hit = false; }'; then
	ok "filter_check survives a broken keyword (one bad regex cannot abort the whole subscription update)"
else
	bad "filter_check lets a broken keyword throw: the entire subscription update dies on one bad regex"
fi

# ── 订阅抓取：单栏 UA 列表 + 记忆优先（2026-12-06 用户二次定稿）─────────────
# 旧的「主 UA / 备 UA」两栏已取消，合并成一个可编辑的 UA 列表（`;` 分隔），
# 从左到右顺序探测；该机场上次成功的 UA（ua_<hash>）排第一优先。
if grep -q "DEFAULT_USER_AGENT = 'sing-box/1.14.4;mihomo/1.18.0;Clash/1.18.0;v2rayN/6.31'" "$SUB_UC" \
   && grep -q 'function user_agent_list' "$SUB_UC" \
   && grep -q "split(raw, ';')" "$SUB_UC" \
   && ! grep -q 'backup_user_agent' "$SUB_UC" \
   && grep -q 'push_ua(remembered_subscription_ua(group_hash))' "$SUB_UC"; then
	ok "subscription fetch walks a single ';'-separated UA list, remembering the airport's working UA first"
else
	bad "subscription fetch is not a single ordered UA list with per-airport memory"
fi

# UA 列表在界面上必须仍是一个可编辑的 form.Value，且不得残留备 UA 字段。
if grep -q "form.Value, 'user_agent'" "$NODE_JS" \
   && grep -q "o.default = 'sing-box/1.14.4;mihomo/1.18.0;Clash/1.18.0;v2rayN/6.31'" "$NODE_JS" \
   && ! grep -q "backup_user_agent" "$NODE_JS"; then
	ok "the single User-Agent list field is editable and the backup field is gone"
else
	bad "the User-Agent field is not a single editable list (or the backup field lingers)"
fi

# ── 订阅抓取：JSON 节点偏少时仍补 flag 探测（2026-12-05 小保护） ────────────
# 主 UA=sing-box 时机场可能直接吐 JSON，但那份可能被裁得极简。若一律「是 JSON
# 就不探测」会少拿节点。保护：解析 JSON 节点数 < SMALL_NODE_HINT(5) 时，仍补
# 一次 ?flag=singbox 对比取多的一份；节点数正常时不额外发请求（保留快路径）。
if grep -q 'SMALL_NODE_HINT = 5' "$SUB_UC" \
   && grep -q 'if (length(json_nodes) >= SMALL_NODE_HINT)' "$SUB_UC" \
   && grep -q 'JSON 但节点偏少' "$SUB_UC"; then
	ok "a JSON body with suspiciously few nodes still gets the ?flag=singbox comparison"
else
	bad "the thin-JSON protection is missing: a trimmed sing-box JSON could silently lose nodes"
fi


# ── A：状态卡语义化（input readonly -> div role=status）（2026-12-05） ──────
# <input readonly> 在屏幕阅读器里被读成「只读输入框」，而不是状态值。
# 改成 role=status + aria-live 的 div，值是文字、变化可被播报。
if grep -q "role': 'status'" "$CJS" \
   && grep -q "'aria-live': 'polite'" "$CJS" \
   && grep -q 'function setStatusText' "$CJS" \
   && ! sed -n "/id: 'homeproxy_core_status'/,/})/p" "$CJS" | grep -q "'readonly'"; then
	ok "status cards are role=status readouts (aria-live), not readonly inputs"
else
	bad "status cards are still readonly inputs: screen readers announce them as form fields"
fi

# ── B：prefers-reduced-motion 必须关掉状态色过渡（2026-12-05） ──────────────
if grep -q 'prefers-reduced-motion: reduce' "$CJS"; then
	ok "status colour transitions respect prefers-reduced-motion"
else
	bad "200ms status transition ignores the user's reduced-motion preference"
fi

# ── C：内联 <code> 走 --hp-code-* token，不能硬编码半透明白（2026-12-05） ──
# 浅色主题下 rgba(255,255,255,.06) 的代码底色几乎看不见。
if grep -q -- '--hp-code-bg' "$HPJS" \
   && grep -q -- '--hp-code-ink' "$HPJS" \
   && grep -q 'var(--hp-code-bg' "$LOGVIEW"; then
	ok "inline code uses theme-aware --hp-code tokens (readable in light and dark)"
else
	bad "inline code background is not theme-aware: invisible in one of the two themes"
fi

# ── D：表格行内按钮有统一 :focus-visible 焦点环（2026-12-05） ───────────────
if grep -q 'cbi-section-actions .btn:focus-visible' "$CJS" \
   && grep -q 'outline: 2px solid var(--hp-focus' "$CJS"; then
	ok "table row action buttons show a keyboard focus ring"
else
	bad "table row action buttons have no focus ring: keyboard users lose track of focus"
fi

# ── 评分数据拆成独立一级选项卡（2026-12-06）────────────────────────────────
# 服务状态页原本一次性装载评分卡片 + 连接检查 + 资源版本 + 内核状态，并发请求多、
# DOM 重，进出该页时切换一级选项卡卡顿。把评分卡片拆到独立页 score.js（菜单项在
# 服务状态之前，order 28 < 30），服务状态页不再挂 renderScoreCards。
SCOREJS="$PKG/htdocs/luci-static/resources/view/homeproxy/score.js"
MENU="$PKG/root/usr/share/luci/menu.d/luci-app-homeproxy.json"
STATUSJS="$PKG/htdocs/luci-static/resources/view/homeproxy/status.js"
if [ -f "$SCOREJS" ] \
   && grep -q 'function renderScoreCards' "$SCOREJS" \
   && grep -q 'homeproxy/score' "$MENU"; then
	ok "score cards live on their own 'Score Data' page (score.js), rendered asynchronously"
else
	bad "score cards were not split into a dedicated score page (or it is missing the async container)"
fi

# 评分数据页必须有一个「立即基础评分」按钮：手动触发 score_group_update（后台脱管
# 跑 score_nodes.uc 全量评分），点击后轮询 score_status 直到评分结束再刷新。
# 2026-12-07 起按钮从「立即全量评分」改名为「立即基础评分」，与设置面板里的
# 「基础评分 / 速度评分」分组叫法对齐；速度侧的「立即全量测速」在设置面板里。
if grep -q "method: 'score_group_update'" "$SCOREJS" \
   && grep -q "Score base now" "$SCOREJS" \
   && grep -q 'function buildToolbar' "$SCOREJS"; then
	ok "the Score Data page has a 'Score base now' button that triggers a full rescore"
else
	bad "the Score Data page lacks a manual full-rescore button (score_group_update)"
fi

# 菜单里 score 必须排在 status 之前（用户要求：服务状态前面新增评分数据）。
SCORE_ORDER=$(grep -A3 'homeproxy/score"' "$MENU" | grep -o '"order": *[0-9]*' | grep -o '[0-9]*' | head -1)
STATUS_ORDER=$(grep -A3 'homeproxy/status"' "$MENU" | grep -o '"order": *[0-9]*' | grep -o '[0-9]*' | head -1)
if [ -n "$SCORE_ORDER" ] && [ -n "$STATUS_ORDER" ] && [ "$SCORE_ORDER" -lt "$STATUS_ORDER" ]; then
	ok "the Score Data tab is ordered before Service Status ($SCORE_ORDER < $STATUS_ORDER)"
else
	bad "the Score Data tab is not ordered before Service Status (got score=$SCORE_ORDER status=$STATUS_ORDER)"
fi

# ── 分流拓扑独立页（2026-12-21）────────────────────────────────────────────
# 用户要求：在「综合评分」前增加一级选项卡「分流拓扑」，把每个活跃连接的
# 来源 → 规则 → 出站 → 节点画出来。当前快照来自 Clash API；历史采集器已移除。
# 这里锁住菜单顺序、数据源和脱敏约束。
TOPOJS="$PKG/htdocs/luci-static/resources/view/homeproxy/topology.js"
TOPO_RPC="$PKG/root/usr/share/rpcd/ucode/luci.homeproxy"
TOPO_ORDER=$(grep -A3 'homeproxy/topology"' "$MENU" | grep -o '"order": *[0-9]*' | grep -o '[0-9]*' | head -1)
if [ -f "$TOPOJS" ] \
   && grep -q "method: 'topology_status'" "$TOPOJS" \
   && grep -q 'function buildMapCard' "$TOPOJS" \
   && grep -q 'function dnsMapRows' "$TOPOJS" \
   && grep -q 'hp.installTokens()' "$TOPOJS"; then
	ok "traffic topology has its own LuCI view with an async rpcd snapshot"
else
	bad "traffic topology view is missing or not wired to the topology_status RPC"
fi

if [ -n "$TOPO_ORDER" ] && [ -n "$SCORE_ORDER" ] && [ "$TOPO_ORDER" -lt "$SCORE_ORDER" ]; then
	ok "the Traffic Topology tab is ordered before Overall Score ($TOPO_ORDER < $SCORE_ORDER)"
else
	bad "the Traffic Topology tab is not ordered before Overall Score (got topology=$TOPO_ORDER score=$SCORE_ORDER)"
fi

if grep -q 'topology_status: {' "$TOPO_RPC" \
   && grep -q "clashAPIRequest(api, 'GET', '/connections'" "$TOPO_RPC" \
   && grep -q "clashAPIRequest(api, 'GET', '/rules'" "$TOPO_RPC" \
   && grep -q "clashAPIRequest(api, 'GET', '/proxies'" "$TOPO_RPC" \
   && grep -q 'groups_included' "$TOPO_RPC" \
   && grep -q 'rule_label' "$TOPO_RPC"; then
	ok "topology_status builds active paths from generated route rules plus Clash API snapshots"
else
	bad "topology_status is missing the generated-rule/Clash-API data path"
fi

if grep -q "clash_global: (r.clash_mode === 'global')" "$TOPO_RPC" \
   && grep -q 'function sortRuleRows' "$TOPOJS" \
   && grep -q 'sortRuleRows(ruleMapRows(data ? data.rules : \[\], groups, !!apiAvailable))' "$TOPOJS" \
   && grep -q 'clashGlobal: !!rule.clash_global' "$TOPOJS" \
   && grep -q 'final: !!rule.final' "$TOPOJS"; then
	ok "topology routing rules keep the client order with Clash global first and the fallback last"
else
	bad "topology routing rules do not pin Clash global first and the fallback last"
fi

if grep -q 'function ruleMapRows' "$TOPOJS" \
   && ! grep -q 'hp-topo-stats' "$TOPOJS" \
   && ! grep -q 'topo_read_history' "$TOPO_RPC" \
   && ! grep -q 'topology-history.json' "$TOPO_RPC" \
   && ! awk '/topology_status: \{/{f=1} f{print} /config_profile_list: \{/{exit}' "$TOPO_RPC" | grep -q 'secret'; then
	ok "traffic topology omits the removed history collector and the RPC stays secret-free"
else
	bad "traffic topology still references the removed history collector or the RPC leaks the Clash secret"
fi

# 服务状态页不得再挂评分 section（否则又变重、卡顿回归）。
if ! grep -q "_score_status" "$STATUSJS" \
   && ! grep -q 'o.render = renderScoreCards' "$STATUSJS"; then
	ok "the service-status page no longer mounts the score section (kept light)"
else
	bad "the service-status page still mounts the score section — page will be heavy again"
fi

# 评分视觉编码（2026-12-07）：总分分档、基础+速度拆分直接可见、按钮主次。
# 分档阈值固定为 80/60，颜色只用 AA 墨色 token（warn 用 --hp-warn 而不是更浅的
# --hp-warn-ink），色盲用户仍能靠数字和长度条读出高低。
if grep -q 'function scoreTier' "$SCOREJS" \
   && grep -q 'score >= 80' "$SCOREJS" \
   && grep -q 'score >= 60' "$SCOREJS" \
   && grep -q 'tier-good' "$SCOREJS" \
   && grep -q 'tier-warn' "$SCOREJS" \
   && grep -q 'tier-bad' "$SCOREJS"; then
	ok "score page encodes total score into good/warn/bad tiers (>=80 / 60-79 / <60)"
else
	bad "score page tiers missing or thresholds drifted"
fi

if grep -q 'function scoreSplit' "$SCOREJS" \
   && grep -q 'score-split' "$SCOREJS" \
   && grep -q 'scoreSplit(g.base, g.speed_score)' "$SCOREJS" \
   && grep -q 'scoreSplit(m.base, m.speed_score)' "$SCOREJS"; then
	ok "score page shows the base+speed split in the summary and table (not hover-only)"
else
	bad "base+speed split is not rendered visibly in the score cells"
fi

if grep -q 'homeproxy-score-btn-primary' "$SCOREJS" \
   && grep -q 'homeproxy-score-btn-secondary' "$SCOREJS" \
   && grep -q 'homeproxy-score-bar' "$SCOREJS" \
   && grep -q 'color: var(--hp-warn)' "$SCOREJS"; then
	ok "score page has primary/secondary actions, a composition bar, and AA warn tier ink"
else
	bad "score page button hierarchy / composition bar / warn contrast missing"
fi

# 手机排行（2026-12-10 用户反馈）：速度列不能被 display:none 掉，节点名要换行
# 完整显示。卡片与「查看全部」弹窗共用同一张表，手机端行改成可换行的卡片式
# flex 行，指标带 data-label。
if grep -qF 'tbody tr { display: flex;' "$SCOREJS" \
   && grep -qF 'content: attr(data-label)' "$SCOREJS" \
   && grep -qF "'data-label': _('Speed')" "$SCOREJS" \
   && grep -qF 'word-break: break-word' "$SCOREJS" \
   && ! grep -qF '#modal_overlay .homeproxy-score-tbl .sp { display: none; }' "$SCOREJS" \
   && ! grep -qF '.homeproxy-score-grid .homeproxy-score-tbl .sp { display: none; }' "$SCOREJS"; then
	ok "mobile score rows keep the speed column and wrap full node names (card + modal)"
else
	bad "mobile score rows hide speed or truncate node names again"
fi

# 回归（0.4.63 实机缺陷）：两处会让「全量测试设置」整块渲染抛错、前端只剩
# 「加载评分设置失败」的写法，必须保持修复状态。
#  ① intervalValues 里改成 let：用 const 后再 vals = vals.filter(...) 会抛
#    TypeError: Assignment to constant variable，被 then/catch 吞成失败提示。
#  ② 字符串字面量上没有 .format：'%d / %d'.format(a, b) 会抛
#    TypeError: "...".format is not a function，同样整块失败。
if grep -q 'let vals = list.slice();' "$SCOREJS" \
   && ! grep -q 'const vals = list.slice();' "$SCOREJS" \
   && ! grep -qE "'%[sd][^']*'\.format\(" "$SCOREJS"; then
	ok "score settings panel avoids const-reassign and literal .format crashes"
else
	bad "score settings panel regression: const reassignment or literal .format reintroduced"
fi

# 预览稿必须与真实页同一套分档、拆分和按钮主次；预览只在本地仓库外，CI 缺失时跳过。
SCORE_PREVIEW="$ROOT/../预览-评分全量测试.html"
if [ ! -f "$SCORE_PREVIEW" ]; then
	skip "score preview not present (optional local mock)"
elif grep -q 'score tier-good' "$SCORE_PREVIEW" \
   && grep -q 'class="split">82+6' "$SCORE_PREVIEW" \
   && grep -q 'tier-legend' "$SCORE_PREVIEW" \
   && grep -q 'btn secondary' "$SCORE_PREVIEW"; then
	ok "score preview mirrors the real page's tiers, visible split, and button hierarchy"
else
	bad "score preview diverges from the real score page baseline"
fi

# 预览稿的默认测速时间点应为 04:00（与真实页 score.js / rpcd 默认一致）。
if [ ! -f "$SCORE_PREVIEW" ]; then
	skip "score preview not present (optional local mock)"
elif grep -q 'value="04:00"' "$SCORE_PREVIEW" \
   && grep -q '速度评分每天 04:00' "$SCORE_PREVIEW"; then
	ok "score preview defaults the speed test time to 04:00"
else
	bad "score preview speed test default time is not 04:00"
fi

# ── 节点表（自建节点 / 各订阅 tab）显示「序号」列（2026-12-06 用户需求）──────
# node.js 的 renderNodeSettings 必须调用 hp.prependIndexColumn 给节点表加序号列；
# 空表（无数据行）也要有序号列表头，靠给 colspan 占位行 +1 来对齐，不丢列。
NODEJS="$PKG/htdocs/luci-static/resources/view/homeproxy/node.js"
HPJS="$PKG/htdocs/luci-static/resources/homeproxy.js"
if grep -q 'hp.prependIndexColumn(s' "$NODEJS" \
   && grep -q 'prependIndexColumn(section, headerLabel)' "$HPJS" \
   && sed -n '/prependIndexColumn(section, headerLabel)/,/^	},/p' "$HPJS" | grep -q "colspan" \
   && sed -n '/prependIndexColumn(section, headerLabel)/,/^	},/p' "$HPJS" | grep -q 'dataRows.length === 0'; then
	ok "node tables (self-built + subscription tabs) always show the '序号' column, empty tables align via colspan"
else
	bad "node tables lack the 序号 (row number) column, or empty tables drop it instead of widening the placeholder"
fi

# ── DNS 服务器与规则集表也要有序号列（2026-12-21 用户需求）────────────────────
# 与策略组同一列样式，放在「启用」左侧；用 sed 截取各自的 table 定义段，
# 避免只靠整文件出现次数而漏掉其中一张表。
if sed -n "/s.tab('dns_server'/,/so = ss.option(form.Value, 'label'/p" "$CLIENTJS" \
      | grep -qF "hp.prependIndexColumn(ss, _('No.'))" \
   && sed -n "/s.tab('ruleset'/,/ss.renderSectionAdd = L.bind(renderRuleSetAdd/p" "$CLIENTJS" \
      | grep -qF "hp.prependIndexColumn(ss, _('No.'))"; then
	ok "DNS server and rule-set tables show the 序号 column left of Enable"
else
	bad "DNS server or rule-set table is missing the 序号 column left of Enable"
fi

# ── 订阅 URL 变更时自动同步策略组 hash（2026-12-06）─────────────────────────────
# grouphash = md5(订阅URL)。用户改 URL 后 hash 变化，策略组里存的是旧 hash，
# 会导致该机场节点全部不进配置（237 现场：LY 改 URL 后 47 个节点消失）。
# 修复：把「上一轮成功时的 机场名→hash」持久化到 uci，本轮对比后自动把策略组
# 里的旧 hash 换成新 hash。
USUB="$PKG/root/etc/homeproxy/scripts/update_subscriptions.uc"
if grep -q 'function previous_subscription_hash_map' "$USUB" \
   && grep -q 'function current_subscription_hash_map' "$USUB" \
   && grep -q 'function sync_group_hashes' "$USUB" \
   && grep -q 'subscription_hash_map' "$USUB" \
   && grep -q 'old_subscription_hashes = previous_subscription_hash_map()' "$USUB"; then
	ok "subscription URL changes auto-sync the new hash into every policy group referencing the old one"
else
	bad "subscription URL changes leave policy groups pointing at the stale hash (airport silently disappears)"
fi

# ── 订阅正文格式自动识别，挡住内核无法解析的内容（2026-12-06）──────────────────
# 用户只会复制粘贴链接，分不清 sing-box / Clash / Clash Meta / mihomo / base64 /
# URI 列表。内核实测能吃上述全部格式，真正要挡的是 HTML 错误页、空壳配置、
# 半截正文 —— 写进 provider 种子会让内核启动即 FATAL。
if grep -q 'function detect_subscription_format' "$USUB" \
   && grep -q 'detect_subscription_format(res)' "$USUB" \
   && grep -q '内核无法使用' "$USUB"; then
	ok "subscription bodies are format-checked; HTML/empty/garbage bodies never overwrite a good provider seed"
else
	bad "subscription bodies are written to the provider seed without a format check"
fi

# ── v2rayN 订阅兼容：base64 变体归一化 + 二次解码（2026-12-06）─────────────────
# v2rayN 订阅 = base64 编码的节点链接列表。实测 ucode 的 b64dec 对下列真实变体
# 直接返回 null，会让整条订阅被判 unknown 而拒绝写种子：
#   · URL-safe base64（- _ 代替 + /）
#   · 带 UTF-8 BOM
#   · 二次 base64
# 修复：解码前归一化（去 BOM/空白、URL-safe→标准、补 padding），并对二次 base64
# 再解一层。同时 uri-list 只统计已知代理协议，避免把官网链接当成节点。
if grep -q 'function normalize_base64_text' "$USUB" \
   && grep -q 'function try_base64_decode' "$USUB" \
   && grep -q "replace(s, /-/g, '+')" "$USUB" \
   && grep -q 'uFEFF' "$USUB" \
   && grep -q 'known_schemes' "$USUB"; then
	ok "v2rayN subscriptions work across base64 variants (URL-safe, BOM, no padding, double-encoded)"
else
	bad "v2rayN base64 variants (URL-safe / BOM / double-encoded) would be rejected as unknown format"
fi

# 性能：display name / 结果汇总 / 孤儿 hash 集合原来都是 O(n²)（每条记录
# 全列表重扫），机场一多就是无谓 CPU。改为算一次缓存/查表。
if grep -q '_sub_display_cache' "$USUB" \
   && grep -q 'gh_by_name' "$USUB" \
   && grep -q 'const live_hashes = valid_group_hashes;' "$USUB"; then
	ok "subscription lookups are cached (display name, group hash map, live hashes) instead of O(n²) rescans"
else
	bad "subscription lookups still rescan the URL list per record: O(n²) on airports with many subscriptions"
fi

# ── 订阅 UA 顺序探测 + 记忆（2026-12-06 用户定稿）──────────────────────────────
# 不同机场挑剔的 UA 不同：237 实测 LY 对 v2rayN 系 UA 返回 403，而 sing-box /
# mihomo / Clash 都放行。旧的「主 UA + 备 UA」两段式覆盖不到（备 UA 也是 v2rayN
# 系），两次都 403 → 整条订阅被判失败。新策略：按优先级逐个试，第一个「拿到
# 正文且能解析出节点」的成功即停，并把该 UA 记进 uci 的 ua_<grouphash>，
# 下次优先用它；失败才回到完整列表从头试。
if grep -q 'function fetch_subscription_with_ua_probe' "$USUB" \
   && grep -q 'function subscription_ua_candidates' "$USUB" \
   && grep -q 'function remember_subscription_ua' "$USUB" \
   && grep -q "function remembered_subscription_ua" "$USUB" \
   && grep -q 'fetch_subscription_with_ua_probe(url, groupHash)' "$USUB" \
   && grep -q "return 'ua_' + group_hash" "$USUB"; then
	ok "subscription fetch probes UAs in priority order, stops at the first usable one, and remembers it per airport"
else
	bad "subscription fetch still uses a fixed UA pair instead of ordered probing with per-airport memory"
fi

# ucode 无函数提升：fetch_subscription_with_ua_probe 调用的格式检测函数必须定义在它之前，
# 否则运行到那行抛 Reference error、整轮订阅更新中断（2026-12-06 现场踩过）。
UA_LINE=$(grep -n '^function fetch_subscription_with_ua_probe' "$USUB" | cut -d: -f1)
DETECT_LINE=$(grep -n '^function detect_subscription_format' "$USUB" | cut -d: -f1)
if [ -n "$UA_LINE" ] && [ -n "$DETECT_LINE" ] && [ "$DETECT_LINE" -lt "$UA_LINE" ]; then
	ok "format detection is declared before its caller (ucode has no function hoisting)"
else
	bad "detect_subscription_format is declared after fetch_subscription_with_ua_probe — ucode will throw at runtime"
fi

# v2ray/Xray 客户端配置同样有 outbounds，但条目用 protocol（+settings/vnext 嵌套），
# sing-box 用 type。只看「有 outbounds 数组」会把 v2ray 配置误判成可用，把内核
# 解析不了的内容写进 provider 种子 → 内核启动即 FATAL。
if grep -q "format: 'v2ray-config'" "$USUB" \
   && grep -q 'protocolled' "$USUB" \
   && grep -q 'if (typed > 0)' "$USUB"; then
	ok "v2ray/Xray client configs (outbounds use 'protocol') are rejected instead of being taken for sing-box"
else
	bad "v2ray client configs would pass the sing-box check and poison the provider seed"
fi

# uci 游标只有 delete()，没有 unset()；写 uci.unset 会抛 left-hand side is not
# a function，被外层 catch 吞掉后清理静默失效（2026-12-06 现场）。
# 只看真正的调用（行首非注释、非说明文字里的提及）。
if grep -nE '^[[:space:]]*uci\.unset\(' "$USUB" >/dev/null 2>&1; then
	bad "code calls uci.unset(), which does not exist — cleanup will throw and be silently swallowed"
else
	ok "no uci.unset() calls (the uci cursor only exposes delete())"
fi

# 换过订阅 URL 后，旧 hash 的 ua_<hash> 记忆项应被清掉，否则 uci 里越攒越多。
if grep -q '已清理指向不存在订阅的失效 UA 记忆' "$USUB" \
   && grep -q 'live_hashes' "$USUB"; then
	ok "User-Agent memory for subscription URLs that no longer exist is dropped"
else
	bad "stale ua_<hash> entries are never cleaned up"
fi

# ── sing-box 空壳配置（outbounds 只有 selector / urltest / direct）不能算节点 ──
# 2026-12-18 233 现场：机场对 sing-box UA 返回的 JSON outbounds 只有 3 条
# （节点选择=selector、自动选择=urltest、direct），一条真节点都没有。
# detect_subscription_format 以前按 length(outbounds)=3 判 ok=true →
# 「默认 0 个 → flag=singbox 后 3 个 → 采用后者」→ Node types: none →
# no valid node found → 「订阅更新失败」。修：只数真实代理类型（与
# parse_sing_box_outbound 的 case 列表一致）。
if grep -q 'function is_real_outbound_type' "$USUB" \
   && grep -q 'is_real_outbound_type(ob.type)' "$USUB" \
   && grep -q 'real_nodes' "$USUB"; then
	ok "sing-box outbounds are counted by real node types only (selector/urltest/direct are not nodes)"
else
	bad "detect_subscription_format still counts length(outbounds): an empty-shell sing-box JSON (selector/urltest/direct) passes as 3 nodes"
fi

# same filter for parse_subscription_nodes — choose_subscription_body compares its
# length (the 3 policy entries would otherwise outnumber the real nodes)
if sed -n '/^function parse_subscription_nodes/,/^}/p' "$USUB" | grep -q 'is_real_outbound_type'; then
	ok "parse_subscription_nodes filters out non-node sing-box outbounds too"
else
	bad "parse_subscription_nodes returns raw outbounds: choose_subscription_body would treat selector/urltest/direct as nodes"
fi

# ── 订阅更新必须互斥：并发跑会互相踩 UA 记忆 ──────────────────────────────
# 2026-12-18 233 现场：内核连续启动失败 → init.d 反复 start → 每次 start
# （BOOT_MARK 还没落）再派一次 --boot 订阅更新。三个进程同时跑，各记各的
# 成功 UA（Chrome / mihomo / Clash 互写同一个 ua_<hash>），UA 记忆被来回
# 踩到 sing-box → 拿空壳 JSON → 「no valid node found」。
# 用 mkdir 原子锁（与 fetch_panel.sh 同一套）；让路用专用退出码 75
#（不能 exit 0 —— subscription_update_progress 把 rc===0 当成功）。
ASUB="$PKG/root/etc/homeproxy/scripts/update_subscriptions_async.sh"
if grep -q 'subscription_update.lock' "$ASUB" \
   && grep -q 'lock_acquire' "$ASUB" \
   && grep -q 'exit 75' "$ASUB"; then
	ok "subscription update takes a mkdir lock and yields (exit 75) instead of running concurrently"
else
	bad "subscription update has no mutex: concurrent runs overwrite each other's UA memory"
fi

# unchanged branch: uci.set (subinfo + UA memory) must be committed before return.
# 2026-12-18 233 现场：日志写 switched UA to mihomo，uci get 仍是 sing-box —
# 那段 return true 前没有 uci.commit
if sed -n '/全部 %d 个订阅正文均未变化/,/return true;/p' "$USUB" | grep -q 'uci.commit'; then
	ok "the all-unchanged branch commits uci before returning (UA memory / subinfo survive)"
else
	bad "the all-unchanged branch sets uci without committing: UA switches and subinfo updates are lost"
fi

# ── 直连更新必须真的直连（2026-12-18 233 现场，学 passwall）──────────────────
# 两个独立的坑，缺一不可：
#   ① `su` 缺失时旧 suWrap 静默退化成 root → 既不在 eBPF exclude_uid 里（被
#      劫持进代理），也没 GID 豁免。233 的 busybox 被裁掉 su applet，于是
#      「直连更新」实际走代理、而代理是死的 → 订阅更新失败。
#      修：改用 start-stop-daemon -c nobody:<GID>（busybox 支持，能真 setuid/setgid）。
#   ② 就算 uid 对了，curl 解析域名仍走系统 DNS（dnsmasq → sing-box 5333 →
#      dns.final，可能 detour=默认代理）。修：先用直连 DNS 解析出 IP，再给
#      curl 加 `--resolve host:port:ip`，彻底不查系统 DNS。
HPUC="$PKG/root/etc/homeproxy/scripts/homeproxy.uc"
FWUT="$PKG/root/etc/homeproxy/scripts/firewall_post.ut"
if grep -q 'start-stop-daemon' "$HPUC" \
   && grep -q 'SUBSCRIPTION_FETCH_GID' "$HPUC" \
   && grep -q -- '-c %s:%d' "$HPUC"; then
	ok "direct fetch falls back to start-stop-daemon -c nobody:<gid> when su is missing"
else
	bad "direct fetch silently degrades to root without su: eBPF/GID exemption never applies"
fi

if grep -q 'meta skgid {{ SUBSCRIPTION_FETCH_GID }}' "$FWUT"; then
	ok "nft exempts the subscription-fetch gid from the DNS hijack (skgid ... return)"
else
	bad "the DNS hijack rule has no gid exemption: direct fetch still resolves via sing-box DNS"
fi

if grep -q 'function resolveDomainForCurl' "$HPUC" \
   && grep -q 'function urlHostPort' "$HPUC" \
   && grep -q -- '--resolve %s' "$HPUC"; then
	ok "direct fetch pre-resolves the host and passes --resolve to curl (bypasses system DNS)"
else
	bad "direct fetch relies on system DNS: a dead proxy-side dns.final blocks subscription updates"
fi

# ucode 的 regexp 不支持非捕获组 (?:...) —— 会抛
# 「Syntax error: Repetition not preceded by valid expression」。
# 只查真正的正则字面量（跳过注释行，注释里会写 (?:...) 做说明）。
if sed -n 's|/\*.*\*/||; /^[[:space:]]*\/\*/d; /^[[:space:]]*\*/d; /^[[:space:]]*\/\//d; p' "$HPUC" \
   | grep -qE '/[^/]*\(\?:'; then
	bad "homeproxy.uc uses a non-capturing group (?:...) which ucode's regexp rejects at runtime"
else
	ok "no non-capturing groups in homeproxy.uc regexp literals (ucode cannot parse them)"
fi

# 「有底色就必须有字色」：给元素设了不透明背景却不设 color 时，文字颜色会
# 继承 LuCI 主题，而主题的文字色与我们的 --hp-surface 不保证配对 —— 深色主题下
# 就是「深底 + 深字」，正文读不出来。2026-12-18 233 现场：日志页只有带独立
# 颜色的 WARN/ERROR 行看得见，其余 [INFO] 行一片灰白。
# 这里守两处最容易踩的：日志容器与 chip 标签。
LOGVIEW="$PKG/htdocs/luci-static/resources/homeproxy/logview.js"
HPJS="$PKG/htdocs/luci-static/resources/homeproxy.js"
if sed -n '/^\.hp-log-scroll {/,/^}/p' "$LOGVIEW" | grep -q 'background:' \
   && sed -n '/^\.hp-log-scroll {/,/^}/p' "$LOGVIEW" | grep -q 'color:'; then
	ok "the log box pairs its background with an explicit text colour (readable under dark themes)"
else
	bad "the log box sets a background but no colour: log text inherits the theme and can vanish"
fi

# chip 的两处定义：前一条只留布局、后一条给色；生效的那条必须同时有 bg 与 color。
if sed -n '/^\t*\.hp-chip { display: inline-block; max-width: 130px;/,/}/p' "$HPJS" | grep -q 'color:'; then
	ok "the chip label that actually wins the cascade sets both background and text colour"
else
	bad "the winning .hp-chip rule sets a background but no colour: labels can be unreadable"
fi

# 深色 token 的命中条件必须覆盖各家 LuCI 主题的写法：233 的 fanchmwrt 主题用
# :root[data-darkmode="true"] 而不是 html[class*="dark"] —— 少写一条的话，主题
# 切到深色时 --hp-surface 仍是 #fff（浅底），整页深色里嵌着一块白底日志框
# （2026-12-18 233 现场：页面已是深色、日志框却还是白的）。
if grep -q ':root\[data-darkmode="true"\]' "$HPJS" \
   && grep -q 'html\[class\*="dark"\],' "$HPJS" \
   && grep -q 'data-darkmode="true"\] #homeproxy_status_panel' \
      "$PKG/htdocs/luci-static/resources/view/homeproxy/client.js"; then
	ok "the dark token selector also matches the fanchmwrt theme's :root[data-darkmode=true]"
else
	bad "dark tokens only match html[class*=dark]: under fanchmwrt's dark mode the log box stays white"
fi

# 收尾那行必须能指向「下一步查什么」。2026-12-18 233 现场：勾了「使用代理更新」，
# 节点服务器 TCP 不通，日志前几行写着 exit=35 / Connection reset by peer，
# 收尾却只说「no valid node found」—— 用户会去机场面板找节点问题，方向就错了。
# 现在按「抓取阶段失败」与「正文里 0 节点」分开给提示。
if grep -q 'fetch_failed' "$USUB" \
   && grep -q '代理不可达时必然全部失败' "$USUB" \
   && grep -q '订阅内容/格式问题，不是网络问题' "$USUB"; then
	ok "the final failure line distinguishes an unreachable proxy from a genuinely node-less subscription"
else
	bad "the final failure line still blames the nodes even when the fetch itself failed (proxy unreachable)"
fi

# 末尾必须「按机场逐条」汇总结果与原因（2026-12-18 用户要求）。
# 之前只有一句「Updated 2 of 6, 4 failed」，用户得自己翻三十行日志才能对出
# 哪个机场失败、是过期还是 HTTP 403。现在要求：
#   · 收集 per_sub_result（每个机场一条记录，含 ok/unchanged/failed 与原因）
#   · 按 HTTP 状态码分类（429 限流 / 401,403,451 风控 / 其它码）
#   · 输出「✓ 成功」「✗ 失败」两组，失败带可行动的原因
if grep -q 'per_sub_result' "$USUB" \
   && grep -q 'function fetch_failure_reason' "$USUB" \
   && grep -q 'function http_status_of' "$USUB" \
   && grep -q '各机场结果' "$USUB" \
   && grep -q 'HTTP 429 机场限流' "$USUB" \
   && grep -q '机场按出口 IP / 访问控制拒绝' "$USUB"; then
	ok "the update ends with a per-airport summary (result + actionable reason: expired / HTTP 4xx / timeout)"
else
	bad "the update still ends with bare counts: users cannot tell which airport failed or why"
fi

# 两个新函数必须在 main() 之前定义（ucode 无函数提升；且它们定义在模块顶层，
# 不做嵌套 function —— 全项目没有嵌套 function 的先例，不冒这个方言风险）。
HTTPFN=$(grep -n '^function http_status_of' "$USUB" | cut -d: -f1)
FAILFN=$(grep -n '^function fetch_failure_reason' "$USUB" | cut -d: -f1)
MAINLN=$(grep -n '^function main' "$USUB" | cut -d: -f1)
if [ -n "$HTTPFN" ] && [ -n "$FAILFN" ] && [ -n "$MAINLN" ] \
   && [ "$HTTPFN" -lt "$MAINLN" ] && [ "$FAILFN" -lt "$MAINLN" ]; then
	ok "the per-airport summary helpers are declared at module top level, before main()"
else
	bad "the summary helpers are nested inside main() or declared after it — ucode has no function hoisting"
fi

# 面板「单个机场更新」也要有同样的提示（2026-12-18 用户要求）。
# 那条链路是：Clash API → update_provider.sh → update_subscriptions.uc（把
# subscription_urls 过滤成 1 个）。所以：
#   · 汇总段必须共用（天然覆盖，不需要第二份逻辑）；
#   · update_provider.sh 收尾必须把「机场名 + 原因」写出来，而不是只报 32 位 hash；
#   · 两边通过 subscription-last-result.json 传结论，判断只在 uc 里做一次。
if grep -q 'subscription-last-result.json' "$USUB" \
   && grep -q 'subscription-last-result.json' "$PKG/root/etc/homeproxy/scripts/update_provider.sh" \
   && grep -q 'prov_report_result' "$PKG/root/etc/homeproxy/scripts/update_provider.sh" \
   && ! grep -q 'prov_reason_from_log\|_pair_prov_label' "$PKG/root/etc/homeproxy/scripts/update_provider.sh"; then
	ok "the panel's per-airport update also logs the airport name and reason (shared via a result file, not re-judged)"
else
	bad "the panel's per-airport update still logs only the 32-hex hash, or duplicates the failure classification"
fi


# ── 2026-12-21 238 事故：reality 缺公钥让整个客户端实例起不来 ──────────────
# 根因一：增量更新只遍历 UCI 里**已有**的键，机场给老节点新增字段（reality
# 公钥 / flow / packet_encoding / utls）永远写不进去，tls_reality 却已变成 1。
if grep -q 'for (let v in keys(_new))' "$USUB" \
   && ! grep -q 'map(keys(cfg), (v) => {' "$USUB"; then
	ok "subscription merge writes the union of old and new node keys (new fields reach existing sections)"
else
	bad "subscription merge only walks existing UCI keys, so newly added node fields (reality public_key etc.) are never written"
fi

# 根因二：导入时不校验必填字段，残缺节点照写 UCI，直到 sing-box check 才炸。
if grep -q 'function node_config_missing_fields' "$USUB" \
   && grep -q 'node_config_missing_fields(config)' "$USUB" \
   && grep -q 'tls_reality_public_key' "$USUB"; then
	ok "subscription import rejects nodes missing required fields (uuid/password/reality public_key) instead of poisoning UCI"
else
	bad "subscription import writes nodes with missing required fields; one bad node can make the whole core config invalid"
fi

# 兜底一：生成器遇到 reality 缺公钥时降级为普通 TLS，绝不让一个节点拖垮整机。
if grep -q 'reality_usable' "$GEN_UC" \
   && grep -q 'isEmpty(node.tls_reality_public_key)' "$GEN_UC"; then
	ok "the generator degrades a reality node without public_key to plain TLS instead of emitting an invalid config"
else
	bad "the generator would emit reality without public_key, which makes sing-box refuse to start"
fi

# 兜底二：init.d 校验失败时回退到上一次通过校验的配置，而不是直接 return 1。
if grep -q 'sing-box-c.json.lastgood' "$INIT" \
   && grep -q '回退到上一次可用配置继续启动' "$INIT"; then
	ok "a failed config check falls back to the last good client config instead of leaving the device direct-only"
else
	bad "a failed config check aborts the start with no fallback, so one bad node takes the whole service down"
fi

# ── 2026-12-21 238 现场：SNY 镜像永远停在旧内容 ─────────────────────────────
# 记住的 Clash/1.18.0 对原地址返回一份只有公告/广告伪节点的 Clash YAML
# （剩余流量/套餐到期/官网地址……），黑名单过滤后为 0；紧接着的
# sing-box/1.14.4 同一地址返回 8 个真实节点。旧逻辑「拿到正文即停」，
# 于是每轮都走「黑名单全过滤 → 保留旧镜像」，镜像从 12-20 起没再更新。
# 修法：UA 探测以「过滤后仍有节点」为判据，过滤为空继续试下一个 UA；
# 原地址各 UA 都无可用节点时再自动附加一次 ?flag=singbox（与订阅更新同口径）。
if grep -q 'AUTO_FLAG' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && grep -q 'B64_RESULT' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && grep -q 'ucode -S filter_sub.uc "\$FETCH_BODY" "\$MODE" "\$KW_FILE"' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && grep -q 'fetch_sub "\$flag_url"' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && grep -q '自动附加 ?flag=singbox 后取到可用正文' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh"; then
	ok "mirror UA probing requires the filtered body to still have nodes, and falls back to ?flag=singbox"
else
	bad "mirror UA probing stops at the first non-empty body: ad-only Clash YAML blocks the real sing-box response and the mirror stays stale"
fi

# 过滤助手完全无输出时的旧式透传兜底必须保留（否则助手坏掉时镜像不更新），
# 不能和「过滤后为空」混为一谈。
if grep -q 'FETCH_BODY.raw' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh" \
   && grep -q 'ucode 过滤助手无输出，原样透传不过滤' "$PKG/root/etc/homeproxy/scripts/update_provider_mirror.sh"; then
	ok "a silent filter helper still keeps the raw passthrough fallback (distinct from filtered-empty)"
else
	bad "the raw passthrough fallback for a broken filter helper was lost"
fi

# ----------------------------------------------------------------- summary
printf '\n----------------------------------------\n'
if [ "$FAILED" -eq 0 ]; then
	printf 'ALL CHECKS PASSED (%d checks)\n' "$CHECKS"
	exit 0
fi

printf 'FAILED: %d of %d checks\n' "$FAILED" "$CHECKS"
printf 'Failed checks:%s\n' "$FAILLIST"

# A failing step's stdout is buried in a log that needs a login to read; the
# step summary is one click away on the run page, so repeat the list there.
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
	{
		printf '### %d of %d checks failed\n\n' "$FAILED" "$CHECKS"
		printf '| failed check |\n|---|\n'
		printf '%s\n' "$FAILLIST" | sed -n 's/^  - //p' | sed 's/|/\\|/g; s/^/| /; s/$/ |/'
	} >> "$GITHUB_STEP_SUMMARY" 2>/dev/null
fi

exit 1
