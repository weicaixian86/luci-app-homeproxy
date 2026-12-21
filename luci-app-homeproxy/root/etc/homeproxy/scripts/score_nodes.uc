#!/usr/bin/ucode
'use strict';

/* =====================================================================
 * 综合评分器（对齐 honk 的 Score 语义，sing-box 插件层实现）
 *
 * 数据源（按成本分层）：
 *   ① 业务失败观测（零流量）：tail homeproxy.log 的 ERROR 行，
 *      按 `using outbound/<tag>` 归因到节点；罚分封顶（min(次数,3)*200），
 *      因为一次无关 ERROR（目标服务器拒绝）不该否决一个 183ms 的好节点
 *      （237 现场：日本专线01 被 +500 罚成 683，导致 2% 改善也被切换）。
 *   ② 有界验证（预算制）：每轮预算 ceil(sqrt(n))+1 次真实探测，
 *      经 Clash API `GET /proxies/{tag}/delay` 逐节点实测（delay 接口
 *      对 emoji/中文/竖线 tag 需字节级 URI 编码）。
 *
 * 切换规则（对齐 honk）：
 *   · 样本窗口 10 分钟（第一版 2 分钟导致现任样本刚过期就被切，
 *     香港→台湾→日本来回横跳，237 现场实测）；
 *   · 探测名单按优先级：现任（样本过期先补测）→ 未测成员；
 *     ——按遍历顺序顺测会让每轮测不同的成员、现任永远过期；
 *   · 挑战者需比现任 **>10% 改善** 才切换（在位保护）；
 *   · 现任无有效样本（上一轮探测失败）→ 直接切最优可用；
 *   · 无样本成员本轮不参评（不猜）；
 *   · 状态持久化 /etc/homeproxy/score_state.json，>60 分钟条目清理。
 *
 * 触发：rpcd `score_group_update`（异步脱管）或手动；mkdir 锁互斥，
 *       锁陈旧判定用 mtime（ucode 无 getpid）。
 * ===================================================================== */

import { readfile, writefile, access, popen, stat } from 'fs';
/* ⚠ 本文件的自定义 log(msg) 是写日志函数，会覆盖内置/数学的 log——
   对数曲线必须用别名导入，否则 log(1+k·nd) 会把数值当消息打出
   并返回 undefined（分数 NaN，现场教训）。 */
import { log as math_log, pow as math_pow } from 'math';
import { cursor } from 'uci';
import { sqrt } from 'math';
import { md5 } from 'digest';
import { isEmpty, shellQuote, HP_DIR, RUN_DIR } from 'homeproxy';

const STATE_SCHEMA = 2;
const REUSE_MAX_SECS = 30 * 60;
const STATE_FILE = HP_DIR + '/score_state.json';
const VERSION_FILE = '/usr/share/homeproxy/version';
const LOCK_DIR = RUN_DIR + '/score_nodes.lock';
const SPEED_LOCK = RUN_DIR + '/score_speedtest.lock';
const LOG_FILE = RUN_DIR + '/homeproxy.log';
/* ⚠ 业务失败观测读的是**内核**日志 sing-box-c.log（generate_client.uc 的
   `config.log.output`），不是插件日志 homeproxy.log —— `using outbound/<tag>`
   这类路由/拨号明细只有内核会写。上一版把数据源写成 homeproxy.log 是笔误：
   tail 它永远读不到任何 outbound 归因，业务失败观测等于没实现（236 复核）。 */
const CORE_LOG_FILE = RUN_DIR + '/sing-box-c.log';
/* 业务可靠性的时间常数：30 分钟半衰期（对齐 honk 的 business reliability）。
   与 DEGRADE_TIME_DECAY / BIZ_FAIL_DECAY（15 分钟）不同——那两个是「惩罚随
   时间淡出」，这里是「近期真实成败的加权窗口」：半衰期越长越看重长期稳定，
   越短越接近瞬时。30 分钟 = 既不因一次偶发失败就翻转，也不会被几个月前的
   老战绩长期绑架。HALF_LIFE 原来只用于状态 GC，现复用为可靠性衰减常数。 */
const HALF_LIFE = 30 * 60;
const DELAY_FRESH = 10 * 60;
/* 全量探测每节点超时（2026-12-06 二次定稿）：150+ 节点要做「全量」一轮，单个
   节点不能给 4s——否则最坏 150×4=600s 远超 round_deadline、大批节点被 deadline
   截断又回到「沿用旧样本 → 看起来超时」。正常节点实测真实延迟 140~500ms，
   2.5s 足够且零误判；真卡死的坏节点 2.5s 就判失败，代价可接受。 */
const PROBE_TIMEOUT_MS = 2500;
/* quick 快速检测专用超时：2s。quick 语义是「尽快发现当前节点故障」，
   而卡死的坏节点会白占满分超时。238 实测：正常节点真实延迟仅 140~480ms
   （远小于 2s，零误判）；卡住的坏节点 4s 超时白等 4 秒、双确认最坏 9 秒，
   2s 后最坏仅 5 秒（快 44%）。 */
const QUICK_PROBE_TIMEOUT_MS = 2000;
const QUICK_FALLBACK_RANKS = 3;
/* quick 的退避**连续未解决轮数**上限：每轮退避都探了当前节点 + 前三候选
   却一组都没切走，说明这组既没历史候选、也大概率不是「出站链整体崩」
   （真断网时其它机场的候选同样不可用，但那时 quick_switch 永远 0，这里的
   计数会一直涨；而真恢复后第一轮就能切走、计数清零）。达到上限就放行
   一次全量评分：给第 4 名以后、从未采样过的节点一次实测机会，否则这组会
   被「退避每 3 分钟重设一次」永久钉死在死节点上（237 现场：5 个组 6 小时
   没有任何全量评分机会）。 */
const QUICK_BACKOFF_MAX_ROUNDS = 5;
/* 单轮评分总时限（秒）。2026-12-06 二次定稿：全量探测所有成员，一轮要做
   150+ 次串行探测；通节点 ~0.2~0.5s、少数慢/坏节点 ~2.5s，实测一轮约
   60~120s。放到 240s 留足余量，仍远小于 cron 间隔（30 分钟）与 quick 锁等待，
   不会堆积。超时仍会提前收尾（round_deadline 硬兜底；group_deadline 只是
   逐组递减的参考预算，用于日志，不截断已开始的批量探测）。 */
const ROUND_DEADLINE = 240;     // 单轮评分总时限（秒），超时提前收尾，避免锁长占用
/* quick 等锁要覆盖一整轮全量评分（全量后一轮可到 ~120s）；等不到再放弃。
   等锁结束后必须复测当前节点，避免用陈旧故障记录误切。 */
const QUICK_LOCK_WAIT = ROUND_DEADLINE + 30;

/* ===== 第一档（借鉴 mihomo Smart Group）：多维评分 + 防抖 + 退化检测 ===== */
const TOLERANCE = 0.10;          // 评分容差：最优分要优于现任 10% 才切换
const SWITCH_COOLDOWN = 10 * 60;
const FLAP_WINDOW_SECS = 6 * 60 * 60;
const SWITCH_OVERRIDE_SCORE = 0.25;
const MIN_SCORE_GAIN = 0.03;
/* 权重（分数越低越好）——按 mihomo Smart Group 官方方案：
   score = 0.3×延迟 + 0.3×丢包 - 速度抵扣 + 退化0.5
   抖动项 W_JITTER=0（mihomo 模型不含独立抖动维度；稳定性由丢包 +
   EMA 基线退化检测覆盖）。速度无数据时中性（不奖不罚）。 */
const W_DELAY = 0.30;
const W_LOSS = 0.30;
const W_JITTER = 0.0;
/* 主动全量测速：每节点 N 线程并发下载，测完写 score_speed.json。
   速度是**加分项**：越快越接近 0 成本，最高抵掉 10/90（与面板
   「基础分(0-90) + 速度分(0-10)」同权重：满速正好等于 10 个基础分）。
   与面板同向——快节点排名上升，而非只罚
   不奖（旧模型 pen 封顶导致低于 P90×0.75 的节点恒为 0 分、且比没测速的
   节点还差）。有样本时参与排行与切换；无样本时退回纯基础分。 */
const SPEED_MAX_PENALTY = 10.0 / 90.0;
const SPEED_ACTIVE_FILE = HP_DIR + '/score_speed.json';
/* 主动测速结果的有效期：24 小时。带宽变化慢，不必每轮评分都重测；
   超过 24 小时视为无样本（中性），避免拿一周前的速度长期占分。 */
const SPEED_ACTIVE_TTL = 24 * 60 * 60;
/* 组内至少一半成员有速度样本才启用组内 P90 锚定，避免 1% 样本定全场。 */
const SPEED_COVERAGE_MIN = 0.5;
const SPEED_REF_FLOOR = 512 * 1024;     // 速度参考地板 512KB/s（仅样本足够时）
const SPEED_REF_CEIL = 32 * 1024 * 1024;// 上限 32MB/s
const SPEED_MIN_SAMPLES = 3;            // 组内至少 3 个样本才启用 P90 锚定
/* Paily 对数延迟曲线系数：低延迟区（<500ms）的微小差距不再线性放大，
   高延迟区（>1500ms）惩罚放缓——延迟维度整体更平滑。 */
const LATENCY_CURVE_K = 0.3;
const JITTER_MIN_SAMPLES = 3;    // 抖动样本不足不计惩罚（中性）
const HIST_MAX = 10;             // 每成员保留最近 10 次成功延迟
/* ① 业务失败观测（对齐 honk：可用性 ≠ 可达性）。内核日志里一条 WARN/ERROR
   若点名某 outbound（`using outbound/<tag>` 或错误行含 `outbound/<tag>`），
   记为一次「业务失败」——它代表「能连上、但真实目标没跑通」，是 204 探测
   看不出的「假活」节点。惩罚**封顶且按时间衰减**，避免一次无关 ERROR
   （目标服务器拒绝）否决一个好节点（237 现场：1 次失败被 +500 罚分，
   导致 2% 改善也被切换）。
   量纲对齐现有 score（0~1.5 区间，不是旧版的 683 量级）：
   penalty = BIZ_FAIL_PENALTY × min(失败次数, BIZ_FAIL_MAX_COUNT)，再按
   BIZ_FAIL_DECAY 半衰期衰减；单节点最多 +1.5（与 DEGRADE_PENALTY_MAX 同顶）。 */
const BIZ_FAIL_PENALTY = 0.5;    // 每次业务失败的惩罚步长
const BIZ_FAIL_MAX_COUNT = 3;    // 计入惩罚的失败次数上限（3 → 最多 3×0.5）
const BIZ_FAIL_DECAY = 15 * 60;  // 业务失败惩罚的时间衰减半衰期（15 分钟减半）
const BIZ_LOG_TAIL_BYTES = 64 * 1024; // 单轮最多读新增 64KB，避免积压日志一次性拉满
const BIZ_LOG_TAIL_LINES = 400;  // 单轮最多统计 400 行新增
const BASE_ALPHA = 0.20;         // EMA 基线系数（新样本权重 20%）
const BASE_MIN_SAMPLES = 3;      // 建立基线的最少成功样本
const SPIKE_FACTOR = 3.0;        // 延迟 > 基线×3 视为 spike，不更新基线
const BASE_MAX_STEP_UP = 1.25;   // 基线单次最多上涨 25%
const DEGRADE_FACTOR = 1.5;      // 延迟 > 基线×1.5 标记退化
const RECOVER_FACTOR = 1.2;      // 延迟 ≤ 基线×1.2 才可清除退化
const RECOVER_SUCCESSES = 2;     // 连续成功次数清除退化
const LOSS_MIN_SAMPLES = 3;      // 失败率样本不足不惩罚

/* ===== 借鉴 mihomo Smart 的增强（2026-11-20）=====
   ③ 指数惩罚：连续失败次数越多，惩罚越大（封顶 DEGRADE_PENALTY_MAX）；
      同时按退化已持续时长做时间衰减，久未复现的旧故障不再重罚。
   ④ 时间衰减：样本越久未验证，权重越低（越不可信），分数向中性回摆。
   ② 分阶段恢复：退化节点按 5/10/15/30 分钟递增间隔再探测，避免永久惩罚。 */
const DEGRADE_INDEX_BASE = 0.5;  // 指数惩罚基数：penalty = base * min(n, cap)
const DEGRADE_MAX_FAILS = 3;     // 指数惩罚计入的失败次数上限（3 → 惩罚 3×base）
const DEGRADE_PENALTY_MAX = 1.5; // 指数惩罚绝对上限（不超过不退化满分区间太多）
const DEGRADE_TIME_DECAY = 15 * 60; // 退化惩罚的时间衰减半衰期（15 分钟减半）
const SAMPLE_DECAY_HALF = 20 * 60;  // ④ 样本新鲜度衰减半衰期（20 分钟权重减半）
/* 分阶段恢复：退化后第 1/2/3/4 次再探测的最小间隔（秒），递增，之后固定 30 分钟 */
const RECOVER_STEPS = [5 * 60, 10 * 60, 15 * 60, 30 * 60];
/* ① 快速检测：当前 now 节点延迟 ≥QUICK_MIN_BAD_DELAY 且 > 基线×QUICK_FACTOR，或探测失败即判故障，触发全量评分 */
const QUICK_FACTOR = 1.5;
const QUICK_MIN_BAD_DELAY = 500;
/* 探测目标 URL（2026-12-06 二次定稿）。
   ★ 为什么不再用 google.com/generate_204：
     国内网络直连 google 不稳定，即使节点本身通、经节点到 google 也常失败/高延迟，
     评分器于是把大量「其实可用」的节点判成「超时/失败」——238 现场面板「全球自动」
     一整片超时，而手工逐节点测（gstatic/cloudflare）15/15 全通。google 作为统一
     探测口径会把「节点可用性」和「到 google 的可达性」混为一谈。
   ★ 改用 cp.cloudflare.com/generate_204：Cloudflare 全球 Anycast CDN、国内可达、
     不被 china_list 收编（不像 gstatic 曾被质疑），且实测 15/15 全通、延迟稳定低。
     urltest 出站（generate_client.uc 的 provider_probe_url）的默认值也应与之同口径
     —— 见 generate_client.uc 里对 google/gstatic 的说明；两边都在 0.4.61+ 统一到
     cloudflare。若用户在某分组显式配了 urltest_url，仍以用户配置为准。 */
const PROBE_URL_DEFAULT = 'https://cp.cloudflare.com/generate_204';

function score_probe_url() {
	const uci = cursor();
	uci.load('homeproxy');
	let url = null;
	uci.foreach('homeproxy', 'routing_node', (cfg) => {
		if (url !== null)
			return;
		const candidate = trim(cfg.urltest_url ?? '');
		if (!isEmpty(candidate))
			url = candidate;
	});
	return url ?? PROBE_URL_DEFAULT;
}

/* ===== 系统性故障退避（0.4.41，238 现场教训）=====
   238 现场（2026-11-28 20:03）：sing-box 被 OOM 杀掉 → procd 重启后出站尚未就绪
   → 评分器 `--quick` 立刻检出大批节点「探测失败」→ 触发全量 run()（每组 budget≈22
   次 × 4s 探测 × 多组）→ 单轮 3~5 分钟跑不完，cron 每 3 分钟又调，crond 报
   `process already running` 堆积；更糟的是全量里 incumbent 失败→切换→下一轮 quick
   又报坏→再全量，**自激循环**，把单核 CPU 打满 + 持续读盘约 17 分钟，uhttpd/sshd
   抢不到调度 → WebUI/SSH 应用层超时（TCP 能连上但无响应）。
   根因不是「节点真的坏」，而是「整条出站链刚崩/正在恢复」这种**系统性故障**：
   此时逐个全量探测毫无意义（全部会失败），只会放大负载。
   对策：当一次 quick 检出「参与节点足够多、且故障比例超过阈值」时，判定为系统性
   故障，**不再触发全量评分**，改为进入一段退避窗（BACKOFF_SECS）：窗内 run() 直接
   返回、不做任何探测，等出站自行恢复（sing-box 重启/网络恢复通常十几秒到几分钟）。
   退避窗到期自动解除；期间若 quick 发现故障比例回落到阈值以下，说明已恢复，照常
    工作。这样既阻断自激、又不影响「单节点偶发故障→正常即时切换」的日常路径。

    判定阈值（0.4.42 自适应，替代写死的「≥5 且 ≥60%」）：
    - 全崩：bad_n == checked_n（所有参与节点全失败）→ 任意规模都触发。覆盖「只有
      2~4 个评分组」的小设备，写死绝对数在那种场景会让保护静默失效。
    - 大面积：checked_n ≥ BACKOFF_MIN_NODES(6) 且比例 ≥ BACKOFF_FAIL_RATIO(0.75)
      → 常态零误触发，比旧的 60% 更能滤掉「7 样本里 3~4 个瞬抖」。
    - 刚重启放宽：如果 sing-box 进程年龄 < BACKOFF_YOUNG_CORE_SECS(300s)，说明内核
      刚被拉起（OOM 重启/订阅重连后的强先兆），放宽到比例 ≥ BACKOFF_YOUNG_RATIO(0.5)
      即触发，提前出手防自激——但**不替代**上面的稳态判据：长时间运行后（进程年龄大）
      的大面积故障仍由比例判据兜住（这是纯「内核年龄」方案最大的覆盖缺口）。
    退避早解除：退避窗内某轮 quick 发现比例已回落到阈值以下，立即清 backoff_until，
    把误退避代价从最长 10 分钟压到约一轮（3 分钟）。 */
const BACKOFF_SECS = 600;              // 系统性故障退避窗（10 分钟）
const BACKOFF_FAIL_RATIO = 0.75;       // 稳态大面积故障：比例 ≥75% 且样本 ≥6
const BACKOFF_MIN_NODES = 6;           // 稳态比例判定至少 6 个参与节点（少节点用「全崩」兜）
const BACKOFF_YOUNG_CORE_SECS = 300;   // 内核年龄 < 5 分钟视为「刚重启」
const BACKOFF_YOUNG_RATIO = 0.5;       // 刚重启时放宽到 ≥50% 即触发（不再等全崩）

function log(msg) {
	system(sprintf('printf "%%s %%s\n" "$(date +%%Y-%%m-%%dT%%H:%%M:%%S)" %s >> %s 2>/dev/null',
		shellQuote('[SCORE] ' + msg), shellQuote(LOG_FILE)));
}

/* 评分纯计算走 Rust 助手；ucode 只负责读写状态/日志/调度。助手不可用时
   自动回退到下面的 *_legacy_ucode 实现，保证旧设备（还没装二进制）仍能评分。 */
let native_score_seq = 0;
let native_score_pid = 0;
let native_score_fallback_logged = false;
function native_score_call(op, payload) {
	if (!native_score_pid) {
		let pid = 1;
		try {
			const parts = split(trim(readfile('/proc/self/stat') || ''), ' ');
			if (parts && length(parts) && int(parts[0]) > 0)
				pid = int(parts[0]);
		} catch (e) {
			pid = 1;
		}
		native_score_pid = pid;
	}
	native_score_seq++;
	const in_path = sprintf('%s/.hp-score-%s.%d.%d.json', RUN_DIR, op, native_score_pid, native_score_seq);
	const out_path = in_path + '.out';
	let result = null;
	try {
		writefile(in_path, sprintf('%J\n', payload));
		const rc = system(sprintf('%s score-eval %s %s > %s 2>/dev/null',
			shellQuote('/usr/bin/homeproxy-native'), shellQuote(op),
			shellQuote(in_path), shellQuote(out_path)));
		if (rc == 0) {
			const raw = readfile(out_path);
			if (raw != null && length(raw) > 0)
				result = json(raw);
		}
	} catch (e) {
		result = null;
	}
	system(sprintf('rm -f %s %s 2>/dev/null', shellQuote(in_path), shellQuote(out_path)));
	if (result == null && !native_score_fallback_logged) {
		native_score_fallback_logged = true;
		log('评分计算助手不可用，回退 ucode 计算。');
	}
	return result;
}

/* 取 sing-box 客户端实例的进程年龄（秒）。用 /proc/<pid>/stat 第 22 字段（starttime，
   以 CLK_TCK 为单位）配合 /proc/uptime 计算，busybox sh 下 `ps etimes/lstart` 多不支持，
   此法在 238（busybox 1.37）实测可用、跨内核稳定。取不到进程时返回 -1（视为「年龄未知」，
   退避判定按「非刚重启」处理，不放宽——宁可稳，不误退避）。 */
function core_age_secs() {
	const fd = popen("P=$(ps w | grep 'sing[-]box run' | awk '{print $1}' | head -1); " +
		'[ -n "$P" ] && { ST=$(sed "s/.*) //" /proc/$P/stat | awk \'{print $20}\'); ' +
		'UP=$(awk \'{print $1}\' /proc/uptime); HZ=$(getconf CLK_TCK 2>/dev/null || echo 100); ' +
		'awk -v st="$ST" -v up="$UP" -v hz="$HZ" \'BEGIN{printf "%.0f", up - st/hz}\'; } 2>/dev/null');
	if (!fd)
		return -1;
	let out = '';
	for (let line = fd.read('line'); length(line); line = fd.read('line'))
		out = out + line;
	fd.close();
	out = trim(out);
	if (!length(out))
		return -1;
	const v = +out;
	return (v >= 0) ? int(v) : -1;
}

function lock_acquire(wait_secs) {
	const wait_s = wait_secs ?? 0;
	const deadline = time() + wait_s;
	let notified = false;
	while (access(LOCK_DIR)) {
		const st = stat(LOCK_DIR);
		if (!st || (time() - st.mtime) >= 600) {
			log('发现陈旧评分锁（mtime 超过 10 分钟），清理。');
			system('rm -rf ' + shellQuote(LOCK_DIR));
			break;
		}
		if (wait_s <= 0) {
			log('已有评分任务在跑（锁 mtime 在 10 分钟内），本轮跳过。');
			return false;
		}
		if (!notified) {
			log(sprintf('评分锁占用中，等待当前评分结束（最多 %d 秒）...', wait_s));
			notified = true;
		}
		if (time() >= deadline) {
			log(sprintf('评分锁等待超时（%d 秒），本轮跳过。', wait_s));
			return false;
		}
		system('sleep 2');
	}
	if (system('mkdir ' + shellQuote(LOCK_DIR) + ' 2>/dev/null') != 0) {
		log('评分锁已被其他任务获取，本轮跳过。');
		return false;
	}
	return true;
}

function group_lock_dir(tag) {
	return LOCK_DIR + '.g.' + tag;
}

/* 组级锁：只护「读状态→探组内→切换→写回」这段，不同组可并行。
   state 已在 run() 入口用全局锁 load 进内存（全局锁只护状态文件读写），
   因此组内不再读盘，锁住的只是「同一组不被两个进程同时改」。 */
function group_lock_acquire(tag) {
	const d = group_lock_dir(tag);
	if (system('mkdir ' + shellQuote(d) + ' 2>/dev/null') == 0)
		return d;
	const st = stat(d);
	if (!st || (time() - st.mtime) >= 600) {
		system('rm -rf ' + shellQuote(d));
		if (system('mkdir ' + shellQuote(d) + ' 2>/dev/null') == 0)
			return d;
	}
	return null;
}

function group_lock_release(d) {
	if (d != null)
		system('rm -rf ' + shellQuote(d));
}

function lock_release() {
	system('rm -rf ' + shellQuote(LOCK_DIR));
}

/* 主动测速是否正在运行。基础评分与测速互斥：测速跑满带宽时再全量探测，
   既会把测速样本压低，也会让 1 vCPU 设备同时被两拨进程抢占。陈旧锁按
   测速器同一口径（2 小时）清理，避免崩溃后永久跳过基础评分。 */
function speed_test_running() {
	if (!access(SPEED_LOCK))
		return false;
	const st = stat(SPEED_LOCK);
	if (st && (time() - st.mtime) >= 7200) {
		log('发现陈旧测速锁（超过 2 小时），清理。');
		system('rm -rf ' + shellQuote(SPEED_LOCK));
		return false;
	}
	return true;
}

function api_secret() {
	const uci = cursor();
	return trim(uci.get('homeproxy', 'clash_api', 'secret') || '');
}

/* 把敏感头写进 0600 临时 curl 配置，避免 secret 出现在 curl/sh 的 argv
   （本机任意用户都能通过 ps 看到）。配置由 mktemp 创建后立即收紧权限。 */
function api_config(sec, content_type) {
	const fd = popen('umask 077; mktemp ' + shellQuote(RUN_DIR + '/score_api.XXXXXX') + ' 2>/dev/null');
	if (!fd)
		return null;
	const path = trim(fd.read('line') || '');
	fd.close();
	if (isEmpty(path))
		return null;

	let auth = 'Authorization: Bearer ' + sec;
	auth = replace(auth, /[\r\n]/g, '');
	auth = replace(auth, /\\/g, '\\\\');
	auth = replace(auth, /"/g, '\\"');

	let cfg = sprintf('header = "%s"\n', auth);
	if (!isEmpty(content_type)) {
		let value = replace(content_type, /[\r\n]/g, '');
		value = replace(value, /\\/g, '\\\\');
		value = replace(value, /"/g, '\\"');
		cfg = cfg + sprintf('header = "%s"\n', value);
	}
	writefile(path, cfg);
	return path;
}

function api_get(path) {
	const sec = api_secret();
	const cfg = api_config(sec, null);
	if (!cfg)
		return '';
	const fd = popen(sprintf('curl -s -m 8 --config %s %s 2>/dev/null',
		shellQuote(cfg),
		shellQuote('http://127.0.0.1:9095' + path)));
	if (!fd) {
		system('rm -f ' + shellQuote(cfg));
		return '';
	}
	let out = '';
	for (let line = fd.read('line'); length(line); line = fd.read('line'))
		out = out + line;
	fd.close();
	system('rm -f ' + shellQuote(cfg));
	return out;
}

function api_put(path, body) {
	const sec = api_secret();
	const tmp = RUN_DIR + '/score_put.json';
	writefile(tmp, sprintf('%J\n', body));
	const cfg = api_config(sec, 'Content-Type: application/json');
	if (!cfg) {
		system('rm -f ' + shellQuote(tmp));
		return 1;
	}
	const rc = system(sprintf('curl -s -o /dev/null -m 8 -X PUT --config %s --data-binary @%s %s',
		shellQuote(cfg),
		shellQuote(tmp),
		shellQuote('http://127.0.0.1:9095' + path)));
	system('rm -f ' + shellQuote(cfg) + ' ' + shellQuote(tmp));
	return rc;
}

function uri_escape(s) {
	let out = '';
	for (let i = 0; i < length(s); i++) {
		const b = ord(s, i);
		const c = substr(s, i, 1);
		if ((b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || (b >= 0x30 && b <= 0x39) ||
		    c == '-' || c == '_' || c == '.' || c == '~')
			out = out + c;
		else
			out = out + sprintf('%%%02X', b);
	}
	return out;
}

function load_state() {
	const raw = trim(readfile(STATE_FILE) || '');
	if (isEmpty(raw))
		return { members: {}, updated: 0 };
	const d = json(raw);
	return (type(d) === 'object') ? d : { members: {}, updated: 0 };
}

function save_state(st) {
	const data = sprintf('%.J\n', st);
	const tmp = STATE_FILE + '.tmp';
	writefile(tmp, data);
	if (system(sprintf('mv -f %s %s', shellQuote(tmp), shellQuote(STATE_FILE))) != 0)
		writefile(STATE_FILE, data);
}

function score_state_fingerprint(score_groups, group_members, all_members) {
	const uci = cursor();
	uci.load('homeproxy');
	let cfg_by_label = {};
	uci.foreach('homeproxy', 'routing_node', (cfg) => {
		if (!isEmpty(cfg.label))
			cfg_by_label[cfg.label] = cfg;
	});

	let groups = [];
	for (let g in score_groups) {
		const cfg = cfg_by_label[g] ?? {};
		let ms = [];
		for (let m in (group_members[g] ?? []))
			push(ms, m);
		sort(ms);
		push(groups, sprintf('%s|%s|%s|%s', g, cfg.score_fallback ?? '',
			cfg.enabled ?? '', join(',', ms)));
	}
	sort(groups);

	let nodes = [];
	for (let m in all_members) {
		const cfg = cfg_by_label[m];
		if (type(cfg) !== 'object')
			continue;
		let fields = [];
		for (let k in cfg) {
			if (substr(k, 0, 1) === '.')
				continue;
			push(fields, sprintf('%s=%J', k, cfg[k]));
		}
		sort(fields);
		push(nodes, sprintf('%s|%s', m, join(',', fields)));
	}
	sort(nodes);

	return md5(trim(readfile(VERSION_FILE) || '') + '\n' +
		join('\n', groups) + '\n--\n' + join('\n', nodes));
}

function reuse_window_secs() {
	const uci = cursor();
	uci.load('homeproxy');
	let interval = int(uci.get('homeproxy', 'config', 'score_update_interval') ?? '');
	if (interval <= 0)
		interval = 30;
	return min(interval * 60, REUSE_MAX_SECS);
}

/* 全量基础评分的探测参数（2026-12-08 用户需求）：每批并发数、失败重试
   次数、单节点超时（毫秒）。缺省值与 rpcd、UI 保持一致：64 / 1 / 2500；
   批大小上限 500（用户定稿，超过节点数等价于一次性全并发）。
   64 来自 237（1 vCPU，159 节点）实测：批 32/64/96 成功数同为 146~150，
   64 连续三轮稳定 149、全量约 13~16s；96 波动 146~150、128 掉到 147。 */
function probe_settings() {
	const uci = cursor();
	uci.load('homeproxy');
	let batch = int(uci.get('homeproxy', 'config', 'score_probe_batch') ?? '');
	if (batch <= 0) batch = 64;
	if (batch > 500) batch = 500;
	let retry = int(uci.get('homeproxy', 'config', 'score_probe_retry') ?? '');
	if (retry < 0) retry = 0;
	if (retry > 3) retry = 3;
	let timeout = int(uci.get('homeproxy', 'config', 'score_probe_timeout') ?? '');
	if (timeout < 1000) timeout = 2500;
	if (timeout > 10000) timeout = 10000;
	return { batch: batch, retry: retry, timeout: timeout };
}

function can_reuse_fresh(state, now_ts, fingerprint) {
	if (int(state.schema ?? 0) !== STATE_SCHEMA)
		return false;
	const finished = int(state.finished ?? 0);
	if (finished <= 0 || finished > now_ts + 300)
		return false;
	if (now_ts < 1600000000)
		return false;
	const age = now_ts - finished;
	if (age < 0 || age >= reuse_window_secs())
		return false;
	return (state.fingerprint ?? '') === fingerprint;
}

/* ===== ① 业务失败观测（可用性 ≠ 可达性，零增量流量）=====
   从内核日志**新增部分**扫出「点名 outbound 的 WARN/ERROR」行，按节点累计失败次数。
   为什么读内核日志而不是流量状态：sing-box 的 `/connections` 只反映**存活**
   连接，一条「连上了但目标被拒/超时」的连接在统计里和成功无法区分；只有内核
   日志会明确把那一次失败挂到具体 outbound 上。默认内核日志级别是 warn，
   WARN/ERROR 行一定会落盘（INFO 的路由明细不会，故不能靠 `using outbound`
   单独判失败——它在成功连接上也会出现）。

   ⚠ 真实日志格式（238 裸机实测，务必照这个来，别想当然）：
     `ERROR [... ] connection: open connection to ….  using outbound/hysteria2[[LX] 🇸🇬新加坡专线03|BGP|流媒体]: …`
   `outbound/` 之后**先是协议名**（hysteria2/trojan/vless…），`[` 之后才是**节点
   tag**，且 tag 自身可能以 `[LX]` 这种方括号开头（栈里还有 `]`）。所以**绝不能**
   用 `outbound/([^\[]+)` 抓——那抓到的是协议名 `hysteria2`，归因全错（旧版正是
   这么错的：实测命中 0 个真实节点）。
   正法：遍历当前组成员 tag，在行内用 `index(line, "[" + tag + "]")` **精确锚定**
   节点标签边界（`[tag]` 这个整体子串在 `outbound/…[tag]` 里唯一），既避开协议名
   又容忍 tag 内的空格 / `|` / emoji / 中文。

   只认 WARN / ERROR 级别行（`WARN `/`ERROR ` 前缀或 `[WARN]`/`[ERROR]` 标记）。
   返回 { tag: 本轮新增失败次数 }；任何异常都返回空 map（不罚分）。 */
/* 读内核日志**新增部分**，返回行数组（多组共享，避免每组各 spawn 一次 tail）。
   旧实现每轮都读最后 64KB 再累加，同一行 WARN/ERROR 会在每轮重复计分——
   一条错误留在尾部就能把 biz_n 顶到上限并永久维持惩罚。现在用 inode+字节
   偏移做游标：只统计上次之后追加的日志；首次运行/日志轮转时从当前末尾开始，
   不追溯历史。读到的偏移按实际读入字节推进，避免 stat 与读取之间的追加丢失。 */
function read_core_log_new(state) {
	const lst = stat(CORE_LOG_FILE);
	if (!lst)
		return [];
	const size_type = type(lst.size);
	if ((size_type !== 'int' && size_type !== 'double' && size_type !== 'number') || lst.size < 0)
		return [];
	const ino = lst.inode ?? lst.ino ?? 0;
	const last = (type(state.biz_log) === 'object') ? state.biz_log : null;
	let start;
	if (last && (last.ino ?? 0) === ino && (last.off ?? -1) >= 0 && lst.size >= (last.off ?? 0))
		start = last.off;
	else
		start = lst.size;

	if (lst.size <= start) {
		state.biz_log = { ino: ino, off: lst.size };
		return [];
	}

	let begin = start;
	if (lst.size - begin > BIZ_LOG_TAIL_BYTES)
		begin = lst.size - BIZ_LOG_TAIL_BYTES;

	const fd = popen(sprintf('tail -c +%d %s 2>/dev/null',
		begin + 1, shellQuote(CORE_LOG_FILE)));
	if (!fd)
		return [];
	let data = '';
	try {
		const chunk = fd.read('all');
		if (type(chunk) === 'string')
			data = chunk;
	} catch (e) {
		data = '';
	}
	fd.close();
	if (isEmpty(data)) {
		state.biz_log = { ino: ino, off: start };
		return [];
	}
	const read_bytes = length(data);
	/* 因 64KB 上限从中间开始读时，丢掉第一行残片，避免把半行误归因到节点。 */
	let data_off = begin;
	if (begin > start) {
		const nl = index(data, '\n');
		if (nl >= 0) {
			data = substr(data, nl + 1);
			data_off = begin + nl + 1;
		} else {
			/* 64KB 内连一个换行都没有：无法安全归因，直接跳过这段。 */
			state.biz_log = { ino: ino, off: begin + read_bytes };
			return [];
		}
	}
	/* 只消费到最后一个完整换行为止：日志写入方可能正好停在半行，若把
	   尾部残片也算进去并推进游标，下一轮补全的同一行就永远读不到了。 */
	const last_nl = rindex(data, '\n');
	if (last_nl < 0) {
		state.biz_log = { ino: ino, off: data_off };
		return [];
	}
	data = substr(data, 0, last_nl + 1);
	state.biz_log = { ino: ino, off: data_off + last_nl + 1 };
	let lines = split(data, /[\r\n]+/);
	if (length(lines) > BIZ_LOG_TAIL_LINES)
		lines = slice(lines, length(lines) - BIZ_LOG_TAIL_LINES);
	return lines;
}

/* 对给定成员标签集合，从已读好的日志行里统计本轮新增业务失败次数。 */
function count_business_failures_legacy_ucode(lines, members) {
	const out = {};
	if (type(members) !== 'array' || length(members) === 0)
		return out;
	for (let ln in lines) {
		const line = ln;
		/* 级别过滤：内核日志首行形如 `+0800 2026-… ERROR [id 15.2s] connection: …` */
		if (!(match(line, /(^|[^A-Za-z])(WARN|ERROR)([^A-Za-z]|$)/) ||
		      match(line, /\[(WARN|ERROR)\]/)))
			continue;
		/* 必须是一条点名 outbound 的连接行 */
		if (!match(line, /outbound\//))
			continue;
		/* 遍历成员，用 `[tag]` 精确锚定（真实格式 outbound/<proto>[<tag>]）。
		   tag 名字是另一个前缀时，`[tag]` 的闭括号能避免误配（abc vs abcd）。 */
		for (let tag in members) {
			if (index(line, '[' + tag + ']') >= 0) {
				out[tag] = (out[tag] ?? 0) + 1;
				break;   /* 一行只归因一个节点，避免共享 carrier 重复计 */
			}
		}
	}
	return out;
}

function count_business_failures(lines, members) {
	const res = native_score_call('count-biz-failures', { lines: lines, members: members });
	if (type(res) === 'object')
		return res;
	return count_business_failures_legacy_ucode(lines, members);
}

/* 主动全量测速结果（score_speedtest.uc 产出）。样本 24h 内有效时返回
   { tag: B/s }；没有样本返回空 map，速度项按中性处理。开关只控制自动
   定时，手动测速的结果同样参与评分。
   不再用 /connections 被动快照：它统计的是「当前有没有大流量」，不是节点
   带宽，空闲好节点会被误判为低速，还会把缓冲/预读算进去。 */
function load_active_speeds_legacy_ucode(now_ts) {
	const out = {};
	const tried = {};
	const empty = { updated: 0, speeds: out, tried: tried };
	let d = null;
	try { d = json(readfile(SPEED_ACTIVE_FILE) || ''); } catch (e) { return empty; }
	if (type(d) !== 'object' || type(d.members) !== 'object')
		return empty;
	const updated = int(d.updated ?? 0);
	if (!updated || now_ts - updated > SPEED_ACTIVE_TTL)
		return empty;
	for (let tag, m in d.members) {
		if (type(m) === 'object') {
			tried[tag] = 1;
			if (m.ok === true && (m.speed ?? 0) > 0)
				out[tag] = m.speed;
		}
	}
	return { updated: updated, speeds: out, tried: tried };
}

function load_active_speeds(now_ts) {
	const res = native_score_call('load-active-speeds', {
		path: SPEED_ACTIVE_FILE, now_ts: now_ts, ttl: SPEED_ACTIVE_TTL
	});
	if (type(res) === 'object' && type(res.speeds) === 'object' &&
	    type(res.tried) === 'object' && (type(res.updated) === 'int' || type(res.updated) === 'double'))
		return res;
	return load_active_speeds_legacy_ucode(now_ts);
}

/* 组内 P90 速度参考锚定：样本不足 3 个或覆盖率不足一半时返回 0
   （该组本轮不计速度项，避免少数样本把整组锚死）。 */
function compute_speed_ref_for_legacy_ucode(members, speeds) {
	let vals = [];
	for (let tag in members) {
		const v = speeds[tag];
		if (v != null && v > 0)
			push(vals, v);
	}
	if (length(vals) < SPEED_MIN_SAMPLES)
		return 0;
	if (length(members) > 0 && length(vals) < length(members) * SPEED_COVERAGE_MIN)
		return 0;
	sort(vals, (a, b) => (a - b));
	/* 最近秩 P90：第 ceil(0.9·n) 个样本（1-based）。旧写法 int(n*0.9)
	   在 n=10 时会取到最大值（第 10 个），而不是 P90（第 9 个），
	   小样本组的速度锚会被抬高。
	   ⚠ ucode 的 math 模块不导出 ceil（237 现场：整份评分器启动即
	   `Module does not export ceil`），故用整数上取整 (9n+9)/10。 */
	let idx = int((length(vals) * 9 + 9) / 10) - 1;
	if (idx < 0) idx = 0;
	if (idx >= length(vals)) idx = length(vals) - 1;
	let ref = vals[idx];
	if (ref < SPEED_REF_FLOOR) ref = SPEED_REF_FLOOR;
	if (ref > SPEED_REF_CEIL) ref = SPEED_REF_CEIL;
	return ref;
}

function compute_speed_ref_for(members, speeds) {
	const res = native_score_call('compute-speed-ref', { members: members, speeds: speeds });
	if (type(res) === 'int' || type(res) === 'double')
		return res;
	return compute_speed_ref_for_legacy_ucode(members, speeds);
}

/* 探测一个节点。timeout_ms 可选（默认全量用的 4s）：quick 传 2s，
   见 QUICK_PROBE_TIMEOUT_MS 注释——quick 是「快速发现故障」，卡住的坏节点
   用 4s 超时会白等满分，2s 足够（238 实测正常节点真实延迟仅 140~480ms）。 */
function probe_member_legacy_ucode(tag, timeout_ms) {
	const enc = uri_escape(tag);
	const resp = api_get(sprintf('/proxies/%s/delay?timeout=%d&url=%s',
		enc, timeout_ms ?? PROBE_TIMEOUT_MS, uri_escape(score_probe_url())));
	if (isEmpty(resp))
		return null;
	const d = json(resp);
	return (type(d) === 'object' && d.delay != null) ? d.delay : null;
}

function probe_member(tag, timeout_ms) {
	const cfg = api_config(api_secret(), null);
	if (!cfg)
		return null;
	const res = native_score_call('probe-one', {
		tag: tag,
		timeout_ms: timeout_ms ?? PROBE_TIMEOUT_MS,
		cfg: cfg,
		probe_url: score_probe_url()
	});
	system('rm -f ' + shellQuote(cfg));
	if (type(res) === 'object' && 'value' in res)
		return res.value;
	return probe_member_legacy_ucode(tag, timeout_ms);
}

/* 并发批量探测（2026-12-06 二次定稿）。
   ★ 为什么需要：probe_member 每次 popen 一个 curl（-m 8）串行探测，「全球自动」
   159 个节点一轮最坏 159×2.5s≈400s，远超 round_deadline → 大批节点被截断、
   面板显示超时（237 现场）。这里一次性把所有节点并发探测，总耗时≈最慢那个
   （约 2.5s），一轮全量秒级完成。
   做法：① 复用一份 api config（含 secret，0600）；
         ② 在一个 /bin/sh 里对每个节点起后台 curl，写 <idx>.out；
         ③ wait 等全部完成；④ 读回每个 .out 解析 delay。
   返回 { tag: delay_or_null }。nodes 是节点名数组。 */
function batch_probe_map_legacy_ucode(nodes, timeout_ms) {
	let result = {};
	if (type(nodes) !== 'array' || !length(nodes))
		return result;

	const sec = api_secret();
	const cfg = api_config(sec, null);
	if (!cfg) {
		/* 拿不到 api 配置：退化为逐个串行，保证功能不失效 */
		for (let i = 0; i < length(nodes); i++)
			result[nodes[i]] = probe_member(nodes[i], timeout_ms);
		return result;
	}

	const tm = timeout_ms ?? PROBE_TIMEOUT_MS;
	const probe_url_enc = uri_escape(score_probe_url());
	/* 目录名必须带进程号：quick 在拿评分锁之前就会探测，可能与全量评分
	   在同一秒并发；只用 time() 会让两边共用同一目录、互相 rm/覆盖结果。 */
	let pid = 0;
	try { pid = int(split(trim(readfile('/proc/self/stat') || ''), ' ')[0] || 0); } catch (e) { pid = 0; }
	const dir = sprintf('%s/score_batch_%d_%d', RUN_DIR, time(), pid);
	system(sprintf('rm -rf %s; mkdir -p %s', shellQuote(dir), shellQuote(dir)));

	/* 生成一个 shell 脚本：每个节点后台并发 curl，结果写 idx.out */
	let script = '#!/bin/sh\n';
	for (let i = 0; i < length(nodes); i++) {
		const enc = uri_escape(nodes[i]);
		const url = sprintf('http://127.0.0.1:9095/proxies/%s/delay?timeout=%d&url=%s',
			enc, tm, probe_url_enc);
		script += sprintf("curl -s -m %d --config %s %s -o %s/%d.out 2>/dev/null &\n",
			int(tm / 1000) + 4, shellQuote(cfg), shellQuote(url), shellQuote(dir), i);
	}
	script += 'wait\n';
	const spath = dir + '/run.sh';
	writefile(spath, script);
	system(sprintf('sh %s', shellQuote(spath)));

	for (let i = 0; i < length(nodes); i++) {
		let resp = '';
		try { resp = trim(readfile(sprintf('%s/%d.out', dir, i)) || ''); } catch (e) { resp = ''; }
		let delay = null;
		if (!isEmpty(resp)) {
			try {
				const d = json(resp);
				if (type(d) === 'object' && d.delay != null)
					delay = d.delay;
			} catch (e) { delay = null; }
		}
		result[nodes[i]] = delay;
	}

	system(sprintf('rm -rf %s', shellQuote(dir)));
	system('rm -f ' + shellQuote(cfg));
	return result;
}

function batch_probe_map(nodes, timeout_ms) {
	if (type(nodes) !== 'array' || !length(nodes))
		return {};
	const cfg = api_config(api_secret(), null);
	if (!cfg) {
		let result = {};
		for (let i = 0; i < length(nodes); i++)
			result[nodes[i]] = probe_member(nodes[i], timeout_ms);
		return result;
	}
	const res = native_score_call('probe-batch', {
		nodes: nodes,
		timeout_ms: timeout_ms ?? PROBE_TIMEOUT_MS,
		cfg: cfg,
		probe_url: score_probe_url()
	});
	system('rm -f ' + shellQuote(cfg));
	if (type(res) === 'object')
		return res;
	return batch_probe_map_legacy_ucode(nodes, timeout_ms);
}

/* 分批并发探测（2026-12-08 用户需求）：把节点按 batch_size 切成若干批，
   批次之间串行、批内仍然全部并发；失败节点在 retry 次内只对失败者重试。
   目的是在 1 vCPU 设备上压低瞬时并发，减少「临界节点被挤过超时线」的假
   失败，同时用重试兜住偶发抖动。deadline（round_deadline）是总时限：到点
   后剩余节点不再探测，**不出现在返回对象里**，调用方据此保留旧样本，而不是
   把「没轮到」误记成「失败」。返回 { tag: delay_or_null }，已探测但失败的
   值为 null。 */
function batch_probe_chunked(nodes, timeout_ms, batch_size, retry, deadline) {
	let out = {};
	if (type(nodes) !== 'array' || !length(nodes))
		return out;
	if (batch_size < 1) batch_size = 1;
	let pending = slice(nodes, 0, length(nodes));
	const attempts = retry + 1;
	let stopped = false;
	for (let a = 0; a < attempts && length(pending) > 0 && !stopped; a++) {
		let next = [];
		for (let off = 0; off < length(pending); off += batch_size) {
			if (deadline != null && time() >= deadline) {
				stopped = true;
				break;
			}
			const chunk = slice(pending, off, off + batch_size);
			const r = batch_probe_map(chunk, timeout_ms);
			for (let t in chunk) {
				if (r[t] != null)
					out[t] = r[t];
				else {
					out[t] = null;
					push(next, t);
				}
			}
		}
		pending = next;
	}
	return out;
}

/* 更新单个成员的 EMA 延迟基线 + 退化标记（借鉴 mihomo Smart）：
   · 成功：样本<BASE_MIN_SAMPLES 用算术平均 bootstrap，之后用 EMA（新 20%）；
     延迟 > 基线×SPIKE_FACTOR 视为 spike 不更新；单次上涨限 BASE_MAX_STEP_UP。
   · 失败：立即标记退化。
   · 恢复：延迟 ≤ 基线×RECOVER_FACTOR 且连续 RECOVER_SUCCESSES 次成功才清除（滞后防抖）。 */
function update_baseline_legacy_ucode(st, success, delay) {
	if (success && delay != null) {
		const base = st.base ?? null;
		if (base == null || st.base_n == null || st.base_n < BASE_MIN_SAMPLES) {
			/* bootstrap：累加平均 */
			const prev_sum = (st.base_sum ?? 0) + delay;
			st.base_sum = prev_sum;
			st.base_n = (st.base_n ?? 0) + 1;
			st.base = prev_sum / (st.base_n * 1.0);
		} else if (delay > base * SPIKE_FACTOR) {
			/* spike：不更新基线（异常值忽略） */
		} else {
			let nb = base * (1 - BASE_ALPHA) + delay * BASE_ALPHA;
			/* 单次最多上涨 BASE_MAX_STEP_UP 倍 */
			if (nb > base * BASE_MAX_STEP_UP)
				nb = base * BASE_MAX_STEP_UP;
			st.base = nb;
		}

		/* 退化恢复：延迟回到基线附近且连续成功 N 次 */
		const nb = st.base ?? null;
		if (st.deg) {
			if (nb != null && delay <= nb * RECOVER_FACTOR) {
				st.deg_ok = (st.deg_ok ?? 0) + 1;
				if (st.deg_ok >= RECOVER_SUCCESSES) {
					st.deg = 0;
					st.deg_ok = 0;
					st.deg_fail_n = 0;
					st.deg_since = 0;
				}
			} else {
				st.deg_ok = 0;
			}
		}
	} else {
		/* 失败：标记退化，累计失败次数（供指数惩罚），记录退化起点（供时间衰减 +
		   分阶段恢复的递增间隔） */
		if (!st.deg) {
			st.deg = 1;
			st.deg_since = time();
		}
		st.deg_fail_n = (st.deg_fail_n ?? 0) + 1;
		st.deg_ok = 0;
	}
}

function update_baseline(st, success, delay) {
	const res = native_score_call('update-baseline', { state: st, success: success, delay: delay });
	if (type(res) === 'object' && type(res.state) === 'object') {
		const src = res.state;
		for (let k in src)
			st[k] = src[k];
		return;
	}
	update_baseline_legacy_ucode(st, success, delay);
}

/* 业务可靠性：半衰期加权的近期失败率（0..1，越低越好）。
   这是本项建议的核心——用「近期加权」取代「全生命周期原始计数比」：
     · 旧口径 loss = fail_cnt/(ok_cnt+fail_cnt)，两个月前的一串失败会永远拖累
       一个早已好转的节点，也体现不出「最近稳定性」；
     · 新口径把 rel_ok / rel_fail 在**每次探测时**按 HALF_LIFE(30min) 半衰期
       先衰减旧值、再给本次结果 +1（见 run() 探测块）。于是最近 30 分钟的成败
       权重最高、更早的战绩逐半衰期淡出，等价于一个 30 分钟半衰期的 EWMA。
       比值只随新样本变化（这是对的：可靠性就是对已观测结果的统计）。
   这里只做「读取并算出当前失败率」的纯计算，**不在计算时再乘共享衰减**——
   两个计数用同一个 rel_ts 同倍缩放，比值不变，反而会引入整数除法陷阱
   （238 复核：age==0 时 w=1 为 int，30/33 被截断成 0）。故强制浮点、且只在
   更新路径做时间衰减。证据不足时退回全期计数比，保证冷启动平滑、不突变。 */
function reliability_loss_legacy_ucode(st, now_ts) {
	let eff_ok = (st.rel_ok ?? 0) * 1.0;
	let eff_fail = (st.rel_fail ?? 0) * 1.0;
	const eff_total = eff_ok + eff_fail;
	if (eff_total >= LOSS_MIN_SAMPLES)
		return eff_fail / (eff_total * 1.0);
	/* 有效样本不足：退回全期计数比（与旧口径一致，冷启动平滑）。 */
	const total = (st.ok_cnt ?? 0) + (st.fail_cnt ?? 0);
	return (total >= LOSS_MIN_SAMPLES) ? ((st.fail_cnt ?? 0) / (total * 1.0)) : 0;
}

function reliability_loss(st, now_ts) {
	const res = native_score_call('reliability-loss', { state: st, now_ts: now_ts });
	if (type(res) === 'int' || type(res) === 'double')
		return res;
	return reliability_loss_legacy_ucode(st, now_ts);
}

/* 计算单个成员的评分（分数越低越好，与 mihomo Smart 同构）：
   score = 对数延迟项 + W_LOSS*失败率 + 抖动 + 退化指数惩罚 + 业务失败惩罚 */
function compute_score_legacy_ucode(st, speed, speed_ref, now_ts) {
	if (!st || !st.ok || st.delay == null)
		return 999;      /* 无样本/失败：极高，仅当全部如此才用 */
	let nd = st.delay / 2000.0;   /* /2000 会被 ucode 当整数除法截断成 0，必须用浮点 */
	if (nd > 1) nd = 1;
	/* Paily 对数延迟曲线：delay_term = ln(1+k·nd)/ln(1+k)。150ms→0.085、
	   500ms→0.285、1000ms→0.533、2000ms→1.0——与线性接近但高延迟区
	   增长放缓，低延迟节点之间的差距不再主导评分。 */
	nd = math_log(1 + LATENCY_CURVE_K * nd) / math_log(1 + LATENCY_CURVE_K);
	/* 失败率：改为 30 分钟半衰期的近期加权口径（见 reliability_loss）。 */
	let loss = reliability_loss(st, now_ts);
	let sc = W_DELAY * nd + W_LOSS * loss;

	/* 抖动维度：最近 N 次成功延迟的极差 / 基线（归一上限 1）。
	   稳定节点极差约为基线的 10~20%（惩罚 0.03~0.06）；
   忽高忽低的节点极差接近基线甚至更高（惩罚逼近 0.30）。 */
	if (type(st.hist) === 'array' && length(st.hist) >= JITTER_MIN_SAMPLES) {
		let mx = st.hist[0], mn = st.hist[0];
		for (let v in st.hist) {
			if (v > mx) mx = v;
			if (v < mn) mn = v;
		}
		const jb = st.base ?? ((mx + mn) / 2.0);
		if (jb > 0) {
			let jn = (mx - mn) / (jb * 1.0);
			if (jn > 1) jn = 1;
			sc += W_JITTER * jn;
		}
	}

	/* ③ 指数惩罚 + 时间衰减：失败次数越多罚越重（封顶），但惩罚随退化已持续
	   时长按半衰期衰减（久未复现的旧故障不再重罚）。deg_fail_n 由 update_baseline
	   在失败时累加、成功时清零。 */
	if (st.deg) {
		/* deg_fail_n 缺省（老状态文件）按 1 次算；下限 1、上限 DEGRADE_MAX_FAILS */
		let _fn = (st.deg_fail_n ?? 1);
		if (_fn < 1) _fn = 1;
		const n = min(_fn, DEGRADE_MAX_FAILS);
		let pen = DEGRADE_INDEX_BASE * n;
		if (pen > DEGRADE_PENALTY_MAX)
			pen = DEGRADE_PENALTY_MAX;
		/* 时间衰减：自 deg_since 起每 DEGRADE_TIME_DECAY 秒惩罚减半 */
		let since = (st.deg_since ?? 0);
		if (!since) since = (st.ts ?? 0);
		const age = (since > 0) ? (time() - since) : 0;
		if (age > 0)
			pen = pen * math_pow(0.5, age / DEGRADE_TIME_DECAY);
		sc += pen;
	}

	/* ④ 样本新鲜度衰减：样本越久未验证越不可信 → 分数向中性（0.5）回摆。
	   刚验证的样本权重 1.0，一个 SAMPLE_DECAY_HALF 后半衰。已 ok 的节点
	   st.ts 会在每轮探测刷新；这里只影响“久未探测”的陈旧样本。 */
	const _ts = (st.ts ?? 0);
	if (_ts > 0) {
		const sample_age = (time() - _ts);
		if (sample_age > 0) {
			const w = math_pow(0.5, sample_age / SAMPLE_DECAY_HALF);
			/* 用 (1-w) 把分数往中性 0.5 拉：w=1 不改，w→0 收缩到 0.5 */
			sc = sc * w + 0.5 * (1 - w);
		}
	}

	/* 速度项：主动全量测速结果（24h 内）。**加分**——越快成本越低，最高
	   抵掉 SPEED_MAX_PENALTY(10/90)，正好等于面板的 10 个速度分。调用方在
	   「有有效速度样本」时把综合分并入选优/现任对比（见 run() 里
	   active_has_speed / sc_rank）；无样本时退回纯基础分，避免带宽抖动把
	   流量切走。
	   ⚠ 必须放在基础样本新鲜度回摆**之后**：速度是刚测的新证据，不能被
	   十几分钟前的基础样本 age 一起打折。否则定时测速（04:00 跑完约 19
	   分钟）第一次重算只拿到半速权重，下一轮基础评分又恢复满权重，容易
	   造成排行/切换来回跳。
	   ⚠ 这里只算分、不改 st：compute_score 会被多个调用点复用（基础分、
	   现任分），在里面写 st 会让后一次调用把前一次的结果冲掉。速度分由
	   调用方单独持久化成 st.speed / st.speed_score（见主循环）。 */
	if (speed != null && speed > 0 && speed_ref > 0) {
		let ns = speed / (speed_ref * 1.0);
		if (ns > 1) ns = 1;
		sc -= SPEED_MAX_PENALTY * ns;
	}

	/* ① 业务失败惩罚（可用性 ≠ 可达性）：st.biz_n 是最近累计的、点名本节点的
	   内核 WARN/ERROR 次数（见 observe_business_failures），st.biz_ts 是最近
	   一次观测时间。惩罚按次数封顶 + 时间半衰期衰减，**直接加在分上、不再随
	   样本新鲜度回摆**——它是真实流量的负证据，不该被「样本陈旧」稀释掉。
	   ★ 与「退化」是两条独立证据：退化看的是探测延迟劣化，业务失败看的是
	     真实连接是否跑通。一个「延迟极低但连上就失败」的假活节点，只有这一项
	     能把它压下去（238 现场：204 探测全绿、真实访问 000 的节点）。 */
	if ((st.biz_n ?? 0) > 0 && (st.biz_ts ?? 0) > 0) {
		let bn = min(st.biz_n, BIZ_FAIL_MAX_COUNT);
		let bpen = BIZ_FAIL_PENALTY * bn;
		const bage = time() - st.biz_ts;
		if (bage > 0)
			bpen = bpen * math_pow(0.5, bage / BIZ_FAIL_DECAY);
		sc += bpen;
	}

	return sc;
}

function compute_score(st, speed, speed_ref, now_ts) {
	const res = native_score_call('compute-score', {
		state: st, speed: speed, speed_ref: speed_ref, now_ts: now_ts
	});
	if (type(res) === 'int' || type(res) === 'double')
		return res;
	return compute_score_legacy_ucode(st, speed, speed_ref, now_ts);
}

function member_rank_score_legacy_ucode(st, speed, speed_ref, has_speed, now_ts) {
	return (has_speed && speed != null && speed > 0)
		? compute_score(st, speed, speed_ref, now_ts)
		: compute_score(st, null, 0, now_ts);
}

function member_rank_score(st, speed, speed_ref, has_speed, now_ts) {
	const res = native_score_call('member-rank-score', {
		state: st, speed: speed, speed_ref: speed_ref, has_speed: has_speed, now_ts: now_ts
	});
	if (type(res) === 'int' || type(res) === 'double')
		return res;
	return member_rank_score_legacy_ucode(st, speed, speed_ref, has_speed, now_ts);
}

function quick_probe_bad_legacy_ucode(st, delay) {
	if (delay == null)
		return true;
	return (st && st.base != null && delay >= QUICK_MIN_BAD_DELAY && delay > st.base * QUICK_FACTOR);
}

function quick_probe_bad(st, delay) {
	const res = native_score_call('quick-probe-bad', { state: st, delay: delay });
	if (type(res) === 'object' && 'value' in res)
		return res.value;
	return quick_probe_bad_legacy_ucode(st, delay);
}

/* 识别综合评分组：uci 里 node=='score' 的 routing_node 段（生成器把它们
   生成为 type=Selector、tag=组显示名）。返回 [tag, ...]（已确认在
   Clash API 里存在且类型为 Selector 的）。 */
/* 递归展开成员（对齐 mihomo Smart 的 resolve 语义）：score 组引用其它
   score 组时，展开到叶子节点——评叶子、选叶子，外层 now 直接指向全池
   综合最优的真实节点。叶子延迟数据节点级共享（state.members 按节点名
   存），子组评分器的实测外层直接复用，几乎不增加探测量。
   urltest/selector 子组不展开：内核 urltest 自选、用户手选的内层自治
   不应被外层绕过。depth 限 4 防配置成环。 */
function expand_score_members_legacy_ucode(tags, proxies, score_tags, depth) {
	let out = [];
	for (let t in tags) {
		const sub = proxies[t];
		if (depth < 4 && sub != null && type(sub.all) === 'array' &&
		    length(sub.all) > 0 && ~index(score_tags, t)) {
			for (let x in expand_score_members_legacy_ucode(sub.all, proxies, score_tags, depth + 1))
				if (!~index(out, x))
					push(out, x);
		} else if (!~index(out, t)) {
			push(out, t);
		}
	}
	return out;
}

function expand_score_members(tags, proxies, score_tags, depth) {
	const res = native_score_call('expand-members', {
		tags: tags, proxies: proxies, score_groups: score_tags, depth: depth
	});
	if (type(res) === 'array')
		return res;
	return expand_score_members_legacy_ucode(tags, proxies, score_tags, depth);
}

function find_score_groups(proxies) {
	const uci = cursor();
	uci.load('homeproxy');
	let groups = [];
	uci.foreach('homeproxy', 'routing_node', (cfg) => {
		if (cfg.node !== 'score' || cfg.enabled === '0' || isEmpty(cfg.label))
			return;
		const p = proxies.proxies?.[cfg.label];
		if (type(p) === 'object' && p.type === 'Selector')
			push(groups, cfg.label);
	});
	return groups;
}

/* ① 显式故障兜底：把组的显示标签（= selector tag）映射回 UCI 段，读其
   score_fallback，解析成真实 outbound tag。返回：
     · ''(空串) → keep（默认，全部成员不可用时维持现状，绝不偷偷直连）；
     · 'direct-out' / 'block-out' / 某策略组 tag → 全组故障时切到该目标。
   目标 tag 已在生成器里作为 selector 成员下发（否则 PUT 会被静默忽略）。 */
function score_fallback_outbound(group_tag) {
	const uci = cursor();
	uci.load('homeproxy');
	let fb = null;
	uci.foreach('homeproxy', 'routing_node', (cfg) => {
		if (cfg.node !== 'score' || isEmpty(cfg.label) || cfg.label !== group_tag)
			return;
		const v = trim(cfg.score_fallback ?? '');
		if (isEmpty(v) || v === 'keep')
			return;
		if (v === 'direct')
			fb = 'direct-out';
		else if (v === 'block')
			fb = 'block-out';
		else {
			/* 指向另一策略组：取该组的显示标签作为 tag */
			const t = uci.get_all('homeproxy', v) || {};
			if (!isEmpty(t) && t['.type'] === 'routing_node' && !isEmpty(t.label))
				fb = t.label;
		}
	});
	return fb;
}

function run(already_locked, reuse_fresh, speed_only) {
	if (!already_locked && !lock_acquire())
		return { result: false, error: 'already_running' };

	if (!speed_only && speed_test_running()) {
		log('主动测速进行中，本轮基础评分跳过；测速结束后会自动重算速度分。');
		lock_release();
		return { result: true, skipped: true, changes: 0, summary: [] };
	}

	const now_ts = time();
	const state = load_state();
	/* 整轮总时限：超过 ROUND_DEADLINE 就停止探测并收尾，避免任何一次异常
	   运行把锁占到 180s 量级、把后续 quick/全量全部拖成「锁超时跳过」。 */
	const round_deadline = now_ts + ROUND_DEADLINE;

	/* 系统性故障退避：上一次 quick 判定整条出站链故障（见 BACKOFF_SECS 注释）后，
	   退避窗内不做任何探测，直接返回。避免全量评分在出站未就绪时自激打满 CPU。 */
	if ((state.backoff_until ?? 0) > now_ts) {
		const left = int((state.backoff_until - now_ts));
		log(sprintf('系统性故障退避中（还剩 %d 秒），跳过本轮全量评分，等出站恢复。', left));
		lock_release();
		return { result: true, backoff: true, changes: 0, summary: [] };
	}

	let summary = [];

	const raw = api_get('/proxies');
	const proxies = isEmpty(raw) ? null : json(raw);
	if (type(proxies) !== 'object' || isEmpty(proxies.proxies)) {
		lock_release();
		return { result: false, error: 'clash_api_unreachable' };
	}

	const score_groups = find_score_groups(proxies);

	/* ① 业务失败观测：内核日志只读「上次游标之后的新增部分」（整轮一次，
	   各组共享）。biz_n 按「节点」跨组共享存储，必须**每节点每轮只累加一次**——
	   否则一个属于多个评分组的节点，同一批日志会被重复计 N 次（实测 3 组节点
	   3 条日志被记成 biz_n=9）。故先对全部评分组成员取并集、用并集归因统计
	   一次，在组循环前写入 state；组循环内只读该值参与评分，不再累加。 */
	if (type(state.members) !== 'object')
		state.members = {};
	let _all_members = [], _mseen = {}, _group_members = {};
	for (let _g in score_groups) {
		const _sp = proxies.proxies[_g];
		if (type(_sp) !== 'object' || isEmpty(_sp.all))
			continue;
		const _gm = expand_score_members(_sp.all, proxies.proxies, score_groups, 0);
		_group_members[_g] = _gm;
		for (let _m in _gm) {
			if (_mseen[_m])
				continue;
			_mseen[_m] = true;
			push(_all_members, _m);
		}
	}

	const state_fp = score_state_fingerprint(score_groups, _group_members, _all_members);
	if (!speed_only && reuse_fresh && can_reuse_fresh(state, now_ts, state_fp)) {
		log(sprintf('[reuse] 上次综合评分完成于 %d 秒前，配置未变，跳过本轮全量评分。',
			now_ts - int(state.finished)));
		lock_release();
		return { result: true, reused: true, changes: 0, summary: [] };
	}

	let biz_fail_global = {};
	if (!speed_only) {
		const biz_lines = read_core_log_new(state);
		biz_fail_global = count_business_failures(biz_lines, _all_members);
		if (length(_all_members) > 0) {
			let _gb = 0;
			for (let _t in biz_fail_global)
				_gb += biz_fail_global[_t];
			if (_gb > 0)
				log(sprintf('业务失败观测：日志新增 %d 条点名 %d 个评分节点', _gb, length(biz_fail_global)));
			for (let _m in biz_fail_global) {
				let _st = state.members[_m] ?? null;
				if (!_st)
					_st = { ok_cnt: 0, fail_cnt: 0 };
				/* 旧计数按 15 分钟半衰期先衰减，再累加本轮新增。否则「历史上
				   累计到上限」的节点只要偶发一条新错误，就会立刻恢复满额
				   +1.5 惩罚（biz_n 封顶只限次数、不随时间清零），违背「一次
				   无关错误不应长期否决好节点」的定稿。 */
				let _bn = (_st.biz_n ?? 0) * 1.0;
				const _bts = (_st.biz_ts ?? 0);
				if (_bn > 0 && _bts > 0 && now_ts > _bts)
					_bn = _bn * math_pow(0.5, (now_ts - _bts) / BIZ_FAIL_DECAY);
				_st.biz_n = _bn + biz_fail_global[_m];
				_st.biz_ts = now_ts;
				state.members[_m] = _st;
			}
		}
	}

	/* 主动全量测速结果（所有组共享；每组再按成员算自己的 P90 参考）。
	   没有样本就明确记一行，方便现场判断「速度分为什么没出现」。 */
	const active = load_active_speeds(now_ts);
	const speeds = active.speeds;
	let speed_n = 0;
	for (let k in speeds)
		speed_n++;
	if (speed_n > 0)
		log(sprintf('主动测速样本：%d 个节点（24 小时内有效）', speed_n));
	else
		log('无有效主动测速样本：速度项不计分（可在「评分数据」页开启主动全量测速）。');

	/* 全局是否有有效速度样本（2026-12-08 用户定稿）：
	   · 有 → 选优/切换/排行一律用「基础分+速度分」（综合分），速度分及时生效；
	   · 无 → 全部退回纯基础分，和旧行为完全一致。
	   用全局标志而不是逐节点判断：避免「部分节点有速度样本、部分没有」时，
	   同一组里有的按综合分有的按基础分，口径不一致导致排序错乱。 */
	let active_has_speed = (speed_n > 0);

	/* 组间时间预算（2026-12-06 二次定稿）：原来把剩余时间按「剩余组数」均分，
	   可各组节点数差异巨大 —— 「全球自动」一组就 159 个节点，却和只有几个节点的
	   小组合拿一样多时间（1/N），于是大组被 deadline 截断、大量节点没测完，
	   面板又回到「一整片超时」的观感（237 现场：全量后只有 37/159 有延迟）。
	   改为**按成员数加权**：某组拿到的软预算 ≈ 剩余时间 × (该组成员数 / 剩余待测
	   成员总数)。节点多的组自然分到更多时间；小组成员少、很快做完，剩余时间
	   自动回流给后面的组。仍以 round_deadline 为硬上限。 */
	let _groups_left = length(score_groups);
	/* 预统计「还没轮到的组」的成员节点数之和（去重前先按组累加，够用即可） */
	let _members_left = 0;
	{
		let _cnted = {};
		for (let _g2 in score_groups) {
			for (let _m2 in (_group_members[_g2] ?? []))
				if (!_cnted[_m2]) { _cnted[_m2] = true; _members_left++; }
		}
	}

	let probe_cfg = null;
	if (!speed_only) {
		probe_cfg = probe_settings();
		log(sprintf('[probe] 批=%d 重试=%d 超时=%dms', probe_cfg.batch, probe_cfg.retry, probe_cfg.timeout));
	}

	for (let tag in score_groups) {
		_groups_left--;
		const score_proxy = proxies.proxies[tag];
		if (type(score_proxy) !== 'object' || isEmpty(score_proxy.all))
			continue;
		let group_deadline = 0;
		const incumbent = score_proxy.now ?? '';
		if (!speed_only) {
			const remaining_time = max(round_deadline - time(), 0);
			/* 本组独占的成员数（去重到「还没被前面组消耗」的口径太复杂，这里用
			   本组占剩余待测的比例近似即可，偏差由 round_deadline 硬兜底）。 */
			const this_n = length(_group_members[tag] ?? []);
			let share;
			if (_members_left > 0 && this_n > 0)
				share = remaining_time * (this_n / _members_left);
			else
				share = remaining_time / max(_groups_left + 1, 1);
			/* 至少给一点时间，避免比例算成 0 直接跳过整组 */
			if (share < 5) share = 5;
			group_deadline = time() + int(share);
			/* 扣掉本组已消耗的成员数，供后续组计算剩余 */
			_members_left -= this_n;
			if (_members_left < 0) _members_left = 0;
		}
		/* 组级锁：另一进程正在评同一组则跳过本组（不阻塞其它组）。
		   总时限到了也停止进入新组，尽快收尾释放全局锁。 */
		const glock = group_lock_acquire(tag);
		if (glock == null) {
			log(sprintf('[skip] %s: 该组正被另一评分进程处理，跳过。', tag));
			continue;
		}
		if (!speed_only && time() >= round_deadline) {
			group_lock_release(glock);
			log(sprintf('[skip] %s: 本轮总时限已到，跳过。', tag));
			continue;
		}
		if (!speed_only)
			log(sprintf('[budget] %s: 组内参考预算约 %ds（实际以总时限为准）', tag, group_deadline - time()));

		const members = expand_score_members(score_proxy.all, proxies.proxies, score_groups, 0);
		const n = length(members);
		/* 每组独立 P90：不同组的节点池差异很大，用全局参考会把「全球组」
		   的快节点当成「地区组」的标准，地区组全员吃满惩罚。 */
		const speed_ref = compute_speed_ref_for(_group_members[tag] ?? [], speeds);
		/* ① 本组业务观测日志：读组循环前的并集统计（biz_fail_global），只读不累加。 */
		let _bt = 0, _bn = 0;
		for (let _m in members)
			if ((biz_fail_global[_m] ?? 0) > 0) { _bt += biz_fail_global[_m]; _bn++; }
		if (_bt > 0)
			log(sprintf('业务失败观测[%s]：日志新增 %d 条点名本组节点(%d 个)', tag, _bt, _bn));
		/* 探测预算（2026-12-06 二次定稿）：改为**全量**——每轮把所有成员都测一遍。
		   原 ~2*sqrt(n)+6 且至少 20（150 → 约 30）：每轮只测约 30 个，其余沿用
		   十几分钟前的旧样本，面板上大量节点直到轮次很久才被刷新、看起来像
		   「超时/失败」（238 现场：节点实测 15/15 全通，面板却一整片超时）。
		   全量的代价是单轮变长，用三处配合控制：① 每节点超时默认 2.5s
		   （正常节点实测 140~500ms 足够，可在界面调）；② round_deadline
		   放宽；③ 分批探测受 round_deadline 硬兜底，到点即停并沿用旧
		   样本，不会无限拖。 */
		let budget = n;
		if (budget > n) budget = n;
		let probe_count = 0;
		let probe_list = [];
		let batch = {};

		if (!speed_only) {
			const incumbent_st = state.members?.[incumbent] ?? null;
			const incumbent_fresh = incumbent_st && incumbent_st.ok && (now_ts - incumbent_st.ts) < DELAY_FRESH;

		/* 探测名单（有界）：现任样本过期优先补测，其次未测成员，最后按
		   样本时间【最旧优先】轮询补足预算——保证基线与抖动历史（hist）
		   在全体成员上逐步积累，而不是只有现任/新成员有样本。 */
		if (incumbent && !incumbent_fresh)
			push(probe_list, incumbent);
		/* 优先重探「当前算法分最好」的候选：保证竞争最优的几个（如 98 vs 99
		   分）每轮都是刚测过的，避免用旧样本比较导致排名翻转。取现有 state
		   里 score 有效且最小的前 ceil(budget/2) 个强制纳入。 */
		let cands = [];
		for (let m in members) {
			const st = state.members?.[m];
			if (st && st.ok && st.score != null) {
				/* 退化节点仍受分阶段恢复间隔约束，不在此强制重探 */
				if (st.deg) continue;
				push(cands, { m: m, sc: st.score });
			}
		}
		sort(cands, (a, b) => (a.sc - b.sc));
		const force_n = int((budget + 1) / 2);
		for (let c in cands) {
			if (length(probe_list) >= force_n) break;
			if (!~index(probe_list, c.m)) push(probe_list, c.m);
		}
		for (let m in members)
			if (state.members?.[m] == null && !~index(probe_list, m))
				push(probe_list, m);
		let olds = [];
		for (let m in members) {
			if (~index(probe_list, m))
				continue;
			const st = state.members?.[m];
			/* ② 分阶段自动恢复：退化节点按 5/10/15/30 分钟的递增间隔再探测，
			   刚挂的节点 5 分钟就重试，反复挂的才逐步拉长——避免永久惩罚，也
			   不让坏节点每轮都白占探测预算。deg_retry_n 是退化后已重试的次数。 */
			if (st && st.deg) {
				const step = RECOVER_STEPS[min((st.deg_retry_n ?? 0), length(RECOVER_STEPS) - 1)];
				if ((now_ts - (st.ts ?? 0)) < step)
					continue;
			}
			/* ok=false 的成员也要参与“最老优先”轮询——否则探测失败的节点
			   永远没有重测机会（评分池持续缩水，组会退化成“无可用样本”）。 */
			if (st && (st.ok || (st.fail_cnt ?? 0) > 0))
				push(olds, { m: m, ts: st.ts ?? 0 });
		}
		sort(olds, (a, b) => (a.ts - b.ts));
		for (let o in olds) {
			if (length(probe_list) >= budget)
				break;
			push(probe_list, o.m);
		}
		if (length(probe_list) > budget)
			probe_list = slice(probe_list, 0, budget);

		/* 分批准原子探测（2026-12-08）：按「全量测试设置 · 基础评分」里的
		   批大小 / 重试次数 / 超时推进。批内并发、批间串行，避免 1 vCPU
		   设备被一次性 159 并发压到临界节点假失败；失败节点按配置重试。
		   总时限用 round_deadline 硬兜底，防止极端参数把一轮拖成一小时。
		   探测结果先进 batch 缓存，下面的循环只查缓存。
		   --speed-only 不探测，batch 为空，只重算速度分与排行。 */
			batch = batch_probe_chunked(probe_list, probe_cfg.timeout,
				probe_cfg.batch, probe_cfg.retry, round_deadline);
		}

		let best_tag = '', best_score = 9999;
		for (let m in members) {
			let st = state.members?.[m] ?? null;
			/* ① biz_n 已在组循环前按「节点并集」每节点只累加一次（biz_fail_global），
			   这里不再写，避免一个属于多个组的节点被重复计 N 次。 */
			/* 需要探测时更新样本与基线。只应用 batch 里真实探测过的节点：
			   超过总时限没轮到的（不在 batch 里）保留旧样本，绝不记成失败。
			   探测已经按批完成，这里只是写状态，不再用 group_deadline 截断，
			   否则刚测到的结果会在写回前被丢掉、白测一轮。 */
			if (!(st && st.ok && (now_ts - st.ts) < DELAY_FRESH) &&
			    (~index(probe_list, m) && probe_count < budget) &&
			    (m in batch)) {
				probe_count++;
				const delay = batch[m] ?? null;
				const success = (delay != null);
				if (!st) st = { ok_cnt: 0, fail_cnt: 0 };
				st.delay = delay;
				st.ok = success;
				st.ts = now_ts;
				/* 业务可靠性累计（半衰期加权）：先把上次的 rel_ok/rel_fail
				   按自 rel_ts 起的实际间隔衰减，再给本次结果 +1，然后把 rel_ts
				   推到 now。这样「近 30 分钟」的成败占主导，旧战绩自然淡出，
				   而不是像 ok_cnt/fail_cnt 那样把全生命周期等权累加。 */
				{
					let rok = (st.rel_ok ?? 0), rfail = (st.rel_fail ?? 0);
					const rls = (st.rel_ts ?? 0);
					if (rls > 0) {
						const w = math_pow(0.5, (now_ts - rls) / HALF_LIFE);
						rok = rok * w;
						rfail = rfail * w;
					}
					if (success) rok = rok + 1;
					else rfail = rfail + 1;
					st.rel_ok = rok;
					st.rel_fail = rfail;
					st.rel_ts = now_ts;
				}
				if (success) {
					st.ok_cnt = (st.ok_cnt ?? 0) + 1;
					/* 记录最近 HIST_MAX 次成功延迟，供抖动维度使用。
					   ⚠ ucode 的 push(arr, x) 返回的是新长度（int），不是数组——
					   不能写 st.hist = push(...)，必须语句式调用原地修改。 */
					if (type(st.hist) !== 'array')
						st.hist = [];
					push(st.hist, delay);
					if (length(st.hist) > HIST_MAX)
						st.hist = slice(st.hist, length(st.hist) - HIST_MAX);
				}
				else st.fail_cnt = (st.fail_cnt ?? 0) + 1;
				update_baseline(st, success, delay);
				/* ② 退化节点被重探一次就推进阶段（下次按更长间隔再来） */
				if (st.deg)
					st.deg_retry_n = (st.deg_retry_n ?? 0) + 1;
				state.members[m] = st;
			}
			/* 速度分（0~10，越快越高）对**所有**成员都算并持久化：失败节点
			   也要能显示「0+速度分」，不能因为本轮没连上就丢失已有速度样本。
			   speed_score 只用于展示拆分，失败节点仍不参与选优。
			   不能靠 sc - sc_base 反推——样本新鲜度衰减会同时作用在两个原始
			   分上，差值不等于真实速度分且会随样本变旧漂移。
			   速度时间戳用主动测速文件的 updated，而不是本轮评分时间，否则
			   每次评分都会把旧样本刷新成「刚刚测的」，面板和有效期判断失真。 */
			let speed_score = null;
			if (speeds[m] != null && speeds[m] > 0 && speed_ref > 0) {
				let ns = speeds[m] / (speed_ref * 1.0);
				if (ns > 1) ns = 1;
				speed_score = int(10 * ns + 0.5);
				if (speed_score > 10) speed_score = 10;
				if (st) {
					st.speed = speeds[m];
					if (active.updated > 0)
						st.speed_ts = active.updated;
				}
			}
			/* 失败节点只要还有新鲜速度样本，速度分至少记 1 分：用户要求
			   「有速度就别显示 0+0」，让「0+速度分」能区别于纯失败无样本
			   （无样本时为 null→显示 +0）。可用节点仍按四舍五入，不抬高。 */
			if (st && !st.ok && speed_score === 0)
				speed_score = 1;
			if (st) {
				st.speed_score = speed_score;
				/* 共享节点会同时出现在多个评分组，而每组 P90 锚不同。
				   分组持久化，面板才能按当前组显示正确的速度分，而不是
				   被最后一个处理的组覆盖。 */
				if (type(st.speed_scores) !== 'object')
					st.speed_scores = {};
				if (speed_score != null)
					st.speed_scores[tag] = speed_score;
				else
					delete st.speed_scores[tag];
			}
			/* 本轮主动测速是否尝试过该节点（即使没取到有效样本）。展示层
			   据此把「测过但没样本」显示为 +0，与「从没测过」区分开。 */
			if (st)
				st.speed_tried = (active.tried[m] ?? 0) ? 1 : 0;

			if (!st || !st.ok || st.delay == null)
				continue;
			/* 基础分：延时+丢包+抖动+退化+业务失败，不含速度。 */
			const sc_base = compute_score(st, null, 0, now_ts);
			/* 综合分：基础分 - 主动测速抵扣（封顶 10/90 = 面板 10 分）。 */
			const sc = compute_score(st, speeds[m] ?? null, speed_ref, now_ts);
			/* 切换/排行用分（2026-12-08 用户定稿）：有有效速度样本时用「综合分」
			   （基础分+速度分），速度分及时加入排行、并按总分切换最优；没有
			   速度样本时退回纯基础分（与旧行为一致）。这样「速度分完成即生效」，
			   而没测速的组/节点仍按基础分排序，两者不冲突。 */
			const sc_rank = member_rank_score(st, speeds[m] ?? null, speed_ref, active_has_speed, now_ts);
			/* 持久化算法分（分越低越好），供状态页统一显示：
			   质量分 = 100 - min(100, 分×100)，越高越好。 */
			st.base_score = sc_base;
			st.score = sc;
			if (sc_rank < best_score) {
				best_score = sc_rank;
				best_tag = m;
			}
		}

		/* 状态 GC 只属于基础评分：--speed-only 不探测、也不该顺手删掉
		   旧的基础样本（否则测速重算会把一小时的基线/失败历史清空）。 */
		if (!speed_only) {
			for (let k in (state.members ?? {})) {
				const _ts = state.members[k].ts ?? 0;
				const _bts = state.members[k].biz_ts ?? 0;
				/* 保留有近期业务失败观测的节点（即使本轮未探到），否则 biz-only
				   记录会被探测时间 GC 误删，导致刚记下的失败当场丢失。 */
				if (now_ts - _ts > 2 * HALF_LIFE && now_ts - _bts > 2 * HALF_LIFE)
					delete state.members[k];
			}
		}

		if (!best_tag) {
			/* --speed-only 没有重新探测，全部成员“不可用”只可能是旧样本
			   本来就没有/已过期，不能据此切兜底出站（首轮只测速、尚未做
			   基础评分时尤其危险）。保留现状，等基础评分判断。 */
			if (speed_only) {
				log(sprintf('[speed-only] %s: 无可用基础样本，跳过排行与切换。', tag));
				group_lock_release(glock);
				continue;
			}
			/* 全组无可用成员样本 = 所有节点都探测失败/无数据。按显式兜底处理：
			   配了 score_fallback 就切到兜底出站（真实流量不至于全断在死节点上）；
			   默认 keep 维持现状（不偷偷直连，避免流量泄漏）。 */
			const fb_tag = score_fallback_outbound(tag);
			if (!isEmpty(fb_tag)) {
				const rc = api_put(sprintf('/proxies/%s', uri_escape(tag)), { name: fb_tag });
				if (rc == 0) {
					log(sprintf('[fallback] %s 无可用成员，已切到兜底出站 %s', tag, fb_tag));
					push(summary, sprintf('%s: (no alive) -> %s', tag, fb_tag));
				} else {
					log(sprintf('[fallback] %s 切到兜底出站 %s 失败（rc=%d）', tag, fb_tag, rc));
				}
			} else {
				log(sprintf('组「%s」无可用成员样本，维持现状（未配置兜底，不自动直连）。', tag));
			}
			group_lock_release(glock);
			continue;
		}

		/* 现任评分（用于容差防抖）：与选优同一口径——有速度样本用综合分，
		   没有就用基础分，保证「最优」和「现任」在同一把尺子上比较。 */
		const inc_st = state.members?.[incumbent] ?? null;
		const incumbent_score = (inc_st && inc_st.ok)
			? member_rank_score(inc_st, speeds[incumbent] ?? null, speed_ref, active_has_speed, now_ts)
			: 9999;

		const score_gain = incumbent_score - best_score;
		const required_gain = (incumbent_score * TOLERANCE > MIN_SCORE_GAIN) ? incumbent_score * TOLERANCE : MIN_SCORE_GAIN;
		const prev_fg = state.flap?.[tag] ?? null;
		const cooldown_active = prev_fg && prev_fg.last_ts && (now_ts - prev_fg.last_ts) < SWITCH_COOLDOWN;

		if (best_tag === incumbent) {
			log(sprintf('[保持] %s：当前节点 %s 仍最优（分数 %.2f）', tag, incumbent, best_score));
		} else if (incumbent_score < 9999 && score_gain < required_gain) {
			log(sprintf('[暂缓] %s：挑战者 %s 分数 %.2f，当前节点 %s 分数 %.2f（提升 %.2f < 门槛 %.2f），不切换',
				tag, best_tag, best_score, incumbent, incumbent_score, score_gain, required_gain));
		} else if (incumbent_score < 9999 && cooldown_active && incumbent_score <= SWITCH_OVERRIDE_SCORE) {
			log(sprintf('[暂缓] %s：挑战者 %s 分数 %.2f，当前节点 %s 分数 %.2f（距上次切换 %d 秒，冷却中）',
				tag, best_tag, best_score, incumbent, incumbent_score, now_ts - prev_fg.last_ts));
		} else {
			const best_st = state.members?.[best_tag] ?? null;
			if (best_st && now_ts - (best_st.ts ?? 0) >= DELAY_FRESH) {
				const confirm_delay = probe_member(best_tag, QUICK_PROBE_TIMEOUT_MS);
				if (quick_probe_bad(best_st, confirm_delay)) {
					log(sprintf('[暂缓] %s：挑战者 %s 的陈旧样本复测未通过（delay=%s），本次不切换',
						tag, best_tag, confirm_delay == null ? '失败' : sprintf('%dms', confirm_delay)));
					group_lock_release(glock);
					continue;
				}
				log(sprintf('[复测] %s：挑战者 %s 陈旧样本复测通过（delay=%dms）', tag, best_tag, confirm_delay));
			}
			const rc = api_put(sprintf('/proxies/%s', uri_escape(tag)), { name: best_tag });
			if (rc != 0) {
				log(sprintf('[切换失败] %s：%s -> %s（rc=%d），不记录切换与冷却', tag, incumbent, best_tag, rc));
				group_lock_release(glock);
				continue;
			}
			/* ④ 切换回切统计（对齐 honk 的 switchFlap）：记录本组「上一次切换的
			   来源节点」——若本次切回的对象正好是上一次切换的**来源**，说明是
			   来回横跳，flap 计数 +1。配合上面的 tolerance（在位保护）一起看：
			   偶发一次 switch 正常；同一组连续多次 flap 说明阈值/权重需调。 */
			if (type(state.flap) !== 'object')
				state.flap = {};
			let fg = state.flap[tag];
			if (type(fg) !== 'object')
				fg = { prev_incumbent: '', flap: 0, switches: 0 };
			if (type(fg.flap_events) !== 'array')
				fg.flap_events = [];
			fg.switches = (fg.switches ?? 0) + 1;
			if (fg.prev_incumbent === best_tag) {
				fg.flap = (fg.flap ?? 0) + 1;
				push(fg.flap_events, now_ts);
			}
			fg.prev_incumbent = incumbent;
			fg.last_ts = now_ts;
			let _flap_events = [];
			for (let _ft in fg.flap_events)
				if (_ft >= now_ts - FLAP_WINDOW_SECS)
					push(_flap_events, _ft);
			fg.flap_events = _flap_events;
			fg.flap_window = length(_flap_events);
			state.flap[tag] = fg;
			log(sprintf('[切换] %s：%s -> %s 分数 %.2f（原节点 %.2f）rc=%d（累计切换 %d 次，回切 %d 次，窗口内 %d 次）',
				tag, incumbent, best_tag, best_score, incumbent_score, rc, fg.switches, fg.flap, fg.flap_window));
			if (fg.flap_window >= 2)
				log(sprintf('[flap-warn] %s 近 %d 小时回切 %d 次（A→B→A 往返），切换阈值或权重可能需调整',
					tag, int(FLAP_WINDOW_SECS / 3600), fg.flap_window));
			push(summary, sprintf('%s: %s -> %s', tag, incumbent, best_tag));
		}
		group_lock_release(glock);
	}

	state.updated = now_ts;
	state.schema = STATE_SCHEMA;
	/* speed-only 只重算分数与排行，没有做基础探测：不要刷新 finished /
	   fingerprint，否则下一轮 --reuse-fresh 会误以为刚完成基础评分。 */
	if (!speed_only) {
		state.finished = time();
		state.fingerprint = state_fp;
	}
	save_state(state);
	lock_release();

	return { result: true, changes: length(summary), summary: summary, speed_only: !!speed_only };
}

/* ① 实时故障切换的快速检测（--quick，由 cron 每 3 分钟调用，开销极小）：
   探每个 score 组「当前选中的 now 节点」，正常则立即退出；一旦发现当前节点
   探测失败（不通）或延迟 ≥QUICK_MIN_BAD_DELAY 且 > 基线×QUICK_FACTOR（明显劣化），
   先按本组排行尝试前三节点（跳过当前节点）并实测确认，切到第一个健康候选；
   只有前三节点都异常时才触发一次完整评分。

   实现为三阶段（多个组常指向同一节点，如香港高速01 被 3 组共用）：
     阶段0：收集各冷却已过的组的 now，按节点去重；
     阶段1：对去重后的节点各探一次（2s 超时 + 双确认），结果缓存按节点复用；
     阶段2：按组判定，分摊阶段1 的探测结果。
   故障节点卡满超时时，去重把「N 组各探一次」压成「1 次」。
   借鉴 mihomo Smart「握手超历史平均 1.5 倍即怀疑 → 立即切换」。 */
let quick_failures = [];
let quick_candidates = {};
let quick_backoff_until = 0;
let quick_backoff_clear = false;

/* 与完整评分共用原始综合成本分，升序取前 3；展示层的取整/截断不参与选优。 */
function quick_group_rank_legacy_ucode(proxies, score_groups, tag, state, active, now_ts) {
	const p = proxies.proxies[tag];
	if (type(p) !== 'object' || isEmpty(p.all))
		return [];
	const members = expand_score_members(p.all, proxies.proxies, score_groups, 0);
	const speeds = active.speeds;
	const speed_ref = compute_speed_ref_for(members, speeds);
	const has_speed = !isEmpty(speeds);
	let list = [];
	for (let name in members) {
		const st = state.members?.[name] ?? null;
		if (!st || !st.ok || st.delay == null)
			continue;
		push(list, { name: name, delay: st.delay,
			rank: member_rank_score(st, speeds[name] ?? null, speed_ref, has_speed, now_ts) });
	}
	sort(list, (a, b) => {
		if (a.rank !== b.rank)
			return a.rank - b.rank;
		return a.delay - b.delay;
	});
	let out = [];
	for (let i = 0; i < length(list) && i < QUICK_FALLBACK_RANKS; i++)
		push(out, list[i].name);
	return out;
}

function quick_group_rank(proxies, score_groups, tag, state, active, now_ts) {
	const res = native_score_call('quick-group-rank', {
		proxies: proxies,
		score_groups: score_groups,
		tag: tag,
		state: state,
		active: active,
		now_ts: now_ts
	});
	if (type(res) === 'array')
		return res;
	return quick_group_rank_legacy_ucode(proxies, score_groups, tag, state, active, now_ts);
}

function quick_check() {
	const raw = api_get('/proxies');
	const proxies = isEmpty(raw) ? null : json(raw);
	if (type(proxies) !== 'object' || isEmpty(proxies.proxies))
		return false;
	const score_groups = find_score_groups(proxies);
	const state = load_state();
	const now_ts = time();
	const active = load_active_speeds(now_ts);
	let need_full = false;
	quick_failures = [];
	quick_candidates = {};
	quick_backoff_until = 0;
	quick_backoff_clear = false;

	/* 阶段 0：先收集「冷却已过」的组各自的当前节点 now，按节点去重。
	   多个组常指向同一节点（238 实测：香港高速01 被香港/全球/亚洲 3 组共用），
	   每个节点只探一次即可——探测结果被引用的所有组共享。故障节点卡 2s 超时时，
	   这能把「3 组各探一次=6s」压成「1 次=2s」。 */
	let group_now = {};          /* group tag -> now 节点名 */
	let uniq_nodes = [];         /* 去重后的待探节点 */
	for (let tag in score_groups) {
		const sp = proxies.proxies[tag];
		if (type(sp) !== 'object')
			continue;
		const now = sp.now ?? '';
		if (isEmpty(now))
			continue;
		if ((state.quick_cd?.[tag] ?? 0) > now_ts)   /* 冷却中：不探 */
			continue;
		group_now[tag] = now;
		if (!~index(uniq_nodes, now))
			push(uniq_nodes, now);
	}

	/* 阶段 1：对去重后的节点各探一次（QUICK 用 2s 超时）。缓存 delay 供各组分摊。
	   探测失败做二次确认（sleep 1 再探），两次都失败才算该节点故障。
	   2026-12-06：改用并发批量探测（batch_probe_map），把「首轮探测」和
	   「需二次确认的节点」各并发跑一批，替代逐个串行的 probe_member。 */
	let node_delay = {};         /* node -> delay 或 null(故障) */
	const first_batch = batch_probe_map(uniq_nodes, QUICK_PROBE_TIMEOUT_MS);
	let recheck = [];            /* 需要二次确认的节点 */
	for (let node in uniq_nodes) {
		let delay = first_batch[node] ?? null;
		const st = state.members?.[node] ?? null;
		if (quick_probe_bad(st, delay))
			push(recheck, node);
		node_delay[node] = delay;
	}
	/* 二次确认：所有需复测节点并发再探一次（不再逐个 sleep 1，省时且行为一致：
	   两次都失败才算真故障）。 */
	if (length(recheck)) {
		system('sleep 1');
		const second_batch = batch_probe_map(recheck, QUICK_PROBE_TIMEOUT_MS);
		for (let node in recheck)
			node_delay[node] = second_batch[node] ?? null;
	}

	/* 阶段 2：按组判定。故障 = 探测确认失败(null)，或延迟 ≥QUICK_MIN_BAD_DELAY 且 > 基线×QUICK_FACTOR。 */
	let bad_nodes = {};          /* 去重后的故障节点（按 node 名），用于系统性故障比例判定 */
	let checked_nodes = {};      /* 去重后的已探测节点 */
	for (let tag in group_now) {
		const now = group_now[tag];
		const delay = node_delay[now];
		const st = state.members?.[now] ?? null;
		checked_nodes[now] = true;
		const bad = quick_probe_bad(st, delay);
		if (bad) {
			const ranked = quick_group_rank(proxies, score_groups, tag, state, active, now_ts);
			let cands = [];
			for (let name in ranked)
				if (name !== now)
					push(cands, name);
			quick_candidates[tag] = cands;
			bad_nodes[now] = true;
			push(quick_failures, { tag: tag, node: now, ts: now_ts });
			log(sprintf('[quick] %s 当前节点 %s 异常（delay=%s base=%s），尝试排行候选：%s',
				tag, now, delay == null ? '失败' : sprintf('%d', delay),
				st && st.base != null ? sprintf('%d', int(st.base)) : '-',
				length(cands) ? join(' > ', cands) : '无'));
			need_full = true;
		}
	}

	/* 系统性故障判定（见 BACKOFF_SECS 注释）：统计本轮 quick 实际探测过的去重节点里
	   有多少判定为故障。若参与节点 ≥BACKOFF_MIN_NODES 且故障比例 ≥BACKOFF_FAIL_RATIO，
	   说明不是「某个节点偶发坏」，而是「整条出站链刚崩/正在恢复」（sing-box 被 OOM
	   杀掉重启、上游断网等）——此时逐个全量探测毫无意义，只会自激打满 CPU。改为：
	   进入退避窗、**不触发全量评分**，等出站自行恢复。已在上面写回的 state（ok=false）
	   保留即可，退避到期后正常评分会重探恢复。 */
	let _checked_n = 0, _bad_n = 0;
	for (let _k in checked_nodes) {
		_checked_n++;
		if (bad_nodes[_k]) _bad_n++;
	}
	if (_checked_n > 0) {
		const _ratio = _bad_n * 1.0 / _checked_n;
		/* 至少探测 2 个不同节点才谈「系统性故障」。只有 1 个组/1 个节点时，
		   唯一节点失败既可能是单节点故障，也不能据此推断整条出站链全崩：
		   自激风险远小于「当前节点坏了却等 10 分钟」的可用性代价。
		   单节点失败按普通故障处理，立即触发全量评分切换。 */
		const _enough = (_checked_n >= 2);
		/* 退避早解除：若当前正处于退避窗，而本轮 quick 检出比例已回落到判定阈值以下
		   （说明出站已恢复），立即清 backoff_until，把误退避代价从最长 10 分钟压到
		   约一轮（3 分钟），不必干等窗口到期。
		   ⚠️ 条件必须与下方「进入退避」的完整判据互斥：年轻内核放宽判据
		   （_young_hit，≥50%）不在 _massive0 里——不一起排除的话，刚重启的
		   设备会在同一轮里先「提前解除」又立刻「重新进入」，apply_quick_updates
		   先设后清，持久化结果与日志相反（评分子代理复核发现）。 */
		if ((state.backoff_until ?? 0) > now_ts) {
			const _age0 = core_age_secs();
			const _young0 = (_age0 >= 0 && _age0 < BACKOFF_YOUNG_CORE_SECS);
			const _all_down0 = (_enough && _bad_n == _checked_n);
			const _massive0 = (_enough && _checked_n >= BACKOFF_MIN_NODES && _ratio >= BACKOFF_FAIL_RATIO);
			const _young_hit0 = (_enough && _young0 && _ratio >= BACKOFF_YOUNG_RATIO);
			if (!_all_down0 && !_massive0 && !_young_hit0) {
				quick_backoff_clear = true;
				log(sprintf('[backoff] 检测到故障比例已回落（%d/%d = %d%%），出站已恢复，提前解除退避。',
					_bad_n, _checked_n, int(_ratio * 100)));
			}
		}
		const _all_down = (_enough && _bad_n == _checked_n); /* 全崩：至少 2 个节点 */
		const _massive = (_enough && _checked_n >= BACKOFF_MIN_NODES &&
			_ratio >= BACKOFF_FAIL_RATIO);                  /* 稳态大面积 */
		/* 刚重启（内核年龄 < 5 分钟）是 OOM 重启/订阅重连后的强先兆：放宽到 ≥50%
		   即触发，提前出手防自激。年龄取不到（-1）时按「非刚重启」处理，不放宽。 */
		const _age = core_age_secs();
		const _young = (_age >= 0 && _age < BACKOFF_YOUNG_CORE_SECS);
		const _young_hit = (_enough && _young && _ratio >= BACKOFF_YOUNG_RATIO);
		if (_bad_n > 0 && (_all_down || _massive || _young_hit)) {
			quick_backoff_until = now_ts + BACKOFF_SECS;
			log(sprintf('[backoff] 检出系统性故障（%d/%d 节点故障 = %d%%，原因=%s，内核年龄=%ds），进入 %d 秒退避、暂不触发全量评分（防自激）。',
				_bad_n, _checked_n, int(_ratio * 100),
				_all_down ? '全崩' : (_massive ? '大面积' : '刚重启放宽'),
				(_age >= 0 ? _age : -1), BACKOFF_SECS));
			/* 关键：不返回 need_full —— 阻断「全量评分」这次放大动作。 */
			return false;
		}
	}
	return need_full;
}

function apply_quick_updates() {
	if (length(quick_failures) == 0 && quick_backoff_until == 0 && !quick_backoff_clear)
		return;
	const state = load_state();
	if (type(state.members) !== 'object')
		state.members = {};
	if (type(state.quick_cd) !== 'object')
		state.quick_cd = {};
	/* 同一节点可能被多个评分组共用：quick_failures 里会有多条同节点记录。
	   节点状态（fail_cnt / rel_fail / ts）只累加一次，但每个受影响组的
	   冷却仍然要各自设置，否则共用节点在其它组会被下一轮 quick 反复探。 */
	let _seen = {};
	for (let rec in quick_failures) {
		if (!_seen[rec.node]) {
			const st = state.members[rec.node] ?? { ok_cnt: 0, fail_cnt: 0 };
			st.ok = false;
			st.delay = null;
			st.fail_cnt = (st.fail_cnt ?? 0) + 1;
			let rok = st.rel_ok ?? 0, rfail = st.rel_fail ?? 0;
			const rls = st.rel_ts ?? 0;
			if (rls > 0) {
				const w = math_pow(0.5, (rec.ts - rls) / HALF_LIFE);
				rok = rok * w;
				rfail = rfail * w;
			}
			st.rel_ok = rok;
			st.rel_fail = rfail + 1;
			st.rel_ts = rec.ts;
			st.ts = rec.ts;
			state.members[rec.node] = st;
			_seen[rec.node] = true;
		}
		state.quick_cd[rec.tag] = rec.ts + 300;
	}
	if (quick_backoff_until > 0)
		state.backoff_until = quick_backoff_until;
	if (quick_backoff_clear)
		state.backoff_until = 0;
	save_state(state);
}

function quick_apply_fallbacks() {
	let group_node = {};
	let probe_nodes = [];
	for (let rec in quick_failures) {
		group_node[rec.tag] = rec.node;
		for (let name in (quick_candidates[rec.tag] ?? []))
			if (!~index(probe_nodes, name))
				push(probe_nodes, name);
	}
	if (!length(group_node))
		return { switched: 0, unresolved: 0, summary: [] };

	const state = load_state();
	let node_delay = {};
	if (length(probe_nodes)) {
		const first_batch = batch_probe_map(probe_nodes, QUICK_PROBE_TIMEOUT_MS);
		let recheck = [];
		for (let node in probe_nodes) {
			let delay = first_batch[node] ?? null;
			node_delay[node] = delay;
			if (quick_probe_bad(state.members?.[node] ?? null, delay))
				push(recheck, node);
		}
		if (length(recheck)) {
			system('sleep 1');
			const second_batch = batch_probe_map(recheck, QUICK_PROBE_TIMEOUT_MS);
			for (let node in recheck)
				node_delay[node] = second_batch[node] ?? null;
		}
	}

	if (type(state.flap) !== 'object')
		state.flap = {};
	if (type(state.quick_cd) !== 'object')
		state.quick_cd = {};
	const now_ts = time();
	let switched = 0, unresolved = 0, summary = [];
	for (let tag in group_node) {
		const incumbent = group_node[tag];
		let target = '', target_delay = null;
		for (let name in (quick_candidates[tag] ?? [])) {
			if (name === incumbent)
				continue;
			const delay = node_delay[name];
			if (!quick_probe_bad(state.members?.[name] ?? null, delay)) {
				target = name;
				target_delay = delay;
				break;
			}
		}
		if (isEmpty(target)) {
			unresolved++;
			log(sprintf('[quick] %s 排行候选均异常，触发一次全量评分。', tag));
			continue;
		}
		const rc = api_put(sprintf('/proxies/%s', uri_escape(tag)), { name: target });
		if (rc != 0) {
			unresolved++;
			log(sprintf('[quick] %s 切换到排行候选 %s 失败（rc=%d），触发一次全量评分。', tag, target, rc));
			continue;
		}

		let tst = state.members[target] ?? {};
		tst.ok = true;
		tst.delay = target_delay;
		tst.ts = now_ts;
		tst.ok_cnt = (tst.ok_cnt ?? 0) + 1;
		state.members[target] = tst;

		let fg = state.flap[tag];
		if (type(fg) !== 'object')
			fg = { prev_incumbent: '', flap: 0, switches: 0 };
		if (type(fg.flap_events) !== 'array')
			fg.flap_events = [];
		fg.switches = (fg.switches ?? 0) + 1;
		if (fg.prev_incumbent === target) {
			fg.flap = (fg.flap ?? 0) + 1;
			push(fg.flap_events, now_ts);
		}
		fg.prev_incumbent = incumbent;
		fg.last_ts = now_ts;
		let events = [];
		for (let ts in fg.flap_events)
			if (ts >= now_ts - FLAP_WINDOW_SECS)
				push(events, ts);
		fg.flap_events = events;
		fg.flap_window = length(events);
		state.flap[tag] = fg;
		state.quick_cd[tag] = 0;
		switched++;
		push(summary, sprintf('%s: %s -> %s', tag, incumbent, target));
		log(sprintf('[quick-switch] %s: %s -> %s（排行候选，delay=%dms，switches=%d flap_window=%d）',
			tag, incumbent, target, target_delay, fg.switches, fg.flap_window));
		if (fg.flap_window >= 2)
			log(sprintf('[flap-warn] %s 近 %d 小时回切 %d 次（A→B→A 往返），切换阈值或权重可能需调整',
				tag, int(FLAP_WINDOW_SECS / 3600), fg.flap_window));
	}
	/* 连续「退避中且一组都没切走」轮数：到上限后放一次全量评分（调用方
	   依 stuck_rounds >= QUICK_BACKOFF_MAX_ROUNDS 决定），否则「当前节点
	   全坏 + 没有任何历史候选」的组会被退避永久钉死。一旦有任何组切成功
	   即清零（真恢复），真断网时才持续累计。 */
	if (unresolved > 0 && switched == 0) {
		state.backoff_stuck_rounds = (state.backoff_stuck_rounds ?? 0) + 1;
	} else if (switched > 0) {
		state.backoff_stuck_rounds = 0;
		/* 退避期间也可能走到这里：当前节点全指向同一家已死机场（如 LX），
		   但排行候选来自其它机场且实测可用。只要切成功至少一组，就证明
		   出站链本身是通的：解除退避，剩余没有候选的组交给全量评分去
		   探测（否则退避会一直挡住全量评分，剩余组永远卡在死节点上）。
		   若一组都没切成功，才维持退避，避免真断网时全量评分自激。 */
		if ((state.backoff_until ?? 0) > 0) {
			state.backoff_until = 0;
			if (unresolved == 0)
				log('[backoff] 排行候选已切换成功，提前解除系统性故障退避。');
			else
				log('[backoff] 已有排行候选切换成功，出站可用；解除退避，剩余组交给全量评分。');
		}
	}
	const stuck_rounds = state.backoff_stuck_rounds ?? 0;
	if (switched > 0 || unresolved > 0)
		save_state(state);
	return { switched: switched, unresolved: unresolved, summary: summary,
		stuck_rounds: stuck_rounds };
}

/* 参数解析：--quick 只做快速检测，发现异常才跑完整评分；--speed-only 只
   用已有基础样本重算速度分与排行，不探测；否则直接完整评分 */
let quick_mode = false, reuse_fresh = false, speed_only = false;
{
	/* ucode 用全局 ARGV 读命令行参数（ucode -S script.uc --quick） */
	for (let a in ARGV) {
		if (a == '--quick')
			quick_mode = true;
		else if (a == '--reuse-fresh')
			reuse_fresh = true;
		else if (a == '--speed-only')
			speed_only = true;
	}
}

let result;
if (quick_mode && !speed_only) {
	/* quick 在拿锁之前就探测，必须自己避让：全量评分或主动测速在跑时再叠加
	   探测，会在 1 vCPU 上把本该通过的节点挤过超时线，制造假故障。 */
	if (speed_test_running()) {
		log('[quick] 主动测速正在运行，本轮不探测。');
		return { result: true, skipped: true, changes: 0, summary: [] };
	}
	const _lst = access(LOCK_DIR) ? stat(LOCK_DIR) : null;
	if (_lst && (time() - _lst.mtime) < 600) {
		log('[quick] 全量评分正在运行，本轮不探测。');
		return { result: true, skipped: true, changes: 0, summary: [] };
	}
}
if (quick_mode && !speed_only) {
	const detected = quick_check();
	if (detected || quick_backoff_until > 0 || quick_backoff_clear) {
		if (!lock_acquire(QUICK_LOCK_WAIT)) {
			result = { result: false, error: 'already_running', changes: 0, summary: [] };
		} else {
			/* 等锁期间全量可能已经切走故障节点；锁到手后重新探一遍当前节点，
			   只按复测结果决定是否触发全量，避免陈旧 quick_failures 误切。 */
			const recheck = quick_check();
			if (recheck || quick_backoff_until > 0 || quick_backoff_clear) {
				apply_quick_updates();
				/* quick_check() 判定系统性故障时返回 false，但 quick_failures
				   已经填好；旧代码只在 recheck 为真时才试排行候选，于是
				   「全组当前节点都指向同一家已死机场」会一直退避，候选
				   （其它机场）永远得不到实测机会。这里改为只要本轮有故障
				   节点就先试候选：全部解决就解除退避；仍有未解决才维持
				   退避、不触发全量评分。 */
				const fallback = length(quick_failures)
					? quick_apply_fallbacks()
					: { switched: 0, unresolved: 0, summary: [] };
				if (fallback.unresolved > 0) {
					/* 退避连续 N 轮都解决不了（没有候选/候选全坏）时，放行一次
					   全量评分：只有全量才会实测第 4 名以后和从未采样的节点，
					   这是这类组唯一的逃生通道。真断网时全量的失败样本会重新
					   触发退避，防自激语义不变。 */
					const _stuck = fallback.stuck_rounds ?? 0;
					if (quick_backoff_until > 0 && fallback.switched == 0 &&
					    _stuck < QUICK_BACKOFF_MAX_ROUNDS) {
						log(sprintf('==== 即时切换仍有 %d 组未解决，维持系统性故障退避（连续 %d/%d 轮），不触发全量评分 ====',
							fallback.unresolved, _stuck, QUICK_BACKOFF_MAX_ROUNDS));
						lock_release();
						result = { result: true, backoff: true, changes: fallback.switched, summary: fallback.summary };
					} else {
						if (quick_backoff_until > 0 && fallback.switched == 0)
							log(sprintf('[backoff] 已连续 %d 轮无法切换，放行一次全量评分给未采样节点实测机会。', _stuck));
						else if (fallback.switched > 0)
							log(sprintf('==== 已切换 %d 组候选，触发全量评分处理剩余 %d 组 ====',
								fallback.switched, fallback.unresolved));
						result = run(true);
						log(sprintf('==== 即时评分（故障触发）完成：变更 %d 项 ====', length(result.summary ?? [])));
					}
				} else if (length(quick_failures)) {
					lock_release();
					result = { result: true, changes: fallback.switched, summary: fallback.summary };
					log(sprintf('==== 即时切换（排行候选）完成：切换 %d 组，未触发全量评分 ====', fallback.switched));
				} else {
					lock_release();
					result = { result: true, backoff: true, changes: 0, summary: [] };
				}
			} else {
				log('[quick] 等锁后复测当前节点已恢复，本轮不切换。');
				lock_release();
				result = { result: true, changes: 0, summary: [] };
			}
		}
	}
	else
		result = { result: true, changes: 0, summary: [] };
}
else {
	result = run(false, reuse_fresh, speed_only);
	if (!result.reused && !result.skipped)
		log(sprintf('==== %s完成：变更 %d 项 ====',
			speed_only ? '速度分重算' : '综合评分', length(result.summary ?? [])));
}
for (let line in result.summary ?? [])
	log(line);

return result;
