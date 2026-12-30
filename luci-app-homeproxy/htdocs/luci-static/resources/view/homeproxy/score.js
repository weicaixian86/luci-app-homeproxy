/*
 * SPDX-License-Identifier: GPL-2.0-only
 *
 * 「综合评分」一级选项卡（2026-12-06 从 status.js 拆出）。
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
.homeproxy-score-toolbar .homeproxy-score-btn-primary { font-weight: 700; } \
.homeproxy-score-toolbar .homeproxy-score-btn-secondary {	\
	background: var(--hp-panel); border: 1px solid var(--hp-line);	\
	color: var(--hp-text-body); font-weight: 500; box-shadow: none;	\
}						\
.homeproxy-score-toolbar .homeproxy-score-btn-secondary:hover {	\
	background: var(--hp-inset); color: var(--hp-text-strong);	\
}						\
.homeproxy-score-toolbar button[disabled] { opacity: .55; cursor: not-allowed; } \
.homeproxy-score-settings {			\
	margin: 0 0 14px 0;			\
	background: var(--hp-surface);		\
	border-radius: 8px;			\
	box-shadow: var(--hp-shadow);		\
	overflow: hidden;			\
}						\
.homeproxy-score-settings > summary {		\
	cursor: pointer;			\
	padding: 12px 16px;			\
	font-weight: 700;			\
	color: var(--hp-text-strong);		\
	list-style: none;			\
	display: flex;				\
	align-items: baseline;			\
	gap: 10px;				\
	flex-wrap: wrap;			\
}						\
.homeproxy-score-settings > summary::-webkit-details-marker { display: none; } \
.homeproxy-score-settings > summary .hint { font-weight: 400; font-size: 12.5px; color: var(--hp-text-muted); } \
.homeproxy-score-settings .cfg {			\
	display: grid;				\
	grid-template-columns: repeat(auto-fit, minmax(190px, 1fr)); \
	gap: 12px 14px;				\
	padding: 0 16px 14px;			\
	border-top: 1px solid var(--hp-line-soft); \
	padding-top: 14px;			\
}						\
.homeproxy-score-settings label {		\
	display: flex;				\
	flex-direction: column;			\
	gap: 4px;				\
	font-size: 12.5px;			\
	color: var(--hp-text-muted);		\
}						\
.homeproxy-score-settings input[type="number"],	\
.homeproxy-score-settings input[type="text"],	\
.homeproxy-score-settings select {		\
	width: 100%;				\
	box-sizing: border-box;			\
	min-height: 34px;			\
	padding: 4px 8px;			\
	border: 1px solid var(--hp-line);	\
	border-radius: 5px;			\
	background: var(--hp-panel);		\
	color: var(--hp-text-body);		\
}						\
.homeproxy-score-settings .row {		\
	grid-column: 1 / -1;			\
	display: flex;				\
	gap: 12px;				\
	align-items: center;			\
	flex-wrap: wrap;			\
}						\
.homeproxy-score-settings .row .hint { font-size: 12px; color: var(--hp-text-faint); } \
.homeproxy-score-settings .chk { flex-direction: row; align-items: center; gap: 8px; } \
.homeproxy-score-settings .chk input { width: auto; min-height: 0; } \
.homeproxy-score-settings .grp {			\
	grid-column: 1 / -1;			\
	display: grid;				\
	grid-template-columns: repeat(auto-fit, minmax(190px, 1fr)); \
	gap: 12px 14px;				\
}						\
.homeproxy-score-settings .grp > h5 {		\
	grid-column: 1 / -1;			\
	margin: 0;				\
	font-size: 13px;			\
	font-weight: 700;			\
	color: var(--hp-text-strong);		\
	display: flex;				\
	align-items: baseline;			\
	gap: 8px;				\
	flex-wrap: wrap;			\
}						\
.homeproxy-score-settings .grp > h5 .sub {	\
	font-weight: 400; font-size: 12px; color: var(--hp-text-muted); \
}						\
.homeproxy-score-settings .grp + .grp {		\
	border-top: 1px solid var(--hp-line-soft); \
	padding-top: 13px;			\
}						\
.homeproxy-score-settings .grp > .span { grid-column: 1 / -1; } \
	/* 分组内的子网格：让「调度」和「测速参数」各自独占整行、内部再按列排。 */	\
	/* 不这么拆的话，调度字段在 daily/weekly 模式下只占 2~3 格，后面的	\
	   「单节点线程数」会被 auto-fit 补进同一行的空格里（用户反馈的排版问题）。 */	\
.homeproxy-score-settings .sub-grp {		\
	grid-column: 1 / -1;			\
	display: grid;				\
	grid-template-columns: repeat(auto-fit, minmax(190px, 1fr)); \
	gap: 12px 14px;				\
}						\
.homeproxy-score-settings-status { font-size: 12.5px; color: var(--hp-text-muted); } \
.homeproxy-speed-status { font-size: 12.5px; color: var(--hp-text-muted); } \
.homeproxy-score-card {\
	background: var(--hp-surface);\
	border: 1px solid var(--hp-line-faint);\
	border-radius: 12px;\
	box-shadow: var(--hp-shadow);\
	overflow: hidden;\
}\
.homeproxy-score-head {\
	border-bottom: 1px solid var(--hp-line-soft);\
	background: linear-gradient(135deg,var(--hp-ok-grad-a),var(--hp-surface) 72%);\
}\
.homeproxy-score-hd {\
	display: flex; align-items: flex-start; justify-content: space-between;\
	flex-wrap: wrap; gap: 8px 12px; padding: 14px 16px 8px;\
}\
.homeproxy-score-hd .ttl { display: flex; align-items: center; min-width: 0; gap: 8px; flex: 1 1 auto; }\
.homeproxy-score-hd h3 { margin: 0; min-width: 0; color: var(--hp-text-strong); font-size: 17px; font-weight: 700; letter-spacing: .2px; line-height: 1.25; word-break: break-word; }\
.homeproxy-score-hd h3::before { content: ""; display: inline-block; width: 7px; height: 7px; margin-right: 8px; border-radius: 50%; background: var(--hp-ok); vertical-align: 2px; }\
.homeproxy-score-hd-right { display: flex; align-items: center; justify-content: flex-end; gap: 8px; flex-wrap: wrap; margin-left: auto; }\
.homeproxy-score-avail { display: inline-flex; align-items: baseline; gap: 5px; padding: 4px 9px; border-radius: 999px; background: var(--hp-ok-mint); color: var(--hp-ok-deep); font-size: 10.5px; font-weight: 600; white-space: nowrap; }\
.homeproxy-score-avail > span { font-weight: 500; opacity: .8; }\
.homeproxy-score-avail > b { font-size: 11.5px; font-variant-numeric: tabular-nums; }\
.homeproxy-score-badge { font-size: 12px; background: var(--hp-ok-mint); color: var(--hp-ok-deep);\
	padding: 2px 10px; border-radius: 10px; font-weight: 600; white-space: nowrap; }\
.homeproxy-score-legend { display: inline-flex; align-items: center; gap: 8px;\
	font-size: 11px; font-weight: 600; color: var(--hp-text-muted); white-space: nowrap; }\
.homeproxy-score-legend > i { display: inline-flex; align-items: center; gap: 3px; font-style: normal; }\
.homeproxy-score-legend > i::before { content: ""; width: 7px; height: 7px; border-radius: 50%; background: currentColor; }\
.homeproxy-score-legend > .tier-good { color: var(--hp-ok); }\
.homeproxy-score-legend > .tier-warn { color: var(--hp-warn); }\
.homeproxy-score-legend > .tier-bad { color: var(--hp-danger); }\
.homeproxy-score-meta { display: flex; align-items: center; flex-wrap: wrap; gap: 6px; padding: 0 16px 12px; }\
.homeproxy-score-meta .stat { display: inline-flex; align-items: baseline; gap: 6px; padding: 4px 8px; border: 1px solid var(--hp-line-faint); border-radius: 6px; background: var(--hp-surface); color: var(--hp-text-muted); font-size: 10.5px; white-space: nowrap; }\
.homeproxy-score-meta .stat > b { color: var(--hp-text-body); font-size: 11px; font-weight: 600; font-variant-numeric: tabular-nums; }\
.homeproxy-score-current { display: grid; gap: 12px; padding: 14px 18px 16px; border-bottom: 1px solid var(--hp-line-soft); }\
.homeproxy-score-current-main { display: flex; align-items: flex-start; justify-content: space-between; gap: 16px; min-width: 0; }\
.homeproxy-score-current-id { display: flex; flex-direction: column; gap: 3px; min-width: 0; }\
.homeproxy-score-current-k { color: var(--hp-text-muted); font-size: 10.5px; font-weight: 600; letter-spacing: .6px; line-height: 1.15; }\
.homeproxy-score-current-name { color: var(--hp-text-strong); font-size: 18px; font-weight: 700; line-height: 1.3; word-break: break-word; }\
.homeproxy-score-current-score { display: flex; flex-direction: column; align-items: flex-end; gap: 2px; flex: 0 0 auto; min-width: 78px; }\
.homeproxy-score-current-score-line { display: flex; align-items: baseline; gap: 5px; line-height: 1; }\
.homeproxy-score-current-score-num { color: var(--hp-ok); font-size: 26px; font-weight: 700; line-height: 1; font-variant-numeric: tabular-nums; }\
.homeproxy-score-current-score-split { color: var(--hp-text-muted); font-size: 10.5px; font-weight: 600; line-height: 1.1; white-space: nowrap; font-variant-numeric: tabular-nums; }\
.homeproxy-score-current-score .homeproxy-score-bar { width: 88px; margin-top: 5px; align-self: flex-end; }\
.homeproxy-score-current.tier-warn .homeproxy-score-current-score-num { color: var(--hp-warn); }\
.homeproxy-score-current.tier-bad .homeproxy-score-current-score-num { color: var(--hp-danger); }\
.homeproxy-score-current.tier-none .homeproxy-score-current-score-num, .homeproxy-score-current.is-stale .homeproxy-score-current-score-num { color: var(--hp-text-muted); }\
.homeproxy-score-current.is-stale .homeproxy-score-current-score-split { color: var(--hp-text-faint); }\
.homeproxy-score-current-metrics { display: grid; grid-template-columns: repeat(4,minmax(0,1fr)); gap: 8px; }\
.homeproxy-score-current-metrics > div { display: flex; flex-direction: column; gap: 3px; min-width: 0; padding: 8px 10px; border-radius: 8px; background: var(--hp-inset); }\
.homeproxy-score-current-metrics > div > span { color: var(--hp-text-muted); font-size: 10px; line-height: 1.15; white-space: nowrap; }\
.homeproxy-score-current-metrics > div > b { color: var(--hp-text-body); font-size: 14px; font-weight: 600; line-height: 1.2; white-space: nowrap; font-variant-numeric: tabular-nums; }\
.homeproxy-score-title { display: flex; align-items: center; gap: 7px; flex-wrap: wrap; padding: 12px 18px 7px; color: var(--hp-text-muted); font-size: 12px; font-weight: 600; letter-spacing: .3px; }\
.homeproxy-score-title::before { content: ""; flex: 0 0 auto; width: 3px; height: 12px; border-radius: 2px; background: var(--hp-ok); }\
.homeproxy-score-title .score-hint { margin-left: 2px !important; color: var(--hp-text-faint); font-weight: 400; }\
table.homeproxy-score-tbl { width: 100%; border-collapse: collapse; font-size: 14px; table-layout: fixed; } \
.homeproxy-score-tbl th { text-align: center; padding: 7px 18px; color: var(--hp-text-muted); \
	font-weight: 600; font-size: 12.5px; background: var(--hp-wash); border-bottom: 1px solid var(--hp-line-faint); } \
.homeproxy-score-tbl td { padding: 8px 18px; border-bottom: 1px solid var(--hp-line-fainter); } \
.homeproxy-score-tbl tbody tr:last-child td { border-bottom: 0; } \
.homeproxy-score-tbl .rk { width: 40px; color: var(--hp-text-faint); text-align: center; } \
.homeproxy-score-tbl .dl { width: 116px; white-space: nowrap; text-align: center; color: var(--hp-text-body); } \
.homeproxy-score-tbl .sc { width: 96px; text-align: center; padding-left: 4px; padding-right: 4px; } \
.homeproxy-score-tbl td.sc { color: var(--hp-text-body); font-weight: 700; } \
.homeproxy-score-tbl td.sc .score-num { display: block; font-size: 16px; line-height: 1.1; font-variant-numeric: tabular-nums; } \
.homeproxy-score-tbl td.sc .score-split { display: block; margin-top: 1px; font-size: 11px; line-height: 1.2; \
	font-weight: 600; color: var(--hp-text-muted); font-variant-numeric: tabular-nums; white-space: nowrap; } \
.homeproxy-score-bar { display: flex; width: 48px; height: 4px; border-radius: 999px; \
	overflow: hidden; background: var(--hp-inset); } \
.homeproxy-score-bar > i { display: block; height: 100%; } \
.homeproxy-score-bar > .b { background: var(--hp-ok); } \
.homeproxy-score-bar > .s { background: var(--hp-accent); } \
.homeproxy-score-bar.kv-bar { margin: 2px auto 0; } \
.homeproxy-score-tbl td.sc .homeproxy-score-bar { margin: 3px auto 0; } \
.tier-warn .homeproxy-score-bar > .b { background: var(--hp-warn); } \
.tier-bad .homeproxy-score-bar > .b { background: var(--hp-danger); } \
.is-stale .homeproxy-score-bar > .b, \
.is-stale .homeproxy-score-bar > .s { background: var(--hp-text-faint); } \
.homeproxy-score-tbl td.sc.tier-good .score-num { color: var(--hp-ok); } \
.homeproxy-score-tbl td.sc.tier-warn .score-num { color: var(--hp-warn); } \
.homeproxy-score-tbl td.sc.tier-bad .score-num { color: var(--hp-danger); } \
.homeproxy-score-tbl td.sc.tier-none .score-num { color: var(--hp-text-muted); } \
.homeproxy-score-tbl td.sc.is-stale .score-num, \
.homeproxy-score-tbl td.sc.is-stale .score-split { color: var(--hp-text-faint); } \
.homeproxy-score-tbl .ls { width: 68px; white-space: nowrap; text-align: center; color: var(--hp-text-body); } \
.homeproxy-score-tbl .sp { width: 112px; white-space: nowrap; text-align: center; color: var(--hp-text-body); } \
.homeproxy-score-tbl .dg { width: 74px; text-align: center; } \
.homeproxy-score-tbl .nm { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; } \
/* 表头与数据上下对齐：序号/延迟/评分表头居中，节点列表头左对齐（与数据一致） */ \
.homeproxy-score-tbl th.nm { text-align: left; } \
.homeproxy-score-ft { padding: 10px 16px; font-size: 12px; color: var(--hp-text-muted);\
	display: flex; justify-content: space-between; align-items: center; gap: 8px;\
	border-top: 1px solid var(--hp-line-fainter); }\
.homeproxy-score-ft a { cursor: pointer; color: var(--hp-ok-deep); font-weight: 600;\
	display: inline-flex; align-items: center; gap: 2px; padding: 6px 9px;\
	margin: -6px -9px; border-radius: 999px; background: var(--hp-ok-mint);\
	text-decoration: none; }\
.homeproxy-score-empty { padding: 16px 18px; font-size: 14px; color: var(--hp-text-muted); } \
.homeproxy-core-alert { margin: 0 auto 12px; max-width: 860px; padding: 10px 14px; \
	border-radius: 8px; background: var(--hp-danger-bg); color: var(--hp-danger); font-size: 13px; line-height: 1.5; \
	border: 1px solid var(--hp-danger-line); } \
.homeproxy-score-nodata { padding: 10px 18px 14px; font-size: 13px; color: var(--hp-text-faint); } \
	/* 响应式：宽屏保留表格；窄屏改成卡片式排行，速度列不隐藏，节点名换行完整显示。 */	\
	.homeproxy-score-scroll { overflow-x: auto; -webkit-overflow-scrolling: touch; }	\
	table.homeproxy-score-tbl { min-width: 672px; }	\
	@media (max-width: 640px) {			\
		.homeproxy-score-head { background: linear-gradient(135deg,var(--hp-ok-grad-a),var(--hp-surface) 78%); }\
		.homeproxy-score-hd { padding: 13px 14px 7px; gap: 7px 8px; align-items: center; }\
		.homeproxy-score-hd h3 { font-size: 17px; }\
		.homeproxy-score-hd-right { gap: 6px; }\
		.homeproxy-score-avail { padding: 3px 8px; font-size: 10px; gap: 4px; }\
		.homeproxy-score-avail > b { font-size: 11px; }\
		.homeproxy-score-legend { gap: 6px; font-size: 9.5px; }\
		.homeproxy-score-meta { padding: 0 14px 12px; gap: 5px; }\
		.homeproxy-score-meta .stat { padding: 0; border: 0; background: transparent; gap: 4px; font-size: 10px; }\
		.homeproxy-score-meta .stat + .stat::before { content: "·"; color: var(--hp-text-faint); margin-right: 4px; }\
		.homeproxy-score-meta .stat > b { font-size: 10.5px; }\
		.homeproxy-score-current { padding: 12px 14px 14px; gap: 10px; }\
		.homeproxy-score-current-name { font-size: 17px; }\
		.homeproxy-score-current-score-num { font-size: 24px; }\
		.homeproxy-score-current-score .homeproxy-score-bar { width: 82px; }\
		.homeproxy-score-current-metrics { gap: 6px; }\
		.homeproxy-score-current-metrics > div { padding: 7px 8px; }\
		.homeproxy-score-current-metrics > div > span { font-size: 9.5px; }\
		.homeproxy-score-current-metrics > div > b { font-size: 13px; }\
		.homeproxy-score-title, .homeproxy-score-ft { padding-left: 14px; padding-right: 14px; }\
		.homeproxy-score-scroll { overflow: visible; }			\
		table.homeproxy-score-tbl { display: block; width: 100%; min-width: 0; table-layout: auto; }	\
		.homeproxy-score-tbl thead { display: none; }			\
		.homeproxy-score-tbl tbody { display: block; }			\
		.homeproxy-score-tbl tbody tr { display: flex; flex-wrap: wrap; align-items: flex-start;	\
			gap: 2px 8px; padding: 8px 10px 9px;	\
			border-bottom: 1px solid var(--hp-line-fainter); }	\
		.homeproxy-score-tbl tbody tr:last-child { border-bottom: 0; }	\
		.homeproxy-score-tbl tbody tr::after { content: ""; flex-basis: 100%;	\
			height: 0; order: 2; }			\
		.homeproxy-score-tbl th, .homeproxy-score-tbl td { padding: 0; border-bottom: 0; }	\
		.homeproxy-score-tbl td { display: block; }			\
		.homeproxy-score-tbl .rk { order: 0; flex: 0 0 26px; height: 24px; display: flex;\
			align-items: center; justify-content: center; align-self: flex-start;\
			padding: 0; border-radius: 7px; background: var(--hp-inset);\
			color: var(--hp-text-muted); font-size: 11px; font-weight: 700; }\
		.homeproxy-score-tbl tbody tr:first-child .rk { background: var(--hp-ok-mint); color: var(--hp-ok-deep); }\
		.homeproxy-score-tbl .nm { order: 1; flex: 1 1 150px; min-width: 0; width: auto;\
			padding-top: 2px; white-space: normal; overflow: visible; text-overflow: clip;\
			word-break: break-word; font-size: 13.5px; font-weight: 600; line-height: 1.3; }\
		.homeproxy-score-tbl .sc { order: 2; flex: 0 0 62px; margin-left: auto;\
			align-self: flex-start; width: auto; padding: 0; text-align: center; }\
		.homeproxy-score-tbl .dl, .homeproxy-score-tbl .ls,\
		.homeproxy-score-tbl .sp, .homeproxy-score-tbl .dg {\
			flex: 1 1 auto; width: auto; white-space: nowrap; text-align: left;\
			font-size: 12px; line-height: 1.2; font-variant-numeric: tabular-nums; }\
		.homeproxy-score-tbl .dl { order: 3; flex: 1 1 56px; white-space: normal; overflow-wrap: break-word; }\
		.homeproxy-score-tbl .ls { order: 4; flex: 1 1 40px; }\
		.homeproxy-score-tbl .sp { order: 5; flex: 1 1 62px; }\
		.homeproxy-score-tbl .dg { order: 6; flex: 1 1 40px; }\
		.homeproxy-score-tbl td.dl::before, .homeproxy-score-tbl td.ls::before,\
		.homeproxy-score-tbl td.sp::before, .homeproxy-score-tbl td.dg::before {\
			content: attr(data-label); display: block; margin-bottom: 1px;\
			font-size: 10px; line-height: 1.15; font-weight: 400; color: var(--hp-text-faint); }\
		.homeproxy-score-tbl td.sc .score-num { font-size: 18px; }\
		.homeproxy-score-tbl td.sc .score-split { font-size: 10.5px; }\
		.homeproxy-check-all { width: 100%; min-height: 44px; }			\
	}			\
	@media (max-width: 339px) {			\
		.homeproxy-score-hd { align-items: flex-start; }	\
		.homeproxy-score-hd-right { flex: 1 1 100%; margin-left: 0; justify-content: flex-start; }	\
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
	/* 三个手动入口（2026-12-07 用户定稿，语义严格区分）：
	     score_group_update → 只做基础评分（延时/丢包/退化）
	     score_speed_update → 只做速度评分（主动全量测速）
	     score_full_update  → 先测速再评分，即「全量评分」
	   三者都是后台脱管执行，前端只负责轮询状态。 */
	const callScoreUpdate = rpc.declare({
		object: 'luci.homeproxy',
		method: 'score_group_update',
		expect: { '': {} }
	});
	const callFullUpdate = rpc.declare({
		object: 'luci.homeproxy',
		method: 'score_full_update',
		expect: { '': {} }
	});
	const callSettingsGet = rpc.declare({
		object: 'luci.homeproxy',
		method: 'score_settings_get',
		expect: { '': {} }
	});
	const callSettingsSet = rpc.declare({
		object: 'luci.homeproxy',
		method: 'score_settings_set',
		params: ['settings'],
		expect: { '': {} }
	});
	const callSpeedStatus = rpc.declare({
		object: 'luci.homeproxy',
		method: 'score_speed_status',
		expect: { '': {} }
	});
	const callSpeedUpdate = rpc.declare({
		object: 'luci.homeproxy',
		method: 'score_speed_update',
		expect: { '': {} }
	});

	const container = E('div', { 'class': 'homeproxy-score-grid' }, [
		E('div', { 'class': 'homeproxy-score-empty' }, [ _('Loading...') ])
	]);

	/* 定时设置：基础评分（延时/丢包/退化）与主动全量测速。保存只重写
	   cron，不重启内核；测速按钮立即打一轮主动测速，完成后自动重算排行。 */
	function buildSettings() {
		const hint = E('span', { 'class': 'hint' }, [ _('Loading…') ]);
		const body = E('div', { 'class': 'cfg' }, [
			E('div', { 'class': 'homeproxy-score-empty' }, [ _('Loading…') ])
		]);
		/* 默认收起（2026-12-07 用户要求）：设置不是每次进页面都要改的东西，
		   展开会把评分排行挤到首屏之外。摘要行已带「基础评分每 X · 速度评分
		   每天 Y」，不展开也能看到当前配置。 */
		const panel = E('details', { 'class': 'homeproxy-score-settings' }, [
			E('summary', {}, [ E('b', {}, [ _('Full test settings') ]), hint ]),
			body
		]);

		/* 间隔的可读文本：≤ 60 分钟用「N 分钟」，超过 60 的整小时用「N 小时」，
		   其余（理论上不会出现）回退到分钟。基础评分和速度评分的下拉、摘要
		   共用这一个函数，避免两处口径漂移。 */
		const fmtInterval = (v) => {
			if (v > 60 && v % 60 === 0)
				return _('%d h').format(v / 60);
			return _('%d min').format(v);
		};

		/* 基础评分是必做项，列表里不含 0（关闭）；速度分才允许关闭。
		   allowOff=false 时即使传了 0 也会被过滤掉。 */
		const intervalValues = (cur, list, allowOff) => {
			let vals = list.slice();
			if (allowOff === false)
				vals = vals.filter((v) => v > 0);
			if (cur > 0 && vals.indexOf(cur) < 0) vals.push(cur);
			vals.sort((a, b) => a - b);
			return vals.map((v) => E('option', {
				'value': String(v),
				'selected': (v === cur) ? 'selected' : null
			}, [ v === 0 ? _('Off') : fmtInterval(v) ]));
		};
		const field = (label, input) => E('label', {}, [ label, input ]);

		/* 速度分调度的可读描述，摘要与「已保存」提示共用。 */
		const WEEKDAYS = [
			_('Sunday'), _('Monday'), _('Tuesday'), _('Wednesday'),
			_('Thursday'), _('Friday'), _('Saturday')
		];
		const speedSummary = (s) => {
			const m = s.score_speed_schedule || 'off';
			if (m === 'interval')
				return _('Speed test every %s').format(fmtInterval(s.score_speed_interval));
			if (m === 'daily')
				return _('Speed test daily at %s').format(s.score_speed_at || '04:00');
			if (m === 'weekly')
				return _('Speed test weekly on %s at %s').format(
					WEEKDAYS[s.score_speed_weekday || 0], s.score_speed_at || '04:00');
			return _('Speed test off');
		};
		const summaryText = (s) => {
			/* 基础评分没有「关闭」态：值缺失或为 0 时按默认 10 分钟显示。 */
			const iv = s.score_update_interval || 10;
			return _('Score every %s').format(fmtInterval(iv)) + ' · ' + speedSummary(s);
		};

		L.resolveDefault(callSettingsGet(), {}).then((ret) => {
			const s = ret.settings || {
				score_update_interval: 10,
				score_probe_batch: 64,
				score_probe_retry: 1,
				score_probe_timeout: 2500,
				score_speed_schedule: 'off', score_speed_interval: 0,
				score_speed_at: '04:00', score_speed_weekday: 1,
				score_speed_threads: 1,
				score_speed_size: 2, score_speed_timeout: 5,
				score_speed_url: 'https://speed.cloudflare.com/__down'
			};
			/* 基础评分必做：不传 0（关闭），选项里也没有它。 */
			const baseSel = E('select', {}, intervalValues(s.score_update_interval,
				[3, 5, 10, 15, 20, 30, 40, 50, 60], false));
			/* 基础评分探测参数（2026-12-08 用户需求）：批大小 / 失败重试 /
			   单节点超时。后端超时落库为毫秒，这里按秒显示。批大小越小，
			   1 vCPU 设备的瞬时压力越低，但一轮全量耗时越长。 */
			const probeBatch = E('input', {
				'type': 'number', 'min': '1', 'max': '500', 'step': '1',
				'value': String(s.score_probe_batch ?? 64)
			});
			const probeRetry = E('input', {
				'type': 'number', 'min': '0', 'max': '3', 'step': '1',
				'value': String(s.score_probe_retry ?? 1)
			});
			const probeTimeout = E('input', {
				'type': 'number', 'min': '1', 'max': '10', 'step': '0.5',
				'value': String((s.score_probe_timeout ?? 2500) / 1000)
			});
			const modeSel = E('select', {}, [
				['off', _('Off (manual only)')],
				['interval', _('Every N minutes')],
				['daily', _('Every day at a fixed time')],
				['weekly', _('Every week on a fixed day/time')]
			].map(([v, label]) => E('option', {
				'value': v,
				'selected': (v === (s.score_speed_schedule || 'off')) ? 'selected' : null
			}, [ label ])));
			const speedSel = E('select', {}, intervalValues(s.score_speed_interval,
				[15, 30, 60, 120, 240, 360, 720, 1440]));
			const atInput = E('input', {
				'type': 'time', 'step': '60',
				'value': s.score_speed_at || '04:00'
			});
			const wdSel = E('select', {}, WEEKDAYS.map((label, i) => E('option', {
				'value': String(i),
				'selected': (i === (s.score_speed_weekday || 0)) ? 'selected' : null
			}, [ label ])));
			/* 数据量用下拉而不是数字框：常用档位就那几个，选起来比手输快，
			   也不会填出 37 MB 这种怪值。2 MB 是 200 节点场景的推荐档
			   （≈400 MB/轮），所以排在显眼位置并作为默认。 */
			const SIZE_PRESETS = [1, 2, 3, 5, 8, 10, 20, 50, 100];
			const sizeVals = SIZE_PRESETS.slice();
			if (s.score_speed_size > 0 && sizeVals.indexOf(s.score_speed_size) < 0)
				sizeVals.push(s.score_speed_size);
			sizeVals.sort((a, b) => a - b);
			const size = E('select', {}, sizeVals.map((v) => E('option', {
				'value': String(v),
				'selected': (v === s.score_speed_size) ? 'selected' : null
			}, [ _('%d MB').format(v) ])));
			const timeout = E('input', { 'type': 'number', 'min': '5', 'max': '60', 'step': '1', 'value': String(s.score_speed_timeout) });
			const url = E('input', { 'type': 'text', 'value': s.score_speed_url, 'spellcheck': 'false', 'autocomplete': 'off' });

			/* 线程上限跟着数据量走（与 score_speedtest.uc 的 max_threads 同一
			   公式）：每线程至少 256 KB，避免数据量太小时 TLS 握手时间盖过
			   传输时间、把快节点测成慢节点。界面以前固定给 1-8，选 1 MB + 8
			   线程会被后端静默降到 4 —— 用户以为设了 8，实际跑 4。这里联动
			   后下拉里只会出现真正会生效的值。 */
			const THREADS_HARD_MAX = 8;
			const maxThreadsFor = (sizeMb) => {
				const n = Math.floor((sizeMb || 1) * 1024 * 1024 / (256 * 1024));
				return Math.min(THREADS_HARD_MAX, Math.max(1, n));
			};
			const threads = E('select', {});
			const threadHint = E('span', { 'class': 'hint' }, []);
			const syncThreads = (preferred) => {
				const cap = maxThreadsFor(parseInt(size.value, 10) || 2);
				const want = (preferred != null) ? preferred
					: (parseInt(threads.value, 10) || s.score_speed_threads || 1);
				const cur = Math.min(cap, Math.max(1, want));
				dom.content(threads, Array.from({ length: cap }, (_, i) => E('option', {
					'value': String(i + 1),
					'selected': ((i + 1) === cur) ? 'selected' : null
				}, [ String(i + 1) ])));
				/* 只有真的被数据量压住时才解释一句，否则纯噪音。 */
				threadHint.textContent = (cap < THREADS_HARD_MAX)
					? _('At %d MB per node, at most %d threads keep ≥256 KB per stream.')
						.format(parseInt(size.value, 10) || 2, cap)
					: '';
			};
			syncThreads(s.score_speed_threads);
			size.addEventListener('change', () => syncThreads(null));

			/* 只显示当前调度模式需要的字段，避免三套控件同时挤在面板里。 */
			const atField = field(_('Test time'), atInput);
			const wdField = field(_('Test weekday'), wdSel);
			const intField = field(_('Test interval (min)'), speedSel);
			const syncMode = () => {
				const m = modeSel.value;
				intField.style.display = (m === 'interval') ? '' : 'none';
				atField.style.display = (m === 'daily' || m === 'weekly') ? '' : 'none';
				wdField.style.display = (m === 'weekly') ? '' : 'none';
			};
			modeSel.addEventListener('change', syncMode);

			const status = E('span', { 'class': 'homeproxy-score-settings-status' }, []);
			const saveBtn = E('button', { 'class': 'btn cbi-button cbi-button-apply', 'type': 'button' }, [ _('Save settings') ]);

			/* 预计耗时（2026-12-08 用户需求）：
			   基础分 = 分批准探测 + 每组约 5s 的组内预算；批越小、重试越多、
			   超时越长，估算越大。速度分逐节点串行，每节点最多「超时 + 2s」
			   （看门狗 sleep T 后再 sleep 2 才 kill -9），故上界约
			   节点数 × (超时 + 2s)。两者都随输入实时刷新。 */
			const trafficEl = E('div', { 'class': 'span homeproxy-score-settings-status' }, [
				_('Traffic per full test ≈ nodes × test size; lower the size if your plan is limited.')
			]);
			const baseEstimateEl = E('div', { 'class': 'span homeproxy-score-settings-status' }, []);
			const speedEstimateEl = E('div', { 'class': 'span homeproxy-score-settings-status' }, []);
			let estNodeCount = 0, estGroupCount = 0;

			const fmtSpan = (sec) => {
				sec = Math.max(1, Math.round(sec));
				if (sec < 120)
					return _('about %d s').format(sec);
				const mins = Math.round(sec / 60);
				if (mins < 60)
					return _('about %d min').format(mins);
				const h = Math.floor(mins / 60), m = mins % 60;
				return m
					? _('about %d h %d min').format(h, m)
					: _('about %d h').format(h);
			};
			const refreshBaseEstimate = () => {
				if (estNodeCount <= 0) { baseEstimateEl.textContent = ''; return; }
				const batch = Math.min(500, Math.max(1, parseInt(probeBatch.value, 10) || 64));
				const retry = Math.min(3, Math.max(0, parseInt(probeRetry.value, 10) || 0));
				const t = Math.min(10, Math.max(1, parseFloat(probeTimeout.value) || 2.5));
				const chunks = Math.ceil(estNodeCount / batch);
				/* 经验失败率 6%（237 实测 149/159）；失败节点按批重试。 */
				const failed = Math.max(1, Math.round(estNodeCount * 0.06));
				const retrySec = retry > 0 ? Math.ceil(failed / batch) * retry * t : 0;
				/* 每批至少等一个超时；每组另有约 5s 的组内预算（237 实测）。 */
				const totalSec = chunks * (t + 0.3) + retrySec + estGroupCount * 5;
				baseEstimateEl.textContent = _('Estimated base score duration: %s (%d nodes, batch %d, retry %d, timeout %ss).')
					.format(fmtSpan(totalSec), estNodeCount, batch, retry, t);
			};
			const refreshSpeedEstimate = () => {
				if (estNodeCount <= 0) { speedEstimateEl.textContent = ''; return; }
				const t = Math.min(60, Math.max(5, parseInt(timeout.value, 10) || 5));
				const th = Math.min(8, Math.max(1, parseInt(threads.value, 10) || 1));
				const mb = Math.min(100, Math.max(1, parseInt(size.value, 10) || 2));
				/* 上界：每节点最多等 timeout，再加 2s 的 kill 宽限。 */
				const totalSec = estNodeCount * (t + 2);
				speedEstimateEl.textContent = _('Estimated speed score duration (max): %s (%d nodes, %d threads, %d MB, %ds timeout).')
					.format(fmtSpan(totalSec), estNodeCount, th, mb, t);
			};
			const resolveTopology = () => {
				return Promise.all([
					L.resolveDefault(callScoreStatus(), {}),
					L.resolveDefault(callSpeedStatus(), {})
				]).then(([st, sp]) => {
					const groups = (st && st.groups) || [];
					estGroupCount = groups.length;
					let n = parseInt(sp && sp.total, 10) || 0;
					if (!n) {
						groups.forEach((g) => {
							const t = parseInt(g.total, 10) || 0;
							if (t > n) n = t;
						});
					}
					estNodeCount = n;
					return n;
				}).catch(() => 0);
			};

			const payload = () => ({
				/* 基础评分必做：下拉里没有 0，兜底也用 10 而不是 0。 */
				score_update_interval: parseInt(baseSel.value, 10) || 10,
				score_probe_batch: Math.min(500, Math.max(1, parseInt(probeBatch.value, 10) || 64)),
				score_probe_retry: Math.min(3, Math.max(0, parseInt(probeRetry.value, 10) || 0)),
				score_probe_timeout: Math.min(10, Math.max(1, parseFloat(probeTimeout.value) || 2.5)),
				score_speed_schedule: modeSel.value,
				score_speed_interval: parseInt(speedSel.value, 10) || 0,
				score_speed_at: atInput.value || '04:00',
				score_speed_weekday: parseInt(wdSel.value, 10) || 0,
				score_speed_threads: parseInt(threads.value, 10) || 1,
				score_speed_size: parseInt(size.value, 10) || 2,
				score_speed_timeout: parseInt(timeout.value, 10) || 5,
				score_speed_url: url.value
			});

			saveBtn.addEventListener('click', () => {
				saveBtn.disabled = true;
				status.textContent = _('Saving…');
				const p = payload();
				L.resolveDefault(callSettingsSet(p), null).then((r) => {
					saveBtn.disabled = false;
					if (!r || r.result !== true) {
						const map = {
							missing_settings: _('Save failed.'),
							commit_failed: _('Save failed: UCI commit did not go through.'),
							invalid_url: _('Invalid URL — use http(s)://…'),
							invalid_speed_interval: _('Pick an interval of at least 1 minute.'),
							invalid_speed_time: _('Pick a valid time of day.'),
							invalid_speed_weekday: _('Pick a weekday.')
						};
						status.textContent = map[r && r.error] || _('Save failed.');
						return;
					}
					status.textContent = _('Saved. The cron schedule was updated.');
					hint.textContent = summaryText(p);
					refreshBaseEstimate();
					refreshSpeedEstimate();
				}).catch(() => {
					saveBtn.disabled = false;
					status.textContent = _('Save failed.');
				});
			});

			/* 三个手动入口都在页首工具栏（buildToolbar），设置面板只放参数，
			   不重复放按钮或结果状态。 */
			dom.content(body, [
				E('div', { 'class': 'grp' }, [
					E('h5', {}, [
						_('Base score'),
						E('span', { 'class': 'sub' }, [ _('Latency / loss / degradation — the base of every switching decision') ])
					]),
					field(_('Base score schedule'), baseSel),
					E('div', { 'class': 'sub-grp' }, [
						field(_('Probe batch size'), probeBatch),
						field(_('Failure retries'), probeRetry),
						field(_('Probe timeout (s)'), probeTimeout)
					]),
					baseEstimateEl,
					E('div', { 'class': 'span homeproxy-score-settings-status' }, [
						_('Probes run in batches; failures are retried per batch. Larger batches finish sooner but can push borderline nodes past the timeout.')
					])
				]),
				E('div', { 'class': 'grp' }, [
					E('h5', {}, [
						_('Speed score'),
						E('span', { 'class': 'sub' }, [ _('Active full speed test — counted in ranking and switching when measured') ])
					]),
					/* 第一行：只放调度，独占一行。 */
					E('div', { 'class': 'sub-grp' }, [
						field(_('Speed test schedule'), modeSel),
						intField,
						atField,
						wdField
					]),
					/* 第二行：测速参数，线程数排最前（用户指定顺序）。
					   线程下拉联动数据量，被压住时在下面补一句说明。 */
					E('div', { 'class': 'sub-grp' }, [
						field(_('Threads per node'), E('div', {}, [ threads, threadHint ])),
						field(_('Test size per node (MB)'), size),
						field(_('Test timeout (s)'), timeout)
					]),
					E('label', { 'class': 'span' }, [ _('Speed test URL'), url ]),
					trafficEl,
					speedEstimateEl
				]),
				E('div', { 'class': 'row' }, [
					saveBtn, status
				])
			]);
			syncMode();
			hint.textContent = summaryText(s);
			/* 预计耗时：输入改动实时重算；节点数异步取回后再刷新。 */
			[probeBatch, probeRetry, probeTimeout].forEach((el) => {
				el.addEventListener('input', refreshBaseEstimate);
				el.addEventListener('change', refreshBaseEstimate);
			});
			[timeout, threads, size].forEach((el) => {
				el.addEventListener('input', refreshSpeedEstimate);
				el.addEventListener('change', refreshSpeedEstimate);
			});
			refreshBaseEstimate();
			refreshSpeedEstimate();
			resolveTopology().then(() => {
				refreshBaseEstimate();
				refreshSpeedEstimate();
			});
		}).catch(() => {
			dom.content(body, E('div', { 'class': 'homeproxy-score-empty' }, [
				_('Failed to load score settings.')
			]));
		});

		return panel;
	}

	/* 页头工具栏：三个手动入口，语义严格区分（2026-12-07 用户定稿）：
	     「立即全量评分」= 基础评分 + 速度评分（先测速、再评分）
	     「立即基础评分」= 只重探延时/丢包/退化，不动速度样本
	     「立即速度评分」= 只跑主动全量测速，不动基础分
	   三个都是后台脱管执行，前端只轮询状态，不阻塞页面。 */
	function buildToolbar() {
		const status = E('span', {
			'class': 'homeproxy-score-toolbar-status',
			'role': 'status', 'aria-live': 'polite'
		}, []);

		/* kind: 'full' | 'base' | 'speed' —— 决定调哪个 RPC、怎么轮询。
		   返回 Promise：成功时保持按钮禁用（页面随后会自动重载），失败时
		   调用方负责复位，避免「任务还在跑但按钮已经能再点」。 */
		const trigger = (kind) => {
			const isFull = (kind === 'full');
			const isSpeed = (kind === 'speed');
			status.textContent = isFull
				? _('Full scoring (speed test + base score)… this may take a while')
				: isSpeed
					? _('Speed testing all nodes… this may take a while')
					: _('Scoring base metrics for all nodes… this may take a while');

			const call = isFull ? callFullUpdate : isSpeed ? callSpeedUpdate : callScoreUpdate;
			return L.resolveDefault(call(), {}).then((ret) => {
				if (ret && ret.result === false && ret.error !== 'already_running') {
					status.textContent = _('Failed to start.');
					return false;
				}
				if (ret && ret.error === 'already_running')
					status.textContent = _('Already running, please wait…');
				/* 速度侧看 speedtest 锁 + 随后的 speed-only 重算锁；基础/全量
				   看 score_status.scoring（已合并测速锁）——两者都会在任务真正
				   结束后才变为 false，避免提前重载看到旧综合分。 */
				pollUntilDone(0, isSpeed);
				return true;
			}).catch(() => {
				status.textContent = _('Failed to start.');
				return false;
			});
		};

		/* 轮询：每 3 秒查一次，直到评分器锁释放（scoring=false），再重载页面。
		   最多等 60 分钟（全量含测速可能十几分钟，节点多/测速块大可超 20 分钟），
		   超时也直接重载；真正卡死时用户仍可手动刷新。 */
		function pollUntilDone(elapsed, speedOnly) {
			elapsed = elapsed || 0;
			window.setTimeout(() => {
				const probe = speedOnly ? callSpeedStatus() : callScoreStatus();
				L.resolveDefault(probe, {}).then((st) => {
					const busy = speedOnly
						? (st && (st.running === true || st.scoring === true))
						: (st && st.scoring === true);
					if (busy && elapsed < 3600) {
						status.textContent = speedOnly
							? _('Speed testing in the background — safe to switch tabs or close this page; results apply automatically when done.')
							: _('Scoring in the background — safe to switch tabs or close this page; results apply automatically when done.');
						pollUntilDone(elapsed + 3, speedOnly);
						return;
					}
					status.textContent = _('Done, refreshing…');
					window.setTimeout(() => window.location.reload(), 800);
				}).catch(() => window.location.reload());
			}, 3000);
		}

		const fullBtn = E('button', {
			'class': 'btn cbi-button cbi-button-apply homeproxy-score-btn-primary',
			'type': 'button',
			'title': _('Active speed test for every node, then a base score round')
		}, [ _('Score all now') ]);
		const baseBtn = E('button', {
			'class': 'btn cbi-button homeproxy-score-btn-secondary',
			'type': 'button',
			'title': _('Latency / loss / degradation for every node, speed samples untouched')
		}, [ _('Score base now') ]);
		const speedBtn = E('button', {
			'class': 'btn cbi-button homeproxy-score-btn-secondary',
			'type': 'button',
			'title': _('Active speed test for every node, base score untouched')
		}, [ _('Score speed now') ]);

		const wire = (el, kind) => el.addEventListener('click', () => {
			const all = [fullBtn, baseBtn, speedBtn];
			all.forEach((b) => { b.disabled = true; });
			trigger(kind).then((ok) => {
				/* 只有「没起来」才恢复可点；真的在跑时保持禁用，直到页面重载。 */
				if (!ok)
					all.forEach((b) => { b.disabled = false; });
			});
		});
		wire(fullBtn, 'full');
		wire(baseBtn, 'base');
		wire(speedBtn, 'speed');

		return E('div', { 'class': 'homeproxy-score-toolbar' }, [ fullBtn, baseBtn, speedBtn, status ]);
	}

	/* 评分提示：基础分满分 90、速度分满分 10，合计 100。
	   速度分缺失（null）表示「无有效样本/不参与评分」，显示「—」而不是 0。 */
	function scoreTitle(base, speedScore, total) {
		const b = (base != null) ? base : (total ?? 0);
		const sp = (speedScore == null) ? _('no sample') : String(speedScore);
		return _('Base %d/90 + speed %s/10 = %d/100').format(b, sp, total ?? 0);
	}

	function scoreTier(score) {
		if (score == null || isNaN(score))
			return 'none';
		if (score >= 80)
			return 'good';
		if (score >= 60)
			return 'warn';
		return 'bad';
	}

	function scoreSplit(base, speedScore) {
		const b = (base != null) ? String(base) : '—';
		return (speedScore != null) ? b + '+' + String(speedScore) : b;
	}

	function scoreBar(base, speedScore, extra) {
		const b = (base != null) ? Math.max(0, Math.min(90, base)) : 0;
		const s = (speedScore != null) ? Math.max(0, Math.min(10, speedScore)) : 0;
		return E('span', { 'class': 'homeproxy-score-bar' + (extra ? ' ' + extra : ''), 'aria-hidden': 'true' }, [
			E('i', { 'class': 'b', 'style': 'width:' + b + '%' }),
			s ? E('i', { 'class': 's', 'style': 'width:' + s + '%' }) : ''
		]);
	}

	function fmtLoss(m) {
		/* 无样本（loss 未定义）显示 —，有样本显示百分比 */
		if (m.loss == null) return '—';
		return _('%d%%').format(Math.round(m.loss * 100));
	}
	function fmtSpeed(m) {
		/* 主动测速样本 24 小时内有效（与 score_nodes.uc 的 SPEED_ACTIVE_TTL
		   一致）；更早的样本不再代表当前带宽。 */
		if (!m.speed || !m.speed_ts) return '—';
		if (Math.floor(Date.now() / 1000) - m.speed_ts > 86400) return '—';
		const kb = m.speed / 1024.0;
		return (kb >= 1024) ? _('%.1f MB/s').format(kb / 1024.0) : _('%d KB/s').format(Math.round(kb));
	}

	function showMembers(group) {
		return L.resolveDefault(callMembers(group), {}).then((ret) => {
			const rows = (ret.members || []).map((m, i) => E('tr', {}, [
				E('td', { 'class': 'rk' }, [ m.ok ? String(i + 1) : '—' ]),
				E('td', { 'class': 'nm', 'title': m.name }, [ m.name ]),
				E('td', { 'class': 'dl', 'data-label': _('Latency') }, [ m.ok ? _('%d ms').format(m.delay) : _('Timeout / failed') ]),
				E('td', { 'class': 'ls', 'data-label': _('Loss') }, [ fmtLoss(m) ]),
				E('td', { 'class': 'sp', 'data-label': _('Speed') }, [ fmtSpeed(m) ]),
				E('td', { 'class': 'dg', 'data-label': _('Degraded') }, [ m.deg ? E('b', { 'class': 'homeproxy-deg-yes' }, [ _('Yes') ]) : '—' ]),
				E('td', {
					'class': 'sc tier-' + scoreTier(m.score),
					'title': scoreTitle(m.base, m.speed_score, m.score),
					'aria-label': scoreTitle(m.base, m.speed_score, m.score)
				}, [
					E('span', { 'class': 'score-num' }, [ (m.score != null) ? String(m.score) : '—' ]),
					E('span', { 'class': 'score-split' }, [ scoreSplit(m.base, m.speed_score) ]),
					scoreBar(m.base, m.speed_score)
				])
			]));
			ui.showModal(group, [
				E('style', [ '#modal_overlay > .modal, #modal_overlay > .modal.cbi-modal' +
					' { max-width: 90vw !important; width: 860px !important; }' +
					/* 弹窗里节点名优先完整显示：放不下时换行，不用省略号截断。 */
					' #modal_overlay .homeproxy-score-tbl .nm { white-space: normal;' +
					' overflow: visible; text-overflow: clip; word-break: break-word; line-height: 1.35; }'
					].join('')),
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
			const rows = (g.top || []).map((m, i) => {
				const title = core_running ? scoreTitle(m.base, m.speed_score, m.score) : _('Stale snapshot — core not running');
				return E('tr', {}, [
					E('td', { 'class': 'rk' }, [ String(i + 1) ]),
					E('td', { 'class': 'nm', 'title': m.name }, [ m.name ]),
					E('td', { 'class': 'dl', 'data-label': _('Latency') }, [ _('%d ms').format(m.delay) ]),
					E('td', { 'class': 'ls', 'data-label': _('Loss') }, [ fmtLoss(m) ]),
					E('td', { 'class': 'sp', 'data-label': _('Speed') }, [ fmtSpeed(m) ]),
					E('td', { 'class': 'dg', 'data-label': _('Degraded') }, [ m.deg ? E('b', { 'class': 'homeproxy-deg-yes' }, [ _('Yes') ]) : '—' ]),
					E('td', {
						'class': 'sc tier-' + scoreTier(m.score) + (core_running ? '' : ' is-stale'),
						'title': title,
						'aria-label': title
					}, [
						E('span', { 'class': 'score-num' }, [ (m.score != null) ? String(m.score) : '—' ]),
						E('span', { 'class': 'score-split' }, [ scoreSplit(m.base, m.speed_score) ]),
						scoreBar(m.base, m.speed_score)
					])
				]);
			});
			const hasTop = rows.length > 0;
			/* 上次评分时间：年月日 + 时:分（秒不显示） */
			const fmtScored = (ts) => {
				if (!ts)
					return '—';
				const d = new Date(ts * 1000);
				const p2 = (n) => (n < 10 ? '0' + n : '' + n);
				return d.getFullYear() + '-' + p2(d.getMonth() + 1) + '-' + p2(d.getDate()) + ' ' + p2(d.getHours()) + ':' + p2(d.getMinutes());
			};
			const gTitle = core_running ? scoreTitle(g.base, g.speed_score, g.score) : _('Stale snapshot — core not running');
			return E('div', { 'class': 'homeproxy-score-card' }, [
				E('div', { 'class': 'homeproxy-score-head' }, [
				E('div', { 'class': 'homeproxy-score-hd' }, [
					E('div', { 'class': 'ttl' }, [
						E('h3', { 'title': _('Auto select (comprehensive score)') }, [ g.tag ])
					]),
					E('div', { 'class': 'homeproxy-score-hd-right' }, [
						E('span', {
							'class': 'homeproxy-score-avail',
							'title': _('Available / Total') + ' ' + g.ok + ' / ' + g.total
						}, [
							E('span', {}, [ _('Available / Total') ]),
							E('b', {}, [ g.ok + ' / ' + g.total ])
						]),
						E('span', { 'class': 'homeproxy-score-legend' }, [
							E('i', { 'class': 'tier-good' }, [ '≥80' ]),
							E('i', { 'class': 'tier-warn' }, [ '60–79' ]),
							E('i', { 'class': 'tier-bad' }, [ '<60' ])
						]),
						scoring ? E('span', { 'class': 'homeproxy-score-badge' }, [ _('Scoring') ]) : ''
					])
				]),
				E('div', { 'class': 'homeproxy-score-meta' }, [
					E('span', { 'class': 'stat' }, [
						E('span', {}, [ _('Last base scored') ]),
						E('b', {}, [ fmtScored(g.updated) ])
					]),
					E('span', { 'class': 'stat' }, [
						E('span', {}, [ _('Last speed scored') ]),
						E('b', {}, [ fmtScored(g.speed_updated) ])
					])
				])
			]),
			E('div', {
				'class': 'homeproxy-score-current tier-' + scoreTier(g.score) + (core_running ? '' : ' is-stale')
			}, [
				E('div', { 'class': 'homeproxy-score-current-main' }, [
					E('div', { 'class': 'homeproxy-score-current-id' }, [
						E('span', { 'class': 'homeproxy-score-current-k' }, [ _('Current') ]),
						E('b', { 'class': 'homeproxy-score-current-name', 'title': g.now || '—' }, [ g.now || '—' ])
					]),
					E('div', { 'class': 'homeproxy-score-current-score' }, [
						E('span', { 'class': 'homeproxy-score-current-k' }, [ _('Score') ]),
						E('div', { 'class': 'homeproxy-score-current-score-line' }, [
							E('b', {
								'class': 'homeproxy-score-current-score-num',
								'title': gTitle,
								'aria-label': gTitle
							}, [ (g.score != null) ? String(g.score) : '—' ]),
							E('span', {
								'class': 'homeproxy-score-current-score-split',
								'title': gTitle
							}, [ scoreSplit(g.base, g.speed_score) ])
						]),
						scoreBar(g.base, g.speed_score, 'current-bar')
					])
				]),
				E('div', { 'class': 'homeproxy-score-current-metrics' }, [
					E('div', {}, [
						E('span', {}, [ _('Latency') ]),
						E('b', {}, [ g.now_delay != null ? _('%d ms').format(g.now_delay) : '—' ])
					]),
					E('div', {}, [
						E('span', {}, [ _('Loss') ]),
						E('b', {}, [ fmtLoss({ loss: g.now_loss }) ])
					]),
					E('div', {}, [
						E('span', {}, [ _('Speed') ]),
						E('b', {}, [ fmtSpeed({ speed: g.now_speed, speed_ts: g.now_speed_ts }) ])
					]),
					E('div', {}, [
						E('span', {}, [ _('Degraded') ]),
						E('b', { 'class': g.now_deg ? 'homeproxy-deg-yes' : '' }, [ g.now_deg ? _('Yes') : '—' ])
					])
				])
			]),
				hasTop ? E('div', { 'class': 'homeproxy-score-title' }, [
					_('Top 3 by score'),
					/* P3 bridging：一句说明「上方 kv 是当前选中节点、这里是组内按综合分的前三名」，
					   让新用户不被两段数字搞混。 */
					E('span', { 'class': 'score-hint' }, [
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
						E('th', {
							'class': 'sc',
							'title': _('Base score') + ' /90 + ' + _('Speed') + ' /10'
						}, [ _('Score') ])
					]) ]),
						E('tbody', {}, rows)
					])
				]) : E('div', { 'class': 'homeproxy-score-nodata' }, [ _('No available node data yet.') ]),
				E('div', { 'class': 'homeproxy-score-ft' }, [
					E('span', {}, [
						_('%d').format(g.total) + ' ' + _('members'),
						(g.speed_count > 0) ? E('span', {
							'class': 'score-hint',
							'style': 'margin-left:8px;'
						}, [
							_('Speed samples %d/%d').format(g.speed_count, g.total)
						]) : ''
					]),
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
	return E('div', { 'class': 'homeproxy-score-wrap' }, [ buildToolbar(), buildSettings(), container ]);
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
