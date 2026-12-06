/*
 * SPDX-License-Identifier: GPL-2.0-only
 *
 * 「评分数据」一级选项卡（2026-12-06 从 status.js 拆出）。
 *
 * 动机：服务状态页此前一次性装载 评分卡片 + 连接检查 + 资源版本 + 内核状态，
 * 并发请求多、DOM 重，进/出该页时浏览器连接被占满，切换一级选项卡明显卡顿
 * （用户反馈：点服务状态后点其它选项卡都卡）。把评分卡片单独拆成一页，
 * 两页各自更轻，切换顺畅。
 *
 * 异步渲染：render() 调 renderScoreCards()，后者先返回只含「加载中」的骨架，
 * 评分数据（score_status RPC）随后 .then 填充 —— 首屏永远秒出，数据后到。
 */

'use strict';
'require dom';
'require rpc';
'require ui';
'require view';

'require homeproxy as hp';

const css = '				\
	/* 设计令牌（DESIGN.md）：已提升为共享注入（homeproxy.js 的	\
	   hp.installTokens()，本页 render 时调用），浅色为默认，深色随	\
	   主题类 / 系统偏好自动覆盖。此处只保留使用方 var(--hp-*)。 */	\
	/* 键盘焦点环：token 化后统一补齐（audit P1） */				\
	.homeproxy-connect-result:focus-visible, .homeproxy-score-ft a:focus-visible, .homeproxy-core-alert button:focus-visible {				\
		outline: 2px solid var(--hp-focus); outline-offset: 2px;				\
	}				\
.homeproxy-connect-grid {		\
	display: grid;			\
	grid-template-columns: repeat(auto-fit, minmax(210px, 1fr));\
	gap: 12px;			\
}					\
.homeproxy-connect-card {		\
	display: grid;			\
	grid-template-columns: 44px 1fr;	\
	gap: 10px;			\
	align-items: center;		\
	min-height: 64px;		\
	padding: 8px 10px;		\
	border-radius: 6px;		\
	background: var(--hp-surface);		\
	box-shadow: var(--hp-shadow);\
}					\
.homeproxy-connect-icon {		\
	display: flex;			\
	align-items: center;		\
	justify-content: center;		\
	width: 38px;			\
	height: 38px;			\
	border-radius: 50%;		\
	background: var(--hp-panel);		\
}					\
.homeproxy-connect-icon svg {		\
	display: block;			\
	width: 24px;			\
	height: 24px;			\
}					\
.homeproxy-connect-info {		\
	min-height: 42px;		\
	padding: 7px 12px;		\
	border-radius: 8px;		\
	background: var(--hp-inset);		\
}					\
.homeproxy-connect-title {		\
	color: var(--hp-text-body);			\
	font-weight: 700;		\
	font-size: 13px;		\
	line-height: 1.2;		\
}					\
.homeproxy-connect-result {		\
	margin-top: 2px;		\
	color: var(--hp-text-muted);			\
	font-weight: 700;		\
	font-size: 13px;		\
	cursor: pointer;		\
	line-height: 1.2;		\
}					\
/* 综合评分卡片（每组独立排行） */ \
.homeproxy-score-grid {				\
	display: grid;				\
	grid-template-columns: 1fr;		\
	gap: 16px;				\
	max-width: 860px;			\
	margin: 0 auto;			\
}						\
.homeproxy-score-wrap {				\
	max-width: 860px;			\
	margin: 0 auto;				\
}						\
.homeproxy-score-toolbar {			\
	display: flex;				\
	align-items: center;			\
	gap: 12px;				\
	flex-wrap: wrap;			\
	margin: 0 0 14px 0;			\
}						\
.homeproxy-score-toolbar-status {		\
	font-size: 13px;			\
	color: var(--hp-text-muted);		\
}						\
.homeproxy-score-toolbar button:focus-visible {	\
	outline: 2px solid var(--hp-focus); outline-offset: 2px;	\
}						\
.homeproxy-score-card {				\
	background: var(--hp-surface);			\
	border-radius: 8px;			\
	box-shadow: var(--hp-shadow);	\
	overflow: hidden;			\
}						\
.homeproxy-score-hd {				\
	display: flex; align-items: center; justify-content: space-between; \
	padding: 12px 16px;			\
	border-bottom: 1px solid var(--hp-line);		\
	background: linear-gradient(90deg,var(--hp-ok-grad-a),var(--hp-surface)); \
}						\
.homeproxy-score-hd .ttl { display: flex; align-items: baseline; gap: 10px; flex-wrap: wrap; } \
.homeproxy-score-hd h4 { margin: 0; font-size: 16px; font-weight: 700; } \
.homeproxy-score-hd .mode { font-size: 12.5px; color: var(--hp-text-muted); } \
.homeproxy-score-hd .stat { font-size: 12.5px; color: var(--hp-text-muted); white-space: nowrap; } \
.homeproxy-score-hd .stat-avail { color: var(--hp-ok-deep); font-weight: 600; } \
.homeproxy-score-badge { font-size: 12px; background: var(--hp-ok-mint); color: var(--hp-ok-deep); \
	padding: 2px 10px; border-radius: 10px; font-weight: 600; white-space: nowrap; } \
 .homeproxy-score-kv { display: grid; \
	grid-template-columns: 40px minmax(0, 1fr) 116px 68px 112px 74px 64px; \
	align-items: end; box-sizing: border-box; \
	border-bottom: 1px solid var(--hp-line-soft); } \
.homeproxy-score-kv > div { display: flex; flex-direction: column; gap: 3px; \
	align-items: center; text-align: center; padding: 14px 18px; box-sizing: border-box; } \
.homeproxy-score-kv > div > span { color: var(--hp-text-muted); font-size: 12px; white-space: nowrap; } \
.homeproxy-score-kv > div > b { font-size: 18px; font-weight: 600; color: var(--hp-text-strong); white-space: nowrap; } \
.homeproxy-score-kv b.hl { color: var(--hp-ok); font-size: 20px; } \
 .homeproxy-score-kv .kv-cur { min-width: 0; max-width: 100%; align-items: flex-start; text-align: left; } \
.homeproxy-score-kv .kv-cur > b { font-size: 15px; font-weight: 600; overflow: hidden; \
	text-overflow: ellipsis; white-space: nowrap; max-width: 100%; } \
.homeproxy-score-title { padding: 12px 18px 6px; font-size: 12.5px; color: var(--hp-text-muted); font-weight: 600; letter-spacing: .3px; } \
table.homeproxy-score-tbl { width: 100%; border-collapse: collapse; font-size: 14px; table-layout: fixed; } \
.homeproxy-score-tbl th { text-align: center; padding: 7px 18px; color: var(--hp-text-muted); \
	font-weight: 600; font-size: 12.5px; background: var(--hp-wash); border-bottom: 1px solid var(--hp-line-faint); } \
.homeproxy-score-tbl td { padding: 8px 18px; border-bottom: 1px solid var(--hp-line-fainter); } \
.homeproxy-score-tbl tbody tr:last-child td { border-bottom: 0; } \
.homeproxy-score-tbl .rk { width: 40px; color: var(--hp-text-faint); text-align: center; } \
.homeproxy-score-tbl .dl { width: 116px; white-space: nowrap; text-align: center; color: var(--hp-text-body); } \
.homeproxy-score-tbl .sc { width: 64px; text-align: center; color: var(--hp-ok); font-weight: 700; } \
.homeproxy-score-tbl .ls { width: 68px; white-space: nowrap; text-align: center; color: var(--hp-text-body); } \
.homeproxy-score-tbl .sp { width: 112px; white-space: nowrap; text-align: center; color: var(--hp-text-body); } \
.homeproxy-score-tbl .dg { width: 74px; text-align: center; } \
.homeproxy-score-tbl .nm { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; } \
/* 表头与数据上下对齐：序号/延迟/评分表头居中，节点列表头左对齐（与数据一致） */ \
.homeproxy-score-tbl th.nm { text-align: left; } \
.homeproxy-score-ft { padding: 10px 18px; font-size: 12.5px; color: var(--hp-text-muted); \
	display: flex; justify-content: space-between; align-items: center; } \
.homeproxy-score-ft a { cursor: pointer; color: var(--hp-ok); font-weight: 600; display: inline-block; padding: 5px 8px; margin: -5px -8px; } \
.homeproxy-score-empty { padding: 16px 18px; font-size: 14px; color: var(--hp-text-muted); } \
.homeproxy-core-alert { margin: 0 auto 12px; max-width: 860px; padding: 10px 14px; \
	border-radius: 8px; background: var(--hp-danger-bg); color: var(--hp-danger); font-size: 13px; line-height: 1.5; \
	border: 1px solid var(--hp-danger-line); } \
.homeproxy-score-nodata { padding: 10px 18px 14px; font-size: 13px; color: var(--hp-text-faint); } \
	/* 响应式（audit P1）：窄屏时排行表横向滚动而非裁切，指标行自动换行。 */	\
	.homeproxy-score-scroll { overflow-x: auto; -webkit-overflow-scrolling: touch; }	\
	table.homeproxy-score-tbl { min-width: 640px; }	\
	@media (max-width: 640px) {			\
		.homeproxy-score-kv { grid-template-columns: repeat(auto-fit, minmax(96px, 1fr)); }			\
		.homeproxy-score-kv .kv-sp { display: none; }			\
		.homeproxy-score-kv .kv-cur { grid-column: 1 / -1; }			\
		.homeproxy-score-kv > div { padding: 10px 12px; }			\
		.homeproxy-score-hd { padding: 10px 12px; }			\
		.homeproxy-score-title, .homeproxy-score-ft { padding-left: 12px; padding-right: 12px; }			\
		.homeproxy-score-tbl th, .homeproxy-score-tbl td { padding: 6px 12px; }			\
		/* 手机上的排行卡不再横向滚动：速度列通常为空，隐藏后让评分列直接露出。 */	\
		.homeproxy-score-grid .homeproxy-score-tbl { min-width: 0; table-layout: fixed; }	\
		.homeproxy-score-grid .homeproxy-score-tbl .sp { display: none; }	\
		.homeproxy-score-grid .homeproxy-score-tbl th,			\
		.homeproxy-score-grid .homeproxy-score-tbl td { padding: 6px 8px; }	\
		.homeproxy-score-grid .homeproxy-score-tbl .rk { width: 28px; }	\
		.homeproxy-score-grid .homeproxy-score-tbl .dl { width: 72px; }	\
		.homeproxy-score-grid .homeproxy-score-tbl .ls { width: 48px; }	\
		.homeproxy-score-grid .homeproxy-score-tbl .dg { width: 48px; }	\
		.homeproxy-score-grid .homeproxy-score-tbl .sc { width: 48px; }	\
		.homeproxy-check-all { width: 100%; min-height: 44px; }			\
	}			\
	.homeproxy-connect-result { min-height: 24px; display: flex; align-items: center; }	\
	/* 触屏（粗指针）：交互目标提到 44px（adapt 基准），不依赖 hover。 */	\
	.homeproxy-deg-yes { color: var(--hp-danger); font-weight: 700; }	\
	@media (pointer: coarse) {	\
		.homeproxy-connect-result { min-height: 44px; }	\
		.homeproxy-core-alert button { min-height: 44px; }	\
		.homeproxy-score-ft a { min-height: 44px; padding: 10px 12px; margin: -10px -12px; display: inline-flex; align-items: center; }	\
		.homeproxy-check-all { min-height: 44px; }	\
	}';

function renderScoreCards() {
	const callScoreStatus = rpc.declare({
		object: 'luci.homeproxy',
		method: 'score_status',
		expect: { '': {} }
	});
	const callMembers = rpc.declare({
		object: 'luci.homeproxy',
		method: 'score_group_members',
		params: ['group'],
		expect: { '': {} }
	});
	/* 手动触发一次全量综合评分（后台脱管执行 score_nodes.uc，不阻塞页面）。 */
	const callScoreUpdate = rpc.declare({
		object: 'luci.homeproxy',
		method: 'score_group_update',
		expect: { '': {} }
	});

	const container = E('div', { 'class': 'homeproxy-score-grid' }, [
		E('div', { 'class': 'homeproxy-score-empty' }, [ _('Loading...') ])
	]);

	/* 页头工具栏：一个「立即全量评分」按钮 + 状态提示。无论有没有分组数据都显示，
	   方便用户随时手动触发一轮全量评分（探测所有成员、刷新延迟/评分）。
	   点击后：禁用按钮 → 调 score_group_update → 轮询 score_status，等评分器
	   结束（scoring=false 且 updated 变化）→ 自动重载页面。 */
	function buildToolbar() {
		const status = E('span', {
			'class': 'homeproxy-score-toolbar-status',
			'role': 'status', 'aria-live': 'polite'
		}, []);
		const btn = E('button', {
			'class': 'btn cbi-button cbi-button-apply',
			'type': 'button'
		}, [ _('Score all now') ]);

		btn.addEventListener('click', () => {
			btn.disabled = true;
			status.textContent = _('Scoring all groups… this may take a while');
			L.resolveDefault(callScoreUpdate(), {}).then((ret) => {
				if (ret && ret.result === false) {
					btn.disabled = false;
					status.textContent = (ret.error === 'already_running')
						? _('Already scoring, please wait…')
						: _('Failed to start scoring.');
					/* 已在跑：就当成本轮在评，转去轮询等它结束 */
					if (ret.error === 'already_running')
						pollUntilDone();
					return;
				}
				pollUntilDone();
			}).catch(() => {
				btn.disabled = false;
				status.textContent = _('Failed to start scoring.');
			});
		});

		/* 轮询：每 3 秒查一次 score_status，直到 scoring=false（评分器锁释放），
		   再多等 1 拍后重载，让卡片显示最新结果。最多等 12 分钟（全量最坏几十秒，
		   给足余量），超时也直接重载。 */
		function pollUntilDone(elapsed) {
			elapsed = elapsed || 0;
			window.setTimeout(() => {
				L.resolveDefault(callScoreStatus(), {}).then((st) => {
					if (st && st.scoring === true && elapsed < 720) {
						status.textContent = _('Scoring… (please keep this page open)');
						pollUntilDone(elapsed + 3);
					} else {
						status.textContent = _('Done, refreshing…');
						window.setTimeout(() => window.location.reload(), 800);
					}
				}).catch(() => window.location.reload());
			}, 3000);
		}

		return E('div', { 'class': 'homeproxy-score-toolbar' }, [ btn, status ]);
	}

	function fmtLoss(m) {
		/* 无样本（loss 未定义）显示 —，有样本显示百分比 */
		if (m.loss == null) return '—';
		return '%d%%'.format(Math.round(m.loss * 100));
	}
	function fmtSpeed(m) {
		if (!m.speed) return '—';
		const kb = m.speed / 1024.0;
		return (kb >= 1024) ? '%.1f MB/s'.format(kb / 1024.0) : '%d KB/s'.format(Math.round(kb));
	}

	function showMembers(group) {
		return L.resolveDefault(callMembers(group), {}).then((ret) => {
			const rows = (ret.members || []).map((m, i) => E('tr', {}, [
				E('td', { 'class': 'rk' }, [ m.ok ? String(i + 1) : '—' ]),
				E('td', { 'class': 'nm', 'title': m.name }, [ m.name ]),
				E('td', { 'class': 'dl' }, [ m.ok ? '%d ms'.format(m.delay) : _('Timeout / failed') ]),
				E('td', { 'class': 'ls' }, [ fmtLoss(m) ]),
				E('td', { 'class': 'sp' }, [ fmtSpeed(m) ]),
				E('td', { 'class': 'dg' }, [ m.deg ? E('b', { 'class': 'homeproxy-deg-yes' }, [ _('Yes') ]) : '—' ]),
				E('td', { 'class': 'sc' }, [ String(m.score) ])
			]));
			ui.showModal(group, [
				E('style', [ '#modal_overlay > .modal, #modal_overlay > .modal.cbi-modal' +
					' { max-width: 90vw !important; width: 860px !important; }' +
					/* 弹窗里节点名优先完整显示：放不下时换行，不用省略号截断。 */
					' #modal_overlay .homeproxy-score-tbl .nm { white-space: normal;' +
					' overflow: visible; text-overflow: clip; word-break: break-word; line-height: 1.35; }' +
					/* 手机上 90vw 弹窗放不下 640px 固定表：隐藏通常为空的速度列，
					   把宽度让给节点名。 */
					'@media (max-width: 640px) {' +
					' #modal_overlay .homeproxy-score-tbl { min-width: 0; table-layout: fixed; }' +
					' #modal_overlay .homeproxy-score-tbl .sp { display: none; }' +
					' #modal_overlay .homeproxy-score-tbl th,' +
					' #modal_overlay .homeproxy-score-tbl td { padding: 6px 6px; }' +
					' #modal_overlay .homeproxy-score-tbl .rk { width: 24px; }' +
					' #modal_overlay .homeproxy-score-tbl .dl { width: 58px; }' +
					' #modal_overlay .homeproxy-score-tbl .ls { width: 42px; }' +
					' #modal_overlay .homeproxy-score-tbl .dg { width: 44px; }' +
					' #modal_overlay .homeproxy-score-tbl .sc { width: 40px; }' +
					' }' ].join('')),
				E('div', { 'style': 'max-height:60vh;overflow:auto;-webkit-overflow-scrolling:touch' }, [
					E('table', { 'class': 'homeproxy-score-tbl' }, [
						E('thead', {}, [ E('tr', {}, [
							E('th', { 'class': 'rk' }, [ '#' ]),
							E('th', { 'class': 'nm' }, [ _('Node') ]),
							E('th', { 'class': 'dl' }, [ _('Latency') ]),
							E('th', { 'class': 'ls' }, [ _('Loss') ]),
							E('th', { 'class': 'sp' }, [ _('Speed') ]),
							E('th', { 'class': 'dg' }, [ _('Degraded') ]),
							E('th', { 'class': 'sc' }, [ _('Score') ])
						]) ]),
						E('tbody', {}, rows)
					])
				]),
				E('div', { 'class': 'right' }, [
					E('button', { 'class': 'btn cbi-button', 'click': ui.hideModal }, [ _('Close') ])
				])
			]);
		});
	}

	/* 异步填充：先返回（下方）带「加载中」的 container，评分数据回来后再
	   原地填充。不阻塞首屏 —— 这正是把本页拆出来、异步化的目的。 */
	L.resolveDefault(callScoreStatus(), {}).then((ret) => {
		const groups = ret.groups || [];
		const scoring = ret.scoring === true;   /* 是否正在评分（评分器锁存在） */
		const core_running = ret.core_running !== false;   /* 内核是否在跑（false=未运行，数据为历史快照） */
		if (!groups.length) {
			dom.content(container, E('div', { 'class': 'homeproxy-score-empty' }, [
				_('No policy group is using comprehensive score mode.')
			]));
			return;
		}
		const cards = groups.map((g) => {
			const rows = (g.top || []).map((m, i) => E('tr', {}, [
				E('td', { 'class': 'rk' }, [ String(i + 1) ]),
				E('td', { 'class': 'nm', 'title': m.name }, [ m.name ]),
				E('td', { 'class': 'dl' }, [ '%d ms'.format(m.delay) ]),
				E('td', { 'class': 'ls' }, [ fmtLoss(m) ]),
				E('td', { 'class': 'sp' }, [ fmtSpeed(m) ]),
				E('td', { 'class': 'dg' }, [ m.deg ? E('b', { 'class': 'homeproxy-deg-yes' }, [ _('Yes') ]) : '—' ]),
				E('td', { 'class': 'sc', 'style': core_running ? '' : 'color:var(--hp-text-faint)' }, [ String(m.score) ])
			]));
			const hasTop = rows.length > 0;
			/* 上次评分时间：年月日 + 时:分（秒不显示） */
			const fmtScored = (ts) => {
				if (!ts)
					return '—';
				const d = new Date(ts * 1000);
				const p2 = (n) => (n < 10 ? '0' + n : '' + n);
				return d.getFullYear() + '-' + p2(d.getMonth() + 1) + '-' + p2(d.getDate()) + ' ' + p2(d.getHours()) + ':' + p2(d.getMinutes());
			};
			return E('div', { 'class': 'homeproxy-score-card' }, [
				E('div', { 'class': 'homeproxy-score-hd' }, [
					E('div', { 'class': 'ttl' }, [
						/* P3：去掉 emoji 噪点；工作模式收进标题 tooltip（不再挤占标题行）；
						   保留「上次评分」与「可用/总数」两条真正有用的状态。 */
						E('h3', { 'title': _('Auto select (comprehensive score)') }, [ g.tag ]),
						E('span', { 'class': 'stat' }, [ _('Last scored') + ' ' + fmtScored(g.updated) ]),
						E('span', { 'class': 'stat stat-avail' }, [ _('Available / Total') + ' ' + '%d / %d'.format(g.ok, g.total) ])
					]),
					/* 「评分中」只在评分器真的在跑时显示（rpcd 查 score_nodes.lock）。
					   以前是无条件静态渲染，导致永远显示、误导用户以为一直评分中。 */
					scoring ? E('span', { 'class': 'homeproxy-score-badge' }, [ _('Scoring') ]) : ''
				]),
				E('div', { 'class': 'homeproxy-score-kv' }, [
					E('div', { 'class': 'kv-sp' }, [ ]),
					E('div', { 'class': 'kv-cur' }, [ E('span', {}, [ _('Current') ]), E('b', { 'title': g.now || '—' }, [ g.now || '—' ]) ]),
					E('div', {}, [ E('span', {}, [ _('Latency') ]), E('b', {}, [ g.now_delay != null ? '%d ms'.format(g.now_delay) : '—' ]) ]),
					E('div', {}, [ E('span', {}, [ _('Loss') ]), E('b', {}, [ fmtLoss({ loss: g.now_loss }) ]) ]),
					E('div', {}, [ E('span', {}, [ _('Speed') ]), E('b', {}, [ fmtSpeed({ speed: g.now_speed }) ]) ]),
					E('div', {}, [ E('span', {}, [ _('Degraded') ]), E('b', { 'class': g.now_deg ? 'homeproxy-deg-yes' : '' }, [ g.now_deg ? _('Yes') : '—' ]) ]),
					E('div', {}, [ E('span', {}, [ _('Score') ]), E('b', { 'class': 'hl', 'style': core_running ? '' : 'color:var(--hp-text-faint)', 'title': core_running ? '' : _('Stale snapshot — core not running') }, [ String(g.score) ]) ])
				]),
				hasTop ? E('div', { 'class': 'homeproxy-score-title' }, [
					_('Top 3 by score'),
					/* P3 bridging：一句说明「上方 kv 是当前选中节点、这里是组内按综合分的前三名」，
					   让新用户不被两段数字搞混。 */
					E('span', { 'class': 'score-hint', 'style': 'font-weight:400;margin-left:8px' }, [
						'— ' + _('ranked within this group; the row above is the current pick')
					])
				]) : '',
				hasTop ? E('div', { 'class': 'homeproxy-score-scroll' }, [
					E('table', { 'class': 'homeproxy-score-tbl' }, [
					E('thead', {}, [ E('tr', {}, [
						E('th', { 'class': 'rk' }, [ '#' ]), E('th', { 'class': 'nm' }, [ _('Node') ]),
						E('th', { 'class': 'dl' }, [ _('Latency') ]),
						E('th', { 'class': 'ls' }, [ _('Loss') ]),
						E('th', { 'class': 'sp' }, [ _('Speed') ]),
						E('th', { 'class': 'dg' }, [ _('Degraded') ]),
						E('th', { 'class': 'sc' }, [ _('Score') ])
					]) ]),
						E('tbody', {}, rows)
					])
				]) : E('div', { 'class': 'homeproxy-score-nodata' }, [ _('No available node data yet.') ]),
				E('div', { 'class': 'homeproxy-score-ft' }, [
					E('span', {}, [ '%d'.format(g.total) + ' ' + _('members') ]),
					E('a', {
						'role': 'button',
						'tabindex': '0',
						'click': ui.createHandlerFn(this, () => showMembers(g.tag)),
						'keydown': ui.createHandlerFn(this, (ev) => {
							if (ev.key === 'Enter' || ev.key === ' ' || ev.key === 'Spacebar') {
								ev.preventDefault();
								showMembers(g.tag);
							}
						})
					}, [ _('View all') + ' ↗' ])
				])
			]);
		});
		if (!core_running) {
			/* P1 阻断式告警：内核未运行 → 下列评分/节点数据全是历史快照，不代表
			   当前可用性。用 danger 横幅明确告诉用户，避免误读"一切正常"。 */
			/* 内核未运行的横幅里给一个「启动服务」直达按钮，省得用户再去找入口
			   （critique P3）。用 LuCI 标准 rc.init 调用启动 homeproxy。 */
			const callStartService = rpc.declare({
				object: 'rc', method: 'init',
				params: ['name', 'action']
			});
			const startBtn = E('button', {
				'class': 'btn cbi-button',
				'style': 'margin-left: 8px',
				'click': ui.createHandlerFn(this, () => {
					startBtn.disabled = true;
					startBtn.textContent = _('Starting…');
					return L.resolveDefault(callStartService('homeproxy', 'start'), {})
						.then(() => {
							/* 明确告知即将自动刷新，避免"点了页面空白=点坏了"的焦虑。 */
							startBtn.textContent = _('Restarting, page will refresh…');
							window.setTimeout(() => window.location.reload(), 3000);
						})
						.catch(() => { startBtn.disabled = false; startBtn.textContent = _('Start service'); });
				})
			}, [ _('Start service') ]);
			dom.content(container, [
				E('div', { 'class': 'homeproxy-core-alert', 'role': 'alert' }, [
					E('div', {}, [ E('b', {}, [ '⚠ ' + _('sing-box core is not running.') ]), ' ',
						_('The scores and node data below are historical snapshots and do not reflect current availability. Please start the service to get live data.') ]),
					E('div', { 'style': 'margin-top:8px' }, [ startBtn ])
				])
			].concat(cards));
		} else {
			dom.content(container, cards);
		}
	});

	/* 同步返回带「加载中」骨架的容器；上面的 RPC 填充是异步的。 */
	return E('div', { 'class': 'homeproxy-score-wrap' }, [ buildToolbar(), container ]);
}

/* Brand logos are inlined so the cards render without external assets and
   without pulling remote images into the router's web UI. */
const connLogos = {
	aliyun: '<svg viewBox="0 0 24 24" xmlns="http://www.w3.org/2000/svg" width="24" height="24">' +
		'<path fill="#ff6a00" d="M7.2 18.6a4.7 4.7 0 0 1 0-9.4 6.6 6.6 0 0 1 12.4 1.6 4 4 0 0 1-1.1 7.8z"/>' +
		'</svg>',
	google: '<svg viewBox="0 0 48 48" xmlns="http://www.w3.org/2000/svg" width="24" height="24">' +
		'<path fill="#ea4335" d="M24 9.5c3.54 0 6.71 1.22 9.21 3.6l6.85-6.85C35.9 2.38 30.47 0 24 0 14.62 0 6.51 5.38 2.56 13.22l7.98 6.19C12.43 13.72 17.74 9.5 24 9.5z"/>' +
		'<path fill="#4285f4" d="M46.98 24.55c0-1.57-.15-3.09-.38-4.55H24v9.02h12.94c-.58 2.96-2.26 5.48-4.78 7.18l7.73 6c4.51-4.18 7.09-10.36 7.09-17.65z"/>' +
		'<path fill="#fbbc05" d="M10.53 28.59c-.48-1.45-.76-2.99-.76-4.59s.27-3.14.76-4.59l-7.98-6.19C.92 16.46 0 20.12 0 24c0 3.88.92 7.54 2.56 10.78l7.97-6.19z"/>' +
		'<path fill="#34a853" d="M24 48c6.48 0 11.93-2.13 15.89-5.81l-7.73-6c-2.15 1.45-4.92 2.3-8.16 2.3-6.26 0-11.57-4.22-13.47-9.91l-7.98 6.19C6.51 42.62 14.62 48 24 48z"/>' +
		'</svg>',
	github: '<svg viewBox="0 0 16 16" xmlns="http://www.w3.org/2000/svg" width="24" height="24">' +
		'<path fill="#1f2328" d="M8 0c4.42 0 8 3.58 8 8a8.013 8.013 0 0 1-5.45 7.59c-.4.08-.55-.17-.55-.38 0-.27.01-1.13.01-2.2 0-.75-.25-1.23-.54-1.48 1.78-.2 3.65-.88 3.65-3.95 0-.88-.31-1.59-.82-2.15.08-.2.36-1.02-.08-2.12 0 0-.67-.22-2.2.82-.64-.18-1.32-.27-2-.27-.68 0-1.36.09-2 .27-1.53-1.04-2.2-.82-2.2-.82-.44 1.1-.16 1.92-.08 2.12-.51.56-.82 1.28-.82 2.15 0 3.06 1.86 3.75 3.64 3.95-.23.2-.44.55-.51 1.07-.46.21-1.61.55-2.33-.66-.15-.24-.6-.83-1.23-.82-.67.01-.27.38.01.53.34.19.73.9.82 1.13.16.45.68.78 1.31.94 0 .67.01 1.3.01 1.49 0 .21-.15.45-.55.38A7.995 7.995 0 0 1 0 8c0-4.42 3.58-8 8-8Z"/>' +
		'</svg>',
	youtube: '<svg viewBox="0 0 24 24" xmlns="http://www.w3.org/2000/svg" width="24" height="24">' +
		'<path fill="#ff0033" d="M23.498 6.186a3.016 3.016 0 0 0-2.122-2.136C19.505 3.545 12 3.545 12 3.545s-7.505 0-9.377.505A3.017 3.017 0 0 0 .502 6.186C0 8.07 0 12 0 12s0 3.93.502 5.814a3.016 3.016 0 0 0 2.122 2.136c1.871.505 9.376.505 9.376.505s7.505 0 9.377-.505a3.015 3.015 0 0 0 2.122-2.136C24 15.93 24 12 24 12s0-3.93-.502-5.814zM9.545 15.568V8.432L15.818 12l-6.273 3.568z"/>' +
		'</svg>'
};


return view.extend({
	render() {
		hp.installTokens();

		/* renderScoreCards() 现在同步返回一个带「加载中」骨架的容器，
		   评分数据（score_status RPC）在后台异步填进去。所以本页首屏
		   立即渲染完成，数据后到 —— 不阻塞、不拖累一级选项卡切换。 */
		const grid = renderScoreCards();

		return E('div', [ E('style', [ css ]), grid ]);
	},
	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
