/*
 * SPDX-License-Identifier: GPL-2.0-only
 *
 * Copyright (C) 2022-2025 ImmortalWrt.org
 */

'use strict';
'require form';
'require network';
'require rpc';
'require uci';
'require ui';
'require validation';
'require view';

'require homeproxy as hp';
'require tools.firewall as fwtool';
'require tools.widgets as widgets';

/* 自建节点（node 段无 grouphash）在策略组里作为一个伪“机场”整包选择，
   与 md5(订阅 URL) 形式的真实机场哈希区分开。 */
const SELF_BUILT_GROUP = 'self-built';

const callServiceList = rpc.declare({
	object: 'service',
	method: 'list',
	params: ['name'],
	expect: { '': {} },
	reject: true
});

const callRCInit = rpc.declare({
	object: 'rc',
	method: 'init',
	params: ['name', 'action'],
	expect: { '': {} }
});

const callReadDomainList = rpc.declare({
	object: 'luci.homeproxy',
	method: 'acllist_read',
	params: ['type'],
	expect: { '': {} }
});

const callWriteDomainList = rpc.declare({
	object: 'luci.homeproxy',
	method: 'acllist_write',
	params: ['type', 'content'],
	expect: { '': {} }
});

const callPackageVersion = rpc.declare({
	object: 'luci.homeproxy',
	method: 'package_get_version',
	expect: { '': {} }
});

const callUpdatePanel = rpc.declare({
	object: 'luci.homeproxy',
	method: 'clash_api_update_panel',
	params: ['only_if_missing', 'attempt', 'total', 'background', 'skip_fetch'],
	expect: { '': {} }
});

/* 面板本地下载（fetch_panel.sh）的后台进度。clash_api_update_panel 现在默认
   只启动（background=true 立即返回 started），结果靠这个轮询。 */
const callPanelFetchPoll = rpc.declare({
	object: 'luci.homeproxy',
	method: 'panel_fetch_poll',
	expect: { '': {} }
});

/* 面板是否已下载（installed）、当前模式该不该有面板（enabled）。
   reject: true 是必须的：rpc.js 的 expect 只做「结构校验 + 类型兜底」，ubus 返回
   非零状态码（如 6 权限拒绝）时，expect: {'': {}} 会把它悄悄换成 {}，调用照样
   resolve。只有 reject: true 才让非零 ubus 码也变成 rejection，进而被调用方
   识别成「查不到」而不是「没有」。 */
const callPanelStatus = rpc.declare({
	object: 'luci.homeproxy',
	method: 'clash_api_panel_status',
	expect: { '': {} },
	reject: true
});

const callRulesetStatus = rpc.declare({
	object: 'luci.homeproxy',
	method: 'ruleset_status',
	expect: { '': {} },
	reject: true
});

const callRulesetUpdate = rpc.declare({
	object: 'luci.homeproxy',
	method: 'ruleset_update',
	params: ['section'],
	expect: { '': {} }
});

/* 上面那个后台任务的进度。ruleset_update 现在只负责启动（立即返回），
   真正的结果靠这个轮询：running=false 时 rc 就是 fetch_rulesets.sh 的
   退出码。不能同步等 —— 那会阻塞整个 rpcd，见 client.js 里按钮处的注释。 */
const callRulesetUpdatePoll = rpc.declare({
	object: 'luci.homeproxy',
	method: 'ruleset_update_poll',
	expect: { '': {} }
});

/* 后台补齐所有缺失的远程规则集。与「重启服务」解耦：没配节点时服务根本
   不会起，靠 procd 触发器同步规则集这条路是断的。 */
const callRulesetSync = rpc.declare({
	object: 'luci.homeproxy',
	method: 'ruleset_sync',
	expect: { '': {} }
});

const callDnsServerTest = rpc.declare({
	object: 'luci.homeproxy',
	method: 'dns_server_test',
	params: ['section'],
	expect: { '': {} }
});

/* 「模拟流量」查询：输入 IP 或域名 → 返回命中的流经步骤。 */
const callSimFlow = rpc.declare({
	object: 'luci.homeproxy',
	method: 'sim_flow',
	params: ['query'],
	expect: { '': {} }
});

const statusCss = `
#homeproxy_status_panel {
	margin-bottom: 1rem;
}
#homeproxy_status_panel .homeproxy-status-grid {
	display: grid;
	grid-template-columns: repeat(5, minmax(0, 1fr)) auto;
	gap: 10px;
	align-items: center;
}
#homeproxy_status_panel .homeproxy-status-field {
	min-width: 0;
}
#homeproxy_status_panel .homeproxy-status-label {
	font-weight: 600;
	text-align: center;
	margin-bottom: 6px;
}
/* 状态行五个输入框统一居中（面板/规则集状态此前漏了 text-align，
   文字贴左，与相邻框不一致——2026-10-31 用户反馈）。 */
#homeproxy_status_panel input {
	width: 100%;
	min-width: 0;
	text-align: center;
	font-weight: 600;
	/* P5：状态色（灰/绿/红）切换加 200ms 过渡，避免轮询刷新时瞬间跳变。 */
	transition: color .2s ease;
}
/* A（语义化）：状态卡从 input 改为 div[role=status]。div 原本没有 input 那套
   边框/内距/行高，这里补齐成与相邻 input 完全一致的外观（同一行五个格子
   视觉上不能有差异），并保留 200ms 过渡。 */
#homeproxy_status_panel .hp-status-readout {
	width: 100%;
	min-width: 0;
	text-align: center;
	font-weight: 600;
	box-sizing: border-box;
	padding: .5rem .75rem;
	margin: .25rem .1rem;
	line-height: 1.5rem;
	min-height: 2.5rem;
	display: flex;
	align-items: center;
	justify-content: center;
	white-space: nowrap;
	overflow: hidden;
	text-overflow: ellipsis;
	border: 1px solid #dee2e6;
	border-radius: .25rem;
	background: #fff;
	color: var(--hp-text-body, #5a6470);
	transition: color .2s ease;
}
html[class*="dark"] #homeproxy_status_panel .hp-status-readout,
.dark #homeproxy_status_panel .hp-status-readout,
:root[data-darkmode="true"] #homeproxy_status_panel .hp-status-readout {
	border-color: var(--hp-line, #3a4149);
	background: var(--hp-surface, #242930);
}
@media (prefers-color-scheme: dark) {
	#homeproxy_status_panel .hp-status-readout {
		border-color: var(--hp-line, #3a4149);
		background: var(--hp-surface, #242930);
	}
}
/* B（prefers-reduced-motion）：用户在系统里关掉动效时，状态色不再过渡。 */
@media (prefers-reduced-motion: reduce) {
	#homeproxy_status_panel input,
	#homeproxy_status_panel .hp-status-readout {
		transition: none;
	}
}
#homeproxy_status_panel .homeproxy-version-field input {
	width: 100%;
}
#homeproxy_status_panel .homeproxy-core-version-field input {
	width: 100%;
}
#homeproxy_status_panel .homeproxy-core-status-field input {
	width: 100%;
}
/* 状态行五个值格的字重统一：内核状态此前被强制 font-weight: 700，而版本、
   内核版本、面板、规则集四格都走主题基线（cascade.css 里
   input,button,select{font-weight:400}），整行看起来只有内核状态是粗的
   （2026-10-31 用户反馈）。第一次是「统一为不粗」，用户复看后要求整行都
   用粗体，于是改为五格一律 600 —— 与上方 .homeproxy-status-label 同级，
   且不再给任何单格单独设字重（避免又变成一格比别的粗）。状态好坏仍由
   颜色表达（绿=正常 / 红=异常 / 灰=不适用），字重只做视觉对齐。
   注：原先此块还带 font-style: normal（抵 italic）与 border: unset，
   前者随主题 input 本就不是斜体而冗余，后者已在 d54614c 移除。 */
#homeproxy_status_panel .homeproxy-status-actions {
	display: flex;
	flex-wrap: nowrap;
	gap: 6px;
	align-items: center;
	justify-content: flex-end;
	min-width: 0;
}
#homeproxy_status_panel .homeproxy-status-actions .btn {
	width: auto;
	min-width: 0;
	padding-left: 6px;
	padding-right: 6px;
	white-space: nowrap;
}
@media (max-width: 700px) {
	#homeproxy_status_panel .homeproxy-status-grid {
		grid-template-columns: 1fr;
	}
	#homeproxy_status_panel .homeproxy-status-actions {
		flex-wrap: wrap;
		justify-content: flex-start;
	}
	#homeproxy_status_panel .homeproxy-status-actions .btn {
		flex: 1 1 auto;
	}
}`;

/* 内核是否在跑。三态：true / false / null（查不到）。
   不能写成 L.resolveDefault(callServiceList('homeproxy'), {})：失败会被折成
   空对象，try 里 res['homeproxy']['instances'] 抛 TypeError 被 catch 吞掉，
   返回 false —— 于是 RPC 一挂，状态卡就显示红色「未运行」，而调用方
   根本拿不到「查不到」这个信息（updateCoreStatus 的 null 分支永远走不到）。
   reject: true 与 expect 一起用：expect 只做结构校验和类型兜底，ubus 的
   正数码（如 6 = Permission denied）不声明 reject 就会被 expect[''] 悄悄
   换成 {}，调用照样 resolve。 */
function getServiceStatus() {
	return callServiceList('homeproxy').then((res) => {
		try {
			return res['homeproxy']['instances']['sing-box-c']['running'] === true;
		} catch (e) {
			/* 服务存在但实例没注册：确实是「没在跑」，不是「查不到」。 */
			return false;
		}
	}, () => null);
}

/* A（语义化）：状态卡的显示值统一由这里写。
   卡片已从 <input readonly> 改为 role=status 的 <div>：div 用 textContent，
   旧 input / 测试里的假元素（只有 value 属性）用 value —— 两边都覆盖，
   不依赖元素类型。 */
function setStatusText(el, text) {
	if (!el)
		return;

	if (typeof el.value === 'string')
		el.value = text;
	else
		el.textContent = text;
}

/* 内核状态只有两态：绿色「运行中」/ 红色「未运行」。此前运行时会拼上当前
   节点名（「运行中：xxx」），但面板/规则集状态卡都已是纯两态，状态行里
   唯节点信息反而突兀（2026-10-31 用户要求去掉）；节点归属看「节点设置」。

   例外只有一个：isRunning 为 null（本次 RPC 失败，拿不到 service.list）。
   此时既不能说「运行中」也不能说「未运行」，给灰 '-'。旧写法把失败当成
   false，RPC 一挂就显示红色「未运行」——用户会去排查一个并不存在的问题。 */
function updateCoreStatus(isRunning) {
	let status = document.getElementById('homeproxy_core_status');
	if (!status)
		return;

	if (isRunning === null) {
		status.style.color = 'var(--hp-text-faint,#6b7683)';
		setStatusText(status, '-');
		return;
	}

	/* 状态色走共享 token（P1/P2）：CSS 关键字 green/red 在 argon 暗色底上
	   对比不足，token 随主题自动切明暗两套。 */
	status.style.color = isRunning ? 'var(--hp-ok,#1b7a43)' : 'var(--hp-danger,#a12825)';
	/* 第二个参数是 gettext context（msgctxt）。'Not Running' 这个 msgid 在
	   设备上被 ddns.zh-cn.lmo 也用了，而 LuCI 的 /admin/translations 会把
	   /usr/lib/lua/luci/i18n/ 下全部 lmo 合并成一张按 sfh 哈希索引的表
	   （cbi.js:18），后写入的同哈希条目覆盖前者 —— ddns 的「未在运行」就这样
	   盖掉了本包的「未运行」。加 context 后 msgid 变成 "homeproxy\1Not
	   Running"（po2lmo.c:166），哈希与 ddns 的条目不同，互不覆盖。
	   i18n-scan.pl:16 的 '_:1,2c' 关键字声明前端 _() 的第 2 个参数就是
	   context，这是 LuCI 官方支持的写法，不是自创。 */
	setStatusText(status, isRunning ? _('Running') : _('Not Running', 'homeproxy'));
}

/* 面板状态：只报文件在不在（installed）。Clash API 只在 custom /
   bypass_mainland_china 两种模式下生成（generate_client.uc:1709），其余模式
   面板既不存在也没有按钮可点，此时写「未下载」等于催用户去下载一个该模式下
   根本不会有的东西——显示「-」表示不适用（2026-10-31 用户定稿）。

   panel 为 null = 这次 RPC 失败（rpcd 没重启、方法不存在、权限被拒、超时）。
   「查不到」和「不适用」都显示灰 '-'：两者都不该被读成「已下载」或「未下载」，
   状态卡只能报它确实知道的事。 */
function updatePanelStatus(panel, applicable) {
	let el = document.getElementById('homeproxy_panel_status');
	if (!el)
		return;

	if (applicable !== true || !panel || panel.enabled !== true) {
		el.style.color = 'var(--hp-text-faint,#6b7683)';
		setStatusText(el, '-');
		return;
	}

	updateDownloadStatus('homeproxy_panel_status', panel.installed === true);
}

/* 规则集：全部规则集都有有效本地副本才算「已下载」；一个缺就红。
   valid 是 rpcd 逐条校验过的（SRS 魔数/JSON 头），比 exists 严格。
   与面板一样只报两态——就绪数是排查信息，日志里有，不上界面
   （2026-10-31 用户反馈「未下载（已就绪 19 / 21 条）」太长，会顶出卡片）。

   applicable：只有 proxy_mainland_china / global 两模式一条规则集都不生成
   （2026-10-31 用户定稿：「仅代理中国大陆 / 全局模式是 '-'，其他都会检测」）。
   其余三种模式各有各的规则集，都由 rpcd 的 ruleset_status 报出来：
     - custom                → 用户自己配的 `config ruleset` 段；
     - bypass_mainland_china → 生成器内置 geoip-cn / geosite-cn / geosite-noncn；
     - gfwlist               → 生成器内置 geosite-noncn。
   这些内置规则集同样是磁盘文件，缺了内核照样起不来，所以必须检测而不是
   显示「-」。以前这里只认 custom，其余模式都显示「-」，实际可能一个文件
   都没有。

   status 为 null = 这次 RPC 失败。这条必须与「空集」分开：空集是真结论
   「没东西要下」→ 绿；失败是「不知道」→ 灰 '-'。以前两者都落进 {}，失败被
   显示成绿「已下载」。 */
function updateRulesetStatus(status, applicable) {
	let el = document.getElementById('homeproxy_ruleset_status');
	if (!el)
		return;

	if (applicable !== true || !status) {
		el.style.color = 'var(--hp-text-faint,#6b7683)';
		setStatusText(el, '-');
		return;
	}

	let ready = true;

	for (const sid in status) {
		if (status[sid].valid !== true) {
			ready = false;
			break;
		}
	}

	updateDownloadStatus('homeproxy_ruleset_status', ready);
}

/* 面板与规则集的状态卡共用：只报两态——「未下载」红 /「已下载」绿。
   面板的细分（已就位未生效/等内核启动）是自愈链路的内部信号，用户不需要
   读懂——归入「已下载」；自愈是否生效由 /ui/ 能否打开来验证。 */
function updateDownloadStatus(id, installed) {
	let el = document.getElementById(id);
	if (!el)
		return;

	el.style.color = installed ? 'var(--hp-ok,#1b7a43)' : 'var(--hp-danger,#a12825)';
	setStatusText(el, installed ? _('Downloaded') : _('Not downloaded'));
}

/* 某个模式下，状态卡该不该检测面板 / 规则集。抽成纯函数是为了能逐模式真跑
   （tools/tests/status_card.test.cjs 把这段切出来对五个模式逐一求值）——
   布尔表达式写在 render() 里只能靠 grep 正则去猜，改一个运算符就漏了。

   面板：Clash API 只在 custom / bypass_mainland_china 生成
   （generate_client.uc:1709 的 `if (routing_mode in [...])`），其余模式面板
   既不存在也没有「更新面板」按钮可点。

   规则集：只有 proxy_mainland_china / global 一条都不生成。逐模式对照
   generate_client.uc：
     custom                → 用户 config ruleset 段（:1655，在 custom 分支内）
     bypass_mainland_china → geoip-cn / geosite-cn / geosite-noncn（:1558、:1579）
     gfwlist               → geosite-noncn（:1579）
     proxy_mainland_china  → 无
     global                → 无
   与 rpcd 的 builtinRuleSets() 是同一张表，改一处必须改另一处
   （ruleset_status.test.cjs 会断言两边一致）。

   正向枚举而不是「不等于那两个」：手改配置写入拼错的 routing_mode 时生成器
   一条规则集都不 push，反向写法会把它当成「有规则集要检测」而显示红色
   「未下载」——那是催用户去修一个并不存在的下载问题。 */
const PANEL_MODES = ['custom', 'bypass_mainland_china'],
      RULESET_MODES = ['custom', 'bypass_mainland_china', 'gfwlist'];

function statusApplies(routingMode) {
	const mode = (routingMode == null || routingMode === '') ? 'bypass_mainland_china' : routingMode;

	return {
		panel: PANEL_MODES.indexOf(mode) >= 0,
		ruleset: RULESET_MODES.indexOf(mode) >= 0
	};
}

function parseControllerPort(externalController) {
	let value = externalController || '127.0.0.1:9090';
	let idx = value.lastIndexOf(':');
	return (idx >= 0) ? value.substring(idx + 1) : '9090';
}

function getClashApiInfo() {
	let port = parseControllerPort(uci.get('homeproxy', 'clash_api', 'external_controller')),
	    secret = uci.get('homeproxy', 'clash_api', 'secret') || '';

	return {
		port,
		secret,
		baseUrl: 'http://' + window.location.hostname + ':' + port
	};
}

/* rpcd 那几个 error 码到用户可读文案的唯一映射。updateDashboard 与
   ensurePanelInstalled 都要用，抽出来避免两处各写一份（新增一个 error 码时
   一定会漏掉其中一处）。 */
function panelErrorText(res) {
	const message = res?.error;

	if (message === 'update_panel_failed') return _('Update panel failed.');
	if (message === 'clash_api_unavailable') return _('Clash API unavailable.');
	if (message === 'panel_backup_failed') return _('Backup panel failed.');
	if (message === 'panel_restore_failed') return _('Restore panel failed.');

	return message || '';
}

function updateDashboard() {
	/* 面板下载的预算是 900 秒（fetch_panel.sh），同步等它会把整个 rpcd 堵死
	   —— uci 也在同一个进程里，下载期间连「运行日志」页都渲染不出来。
	   所以：① 先 background=true 启动本地多镜像下载，立即返回 started；
	   ② 轮询 panel_fetch_poll，rc 非 0（本地镜像全挂）时**才**回落到 Clash API
	      那条同步路径（background=false + skip_fetch=true，跳过已经失败过的
	      本地那条，避免把 900 秒镜像链再等一遍）。 */
	const POLL_MS = 1500;
	const DEADLINE_MS = 950000; /* 900 秒预算 + 50 秒余量 */
	const started_at = Date.now();

	const fail = function(message) {
		ui.addNotification(null, E('p', message || _('Update failed.')), 'danger');
	};

	const toClashApi = function() {
		return callUpdatePanel(false, 1, 1, false, true).then((res) => {
			if (!res?.result)
				throw new Error(panelErrorText(res) || _('Update failed.'));

			ui.addNotification(null, E('p', _('Successfully updated.')), 'info');
		}).catch((err) => fail(err.message || err));
	};

	const poll = function() {
		if (Date.now() - started_at > DEADLINE_MS) {
			fail(_('Timed out waiting for the update. Please check the log.'));
			return Promise.resolve();
		}

		return L.resolveDefault(callPanelFetchPoll(), {}).then((ps) => {
			if (!ps || ps.running !== false)
				return new Promise((r) => setTimeout(r, POLL_MS)).then(poll);

			if (ps.rc === 0) {
				ui.addNotification(null, E('p', _('Successfully updated.')), 'info');
				return;
			}

			/* 75 = 让路（另一个面板下载任务正在跑），不是失败：
			   真正在下载的那个任务会自己装好面板，这里既不能报失败、也不能
			   再去触发一次 Clash API 下载（那会两份同时写 panel_dir）。 */
			if (ps.rc === 75) {
				ui.addNotification(null, E('p', _('Another panel download is already running, please wait.')), 'info');
				return;
			}

			ui.addNotification(null, E('p', _('Local download failed, asking the core to fetch the panel...')), 'warning');
			return toClashApi();
		}).catch(() => toClashApi());
	};

	return callUpdatePanel(false, 1, 1, true, false).then((res) => {
		if (res?.started === true)
			return poll();

		if (!res?.result)
			throw new Error(panelErrorText(res) || _('Update failed.'));

		ui.addNotification(null, E('p', _('Successfully updated.')), 'info');
	}).catch((err) => fail(err.message || err));
}

function ensurePanelInstalled() {
	const tryUpdate = (remaining) => callUpdatePanel(true, 3 - remaining + 1, 3).then((res) => {
		if (res?.result)
			return res;

		/* 后端现在默认 background=true：一次调用就启动一个自带 900 秒预算的
		   后台下载（fetch_panel.sh 的镜像链），不会再像以前那样 120 秒就放弃。
		   所以这里的「3 次重试」只是启动失败（rpcd 报错）时的兜底，
		   started 一律走上面的 return res，不会重复启动第二次下载。
		   The 2s gap lets the homeproxy service finish restarting after
		   'Save & Apply' before the next attempt. */
		if ((res?.error === 'clash_api_unavailable' || res?.error === 'update_panel_failed') && remaining > 1)
			return new Promise((resolve) => setTimeout(resolve, 2000))
				.then(() => tryUpdate(remaining - 1));

		return res;
	});

	return tryUpdate(3).then((res) => {
		if (res?.result) {
			/* started = 后台刚启动、还没下完，此时报「已下载」是假话。
			   真正结果由状态卡（clash_api_panel_status）在下一次轮询时反映。 */
			if (!res.skipped && !res.started)
				ui.addNotification(null, E('p', _('Panel downloaded.')), 'info');
			return res;
		}

		let message;
		if (res?.error === 'clash_api_unavailable')
			message = _('Panel download failed after 3 attempts (Clash API unavailable). Please install the panel manually.');
		else if (res?.error === 'update_panel_failed')
			message = _('Panel download failed after 3 attempts. Please install the panel manually.');
		else if (res?.error === 'panel_backup_failed')
			message = _('Backup panel failed.');
		else if (res?.error === 'panel_restore_failed')
			message = _('Restore panel failed.');
		else
			message = _('Update failed.');

		ui.addNotification(null, E('p', message || _('Update failed.')), 'danger');
		return res;
	}).catch(() => {});
}

function openDashboard() {
	let api = getClashApiInfo();
	let params = new URLSearchParams({
		host: window.location.hostname,
		hostname: window.location.hostname,
		secret: api.secret,
		port: api.port
	});

	window.open(api.baseUrl + '/ui/?' + params.toString(), '_blank');
	return Promise.resolve();
}

function normalizeRuleSetSectionId(tag) {
	return 'ruleset_' + tag.replace(/[^A-Za-z0-9_]/g, '_').replace(/^_+|_+$/g, '');
}

function getDnsServerDefaultPort(type) {
	switch (type) {
	case 'udp':
	case 'tcp':
		return '53';
	case 'tls':
	case 'quic':
		return '853';
	case 'https':
	case 'h3':
		return '443';
	default:
		return 'auto';
	}
}

function getDnsServerAddressPlaceholder(type) {
	switch (type) {
	case 'https':
	case 'h3':
		return '';
	case 'tls':
	case 'quic':
		return 'dns.alidns.com';
	default:
		return '';
	}
}

function validateDnsServerAddress(type, value) {
	value = String(value ?? '').trim();
	if (!value)
		return false;

	/* 各类型对应的协议头；HTTPS/HTTP/3 均可使用 https 或 h3 协议头 */
	const allowedSchemes = {
		udp: ['udp'], tcp: ['tcp'], tls: ['tls'], quic: ['quic'],
		https: ['https'], h3: ['https', 'h3']
	}[type] || [type];

	if (value.includes('://')) {
		let url;
		try {
			url = new URL(value);
		} catch (e) {
			return false;
		}
		if (!allowedSchemes.includes(url.protocol.replace(':', '').toLowerCase()))
			return false;

		value = url.hostname;
	}

	return stubValidator.apply('hostname', value) ||
		stubValidator.apply('ip4addr', value) ||
		stubValidator.apply('ip6addr', value.match(/^\[(.+)\]$/)?.[1] || value);
}

function validateDuration(value) {
	return !value || /^[1-9]\d*(ms|s|m|h|d)$/.test(value);
}

function validateUpdateCron(value) {
	if (!value)
		return true;

	const matched = String(value).trim().match(/^(\d{1,2})\s+(\d{1,2})\s+\*\s+\*\s+([0-7*])$/);
	if (!matched)
		return false;

	return +matched[1] <= 59 && +matched[2] <= 23;
}

function translateKnownError(error) {
	let name = error?.name || '',
	    message = error?.message || error || '';

	if (name === 'TypeError' && String(message).match(/can't convert null to object|Cannot convert undefined or null to object/i))
		return _('Type error') + '\n' + _('Cannot convert null to object.');

	return null;
}

function installKnownErrorTranslator() {
	if (window.__homeproxyKnownErrorTranslator)
		return;

	window.__homeproxyKnownErrorTranslator = true;

	window.addEventListener('error', (ev) => {
		let message = translateKnownError(ev.error || ev.message);
		if (message) {
			ev.preventDefault();
			ui.addNotification(null, E('p', message), 'danger');
		}
	}, true);

	window.addEventListener('unhandledrejection', (ev) => {
		let message = translateKnownError(ev.reason);
		if (message) {
			ev.preventDefault();
			ui.addNotification(null, E('p', message), 'danger');
		}
	}, true);
}

function renderRuleSetAdd(section, extra_class) {
	let el = form.GridSection.prototype.renderSectionAdd.apply(section, [ extra_class ]),
	    nameEl = el.querySelector('.cbi-section-create-name'),
	    button = el.querySelector('.cbi-section-create > .cbi-button-add'),
	    uciconfig = section.uciconfig || section.map.config,
	    mapData = section.map && section.map.data;

	/* Rule set tags are also used to build the local .srs file name, so they
	   stay ASCII-only. The hint below the create box makes that explicit. */
	const baseHint = _('Used as the sing-box rule set tag and display name. Only letters, digits, ".", "_" and "-" are allowed. Chinese is not supported. It must be unique.');

	let tagEl = E('input', {
		'type': 'text',
		'class': nameEl.className
	});
	let hintEl = E('div', { 'class': 'cbi-value-description' }, baseHint);

	nameEl.style.display = 'none';

	/* Upstream wraps the hidden name input in an anonymous <div> and puts the
	   add button as a *sibling* of that wrapper. Rebuild the controls so the
	   visible tag input and the add button share one flex row and the hint sits
	   on its own line below. Otherwise the button is rendered below the input. */
	el.style.display = 'block';

	const wrapper = nameEl.parentNode;
	const row = E('div', { 'class': 'cbi-section-create-row' });
	row.style.display = 'flex';
	row.style.alignItems = 'center';
	row.style.gap = '.4em';
	row.style.flexWrap = 'wrap';

	row.appendChild(tagEl);     /* visible tag input */
	row.appendChild(nameEl);    /* hidden original, still used by handleAdd() */
	row.appendChild(button);    /* add button, same row as the input */
	el.appendChild(row);
	el.appendChild(hintEl);     /* hint below the row */

	/* The original wrapper is now empty; drop it so it cannot affect layout. */
	if (wrapper && wrapper.parentNode === el && wrapper.childElementCount === 0)
		wrapper.remove();

	/* LuCI's add button creates the section through map.data.add() and then
	   renders the edit modal synchronously. Writing the tag/label from a
	   setTimeout() therefore happens *after* the modal has already loaded, so
	   the 卷标 field shows up empty. Apply the pending tag inside
	   map.data.add() instead, i.e. before the modal is rendered. */
	if (mapData && !mapData.__hpRuleSetAdd) {
		mapData.__hpRuleSetAdd = { };

		const origAdd = mapData.add;
		mapData.add = function(config, type, name) {
			const sid = origAdd.apply(this, arguments),
			      pending = this.__hpRuleSetAdd[config + '|' + type];

			if (pending && sid) {
				uci.set(config, sid, 'tag', pending.tag);
				uci.set(config, sid, 'label', pending.tag);
				uci.set(config, sid, 'enabled', '1');
				uci.set(config, sid, 'type', 'remote');
				uci.set(config, sid, 'format', 'binary');
				uci.set(config, sid, 'remote_path', '/etc/homeproxy/ruleset/');
				uci.set(config, sid, 'auto_update', '1');
				uci.set(config, sid, 'update_interval', '0 0 * * *');
			}

			delete this.__hpRuleSetAdd[config + '|' + type];

			return sid;
		};
	}

	button.disabled = true;

	let syncSectionName = () => {
		if (mapData && mapData.__hpRuleSetAdd)
			delete mapData.__hpRuleSetAdd[uciconfig + '|ruleset'];

		let tag = (tagEl.value || '').trim();
		hintEl.textContent = baseHint;

		if (!tag) {
			nameEl.value = '';
			button.disabled = true;
			return;
		}

		if (!tag.match(/^[A-Za-z0-9_.-]+$/)) {
			nameEl.value = '';
			button.disabled = true;
			hintEl.textContent = _('Expecting: %s').format(_('valid tag'));
			return;
		}

		let duplicate = false;
		uci.sections(uciconfig, 'ruleset', (res) => {
			if ((res.tag || ('cfg-' + res['.name'] + '-rule')) === tag)
				duplicate = true;
		});

		if (duplicate) {
			nameEl.value = '';
			button.disabled = true;
			hintEl.textContent = _('Expecting: %s').format(_('unique value', 'homeproxy'));
			return;
		}

		let section_id = normalizeRuleSetSectionId(tag),
		    suffix = 1;
		while (uci.get(uciconfig, section_id))
			section_id = normalizeRuleSetSectionId(tag) + '_' + suffix++;

		nameEl.value = section_id;
		nameEl.dataset.sectionId = section_id;
		nameEl.dataset.ruleSetTag = tag;
		if (mapData && mapData.__hpRuleSetAdd)
			mapData.__hpRuleSetAdd[uciconfig + '|ruleset'] = { tag: tag };
		button.disabled = null;
	};

	tagEl.addEventListener('input', syncSectionName);
	tagEl.addEventListener('blur', syncSectionName);

	/* Run syncSectionName() in the capture phase so the pending tag is ready
	   before LuCI's own add handler (bound to the button) creates the section
	   and renders the modal; the tag itself is written by the map.data.add()
	   hook above, during the add. */
	el.addEventListener('click', (ev) => {
		if (ev.target === button || button.contains(ev.target))
			syncSectionName();
	}, true);

	return el;
}

let stubValidator = {
	factory: validation,
	apply(type, value, args) {
		if (value != null)
			this.value = value;

		return validation.types[type].apply(this, args);
	},
	assert(condition) {
		return !!condition;
	}
};

return view.extend({
	load() {
		return Promise.all([
			uci.load('homeproxy'),
			hp.getBuiltinFeatures(),
			network.getHostHints(),
			L.resolveDefault(callPackageVersion(), {})
		]);
	},

	async render(data) {
		let m, s, o, ss, so;

		/* 状态卡 / chips / 表格色全部走共享 token（P1/P2），先注入。 */
		hp.installTokens();

		installKnownErrorTranslator();
		hp.installCloseButtonText();
		hp.ensureUIStyles();

		let features = data[1],
		    hosts = data[2]?.hosts,
		    packageVersion = data[3]?.version || '-',
		    /* 缺省值与生成器一致（generate_client.uc:66 的 `|| 'bypass_mainland_china'`），
		       否则一个没写过 routing_mode 的配置会让状态卡把面板/规则集都判成「不适用」。 */
		    routingMode = uci.get(data[0], 'config', 'routing_mode') || 'bypass_mainland_china';

		/* Cache all configured proxy nodes, they will be called multiple times */
		let proxy_nodes = {};
		let node_labels = {};
		let node_airports = {};
		let subscription_groups = {};
		let routing_groups = {};
		let normalizeFormList = function(value) {
			return Array.isArray(value) ? value : (value ? [value] : []);
		};
		/* Map each subscription (airport) URL hash to its display name so we
		   can prefix node display names with the airport they belong to. */
		let subscriptionUrls = normalizeFormList(uci.get(data[0], 'subscription', 'subscription_url')),
		    subscriptionNames = normalizeFormList(uci.get(data[0], 'subscription', 'subscription_name'));
		for (let i = 0; i < subscriptionUrls.length; i++) {
			let url = subscriptionUrls[i],
			    title = String(subscriptionNames[i] || '').trim();

			if (title)
				subscription_groups[hp.calcStringMD5(url.replace(/#.*$/, ''))] = title;
		}

		/* 让「自建节点」作为一个机场出现在策略组的订阅机场多选里，
		   选中即整包纳入全部自建节点（生成器与这里同一哨兵值）。 */
		subscription_groups[SELF_BUILT_GROUP] = _('Self-built nodes');

		uci.sections(data[0], 'node', (res) => {
			let nodeaddr = ((res.type === 'direct') ? res.override_address : res.address) || '',
			    nodeport = ((res.type === 'direct') ? res.override_port : res.port) || '',
			    nodefallback = (stubValidator.apply('ip6addr', nodeaddr) ?
					String.format('[%s]', nodeaddr) : nodeaddr) + ':' + nodeport,
			    nodelabel = res.label || nodefallback,
			    airport = (res.grouphash && subscription_groups[res.grouphash]) || '';

			/* Display name keeps the airport prefix for readability; the
			   unprefixed label is still stored in node_labels for the
			   keyword filter so its matching behaviour is unchanged. */
			let displayLabel = airport ? String.format('[%s] %s', airport, nodelabel) : nodelabel;

			node_labels[res['.name']] = nodelabel;
			node_airports[res['.name']] = airport;
			proxy_nodes[res['.name']] = String.format('[%s] %s', res.type, displayLabel);
		});
		/* Mirrors the generator's policy group node filter: keywords are
		   regexes matched against the node display name (the outbound tag). */
		let matchNodeFilter = function(node_id, filter_mode, filter_keywords) {
			if (filter_mode !== 'whitelist' && filter_mode !== 'blacklist')
				return true;

			let keywords = normalizeFormList(filter_keywords);
			if (!keywords.length)
				return true;

			let name = node_labels[node_id] || '',
			    matched = false;

			for (let keyword of keywords) {
				try {
					if (name && new RegExp(keyword).test(name)) {
						matched = true;
						break;
					}
				}
				catch (e) {}
			}

			return (filter_mode === 'whitelist') ? matched : !matched;
		};
		uci.sections(data[0], 'routing_node', (res) => {
			routing_groups[res['.name']] = res.label || res['.name'];
		});
		let collectSelectedRoutingNodes = function(groups, subscription_nodes, selected_nodes, policy_nodes, section_id, filter_mode, filter_keywords) {
			let nodes = [],
			    policies = [];
			groups = normalizeFormList(groups);
			subscription_nodes = normalizeFormList(subscription_nodes);
			selected_nodes = normalizeFormList(selected_nodes);
			policy_nodes = normalizeFormList(policy_nodes);

			uci.sections(data[0], 'node', (res) => {
				const selected = res.grouphash ? groups.includes(res.grouphash) : groups.includes(SELF_BUILT_GROUP);
				if (selected && !nodes.includes(res['.name']))
					nodes.push(res['.name']);
			});
			for (let node of subscription_nodes)
				if (proxy_nodes[node] && !nodes.includes(node))
					nodes.push(node);
			for (let node of selected_nodes)
				if (proxy_nodes[node] && !nodes.includes(node))
					nodes.push(node);
			for (let node of policy_nodes)
				if (node !== section_id && routing_groups[node] && !policies.includes(node))
					policies.push(node);

			let filtered = nodes.filter((node) => matchNodeFilter(node, filter_mode, filter_keywords));

			/* Same fallback as the generator: never end up with an empty list. */
			if (!filtered.length && nodes.length)
				filtered = nodes;

			return filtered.concat(policies);
		};

		m = new form.Map('homeproxy', _('HomeProxy'),
			_('OpenWrt-designed Sing-box proxy management platform. It is recommended to disable Dnsmasq DNS redirection.'));

		s = m.section(form.TypedSection);
		s.render = function () {
		/* 「适用」取自已保存的 routing_mode（不是表单里的草稿值）：状态卡描述
		   的是磁盘上这份正在生效的配置。逐模式的对应关系集中在
		   statusApplies() 里（见该函数注释），这里只取结果。 */
		const applies = statusApplies(routingMode),
		      panelApplies = applies.panel,
		      rulesetApplies = applies.ruleset;

		/* 离开本页后 LuCI 不会自动注销轮询回调：主内容区被整体替换，状态卡
		   已不存在，回调却仍每周期发 3 个 RPC，把 rpcd 占住 —— 其它页面
		   （运行日志 / 配置文件）打开就卡几秒（2026-12-05 用户反馈）。
		   首轮即时执行的容错：LuCI 的 Poll.start() 在注册回调后会**立刻**
		   同步跑一轮（tick=0 时 0%interval==0 必中），而 hp.pollAdd 是在
		   视图渲染期间调用的——那一刻本节点还在内存里、尚未挂进文档。
		   守卫不能把「还没挂载」当成「已离开」：记录一次成功挂载，之前
		   只跳过本轮；挂载过之后再消失，才是真的离开了页面。 */
		let statusMounted = false;

		const statusPoll = function () {
			const panelEl = document.getElementById('homeproxy_status_panel');

			if (panelEl)
				statusMounted = true;
			else if (statusMounted) {
				/* 已挂载过又消失 = 用户已离开本页：自注销。延后一拍再移除，
				   避免在 poll 遍历中 splice 掉自己、跳过同一轮的下一个回调
				   （与 routing-node-status 的守卫同一招）。 */
				setTimeout(function() {
					hp.pollRemove('client-status');
				}, 0);

				return null;
			}
			else
				return null; /* 渲染期间的即时首轮：尚未挂载，本轮跳过 */

			/* 三个状态各自独立降级成 null，而不是 L.resolveDefault(..., {})：
			   后者把「查不到」变成「空数据」，而空数据在下面会被读成正常状态
			   ——规则集空对象 = 没有要下的东西 = 绿「已下载」，面板空对象靠
			   `!panel` 才侥幸降成灰 '-'。既然失败时本来就分不清「没有」和
			   「不知道」，就统一给 null，由 updater 显示灰 '-'（与「不适用」
			   同一个视觉：都不是「已下载/未下载」的确定结论）。
			   写成 .then(v => v, () => null) 而不是 .catch()：Promise.all 里
			   任何一个 reject 都会让整轮轮询 reject，三张卡一起不更新。 */
			return Promise.all([
				getServiceStatus().then((v) => v, () => null),
				callPanelStatus().then((v) => v, () => null),
				callRulesetStatus().then((v) => v, () => null)
			]).then((res) => {
				let isRunning = res[0],
				    panel = res[1],
				    rulesets = res[2];

				updatePanelStatus(panel, panelApplies);
				updateRulesetStatus(rulesets, rulesetApplies);
				updateCoreStatus(isRunning);
				});
		};

			/* 重渲染（保存并应用）时由 hp.pollAdd 摘掉上一次注册的回调，
			   避免同一个轮询被叠加成多份、每周期多发一次 RPC。 */
			hp.pollAdd('client-status', statusPoll);

			/* SPA 重进入时，Poll.add 的「即时首轮」发生在挂载前（被上面的
			   守卫跳过），而 poll 已激活后 LuCI 的 poll.start() 不会再补跑
			   ——不补这一拍，首次可见更新要等下一个 tick%interval==0（最长
			   5 秒）。setTimeout(0) 是宏任务，晚于 dispatch 的同步挂载，
			   此时节点已在文档里，守卫放行，状态卡和旧版本一样秒出。
			   代价：全新加载时与 dispatch 的首轮各跑一次（多 3 个 RPC），
			   可接受。 */
			setTimeout(function() { statusPoll(); }, 0);

			/* 只留一个服务操作按钮。以前这里并排放着「重载服务」和「重启服务」，
			   但本插件的 reload 就是 reload_service() { stop; start; }，而 restart
			   走 rc.common 的默认实现同样是 stop + start —— 两者做的事完全一致
			   （sing-box 不支持热重载配置，SIGHUP 没有意义，配置变更必然重启进程）。
			   留两个同名实异的按钮只会让人纠结该点哪个，所以去掉 restart，
			   保留 reload（它也是「保存并应用」自动走的那条路，口径统一）。
			   需要更彻底的重来就在 SSH 里 `/etc/init.d/homeproxy restart`。 */
			/* P6a：按钮视觉权重差异化。「打开面板」是最高频动作 = 唯一蓝色
			   主按钮（cbi-button-action，带内联 SVG 外链图标）；重载/更新/
			   上传降为中性次级按钮（cbi-button），不再四颗全是蓝色。 */
			let actions = [
				E('button', {
					'class': 'btn cbi-button',
					'click': ui.createHandlerFn(this, () => callRCInit('homeproxy', 'reload'))
				}, [ _('Reload Service') ])
			];

			/* The Clash API is enabled in both custom and
			   bypass_mainland_china modes, so expose the panel actions
			   in both instead of hiding them outside custom mode. */
			if (routingMode === 'custom' || routingMode === 'bypass_mainland_china') {
				actions.push(
					E('button', {
						'class': 'btn cbi-button',
						'click': ui.createHandlerFn(this, updateDashboard)
					}, [ _('Update Panel') ]),
					/* 「上传面板 ZIP」「打开面板」用同一套次级样式，与
					   「重载服务」并排时视觉统一（打开面板单独强调）。 */
					E('button', {
						'class': 'btn cbi-button',
						'click': ui.createHandlerFn(this, (ev) => hp.uploadPanel(null, ev))
					}, [ _('Upload Panel ZIP') ])
				);
				/* 打开面板：唯一主按钮。外链图标为内联 SVG（不引外部资源）。 */
				actions.push(
					E('button', {
						'class': 'btn cbi-button cbi-button-action',
						'click': ui.createHandlerFn(this, openDashboard)
					}, [
						E('svg', {
							'style': 'width:1em;height:1em;vertical-align:-.125em;margin-right:.35em;',
							'viewBox': '0 0 24 24', 'fill': 'none', 'stroke': 'currentColor',
							'stroke-width': '2', 'stroke-linecap': 'round', 'stroke-linejoin': 'round',
							'aria-hidden': 'true'
						}, [
							E('path', { 'd': 'M18 13v6a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V8a2 2 0 0 1 2-2h6' }),
							E('polyline', { 'points': '15 3 21 3 21 9' }),
							E('line', { 'x1': '10', 'y1': '14', 'x2': '21', 'y2': '3' })
						]),
						_('Open Panel')
					])
				);
			}

			return E('div', { class: 'cbi-section', id: 'homeproxy_status_panel' }, [
				E('style', [ statusCss ]),
				E('h3', _('Status')),
				E('div', { class: 'homeproxy-status-grid' }, [
					E('div', { class: 'homeproxy-status-field homeproxy-version-field' }, [
						E('div', { class: 'homeproxy-status-label' }, _('Plugin Version')),
						E('input', { class: 'cbi-input-text', readonly: '', value: packageVersion })
					]),
					E('div', { class: 'homeproxy-status-field homeproxy-core-version-field' }, [
						E('div', { class: 'homeproxy-status-label' }, _('Core Version')),
						E('input', { class: 'cbi-input-text', readonly: '', value: features.version || '-' })
					]),
					E('div', { class: 'homeproxy-status-field homeproxy-core-status-field' }, [
						E('div', { class: 'homeproxy-status-label' }, _('Core Status')),
						E('div', {
							id: 'homeproxy_core_status',
							class: 'cbi-input-text homeproxy-core-status hp-status-readout',
							'role': 'status',
							'aria-live': 'polite',
							'aria-label': _('Core Status')
						}, [ _('Collecting data...', 'homeproxy') ])
					]),
					E('div', { class: 'homeproxy-status-field homeproxy-panel-status-field' }, [
						E('div', { class: 'homeproxy-status-label' }, _('Panel Status')),
						E('div', {
							id: 'homeproxy_panel_status',
							class: 'cbi-input-text homeproxy-panel-status hp-status-readout',
							'role': 'status',
							'aria-live': 'polite',
							'aria-label': _('Panel Status'),
							style: panelApplies ? '' : 'color: gray'
						}, [ panelApplies ? _('Collecting data...', 'homeproxy') : '-' ])
					]),
					E('div', { class: 'homeproxy-status-field homeproxy-ruleset-status-field' }, [
						E('div', { class: 'homeproxy-status-label' }, _('Rule Set Status')),
						E('div', {
							id: 'homeproxy_ruleset_status',
							class: 'cbi-input-text homeproxy-ruleset-status hp-status-readout',
							'role': 'status',
							'aria-live': 'polite',
							'aria-label': _('Rule Set Status'),
							style: rulesetApplies ? '' : 'color: gray'
						}, [ rulesetApplies ? _('Collecting data...', 'homeproxy') : '-' ])
					]),
					E('div', { class: 'homeproxy-status-actions' }, actions)
				])
			]);
		}

		s = m.section(form.NamedSection, 'config', 'homeproxy');

		/* The "Panel Settings" tab must be hidden *entirely* (not just left
		   blank) in routing modes where the Clash API is not generated —
		   everything except `custom` and `bypass_mainland_china`. LuCI only
		   auto-hides a tab whose pane is empty; a depends-hidden option still
		   leaves its node in the DOM, so the button stays visible over an
		   empty pane. We strip the pane node ourselves based on the *live*
		   routing mode, which also covers the case where the mode is changed
		   and re-applied without a full page reload. */
		const _configSectionRender = s.render.bind(s);
		s.render = function () {
			return Promise.resolve(_configSectionRender()).then((node) => {
				let rm = routingMode;
				try {
					const live = this.formvalue('config', 'routing_mode');
					if (live != null)
						rm = live;
				} catch (e) {}

				if (rm !== 'custom' && rm !== 'bypass_mainland_china') {
					const panes = node.querySelectorAll('[data-tab="panel"]');
					for (let i = 0; i < panes.length; i++)
						panes[i].parentNode.removeChild(panes[i]);
				}
				return node;
			});
		};

		s.tab('routing', _('Routing Settings'));

		o = s.taboption('routing', form.ListValue, 'main_node', _('Main node'));
		o.value('nil', _('Disable'));
		o.value('urltest', _('URLTest'));
		for (let i in proxy_nodes)
			o.value(i, proxy_nodes[i]);
		o.default = 'nil';
		o.depends({'routing_mode': 'custom', '!reverse': true});
		o.rmempty = false;
		o.retain = true;

		o = s.taboption('routing', hp.CBIStaticList, 'main_urltest_nodes', _('URLTest nodes'),
			_('List of nodes to test.'));
		for (let i in proxy_nodes)
			o.value(i, proxy_nodes[i]);
		o.depends('main_node', 'urltest');
		o.rmempty = false;

		o = s.taboption('routing', form.Value, 'main_urltest_interval', _('Test interval'),
			_('The test interval in seconds.'));
		o.datatype = 'uinteger';
		o.placeholder = '300';
		o.default = '300';
		o.depends('main_node', 'urltest');

		o = s.taboption('routing', form.Value, 'main_urltest_tolerance', _('Test tolerance'),
			_('The test tolerance in milliseconds.'));
		o.datatype = 'uinteger';
		o.placeholder = '50';
		o.default = '50';
		o.depends('main_node', 'urltest');

		o = s.taboption('routing', form.ListValue, 'main_udp_node', _('Main UDP node'));
		o.value('nil', _('Disable'));
		o.value('same', _('Same as main node'));
		o.value('urltest', _('URLTest'));
		for (let i in proxy_nodes)
			o.value(i, proxy_nodes[i]);
		o.default = 'same';
		o.depends({'routing_mode': /^((?!custom).)+$/, 'proxy_mode': /^((?!redirect$).)+$/});
		o.rmempty = false;
		o.retain = true;

		o = s.taboption('routing', hp.CBIStaticList, 'main_udp_urltest_nodes', _('URLTest nodes'),
			_('List of nodes to test.'));
		for (let i in proxy_nodes)
			o.value(i, proxy_nodes[i]);
		o.depends('main_udp_node', 'urltest');
		o.rmempty = false;

		o = s.taboption('routing', form.Value, 'main_udp_urltest_interval', _('Test interval'),
			_('The test interval in seconds.'));
		o.datatype = 'uinteger';
		o.placeholder = '300';
		o.default = '300';
		o.depends('main_udp_node', 'urltest');

		o = s.taboption('routing', form.Value, 'main_udp_urltest_tolerance', _('Test tolerance'),
			_('The test tolerance in milliseconds.'));
		o.datatype = 'uinteger';
		o.placeholder = '50';
		o.default = '50';
		o.depends('main_udp_node', 'urltest');

		o = s.taboption('routing', form.Value, 'dns_server', _('DNS server'),
			_('Support UDP, TCP, DoH, DoQ, DoT. TCP protocol will be used if not specified.'));
		o.value('wan', _('WAN DNS (read from interface)'));
		o.value('https://dns.cloudflare.com/dns-query', _('CloudFlare Public DNS (DoH)'));
		o.value('https://dns.google/dns-query', _('Google Public DNS (DoH)'));
		o.value('https://dns.quad9.net/dns-query', _('Quad9 Public DNS (DoH)'));
		o.value('https://dns.adguard-dns.com/dns-query', _('AdGuard Public DNS (DoH)'));
		o.value('https://dns.sb/dns-query', _('DNS.SB Public DNS (DoH)'));
		o.value('https://dns.opendns.com/dns-query', _('Cisco Public DNS (DoH)'));
		o.default = 'https://dns.quad9.net/dns-query';
		o.rmempty = false;
		o.depends({'routing_mode': 'custom', '!reverse': true});
		o.retain = true;
		o.validate = function(section_id, value) {
			value = String(value ?? '').trim();
			if (section_id && !['wan'].includes(value)) {
				if (!value)
					return _('Expecting: %s').format(_('non-empty value', 'homeproxy'));

				let ipv6_support = this.section.formvalue(section_id, 'ipv6_support');
				try {
					let url = new URL(value.includes('://') ? value.replace(/^.*:\/\//, 'http://') : 'http://' + value);
					if (stubValidator.apply('hostname', url.hostname))
						return true;
					else if (stubValidator.apply('ip4addr', url.hostname))
						return true;
					else if ((ipv6_support === '1') && stubValidator.apply('ip6addr', url.hostname.match(/^\[(.+)\]$/)?.[1]))
						return true;
					else
						return _('Expecting: %s').format(_('valid DNS server address'));
				} catch(e) {}

				if (!stubValidator.apply((ipv6_support === '1') ? 'ipaddr' : 'ip4addr', value))
					return _('Expecting: %s').format(_('valid DNS server address'));
			}

			return true;
		}

		o = s.taboption('routing', form.Value, 'china_dns_server', _('China DNS server'),
			_('The dns server for resolving China domains. Support UDP, TCP, DoH, DoQ, DoT.'));
		o.value('wan', _('WAN DNS (read from interface)'));
		o.value('https://doh-pure.onedns.net/dns-query', _('ThreatBook Public DNS (DoH)'));
		o.value('https://doh.pub/dns-query', _('Tencent Public DNS (DoH)'));
		o.value('https://dns.alidns.com/dns-query', _('AliYun Public DNS (DoH)'));
		o.depends('routing_mode', 'bypass_mainland_china');
		o.default = 'https://dns.alidns.com/dns-query';
		o.rmempty = false;
		o.retain = true;
		o.validate = function(section_id, value) {
			value = String(value ?? '').trim();
			if (section_id && !['wan'].includes(value)) {
				if (!value)
					return _('Expecting: %s').format(_('non-empty value', 'homeproxy'));

				try {
					let url = new URL(value.includes('://') ? value.replace(/^.*:\/\//, 'http://') : 'http://' + value);
					if (stubValidator.apply('hostname', url.hostname))
						return true;
					else if (stubValidator.apply('ip4addr', url.hostname))
						return true;
					else if (stubValidator.apply('ip6addr', url.hostname.match(/^\[(.+)\]$/)?.[1]))
						return true;
					else
						return _('Expecting: %s').format(_('valid DNS server address'));
				} catch(e) {}

				if (!stubValidator.apply('ipaddr', value))
					return _('Expecting: %s').format(_('valid DNS server address'));
			}

			return true;
		}

		o = s.taboption('routing', form.ListValue, 'routing_mode', _('Routing mode'));
		o.value('gfwlist', _('GFWList'));
		o.value('bypass_mainland_china', _('Bypass mainland China'));
		o.value('proxy_mainland_china', _('Only proxy mainland China'));
		o.value('custom', _('Custom routing'));
		o.value('global', _('Global'));
		o.default = 'bypass_mainland_china';
		o.rmempty = false;
		o.onchange = function(ev, section_id, value) {
			if (section_id && value === 'custom')
				this.map.save(null, true);
		}

		o = s.taboption('routing', form.Value, 'routing_port', _('Routing ports'),
			_('Specify target ports to be proxied. Multiple ports must be separated by commas.'));
		o.value('', _('All ports'));
		o.value('common', _('Common ports only (bypass P2P traffic)'));
		o.validate = function(section_id, value) {
			if (section_id && value && value !== 'common') {

				let ports = [];
				for (let i of value.split(',')) {
					if (!stubValidator.apply('port', i) && !stubValidator.apply('portrange', i))
						return _('Expecting: %s').format(_('valid port value'));
					if (ports.includes(i))
						return _('Port %s already exists!').format(i);
					ports = ports.concat(i);
				}
			}

			return true;
		}

		o = s.taboption('routing', form.ListValue, 'proxy_mode', _('Proxy mode'));
		/* eBPF 四种组合排在最前，默认第 1 种。由 sing-box 内核 eBPF inbound 直接
		   接管流量，无需 nftables redirect/tproxy 劫持。四种都同时启用 local 与
		   shared，故既能给 LAN 设备当透明代理网关，也让路由器本机走代理。
		   需要内核支持 eBPF（BPF_JIT/cgroup v2/BTF）且所用 sing-box 内核带
		   with_ebpf；不满足时请改回 Redirect 系列。 */
		o.value('ebpf_cgroup_shared_socket_assign',
			_('eBPF local(cgroup) + shared(socket_assign)'));
		o.value('ebpf_cgroup_shared_packet_rewrite',
			_('eBPF local(cgroup) + shared(packet_rewrite)'));
		o.value('ebpf_socket_assign_shared_socket_assign',
			_('eBPF local(socket_assign) + shared(socket_assign)'));
		o.value('ebpf_socket_assign_shared_packet_rewrite',
			_('eBPF local(socket_assign) + shared(packet_rewrite)'));
		o.value('redirect', _('Redirect TCP'));
		if (features.hp_has_tproxy)
			o.value('redirect_tproxy', _('Redirect TCP + TProxy UDP'));
		if (features.hp_has_ip_full && features.hp_has_tun) {
			o.value('redirect_tun', _('Redirect TCP + Tun UDP'));
			o.value('tun', _('Tun TCP/UDP'));
		} else {
			o.description = _('To enable Tun support, you need to install <code>ip-full</code> and <code>kmod-tun</code>');
		}
		/* 默认值必须按内核能力决定：只有内核带 `with_ebpf`（`sing-box version`
		   的 `Tags:` 行里出现它）时才默认 eBPF。旧内核（如 1.14.3-reF1nd_0.3.13）
		   缺这个 build tag，选中 eBPF 后内核会以
		   `FATAL initialize inbound[N]: eBPF inbound is not included in this build`
		   拒绝启动 —— 整个服务起不来、全屋断网（0.4.0 开发期实测踩过）。
		   内核支持时 eBPF 仍是默认项，符合「eBPF 优先」的产品意图。 */
		if (features.with_ebpf) {
			o.default = 'ebpf_cgroup_shared_socket_assign';
		} else {
			o.default = 'redirect_tproxy';
			o.description = _('eBPF modes need a sing-box core built with <code>with_ebpf</code>. The current core lacks it, so selecting an eBPF mode makes the service fail to start.');
		}
		o.rmempty = false;

		/* eBPF 的 local/shared 数据面已由上面所选模式决定，不再单独提供开关。
		   这里只保留一个跨模式通用的“跳过私有地址”开关。 */
		o = s.taboption('routing', form.Flag, 'ebpf_bypass_private',
			_('eBPF: bypass private addresses'),
			_('Skip LAN/private destination addresses in eBPF hijacking.'));
		o.default = o.enabled;
		o.rmempty = false;
		o.depends({'proxy_mode': /^(ebpf).+/});
		o.retain = true;

		o = s.taboption('routing', form.Flag, 'ipv6_support', _('IPv6 support'));
		o.default = o.enabled;
		o.rmempty = false;

		/* Custom routing settings start */
		/* Routing settings start */
		o = s.taboption('routing', form.SectionValue, '_routing', form.NamedSection, 'routing', 'homeproxy');
		o.depends('routing_mode', 'custom');

		ss = o.subsection;
		so = ss.option(form.ListValue, 'tcpip_stack', _('TCP/IP stack'),
			_('TCP/IP stack.'));
		if (features.with_gvisor) {
			so.value('mixed', _('Mixed'));
			so.value('gvisor', _('gVisor'));
		}
		so.value('system', _('System'));
		so.default = 'system';
		so.depends('homeproxy.config.proxy_mode', 'redirect_tun');
		so.depends('homeproxy.config.proxy_mode', 'tun');
		so.rmempty = false;
		so.retain = true;
		so.onchange = function(ev, section_id, value) {
			let desc = ev.target.nextElementSibling;
			if (value === 'mixed')
				desc.innerHTML = _('Mixed <code>system</code> TCP stack and <code>gVisor</code> UDP stack.')
			else if (value === 'gvisor')
				desc.innerHTML = _('Based on google/gvisor.');
			else if (value === 'system')
				desc.innerHTML = _('Less compatibility and sometimes better performance.');
		}

		so = ss.option(form.Value, 'udp_timeout', _('UDP NAT expiration time'),
			_('In seconds.'));
		so.datatype = 'uinteger';
		so.placeholder = '300';
		so.default = '300';
		so.depends('homeproxy.config.proxy_mode', 'redirect_tproxy');
		so.depends('homeproxy.config.proxy_mode', 'redirect_tun');
		so.depends('homeproxy.config.proxy_mode', 'tun');
		so.retain = true;

		so = ss.option(form.Flag, 'bypass_cn_traffic', _('Bypass CN traffic'),
			_('Bypass mainland China traffic via firewall rules by default.'));
		so.rmempty = false;

		so = ss.option(form.ListValue, 'domain_strategy', _('Domain strategy'),
			_('If set, the requested domain name will be resolved to IP before routing.'));
		for (let i in hp.dns_strategy)
			so.value(i, hp.dns_strategy[i]);

		so = ss.option(form.Flag, 'sniff_override', _('Override destination'),
			_('Override the connection destination address with the sniffed domain.'));
		so.default = so.enabled;
		so.rmempty = false;

		so = ss.option(form.Flag, 'quic_reject', _('Reject QUIC'),
			_('Reject QUIC and force clients to fall back to TCP.'));
		so.default = so.enabled;
		so.rmempty = false;

		/* 这一项其实是「整个插件的总开关」，却被放在「流量怎么走」的下拉里：
		   原来的文案 `Disable (the service)` 被读成「禁用漏网之鱼这条规则」，
		   而它的真实行为是 start_service 直接 return 1 —— 插件完全不运行、
		   所有路由规则一起失效。所以文案必须把动作和后果写到明面上，
		   并在说明里点破与「直连」的区别（想让未匹配的流量走直连要选直连）。 */
		so = ss.option(form.ListValue, 'default_outbound', _('Default outbound (fallback)'),
			_('Default outbound for connections not matched by any routing rules. Choosing "Stop the plugin" stops the service entirely — the plugin will not run and no routing rule takes effect. Pick "Direct" instead if you only want unmatched traffic to go out directly.'));
		so.load = function(section_id) {
			delete this.keylist;
			delete this.vallist;

			this.value('nil', _('Stop the plugin'));
			this.value('direct-out', _('Direct'));
			this.value('block-out', _('Block'));
			uci.sections(data[0], 'routing_node', (res) => {
				if (res.enabled === '1')
					this.value(res['.name'], res.label);
			});

			return this.super('load', section_id);
		}
		so.default = 'nil';
		so.rmempty = false;

		so = ss.option(form.ListValue, 'default_outbound_dns', _('Default outbound DNS'),
			_('Default DNS server for resolving domain name in the server address.'));
		so.load = function(section_id) {
			delete this.keylist;
			delete this.vallist;

			this.value('default-dns', _('Default DNS (issued by WAN)'));
			this.value('system-dns', _('System DNS (needed to resolve /etc/hosts and dnsmasq local names)'));
			uci.sections(data[0], 'dns_server', (res) => {
				if (res.enabled === '1')
					this.value(res['.name'], res.label);
			});

			return this.super('load', section_id);
		}
		so.default = 'default-dns';
		so.rmempty = false;

		o = s.taboption('routing', form.Flag, 'core_upx', _('Enable UPX compression'),
			_('When you click Save & Apply, download and install the UPX-compressed core if this option is checked, or the uncompressed core if it is unchecked. The switch happens even when the installed version is already current. The default is unchecked (uncompressed). If the download or installation fails, the current core is kept.'));
		o.default = o.disabled;
		o.rmempty = false;
		/* Routing settings end */

		/* Routing nodes start */
		s.tab('routing_node', _('Routing Nodes'));
		o = s.taboption('routing_node', form.SectionValue, '_routing_node', form.GridSection, 'routing_node');
		o.depends('routing_mode', 'custom');

		ss = o.subsection;
		ss.addremove = true;
		ss.rowcolors = true;
		ss.sortable = true;
		ss.nodescriptions = true;
		ss.modaltitle = L.bind(hp.loadModalTitle, this, _('Routing node'), _('Add a routing node'), data[0]);
		ss.sectiontitle = L.bind(hp.loadDefaultLabel, this, data[0]);
		/* 去掉 luci-base 额外插入的那列重复名称，名称列左移对齐 */
		hp.dedupeNameColumn(ss);
		/* 「启用」列移到名称列左侧 */
		hp.moveEnableColumn(ss);
		/* 序号列：放在最左侧（名称列之前），显示面板实际渲染顺序；
		   route.final 行会被强制置顶并标「置顶」，不参与拖动排序。 */
		hp.prependIndexColumn(ss, _('No.'));
		ss.renderSectionAdd = L.bind(hp.renderSectionAdd, this, ss, null,
			_('Will be used as the sing-box outbound tag and display name. Chinese is supported. It must be unique and must not contain slashes, "?", "#" or "%".'),
			_('Drag policy groups by their order number from top to bottom; the pinned one cannot be dragged. This determines the order of the panel cards.'));
		const policySectionAdd = ss.renderSectionAdd;
		ss.renderSectionAdd = function() {
			const el = policySectionAdd.apply(this, arguments),
			      input = el.querySelector('.cbi-section-create-row > .cbi-section-create-name');

			if (input) {
				input.placeholder = _('Name');
				input.setAttribute('aria-label', _('Name'));
			}

			return el;
		};

		/* 建议3：类型徽章列。urltest/selector 不再以英文术语裸露在表格里，
		   改为徽章显示（自动测速 / 手动选择）；urltest 的测速参数放在徽章
		   悬浮提示中。单节点包装则直接显示节点名。 */
		/* 建议1：当前节点 / 延迟列。渲染后从 sing-box Clash API
		   （GET /proxies）拉取运行时状态：沿 now 链解析实际出口节点并显示其
		   最近一次测速延迟。
		   这里以前只在 render 时拉一次 —— 只要那一次刚好碰上 sing-box 正在
		   重启（点「保存并应用」、切换节点、内核更新）或服务还没起来，整列就
		   被清空并且再也不会恢复，表现成「时不时整列空白」。现在改为：
		   轮询刷新 + 失败保留上次结果 + 未就绪时给占位符而不是留空白。 */
		const ROUTING_STATUS_SELECTOR = '.hp-rn-status[data-tag]';

		const applyRoutingProxies = function(container, proxies) {
			for (const span of container.querySelectorAll(ROUTING_STATUS_SELECTOR)) {
				/* 表格可能已经被重新渲染，写进脱离文档的旧节点没人看得见 */
				if (!span.isConnected)
					continue;

				const grp = proxies[span.getAttribute('data-tag')];

				if (!grp) {
					/* 服务未运行 / 该组未启用 / 刚启动还没注册出站：
					   有旧值就保留（标为过期态），没有就给占位符，不留空白。 */
					if (!span.textContent.trim() || span.textContent.trim() === '…') {
						span.textContent = '—';
						span.title = _('Service is not running or this policy group is disabled.');
					}

					span.classList.add('hp-rn-stale');
					continue;
				}

				span.classList.remove('hp-rn-stale');

				/* selector 嵌套策略组时沿 now 链取实际出口 */
				let cur = grp;

				for (let i = 0; cur && cur.now && proxies[cur.now] && i < 8; i++)
					cur = proxies[cur.now];

				const name = (cur && cur.name) || grp.now || '';

				/* direct-out / block-out 只是兜底出口（组内没有可用成员时退回
				   直连/拦截），不是真实节点；显示成 — 更直观（现场：空成员的
				   手册组当前节点列显示 "direct-out"）。 */
				if (name === 'direct-out' || name === 'block-out' || name === 'direct') {
					span.textContent = '—';
					span.title = _('No available node (falling back to direct).');
					continue;
				}

				if (!name) {
					if (!span.textContent.trim() || span.textContent.trim() === '…') {
						span.textContent = '—';
						span.title = _('Service is not running or this policy group is disabled.');
					}

					continue;
				}

				/* 最近一次测速延迟：优先 history，新版内核在 extra */
				let delay = null;
				const hist = (cur && cur.history) || [];

				if (hist.length)
					delay = hist[hist.length - 1].delay;
				else if (cur && cur.extra) {
					for (const key in cur.extra) {
						const h = cur.extra[key];

						if (h && h.length) {
							delay = h[h.length - 1].delay;
							break;
						}
					}
				}

				span.textContent = '';

				if (delay != null && delay > 0) {
					span.appendChild(document.createTextNode(name + ' · '));
					span.appendChild(E('span', { 'class': 'hp-rn-ms' }, String(delay) + ' ms'));
					span.title = name + ' · ' + delay + ' ms';
				}
				else {
					span.appendChild(document.createTextNode(name));
					span.title = name;
				}
			}
		};

		/* 拉一次 Clash API。失败时不清空已有内容，只把仍在转圈的「…」换成「—」。 */
		const refreshRoutingNodeStatus = function(container) {
			const api = getClashApiInfo(),
			      options = { headers: {}, cache: 'no-store' };

			if (api.secret)
				options.headers['Authorization'] = 'Bearer ' + api.secret;

			fetch(api.baseUrl + '/proxies', options)
				.then((res) => (res && res.ok) ? res.json() : Promise.reject(new Error('HTTP ' + (res && res.status))))
				.then((res) => applyRoutingProxies(container, (res && res.proxies) || {}))
				.catch(() => {
					for (const span of container.querySelectorAll(ROUTING_STATUS_SELECTOR)) {
						if (span.textContent.trim() !== '…')
							continue;

						span.textContent = '—';
						/* HTTPS 页面请求 http:// 的 API 端口会被浏览器按混合内容
						   直接拦掉，连请求都不会发出 —— 这种「全空」不是服务的问题，
						   必须给出可操作的提示，否则用户只会反复点刷新。 */
						span.title = (window.location.protocol === 'https:')
							? _('Cannot connect to the Clash API. LuCI is opened over HTTPS, so the browser blocks plain-HTTP requests to the API port; open LuCI over HTTP instead.')
							: _('Cannot connect to the Clash API. Check that the service is running and the API port is reachable.');
					}
				});
		};

		hp.appendTableColumns(ss, [
			{
				/* 该列显示「工作模式」徽章（自动选择 / 手动选择）；
				   固定成单个节点时直接显示节点名，所以表头不再叫「订阅机场」。 */
				header: _('Working mode'),
				renderCell: function(sid) {
					const node = uci.get(data[0], sid, 'node') || 'selector';

					if (node === 'urltest' || node === 'score' || node === 'selector') {
						const badge = E('span', {
							'class': 'hp-tag ' + ((node === 'urltest') ? 'hp-tag-auto' : (node === 'score') ? 'hp-tag-score' : 'hp-tag-manual')
						}, (node === 'urltest') ? _('Lowest latency') : (node === 'score') ? _('Auto score') : _('Manual select'));

						return badge;
					}

					return proxy_nodes[node] || node;
				}
			},
			{
				/* 该策略组实际用到的订阅机场。取三条来源的并集：
				   subscription_groups（按机场整包选）、subscription_nodes（按节点选，
				   反查所属机场）、以及自选节点（无机场，忽略）。 */
				header: _('Subscription airports'),
				renderCell: function(sid) {
					const node = uci.get(data[0], sid, 'node') || 'selector';

					if (node !== 'urltest' && node !== 'score' && node !== 'selector')
						return E('span', { 'class': 'hp-chip-empty' }, [ '—' ]);

					const names = [],
					      addName = function(name) {
						if (name && !names.includes(name))
							names.push(name);
					      };

					normalizeFormList(uci.get(data[0], sid, 'subscription_groups'))
						.forEach((hash) => addName(subscription_groups[hash] || _('Unnamed airport')));

					normalizeFormList(uci.get(data[0], sid, 'subscription_nodes'))
						.forEach((node_id) => addName(node_airports[node_id]));

					if (!names.length)
						return E('span', {
							'class': 'hp-chip-empty',
							'title': _('No subscription airport is selected.')
						}, [ '—' ]);

					/* 每行固定 5 个，超过换行（hp-chip-list-5） */
					return E('span', { 'class': 'hp-chip-list hp-chip-list-5' },
						names.map((name) => E('span', { 'class': 'hp-chip', 'title': name }, [ name ])));
				}
			},
			{
				/* 该策略组选中的「自建节点」（selected_nodes，手工挑的单个节点）；
				   无则显示 —。自动/手动/综合评分三种组都可能用到。 */
				header: _('Custom nodes'),
				renderCell: function(sid) {
					const node = uci.get(data[0], sid, 'node') || 'selector';

					if (node !== 'urltest' && node !== 'score' && node !== 'selector')
						return E('span', { 'class': 'hp-chip-empty' }, [ '—' ]);

					const names = normalizeFormList(uci.get(data[0], sid, 'selected_nodes'))
						.map((id) => proxy_nodes[id] || id)
						.filter((name) => name);

					if (!names.length)
						return E('span', {
							'class': 'hp-chip-empty',
							'title': _('No custom node is selected.')
						}, [ '—' ]);

					return E('span', { 'class': 'hp-chip-list hp-chip-list-5' },
						names.map((name) => E('span', { 'class': 'hp-chip', 'title': name }, [ name ])));
				}
			},
			{
				/* 手动选择组可以把别的策略组挂成下级节点（policy_nodes），
				   顺序就是勾选顺序——内核按这个顺序构建 selector 的 outbounds。
				   自动选择组与单节点包装没有这一项。 */
				header: _('Policy nodes'),
				renderCell: function(sid) {
					const node = uci.get(data[0], sid, 'node') || 'selector';

					/* score/urltest 同样支持 policy_nodes（生成器会合并成员），
					   显示条件必须与订阅机场/自建节点列一致，否则综合评分组
					   勾选的策略组在表格里永远显示 —（现场：亚洲自动）。 */
					if (node !== 'urltest' && node !== 'score' && node !== 'selector')
						return E('span', { 'class': 'hp-chip-empty' }, [ '—' ]);

					const names = normalizeFormList(uci.get(data[0], sid, 'policy_nodes'))
						.map((id) => routing_groups[id] || _('Unknown policy node'));

					if (!names.length)
						return E('span', {
							'class': 'hp-chip-empty',
							'title': _('No policy node is selected.')
						}, [ '—' ]);

					/* 每行固定 5 个，超过换行（hp-chip-list-5） */
					return E('span', { 'class': 'hp-chip-list hp-chip-list-5' },
						names.map((name) => E('span', { 'class': 'hp-chip hp-chip-policy', 'title': name }, [ name ])));
				}
			},
			{
				header: _('Current node / Latency'),
				renderCell: function(sid) {
					/* 与 generate_client.uc 的 outbound tag 规则保持一致 */
					const label = uci.get(data[0], sid, 'label') || sid,
					      tag = String(label).trim()
							.replace(/[\r\n\t]+/g, ' ')
							.replace(/[\/\\?#%]+/g, '-')
							.replace(/\s+/g, ' ');

					return E('span', { 'class': 'hp-rn-status', 'data-tag': tag }, [ '…' ]);
				}
			},
			{
				/* 默认成员（selector_default）：手动选择组的初始选中成员；未设置时
				   sing-box 用成员列表第一个。只对手动选择组有意义，其余显示 —。 */
				header: _('Default member'),
				renderCell: function(sid) {
					const node = uci.get(data[0], sid, 'node') || 'selector';

					if (node !== 'selector')
						return E('span', {
							'class': 'hp-rn-out hp-rn-out-na',
							'title': _('Only manual select uses a default member.')
						}, [ '—' ]);

					const def = uci.get(data[0], sid, 'selector_default') || '';

					if (!def)
						return E('span', {
							'class': 'hp-rn-out hp-rn-out-direct',
							'title': _('Default member is None (uses the first member).')
						}, [ _('None') ]);

					let label = proxy_nodes[def] || def;
					uci.sections(data[0], 'routing_node', (res) => {
						if (res['.name'] === def)
							label = res.label || def;
					});

					return E('span', { 'class': 'hp-rn-out', 'title': label }, [ label ]);
				}
			}
		]);

		const routingNodeOrigRenderContents = ss.renderContents;

		/* 策略组排序：route.final（默认出口）强制置顶且不可拖动，其余行可
		   拖动手柄（操作列里的 ☰）重排；序号列显示面板实际顺序（final 恒为 1）。

		   注意 luci 的拖拽/触屏排序（form.js handleDrop / handleTouchEnd）只做
		   insertBefore + uci.move，**不会重绘表格**，并且会 stopPropagation，
		   所以不能靠 drop 事件回调补救；这里用 MutationObserver 盯 tbody 的
		   子节点变化，在排序落盘后再应用一次「置顶 + 重编号」。 */
		/* 「置顶」徽章：贴在名称格内、名称文字之后。
		   名称格在两种 luci-base 上都是 td.cbi-section-table-titles——
		   25.12 由内核渲染，24.10 由 hp.moveEnableColumn 用 tr[data-title]
		   补出来，因此这里不需要区分版本。找不到名称格时退回到操作列，
		   保证徽章一定可见。 */
		const addPinBadge = function(row) {
			if (row.querySelector('.hp-pin-badge'))
				return;

			const nameTd = row.querySelector('td.cbi-section-table-titles')
				|| row.querySelector('td.cbi-value-field[data-title]')
				|| row.querySelector('td.cbi-section-actions');

			if (!nameTd)
				return;

			nameTd.appendChild(E('span', {
				'class': 'hp-pin-badge',
				'title': _('Default outbound (route.final): always pinned to the top of the panel and cannot be reordered here.')
			}, _('Pinned')));
		};

		/* 封禁 final 行的拖动，两层保险：
		   ① 手柄本体克隆替换——luci 的 dragstart / touchmove / touchend 是
		      addEventListener 挂在手柄节点上的，克隆换掉原节点即连带剥离；
		      置顶行不保留灰色手柄，而是直接 display:none 把拖动按钮藏掉，
		      界面上彻底看不到 ☰，更直观；
		   ② tbody 捕获阶段拦截 dragstart / touchmove——即使某些主题把拖拽
		      监听器改挂在行或容器上，也会在这里被 preventDefault 掐断。 */
		const lockFinalRow = function(row, tbody) {
			row.dataset.hpPin = '1';
			row.setAttribute('draggable', 'false');

			const handle = row.querySelector('.drag-handle');

			if (handle && handle.dataset.hpDead !== '1') {
				const dead = handle.cloneNode(true);

				dead.dataset.hpDead = '1';
				dead.setAttribute('draggable', 'false');
				dead.setAttribute('aria-hidden', 'true');
				dead.setAttribute('title', _('Default outbound (route.final): always pinned to the top of the panel and cannot be reordered here.'));
				/* 直接隐藏拖动按钮，而非仅置灰 */
				dead.style.display = 'none';

				/* replaceChild 兼容老浏览器（replaceWith 在旧内核 WebView 上可能缺失） */
				if (handle.parentNode)
					handle.parentNode.replaceChild(dead, handle);
			}

			if (!tbody.dataset.hpPinGuard) {
				tbody.dataset.hpPinGuard = '1';

				const blockDrag = function(ev) {
					const t = ev.target,
					      tr = (t && t.closest) ? t.closest('tr[data-sid]') : null;

					if (tr && tr.dataset.hpPin === '1') {
						ev.preventDefault();
						ev.stopPropagation();
					}
				};

				tbody.addEventListener('dragstart', blockDrag, true);
				tbody.addEventListener('touchmove', blockDrag, { capture: true, passive: false });
			}
		};

		const pinFinalRoutingNode = function(el) {
			try {
				const tbody = el.querySelector('tbody.cbi-section-tbody') || el.querySelector('tbody');

				if (!tbody)
					return;

				/* route.final = routing.default_outbound 指向的 routing_node sid；
				   段名是 'routing'（见 generate_client.uc 的 uciroutingsetting），
				   不是 'routing_setting'——写错会让 uci.get 返回空、整个置顶逻辑失效。
				   nil / direct-out / block-out 不是策略组，无需置顶。 */
				const finalSid = uci.get(data[0], 'routing', 'default_outbound') || '';

				if (!finalSid || [ 'nil', 'direct-out', 'block-out' ].includes(finalSid))
					return;

				/* 数据行：真实配置段（跳过空表占位行） */
				const dataRows = function() {
					return Array.prototype.filter.call(
						tbody.querySelectorAll('tr'),
						(tr) => tr.hasAttribute('data-sid') && !tr.classList.contains('placeholder'));
				};

				let rows = dataRows();

				if (!rows.length)
					return;

				const finalRow = rows.find((tr) => tr.getAttribute('data-sid') === finalSid);

				if (!finalRow)
					return;

				/* 强制置顶：把 final 行移到 tbody 第一行 */
				if (tbody.firstElementChild !== finalRow)
					tbody.insertBefore(finalRow, tbody.firstElementChild);

				/* 按显示顺序重编号 序号 列（显示顺序 = 面板顺序，final 恒为 1） */
				let idx = 0,
				    stripe = 0;

				for (const tr of dataRows()) {
					idx++;

					/* 默认出口改成别的组后，清掉旧行的封禁标记，
					   避免它继续被捕获阶段的 dragstart 拦截 */
					if (tr !== finalRow && tr.dataset.hpPin === '1')
						delete tr.dataset.hpPin;

					const cell = tr.querySelector('td.hp-index-cell');

					if (cell && cell.textContent !== String(idx))
						cell.textContent = String(idx);

					/* 置顶搬运后重排斑马纹，避免相邻两行同色 */
					tr.classList.remove('cbi-rowstyle-1', 'cbi-rowstyle-2');
					tr.classList.add((stripe % 2 === 0) ? 'cbi-rowstyle-1' : 'cbi-rowstyle-2');
					stripe++;
				}

				/* 名称后面标「置顶」，并封禁该行的拖动手柄 */
				addPinBadge(finalRow);
				lockFinalRow(finalRow, tbody);
			}
			catch (e) {}
		};

		/* 排序落盘后（DOM 已被 luci 直接搬动、不会重绘）重新置顶并重编号。 */
		const watchRoutingNodeOrder = function(el) {
			try {
				const tbody = el.querySelector('tbody.cbi-section-tbody') || el.querySelector('tbody');

				if (!tbody || typeof MutationObserver === 'undefined')
					return;

				let queued = false;

				const observer = new MutationObserver(function() {
					/* 表格被替换后自毁，避免观察器一直持有已废弃的节点 */
					if (!tbody.isConnected) {
						observer.disconnect();
						return;
					}

					if (queued)
						return;

					queued = true;

					setTimeout(function() {
						queued = false;
						pinFinalRoutingNode(el);
					}, 0);
				});

				observer.observe(tbody, { childList: true });
			}
			catch (e) {}
		};

		ss.renderContents = function() {
			const el = routingNodeOrigRenderContents.apply(this, arguments);

			pinFinalRoutingNode(el);
			watchRoutingNodeOrder(el);
			refreshRoutingNodeStatus(el);

			/* 5 秒轮询一次。原先只在 render 时拉一次，任何一次失败都会让整列
			   永久空白；轮询让 sing-box 重启完成后自动补上。
			   hp.pollAdd 按 key 替换旧回调，反复重渲染不会叠加请求；表格被替换
			   后（离开该页或重新渲染）旧回调自行注销。 */
			hp.pollAdd('routing-node-status', function() {
				if (!el.isConnected) {
					/* 延后一拍再注销：LuCI 的 poll 是遍历数组逐个调用回调，
					   在当前回调里 splice 掉自己会让「后面那个回调」这一轮被跳过。 */
					setTimeout(function() {
						hp.pollRemove('routing-node-status');
					}, 0);

					return;
				}

				/* 标签页在后台时不拉：/proxies 在节点多时有几百 KB，
				   没人看的时候没必要每 5 秒下一次。 */
				if (document.hidden)
					return;

				refreshRoutingNodeStatus(el);
			}, 5);

			return el;
		};

		so = ss.option(form.Value, 'label', _('Label'),
			_('Will be used as the sing-box outbound tag and display name. Chinese is supported. It must be unique and must not contain slashes, "?", "#" or "%".'));
		so.load = L.bind(hp.loadDefaultLabel, this, data[0]);
		so.validate = function(section_id, value) {
			let r = hp.validateUniqueValue(data[0], 'routing_node', 'label', section_id, value);
			if (r !== true)
				return r;

			return hp.validateOutboundTag(section_id, value);
		};
		so.modalonly = true;

		so = ss.option(form.Flag, 'enabled', _('Enable'));
		so.default = so.enabled;
		so.rmempty = false;
		so.editable = true;

		/* 这个下拉框既选策略组的工作模式（自动测速 / 手动切换），
		   也能直接固定成某一个节点，所以标签用「工作模式」而不是「节点」。 */
		so = ss.option(form.ListValue, 'node', _('Working mode'),
			_('Auto select picks the lowest-latency node; manual select can be switched at runtime; picking a single node uses only that node.'));
		so.value('urltest', _('Auto select (lowest latency)'));
		so.value('score', _('Auto select (comprehensive score)'));
		so.value('selector', _('Manual select'));
		for (let i in proxy_nodes)
			so.value(i, proxy_nodes[i]);
		so.default = 'selector';
		so.rmempty = false;
		/* 类型在表格末尾以徽章列展示（建议3），行内不再重复显示英文术语 */
		so.modalonly = true;
		so.formvalue = function(section_id) {
			let widget = this.getUIElement(section_id),
			    cbid = this.cbid(section_id),
			    overlay = document.getElementById('modal_overlay'),
			    input = null;

			if (overlay)
				for (let el of overlay.querySelectorAll('input, select'))
					if (el.id === cbid || el.name === cbid) {
						input = el;
						break;
					}

			return widget?.getValue() ||
				input?.value ||
				uci.get(data[0], section_id, 'node') ||
				this.default ||
				'selector';
		}
		so.validate = function(section_id, value) {
			value = value || this.formvalue(section_id);

			let result = hp.validateUniqueValue(data[0], 'routing_node', 'node', section_id, value);
			if (result !== true)
				return result;

			if (section_id && (value === 'urltest' || value === 'score' || value === 'selector')) {
				/* 同时参考「表单当前值」和「已保存的 uci 值」：多选控件在
				   某些渲染路径下 formvalue 可能取不到未提交的选择，只读
				   formvalue 会把已勾选的组误判为空并标红（237 现场）。 */
				const readList = (opt) => {
					let v = this.section.formvalue(section_id, opt);
					let list = normalizeFormList(v);
					if (!list.length)
						list = normalizeFormList(uci.get(data[0], section_id, opt));
					return list;
				};

				let groups = readList('subscription_groups'),
				    subscription_nodes = readList('subscription_nodes'),
				    selected = readList('selected_nodes'),
				    policy_nodes = readList('policy_nodes');

				if (!groups.length && !subscription_nodes.length && !selected.length && !policy_nodes.length)
					return _('Please select at least one member: Subscription airports / Subscription nodes / Custom nodes / Policy nodes.');
			}

			return true;
		}

		so = ss.option(form.ListValue, 'domain_resolver', _('Domain resolver'),
			_('For resolving domain name in the server address.'));
		so.load = function(section_id) {
			delete this.keylist;
			delete this.vallist;

			this.value('', _('Default'));
			this.value('default-dns', _('Default DNS (issued by WAN)'));
			this.value('system-dns', _('System DNS (needed to resolve /etc/hosts and dnsmasq local names)'));
			uci.sections(data[0], 'dns_server', (res) => {
				if (res.enabled === '1')
					this.value(res['.name'], res.label);
			});

			return this.super('load', section_id);
		}
		so.depends('node', /^((?!(urltest|score|selector)$).)+$/);
		so.modalonly = true;

		so = ss.option(form.ListValue, 'domain_strategy', _('Domain strategy'),
			_('The domain strategy for resolving the domain name in the address.'));
		for (let i in hp.dns_strategy)
			so.value(i, hp.dns_strategy[i]);
		so.depends('node', /^((?!(urltest|score|selector)$).)+$/);
		so.modalonly = true;

		so = ss.option(widgets.DeviceSelect, 'bind_interface', _('Bind interface'),
			_('The network interface to bind to.'));
		so.multiple = false;
		so.noaliases = true;
		so.depends({'outbound': '', 'node': /^((?!(urltest|score|selector)$).)+$/});
		so.modalonly = true;

		so = ss.option(form.ListValue, 'outbound', _('Outbound'),
			_('The tag of the upstream outbound.<br/>Other dial fields will be ignored when enabled.'));
		so.load = function(section_id) {
			delete this.keylist;
			delete this.vallist;

			this.value('', _('Direct'));
			uci.sections(data[0], 'routing_node', (res) => {
				if (res['.name'] !== section_id && res.enabled === '1')
					this.value(res['.name'], res.label);
			});

			return this.super('load', section_id);
		}
		so.validate = function(section_id, value) {
			if (section_id && value) {
				let node = this.section.formvalue(section_id, 'node');

				let conflict = false;
				uci.sections(data[0], 'routing_node', (res) => {
					if (res['.name'] !== section_id) {
						if (res.outbound === section_id && res['.name'] == value)
							conflict = true;
						/* 三种策略组（urltest/selector/**score**）都可能通过
						   subscription_nodes / selected_nodes 引用别的组；score
						   也要查，否则「综合评分组引用自身」这类环检测不到
						   （生成器 expand_policy_sections 有 depth<4 兜底，
						   但 UI 侧应尽早拦下并提示，之前漏了 score）。 */
						else if (['urltest', 'selector', 'score'].includes(res.node) &&
						         normalizeFormList(res.urltest_nodes).includes(node) && res['.name'] == value)
							conflict = true;
						else if (['urltest', 'selector', 'score'].includes(res.node) &&
						         normalizeFormList(res.subscription_nodes).includes(node) && res['.name'] == value)
							conflict = true;
						else if (['urltest', 'selector', 'score'].includes(res.node) &&
						         normalizeFormList(res.selected_nodes).includes(node) && res['.name'] == value)
							conflict = true;
					}
				});
				if (conflict)
					return _('Recursive outbound detected!');
			}

			return true;
		}
		so.depends('node', /^((?!(urltest|score|selector)$).)+$/);
		so.editable = true;
		/* 出站节点只在单节点包装时生效（点击下拉菜单手动选），
		   策略组表格里显示这列对多数人含义不明，改为仅在弹窗中展示。 */
		so.modalonly = true;

		so = ss.option(hp.CBIMultiValue, 'subscription_groups', _('Subscription airports'));
		so.load = function(section_id) {
			delete this.keylist;
			delete this.vallist;
			for (let hash in subscription_groups)
				this.value(hash, subscription_groups[hash]);
			return this.super('load', section_id);
		}
		/* display_size：让预览区显示全部「已选中」项（默认只显示 3 个 + ···）。
		   用原生 display_items 参数，不加自定义 CSS —— 未选中的项由 LuCI
		   原生 display:none 保持隐藏。 */
		so.display_size = 99;
		so.wrap_items = true;
		so.depends('node', 'urltest');
		so.depends('node', 'score');
		so.depends('node', 'selector');
		so.rmempty = true;
		so.modalonly = true;

		so = ss.option(hp.CBIMultiValue, 'subscription_nodes', _('Subscription nodes'),
			_('List of nodes from subscriptions.'));
		so.load = function(section_id) {
			delete this.keylist;
			delete this.vallist;
			uci.sections(data[0], 'node', (res) => {
				if (res.grouphash)
					this.value(res['.name'], proxy_nodes[res['.name']]);
			});
			return this.super('load', section_id);
		}
		so.display_size = 99;
		so.wrap_items = true;
		so.depends('node', 'urltest');
		so.depends('node', 'score');
		so.depends('node', 'selector');
		so.rmempty = true;
		so.modalonly = true;

		so = ss.option(hp.CBIMultiValue, 'selected_nodes', _('Custom nodes'));
		so.load = function(section_id) {
			delete this.keylist;
			delete this.vallist;
			uci.sections(data[0], 'node', (res) => {
				if (!res.grouphash)
					this.value(res['.name'], proxy_nodes[res['.name']]);
			});
			return this.super('load', section_id);
		}
		so.display_size = 99;
		so.wrap_items = true;
		so.depends('node', 'urltest');
		so.depends('node', 'score');
		so.depends('node', 'selector');
		so.rmempty = true;
		so.modalonly = true;

		so = ss.option(form.ListValue, 'filter_nodes', _('Filter nodes'),
			_('Drop/keep specific nodes from outbounds.'));
		so.value('disabled', _('Disable'));
		so.value('blacklist', _('Blacklist mode'));
		so.value('whitelist', _('Whitelist mode'));
		so.default = 'disabled';
		so.rmempty = false;
		so.depends('node', 'urltest');
		so.depends('node', 'score');
		so.depends('node', 'selector');
		so.modalonly = true;

		so = ss.option(form.DynamicList, 'filter_keywords', _('Filter keywords'),
			_('Drop/keep nodes that contain the specific keywords. <a target="_blank" href="https://developer.mozilla.org/en-US/docs/Web/JavaScript/Guide/Regular_Expressions">Regex</a> is supported.'));
		so.validate = function(section_id, value) {
			let items = (typeof(value) === 'string') ? [ value ] : (Array.isArray(value) ? value : []);
			for (let item of items) {
				let s = (item ?? '').toString();
				if (!s)
					continue;
				try { new RegExp(s); }
				catch (e) { return _('Invalid regular expression in filter keywords'); }
			}
			return true;
		};
		so.depends({ 'node': /^(urltest|score|selector)$/, 'filter_nodes': /^(blacklist|whitelist)$/ });
		so.modalonly = true;

		so = ss.option(hp.CBIMultiValue, 'policy_nodes', _('Policy nodes'),
			_('List of policy groups. The ticking order decides the display order of group members in the panel; for manual select, when the default member is None, the first group member is used.'));
		so.load = function(section_id) {
			delete this.keylist;
			delete this.vallist;

			uci.sections(data[0], 'routing_node', (res) => {
				if (res['.name'] !== section_id && res.enabled === '1' && ['urltest', 'score', 'selector'].includes(res.node))
					this.value(res['.name'], res.label || res['.name']);
			});

			return this.super('load', section_id);
		}
		so.display_size = 99;
		so.wrap_items = true;
		so.validate = function(section_id, value) {
			if (normalizeFormList(value).includes(section_id))
				return _('Recursive outbound detected!');

			return true;
		}
		/* 三种工作模式都可挂策略组成员（urltest/score 挂的组参与自动选择，
		   selector 挂的组为手动成员）。已选值全部平铺、超出换行显示
		   （默认控件只显示 3 个 + ··· 折叠）。 */
		so.depends('node', 'urltest');
		so.depends('node', 'score');
		so.depends('node', 'selector');
		so.rmempty = true;
		so.modalonly = true;

		/* 「默认成员」：**只对手动选择组（selector）有意义**——综合评分组
		   不设 default，初始选中由评分器第一轮实测后 PUT 写入；urltest 由
		   内核自选。所以下面的 depends 只挂在 'selector' 上（L2140），别
		   因为「综合评分组也能看到这个框」而误加 'score'。 */
		so = ss.option(form.ListValue, 'selector_default', _('Default member'),
			_('The initial member for manual select; empty means the first member.'));
		so.load = function(section_id) {
			delete this.keylist;
			delete this.vallist;

			let groups = normalizeFormList(this.section.formvalue(section_id, 'subscription_groups')),
			    subscription_nodes = normalizeFormList(this.section.formvalue(section_id, 'subscription_nodes')),
			    selected = normalizeFormList(this.section.formvalue(section_id, 'selected_nodes')),
			    policy_nodes = normalizeFormList(this.section.formvalue(section_id, 'policy_nodes')),
			    filter_mode = this.section.formvalue(section_id, 'filter_nodes'),
			    filter_keywords = normalizeFormList(this.section.formvalue(section_id, 'filter_keywords'));

			this.value('', _('None'));
			for (let node of collectSelectedRoutingNodes(groups, subscription_nodes, selected, policy_nodes, section_id, filter_mode, filter_keywords))
				this.value(node, proxy_nodes[node] || routing_groups[node]);

			return this.super('load', section_id);
		}
		so.validate = function(section_id, value) {
			if (!value)
				return true;

			let groups = normalizeFormList(this.section.formvalue(section_id, 'subscription_groups')),
			    subscription_nodes = normalizeFormList(this.section.formvalue(section_id, 'subscription_nodes')),
			    selected = normalizeFormList(this.section.formvalue(section_id, 'selected_nodes')),
			    policy_nodes = normalizeFormList(this.section.formvalue(section_id, 'policy_nodes')),
			    filter_mode = this.section.formvalue(section_id, 'filter_nodes'),
			    filter_keywords = normalizeFormList(this.section.formvalue(section_id, 'filter_keywords'));

			if (!collectSelectedRoutingNodes(groups, subscription_nodes, selected, policy_nodes, section_id, filter_mode, filter_keywords).includes(value))
				return _('Invalid node');

			return true;
		}
		so.depends('node', 'selector');
		so.modalonly = true;

		so = ss.option(form.Flag, 'selector_interrupt_exist_connections', _('Interrupt existing connections'),
			_('Interrupt existing connections when the selected outbound has changed.'));
		so.depends('node', 'selector');
		so.modalonly = true;

		/* ① 显式故障兜底（对齐 honk 的 final）：综合评分组**全部成员**都探测
		   不可用时怎么办。默认 keep = 维持现状、绝不偷偷直连（避免流量泄漏，
		   honk 的 final 默认也是「不兜底」）。direct = 切直连；block = 全阻断；
		   也可选另一个策略组兜底。选中后生成器会把该目标作为 selector 成员下发，
		   评分器在全组故障时 PUT 过去。 */
		so = ss.option(form.ListValue, 'score_fallback', _('Fallback when all nodes fail'),
			_('What a score-based group should do when every member is unreachable. "Keep current" never falls back to direct (no traffic leak).'));
		so.load = function(section_id) {
			delete this.keylist;
			delete this.vallist;
			this.value('keep', _('Keep current (no fallback)'));
			this.value('direct', _('Direct connection'));
			this.value('block', _('Block traffic'));
			uci.sections(data[0], 'routing_node', (res) => {
				if (res['.name'] !== section_id && res.enabled === '1' && ['urltest', 'score', 'selector'].includes(res.node))
					this.value(res['.name'], res.label || res['.name']);
			});
			return this.super('load', section_id);
		}
		so.default = 'keep';
		so.rmempty = false;
		so.depends('node', 'score');
		so.modalonly = true;

		so = ss.option(form.Value, 'urltest_url', _('Test URL'),
			_('The URL to test.'));
		/* 默认探测地址用 cp.cloudflare.com 的 generate_204（2026-12-06 二次定稿）：
		   全球 CDN、国内可达、延迟稳定。不要用 www.gstatic.com（在本项目
		   china_list 直连域名表里）或 www.google.com（国内直连不稳，会把可用
		   节点判成不可用）。score_nodes.uc / urltest 出站默认值也统一到这条。 */
		so.placeholder = 'https://cp.cloudflare.com/generate_204';
		so.default = 'https://cp.cloudflare.com/generate_204';
		so.validate = function(section_id, value) {
			if (section_id && value) {
				try {
					let url = new URL(value);
					if (!url.hostname)
						return _('Expecting: %s').format(_('valid URL'));
				}
				catch(e) {
					return _('Expecting: %s').format(_('valid URL'));
				}
			}

			return true;
		}
		so.depends('node', 'urltest');
		so.modalonly = true;

		so = ss.option(form.Value, 'urltest_interval', _('Test interval'),
			_('The test interval in seconds.'));
		so.datatype = 'uinteger';
		so.placeholder = '300';
		so.default = '300';
		so.validate = function(section_id, value) {
			if (section_id && value) {
				let idle_timeout = this.section.formvalue(section_id, 'idle_timeout') || '1800';
				if (parseInt(value) > parseInt(idle_timeout))
					return _('Test interval must be less or equal than idle timeout.');
			}

			return true;
		}
		so.depends('node', 'urltest');
		so.modalonly = true;

		so = ss.option(form.Value, 'urltest_tolerance', _('Test tolerance'),
			_('The test tolerance in milliseconds.'));
		so.datatype = 'uinteger';
		so.placeholder = '50';
		so.default = '50';
		so.depends('node', 'urltest');
		so.modalonly = true;

		so = ss.option(form.Value, 'urltest_idle_timeout', _('Idle timeout'),
			_('The idle timeout in seconds.'));
		so.datatype = 'uinteger';
		so.placeholder = '1800';
		so.default = '1800';
		so.depends('node', 'urltest');
		so.modalonly = true;

		so = ss.option(form.Flag, 'urltest_interrupt_exist_connections', _('Interrupt existing connections'),
			_('Interrupt existing connections when the selected outbound has changed.'));
		so.depends('node', 'urltest');
		so.modalonly = true;
		/* Routing nodes end */

		/* Routing rules start */
		s.tab('routing_rule', _('Routing Rules'));
		o = s.taboption('routing_rule', form.SectionValue, '_routing_rule', form.GridSection, 'routing_rule');
		o.depends('routing_mode', 'custom');

		ss = o.subsection;
		ss.addremove = true;
		ss.rowcolors = true;
		ss.sortable = true;
		ss.nodescriptions = true;
		ss.modaltitle = L.bind(hp.loadModalTitle, this, _('Routing rule'), _('Add a routing rule'), data[0]);
		ss.sectiontitle = L.bind(hp.loadDefaultLabel, this, data[0]);
		/* 去掉 luci-base 额外插入的那列重复名称，见 hp.dedupeNameColumn */
		hp.dedupeNameColumn(ss);
		/* 「启用」列移到名称列左侧 */
		hp.moveEnableColumn(ss);
		/* 建议4：名称列左侧显示序号列（列头「序号」）；添加框上方说明匹配顺序 */
		hp.prependIndexColumn(ss, _('Sequence'));
		ss.renderSectionAdd = L.bind(hp.renderSectionAdd, this, ss, null,
			_('Used as the displayed routing rule name. Chinese is supported. It must be unique.'),
			_('Rules are matched by sequence number from top to bottom; matching stops at the first hit.'));
		/* 建议6：表格末尾以 chip 标签直观显示本条规则引用的规则集 */
		hp.appendTableColumns(ss, [{
			header: _('Rule set'),
			renderCell: function(sid) {
				let values = normalizeFormList(uci.get(data[0], sid, 'rule_set'));

				if (!values.length)
					return '—';

				let labels = {};

				uci.sections(data[0], 'ruleset', (res) => {
					labels[res['.name']] = res.tag || res.label || res['.name'];
				});

				return E('span', { 'class': 'hp-chips' },
					values.map((v) => E('span', { 'class': 'hp-chip' }, labels[v] || v)));
			}
		}]);

		ss.tab('field_other', _('Other fields'));
		ss.tab('field_host', _('Host/IP fields'));
		ss.tab('field_port', _('Port fields'));
		ss.tab('fields_process', _('Process fields'));

		so = ss.taboption('field_other', form.Value, 'label', _('Label'));
		so.load = L.bind(hp.loadDefaultLabel, this, data[0]);
		so.validate = L.bind(hp.validateUniqueValue, this, data[0], 'routing_rule', 'label');
		so.modalonly = true;

		so = ss.taboption('field_other', form.Flag, 'enabled', _('Enable'));
		so.default = so.enabled;
		so.rmempty = false;
		so.editable = true;

		so = ss.taboption('field_other', form.ListValue, 'mode', _('Mode'),
			_('In default mode, rule fields are matched by category. Any condition in the same category can match, while different categories must match at the same time. Rule sets are merged into the rule for matching and are not treated as separate sub-rules.'));
		so.value('default', _('Default'));
		so.default = 'default';
		so.rmempty = false;
		so.readonly = true;

		so = ss.taboption('field_other', form.ListValue, 'ip_version', _('IP version'),
			_('4 or 6. Not limited if empty.'));
		so.value('4', _('IPv4'));
		so.value('6', _('IPv6'));
		so.value('', _('Both'));
		so.modalonly = true;

		so = ss.taboption('field_other', form.MultiValue, 'protocol', _('Protocol'),
			_('Sniffed protocol, see <a target="_blank" href="https://sing-box.sagernet.org/configuration/route/sniff/">Sniff</a> for details.'));
		so.value('bittorrent', _('BitTorrent'));
		so.value('dns', _('DNS'));
		so.value('dtls', _('DTLS'));
		so.value('http', _('HTTP'));
		so.value('quic', _('QUIC'));
		so.value('rdp', _('RDP'));
		so.value('ssh', _('SSH'));
		so.value('stun', _('STUN'));
		so.value('tls', _('TLS'));

		so = ss.taboption('field_other', form.Value, 'client', _('Client'),
			_('Sniffed client type (QUIC client type or SSH client name).'));
		so.value('chromium', _('Chromium / Cronet'));
		so.value('firefox', _('Firefox / uquic firefox'));
		so.value('quic-go', _('quic-go / uquic chrome'));
		so.value('safari', _('Safari / Apple Network API'));
		so.depends('protocol', 'quic');
		so.depends('protocol', 'ssh');
		so.modalonly = true;

		so = ss.taboption('field_other', form.ListValue, 'network', _('Network'));
		so.value('tcp', _('TCP'));
		so.value('udp', _('UDP'));
		so.value('', _('Both'));

		so = ss.taboption('field_other', form.DynamicList, 'user', _('User'),
			_('Match user name.'));
		so.modalonly = true;

		so = ss.taboption('field_other', hp.CBIMultiValue, 'rule_set', _('Rule set'),
			_('Match rule set.'));
		uci.sections(data[0], 'ruleset', (res) => {
			if (res.enabled === '1')
				so.value(res['.name'], res.tag || res.label);
		});
		so.modalonly = true;

		so = ss.taboption('field_other', form.Flag, 'rule_set_ip_cidr_match_source', _('Rule set IP CIDR as source IP'),
			_('Make IP CIDR in rule set used to match the source IP.'));
		so.modalonly = true;

		so = ss.taboption('field_other', form.Flag, 'invert', _('Invert'),
			_('Invert match result.'));
		so.modalonly = true;

		so = ss.taboption('field_other', form.ListValue, 'action', _('Action'));
		so.value('route', _('Route'));
		so.value('route-options', _('Route options'));
		so.value('reject', _('Reject'));
		so.value('resolve', _('Resolve'));
		so.default = 'route';
		so.rmempty = false;
		so.editable = true;

		so = ss.taboption('field_other', form.ListValue, 'outbound', _('Outbound'),
			_('Tag of the target outbound.'));
		so.load = function(section_id) {
			delete this.keylist;
			delete this.vallist;

			this.value('direct-out', _('Direct'));
			uci.sections(data[0], 'routing_node', (res) => {
				if (res.enabled === '1')
					this.value(res['.name'], res.label);
			});

			return this.super('load', section_id);
		}
		so.rmempty = false;
		so.depends('action', 'route');
		so.editable = true;

		so = ss.taboption('field_other', form.Value, 'override_address', _('Override address'),
			_('Override the connection destination address.'));
		so.datatype = 'ipaddr';
		so.depends('action', 'route');
		so.depends('action', 'route-options');
		so.modalonly = true;

		so = ss.taboption('field_other', form.Value, 'override_port', _('Override port'),
			_('Override the connection destination port.'));
		so.datatype = 'port';
		so.depends('action', 'route');
		so.depends('action', 'route-options');
		so.modalonly = true;

		so = ss.taboption('field_other', form.Flag, 'udp_disable_domain_unmapping', _('Disable UDP domain unmapping'),
			_('If enabled, for UDP proxy requests addressed to a domain, the original packet address will be sent in the response instead of the mapped domain.'));
		so.depends('action', 'route');
		so.depends('action', 'route-options');
		so.modalonly = true;

		so = ss.taboption('field_other', form.Flag, 'udp_connect', _('connect UDP connections'),
			_('If enabled, attempts to connect UDP connection to the destination instead of listen.'));
		so.depends('action', 'route');
		so.depends('action', 'route-options');
		so.modalonly = true;

		so = ss.taboption('field_other', form.Value, 'udp_timeout', _('UDP timeout'),
			_('Timeout for UDP connections.<br/>Setting a larger value than the UDP timeout in inbounds will have no effect.'));
		so.datatype = 'uinteger';
		so.depends('action', 'route');
		so.depends('action', 'route-options');
		so.modalonly = true;

		so = ss.taboption('field_other', form.Flag, 'tls_record_fragment', _('TLS record fragment'),
			_('Fragment TLS handshake into multiple TLS records.'));
		so.depends('action', 'route');
		so.depends('action', 'route-options');
		so.modalonly = true;

		so = ss.taboption('field_other', form.Flag, 'tls_fragment', _('TLS fragment'),
			_('Fragment TLS handshakes. Due to poor performance, try <code>%s</code> first.').format(
				_('TLS record fragment')));
		so.depends('action', 'route');
		so.depends('action', 'route-options');
		so.modalonly = true;

		so = ss.taboption('field_other', form.Value, 'tls_fragment_fallback_delay', _('Fragment fallback delay'),
			_('The fallback value in milliseconds used when TLS segmentation cannot automatically determine the wait time.'));
		so.datatype = 'uinteger';
		so.placeholder = '500';
		so.depends('tls_fragment', '1');
		so.modalonly = true;

		so = ss.taboption('field_other', form.ListValue, 'resolve_server', _('DNS server'),
			_('Specifies DNS server tag to use instead of selecting through DNS routing.'));
		so.load = function(section_id) {
			delete this.keylist;
			delete this.vallist;

			this.value('', _('Default'));
			this.value('default-dns', _('Default DNS (issued by WAN)'));
			this.value('system-dns', _('System DNS (needed to resolve /etc/hosts and dnsmasq local names)'));
			uci.sections(data[0], 'dns_server', (res) => {
				if (res.enabled === '1')
					this.value(res['.name'], res.label);
			});

			return this.super('load', section_id);
		}
		so.depends('action', 'resolve');
		so.modalonly = true;

		so = ss.taboption('field_other', form.ListValue, 'reject_method', _('Method'));
		so.value('default', _('Reply with TCP RST / ICMP port unreachable'));
		so.value('drop', _('Drop packets'));
		so.depends('action', 'reject');
		so.modalonly = true;

		so = ss.taboption('field_other', form.Flag, 'reject_no_drop', _('Don\'t drop packets'),
			_('<code>%s</code> will be temporarily overwritten to <code>%s</code> after 50 triggers in 30s if not enabled.').format(
			_('Method'), _('Drop packets')));
		so.depends('reject_method', 'default');
		so.modalonly = true;

		so = ss.taboption('field_other', form.ListValue, 'resolve_strategy', _('Resolve strategy'),
			_('Domain strategy for resolving the domain names.'));
		for (let i in hp.dns_strategy)
			so.value(i, hp.dns_strategy[i]);
		so.depends('action', 'resolve');
		so.modalonly = true;

		so = ss.taboption('field_other', form.Flag, 'resolve_disable_cache', _('Disable DNS memory cache'),
			_('Disable DNS memory cache in this query.'));
		so.depends('action', 'resolve');
		so.modalonly = true;

		so = ss.taboption('field_other', form.Value, 'resolve_rewrite_ttl', _('Rewrite TTL'),
			_('Rewrite TTL in DNS responses.'));
		so.datatype = 'uinteger';
		so.depends('action', 'resolve');
		so.modalonly = true;

		so = ss.taboption('field_other', form.Value, 'resolve_client_subnet', _('EDNS Client subnet'),
			_('Append a <code>edns0-subnet</code> OPT extra record with the specified IP prefix to every query by default.<br/>' +
			'If value is an IP address instead of prefix, <code>/32</code> or <code>/128</code> will be appended automatically.'));
		so.datatype = 'or(cidr, ipaddr)';
		so.depends('action', 'resolve');
		so.modalonly = true;

		so = ss.taboption('field_host', form.DynamicList, 'domain', _('Domain name'),
			_('Match full domain.'));
		so.datatype = 'hostname';
		so.modalonly = true;

		so = ss.taboption('field_host', form.DynamicList, 'domain_suffix', _('Domain suffix'),
			_('Match domain suffix.'));
		so.modalonly = true;

		so = ss.taboption('field_host', form.DynamicList, 'domain_keyword', _('Domain keyword'),
			_('Match domain using keyword.'));
		so.modalonly = true;

		so = ss.taboption('field_host', form.DynamicList, 'domain_regex', _('Domain regex'),
			_('Match domain using regular expression.'));
		so.modalonly = true;

		so = ss.taboption('field_host', form.DynamicList, 'source_ip_cidr', _('Source IP CIDR'),
			_('Match source IP CIDR.'));
		so.datatype = 'or(cidr, ipaddr)';
		so.modalonly = true;

		so = ss.taboption('field_host', form.Flag, 'source_ip_is_private', _('Match private source IP'));
		so.modalonly = true;

		so = ss.taboption('field_host', form.DynamicList, 'ip_cidr', _('IP CIDR'),
			_('Match IP CIDR.'));
		so.datatype = 'or(cidr, ipaddr)';
		so.modalonly = true;

		so = ss.taboption('field_host', form.Flag, 'ip_is_private', _('Match private IP'));
		so.modalonly = true;

		so = ss.taboption('field_port', form.DynamicList, 'source_port', _('Source port'),
			_('Match source port.'));
		so.datatype = 'port';
		so.modalonly = true;

		so = ss.taboption('field_port', form.DynamicList, 'source_port_range', _('Source port range'),
			_('Match source port range. Format as START:/:END/START:END.'));
		so.validate = hp.validatePortRange;
		so.modalonly = true;

		so = ss.taboption('field_port', form.DynamicList, 'port', _('Port'),
			_('Match port.'));
		so.datatype = 'port';
		so.modalonly = true;

		so = ss.taboption('field_port', form.DynamicList, 'port_range', _('Port range'),
			_('Match port range. Format as START:/:END/START:END.'));
		so.validate = hp.validatePortRange;
		so.modalonly = true;

		so = ss.taboption('fields_process', form.DynamicList, 'process_name', _('Process name'),
			_('Match process name.'));
		so.modalonly = true;

		so = ss.taboption('fields_process', form.DynamicList, 'process_path', _('Process path'),
			_('Match process path.'));
		so.modalonly = true;

		so = ss.taboption('fields_process', form.DynamicList, 'process_path_regex', _('Process path (regex)'),
			_('Match process path using regular expression.'));
		so.modalonly = true;
		/* Routing rules end */

		/* DNS settings start */
		s.tab('dns', _('DNS Settings'));
		o = s.taboption('dns', form.SectionValue, '_dns', form.NamedSection, 'dns', 'homeproxy');
		o.depends('routing_mode', 'custom');

		ss = o.subsection;
		so = ss.option(form.ListValue, 'default_strategy', _('Default DNS strategy'),
			_('The DNS strategy for resolving the domain name in the address.'));
		for (let i in hp.dns_strategy)
			so.value(i, hp.dns_strategy[i]);

		so = ss.option(form.ListValue, 'default_server', _('Default DNS server'),
			_('Daily domain name resolution for clients. Choose an overseas DNS if DNS leak protection is required.'));
		so.load = function(section_id) {
			delete this.keylist;
			delete this.vallist;

			this.value('default-dns', _('Default DNS (issued by WAN)'));
			this.value('system-dns', _('System DNS (needed to resolve /etc/hosts and dnsmasq local names)'));
			uci.sections(data[0], 'dns_server', (res) => {
				if (res.enabled === '1')
					this.value(res['.name'], res.label);
			});

			return this.super('load', section_id);
		}
		so.default = 'default-dns';
		so.rmempty = false;

		so = ss.option(form.Flag, 'disable_cache', _('Disable DNS memory cache'));

		so = ss.option(form.Flag, 'disable_cache_expire', _('Disable DNS memory cache expiration'));
		so.depends('disable_cache', '0');

		so = ss.option(form.Value, 'client_subnet', _('EDNS Client subnet'),
			_('Append a <code>edns0-subnet</code> OPT extra record with the specified IP prefix to every query by default.<br/>' +
			'If value is an IP address instead of prefix, <code>/32</code> or <code>/128</code> will be appended automatically.'));
		so.datatype = 'or(cidr, ipaddr)';

		o = s.taboption('dns', form.SectionValue, '_dns_routing', form.NamedSection, 'routing', 'homeproxy');
		o.depends('routing_mode', 'custom');

		ss = o.subsection;
		so = ss.option(form.Flag, 'lan_system_dns', _('.lan via system DNS'),
			_('Send .lan queries to the system resolver (dnsmasq) instead of the proxy DNS.'));
		so.default = so.enabled;
		so.rmempty = false;

		so = ss.option(form.Flag, 'tcp53_hijack', _('Hijack TCP/53 DNS'),
			_('Redirect DNS queries on TCP port 53 to the built-in DNS.'));
		so.default = so.enabled;
		so.rmempty = false;

		/* DNS settings end */

		/* DNS servers start */
		s.tab('dns_server', _('DNS Servers'));
		o = s.taboption('dns_server', form.SectionValue, '_dns_server', form.GridSection, 'dns_server');
		o.depends('routing_mode', 'custom');

		ss = o.subsection;
		ss.addremove = true;
		ss.rowcolors = true;
		ss.sortable = true;
		ss.nodescriptions = true;
		ss.modaltitle = L.bind(hp.loadModalTitle, this, _('DNS server'), _('Add a DNS server'), data[0]);
		ss.sectiontitle = L.bind(hp.loadDefaultLabel, this, data[0]);
		/* 去掉 luci-base 额外插入的那列重复名称，见 hp.dedupeNameColumn */
		hp.dedupeNameColumn(ss);
		/* 「启用」列移到名称列左侧 */
		hp.moveEnableColumn(ss);
		hp.prependIndexColumn(ss, _('No.'));
		ss.renderSectionAdd = L.bind(hp.renderSectionAdd, this, ss, null,
			_('Used as the displayed DNS server name. Chinese is supported. It must be unique.'));

		so = ss.option(form.Value, 'label', _('Label'));
		so.load = L.bind(hp.loadDefaultLabel, this, data[0]);
		so.validate = L.bind(hp.validateUniqueValue, this, data[0], 'dns_server', 'label');
		so.modalonly = true;

		so = ss.option(form.Flag, 'enabled', _('Enable'));
		so.default = so.enabled;
		so.rmempty = false;
		so.editable = true;

		so = ss.option(form.ListValue, 'type', _('Type'));
		so.value('udp', _('UDP'));
		so.value('tcp', _('TCP'));
		so.value('tls', _('TLS'));
		so.value('https', _('HTTPS'));
		so.value('h3', _('HTTP/3'));
		so.value('quic', _('QUIC'));
		so.default = 'udp';
		so.rmempty = false;

		so = ss.option(form.Value, 'server', _('Address'),
			_('Examples:<br/>UDP: udp://223.5.5.5<br/>TCP: tcp://223.5.5.5<br/>TLS: tls://dns.alidns.com<br/>HTTPS: https://dns.alidns.com/dns-query<br/>HTTP/3: h3://dns.alidns.com/dns-query<br/>QUIC: quic://dns.alidns.com<br/>Note: for TLS/QUIC, if an IP address is used, the real domain (e.g. dns.alidns.com) must be set in "TLS SNI" below, otherwise certificate verification fails.'));
		so.placeholder = '';
		so.validate = function(section_id, value) {
			let type = this.section.formvalue(section_id, 'type') ||
				uci.get(data[0], section_id, 'type') ||
				'udp';

			if (!validateDnsServerAddress(type, value))
				return _('Expecting: %s').format(_('valid DNS server address'));

			return true;
		}
		so.renderWidget = function(section_id, option_index, cfgvalue) {
			let node = form.Value.prototype.renderWidget.apply(this, arguments),
			    input = node.querySelector('input'),
			    update = () => {
				let type = this.section.formvalue(section_id, 'type') ||
					uci.get(data[0], section_id, 'type') ||
					'udp';
				if (input)
					input.placeholder = getDnsServerAddressPlaceholder(type);
			};

			update();
			requestAnimationFrame(() => {
				let type_input = document.getElementById(this.cbid(section_id).replace(/\.server$/, '.type'));
				if (type_input) {
					type_input.addEventListener('change', update);
					update();
				}
			});

			return node;
		}
		so.rmempty = false;

		so = ss.option(form.Value, 'server_port', _('Port'),
			_('Leave empty to use the default port.'));
		so.placeholder = '53';
		so.datatype = 'port';
		so.renderWidget = function(section_id, option_index, cfgvalue) {
			let node = form.Value.prototype.renderWidget.apply(this, arguments),
			    input = node.querySelector('input'),
			    update = () => {
				let type = this.section.formvalue(section_id, 'type') ||
					uci.get(data[0], section_id, 'type') ||
					'udp';
				if (input)
					input.placeholder = getDnsServerDefaultPort(type);
			};

			update();
			requestAnimationFrame(() => {
				let type_input = document.getElementById(this.cbid(section_id).replace(/\.server_port$/, '.type'));
				if (type_input) {
					type_input.addEventListener('change', update);
					update();
				}
			});

			return node;
		}
		so.depends('type', 'udp');
		so.depends('type', 'tcp');
		so.depends('type', 'tls');
		so.depends('type', 'quic');

		so = ss.option(form.DynamicList, 'headers', _('Headers'),
			_('Additional headers to be sent to the DNS server.'));
		so.validate = function(section_id, value) {
			let items = (typeof(value) === 'string') ? [ value ] : (Array.isArray(value) ? value : []);
			for (let item of items) {
				let s = (item ?? '').toString().trim();
				/* DynamicList 会把同一个 validate 也绑到「新增标头」输入框上，
				   并在渲染/保存时以空串调用；空串必须跳过，否则 HTTPS/DoH3
				   什么都不填也会被标红、保存被拦住。 */
				if (!s)
					continue;
				if (!/[=:]/.test(s))
					return _('Each header must be in "Name: Value" form');
			}
			return true;
		};
		so.depends('type', 'https');
		so.depends('type', 'h3');
		so.modalonly = true;

		so = ss.option(form.Value, 'tls_sni', _('TLS SNI'),
			_('Used to verify the hostname on the returned certificates.'));
		so.validate = function(section_id, value) {
			value = (value || '').trim();
			if (!value)
				return true;
			if (/\s/.test(value) || /^[a-z]+:\/\//i.test(value))
				return _('TLS SNI must be a bare domain name (no spaces or scheme)');
			return true;
		};
		so.depends('type', 'tls');
		so.depends('type', 'https');
		so.depends('type', 'h3');
		so.depends('type', 'quic');
		so.modalonly = true;

		so = ss.option(form.ListValue, 'address_resolver', _('Address resolver'),
			_('Used to resolve DNS server addresses in domain form. IP addresses do not require it.'));
		so.load = function(section_id) {
			delete this.keylist;
			delete this.vallist;

			this.value('', _('None'));
			this.value('default-dns', _('Default DNS (issued by WAN)'));
			this.value('system-dns', _('System DNS (needed to resolve /etc/hosts and dnsmasq local names)'));
			uci.sections(data[0], 'dns_server', (res) => {
				if (res['.name'] !== section_id && res.enabled === '1')
					this.value(res['.name'], res.label);
			});

			return this.super('load', section_id);
		}
		so.validate = function(section_id, value) {
			if (section_id && value) {
				let conflict = false;
				uci.sections(data[0], 'dns_server', (res) => {
					if (res['.name'] !== section_id)
						if (res.address_resolver === section_id && res['.name'] == value)
							conflict = true;
				});
				if (conflict)
					return _('Recursive resolver detected!');
			}

			return true;
		}
		so.modalonly = true;

		so = ss.option(form.ListValue, 'address_strategy', _('Address strategy'),
			_('The domain strategy for resolving the domain name in the address.'));
		for (let i in hp.dns_strategy)
			so.value(i, hp.dns_strategy[i]);
		so.depends({'address_resolver': '', '!reverse': true});
		so.modalonly = true;

		so = ss.option(form.ListValue, 'outbound', _('Outbound'),
			_('Tag of an outbound for connecting to the dns server.'));
		so.load = function(section_id) {
			delete this.keylist;
			delete this.vallist;

			this.value('direct-out', _('Direct'));
			uci.sections(data[0], 'routing_node', (res) => {
				if (res.enabled === '1')
					this.value(res['.name'], res.label);
			});

			return this.super('load', section_id);
		}
		so.default = 'direct-out';
		so.rmempty = false;
		so.editable = true;

		/* 建议 11：DNS 服务器行内延迟测试。单列「延迟」内联显示数值与
		   「测试」按钮：HTTPS(DoH) 测 curl TLS 握手耗时(time_appconnect)，
		   UDP/TCP/TLS(DoT)/HTTP3(DoH3)/QUIC 测 ping 往返。点击按钮异步调用
		   rpcd dns_server_test；数值按 <100ms 绿 / <300ms 橙 / >=300ms 红分级。 */
		hp.appendTableColumns(ss, [
			{
				header: _('Latency'),
				renderCell: function(sid) {
					const latSpan = E('span', { 'class': 'hp-dns-lat', 'data-sid': sid }, [ '—' ]);
					const btn = E('button', {
						'class': 'btn cbi-button hp-dns-test-btn',
						'type': 'button'
					}, _('Test'));

					btn.addEventListener('click', (ev) => {
						/* 阻止冒泡：GridSection 数据行点击会打开编辑弹窗 */
						ev.preventDefault();
						ev.stopPropagation();

						btn.disabled = true;
						btn.textContent = _('Testing...');
						latSpan.textContent = '';
						latSpan.appendChild(E('span', { 'class': 'hp-dns-loading' }, [ '…' ]));

						/* rpc.declare 声明的是 params:['section']，即位置参数：
						   必须直接传 section id，传对象会让 rpcd 收到
						   args.section = { section: ... }，被 /^[A-Za-z0-9_]+$/
						   判为 illegal section，测试永远失败。 */
						/* 不用 L.resolveDefault 包一层：它会把 ubus 的 reject 吞成 {}，
						   那样「Method not found」这类关键信息就丢了，界面只剩一句
						   通用的「无响应」。下面的 .catch 已经统一兜住。 */
						callDnsServerTest(sid)
							.then((ret) => {
								btn.disabled = false;
								btn.textContent = _('Test');
								latSpan.textContent = '';

								if (ret && ret.result && ret.latency_ms > 0) {
									const ms = ret.latency_ms;
									const cls = (ms < 100) ? 'hp-lat-good'
									          : (ms < 300) ? 'hp-lat-mid'
									          : 'hp-lat-bad';

									/* 各协议口径不同（TLS 握手 / TCP 建连 / ICMP 往返），
									   用 title 标出来，避免把 ICMP 值当成 DoH 握手耗时比较。 */
									const kind = (ret.kind === 'ping') ? 'ICMP'
									           : (ret.kind === 'tcp') ? 'TCP' : 'TLS';

									const cell = E('span', { 'class': cls }, String(ms) + 'ms');

									/* 端口探测失败后回退 ICMP：数字本身没错，但必须显式标出来 ——
									   一个绿色的「22ms」会被读成「该协议握手 22ms」。0.1.21 现场三个
									   DoH 全部回退 ICMP 却没人看出，就是因为两者在界面上完全一样。
									   原因（中文）来自 rpcd 的 error 字段，只放 tooltip。 */
									cell.title = ret.port ? (kind + ' :' + ret.port) : kind;

									if (ret.probe_failed) {
										cell.title = kind + ' — ' + String(ret.error || '');
										const warn = E('span', { 'class': 'hp-lat-warn' }, ' !');
										warn.title = cell.title;
										latSpan.appendChild(cell);
										latSpan.appendChild(warn);
									}
									else {
										latSpan.appendChild(cell);
									}
							} else {
								/* 有 rpcd 返回的 error 就直接显示；连响应都没有（方法未注册，
								   典型原因是装完新包没重启 rpcd）时给一句可操作的提示。
								   error 已经是中文，detail 里是底层英文原文（curl 报错、
								   ucode 运行时异常），只作为 mouseover 提示，不上正文。 */
								const msg = (ret && ret.error)
									? String(ret.error)
									: _('No response from rpcd. Restart rpcd (or the router) and try again.');
								const detail = (ret && ret.detail) ? String(ret.detail) : '';

								const err = E('span', { 'class': 'hp-dns-err' }, _('Failed'));
								err.title = detail || msg;
								latSpan.appendChild(err);
								latSpan.appendChild(hp.dnsFailDetail(msg, detail));
							}
							})
							.catch((e) => {
								btn.disabled = false;
								btn.textContent = _('Test');
								latSpan.textContent = '';

								/* ubus 层面的失败（Method not found / Object not found /
								   Permission denied）走这里。正文固定给这句中文提示，
								   原始 message 只作为 mouseover 提示，界面不再出现英文。 */
								const raw = (e && e.message) ? String(e.message) : '';
								const msg = _('No response from rpcd. Restart rpcd (or the router) and try again.');

								const err = E('span', { 'class': 'hp-dns-err' }, _('Failed'));
								err.title = raw || msg;
								latSpan.appendChild(err);
								latSpan.appendChild(hp.dnsFailDetail(msg, raw));
							});
					});

					return E('span', { 'class': 'hp-dns-lat-cell' }, [ latSpan, btn ]);
				}
			}
		]);

		/* DNS servers end */

		/* DNS rules start */
		s.tab('dns_rule', _('DNS Rules'));

		/* 把 DNS 服务器 id 解析成「名称 + 出站」。outbound 为 null 表示直连
		   （WAN 下发 DNS / 系统 DNS / 服务器自身出站为 direct-out）。 */
		const resolveDnsTarget = function(server_id) {
			const id = server_id || 'default-dns';

			if (id === 'default-dns')
				return { label: _('Default DNS (issued by WAN)'), outbound: null };
			else if (id === 'system-dns')
				return { label: _('System DNS'), outbound: null };

			let label = id;

			uci.sections(data[0], 'dns_server', (res) => {
				if (res['.name'] === id)
					label = res.label || id;
			});

			const outbound_id = uci.get(data[0], id, 'outbound') || 'direct-out';

			if (outbound_id === 'direct-out' || outbound_id === '')
				return { label: label, outbound: null };

			let outbound = outbound_id;

			uci.sections(data[0], 'routing_node', (res) => {
				if (res['.name'] === outbound_id)
					outbound = res.label || outbound_id;
			});

			return { label: label, outbound: outbound };
		};

		/* 目标的文字形式：直连显示「名称（直连）」，走代理显示「名称（出站：X）」。 */
		const dnsTargetLabel = function(t) {
			return (t.outbound == null)
				? _('%s (direct)').format(t.label)
				: _('%s (via outbound: %s)').format(t.label, t.outbound);
		};

		/* 单条 DNS 规则的匹配条件摘要。每类最多列 3 项，超出用「…」省略；
		   一条规则没有任何匹配条件时即「所有查询」。
		   label_sep 是「类别」与「取值」之间的分隔符：列表里用「：」，
		   一句话模式传空格，避免和句首的冒号叠成双冒号。 */
		const dnsRuleCondition = function(cfg, label_sep) {
			const sep = (label_sep != null) ? label_sep : '：',
			      toList = (v) => (v == null ? [] : (Array.isArray(v) ? v : [ v ])),
			      parts = [],
			      add = (label, v) => {
				const vals = toList(v).filter((x) => x !== '' && x != null);

				if (!vals.length)
					return;

				parts.push(label + sep + vals.slice(0, 3).join('、') +
					(vals.length > 3 ? ' …' : ''));
			};

			add(_('Domain name'), cfg.domain);
			add(_('Domain suffix'), cfg.domain_suffix);
			add(_('Domain keyword'), cfg.domain_keyword);
			add(_('Domain regex'), cfg.domain_regex);

			const rulesets = toList(cfg.rule_set);

			if (rulesets.length) {
				const labels = {};

				uci.sections(data[0], 'ruleset', (res) => {
					labels[res['.name']] = res.tag || res.label || res['.name'];
				});

				add(_('Rule set'), rulesets.map((r) => labels[r] || r));
			}

			if (!parts.length)
				return _('All queries');

			return (cfg.invert === '1' ? _('Invert') + '：' : '') + parts.join('；');
		};

		/* 解析流程说明：动态汇总当前每条 DNS 规则「匹配什么 → 走直连还是走代理」。
		   只有一条规则时压成一句话（新手最容易读），多条才用列表；
		   只有默认 DNS 真的直连出去时才追加防泄漏提示。
		   通过 renderSectionAdd 的 topHint 显示在「添加」输入框上方，见下方绑定。 */
		const renderDnsBanner = function() {
			const list = [];

			uci.sections(data[0], 'dns_rule', (cfg) => {
				if (cfg.enabled === '0')
					return;

				list.push(cfg);
			});

			const def = resolveDnsTarget(uci.get(data[0], 'dns', 'default_server') || 'default-dns'),
			      leakTip = _('Leak warning: queries that match no rule are resolved by the default DNS server. If it goes out directly, your local network or ISP can see the domains you visit (DNS leak). Add rules for sensitive domains, or set the default DNS server to one that goes through a proxy.');

			/* 规则命中后去哪：route 落到具体服务器，其余动作只有语义标签。 */
			const dnsActionLabel = function(server_id, action) {
				if (action !== 'route')
					return (action === 'reject') ? _('Reject')
						: (action === 'predefined') ? _('Predefined')
						: _('Route options');

				return dnsTargetLabel(resolveDnsTarget(server_id));
			};

			/* 多条规则的列表：目标格用加粗 + 直连警示色，便于扫读 */
			const targetNode = function(server_id, action) {
				if (action !== 'route')
					return E('span', { 'class': 'hp-dns-flow-target' }, dnsActionLabel(server_id, action));

				const t = resolveDnsTarget(server_id),
				      el = E('span', { 'class': 'hp-dns-flow-target' }, dnsTargetLabel(t));

				/* 直连解析等于把域名明文暴露给运营商/局域网，用警示色标出来。 */
				if (t.outbound == null)
					el.classList.add('hp-dns-flow-direct');

				return el;
			};

			/* 一条规则一个匹配条件都没有 = 命中所有查询；
			   此时「其余域名走默认服务器」并不成立，必须换措辞。 */
			const dnsRuleMatchesAll = function(cfg) {
				return [ 'domain', 'domain_suffix', 'domain_keyword', 'domain_regex', 'rule_set' ]
					.every((k) => {
						const v = cfg[k];
						return (v == null) || (Array.isArray(v) ? v.length === 0 : v === '');
					});
			};

			/* 只有一条规则：一句话说清「谁直连、谁走代理、其余去哪」。
			   整句是纯文本（不加粗、不染色），并用带 %s 的整句模板承载；
			   msgid 不能带尾部空格——那种串在翻译查找时很容易对不上，
			   一旦对不上就整句回落成英文。 */
			if (list.length === 1) {
				const cfg = list[0],
				      action = cfg.action || 'route',
				      catch_all = dnsRuleMatchesAll(cfg),
				      target = dnsActionLabel(cfg.server, action);

				let text;

				if (catch_all)
					text = _('Current DNS resolution flow: all queries → %s.').format(target);
				else
					text = _('Current DNS resolution flow: %s → %s; all other domains → default server %s.')
						.format(dnsRuleCondition(cfg, ' '), target, dnsTargetLabel(def));

				const box = [
					/* 表格已有「序号」列，这里说明匹配顺序（与路由规则页同一句文案） */
					E('div', { 'class': 'hp-dns-flow-note' },
						_('Rules are matched by sequence number from top to bottom; matching stops at the first hit.')),
					E('div', { 'class': 'hp-dns-flow-compact' }, [ text ])
				];

				/* 所有查询都被这条规则拦住时，默认 DNS 根本用不到，不必提示泄漏 */
				if (!catch_all && def.outbound == null)
					box.push(E('div', { 'class': 'hp-dns-flow-tip' }, leakTip));

				return E('div', { 'class': 'hp-dns-banner hp-dns-banner-compact' }, box);
			}

			const rows = list.map((cfg, i) => E('div', { 'class': 'hp-dns-flow-row' }, [
				E('span', { 'class': 'hp-dns-flow-idx' }, (i + 1) + '.'),
				E('span', { 'class': 'hp-dns-flow-cond' }, dnsRuleCondition(cfg)),
				E('span', { 'class': 'hp-dns-flow-arrow' }, '→'),
				targetNode(cfg.server, cfg.action || 'route')
			]));

			if (rows.length === 0)
				rows.push(E('div', { 'class': 'hp-dns-flow-row hp-dns-flow-empty' },
					_('No DNS rule is configured; all queries go to the default DNS server.')));

			return E('div', { 'class': 'hp-dns-banner' }, [
				E('div', { 'class': 'hp-dns-flow-title' },
					_('Client DNS queries match DNS rules from top to bottom; matching stops at the first hit, and unmatched queries go to the default DNS server.')),
				E('div', { 'class': 'hp-dns-flow-list' }, rows),
				E('div', { 'class': 'hp-dns-flow-default' },
					_('Default DNS server: %s (via outbound: %s)').format(def.label, def.outbound || _('Direct'))),
				E('div', { 'class': 'hp-dns-flow-tip' }, leakTip)
			]);
		};

		o = s.taboption('dns_rule', form.SectionValue, '_dns_rule', form.GridSection, 'dns_rule');
		o.depends('routing_mode', 'custom');

		ss = o.subsection;
		ss.addremove = true;
		ss.rowcolors = true;
		ss.sortable = true;
		ss.nodescriptions = true;
		ss.modaltitle = L.bind(hp.loadModalTitle, this, _('DNS rule'), _('Add a DNS rule'), data[0]);
		ss.sectiontitle = L.bind(hp.loadDefaultLabel, this, data[0]);
		/* 去掉 luci-base 额外插入的那列重复名称，见 hp.dedupeNameColumn */
		hp.dedupeNameColumn(ss);
		/* 「启用」列移到名称列左侧 */
		hp.moveEnableColumn(ss);
		/* 「启用」左侧显示序号列（列头「序号」），与路由规则页一致 */
		hp.prependIndexColumn(ss, _('Sequence'));
		/* 第 4 个预绑定实参是 topHint：传函数而非节点，让每次重绘都重新读取
		   uci 数据，汇总内容随规则增删/启停实时变化，且显示在「添加」输入框上方。 */
		ss.renderSectionAdd = L.bind(hp.renderSectionAdd, this, ss, null,
			_('Used as the displayed DNS rule name. Chinese is supported. It must be unique.'),
			renderDnsBanner);

		ss.tab('field_other', _('Other fields'));
		ss.tab('field_host', _('Host/IP fields'));
		ss.tab('field_port', _('Port fields'));
		ss.tab('fields_process', _('Process fields'));

		so = ss.taboption('field_other', form.Value, 'label', _('Label'));
		so.load = L.bind(hp.loadDefaultLabel, this, data[0]);
		so.validate = L.bind(hp.validateUniqueValue, this, data[0], 'dns_rule', 'label');
		so.modalonly = true;

		so = ss.taboption('field_other', form.Flag, 'enabled', _('Enable'));
		so.default = so.enabled;
		so.rmempty = false;
		so.editable = true;

		so = ss.taboption('field_other', form.ListValue, 'mode', _('Mode'),
			_('In default mode, rule fields are matched by category. Any condition in the same category can match, while different categories must match at the same time. Rule sets are merged into the rule for matching and are not treated as separate sub-rules.'));
		so.value('default', _('Default'));
		so.default = 'default';
		so.rmempty = false;
		so.readonly = true;
		so.modalonly = true;

		so = ss.taboption('field_other', form.ListValue, 'ip_version', _('IP version'));
		so.value('4', _('IPv4'));
		so.value('6', _('IPv6'));
		so.value('', _('Both'));
		so.modalonly = true;

		so = ss.taboption('field_other', form.DynamicList, 'query_type', _('Query type'),
			_('Match query type.'));
		so.modalonly = true;

		so = ss.taboption('field_other', form.ListValue, 'network', _('Network'));
		so.value('tcp', _('TCP'));
		so.value('udp', _('UDP'));
		so.value('', _('Both'));

		so = ss.taboption('field_other', form.MultiValue, 'protocol', _('Protocol'),
			_('Sniffed protocol, see <a target="_blank" href="https://sing-box.sagernet.org/configuration/route/sniff/">Sniff</a> for details.'));
		so.value('bittorrent', _('BitTorrent'));
		so.value('dtls', _('DTLS'));
		so.value('http', _('HTTP'));
		so.value('quic', _('QUIC'));
		so.value('rdp', _('RDP'));
		so.value('ssh', _('SSH'));
		so.value('stun', _('STUN'));
		so.value('tls', _('TLS'));

		so = ss.taboption('field_other', form.DynamicList, 'user', _('User'),
			_('Match user name.'));
		so.modalonly = true;

		so = ss.taboption('field_other', hp.CBIMultiValue, 'rule_set', _('Rule set'),
			_('Match rule set.'));
		uci.sections(data[0], 'ruleset', (res) => {
			if (res.enabled === '1')
				so.value(res['.name'], res.tag || res.label);
		});
		so.modalonly = true;

		so = ss.taboption('field_other', form.Flag, 'rule_set_ip_cidr_match_source', _('Rule set IP CIDR as source IP'),
			_('Make IP CIDR in rule sets match the source IP.'));
		so.modalonly = true;

		so = ss.taboption('field_other', form.Flag, 'rule_set_ip_cidr_accept_empty', _('Accept empty query response'),
			_('Make IP CIDR in rule-sets accept empty query response.'));
		so.modalonly = true;

		so = ss.taboption('field_other', form.Flag, 'invert', _('Invert'),
			_('Invert match result.'));
		so.modalonly = true;

		so = ss.taboption('field_other', form.ListValue, 'action', _('Action'));
		so.value('route', _('Route'));
		so.value('route-options', _('Route options'));
		so.value('reject', _('Reject'));
		so.value('predefined', _('Predefined'));
		so.default = 'route';
		so.rmempty = false;
		so.editable = true;

		so = ss.taboption('field_other', form.ListValue, 'server', _('Server'),
			_('Tag of the target dns server.'));
		so.load = function(section_id) {
			delete this.keylist;
			delete this.vallist;

			this.value('default-dns', _('Default DNS (issued by WAN)'));
			this.value('system-dns', _('System DNS (needed to resolve /etc/hosts and dnsmasq local names)'));
			uci.sections(data[0], 'dns_server', (res) => {
				if (res.enabled === '1')
					this.value(res['.name'], res.label);
			});

			return this.super('load', section_id);
		}
		so.rmempty = false;
		so.editable = true;
		so.depends('action', 'route');

		so = ss.taboption('field_other', form.ListValue, 'domain_strategy', _('Domain strategy'),
			_('Set domain strategy for this query.'));
		for (let i in hp.dns_strategy)
			so.value(i, hp.dns_strategy[i]);
		so.depends('action', 'route');
		so.modalonly = true;

		so = ss.taboption('field_other', form.Flag, 'dns_disable_cache', _('Disable DNS memory cache'),
			_('Disable DNS memory cache and persistent cache in this query.'));
		so.depends('action', 'route');
		so.depends('action', 'route-options');
		so.modalonly = true;

		so = ss.taboption('field_other', form.Value, 'rewrite_ttl', _('Rewrite TTL'),
			_('Rewrite TTL in DNS responses.'));
		so.datatype = 'uinteger';
		so.depends('action', 'route');
		so.depends('action', 'route-options');
		so.modalonly = true;

		so = ss.taboption('field_other', form.Value, 'client_subnet', _('EDNS Client subnet'),
			_('Append a <code>edns0-subnet</code> OPT extra record with the specified IP prefix to every query by default.<br/>' +
			'If value is an IP address instead of prefix, <code>/32</code> or <code>/128</code> will be appended automatically.'));
		so.datatype = 'or(cidr, ipaddr)';
		so.depends('action', 'route');
		so.depends('action', 'route-options');
		so.modalonly = true;

		so = ss.taboption('field_other', form.ListValue, 'reject_method', _('Method'));
		so.value('default', _('Reply with REFUSED'));
		so.value('drop', _('Drop requests'));
		so.default = 'default';
		so.depends('action', 'reject');
		so.modalonly = true;

		so = ss.taboption('field_other', form.Flag, 'reject_no_drop', _('Don\'t drop requests'),
			_('<code>%s</code> will be temporarily overwritten to <code>%s</code> after 50 triggers in 30s if not enabled.').format(
				_('Method'), _('Drop requests')));
		so.depends('reject_method', 'default');
		so.modalonly = true;

		so = ss.taboption('field_other', form.ListValue, 'predefined_rcode', _('RCode'),
			_('The response code.'));
		so.value('NOERROR');
		so.value('FORMERR');
		so.value('SERVFAIL');
		so.value('NXDOMAIN');
		so.value('NOTIMP');
		so.value('REFUSED');
		so.default = 'NOERROR';
		so.depends('action', 'predefined');
		so.modalonly = true;

		so = ss.taboption('field_other', form.DynamicList, 'predefined_answer', _('Answer'),
			_('List of text DNS record to respond as answers.'));
		so.depends('action', 'predefined');
		so.modalonly = true;

		so = ss.taboption('field_other', form.DynamicList, 'predefined_ns', _('NS'),
			_('List of text DNS record to respond as name servers.'));
		so.depends('action', 'predefined');
		so.modalonly = true;

		so = ss.taboption('field_other', form.DynamicList, 'predefined_extra', _('Extra records'),
			_('List of text DNS record to respond as extra records.'));
		so.depends('action', 'predefined');
		so.modalonly = true;

		so = ss.taboption('field_host', form.DynamicList, 'domain', _('Domain name'),
			_('Match full domain.'));
		so.datatype = 'hostname';
		so.modalonly = true;

		so = ss.taboption('field_host', form.DynamicList, 'domain_suffix', _('Domain suffix'),
			_('Match domain suffix.'));
		so.modalonly = true;

		so = ss.taboption('field_host', form.DynamicList, 'domain_keyword', _('Domain keyword'),
			_('Match domain using keyword.'));
		so.modalonly = true;

		so = ss.taboption('field_host', form.DynamicList, 'domain_regex', _('Domain regex'),
			_('Match domain using regular expression.'));
		so.modalonly = true;

		so = ss.taboption('field_host', form.DynamicList, 'source_ip_cidr', _('Source IP CIDR'),
			_('Match source IP CIDR.'));
		so.datatype = 'or(cidr, ipaddr)';
		so.modalonly = true;

		so = ss.taboption('field_host', form.Flag, 'source_ip_is_private', _('Match private source IP'));
		so.modalonly = true;

		so = ss.taboption('field_host', form.DynamicList, 'ip_cidr', _('IP CIDR'),
			_('Match IP CIDR with query response. Current rule will be skipped if not match.'));
		so.datatype = 'or(cidr, ipaddr)';
		so.modalonly = true;

		so = ss.taboption('field_host', form.Flag, 'ip_is_private', _('Match private IP'),
			_('Match private IP with query response.'));
		so.modalonly = true;

		so = ss.taboption('field_port', form.DynamicList, 'source_port', _('Source port'),
			_('Match source port.'));
		so.datatype = 'port';
		so.modalonly = true;

		so = ss.taboption('field_port', form.DynamicList, 'source_port_range', _('Source port range'),
			_('Match source port range. Format as START:/:END/START:END.'));
		so.validate = hp.validatePortRange;
		so.modalonly = true;

		so = ss.taboption('field_port', form.DynamicList, 'port', _('Port'),
			_('Match port.'));
		so.datatype = 'port';
		so.modalonly = true;

		so = ss.taboption('field_port', form.DynamicList, 'port_range', _('Port range'),
			_('Match port range. Format as START:/:END/START:END.'));
		so.validate = hp.validatePortRange;
		so.modalonly = true;

		so = ss.taboption('fields_process', form.DynamicList, 'process_name', _('Process name'),
			_('Match process name.'));
		so.modalonly = true;

		so = ss.taboption('fields_process', form.DynamicList, 'process_path', _('Process path'),
			_('Match process path.'));
		so.modalonly = true;

		so = ss.taboption('fields_process', form.DynamicList, 'process_path_regex', _('Process path (regex)'),
			_('Match process path using regular expression.'));
		so.modalonly = true;

		/* 「规则集」列：把这条规则引用的规则集以标签形式列出来。
		   规则集字段只存在于「其他字段」弹窗里，表格里原本完全看不到；
		   有大量 geosite/geoip 规则时，靠它才能一眼分清哪条规则靠哪些规则集匹配。 */
		hp.appendTableColumns(ss, [{
			header: _('Rule set'),
			renderCell: function(sid) {
				const raw = uci.get(data[0], sid, 'rule_set'),
				      ids = Array.isArray(raw) ? raw : (raw ? [ raw ] : []);

				if (!ids.length)
					return E('span', { 'class': 'hp-chip-empty', 'title': _('No rule set is referenced.') }, [ '—' ]);

				const labels = {},
				      names = [];

				uci.sections(data[0], 'ruleset', (res) => {
					labels[res['.name']] = res.tag || res.label || res['.name'];
				});

				for (const id of ids) {
					const name = labels[id] || id;

					if (!names.includes(name))
						names.push(name);
				}

				return E('span', { 'class': 'hp-chip-list' },
					names.map((name) => E('span', {
						'class': 'hp-chip hp-chip-ruleset',
						'title': name
					}, [ name ])));
			}
		}]);

		/* DNS rules end */
		/* Custom routing settings end */

		/* Rule set settings start */
		s.tab('ruleset', _('Rule Set'));
		o = s.taboption('ruleset', form.SectionValue, '_ruleset', form.GridSection, 'ruleset');
		o.depends('routing_mode', 'custom');

		ss = o.subsection;
		ss.addremove = true;
		ss.rowcolors = true;
		ss.sortable = true;
		ss.nodescriptions = true;
		ss.modaltitle = L.bind(hp.loadModalTitle, this, _('Rule set'), _('Add a rule set'), data[0]);
		ss.sectiontitle = function(section_id) {
			return uci.get(data[0], section_id, 'tag') ||
				uci.get(data[0], section_id, 'label') || section_id;
		};
		/* 去掉 luci-base 额外插入的那列重复名称，见 hp.dedupeNameColumn */
		hp.dedupeNameColumn(ss);
		/* 「启用」列移到名称列左侧 */
		hp.moveEnableColumn(ss);
		hp.prependIndexColumn(ss, _('No.'));
		ss.renderSectionAdd = L.bind(renderRuleSetAdd, this, ss);

		/* 建议7/9：本地文件状态列 + 立即更新按钮列。状态由 rpcd ruleset_status
		   异步填充（绿点=有效·时间·大小，红点=下载失败/文件无效，灰点=未下载）；
		   更新按钮调用 rpcd ruleset_update，内部执行
		   fetch_rulesets.sh --force --only <section>，单条预算 90 秒。 */
		const rulesetHumanSize = function(n) {
			n = +n || 0;
			if (n >= 1048576)
				return (n / 1048576).toFixed(1) + ' MB';
			else if (n >= 1024)
				return (n / 1024).toFixed(1) + ' KB';
			return n + ' B';
		};

		const refreshRulesetStatus = function(container) {
			L.resolveDefault(callRulesetStatus(), {}).then((status) => {
				for (const span of container.querySelectorAll('.hp-rs-status[data-sid]')) {
					const sid = span.getAttribute('data-sid'),
					      info = status ? status[sid] : null;

					span.textContent = '';

					if (!info) {
						span.appendChild(E('span', { 'class': 'hp-rs-dot hp-dot-none' }));
						continue;
					}

					if (info.valid) {
						const d = new Date((info.mtime || 0) * 1000);
						span.appendChild(E('span', { 'class': 'hp-rs-dot hp-dot-ok' }));
						span.appendChild(document.createTextNode(String.format(
							'%04d-%02d-%02d %02d:%02d', d.getFullYear(), d.getMonth() + 1, d.getDate(),
							d.getHours(), d.getMinutes()) + ' · ' + rulesetHumanSize(info.size)));
					} else if (info.unavailable) {
						span.appendChild(E('span', { 'class': 'hp-rs-dot hp-dot-bad' }));
						span.appendChild(document.createTextNode(_('Download failed')));
					} else if (info.exists) {
						span.appendChild(E('span', { 'class': 'hp-rs-dot hp-dot-bad' }));
						span.appendChild(document.createTextNode(_('Invalid file')));
					} else {
						span.appendChild(E('span', { 'class': 'hp-rs-dot hp-dot-none' }));
						span.appendChild(document.createTextNode(
							((uci.get(data[0], sid, 'type') || 'remote') === 'local')
								? _('File missing') : _('Not downloaded')));
					}
				}
			});
		};

		let rulesetTableEl = null;

		hp.appendTableColumns(ss, [
			{
				header: _('Download time/size'),
				renderCell: function(sid) {
					return E('span', { 'class': 'hp-rs-status', 'data-sid': sid }, [ '…' ]);
				}
			},
			{
				header: '',
				renderCell: function(sid) {
					if ((uci.get(data[0], sid, 'type') || 'remote') !== 'remote')
						return '—';

					const btn = E('button', {
						'class': 'btn cbi-button hp-rs-update',
						'data-sid': sid
					}, [ _('Update now') ]);

					btn.addEventListener('click', function() {
						const btnEl = this;
						const sid = btnEl.getAttribute('data-sid');

						/* 后台任务：rpcd 的 ruleset_update 只负责启动，立即返回
						   {started:true}；真正的结果靠 ruleset_update_poll 轮询。
						   为什么不直接等一个同步返回值：那个 system() 会阻塞
						   整个 rpcd（uci 也同进程），下载期间任何页面都渲染不
						   出来 —— 用户点完「立即更新」再切「运行日志」会看到
						   一整片空白，最长 90 秒。实测见 luci.homeproxy 里
						   ruleset_update 的注释。
						   1.2 秒一轮、最多 130 秒（脚本预算 90 + 换镜像与解压余量）。 */
						const POLL_MS = 1200;
						const DEADLINE_MS = 130000;
						const started_at = Date.now();

						const finish = function(okay, detail) {
							btnEl.disabled = false;
							btnEl.textContent = _('Update now');

							if (okay === true)
								ui.addNotification(null, E('p', _('Rule set updated successfully.')), 'info');
							else if (okay === false)
								ui.addNotification(null, E('p', _('Failed to update rule set: %s')
									.format(detail || _('unknown error'))), 'error');
							else
								/* 超时不等于失败：可能仍在下载慢镜像。日志里有进度，
								   所以让用户去看日志而不是直接报错。 */
								ui.addNotification(null, E('p', _('Timed out waiting for the update. Please check the log.')), 'warning');

							if (rulesetTableEl)
								refreshRulesetStatus(rulesetTableEl);
						};

						const poll = function() {
							if (Date.now() - started_at > DEADLINE_MS)
								return finish(null, null);

							return L.resolveDefault(callRulesetUpdatePoll(), {})
								.then((ps) => {
									if (ps && ps.running === false)
										return finish(ps.rc === 0,
											(ps.rc === 0) ? null : _('exit code %s').format(ps.rc));

									return new Promise((r) => setTimeout(r, POLL_MS)).then(poll);
								})
								.catch(() => finish(null, null));
						};

						btnEl.disabled = true;
						btnEl.textContent = _('Updating...');

						L.resolveDefault(callRulesetUpdate(sid), {})
							.then((ret) => {
								if (ret && ret.started === true)
									return poll();

								/* 参数校验类错误（段不存在、不是远程段）当场就回来，
								   不需要轮询。 */
								return finish(false, (ret && ret.error) || _('unknown error'));
							})
							.catch(() => finish(false, _('unknown error')));
					});

					return btn;
				}
			}
		]);

		const rulesetOrigRenderContents = ss.renderContents;

		ss.renderContents = function() {
			const el = rulesetOrigRenderContents.apply(this, arguments);
			rulesetTableEl = el;
			refreshRulesetStatus(el);
			return el;
		};

		so = ss.option(form.Value, 'tag', _('Label'),
			_('Used as the sing-box rule set tag and display name. Only letters, digits, ".", "_" and "-" are allowed. Chinese is not supported. It must be unique.'));
		so.rmempty = false;
		so.load = function(section_id) {
			if (!section_id)
				return '';

			return uci.get(data[0], section_id, 'tag') ||
				uci.get(data[0], section_id, 'label') || '';
		}
		so.write = function(section_id, value) {
			if (value != null) {
				uci.set(data[0], section_id, 'tag', value);
				uci.set(data[0], section_id, 'label', value);
			} else {
				uci.unset(data[0], section_id, 'tag');
				uci.unset(data[0], section_id, 'label');
			}
		}
		so.validate = function(section_id, value) {
			if (section_id) {
				if (!value)
					return _('Expecting: %s').format(_('non-empty value', 'homeproxy'));
				if (!value.match(/^[A-Za-z0-9_.-]+$/))
					return _('Expecting: %s').format(_('valid tag'));

				let duplicate = false;
				uci.sections(data[0], 'ruleset', (res) => {
					if (res['.name'] !== section_id)
						if ((res.tag || ('cfg-' + res['.name'] + '-rule')) === value)
							duplicate = true;
				});
				if (duplicate)
					return _('Expecting: %s').format(_('unique value', 'homeproxy'));
			}

			return true;
		}
		so.modalonly = true;

		so = ss.option(form.Flag, 'enabled', _('Enable'));
		so.default = so.enabled;
		so.rmempty = false;
		so.editable = true;

		so = ss.option(form.ListValue, 'type', _('Type'));
		so.value('local', _('Local'));
		so.value('remote', _('Remote'));
		so.default = 'remote';
		so.rmempty = false;

		so = ss.option(form.ListValue, 'format', _('Format'));
		so.value('binary', _('Binary file'));
		so.value('source', _('Source file'));
		so.default = 'binary';
		so.rmempty = false;

		so = ss.option(form.Value, 'path', _('Path'),
			_('The default rule set directory is /etc/homeproxy/ruleset/.'));
		so.datatype = 'file';
		so.rmempty = false;
		so.depends('type', 'local');
		so.modalonly = true;

		so = ss.option(form.Value, 'url', _('Rule set URL'));
		so.validate = function(section_id, value) {
			if (section_id) {
				if (!value)
					return _('Expecting: %s').format(_('non-empty value', 'homeproxy'));

				try {
					let url = new URL(value);
					if (!url.hostname)
						return _('Expecting: %s').format(_('valid URL'));
				}
				catch(e) {
					return _('Expecting: %s').format(_('valid URL'));
				}
			}

			return true;
		}
		so.rmempty = false;
		so.depends('type', 'remote');
		so.modalonly = true;

		so = ss.option(form.Value, 'remote_path', _('Path'));
		so.default = '/etc/homeproxy/ruleset/';
		so.placeholder = '/etc/homeproxy/ruleset/';
		so.validate = function(section_id, value) {
			if (!value)
				return _('Expecting: %s').format(_('non-empty value', 'homeproxy'));
			if (!value.match(/^\//))
				return _('Expecting: %s').format(_('absolute path'));

			return true;
		}
		so.rmempty = false;
		so.depends('type', 'remote');
		so.modalonly = true;

		so = ss.option(form.Flag, 'auto_update', _('Auto update'));
		so.default = '1';
		so.rmempty = false;
		so.depends('type', 'remote');
		so.modalonly = true;

		so = ss.option(form.Value, 'update_interval', _('Update time'),
			_('At the scheduled time this rule-set is downloaded to disk only — the core is NOT reloaded, so there is no network interruption. New rules take effect the next time you click Reload Service or restart the service. Only one rule-set updates at a time; leave 1-3 minutes between rule-sets and prefer off-peak hours such as the early morning.'));
		so.renderWidget = function() {
			return hp.renderCronSelector.apply(this, arguments);
		};
		/* 建议8：表格中以「每天 04:30 / 每周五 04:30」形式显示，弹窗内仍为选择器 */
		so.textvalue = function(section_id) {
			return hp.cronToHuman(this.cfgvalue(section_id) || this.default || '0 0 * * *');
		};
		so.default = '0 0 * * *';
		so.rmempty = false;
		so.validate = function(section_id, value) {
			value = value || this.formvalue(section_id);
			if (!validateUpdateCron(value))
				return _('Expecting: %s').format(_('valid cron expression'));

			return true;
		};
		so.depends('type', 'remote');
		/* Rule set settings end */

		/* Simulated traffic flow (模拟流量) start */
		s.tab('simflow', _('Simulated Traffic'));

		o = s.taboption('simflow', form.DummyValue, '_simflow');
		o.renderWidget = function() {
			const wrap = E('div', { 'class': 'hp-simflow' });

			const card = E('div', { 'class': 'hp-simflow-query' });
			const title = E('div', { 'class': 'hp-simflow-title' }, [ _('Traffic Flow Query') ]);
			const row = E('div', { 'class': 'hp-simflow-row' });
			const input = E('input', {
				'class': 'cbi-input-text hp-simflow-input',
				'type': 'text',
				'autocomplete': 'off',
				'spellcheck': 'false',
				'placeholder': _('Enter IP or domain')
			});
			const btn = E('button', { 'class': 'btn cbi-button cbi-button-action hp-simflow-btn', 'type': 'button' }, [ _('Query') ]);
			row.appendChild(input);
			row.appendChild(btn);

			const examples = E('div', { 'class': 'hp-simflow-examples' }, [ _('Examples:') ]);
			[ 'www.baidu.com', 'google.com', '223.5.5.5' ].forEach(function(ex) {
				const b = E('button', { 'class': 'hp-simflow-example', 'type': 'button' }, [ ex ]);
				b.addEventListener('click', function() { input.value = ex; doQuery(); });
				examples.appendChild(b);
			});

			card.appendChild(title);
			card.appendChild(row);
			card.appendChild(examples);
			wrap.appendChild(card);

			const head = E('div', { 'class': 'hp-simflow-head' }, [ E('h3', {}, [ _('Simulation Result') ]) ]);
			const result = E('div', { 'class': 'hp-simflow-result' });
			wrap.appendChild(head);
			wrap.appendChild(result);

			const doQuery = function() {
				const q = (input.value || '').trim();
				result.innerHTML = '';
				if (!q) {
					result.appendChild(E('div', { 'class': 'hp-simflow-empty' }, [ _('Enter an IP or domain to query') ]));
					return;
				}
				result.appendChild(E('div', { 'class': 'hp-simflow-loading' }, [ _('Matching rules...') ]));
				L.resolveDefault(callSimFlow(q), {}).then(function(res) {
					result.innerHTML = '';
					if (!res || !res.result || !Array.isArray(res.steps) || !res.steps.length) {
						result.appendChild(E('div', { 'class': 'hp-simflow-empty' }, [ _('No result') ]));
						return;
					}
					const ul = E('ul', { 'class': 'hp-simflow-steps' });
					res.steps.forEach(function(st, i) {
						ul.appendChild(E('li', { 'class': 'hp-simflow-step' }, [
							E('span', { 'class': 'hp-simflow-idx' }, [ String(i + 1) ]),
							E('span', { 'class': 'hp-simflow-label' }, [ st.label || '' ]),
							E('span', { 'class': 'hp-simflow-value' }, [ st.value || '' ])
						]));
					});
					result.appendChild(ul);
				});
			};

			btn.addEventListener('click', doQuery);
			input.addEventListener('keydown', function(ev) {
				if (ev.key === 'Enter') { ev.preventDefault(); doQuery(); }
			});

			return wrap;
		};
		/* Simulated traffic flow end */

		s.tab('control', _('Access Control'));

		/* NTP settings start */
		s.tab('ntp', _('NTP Settings'));
		o = s.taboption('ntp', form.SectionValue, '_ntp', form.NamedSection, 'ntp', 'homeproxy');
		o.depends('routing_mode', 'custom');
		ss = o.subsection;

		so = ss.option(form.Flag, 'enabled', _('Enable NTP'));
		so.default = so.enabled;
		so.rmempty = false;

		so = ss.option(form.Value, 'server', _('NTP server address'));
		so.default = 'ntp.aliyun.com';
		so.placeholder = 'ntp.aliyun.com';
		so.rmempty = false;
		so.validate = function(_section_id, value) {
			if (!value)
				return _('Expecting: %s').format(_('non-empty value', 'homeproxy'));

			return stubValidator.apply('hostname', value) ||
				stubValidator.apply('ip4addr', value) ||
				stubValidator.apply('ip6addr', value);
		};
		so.depends('enabled', '1');

		so = ss.option(form.Value, 'server_port', _('NTP server port'));
		so.default = '123';
		so.placeholder = '123';
		so.datatype = 'port';
		so.rmempty = false;
		so.validate = function(_section_id, value) {
			if (!value)
				return _('Expecting: %s').format(_('non-empty value', 'homeproxy'));

			return stubValidator.apply('port', value);
		};
		so.depends('enabled', '1');

		so = ss.option(form.Value, 'interval', _('NTP time synchronization interval'),
			_('NTP service always uses direct connection and mainly provides accurate time for sing-box features that depend on it, such as TLS certificate verification, VMess, Reality/uTLS and other time-sensitive connection scenarios.') + '<br />' +
			_('Time format examples: 1m = 1 minute, 1h = 1 hour, 1d = 1 day.'));
		so.default = '30m';
		so.placeholder = '30m';
		so.rmempty = false;
		so.validate = function(_section_id, value) {
			if (!value)
				return _('Expecting: %s').format(_('non-empty value', 'homeproxy'));
			if (!validateDuration(value))
				return _('Expecting: %s').format(_('valid duration'));

			return true;
		};
		so.depends('enabled', '1');
		/* NTP settings end */

		/* Cache settings start */
		s.tab('cache', _('Cache Settings'));
		o = s.taboption('cache', form.SectionValue, '_cache', form.NamedSection, 'cache', 'homeproxy');
		o.depends('routing_mode', 'custom');
		ss = o.subsection;

		so = ss.option(form.ListValue, 'enabled', _('Enable cache file'));
		so.value('1', _('Enable'));
		so.value('0', _('Disable'));
		so.default = '1';
		so.rmempty = false;
		so.description = _('Master switch for Persist DNS cache and Save Proxy Selection');
		/* 规则1：缓存文件关闭时，持久化 DNS 缓存 / 保存代理选择 自动关闭 */
		var o_cache_enabled = so;
		o_cache_enabled.onchange = function(ev, section_id, value) {
			if (value === '0') {
				o_cache_store_dns.setValue(section_id, '0');
				o_cache_store_selected.setValue(section_id, '0');
			}
		};

		so = ss.option(form.Value, 'path', _('Persistent cache file path'));
		so.placeholder = '/etc/homeproxy/cache.db';
		so.validate = function(section_id, value) {
			value = (value || '').trim();
			if (!value)
				return true;
			if (value.charAt(0) !== '/')
				return _('Cache file path must be absolute (start with /)');
			return true;
		};
		so.default = '/etc/homeproxy/cache.db';
		so.depends('enabled', '1');

		so = ss.option(form.ListValue, 'store_dns', _('Persist DNS cache'));
		so.value('1', _('Enable'));
		so.value('0', _('Disable'));
		so.default = '1';
		so.rmempty = false;
		so.depends('enabled', '1');
		/* 规则2：持久化 DNS 缓存启用时，缓存文件自动启用（与保存代理选择无关） */
		var o_cache_store_dns = so;
		o_cache_store_dns.onchange = function(ev, section_id, value) {
			if (value === '1')
				o_cache_enabled.setValue(section_id, '1');
		};

		so = ss.option(form.ListValue, 'store_selected', _('Save Proxy Selection'));
		so.value('1', _('Enable'));
		so.value('0', _('Disable'));
		/* 默认启用：打过补丁的内核（003-add-cache-file-store-selected）会持久化
		   用户在面板里选中的节点，重启后仍然是上一次的选择；关掉才会在每次
		   启动时回到默认出口。此处的 '0' 只在上面的「缓存文件」总开关被关掉
		   时由规则 1 写入，不是本项自身的默认值。 */
		so.default = '1';
		so.rmempty = false;
		so.depends('enabled', '1');
		/* 规则3：保存代理选择启用时，缓存文件自动启用（与持久化 DNS 缓存无关） */
		var o_cache_store_selected = so;
		o_cache_store_selected.onchange = function(ev, section_id, value) {
			if (value === '1')
				o_cache_enabled.setValue(section_id, '1');
		};

		/* Cache settings end */

		/* ACL settings start */
		o = s.taboption('control', form.SectionValue, '_control', form.NamedSection, 'control', 'homeproxy');
		ss = o.subsection;

		/* Interface control start */
		ss.tab('interface', _('Interface Control'));

		so = ss.taboption('interface', widgets.DeviceSelect, 'listen_interfaces', _('Listen interfaces'),
			_('Only process traffic from specific interfaces. Leave empty for all.'));
		so.multiple = true;
		so.noaliases = true;

		so = ss.taboption('interface', widgets.DeviceSelect, 'bind_interface', _('Bind interface'),
			_('Bind outbound traffic to specific interface. Leave empty to auto detect.'));
		so.multiple = false;
		so.noaliases = true;
		/* Interface control end */

		/* LAN IP policy start */
		ss.tab('lan_ip_policy', _('LAN IP Policy'));

		so = ss.taboption('lan_ip_policy', form.ListValue, 'lan_proxy_mode', _('Proxy filter mode'));
		so.value('disabled', _('Disable'));
		so.value('listed_only', _('Proxy listed only'));
		so.value('except_listed', _('Proxy all except listed'));
		so.default = 'disabled';
		so.rmempty = false;

		so = fwtool.addIPOption(ss, 'lan_ip_policy', 'lan_direct_ipv4_ips', _('Direct IPv4 IP-s'), null, 'ipv4', hosts, true);
		so.depends('lan_proxy_mode', 'except_listed');

		so = fwtool.addIPOption(ss, 'lan_ip_policy', 'lan_direct_ipv6_ips', _('Direct IPv6 IP-s'), null, 'ipv6', hosts, true);
		so.depends({'lan_proxy_mode': 'except_listed', 'homeproxy.config.ipv6_support': '1'});

		so = fwtool.addMACOption(ss, 'lan_ip_policy', 'lan_direct_mac_addrs', _('Direct MAC-s'), null, hosts);
		so.depends('lan_proxy_mode', 'except_listed');

		so = fwtool.addIPOption(ss, 'lan_ip_policy', 'lan_proxy_ipv4_ips', _('Proxy IPv4 IP-s'), null, 'ipv4', hosts, true);
		so.depends('lan_proxy_mode', 'listed_only');

		so = fwtool.addIPOption(ss, 'lan_ip_policy', 'lan_proxy_ipv6_ips', _('Proxy IPv6 IP-s'), null, 'ipv6', hosts, true);
		so.depends({'lan_proxy_mode': 'listed_only', 'homeproxy.config.ipv6_support': '1'});

		so = fwtool.addMACOption(ss, 'lan_ip_policy', 'lan_proxy_mac_addrs', _('Proxy MAC-s'), null, hosts);
		so.depends('lan_proxy_mode', 'listed_only');

		so = fwtool.addIPOption(ss, 'lan_ip_policy', 'lan_gaming_mode_ipv4_ips', _('Gaming mode IPv4 IP-s'), null, 'ipv4', hosts, true);

		so = fwtool.addIPOption(ss, 'lan_ip_policy', 'lan_gaming_mode_ipv6_ips', _('Gaming mode IPv6 IP-s'), null, 'ipv6', hosts, true);
		so.depends('homeproxy.config.ipv6_support', '1');

		so = fwtool.addMACOption(ss, 'lan_ip_policy', 'lan_gaming_mode_mac_addrs', _('Gaming mode MAC-s'), null, hosts);

		so = fwtool.addIPOption(ss, 'lan_ip_policy', 'lan_global_proxy_ipv4_ips', _('Global proxy IPv4 IP-s'), null, 'ipv4', hosts, true);
		so.depends({'homeproxy.config.routing_mode': 'custom', '!reverse': true});
		so.retain = true;

		so = fwtool.addIPOption(ss, 'lan_ip_policy', 'lan_global_proxy_ipv6_ips', _('Global proxy IPv6 IP-s'), null, 'ipv6', hosts, true);
		so.depends({'homeproxy.config.routing_mode': /^((?!custom).)+$/, 'homeproxy.config.ipv6_support': '1'});
		so.retain = true;

		so = fwtool.addMACOption(ss, 'lan_ip_policy', 'lan_global_proxy_mac_addrs', _('Global proxy MAC-s'), null, hosts);
		so.depends({'homeproxy.config.routing_mode': 'custom', '!reverse': true});
		so.retain = true;
		/* LAN IP policy end */

		/* WAN IP policy start */
		ss.tab('wan_ip_policy', _('WAN IP Policy'));

		so = ss.taboption('wan_ip_policy', form.DynamicList, 'wan_proxy_ipv4_ips', _('Proxy IPv4 IP-s'));
		so.datatype = 'or(ip4addr, cidr4)';

		so = ss.taboption('wan_ip_policy', form.DynamicList, 'wan_proxy_ipv6_ips', _('Proxy IPv6 IP-s'));
		so.datatype = 'or(ip6addr, cidr6)';
		so.depends('homeproxy.config.ipv6_support', '1');

		so = ss.taboption('wan_ip_policy', form.DynamicList, 'wan_direct_ipv4_ips', _('Direct IPv4 IP-s'));
		so.datatype = 'or(ip4addr, cidr4)';

		so = ss.taboption('wan_ip_policy', form.DynamicList, 'wan_direct_ipv6_ips', _('Direct IPv6 IP-s'));
		so.datatype = 'or(ip6addr, cidr6)';
		so.depends('homeproxy.config.ipv6_support', '1');
		/* WAN IP policy end */

		/* Proxy domain list start */
		ss.tab('proxy_domain_list', _('Proxy Domain List'));

		so = ss.taboption('proxy_domain_list', form.TextValue, '_proxy_domain_list');
		so.rows = 10;
		so.monospace = true;
		so.datatype = 'hostname';
		so.depends({'homeproxy.config.routing_mode': 'custom', '!reverse': true});
		so.retain = true;
		so.load = function(/* ... */) {
			return L.resolveDefault(callReadDomainList('proxy_list')).then((res) => {
				return res.content;
			}, {});
		}
		so.write = function(_section_id, value) {
			return callWriteDomainList('proxy_list', value);
		}
		so.remove = function(/* ... */) {
			let routing_mode = this.section.formvalue('config', 'routing_mode');
			if (routing_mode !== 'custom')
				return callWriteDomainList('proxy_list', '');
			return true;
		}
		so.validate = function(section_id, value) {
			if (section_id && value)
				for (let i of value.split('\n'))
					if (i && !stubValidator.apply('hostname', i))
						return _('Expecting: %s').format(_('valid hostname'));

			return true;
		}
		/* Proxy domain list end */

		/* Direct domain list start */
		ss.tab('direct_domain_list', _('Direct Domain List'));

		so = ss.taboption('direct_domain_list', form.TextValue, '_direct_domain_list');
		so.rows = 10;
		so.monospace = true;
		so.datatype = 'hostname';
		so.depends({'homeproxy.config.routing_mode': 'custom', '!reverse': true});
		so.retain = true;
		so.load = function(/* ... */) {
			return L.resolveDefault(callReadDomainList('direct_list')).then((res) => {
				return res.content;
			}, {});
		}
		so.write = function(_section_id, value) {
			return callWriteDomainList('direct_list', value);
		}
		so.remove = function(/* ... */) {
			let routing_mode = this.section.formvalue('config', 'routing_mode');
			if (routing_mode !== 'custom')
				return callWriteDomainList('direct_list', '');
			return true;
		}
		so.validate = function(section_id, value) {
			if (section_id && value)
				for (let i of value.split('\n'))
					if (i && !stubValidator.apply('hostname', i))
						return _('Expecting: %s').format(_('valid hostname'));

			return true;
		}
		/* Direct domain list end */
		/* ACL settings end */

		/* Panel settings start — only register the tab when the Clash API is
		   actually generated (custom / bypass_mainland_china). In other modes
		   the section render override above strips the (otherwise blank) pane. */
		if (routingMode === 'custom' || routingMode === 'bypass_mainland_china') {
		s.tab('panel', _('Panel Settings'));
		o = s.taboption('panel', form.SectionValue, '_clash_api', form.NamedSection, 'clash_api', 'homeproxy');
		o.depends({'routing_mode': /^(custom|bypass_mainland_china)$/});
		ss = o.subsection;

		so = ss.option(form.Value, 'external_ui', _('UI path'));
		so.placeholder = '/etc/homeproxy/run/ui';
		so.default = '/etc/homeproxy/run/ui';
		/* 该路径会被 rpcd 侧直接 rm -rf / mv（安装、更新、回滚面板），
		   界面必须拦住根目录、系统目录与 `..` 回溯；判定规则与
		   luci.homeproxy 的 sanitizePanelDir()、fetch_panel.sh 保持一致。 */
		so.validate = function(section_id, value) {
			value = (value || '').trim();

			if (!value)
				return true;

			const normalized = value.replace(/\/+/g, '/').replace(/\/+$/, ''),
			      protectedPrefix = /^\/(bin|sbin|lib|usr|proc|sys|dev|overlay|rom|boot|tmp|var)\//;

			if (!normalized.startsWith('/')
				|| !/^\/[^\/]+\/[^\/]+/.test(normalized)
				|| /(^|\/)\.\.($|\/)/.test(normalized)
				|| protectedPrefix.test(normalized)
				|| (normalized.startsWith('/etc/') && !normalized.startsWith('/etc/homeproxy/')))
				return _('Invalid UI path: it must not be a system directory (/, /etc, /usr, /tmp, ...) and must not contain "..".');

			return true;
		};

		/* 老配置里存的是带镜像前缀的地址（`gh-proxy.com/https://github.com/...`）。
		   现在下拉里只列 GitHub 原地址 —— 镜像由下载脚本自己按需挑，URL 里再
		   写一遍只会重复绕一层。这里先剥掉前缀再匹配，老配置打开时仍然显示成
		   「Zashboard 完整版」而不是「自定义」，保存一次就顺手清理干净了。 */
		const stripPanelMirror = function(value) {
			return String(value || '').replace(
				/^https?:\/\/(?:gh-proxy\.com|ghproxy\.net|ghproxy\.com|mirror\.ghproxy\.com|ghfast\.top|gh\.llkk\.cc|github\.moeyy\.xyz|gh\.api\.kkgithub\.com)\//,
				'');
		};

		/* 每个面板只留**一个**选项（GitHub 原地址）。之前同一份 Zashboard
		   列出过 gh-proxy / ghproxy.net / 直连三份，看起来像三个不同的面板，
		   其实只是同一个文件的三条下载路径 —— 而这三条现在由脚本自动选择，
		   不需要用户挑。 */
		const panelPresetUrls = {
			'https://github.com/Zephyruso/zashboard/releases/latest/download/dist.zip': 'Zashboard 完整版',
			'https://github.com/Zephyruso/zashboard/releases/latest/download/dist-cdn-fonts.zip': 'Zashboard CDN Fonts',
			'https://github.com/MetaCubeX/metacubexd/archive/refs/heads/gh-pages.zip': 'MetaCubeXD',
			'https://github.com/MetaCubeX/Yacd-meta/archive/refs/heads/gh-pages.zip': 'YACD',
			'https://github.com/MetaCubeX/Razord-meta/archive/refs/heads/gh-pages.zip': 'Razord'
		};

		so = ss.option(form.ListValue, 'external_ui_download_url', _('UI download URL'));
		so.value('https://github.com/Zephyruso/zashboard/releases/latest/download/dist.zip', 'Zashboard 完整版');
		so.value('https://github.com/Zephyruso/zashboard/releases/latest/download/dist-cdn-fonts.zip', 'Zashboard CDN Fonts');
		so.value('https://github.com/MetaCubeX/metacubexd/archive/refs/heads/gh-pages.zip', 'MetaCubeXD');
		so.value('https://github.com/MetaCubeX/Yacd-meta/archive/refs/heads/gh-pages.zip', 'YACD');
		so.value('https://github.com/MetaCubeX/Razord-meta/archive/refs/heads/gh-pages.zip', 'Razord');
		so.value('__custom__', _('Custom'));
		so.default = 'https://github.com/Zephyruso/zashboard/releases/latest/download/dist.zip';
		so.load = function(section_id) {
			const value = stripPanelMirror(uci.get(data[0], section_id, 'external_ui_download_url') ?? this.default);
			return (value in panelPresetUrls) ? value : '__custom__';
		};
		so.write = function(section_id, value) {
			if (value === '__custom__') {
				const customValue = (this.section?.formvalue(section_id, 'external_ui_download_url_custom') || '').trim();
				uci.set(data[0], section_id, 'external_ui_download_url', customValue);
			} else {
				uci.set(data[0], section_id, 'external_ui_download_url', value);
			}
		};

		so = ss.option(form.Value, 'external_ui_download_url_custom', _('Custom URL'));
		so.placeholder = 'https://example.com/dist.zip';
		so.validate = function(section_id, value) {
			value = (value || '').trim();
			if (!value)
				return true;
			if (!/^https?:\/\/[^\s]+$/i.test(value))
				return _('Custom URL must start with http:// or https://');
			return true;
		};
		so.depends('external_ui_download_url', '__custom__');
		so.load = function(section_id) {
			const value = stripPanelMirror((uci.get(data[0], section_id, 'external_ui_download_url') || '').trim());
			return (value in panelPresetUrls) ? '' : value;
		};
		so.write = function(section_id, value) {
			uci.set(data[0], section_id, 'external_ui_download_url_custom', (value || '').trim());
		};
		so.remove = function(section_id) {
			uci.unset(data[0], section_id, 'external_ui_download_url_custom');
		};

		/* 「UI 下载节点」下拉已移除：它只作用于 sing-box 内建的
		   POST /upgrade/ui，而面板实际由 fetch_panel.sh 下载，那个字段
		   对我们自己的下载路径从来没用过——留着只会让人以为「选直连就能
		   更快」。下载顺序改成脚本自己决定：优先走本地代理入口拉原地址，
		   代理不可用时再换成镜像地址走直连，不需要用户选。 */

		so = ss.option(form.Value, 'external_controller', _('API listen'),
			_('Use 0.0.0.0:port to open the panel from your browser.'));
		so.placeholder = '0.0.0.0:9095';
		so.default = '0.0.0.0:9095';
		so.datatype = 'ipaddrport(1)';
		so.rmempty = false;

		so = ss.option(form.Value, 'secret', _('API password'));
		so.password = true;

		so = ss.option(form.ListValue, 'default_mode', _('Default mode'));
		so.value('rule', _('Rule'));
		so.value('global', _('Global'));
		so.value('direct', _('Direct'));
		so.default = 'rule';
		so.rmempty = false;
		} /* Panel settings end (tab only registered for Clash-API-enabled routing modes) */

		const node = await m.render();

		/* 表格列文字统一居中：名称列原本左对齐，与「启用/节点/出站」等
		   已居中的列不一致。只作用于本页表格单元格，弹窗（modal）在
		   独立 overlay 中，不受影响。
		   表单行距：新版 LuCI 主题给 .cbi-value 加了 18px 下外边距，比
		   0.4.49 时代的旧主题松很多（用户对比截图反馈行距变大）。这里
		   显式收紧下外边距与说明文字的上下留白，保持 0.4.49 的紧凑观感。 */
		if (node && node.nodeType === 1) {
			node.classList.add('homeproxy-client-form');
			/* 内容区宽度：**不再特判加宽**（2026-12-05 用户反馈）。
			   本页曾给 #maincontent 加 hp-wide-container 解除宽度锁、铺满
			   宽屏，结果只有「客户端设置」一页通栏、其余（节点设置 / 配置
			   文件 / 服务状态 / 运行日志）都被新 iStoreOS/argon 主题锁在
			   1180px —— 一级选项卡之间观感不一致。按用户要求改为与本插件
			   其它页、以及 iStoreOS 其它插件完全一致：不加宽，沿用主题默认
			   的 1180px 居中容器。hp-wide-container 的 CSS 规则保留（无害），
			   只是不再挂到这个容器上。 */
			/* SectionValue 生成的是 .cbi-value > .cbi-section 结构：外层
			   .cbi-value 的下边距与内层 section-node 的下内边距会叠加到
			   最后一个设置项后面，导致下一项（如「启用 UPX 压缩」）前出现
			   约 24px 的空隙。给这些容器打标记，统一只保留最后一项自己的
			   10px 行距。 */
			node.querySelectorAll('.cbi-value > .cbi-section').forEach(function(section) {
				if (section.parentElement)
					section.parentElement.classList.add('hp-sectionvalue');
			});
			node.insertBefore(E('style', [ `
				.homeproxy-client-form .cbi-section-table th,
				.homeproxy-client-form .cbi-section-table td { text-align: center; }
				.homeproxy-client-form .cbi-section-table td input,
				.homeproxy-client-form .cbi-section-table td select { text-align: center; }
				/* 名称/标签列和表头都必须单行：表格列多时浏览器会把这一
				   列压到几个汉字宽，名称和表头被拆成竖排。 */
				.homeproxy-client-form .cbi-section-table th,
				.homeproxy-client-form .cbi-section-table td.cbi-section-table-titles {
					white-space: nowrap;
				}
				/* 标签列也保持单行，不再按固定宽度自动换行；表格整体按
				   内容取宽，放不下时在表格区域内横向滚动，避免挤压列宽。 */
				.homeproxy-client-form .cbi-section-table .hp-chip-list-5 {
					display: inline-flex;
					flex-wrap: nowrap;
					justify-content: center;
					max-width: none;
				}
				.homeproxy-client-form .cbi-section-table .hp-chip-list-5 .hp-chip {
					max-width: none;
				}
				.homeproxy-client-form .cbi-tblsection {
					overflow-x: auto;
				}
				/* 表格下方的「添加」区带 -3px 左右外边距，宽屏下比表格
				   多出 6px，触发表格区的横向滚动条。让它在表格容器内
				   对齐，只有表格真的放不下时才滚动。 */
				.homeproxy-client-form .cbi-tblsection > .cbi-section-create {
					width: auto;
					max-width: 100%;
					margin: 0;
				}
				.homeproxy-client-form .cbi-tblsection > .cbi-section-create > .cbi-section-create-row {
					display: flex;
					flex-wrap: nowrap !important;
					align-items: center;
					gap: 8px;
					width: fit-content;
					max-width: 100%;
					margin: 2px 0 6px;
					padding-left: 1em;
					padding-right: 1em;
				}
				.homeproxy-client-form .cbi-tblsection > .cbi-section-create > .cbi-section-create-row > .cbi-section-create-name {
					flex: 0 1 340px;
					width: 340px;
					min-width: 0;
					height: 38px;
					padding: 0 12px;
					border-radius: 6px;
					box-sizing: border-box;
				}
				.homeproxy-client-form .cbi-tblsection > .cbi-section-create > .cbi-section-create-row > .cbi-button-add {
					flex: none;
					height: 38px;
					padding: 0 18px;
					border-radius: 6px;
					line-height: 1;
					white-space: nowrap;
				}
				.homeproxy-client-form .cbi-tblsection > .cbi-section-create > .cbi-section-create-row > .cbi-section-create-name::placeholder {
					color: inherit;
					opacity: .65;
				}
				.homeproxy-client-form .cbi-tblsection > .cbi-section-create > .cbi-value-description.hp-top-hint {
					padding-left: 16px;
					padding-right: 16px;
				}
				.homeproxy-client-form .cbi-section-table {
					width: max-content;
					min-width: 100%;
				}
				/* 手机端 LuCI 会把表格拆成逐格堆叠的「卡片」，而本页固定
				   多列表格需要保持成表；否则每格撑满整张 1468px 宽表，
				   居中文字全部跑到屏幕外，只剩空白。恢复为真表格，
				   由外层 .cbi-tblsection 横向滚动。 */
				@media (max-width: 768px) {
					.homeproxy-client-form .cbi-section-table {
						display: table;
						table-layout: auto;
					}
					.homeproxy-client-form .cbi-section-table > thead {
						display: table-header-group;
					}
					.homeproxy-client-form .cbi-section-table > tbody {
						display: table-row-group;
					}
					.homeproxy-client-form .cbi-section-table tr {
						display: table-row;
					}
					.homeproxy-client-form .cbi-section-table th,
					.homeproxy-client-form .cbi-section-table td {
						display: table-cell;
						width: auto;
					}
				}
				/* 手机端 LuCI 会给带 data-title 的单元格加列名伪元素；
				   本表已有表头，重复的“启用”会把复选框挤成两行。 */
				.homeproxy-client-form .cbi-tblsection > .cbi-section-table td[data-title]::before {
					display: none;
				}
				#maincontent.hp-wide-container {
					max-width: none;
				}
				/* P3：argon 给 .cbi-value-field 字段的 min-width:18rem 只写在
				   ≤1600px 的媒体查询里。全宽容器（本页）在更宽的视口上没有任何
				   字段宽度规则，各下拉/输入框退回自然宽度、长短不一。补一档
				   超宽屏规则，让表单列保持齐整；输入框另给 32rem 上限，避免
				   一行长文本把整列拉到夸张的宽度。 */
				@media (min-width: 1601px) {
					.homeproxy-client-form .cbi-value-field .cbi-input-select,
					.homeproxy-client-form .cbi-value-field .cbi-input-text,
					.homeproxy-client-form .cbi-value-field .cbi-input-password { min-width: 18rem; }
					.homeproxy-client-form .cbi-value-field .cbi-input-text { max-width: 32rem; }
				}
				/* 1366 左右的笔记本放不下 1600px 内容区：收紧标签和按钮
				   的内边距，并限制当前节点列宽，让整张表仍然一屏放下，
				   避免右侧「编辑/删除」被横向滚动挡在外面。 */
				@media (max-width: 1600px) {
					.homeproxy-client-form .cbi-section-table .hp-chip-list-5 .hp-chip {
						padding-left: 2px;
						padding-right: 2px;
					}
					.homeproxy-client-form .cbi-section-table td.cbi-section-actions .btn {
						padding-left: 2px;
						padding-right: 2px;
					}
					.homeproxy-client-form .cbi-section-table .hp-rn-status {
						max-width: 220px;
					}
				}
				@media (min-width: 769px) and (max-width: 1600px) {
					.homeproxy-client-form .cbi-section-table th,
					.homeproxy-client-form .cbi-section-table td {
						padding-left: 8px;
						padding-right: 8px;
					}
				}
				.homeproxy-client-form .cbi-value {
					padding: .1rem 1rem 0;
					margin-bottom: 10px;
					line-height: 1.4;
				}
				.homeproxy-client-form .cbi-value-title {
					padding-top: .2rem;
					padding-right: .75rem;
				}
				.homeproxy-client-form .cbi-value-description {
					padding: .05rem .5rem 0;
					margin-top: .1em;
					line-height: 1.25;
				}
				.homeproxy-client-form .cbi-section-node {
					padding: .2rem 0;
				}
				.homeproxy-client-form .cbi-value.hp-sectionvalue {
					margin-bottom: 0;
				}
				.homeproxy-client-form .cbi-value.hp-sectionvalue > .cbi-section > .cbi-section-node {
					padding-bottom: 0;
				}
				.homeproxy-client-form .cbi-section .cbi-section {
					margin: 0;
				}
				.homeproxy-client-form .cbi-value > .cbi-section {
					margin-left: -1rem;
				}
				.homeproxy-client-form .cbi-value-field > .cbi-checkbox > input[type="checkbox"] {
					margin-top: .35rem !important;
				}
				/* D（键盘焦点可见性）：表格行内的编辑/删除/排序等按钮被 Tab 到
				   时，argon 等主题会把默认 outline 去掉，键盘用户看不出焦点在哪。
				   统一补一套 :focus-visible 焦点环，与 status 页
				   .homeproxy-connect-result 用的是同一门语言（2px 主色环 + 偏移）。 */
				.homeproxy-client-form .cbi-section-actions .btn:focus-visible,
				.homeproxy-client-form .cbi-section-actions .cbi-button:focus-visible,
				.homeproxy-client-form .cbi-tblsection .btn:focus-visible,
				.homeproxy-client-form .cbi-tblsection .cbi-button:focus-visible,
				.homeproxy-client-form .cbi-section-create .cbi-button:focus-visible {
					outline: 2px solid var(--hp-focus, #4a7dff);
					outline-offset: 2px;
				}

				/* ===== 模拟流量（模拟流量选项卡） ===== */
				.hp-simflow { max-width: 46rem; }
				.hp-simflow-query {
					border: 1px solid var(--hp-line, #e2e6ea);
					border-radius: 6px;
					background: var(--hp-wash, #f7f8fa);
					padding: 14px 16px 12px;
					margin-bottom: 16px;
				}
				.hp-simflow-title { font-size: 14px; font-weight: 700; color: var(--hp-text-strong, #2c3138); margin-bottom: 8px; }
				.hp-simflow-row { display: flex; gap: 8px; align-items: stretch; }
				.hp-simflow-input {
					flex: 1 1 auto;
					min-width: 0;
					height: 38px;
					padding: 0 12px;
					border: 1px solid #cdd3d8;
					border-radius: 4px;
					font-size: 14px;
				}
				.hp-simflow-btn { height: 38px; padding: 0 18px; border-radius: 4px; }
				.hp-simflow-examples { margin-top: 10px; font-size: 12px; color: var(--hp-text-muted, #65727f); display: flex; flex-wrap: wrap; gap: 6px; align-items: center; }
				.hp-simflow-example {
					padding: 2px 10px;
					border: 1px solid var(--hp-line, #e2e6ea);
					border-radius: 999px;
					background: #fff;
					font-size: 12px;
					cursor: pointer;
				}
				.hp-simflow-example:hover { border-color: #4a7dff; color: #2b5bd7; background: #eef3ff; }
				.hp-simflow-head h3 { margin: 0 0 10px; font-size: 14px; font-weight: 700; }
				.hp-simflow-steps { list-style: none; margin: 0; padding: 0; border: 1px solid var(--hp-line, #e2e6ea); border-radius: 6px; background: #fff; overflow: hidden; }
				.hp-simflow-step { display: flex; align-items: center; gap: 12px; padding: 12px 16px; }
				.hp-simflow-step + .hp-simflow-step { border-top: 1px solid var(--hp-line-soft, #eef0f2); }
				.hp-simflow-idx {
					flex: 0 0 24px; width: 24px; height: 24px; border-radius: 50%;
					background: #eef3ff; border: 1px solid rgba(74,125,255,.28); color: #2b5bd7;
					display: flex; align-items: center; justify-content: center; font-size: 12px; font-weight: 700;
				}
				.hp-simflow-label { flex: 0 0 88px; font-size: 12.5px; color: var(--hp-text-muted, #65727f); }
				.hp-simflow-value { flex: 1 1 auto; min-width: 0; font-size: 14px; font-weight: 600; color: var(--hp-text-strong, #2c3138); word-break: break-word; }
				.hp-simflow-empty, .hp-simflow-loading {
					padding: 20px; border: 1px dashed var(--hp-line, #e2e6ea); border-radius: 6px;
					background: var(--hp-wash, #f7f8fa); color: var(--hp-text-muted, #65727f); font-size: 13px; text-align: center;
				}
			` ]), node.firstChild);
		}

		return node;
	},

	/* 「保存并应用」→ 提交配置 + 规则集同步 + 无条件重载服务。

	   ⚠️ 必须写在 view 上：footer 的按钮绑的是 view.handleSaveApply
	   （luci.js: `classes.ui.createHandlerFn(this, 'handleSaveApply')`），
	   而 form.Map 根本没有这个方法。此前把同样的逻辑写在
	   `m.handleSaveApply = ...` 上，外面还套了 typeof 判断，于是整段
	   从未执行（0.1.23 现场教训）。

	   0.2.2 起这三步统一由 hp.afterSaveApply() 提供（三个页面共用一份，
	   见 homeproxy.js 里的大段注释：手工改配置文件时 LuCI 认为无变更 →
	   既不派发 uci-applied 也不 luci-reload，服务完全不动）。本页只额外
	   补「面板后台安装」。 */
	handleSaveApply: function(ev, mode) {
		/* 面板：后台安装，不阻塞（慢镜像上要 10 分钟）。
		   rpcd 的 only_if_missing 会在已装时直接 skipped。 */
		ensurePanelInstalled();

		return hp.afterSaveApply(this, view.prototype, ev, mode);
	}
});
