#!/usr/bin/ucode
/*
 * SPDX-License-Identifier: GPL-2.0-only
 *
 * 主动全量测速：对 score_state.json 里的叶子节点逐个跑
 * `sing-box tools fetch -o <tag>`，每节点 N 线程并发下载固定大小，
 * 用「总字节 / 墙钟时间」算聚合吞吐，写入 score_speed.json。
 *
 * 为什么不用生产内核：生产内核跑在 eBPF cgroup 分流模式，nobody 被排除；
 * 这里用 nobody 启动临时 sing-box 实例，复制生产配置的 outbounds，只做
 * 出站 fetch，不碰生产进程、不占监听端口，也不会被 eBPF 劫持。
 *
 * 触发：cron（score_speed_schedule：interval / daily / weekly）或 UI
 * 「立即全量测速」（--manual）。cron 只在调度非 off 时登记，所以这里的
 * enabled 只作为二次保险（手动触发始终放行）。
 * 退出码：0 成功（含部分节点失败），1 前置条件不满足/锁占用。
 */
'use strict';

import { readfile, writefile, access, stat, unlink } from 'fs';
import { cursor } from 'uci';
import { shellQuote, HP_DIR, RUN_DIR } from 'homeproxy';

const CONFIG_FILE = RUN_DIR + '/sing-box-c.json';
const STATE_FILE = HP_DIR + '/score_state.json';
const OUT_FILE = HP_DIR + '/score_speed.json';
const LOCK_DIR = RUN_DIR + '/score_speedtest.lock';
const SCORE_LOCK = RUN_DIR + '/score_nodes.lock';
const PROGRESS_FILE = RUN_DIR + '/score_speed_progress.json';
const LOG_FILE = RUN_DIR + '/homeproxy.log';
const TMP_DIR = '/tmp/hp-speedtest';
const MIN_BYTES = 64 * 1024;

function log(msg) {
	system(sprintf('printf "%%s %%s\n" "$(date +%%Y-%%m-%%dT%%H:%%M:%%S)" %s >> %s 2>/dev/null',
		shellQuote('[SPEED] ' + msg), shellQuote(LOG_FILE)));
}

function lock_acquire() {
	if (access(LOCK_DIR)) {
		const st = stat(LOCK_DIR);
		if (st && (time() - st.mtime) < 7200) {
			log('已有主动测速任务在跑，本轮跳过。');
			return false;
		}
		log('发现陈旧测速锁（超过 2 小时），清理。');
		system('rm -rf ' + shellQuote(LOCK_DIR));
	}
	if (system('mkdir ' + shellQuote(LOCK_DIR) + ' 2>/dev/null') != 0) {
		log('测速锁已被其他任务获取，本轮跳过。');
		return false;
	}
	return true;
}

function lock_release() {
	system('rm -rf ' + shellQuote(LOCK_DIR));
}

function int_or(v, def) {
	const n = int(v ?? '');
	return n > 0 ? n : def;
}

function read_settings() {
	const uci = cursor();
	uci.load('homeproxy');
	const g = (k, d) => {
		const v = trim(uci.get('homeproxy', 'config', k) ?? '');
		return length(v) ? v : d;
	};
	/* 默认值按「200 节点也要跑得动」定（2026-12-07 用户定稿）：
	   2 MB × 200 节点 ≈ 400 MB/轮；单线程、5 秒超时，最坏 200×5s ≈ 17 分钟。
	   单线程拿满 2 MB，握手/慢启动的固定开销占比最低，排序最稳。 */
	let threads = int_or(g('score_speed_threads', '1'), 1);
	if (threads < 1) threads = 1;
	if (threads > 8) threads = 8;
	let size_mb = int_or(g('score_speed_size', '2'), 2);
	if (size_mb < 1) size_mb = 1;
	if (size_mb > 100) size_mb = 100;
	let timeout = int_or(g('score_speed_timeout', '5'), 5);
	if (timeout < 5) timeout = 5;
	if (timeout > 60) timeout = 60;
	/* 单线程至少 256KB，避免 1MB/8 线程时握手时间压过传输时间。 */
	const max_threads = max(1, int(size_mb * 1024 * 1024 / (256 * 1024)));
	if (threads > max_threads) threads = max_threads;
	let url = g('score_speed_url', 'https://speed.cloudflare.com/__down');
	if (!match(url, /^https?:\/\/[^ ]+$/))
		url = 'https://speed.cloudflare.com/__down';
	/* 调度非 off 才允许 cron 跑。老配置没有 score_speed_schedule，
	   按 enable + interval 兼容判断，行为与改造前一致。 */
	let sched = g('score_speed_schedule', '');
	if (sched !== 'off' && sched !== 'interval' && sched !== 'daily' && sched !== 'weekly') {
		const legacy_on = g('score_speed_enable', '0') === '1';
		const legacy_int = int(g('score_speed_interval', '0') ?? '');
		sched = (legacy_on && legacy_int > 0) ? 'interval' : 'off';
	}
	return {
		enabled: sched !== 'off',
		schedule: sched,
		threads: threads,
		size_mb: size_mb,
		timeout: timeout,
		url: url
	};
}

function load_candidates() {
	let st = null;
	try { st = json(readfile(STATE_FILE) || ''); } catch (e) { return []; }
	if (type(st) !== 'object' || type(st.members) !== 'object')
		return [];

	let known = {};
	try {
		const cfg = json(readfile(CONFIG_FILE) || '');
		if (type(cfg) === 'object' && type(cfg.outbounds) === 'array')
			for (let ob in cfg.outbounds)
				if (type(ob) === 'object' && type(ob.tag) === 'string' && length(ob.tag))
					known[ob.tag] = true;
	} catch (e) { return []; }

	let out = [];
	for (let tag in st.members)
		if (known[tag] === true)
			push(out, tag);
	sort(out, (a, b) => (a < b ? -1 : (a > b ? 1 : 0)));
	return out;
}

function make_fetch_config() {
	const cfg = json(readfile(CONFIG_FILE) || '');
	if (type(cfg) !== 'object' || type(cfg.outbounds) !== 'array')
		return null;
	/* tools fetch 只读 outbounds；不带 inbounds/route/dns，避免抢端口。 */
	return { log: { disabled: true }, outbounds: cfg.outbounds };
}

function write_run_script(tags, workers, timeout, per_bytes) {
	let L = [];
	push(L, '#!/bin/sh');
	push(L, 'cd ' + shellQuote(TMP_DIR) + ' || exit 1');
	push(L, 'NC=' + length(tags));
	push(L, 'THREADS=' + workers);
	push(L, 'T=' + timeout);
	push(L, 'PER=' + per_bytes);
	push(L, 'URL=' + shellQuote(read_settings().url));
	push(L, 'case "$URL" in');
	push(L, '  *"bytes="*) FU="$URL" ;;');
	push(L, '  *\\?*) FU="$URL&bytes=$PER" ;;');
	push(L, '  *) FU="$URL?bytes=$PER" ;;');
	push(L, 'esac');
	push(L, 'set -- ' + join(' ', map(tags, (t) => shellQuote(t))));
	push(L, 'i=0');
	push(L, 'for TAG do');
	push(L, '  printf "%s %s\\n" "$i" "$NC" > progress.txt');
	push(L, '  start=$(cut -d" " -f1 /proc/uptime)');
	push(L, '  j=0; pids=""');
	push(L, '  while [ $j -lt $THREADS ]; do');
	push(L, '    /usr/bin/sing-box tools fetch -c config.json -o "$TAG" "$FU" > "out.$i.$j" 2>>"err.$i.log" &');
	push(L, '    pids="$pids $!"');
	push(L, '    j=$((j+1))');
	push(L, '  done');
	push(L, '  ( sleep $T; for p in $pids; do kill $p 2>/dev/null; done; sleep 2; for p in $pids; do kill -9 $p 2>/dev/null; done ) & w=$!');
	push(L, '  for p in $pids; do wait $p 2>/dev/null; done');
	push(L, '  kill $w 2>/dev/null; wait $w 2>/dev/null');
	push(L, '  end=$(cut -d" " -f1 /proc/uptime)');
	push(L, '  elapsed=$(awk -v a="$start" -v b="$end" "BEGIN{printf \\"%.3f\\", b-a}")');
	push(L, '  bytes=$(wc -c out.$i.* 2>/dev/null | tail -1 | awk "{print \\$1}")');
	push(L, '  [ -n "$bytes" ] || bytes=0');
	push(L, '  nok=0');
	push(L, '  for f in out.$i.*; do [ -s "$f" ] && nok=$((nok+1)); done');
	push(L, '  echo "$i	$bytes	$elapsed	$nok	$THREADS" >> results.tsv');
	push(L, '  i=$((i+1))');
	push(L, 'done');
	push(L, 'printf "%s %s\\n" "$NC" "$NC" > progress.txt');
	return join('\n', L) + '\n';
}

function run() {
	const manual = ~index(ARGV, '--manual');
	const settings = read_settings();
	if (!settings.enabled && !manual) {
		log('主动测速未启用，跳过。');
		return 0;
	}
	if (!lock_acquire())
		return 1;

	/* 与全量评分互斥：评分也在跑时先等它收尾，避免两边同时抢带宽/CPU。
	   最多等 3 分钟；等不到就本轮跳过，不能把生产网络压满。 */
	let waited = 0;
	while (access(SCORE_LOCK) && waited < 180) {
		system('sleep 5');
		waited += 5;
	}
	if (access(SCORE_LOCK)) {
		log('全量评分仍在运行，测速本轮跳过。');
		lock_release();
		return 1;
	}

	let tags = load_candidates();
	let limit = 0;
	const ai = index(ARGV, '--limit');
	if (ai >= 0 && ARGV[ai + 1] != null)
		limit = int(ARGV[ai + 1]) || 0;
	if (limit > 0 && length(tags) > limit)
		tags = slice(tags, 0, limit);
	if (!length(tags)) {
		log('没有可测速的评分节点（先跑一次全量评分，或检查内核配置）。');
		lock_release();
		return 1;
	}

	const fetch_cfg = make_fetch_config();
	if (fetch_cfg == null) {
		log('缺少可用的内核配置 ' + CONFIG_FILE + '，测速取消。');
		lock_release();
		return 1;
	}

	system('rm -rf ' + shellQuote(TMP_DIR));
	if (system('mkdir -m 700 ' + shellQuote(TMP_DIR)) != 0) {
		log('创建测速临时目录失败。');
		lock_release();
		return 1;
	}
	writefile(TMP_DIR + '/config.json', sprintf('%J\n', fetch_cfg));
	const per = int(settings.size_mb * 1024 * 1024 / settings.threads);
	writefile(TMP_DIR + '/run.sh', write_run_script(tags, settings.threads, settings.timeout, per));
	/* 临时配置包含节点密码/UUID：只给 nobody 读，跑完删除。 */
	system('chown -R nobody:nogroup ' + shellQuote(TMP_DIR) + ' 2>/dev/null');
	system('chmod 700 ' + shellQuote(TMP_DIR));
	system('chmod 600 ' + shellQuote(TMP_DIR + '/config.json'));

	const started = time();
	log(sprintf('主动测速开始：%d 个节点，每节点 %d 线程 × %d KB，超时 %ds。',
		length(tags), settings.threads, int(per / 1024), settings.timeout));
	writefile(PROGRESS_FILE, sprintf('0 %d\n', length(tags)));

	const rc = system(sprintf("su -s /bin/sh -c %s nobody",
		shellQuote('cd ' + TMP_DIR + ' && sh run.sh')));
	const finished = time();

	let result = {};
	const raw = readfile(TMP_DIR + '/results.tsv') || '';
	for (let line in split(raw, '\n')) {
		line = trim(line);
		if (!length(line))
			continue;
		const f = split(line, '\t');
		if (length(f) < 5)
			continue;
		const idx = int(f[0]);
		if (idx < 0 || idx >= length(tags))
			continue;
		const bytes = int(f[1]) || 0;
		const elapsed = +f[2] || 0;
		const nok = int(f[3]) || 0;
		const threads = int(f[4]) || settings.threads;
		let ok = false, err = null, speed = 0;
		if (bytes < MIN_BYTES) {
			err = 'insufficient-data';
		} else if (elapsed <= 0) {
			err = 'bad-timing';
		} else {
			ok = true;
			speed = bytes / elapsed;
		}
		result[tags[idx]] = {
			ok: ok, speed: int(speed), bytes: bytes,
			elapsed: elapsed, threads_ok: nok, threads: threads,
			error: err
		};
	}

	let total = length(tags), ok_n = 0;
	for (let tag, m in result)
		if (m.ok) ok_n++;
	const payload = {
		updated: time(),
		started: started,
		duration: finished - started,
		config: {
			threads: settings.threads,
			size_mb: settings.size_mb,
			timeout: settings.timeout,
			url: settings.url
		},
		total: total,
		ok: ok_n,
		members: result
	};
	const tmp = OUT_FILE + '.tmp';
	writefile(tmp, sprintf('%J\n', payload));
	system('chmod 600 ' + shellQuote(tmp));
	system('mv -f ' + shellQuote(tmp) + ' ' + shellQuote(OUT_FILE));
	system('rm -rf ' + shellQuote(TMP_DIR));
	writefile(PROGRESS_FILE, sprintf('%d %d\n', total, total));

	log(sprintf('主动测速完成：%d/%d 个节点有有效样本，耗时 %ds。',
		ok_n, total, finished - started));
	if (ok_n < total)
		log(sprintf('主动测速失败/无数据 %d 个节点（403/429/超时按无样本处理，不记 0 分）。',
			total - ok_n));

	lock_release();
	return 0;
}

const rc = run();
if (rc != 0)
	exit(rc);
