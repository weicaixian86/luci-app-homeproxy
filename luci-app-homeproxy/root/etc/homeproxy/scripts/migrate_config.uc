#!/usr/bin/ucode
/*
 * SPDX-License-Identifier: GPL-2.0-only
 *
 * Copyright (C) 2025 ImmortalWrt.org
 */

'use strict';

import { popen } from 'fs';
import { cursor } from 'uci';
import { isEmpty, parseURL } from 'homeproxy';

const uci = cursor();

const uciconfig = 'homeproxy';
uci.load(uciconfig);

function random_secret() {
	const fd = popen('tr -dc "A-Za-z0-9" < /dev/urandom 2>/dev/null | head -c 16');
	let random = '';
	if (fd) {
		random = trim(fd.read('all') || '');
		fd.close();
	}

	if (isEmpty(random)) {
		const fallback = popen('awk \'BEGIN{srand(); printf "%06d", int(rand() * 1000000)}\'');
		if (fallback) {
			random = trim(fallback.read('all') || '');
			fallback.close();
		}
	}

	return random;
}

const uciinfra = 'infra',
      ucimigration = 'migration',
      ucimain = 'config',
      ucinode = 'node',
      ucidns = 'dns',
      ucidnsserver = 'dns_server',
      ucidnsrule = 'dns_rule',
      ucirouting = 'routing',
      uciroutingnode = 'routing_node',
      uciroutingrule = 'routing_rule',
      uciruleset = 'ruleset',
      uciclashapi = 'clash_api',
      ucintp = 'ntp',
      ucicache = 'cache',
      uciserver = 'server';

function is_update_cron(value) {
	let matched = match(value || '', /^(\d{1,2})\s+(\d{1,2})\s+\*\s+\*\s+([0-7*])$/);
	return !isEmpty(matched) && int(matched[1]) <= 59 && int(matched[2]) <= 23;
}

/* chinadns-ng has been removed */
if (uci.get(uciconfig, uciinfra, 'china_dns_port'))
	uci.delete(uciconfig, uciinfra, 'china_dns_port');

/* chinadns server now only accepts single server */
const china_dns_server = uci.get(uciconfig, ucimain, 'china_dns_server');
if (type(china_dns_server) === 'array') {
	uci.set(uciconfig, ucimain, 'china_dns_server', china_dns_server[0]);
} else {
	if (match(china_dns_server, /,/))
		uci.set(uciconfig, ucimain, 'china_dns_server', split(china_dns_server, ',')[0]);
}

/* github_token option has been moved to config section */
const github_token = uci.get(uciconfig, uciinfra, 'github_token');
if (github_token) {
	uci.set(uciconfig, ucimain, 'github_token', github_token);
	uci.delete(uciconfig, uciinfra, 'github_token')
}

/* ntp_server was introduced */
if (!uci.get(uciconfig, uciinfra, 'ntp_server'))
	uci.set(uciconfig, uciinfra, 'ntp_server', 'nil');

/* tun_gso was deprecated in sb 1.11 */
if (!isEmpty(uci.get(uciconfig, uciinfra, 'tun_gso')))
	uci.delete(uciconfig, uciinfra, 'tun_gso');

/* endpoint_independent_nat was removed in sing-box 1.13 */
if (!isEmpty(uci.get(uciconfig, ucirouting, 'endpoint_independent_nat')))
	uci.delete(uciconfig, ucirouting, 'endpoint_independent_nat');

/* dns_strategy is no longer read; DNS strategy comes from default_strategy */
if (!isEmpty(uci.get(uciconfig, ucidns, 'dns_strategy')))
	uci.delete(uciconfig, ucidns, 'dns_strategy');

/* direct outbound proxy_protocol was removed in sing-box 1.13 */
uci.foreach(uciconfig, ucinode, (cfg) => {
	if (cfg.type === 'direct' && !isEmpty(cfg.proxy_protocol))
		uci.delete(uciconfig, cfg['.name'], 'proxy_protocol');
});

/* Dashboard archive URLs. Direct GitHub measured fastest on the target router
   (2026-10-19, 15 s window: ~89 KB/s vs ~22 KB/s gh-proxy.com and ~12 KB/s
   ghproxy.net) but it is also the least reliable — usually unreachable, and a
   half-open connection stalls until it times out, so the panel never gets
   installed. Reliability outweighs peak throughput, so gh-proxy.com is the
   default and every previously shipped default is migrated to it. */
const panel_zip = 'https://github.com/Zephyruso/zashboard/releases/latest/download/dist.zip';
const panel_zip_fonts = 'https://github.com/Zephyruso/zashboard/releases/latest/download/dist-cdn-fonts.zip';
const default_panel_url = 'https://gh-proxy.com/' + panel_zip;
const legacy_panel_urls = [
	panel_zip,
	panel_zip_fonts,
	'https://gh-proxy.com/' + panel_zip,
	'https://gh-proxy.com/' + panel_zip_fonts,
	'https://ghproxy.net/' + panel_zip,
	'https://ghproxy.net/' + panel_zip_fonts
];

/* clash api panel options were introduced */
if (!uci.get(uciconfig, uciclashapi))
	uci.set(uciconfig, uciclashapi, uciconfig);

if (isEmpty(uci.get(uciconfig, uciclashapi, 'external_ui')))
	uci.set(uciconfig, uciclashapi, 'external_ui', '/etc/homeproxy/run/ui');

const panel_url = uci.get(uciconfig, uciclashapi, 'external_ui_download_url');
let panel_url_is_legacy = false;
for (let legacy_url in legacy_panel_urls)
	if (legacy_panel_urls[legacy_url] === panel_url)
		panel_url_is_legacy = true;
if (isEmpty(panel_url) || panel_url_is_legacy)
	uci.set(uciconfig, uciclashapi, 'external_ui_download_url', default_panel_url);

if (isEmpty(uci.get(uciconfig, uciclashapi, 'external_ui_download_detour')))
	uci.set(uciconfig, uciclashapi, 'external_ui_download_detour', 'direct-out');

if (isEmpty(uci.get(uciconfig, uciclashapi, 'external_controller')))
	uci.set(uciconfig, uciclashapi, 'external_controller', '0.0.0.0:9095');

if (isEmpty(uci.get(uciconfig, uciclashapi, 'secret')) || uci.get(uciconfig, uciclashapi, 'secret') === 'homeproxy') {
	let random = random_secret();
	if (!isEmpty(random))
		uci.set(uciconfig, uciclashapi, 'secret', random);
}

if (isEmpty(uci.get(uciconfig, uciclashapi, 'default_mode')))
	uci.set(uciconfig, uciclashapi, 'default_mode', 'rule');

/* ntp options were moved into a dedicated section */
if (!uci.get(uciconfig, ucintp))
	uci.set(uciconfig, ucintp, uciconfig);

const legacy_ntp_server = uci.get(uciconfig, uciinfra, 'ntp_server');
if (isEmpty(uci.get(uciconfig, ucintp, 'enabled')))
	uci.set(uciconfig, ucintp, 'enabled', '1');

if (isEmpty(uci.get(uciconfig, ucintp, 'server')))
	uci.set(uciconfig, ucintp, 'server', !isEmpty(legacy_ntp_server) ? legacy_ntp_server : 'ntp.aliyun.com');

if (isEmpty(uci.get(uciconfig, ucintp, 'server_port')))
	uci.set(uciconfig, ucintp, 'server_port', '123');

if (isEmpty(uci.get(uciconfig, ucintp, 'interval')))
	uci.set(uciconfig, ucintp, 'interval', '30m');

/* cache file options were moved into a dedicated section */
if (!uci.get(uciconfig, ucicache))
	uci.set(uciconfig, ucicache, uciconfig);

if (isEmpty(uci.get(uciconfig, ucicache, 'enabled')))
	uci.set(uciconfig, ucicache, 'enabled', '1');

const old_cache_path = '/var/run/homeproxy/cache.db';
const default_cache_path = '/etc/homeproxy/cache.db';
const cache_path = uci.get(uciconfig, ucicache, 'path');
if (isEmpty(cache_path) || cache_path === old_cache_path)
	uci.set(uciconfig, ucicache, 'path', default_cache_path);

if (!isEmpty(uci.get(uciconfig, ucicache, 'store_fakeip')))
	uci.delete(uciconfig, ucicache, 'store_fakeip');

/* cache_file.store_rdrc was renamed to store_dns in sing-box 1.14 */
if (isEmpty(uci.get(uciconfig, ucicache, 'store_dns'))) {
	let legacy = uci.get(uciconfig, ucicache, 'store_rdrc');
	if (isEmpty(legacy))
		legacy = uci.get(uciconfig, ucidns, 'cache_file_store_rdrc');
	uci.set(uciconfig, ucicache, 'store_dns', isEmpty(legacy) ? '1' : legacy);
}

if (!isEmpty(uci.get(uciconfig, ucicache, 'store_rdrc')))
	uci.delete(uciconfig, ucicache, 'store_rdrc');

if (!isEmpty(uci.get(uciconfig, ucicache, 'rdrc_timeout')))
	uci.delete(uciconfig, ucicache, 'rdrc_timeout');

if (!isEmpty(uci.get(uciconfig, ucidns, 'cache_file_store_rdrc')))
	uci.delete(uciconfig, ucidns, 'cache_file_store_rdrc');

if (!isEmpty(uci.get(uciconfig, ucidns, 'cache_file_rdrc_timeout')))
	uci.delete(uciconfig, ucidns, 'cache_file_rdrc_timeout');

/* independent_cache was removed in sing-box 1.14 */
if (!isEmpty(uci.get(uciconfig, ucidns, 'independent_cache')))
	uci.delete(uciconfig, ucidns, 'independent_cache');

/* create migration section */
if (!uci.get(uciconfig, ucimigration))
	uci.set(uciconfig, ucimigration, uciconfig);

/* delete old crontab command */
const migration_crontab = uci.get(uciconfig, ucimigration, 'crontab');
if (!migration_crontab) {
	system('sed -i "/update_crond.sh/d" "/etc/crontabs/root" 2>"/dev/null"');
	uci.set(uciconfig, ucimigration, 'crontab', '1');
}

/* log_level was introduced.
   默认 warn（原为 info）：info 会记录每条连接，日志写在 tmpfs 上、按天可积累
   数百 KB 到数十 MB 的 RAM 占用。

   ⚠️ 这里有**两个**不同的分支，别合并：
   1. isEmpty → 段里根本没写过这个选项（手工删过、或从更早的版本升上来）。
      直接写默认值 warn。
   2. log_level_seeded 标记不存在 → 段里那个 info 是**旧默认**，不是用户选的。
      一次性改写为 warn 并打标记，之后永不再动。
   为什么需要第 2 条：旧版默认值就是 info，而 uci 里 info 是「合法值」，
   isEmpty 判定不成立 —— 于是从 0.3.6 及更早升上来的设备（以及首装时被
   uci-defaults 拷入模板的设备）会永远停在 info，改了模板和生成器都不生效
   （2026-10-31 用户反馈「默认已改警告，页面仍显示信息」）。
   留痕字段是必须的：没有它就无法区分「旧默认」和「用户自己选的 info」，
   每次升级都会把用户的选择改回去。标记之后用户再选 info 也不会被覆盖。 */
const log_level_seeded = uci.get(uciconfig, ucimigration, 'log_level_seeded');

if (isEmpty(uci.get(uciconfig, ucimain, 'log_level')))
	uci.set(uciconfig, ucimain, 'log_level', 'warn');

if (isEmpty(uci.get(uciconfig, uciserver, 'log_level')))
	uci.set(uciconfig, uciserver, 'log_level', 'warn');

if (!log_level_seeded) {
	if (uci.get(uciconfig, ucimain, 'log_level') === 'info')
		uci.set(uciconfig, ucimain, 'log_level', 'warn');

	if (uci.get(uciconfig, uciserver, 'log_level') === 'info')
		uci.set(uciconfig, uciserver, 'log_level', 'warn');

	uci.set(uciconfig, ucimigration, 'log_level_seeded', '1');
}

if (!isEmpty(uci.get(uciconfig, 'subscription', 'auto_update_time')) &&
    !is_update_cron(uci.get(uciconfig, 'subscription', 'auto_update_time')))
	uci.set(uciconfig, 'subscription', 'auto_update_time', '0 0 * * *');

/* empty value defaults to all ports now */
if (uci.get(uciconfig, ucimain, 'routing_port') === 'all')
	uci.delete(uciconfig, ucimain, 'routing_port');

/* experimental section was removed */
if (uci.get(uciconfig, 'experimental'))
	uci.delete(uciconfig, 'experimental');

/* block-dns was removed from built-in dns servers */
const default_dns_server = uci.get(uciconfig, ucidns, 'default_server');
if (default_dns_server === 'block-dns') {
	/* append a rule at last to block all DNS queries */
	uci.set(uciconfig, '_migration_dns_final_block', ucidnsrule);
	uci.set(uciconfig, '_migration_dns_final_block', 'label', 'migration_final_block_dns');
	uci.set(uciconfig, '_migration_dns_final_block', 'enabled', '1');
	uci.set(uciconfig, '_migration_dns_final_block', 'mode', 'default');
	uci.set(uciconfig, '_migration_dns_final_block', 'action', 'reject');
	uci.set(uciconfig, ucidns, 'default_server', 'default-dns');
}

const dns_server_migration = {};
/* DNS servers options */
uci.foreach(uciconfig, ucidnsserver, (cfg) => {
	/* legacy format was deprecated in sb 1.12 */
	if (cfg.address) {
		const addr = parseURL((!match(cfg.address, /:\/\//) ? 'udp://' : '') + (validation('ip6addr', cfg.address) ? `[${cfg.address}]` : cfg.address));
		/* RCode was moved into DNS rules */
		if (addr.protocol === 'rcode') {
			dns_server_migration[cfg['.name']] = { action: 'predefined' };
			switch (addr.hostname) {
			case 'success':
				dns_server_migration[cfg['.name']].rcode = 'NOERROR';
				break;
			case 'format_error':
				dns_server_migration[cfg['.name']].rcode = 'FORMERR';
				break;
			case 'server_failure':
				dns_server_migration[cfg['.name']].rcode = 'SERVFAIL';
				break;
			case 'name_error':
				dns_server_migration[cfg['.name']].rcode = 'NXDOMAIN';
				break;
			case 'not_implemented':
				dns_server_migration[cfg['.name']].rcode = 'NOTIMP';
				break;
			case 'refused':
			default:
				dns_server_migration[cfg['.name']].rcode = 'REFUSED';
				break;
			}

			uci.delete(uciconfig, cfg['.name']);
			return;
		}
		uci.set(uciconfig, cfg['.name'], 'type', addr.protocol);
		uci.set(uciconfig, cfg['.name'], 'server', addr.hostname);
		uci.set(uciconfig, cfg['.name'], 'server_port', addr.port);
		uci.set(uciconfig, cfg['.name'], 'path', (addr.pathname !== '/') ? addr.pathname : null);
		uci.delete(uciconfig, cfg['.name'], 'address');
	}

	/* 「默认」在旧配置里是空串或缺项：空串不能写回 default_strategy，
	   否则会被当成显式设置；缺项与空串都要保证该项不存在。 */
	if (cfg['.name'] === default_dns_server) {
		if (cfg.strategy)
			uci.set(uciconfig, ucidns, 'default_strategy', cfg.strategy);
		else
			uci.delete(uciconfig, ucidns, 'default_strategy');
	}

	if (cfg.strategy)
		dns_server_migration[cfg['.name']] = { strategy: cfg.strategy };

	/* 旧 dns_server.strategy 字段已废弃，空值也一并清掉。 */
	uci.delete(uciconfig, cfg['.name'], 'strategy');

	if (cfg.client_subnet) {
		if (cfg['.name'] === default_dns_server)
			uci.set(uciconfig, ucidns, 'client_subnet', cfg.client_subnet);

		if (isEmpty(dns_server_migration[cfg['.name']]))
			dns_server_migration[cfg['.name']] = {};
		dns_server_migration[cfg['.name']].client_subnet = cfg.client_subnet;
		uci.delete(uciconfig, cfg['.name'], 'client_subnet');
	}
});

/* DNS rules options */
uci.foreach(uciconfig, ucidnsrule, (cfg) => {
	/* outbound was removed in sb 1.12 */
	if (cfg.outbound) {
		uci.delete(uciconfig, cfg['.name']);
		if (!cfg.enabled)
			return;

		map(cfg.outbound, (outbound) => {
			switch (outbound) {
			case 'direct-out':
			case 'block-out':
				break;
			case 'any-out':
				uci.set(uciconfig, ucirouting, 'default_outbound_dns', cfg.server);
				break;
			default:
				uci.set(uciconfig, cfg.outbound, 'domain_resolver', cfg.server);
				break;
			}
		});

		return;
	}

	/* rule_set_ipcidr_match_source was renamed in sb 1.10 */
	if (cfg.rule_set_ipcidr_match_source === '1')
		uci.rename(uciconfig, cfg['.name'], 'rule_set_ipcidr_match_source', 'rule_set_ip_cidr_match_source');

	/* block-dns was moved into action in sb 1.11 */
	if (cfg.server === 'block-dns') {
		uci.set(uciconfig, cfg['.name'], 'action', 'reject');
		uci.delete(uciconfig, cfg['.name'], 'server');
	} else if (!cfg.action) {
		/* add missing 'action' field */
		uci.set(uciconfig, cfg['.name'], 'action', 'route');
	}

	/* strategy and client_subnet were moved into dns rules */
	if (dns_server_migration[cfg.server]) {
		if (dns_server_migration[cfg.server].strategy)
			uci.set(uciconfig, cfg['.name'], 'strategy', dns_server_migration[cfg.server].strategy);

		if (dns_server_migration[cfg.server].client_subnet)
			uci.set(uciconfig, cfg['.name'], 'client_subnet', dns_server_migration[cfg.server].client_subnet);

		if (dns_server_migration[cfg.server].rcode) {
			uci.set(uciconfig, cfg['.name'], 'action', 'predefined');
			uci.set(uciconfig, cfg['.name'], 'rcode', dns_server_migration[cfg.server].rcode);
			uci.delete(uciconfig, cfg['.name'], 'server');
		}
	}
});

/* nodes options */
uci.foreach(uciconfig, ucinode, (cfg) => {
	/* tls_ech_tls_disable_drs is useless and deprecated in sb 1.12 */
	if (!isEmpty(cfg.tls_ech_tls_disable_drs))
		uci.delete(uciconfig, cfg['.name'], 'tls_ech_tls_disable_drs');

	/* tls_ech_enable_pqss is useless and deprecated in sb 1.12 */
	if (!isEmpty(cfg.tls_ech_enable_pqss))
		uci.delete(uciconfig, cfg['.name'], 'tls_ech_enable_pqss');

	/* wireguard_gso was deprecated in sb 1.11 */
	if (!isEmpty(cfg.wireguard_gso))
		uci.delete(uciconfig, cfg['.name'], 'wireguard_gso');
});

/* routing rules options */
uci.foreach(uciconfig, uciroutingrule, (cfg) => {
	/* rule_set_ipcidr_match_source was renamed in sb 1.10 */
	if (cfg.rule_set_ipcidr_match_source === '1')
		uci.rename(uciconfig, cfg['.name'], 'rule_set_ipcidr_match_source', 'rule_set_ip_cidr_match_source');

	/* block-out was moved into action in sb 1.11 */
	if (cfg.outbound === 'block-out') {
		uci.set(uciconfig, cfg['.name'], 'action', 'reject');
		uci.delete(uciconfig, cfg['.name'], 'outbound');
	} else if (!cfg.action) {
		/* add missing 'action' field */
		uci.set(uciconfig, cfg['.name'], 'action', 'route');
	}
});

/* routing node options */
uci.foreach(uciconfig, uciroutingnode, (cfg) => {
	if (cfg.node === 'urltest' && !isEmpty(cfg.urltest_nodes)) {
		let custom_nodes = [],
		    subscription_nodes = [];

		for (let node in (type(cfg.urltest_nodes) === 'array' ? cfg.urltest_nodes : [ cfg.urltest_nodes ])) {
			let node_cfg = uci.get_all(uciconfig, node);
			if (isEmpty(node_cfg))
				continue;

			if (!isEmpty(node_cfg.grouphash))
				push(subscription_nodes, node);
			else
				push(custom_nodes, node);
		}

		if (isEmpty(cfg.selected_nodes) && !isEmpty(custom_nodes))
			uci.set(uciconfig, cfg['.name'], 'selected_nodes', custom_nodes);

		if (isEmpty(cfg.subscription_nodes) && !isEmpty(subscription_nodes))
			uci.set(uciconfig, cfg['.name'], 'subscription_nodes', subscription_nodes);

		uci.delete(uciconfig, cfg['.name'], 'urltest_nodes');
	}
});

/* rule set options */
uci.foreach(uciconfig, uciruleset, (cfg) => {
	if (isEmpty(cfg.tag))
		uci.set(uciconfig, cfg['.name'], 'tag', 'cfg-' + cfg['.name'] + '-rule');

	if (cfg.type === 'remote') {
		if (isEmpty(cfg.auto_update))
			uci.set(uciconfig, cfg['.name'], 'auto_update', '1');

		if (!is_update_cron(cfg.update_interval))
			uci.set(uciconfig, cfg['.name'], 'update_interval', '0 0 * * *');
	}
});

/* server options */
/* auto_firewall was moved into server options */
const auto_firewall = uci.get(uciconfig, uciserver, 'auto_firewall');
if (!isEmpty(auto_firewall))
	uci.delete(uciconfig, uciserver, 'auto_firewall');

uci.foreach(uciconfig, uciserver, (cfg) => {
	if (!isEmpty(cfg.hysteria_revc_window_client) && isEmpty(cfg.hysteria_recv_window_client)) {
		uci.set(uciconfig, cfg['.name'], 'hysteria_recv_window_client', cfg.hysteria_revc_window_client);
	}

	if (!isEmpty(cfg.hysteria_revc_window_client))
		uci.delete(uciconfig, cfg['.name'], 'hysteria_revc_window_client');

	/* auto_firewall was moved into server options */
	if (auto_firewall === '1')
		uci.set(uciconfig, cfg['.name'], 'firewall' , '1');

	/* sniff_override was deprecated in sb 1.11 */
	if (!isEmpty(cfg.sniff_override))
		uci.delete(uciconfig, cfg['.name'], 'sniff_override');

	/* domain_strategy is now pointless without sniff override */
	if (!isEmpty(cfg.domain_strategy))
		uci.delete(uciconfig, cfg['.name'], 'domain_strategy');
});

/* 0.2.10：urltest 的默认探测地址从 gstatic 改成 google。
   `www.gstatic.com` 同时出现在 china_list（直连表）与 gfw_list（代理表），
   而且实测有节点能过 google 的 generate_204、却对 gstatic 失败/超时 —— 用它
   打分会让可用节点在面板上一直显示「不通」（需求书 46 条）。
   只替换「还留着旧默认值」的段，用户显式设过的地址一律不动。 */
const old_urltest_url = 'https://www.gstatic.com/generate_204',
      new_urltest_url = 'https://cp.cloudflare.com/generate_204';

/* 2026-12-06 二次定稿：探测默认地址再从 google 迁到 cloudflare。
   国内直连 google 不稳，经节点到 google 也常失败/高延迟，会把大量可用节点
   在面板判成「超时/失败」（238 现场一整片超时，实测节点 15/15 全通）。
   cp.cloudflare.com/generate_204 全球可达、延迟稳定。只迁移「还是旧默认
   google」的段，用户显式设过的地址不动。 */
const old_google_urltest_url = 'https://www.google.com/generate_204';

uci.foreach(uciconfig, uciroutingnode, (cfg) => {
	if (cfg.urltest_url === old_urltest_url || cfg.urltest_url === old_google_urltest_url)
		uci.set(uciconfig, cfg['.name'], 'urltest_url', new_urltest_url);

	/* 探测间隔同理：旧默认 180 秒 → 300 秒。面板一次整批测速就有几十个
	   并发请求，180 秒一轮的分组探测和它叠在一起会互相挤占（需求书 47 条）。
	   同样只动「还是旧默认」的段，用户自己调过的保留。 */
	if (cfg.urltest_interval === '180')
		uci.set(uciconfig, cfg['.name'], 'urltest_interval', '300');
});

for (let k in [ 'main_urltest_interval', 'main_udp_urltest_interval' ]) {
	if (uci.get(uciconfig, ucimain, k) === '180')
		uci.set(uciconfig, ucimain, k, '300');
}

if (!isEmpty(uci.changes(uciconfig)))
	uci.commit(uciconfig);
