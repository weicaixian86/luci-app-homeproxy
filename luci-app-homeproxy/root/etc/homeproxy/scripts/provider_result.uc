#!/usr/bin/ucode
/*
 * 把「本轮某个机场的更新结论」翻译成一行中文，供 update_provider.sh 写日志。
 *
 * 为什么单独成一个文件：这段代码原来内联在 update_provider.sh 里（heredoc），
 * 而 OpenWrt 的 /bin/sh 是 dash 系 —— dash 解析「heredoc 里含 for-in + 后面
 * 跟 while 循环」时会报 `Syntax error: ... expecting "do"`（bash 能过）。
 * 与其在 shell 引号/heredoc 里绕，不如把 ucode 代码放独立文件：
 *   · shell 侧只剩一行 `ucode 本文件`，没有任何多行字符串；
 *   · 本文件还能单独 `ucode -c` 验语法。
 *
 * 输入（环境变量）：
 *   HP_PROV_ID  32 位 hash（md5(去掉 # 的订阅 URL)），来自 provider-update-id
 *   HP_RUN_DIR  运行目录，默认 /var/run/homeproxy
 * 数据源：
 *   $HP_RUN_DIR/subscription-last-result.json
 *   （由 update_subscriptions.uc 末尾写出，元素 { id, name, host, result, reason, nodes }）
 * 输出：
 *   命中则打印一行，例如
 *     ✗ LX（7777699.xyz）：拉取失败 — 订阅里没有可用节点：…（多为订阅已过期，请去机场续费）
 *     ✓ NB（api6.nimenshishangdi.cc）：正常 — 已拉取 14 个节点
 *   未命中/文件缺失则什么都不打印（调用方据此保持沉默，不编造结论）。
 *
 * ⚠️ 这里**不做**任何失败分类：分类只在 update_subscriptions.uc 里做一次。
 * 两处各判一次，早晚会出现「面板说 HTTP 403、日志说过期」这种自相矛盾。
 */

'use strict';

import { readfile } from 'fs';

const id = getenv('HP_PROV_ID') ?? '';
const dir = getenv('HP_RUN_DIR') ?? '/var/run/homeproxy';

if (id === '')
	exit(0);

let raw = null;
try {
	raw = readfile(dir + '/subscription-last-result.json');
} catch (e) {
	raw = null;
}

if (!raw)
	exit(0);

let list = null;
try {
	list = json(raw);
} catch (e) {
	list = null;
}

if (type(list) !== 'array')
	exit(0);

for (let r in list) {
	if (r?.id !== id)
		continue;

	const name = r.name ?? '';
	const host = r.host ?? '';
	const res = r.result ?? '';
	const why = r.reason ?? '';

	if (res === 'failed')
		printf('✗ %s（%s）：拉取失败 — %s\n', name, host, why);
	else if (res === 'unchanged')
		printf('✓ %s（%s）：正常 — %s\n', name, host, why);
	else
		printf('✓ %s（%s）：正常 — %s\n', name, host, why);

	exit(0);
}
