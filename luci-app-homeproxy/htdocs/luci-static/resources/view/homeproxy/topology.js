'use strict';
'require dom';
'require rpc';
'require view';

'require homeproxy as hp';

const callTopologyStatus = rpc.declare({
	object: 'luci.homeproxy',
	method: 'topology_status',
	params: [ 'options' ],
	expect: { '': {} }
});

const REFRESH_MS = 3000;
const GROUPS_EVERY = 5;
const SVG_NS = 'http://www.w3.org/2000/svg';


const css = `
.hp-topo-page {
	--tp-surface: var(--hp-surface, #fffdf9);
	--tp-canvas: var(--hp-wash, #faf7f0);
	--tp-panel: #fbf9f4;
	--tp-source-bg: var(--hp-panel, #f1ede4);
	--tp-source-hover: var(--hp-inset, #f8f4eb);
	--tp-badge-bg: #f1ede4;
	--tp-source-border: var(--hp-line, rgba(93, 82, 61, 0.09));
	--tp-mid-bg: var(--hp-surface, #fffdf9);
	--tp-leaf-bg: var(--hp-ok-grad-a, #edf4ef);
	--tp-ink: var(--hp-text-strong, #2f2d28);
	--tp-ink-soft: var(--hp-text-body, #514d44);
	--tp-muted: var(--hp-text-muted, #6d675b);
	--tp-faint: var(--hp-text-faint, #70695c);
	--tp-line: var(--hp-line, rgba(76, 68, 53, 0.12));
	--tp-line-strong: rgba(76, 68, 53, 0.2);
	--tp-blue: var(--hp-accent, #2d5ca8);
	--tp-blue-soft: #f1f6fd;
	--tp-link: #99a8ba;
	--tp-link-hot: var(--hp-accent, #2d5ca8);
	--tp-green: var(--hp-ok, #2f7458);
	--tp-green-soft: var(--hp-ok-mint, #eef7f1);
	--tp-green-line: rgba(47, 116, 88, 0.2);
	--tp-focus: var(--hp-focus, #2d5ca8);
	--tp-head-bg: rgba(255, 253, 248, 0.94);
	--tp-rule-bg: rgba(255, 253, 248, 0.78);
	--tp-route-bg: rgba(255, 253, 248, 0.7);
	--tp-raised-bg: #fff;
	--tp-source-hot-border: #cfc6b5;
	--tp-blue-line: rgba(45, 92, 168, 0.24);
	--tp-blue-line-soft: rgba(45, 92, 168, 0.28);
	--tp-blue-line-hot: rgba(45, 92, 168, 0.34);
	--tp-blue-line-strong: rgba(45, 92, 168, 0.45);
	--tp-blue-shadow: rgba(45, 92, 168, 0.09);
	--tp-green-line-hot: rgba(47, 116, 88, 0.38);
	--tp-green-shadow: rgba(47, 116, 88, 0.1);
	--tp-neutral-shadow: rgba(93, 82, 61, 0.08);
	max-width: 1240px;
	margin: 0 auto;
	padding: 18px 18px 40px;
	color: var(--tp-ink-soft);
}
html[class*="dark"] .hp-topo-page,
:root[data-darkmode="true"] .hp-topo-page {
	--tp-panel: #1f242b;
	--tp-badge-bg: #2e343b;
	--tp-line-strong: rgba(182, 190, 199, 0.22);
	--tp-link: #6f7e91;
	--tp-head-bg: rgba(31, 36, 43, 0.94);
	--tp-rule-bg: rgba(36, 41, 48, 0.86);
	--tp-route-bg: rgba(36, 41, 48, 0.86);
	--tp-raised-bg: #242930;
	--tp-source-hot-border: rgba(182, 190, 199, 0.4);
	--tp-blue-line: rgba(123, 162, 255, 0.32);
	--tp-blue-line-soft: rgba(123, 162, 255, 0.4);
	--tp-blue-line-hot: rgba(123, 162, 255, 0.48);
	--tp-blue-line-strong: rgba(123, 162, 255, 0.55);
	--tp-blue-shadow: rgba(123, 162, 255, 0.18);
	--tp-green-line: rgba(76, 196, 135, 0.32);
	--tp-green-line-hot: rgba(76, 196, 135, 0.55);
	--tp-green-shadow: rgba(76, 196, 135, 0.18);
	--tp-neutral-shadow: rgba(255, 255, 255, 0.08);
}
@media (prefers-color-scheme: dark) {
	:root:not([data-darkmode="false"]) .hp-topo-page {
		--tp-panel: #1f242b;
		--tp-badge-bg: #2e343b;
		--tp-line-strong: rgba(182, 190, 199, 0.22);
		--tp-link: #6f7e91;
		--tp-head-bg: rgba(31, 36, 43, 0.94);
		--tp-rule-bg: rgba(36, 41, 48, 0.86);
		--tp-route-bg: rgba(36, 41, 48, 0.86);
		--tp-raised-bg: #242930;
		--tp-source-hot-border: rgba(182, 190, 199, 0.4);
		--tp-blue-line: rgba(123, 162, 255, 0.32);
		--tp-blue-line-soft: rgba(123, 162, 255, 0.4);
		--tp-blue-line-hot: rgba(123, 162, 255, 0.48);
		--tp-blue-line-strong: rgba(123, 162, 255, 0.55);
		--tp-blue-shadow: rgba(123, 162, 255, 0.18);
		--tp-green-line: rgba(76, 196, 135, 0.32);
		--tp-green-line-hot: rgba(76, 196, 135, 0.55);
		--tp-green-shadow: rgba(76, 196, 135, 0.18);
		--tp-neutral-shadow: rgba(255, 255, 255, 0.08);
	}
}
.hp-topo-page * { box-sizing: border-box; }
.hp-topo-head {
	display: flex;
	flex-wrap: wrap;
	align-items: center;
	gap: 11px;
	margin: 0 0 16px;
}
.hp-topo-live-dot {
	width: 8px;
	height: 8px;
	flex: none;
	border-radius: 50%;
	background: var(--tp-green);
	box-shadow: 0 0 0 4px rgba(47, 116, 88, 0.1);
	animation: hp-topo-pulse 2.6s ease-out infinite;
}
@keyframes hp-topo-pulse {
	0%, 100% { box-shadow: 0 0 0 4px rgba(47, 116, 88, 0.1); }
	50% { box-shadow: 0 0 0 7px rgba(47, 116, 88, 0.04); }
}
.hp-map-title {
	margin: 0;
	padding: 0;
	border: 0;
	border-radius: 0;
	background: transparent;
	box-shadow: none;
	color: var(--tp-ink);
	font-size: 20px;
	font-weight: 700;
	letter-spacing: -0.02em;
	line-height: 1.3;
}
.hp-map-card {
	container-type: inline-size;
	container-name: hp-card;
	padding: 22px;
	border: 1px solid var(--tp-line);
	border-radius: 18px;
	background: var(--tp-surface);
	box-shadow:
		0 1px 2px rgba(45, 39, 28, 0.03),
		0 24px 56px -44px rgba(45, 39, 28, 0.4);
}
.hp-map-card + .hp-map-card { margin-top: 18px; }
.hp-map-card-head {
	display: flex;
	align-items: center;
	justify-content: space-between;
	gap: 18px;
	flex-wrap: wrap;
	padding: 2px 4px 18px;
	border: 0;
	background: transparent;
	box-shadow: none;
}
.hp-map-card-head::after {
	content: none;
	display: none;
}
.hp-map-card-title {
	margin: 0;
	padding: 0;
	border: 0;
	border-radius: 0;
	background: transparent;
	box-shadow: none;
	color: var(--tp-ink);
	font-size: 16px;
	font-weight: 700;
	letter-spacing: -0.01em;
	line-height: 1.3;
}
.hp-map-legend {
	display: flex;
	align-items: center;
	gap: 15px;
	flex-wrap: wrap;
	color: var(--tp-muted);
	font-size: 11.5px;
	line-height: 1.4;
}
.hp-map-legend-item {
	display: inline-flex;
	align-items: center;
	gap: 6px;
	white-space: nowrap;
}
.hp-map-legend-direct {
	width: 8px;
	height: 8px;
	border-radius: 2px;
	background: var(--tp-blue);
}
.hp-map-legend-line {
	display: block;
	width: 22px;
	height: 0;
	border-top: 1px dashed var(--tp-link);
}
.hp-map-legend-dot {
	width: 7px;
	height: 7px;
	border-radius: 50%;
	background: var(--tp-green);
	box-shadow: 0 0 0 3px rgba(47, 116, 88, 0.1);
}
.hp-map-direct {
	margin-bottom: 20px;
	padding: 18px 16px 18px 18px;
	border: 1px solid var(--tp-line);
	border-radius: 14px;
	background: var(--tp-panel);
}
.hp-map-section {
	display: flex;
	align-items: center;
	gap: 8px;
	margin: 0 0 10px;
	color: var(--tp-ink-soft);
	font-size: 12px;
	font-weight: 700;
	letter-spacing: 0.08em;
}
.hp-map-section-mark {
	width: 6px;
	height: 6px;
	flex: none;
	border-radius: 2px;
	background: var(--tp-faint);
}
.hp-map-section-mark.blue { background: var(--tp-blue); }
.hp-map-direct-grid {
	position: relative;
	display: grid;
	grid-template-columns: minmax(0, 290px) minmax(0, 240px);
	justify-content: space-between;
	align-items: center;
	column-gap: clamp(20px, 4vw, 64px);
	width: 100%;
}
.hp-map-direct-rows {
	position: relative;
	z-index: 1;
	display: flex;
	flex-direction: column;
	gap: 10px;
	min-width: 0;
}
.hp-map-direct-rule {
	display: flex;
	align-items: flex-start;
	gap: 9px;
	min-height: 40px;
	padding: 8px 12px;
	border: 1px solid var(--tp-source-border);
	border-radius: 10px;
	background: var(--tp-rule-bg);
	cursor: pointer;
	outline: none;
	transition: opacity 180ms ease, border-color 160ms ease, background-color 160ms ease;
}
.hp-map-direct-rule:hover { border-color: var(--tp-blue-line-soft); background: var(--tp-raised-bg); }
.hp-map-direct-rule:focus-visible { outline: 2px solid var(--tp-focus); outline-offset: 2px; }
.hp-map-direct-name {
	flex: 0 0 auto;
	padding-top: 1px;
	color: var(--tp-ink);
	font-size: 12px;
	font-weight: 700;
	line-height: 1.4;
	white-space: nowrap;
}
.hp-map-direct-conditions {
	display: flex;
	flex-direction: column;
	gap: 2px;
	min-width: 0;
	flex: 1;
	color: var(--tp-ink-soft);
	font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
	font-size: 11.5px;
	font-weight: 500;
	line-height: 1.4;
	letter-spacing: -0.01em;
	overflow-wrap: anywhere;
}
.hp-map-direct-conditions .hp-map-mono {
	display: block;
	overflow: visible;
	color: inherit;
	font-family: inherit;
	font-size: inherit;
	white-space: normal;
	text-overflow: clip;
}
.hp-map-direct-target {
	position: relative;
	z-index: 1;
	width: 100%;
	min-height: 62px;
	padding: 9px 12px;
	border-color: var(--tp-blue-line);
	border-radius: 12px;
	background: var(--tp-raised-bg);
	box-shadow: 0 6px 16px -14px rgba(45, 55, 74, 0.35);
	cursor: pointer;
	outline: none;
	transition: opacity 180ms ease, border-color 160ms ease, box-shadow 160ms ease;
}
.hp-map-direct-target:hover { border-color: var(--tp-blue-line-strong); }
.hp-map-direct-target.is-static { cursor: default; }
.hp-map-direct-target.is-static:hover { border-color: var(--tp-blue-line); }
.hp-map-direct-target:focus-visible { outline: 2px solid var(--tp-focus); outline-offset: 3px; }
.hp-map-direct-link { display: none; }
.hp-map-direct-flow-layer {
	position: absolute;
	inset: 0;
	z-index: 0;
	overflow: visible;
	pointer-events: none;
}
.hp-map-direct-flow-layer svg { display: block; overflow: visible; }
.hp-map-board {
	position: relative;
	padding: 18px 16px 18px 18px;
	border: 1px solid var(--tp-line);
	border-radius: 14px;
	background: var(--tp-panel);
}
.hp-map-head {
	position: sticky;
	top: 12px;
	z-index: 8;
	display: grid;
	grid-template-columns: minmax(0, 290px) minmax(0, 290px) minmax(0, 240px);
	column-gap: clamp(24px, 4vw, 56px);
	justify-content: space-between;
	align-items: center;
	margin: 0 -8px 10px;
	padding: 10px 8px;
	background: var(--tp-head-bg);
	border-radius: 12px;
	backdrop-filter: blur(10px);
}
.hp-map-col-head {
	display: flex;
	align-items: center;
	gap: 8px;
	margin: 0;
	padding: 0;
	border: 0;
	border-radius: 0;
	background: transparent;
	box-shadow: none;
	color: var(--tp-ink-soft);
	font-size: 12px;
	font-weight: 700;
	letter-spacing: 0.02em;
	line-height: 1.4;
}
.hp-map-col-dot {
	width: 6px;
	height: 6px;
	flex: none;
	border-radius: 50%;
	background: var(--tp-link);
}
.hp-map-col-head.mid .hp-map-col-dot { background: var(--tp-blue); }
.hp-map-col-head.right .hp-map-col-dot { background: var(--tp-green); }
.hp-map-grid {
	position: relative;
	z-index: 1;
	display: grid;
	grid-template-columns: minmax(0, 290px) minmax(0, 290px) minmax(0, 240px);
	column-gap: clamp(24px, 4vw, 56px);
	row-gap: 18px;
	justify-content: space-between;
	align-items: center;
}
.hp-map-leaf-slot { visibility: hidden; min-height: 44px; }
.hp-map-mid-slot { visibility: hidden; min-height: 44px; }
.hp-map-flow-layer {
	position: absolute;
	inset: 0;
	z-index: 0;
	overflow: visible;
	pointer-events: none;
}
.hp-map-flow-layer svg { display: block; overflow: visible; }
.hp-map-leaf-layer {
	position: absolute;
	inset: 0;
	z-index: 2;
	pointer-events: none;
}
.hp-map-node {
	position: relative;
	display: flex;
	align-items: center;
	min-width: 0;
	border: 1px solid var(--tp-line);
	border-radius: 10px;
	outline: none;
	transition: opacity 180ms ease, border-color 160ms ease, background-color 160ms ease, box-shadow 160ms ease;
}
.hp-map-source {
	min-height: 40px;
	padding: 6px 13px;
	background: var(--tp-source-bg);
	cursor: pointer;
}
.hp-map-source:hover { border-color: var(--tp-source-border); background: var(--tp-source-hover); }
.hp-map-source-copy {
	display: flex;
	align-items: baseline;
	flex-wrap: wrap;
	gap: 8px;
	width: 100%;
	min-width: 0;
}
.hp-map-source-name {
	flex: 0 0 auto;
	color: var(--tp-ink);
	font-size: 12px;
	font-weight: 700;
	line-height: 1.35;
	white-space: nowrap;
}
.hp-map-source-lines {
	display: flex;
	flex-direction: column;
	gap: 3px;
	min-width: 0;
	flex: 1 1 150px;
}
.hp-map-mono {
	display: block;
	overflow: hidden;
	color: var(--tp-ink-soft);
	font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
	font-size: 11.5px;
	font-weight: 500;
	line-height: 1.35;
	letter-spacing: -0.01em;
	text-overflow: ellipsis;
	white-space: nowrap;
}
.hp-map-source:focus-visible,
.hp-map-mid:focus-visible,
.hp-map-leaf:focus-visible,
.hp-map-direct-rule:focus-visible,
.hp-map-direct-target:focus-visible {
	outline: 2px solid var(--tp-focus);
	outline-offset: 3px;
}
.hp-map-mid {
	min-height: 44px;
	gap: 10px;
	padding: 8px 12px;
	border-color: var(--tp-line);
	background: var(--tp-mid-bg);
	box-shadow: 0 6px 16px -14px rgba(45, 55, 74, 0.4);
	cursor: pointer;
}
.hp-map-mid:hover { border-color: var(--tp-blue-line-soft); }
.hp-map-chain {
	display: flex;
	align-items: center;
	gap: 6px;
	min-width: 0;
	flex: 1;
	overflow: hidden;
	color: var(--tp-ink);
	font-size: 13px;
	font-weight: 650;
	line-height: 1.2;
	white-space: nowrap;
}
.hp-map-chain .hp-map-chev { color: var(--tp-faint); font-size: 14px; font-weight: 400; }
.hp-map-chain .hp-map-soft { color: var(--tp-ink-soft); font-weight: 600; }
.hp-map-chain .hp-map-truncate { min-width: 0; overflow: hidden; text-overflow: ellipsis; }
.hp-map-badge {
	flex: 0 0 auto;
	padding: 5px 7px;
	border: 1px solid var(--tp-line);
	border-radius: 6px;
	background: var(--tp-badge-bg);
	color: var(--tp-ink-soft);
	font-size: 10.5px;
	line-height: 1;
	white-space: nowrap;
}
.hp-map-leaf {
	width: 100%;
	min-height: 64px;
	gap: 10px;
	padding: 9px 12px;
	border-color: var(--tp-green-line);
	border-radius: 12px;
	background: var(--tp-green-soft);
	cursor: pointer;
	pointer-events: auto;
}
.hp-map-leaf:hover { border-color: var(--tp-green-line-hot); }
.hp-map-leaf.is-direct,
.hp-map-direct-target {
	border-color: var(--tp-blue-line);
	background: var(--tp-raised-bg);
}
.hp-map-leaf.is-direct .hp-map-leaf-dot,
.hp-map-direct-target .hp-map-leaf-dot {
	background: var(--tp-blue);
	box-shadow: 0 0 0 3px var(--tp-blue-shadow);
}
.hp-map-leaf.is-system {
	border-color: var(--tp-line-strong);
	background: var(--tp-source-bg);
}
.hp-map-leaf.is-system .hp-map-leaf-dot {
	background: var(--tp-faint);
	box-shadow: 0 0 0 3px var(--tp-neutral-shadow);
}
.hp-map-leaf-dot {
	width: 8px;
	height: 8px;
	flex: 0 0 auto;
	border-radius: 50%;
	background: var(--tp-green);
	box-shadow: 0 0 0 3px var(--tp-green-shadow);
}
.hp-map-leaf-copy {
	display: flex;
	flex-direction: column;
	gap: 2px;
	min-width: 0;
	flex: 1;
}
.hp-map-leaf-top {
	display: flex;
	align-items: center;
	gap: 8px;
	min-width: 0;
}
.hp-map-leaf-provider {
	min-width: 0;
	overflow: hidden;
	color: var(--tp-muted);
	font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
	font-size: 9.5px;
	font-weight: 500;
	line-height: 1.35;
	letter-spacing: -0.02em;
	text-overflow: ellipsis;
	white-space: nowrap;
}
.hp-map-leaf-state {
	flex: none;
	margin-left: auto;
	color: var(--tp-green);
	font-size: 9.5px;
	font-weight: 600;
	line-height: 1.35;
	white-space: nowrap;
}
.hp-map-leaf-name {
	overflow: hidden;
	color: var(--tp-ink);
	font-size: 12px;
	font-weight: 650;
	line-height: 1.35;
	text-overflow: ellipsis;
	white-space: nowrap;
}
.hp-map-leaf-meta {
	overflow: hidden;
	color: var(--tp-muted);
	font-family: ui-monospace, SFMono-Regular, Menlo, Consolas, monospace;
	font-size: 9.5px;
	line-height: 1.4;
	letter-spacing: 0.01em;
	text-overflow: ellipsis;
	white-space: nowrap;
}
.hp-map-route-mobile {
	display: none;
	flex-direction: column;
	gap: 12px;
}
.hp-map-route-card {
	display: flex;
	flex-direction: column;
	padding: 9px 10px;
	border: 1px solid var(--tp-line);
	border-radius: 12px;
	background: var(--tp-route-bg);
	cursor: pointer;
}
.hp-map-route-card.is-hot { border-color: var(--tp-blue-line-soft); background: var(--tp-raised-bg); }
.hp-map-route-step {
	display: flex;
	align-items: flex-start;
	gap: 8px;
	min-width: 0;
}
.hp-map-route-label {
	flex: 0 0 56px;
	padding-top: 12px;
	color: var(--tp-muted);
	font-size: 10px;
	font-weight: 600;
	line-height: 1.3;
}
.hp-map-route-step .hp-map-node { flex: 1; min-width: 0; }
.hp-map-route-step .hp-map-source,
.hp-map-route-step .hp-map-mid,
.hp-map-route-step .hp-map-leaf {
	width: auto;
}
.hp-map-route-connector {
	width: 0;
	height: 16px;
	margin: 4px 0 4px 36px;
	border-left: 1px dashed var(--tp-link);
}
.hp-map-flow {
	fill: none;
	stroke: var(--tp-link);
	stroke-width: 1.25;
	stroke-dasharray: 4 4;
	stroke-linecap: round;
	opacity: 0.78;
	transition: opacity 180ms ease, stroke 180ms ease, stroke-width 180ms ease, stroke-dasharray 180ms ease;
}
.hp-map-flow.is-hot {
	stroke: var(--tp-link-hot);
	stroke-width: 2;
	stroke-dasharray: 6 4;
	opacity: 1;
}
.hp-map-card.is-tracing .hp-map-node:not(.is-hot),
.hp-map-card.is-tracing .hp-map-flow:not(.is-hot),
.hp-map-card.is-tracing .hp-map-direct-rule:not(.is-hot),
.hp-map-card.is-tracing .hp-map-direct-target:not(.is-hot),
.hp-map-card.is-tracing .hp-map-route-card:not(.is-hot) {
	opacity: 0.24;
}
.hp-map-card.is-tracing .hp-map-direct-rule.is-hot { background: var(--tp-raised-bg); border-color: var(--tp-blue-line-soft); }
.hp-map-card.is-tracing .hp-map-source.is-hot { background: var(--tp-raised-bg); border-color: var(--tp-source-hot-border); }
.hp-map-card.is-tracing .hp-map-mid.is-hot { border-color: var(--tp-blue-line-hot); }
.hp-map-card.is-tracing .hp-map-leaf.is-hot { border-color: var(--tp-green-line-hot); box-shadow: 0 0 0 3px var(--tp-green-shadow); }
.hp-map-card.is-tracing .hp-map-leaf.is-direct.is-hot,
.hp-map-card.is-tracing .hp-map-direct-target.is-hot { border-color: var(--tp-blue-line-strong); box-shadow: 0 0 0 3px var(--tp-blue-shadow); }
.hp-map-card.is-tracing .hp-map-route-card.is-hot .hp-map-node { opacity: 1; }
.hp-map-card-foot {
	display: flex;
	align-items: center;
	justify-content: space-between;
	gap: 18px;
	margin-top: 18px;
	padding: 13px 4px 0;
	border-top: 1px solid var(--tp-line);
	color: var(--tp-faint);
	font-size: 10.5px;
	line-height: 1.6;
}
.hp-map-card-foot p { margin: 0; }
.hp-map-alert,
.hp-map-empty {
	margin: 0 0 14px;
	padding: 11px 13px;
	border: 1px solid var(--hp-danger-line, #f5c2c0);
	border-radius: 10px;
	color: var(--hp-danger-ink, #c5221f);
	background: var(--hp-danger-bg, #fdecec);
	font-size: 12px;
	line-height: 1.6;
}
.hp-map-empty {
	border-color: var(--tp-line);
	color: var(--tp-muted);
	background: var(--tp-canvas);
}
@container hp-card (max-width: 860px) {
	.hp-map-head,
	.hp-map-grid { display: none; }
	.hp-map-route-mobile { display: flex; }
	.hp-map-board { padding: 14px; background-image: none; }
	.hp-map-card-head { padding-bottom: 14px; }
}
@media (max-width: 1180px) {
	.hp-map-direct-grid { column-gap: clamp(16px, 3vw, 40px); }
	.hp-map-head,
	.hp-map-grid { column-gap: clamp(18px, 3vw, 40px); }
}
@media (max-width: 980px) {
	.hp-map-head,
	.hp-map-grid { display: none; }
	.hp-map-route-mobile { display: flex; }
	.hp-map-board { padding: 14px; background-image: none; }
	.hp-map-card-head { padding-bottom: 14px; }
}
@media (max-width: 760px) {
	.hp-topo-page { padding: 14px 12px 32px; }
	.hp-map-card { padding: 14px; border-radius: 15px; }
	.hp-map-direct { margin-bottom: 16px; padding: 12px; }
	.hp-map-direct-grid { grid-template-columns: 1fr; }
	.hp-map-direct-rule { align-items: flex-start; padding: 8px 9px; }
	.hp-map-direct-flow-layer { display: none; }
	.hp-map-direct-link {
		display: block;
		width: 0;
		height: 28px;
		margin: 8px 0 8px 20px;
		border-left: 1px dashed var(--tp-link);
	}
	.hp-map-direct-target { width: 100%; }
	.hp-map-card-foot { flex-direction: column; align-items: flex-start; gap: 6px; padding-right: 4px; padding-left: 4px; }
}
@media (max-width: 620px) {
	.hp-map-card-head { align-items: flex-start; flex-direction: column; gap: 10px; }
	.hp-map-legend { gap: 10px; }
	.hp-map-board { padding: 12px; }
	.hp-map-route-card { padding: 8px; }
	.hp-map-route-label { flex-basis: 52px; padding-top: 11px; font-size: 9.5px; }
	.hp-map-route-connector { margin-left: 34px; }
}
@media (prefers-reduced-motion: reduce) {
	.hp-topo-page * { transition: none !important; animation: none !important; scroll-behavior: auto !important; }
}
`;

function arrayOf(v) {
	return Array.isArray(v) ? v : (v == null || v === '' ? [] : [ v ]);
}

function sortProxyRowsByGroup(rows, order) {
	const rank = {};

	arrayOf(order).forEach((tag, index) => {
		tag = String(tag || '');
		if (tag && rank[tag] == null)
			rank[tag] = index;
	});

	return arrayOf(rows).map((row, index) => ({ row, index })).sort((a, b) => {
		const rankOf = (entry) => {
			const chain = arrayOf(entry.row && entry.row.chain);
			for (let i = 0; i < chain.length; i++) {
				const tag = String(chain[i] || '');
				if (Object.prototype.hasOwnProperty.call(rank, tag))
					return rank[tag];
			}
			return Infinity;
		};
		const ra = rankOf(a);
		const rb = rankOf(b);

		if (ra !== rb)
			return ra - rb;

		return a.index - b.index;
	}).map((entry) => entry.row);
}

function clock(ts) {
	const d = new Date((Number(ts) || 0) * 1000);
	const p = (n) => String(n).padStart(2, '0');
	return p(d.getHours()) + ':' + p(d.getMinutes()) + ':' + p(d.getSeconds());
}

function resolveChain(groups, tag) {
	const hops = [];
	const seen = {};
	let cur = tag || '';
	while (cur && !seen[cur]) {
		seen[cur] = true;
		hops.push(cur);
		const group = groups ? groups[cur] : null;
		if (!group || !group.now || group.now === cur)
			break;
		cur = group.now;
	}
	return hops;
}

function groupTypeLabel(type) {
	switch (type) {
	case 'Selector': return _('Selector');
	case 'URLTest': return _('URLTest');
	case 'Fallback': return _('Fallback');
	case 'LoadBalance': return _('LoadBalance');
	case 'Relay': return _('Relay');
	default: return type || _('Proxy group');
	}
}

function leafDisplay(tag, nodes) {
	if (tag === 'direct-out')
		return { provider: '', name: _('Direct'), meta: _('Current selection'), aria: _('Direct') };
	if (tag === 'block-out')
		return { provider: '', name: _('Blocked'), meta: '', aria: _('Blocked') };
	const m = /^\[([^\]]+)\]\s*(.*)$/.exec(tag || '');
	const provider = m ? '[' + m[1] + ']' : '';
	const pieces = (m ? m[2] : (tag || '')).split(/\s*[|丨]\s*/);
	const name = pieces.shift() || '';
	const extra = pieces.filter(Boolean);
	const n = nodes ? nodes[tag] : null;
	const bits = extra.slice();
	if (n) {
		if (n.type)
			bits.push(n.type);
		if (n.delay != null && Number(n.delay) > 0)
			bits.push(Number(n.delay) + ' ms');
	}
	const meta = bits.length ? bits.join(' · ') : _('Current selection');
	return { provider, name, meta, aria: _('Current node %s').format(tag) };
}

function chainLabel(tag, nodes) {
	if (nodes && nodes[tag]) {
		const d = leafDisplay(tag, nodes);
		return [ d.provider, d.name ].filter(Boolean).join(' ');
	}
	return tag;
}

function dnsResolverName(server) {
	if (!server)
		return _('DNS resolver');
	if (server.type === 'local')
		return _('System DNS');
	if (server.tag === 'default-dns')
		return _('Default DNS');
	if (server.tag === 'china-dns')
		return _('China DNS');
	if (server.tag === 'main-dns')
		return _('Main DNS');
	let label = server.label || server.tag || _('DNS resolver');
	if (label && label === label.toLowerCase())
		label = label.charAt(0).toUpperCase() + label.slice(1);
	if (server.type === 'https')
		return label + ' DoH';
	if (server.type === 'tls')
		return label + ' DoT';
	if (server.type === 'quic')
		return label + ' DoQ';
	return label;
}

function dnsResolverMeta(server) {
	if (!server)
		return '';
	if (server.type === 'local')
		return _('dnsmasq · local resolution');
	let host = server.server || '';
	host = host.replace(/^[a-z]+:\/\//i, '').replace(/\/.*$/, '');
	if (server.server_port != null && Number(server.server_port) !== 443 &&
		Number(server.server_port) !== 853 && Number(server.server_port) !== 0)
		host += ':' + server.server_port;
	const proto = (server.type || '').toUpperCase();
	return [ host, proto ].filter(Boolean).join(' · ');
}

function ruleMapRows(rules, groupMap, apiOk) {
	const direct = [];
	const proxy = [];
	arrayOf(rules).forEach((rule) => {
		if (!rule || rule.action !== 'route' || !rule.outbound)
			return;
		const outbound = rule.outbound;
		if (outbound === 'block-out' || outbound === 'dns-out')
			return;
		const conditions = arrayOf(rule.conditions).length
			? arrayOf(rule.conditions).map((x) => String(x))
			: [ String(rule.condition || _('All traffic')) ];
		if (outbound === 'direct-out') {
			direct.push({
				id: 'rule-direct-' + (rule.index || direct.length),
				label: rule.label || '',
				conditions,
				chain: [ _('Direct') ],
				leaf: null,
				strategy: _('No proxy'),
				direct: true
			});
			return;
		}
		const isGroup = !!(groupMap && groupMap[outbound]);
		if (!isGroup && apiOk)
			return;
		let chain, leaf = null;
		if (!isGroup) {
			chain = [ outbound ];
		} else {
			chain = resolveChain(groupMap, outbound);
			const last = chain.length ? chain[chain.length - 1] : '';
			if (last && !(groupMap && groupMap[last])) {
				leaf = last;
				chain = chain.slice(0, -1);
			}
			if (!chain.length)
				chain = [ outbound ];
		}
		const lastGroup = chain[chain.length - 1];
		const strategy = groupTypeLabel(groupMap && groupMap[lastGroup] && groupMap[lastGroup].type);
		proxy.push({
			id: 'rule-' + (rule.index || proxy.length),
			label: rule.label || '',
			conditions,
			chain,
			leaf,
			strategy,
			direct: false
		});
	});
	return direct.concat(proxy);
}

function proxyGroupKey(row) {
	return JSON.stringify([
		arrayOf(row && row.chain),
		String((row && row.strategy) || '')
	]);
}

function makeDnsExit(server, groupMap, finalOut, nodes) {
	if (!server)
		return { kind: 'direct', title: _('Direct'), meta: _('Unknown outbound') };
	if (server.type === 'local')
		return { kind: 'system', title: _('Local'), meta: _('System resolver') };
	const detour = server.detour || '';
	if (detour === 'direct-out')
		return { kind: 'direct', title: _('Direct'), meta: _('No proxy') };
	if (detour === 'block-out')
		return { kind: 'system', title: _('Blocked'), meta: _('No proxy') };
	const target = detour || finalOut;
	if (!target)
		return { kind: 'direct', title: _('Direct'), meta: _('Default outbound') };
	if (target === 'direct-out')
		return { kind: 'direct', title: _('Direct'), meta: _('No proxy') };
	if (target === 'block-out')
		return { kind: 'system', title: _('Blocked'), meta: _('No proxy') };
	const chain = resolveChain(groupMap, target);
	const chainTags = chain.length ? chain : [ target ];
	let leafTag = null;
	let groupTags = chainTags;
	const last = chainTags[chainTags.length - 1];
	if (last && !(groupMap && groupMap[last])) {
		leafTag = last;
		groupTags = chainTags.slice(0, -1);
	}
	return {
		kind: 'proxy',
		chain: chainTags.map((part) => chainLabel(part, nodes)),
		chainGroups: groupTags.map((part) => chainLabel(part, nodes)),
		leafTag,
		leaf: leafTag ? leafDisplay(leafTag, nodes) : null,
		meta: _('Current selection')
	};
}

function dnsMapRows(dns, groupMap, nodes) {
	const out = [];
	if (!dns)
		return out;
	const servers = {};
	arrayOf(dns.servers).forEach((s) => {
		if (s && s.tag)
			servers[s.tag] = s;
	});
	const finalOut = dns.default_outbound || '';
	arrayOf(dns.rules).forEach((rule, i) => {
		if (!rule || !rule.server)
			return;
		const server = servers[rule.server] || { tag: rule.server, label: rule.server };
		const conditions = arrayOf(rule.conditions).length
			? arrayOf(rule.conditions).map((x) => String(x))
			: [ String(rule.condition || _('All DNS queries')) ];
		out.push({
			id: 'dns-' + i,
			label: rule.label || '',
			conditions,
			resolver: {
				name: dnsResolverName(server),
				meta: dnsResolverMeta(server),
				type: server.type === 'local' ? 'LOCAL' : String(server.type || '').toUpperCase()
			},
			exit: makeDnsExit(server, groupMap, finalOut, nodes),
			final: !!rule.final
		});
	});
	return out;
}

return view.extend({
	render() {
		hp.installTokens();

		let data = null;
		let groups = {};
		let nodes = {};
		let groupOrder = [];
		let apiAvailable = null;
		let mapScene = null;
		let dnsScene = null;
		let signature = '';
		let inFlight = false;
		let tick = 0;
		let timer = null;
		let raf = 0;
		const content = E('div', { 'class': 'hp-map-content' });

		function legend() {
			return E('div', { 'class': 'hp-map-legend', 'aria-label': _('Legend') }, [
				E('span', { 'class': 'hp-map-legend-item' }, [
					E('span', { 'class': 'hp-map-legend-direct', 'aria-hidden': 'true' }),
					_('Direct')
				]),
				E('span', { 'class': 'hp-map-legend-item' }, [
					E('span', { 'class': 'hp-map-legend-line', 'aria-hidden': 'true' }),
					_('Matched path')
				]),
				E('span', { 'class': 'hp-map-legend-item' }, [
					E('span', { 'class': 'hp-map-legend-dot', 'aria-hidden': 'true' }),
					_('Current selection')
				])
			]);
		}

		function cardHead(title, id) {
			return E('div', { 'class': 'hp-map-card-head' }, [
				E('h2', { 'class': 'hp-map-card-title', 'id': id }, [ title ]),
				legend()
			]);
		}

		function colHead(title, cls) {
			return E('h3', { 'class': 'hp-map-col-head' + (cls ? ' ' + cls : '') }, [
				E('span', { 'class': 'hp-map-col-dot', 'aria-hidden': 'true' }),
				title
			]);
		}

		function mapHead(labels) {
			return E('div', { 'class': 'hp-map-head' }, [
				colHead(labels[0]),
				colHead(labels[1], 'mid'),
				colHead(labels[2], 'right')
			]);
		}

		function pinLabel(label, conditions) {
			return label + ': ' + conditions.join(', ') + '. ' + _('Click to pin path');
		}

		function sourceNode(row, paths) {
			const label = row.label || _('Rule');
			const title = pinLabel(label, row.conditions);
			const copy = E('span', { 'class': 'hp-map-source-copy' });
			copy.appendChild(E('span', { 'class': 'hp-map-source-name' }, [ label ]));
			const lines = E('span', { 'class': 'hp-map-source-lines' });
			row.conditions.forEach((condition) => {
				lines.appendChild(E('span', { 'class': 'hp-map-mono' }, [ condition ]));
			});
			copy.appendChild(lines);
			const el = E('div', {
				'class': 'hp-map-node hp-map-source',
				'tabindex': '0',
				'role': 'button',
				'aria-label': title,
				'title': title
			}, [ copy ]);
			el.dataset.row = row.id;
			el.dataset.paths = paths || row.id;
			return el;
		}

		function chainNode(chain, strategy, paths, rowId) {
			const chainEl = E('span', { 'class': 'hp-map-chain' });
			chain.forEach((part, index) => {
				if (index > 0)
					chainEl.appendChild(E('span', { 'class': 'hp-map-chev', 'aria-hidden': 'true' }, [ '›' ]));
				chainEl.appendChild(E('span', {
					'class': index === 0 ? 'hp-map-truncate' : 'hp-map-truncate hp-map-soft'
				}, [ part ]));
			});
			const groupLabel = strategy || _('Proxy group');
			const title = _('Proxy group') + ': ' + chain.join(' › ') + '. ' + groupLabel;
			const el = E('div', {
				'class': 'hp-map-node hp-map-mid',
				'tabindex': '0',
				'role': 'button',
				'aria-label': title,
				'title': title
			}, [
				chainEl,
				E('span', { 'class': 'hp-map-badge' }, [ groupLabel ])
			]);
			el.dataset.row = rowId;
			el.dataset.paths = paths || rowId;
			return el;
		}

		function leafNode(leaf, paths, extraClass) {
			const title = [
				leaf.state,
				leaf.provider,
				leaf.name,
				leaf.meta
			].filter(Boolean).join(' · ') + '. ' + _('Click to pin path');
			const top = E('span', { 'class': 'hp-map-leaf-top' });
			if (leaf.provider)
				top.appendChild(E('span', { 'class': 'hp-map-leaf-provider' }, [ leaf.provider ]));
			if (leaf.state)
				top.appendChild(E('span', { 'class': 'hp-map-leaf-state' }, [ leaf.state ]));
			const copy = E('span', { 'class': 'hp-map-leaf-copy' });
			if (leaf.provider || leaf.state)
				copy.appendChild(top);
			copy.appendChild(E('span', { 'class': 'hp-map-leaf-name' }, [ leaf.name ]));
			if (leaf.meta)
				copy.appendChild(E('span', { 'class': 'hp-map-leaf-meta' }, [ leaf.meta ]));
			const el = E('div', {
				'class': 'hp-map-node hp-map-leaf' + (extraClass ? ' ' + extraClass : ''),
				'tabindex': '0',
				'role': 'button',
				'aria-label': title,
				'title': title
			}, [
				E('span', { 'class': 'hp-map-leaf-dot', 'aria-hidden': 'true' }),
				copy
			]);
			el.dataset.paths = paths || '';
			return el;
		}

		function proxyLeafData(row) {
			if (row.leaf) {
				const d = leafDisplay(row.leaf, nodes);
				return {
					provider: d.provider,
					name: d.name,
					meta: d.meta === _('Current selection') ? '' : d.meta,
					state: _('Current selection')
				};
			}
			return { provider: '', name: _('Unknown outbound'), meta: '', state: '' };
		}

		function dnsRuleLabel(row) {
			if (row.label)
				return row.label;
			if (row.final)
				return _('Final DNS rule');
			return _('DNS rule');
		}

		function dnsExitLeaf(exit) {
			if (exit.kind === 'direct')
				return { provider: '', name: _('Direct'), meta: _('No proxy'), state: '' };
			if (exit.kind === 'system')
				return { provider: '', name: _('Local'), meta: _('System resolver'), state: '' };
			const leaf = exit.leaf || { provider: '', name: _('Unknown outbound'), meta: '' };
			const groups = exit.chainGroups || [];
			return {
				provider: groups.length ? groups.join(' › ') : leaf.provider,
				name: groups.length ? [ leaf.provider, leaf.name ].filter(Boolean).join(' ') : leaf.name,
				meta: leaf.meta === _('Current selection') ? '' : leaf.meta,
				state: _('Current selection')
			};
		}

		function dnsExitKey(exit) {
			if (exit.kind === 'direct')
				return 'direct';
			if (exit.kind === 'system')
				return 'system';
			return 'proxy:' + (exit.leafTag || '') + ':' +
				(exit.chainGroups || []).join('>') + ':' + (exit.chain || []).join('>');
		}

		function dnsExitClass(exit) {
			if (exit.kind === 'direct')
				return 'is-direct';
			if (exit.kind === 'system')
				return 'is-system';
			return '';
		}

		function dnsResolverNode(row, paths) {
			const title = row.resolver.name + (row.resolver.meta ? ' · ' + row.resolver.meta : '');
			const copy = E('span', { 'class': 'hp-map-leaf-copy' }, [
				E('span', { 'class': 'hp-map-leaf-name' }, [ row.resolver.name ]),
				E('span', { 'class': 'hp-map-leaf-meta' }, [ row.resolver.meta ])
			]);
			const children = [ copy ];
			if (row.resolver.type)
				children.push(E('span', { 'class': 'hp-map-badge' }, [ row.resolver.type ]));
			const el = E('div', {
				'class': 'hp-map-node hp-map-mid hp-map-dns-resolver',
				'tabindex': '0',
				'role': 'button',
				'aria-label': title,
				'title': title + '. ' + _('Click to pin path')
			}, children);
			el.dataset.row = row.id;
			el.dataset.paths = paths || row.id;
			return el;
		}

		function routeCard(row, labels, mid, leaf) {
			const card = E('div', { 'class': 'hp-map-route-card' }, [
				E('div', { 'class': 'hp-map-route-step' }, [
					E('span', { 'class': 'hp-map-route-label' }, [ labels[0] ]),
					sourceNode(row, row.id)
				]),
				E('div', { 'class': 'hp-map-route-connector', 'aria-hidden': 'true' }),
				E('div', { 'class': 'hp-map-route-step' }, [
					E('span', { 'class': 'hp-map-route-label' }, [ labels[1] ]),
					mid
				]),
				E('div', { 'class': 'hp-map-route-connector', 'aria-hidden': 'true' }),
				E('div', { 'class': 'hp-map-route-step' }, [
					E('span', { 'class': 'hp-map-route-label' }, [ labels[2] ]),
					leaf
				])
			]);
			card.dataset.paths = row.id;
			return card;
		}

		function buildDirectBand(rows) {
			const band = E('section', { 'class': 'hp-map-direct' }, []);
			band.appendChild(E('div', { 'class': 'hp-map-section' }, [
				E('span', { 'class': 'hp-map-section-mark blue', 'aria-hidden': 'true' }),
				_('Direct')
			]));
			const gridEl = E('div', { 'class': 'hp-map-direct-grid' });
			const rowsEl = E('div', { 'class': 'hp-map-direct-rows' });
			rows.forEach((row) => {
				const title = pinLabel(row.label || _('Direct'), row.conditions);
				const rule = E('div', {
					'class': 'hp-map-direct-rule',
					'tabindex': '0',
					'role': 'button',
					'aria-label': title,
					'title': title
				}, [
					E('span', { 'class': 'hp-map-direct-name' }, [ row.label || _('Direct') ]),
					E('span', { 'class': 'hp-map-direct-conditions' }, row.conditions.map((condition) => {
						return E('span', { 'class': 'hp-map-mono' }, [ condition ]);
					}))
				]);
				rule.dataset.row = row.id;
				rule.dataset.paths = row.id;
				rowsEl.appendChild(rule);
			});
			const targetPaths = rows.map((row) => row.id).join(' ');
			const target = leafNode({
				provider: '',
				name: _('Direct'),
				meta: _('No proxy'),
				state: ''
			}, targetPaths, 'is-direct hp-map-direct-target is-static');
			target.dataset.kind = 'direct';
			target.removeAttribute('tabindex');
			target.removeAttribute('role');
			target.setAttribute('aria-label', _('Direct') + ' · ' + _('No proxy'));
			target.setAttribute('title', _('Direct') + ' · ' + _('No proxy'));
			gridEl.appendChild(rowsEl);
			gridEl.appendChild(E('div', { 'class': 'hp-map-direct-link', 'aria-hidden': 'true' }));
			gridEl.appendChild(target);
			gridEl.appendChild(E('div', { 'class': 'hp-map-direct-flow-layer', 'aria-hidden': 'true' }));
			band.appendChild(gridEl);
			return band;
		}

		function buildScene(rows, board, gridEl, flowLayer, leafLayer, options) {
			const scene = {
				rows,
				board,
				grid: gridEl,
				flowLayer,
				leafLayer,
				sourceByPath: {},
				midByPath: {},
				leafByPath: {}
			};
			const slot = E('div', { 'class': 'hp-map-leaf-slot', 'aria-hidden': 'true' });
			const midGroups = {};
			rows.forEach((row) => {
				const source = sourceNode(row, row.id);
				const key = options.midKey ? options.midKey(row) : null;
				let mid;
				gridEl.appendChild(source);
				if (key != null && midGroups[key]) {
					mid = midGroups[key].node;
					midGroups[key].paths.push(row.id);
					gridEl.appendChild(E('div', { 'class': 'hp-map-mid-slot', 'aria-hidden': 'true' }));
				} else {
					mid = options.midBuilder(row);
					if (key != null)
						midGroups[key] = { node: mid, paths: [ row.id ] };
					gridEl.appendChild(mid);
				}
				scene.sourceByPath[row.id] = source;
				scene.midByPath[row.id] = mid;
				gridEl.appendChild(slot.cloneNode(true));
			});
			Object.keys(midGroups).forEach((key) => {
				midGroups[key].node.dataset.paths = midGroups[key].paths.join(' ');
			});
			const leaves = {};
			rows.forEach((row) => {
				const info = options.leafInfo(row);
				if (!info)
					return;
				const key = info.key;
				if (!leaves[key])
					leaves[key] = { leaf: info.leaf, paths: [], kind: info.kind || '' };
				leaves[key].paths.push(row.id);
			});
			Object.keys(leaves).forEach((key) => {
				const item = leaves[key];
				const paths = item.paths.join(' ');
				const leafEl = leafNode(item.leaf, paths, item.kind);
				leafLayer.appendChild(leafEl);
				item.paths.forEach((path) => {
					scene.leafByPath[path] = leafEl;
				});
			});
			return scene;
		}

		function buildProxyBoard(rows) {
			const board = E('div', { 'class': 'hp-map-board' });
			board.appendChild(mapHead([ _('Routing rule'), _('Proxy group'), _('Exit node') ]));
			const desktop = E('div', { 'class': 'hp-map-proxy-desktop' });
			const gridEl = E('div', { 'class': 'hp-map-grid' });
			const flowLayer = E('div', { 'class': 'hp-map-flow-layer', 'aria-hidden': 'true' });
			const leafLayer = E('div', { 'class': 'hp-map-leaf-layer', 'aria-hidden': 'true' });
			gridEl.appendChild(flowLayer);
			gridEl.appendChild(leafLayer);
			const scene = buildScene(rows, board, gridEl, flowLayer, leafLayer, {
				midKey: proxyGroupKey,
				midBuilder: (row) => chainNode(row.chain, row.strategy, row.id, row.id),
				leafInfo: (row) => {
					const key = row.leaf || ('missing:' + row.id);
					return {
						key,
						leaf: proxyLeafData(row),
						kind: row.leaf ? '' : 'is-system'
					};
				}
			});
			desktop.appendChild(gridEl);
			board.appendChild(desktop);

			const mobile = E('div', { 'class': 'hp-map-route-mobile' });
			rows.forEach((row) => {
				mobile.appendChild(routeCard(row,
					[ _('Routing rule'), _('Proxy group'), _('Exit node') ],
					chainNode(row.chain, row.strategy, row.id, row.id),
					leafNode(proxyLeafData(row), row.id, row.leaf ? '' : 'is-system')));
			});
			board.appendChild(mobile);
			return scene;
		}

		function buildDnsBoard(rows) {
			const board = E('div', { 'class': 'hp-map-board' });
			board.appendChild(mapHead([ _('DNS rule'), _('DNS server'), _('Exit node') ]));
			const desktop = E('div', { 'class': 'hp-map-dns-desktop' });
			const gridEl = E('div', { 'class': 'hp-map-grid' });
			const flowLayer = E('div', { 'class': 'hp-map-flow-layer', 'aria-hidden': 'true' });
			const leafLayer = E('div', { 'class': 'hp-map-leaf-layer', 'aria-hidden': 'true' });
			gridEl.appendChild(flowLayer);
			gridEl.appendChild(leafLayer);
			const scene = buildScene(rows, board, gridEl, flowLayer, leafLayer, {
				midBuilder: (row) => dnsResolverNode(row, row.id),
				leafInfo: (row) => ({
					key: dnsExitKey(row.exit),
					leaf: dnsExitLeaf(row.exit),
					kind: dnsExitClass(row.exit)
				})
			});
			desktop.appendChild(gridEl);
			board.appendChild(desktop);

			const mobile = E('div', { 'class': 'hp-map-route-mobile' });
			rows.forEach((row) => {
				mobile.appendChild(routeCard(row,
					[ _('DNS rule'), _('DNS server'), _('Exit node') ],
					dnsResolverNode(row, row.id),
					leafNode(dnsExitLeaf(row.exit), row.id, dnsExitClass(row.exit))));
			});
			board.appendChild(mobile);
			return scene;
		}

		function addFlowPath(svg, rect, from, to, paths) {
			const a = from.getBoundingClientRect();
			const b = to.getBoundingClientRect();
			const x1 = a.right - rect.left;
			const y1 = a.top + a.height / 2 - rect.top;
			const x2 = b.left - rect.left;
			const y2 = b.top + b.height / 2 - rect.top;
			const bend = Math.max(24, (x2 - x1) * 0.46);
			const path = document.createElementNS(SVG_NS, 'path');
			path.setAttribute('class', 'hp-map-flow');
			path.setAttribute('data-paths', paths);
			path.setAttribute('d', 'M ' + x1 + ' ' + y1 + ' C ' + (x1 + bend) + ' ' +
				y1 + ', ' + (x2 - bend) + ' ' + y2 + ', ' + x2 + ' ' + y2);
			svg.appendChild(path);
			return path;
		}

		function createFlowSvg(container, layer) {
			const old = layer.querySelector('svg');
			if (old)
				old.remove();
			const rect = container.getBoundingClientRect();
			const svg = document.createElementNS(SVG_NS, 'svg');
			svg.setAttribute('width', String(rect.width));
			svg.setAttribute('height', String(rect.height));
			svg.setAttribute('viewBox', '0 0 ' + rect.width + ' ' + rect.height);
			svg.setAttribute('aria-hidden', 'true');
			layer.appendChild(svg);
			return { svg, rect };
		}

		function positionLeaves(scene) {
			if (!scene || !scene.grid || !scene.grid.offsetParent)
				return;
			const slot = scene.grid.querySelector('.hp-map-leaf-slot');
			if (!slot)
				return;
			const gridRect = scene.grid.getBoundingClientRect();
			const slotRect = slot.getBoundingClientRect();
			const positioned = [];
			scene.leafLayer.querySelectorAll('.hp-map-leaf').forEach((leafEl) => {
				const paths = (leafEl.getAttribute('data-paths') || '').split(/\s+/).filter(Boolean);
				const mids = paths.map((path) => scene.midByPath[path]).filter(Boolean);
				if (!mids.length)
					return;
				let total = 0;
				mids.forEach((mid) => {
					const r = mid.getBoundingClientRect();
					total += r.top + r.height / 2 - gridRect.top;
				});
				const h = leafEl.getBoundingClientRect().height || 64;
				positioned.push({
					el: leafEl,
					top: total / mids.length - h / 2,
					height: h
				});
			});
			positioned.sort((a, b) => a.top - b.top);
			let cursor = 0;
			positioned.forEach((item) => {
				const top = Math.max(0, item.top, cursor);
				item.el.style.position = 'absolute';
				item.el.style.left = (slotRect.left - gridRect.left) + 'px';
				item.el.style.top = top + 'px';
				item.el.style.width = slotRect.width + 'px';
				cursor = top + item.height + 8;
			});
		}

		function drawScene(scene) {
			if (!scene || !scene.grid || !scene.grid.offsetParent)
				return;
			const built = createFlowSvg(scene.grid, scene.flowLayer);
			positionLeaves(scene);
			scene.rows.forEach((row) => {
				const source = scene.sourceByPath[row.id];
				const mid = scene.midByPath[row.id];
				const leaf = scene.leafByPath[row.id];
				if (source && mid)
					addFlowPath(built.svg, built.rect, source, mid, row.id);
				if (mid && leaf)
					addFlowPath(built.svg, built.rect, mid, leaf, row.id);
			});
		}

		function drawDirectFlow() {
			const gridEl = content.querySelector('.hp-map-direct-grid');
			if (!gridEl)
				return;
			const layer = gridEl.querySelector('.hp-map-direct-flow-layer');
			if (!layer || !layer.offsetParent)
				return;
			const built = createFlowSvg(gridEl, layer);
			const target = gridEl.querySelector('.hp-map-direct-target');
			if (!target)
				return;
			gridEl.querySelectorAll('.hp-map-direct-rule').forEach((rule) => {
				addFlowPath(built.svg, built.rect, rule, target, rule.getAttribute('data-paths') || '');
			});
		}

		function scheduleLayout() {
			if (raf)
				window.cancelAnimationFrame(raf);
			raf = window.requestAnimationFrame(() => {
				raf = 0;
				drawDirectFlow();
				drawScene(mapScene);
				drawScene(dnsScene);
			});
		}

		function clearHot(card) {
			card.classList.remove('is-tracing');
			card.querySelectorAll('.is-hot').forEach((el) => el.classList.remove('is-hot'));
		}

		function applyPaths(card, paths) {
			card.classList.add('is-tracing');
			card.querySelectorAll('[data-paths]').forEach((el) => {
				const own = (el.getAttribute('data-paths') || '').split(/\s+/).filter(Boolean);
				el.classList.toggle('is-hot', paths.some((path) => own.indexOf(path) !== -1));
			});
		}

		function activePathTarget(node) {
			return node && node.closest ? node.closest('[data-paths]:not(.is-static)') : null;
		}

		function bindCard(card) {
			let pinned = '';
			card.addEventListener('pointerover', (event) => {
				if (event.pointerType !== 'mouse' || pinned)
					return;
				const target = activePathTarget(event.target);
				if (!target || !card.contains(target))
					return;
				applyPaths(card, (target.getAttribute('data-paths') || '').split(/\s+/).filter(Boolean));
			});
			card.addEventListener('pointerout', (event) => {
				if (event.pointerType !== 'mouse' || pinned)
					return;
				const related = event.relatedTarget;
				if (related && card.contains(related) && activePathTarget(related))
					return;
				clearHot(card);
			});
			card.addEventListener('focusin', (event) => {
				if (pinned)
					return;
				const target = activePathTarget(event.target);
				if (!target || !card.contains(target))
					return;
				applyPaths(card, (target.getAttribute('data-paths') || '').split(/\s+/).filter(Boolean));
			});
			card.addEventListener('focusout', (event) => {
				if (pinned)
					return;
				const related = event.relatedTarget;
				if (related && card.contains(related) && activePathTarget(related))
					return;
				clearHot(card);
			});
			card.addEventListener('click', (event) => {
				const target = activePathTarget(event.target);
				if (!target) {
					pinned = '';
					clearHot(card);
					return;
				}
				const paths = (target.getAttribute('data-paths') || '').split(/\s+/).filter(Boolean).join(' ');
				if (!paths)
					return;
				if (pinned === paths) {
					pinned = '';
					clearHot(card);
				} else {
					pinned = paths;
					applyPaths(card, paths.split(/\s+/));
				}
			});
			card.addEventListener('keydown', (event) => {
				if (event.key !== 'Enter' && event.key !== ' ')
					return;
				const target = activePathTarget(event.target);
				if (!target)
					return;
				event.preventDefault();
				target.click();
			});
		}

		function dnsInboundNote() {
			const dns = data && data.dns;
			if (!dns)
				return '';
			const parts = [];
			if (dns.hijack_port53)
				parts.push(':53 ' + _('hijack'));
			if (dns.inbound_port != null)
				parts.push(':' + dns.inbound_port + ' ' + _('inbound'));
			return parts.length
				? _('DNS requests come from %s; cache and DoH internals are not drawn.').format(parts.join(' / '))
				: '';
		}

		function buildMapCard() {
			const rows = ruleMapRows(data ? data.rules : [], groups, !!apiAvailable);
			const direct = rows.filter((row) => row.direct);
			const proxy = sortProxyRowsByGroup(rows.filter((row) => !row.direct), groupOrder);
			const card = E('section', {
				'class': 'hp-map-card',
				'aria-labelledby': 'hp-map-rule-title'
			}, []);
			card.appendChild(cardHead(_('Rule map'), 'hp-map-rule-title'));
			if (direct.length)
				card.appendChild(buildDirectBand(direct));
			const section = E('section', { 'class': 'hp-map-proxy-section', 'aria-label': _('Proxy') }, []);
			section.appendChild(E('div', { 'class': 'hp-map-section' }, [
				E('span', { 'class': 'hp-map-section-mark', 'aria-hidden': 'true' }),
				_('Proxy')
			]));
			if (proxy.length) {
				mapScene = buildProxyBoard(proxy);
				section.appendChild(mapScene.board);
			} else {
				section.appendChild(E('div', { 'class': 'hp-map-empty' }, [
					_('No proxy-group rules were generated; traffic uses the configured fallback.')
				]));
			}
			card.appendChild(section);
			card.appendChild(E('div', { 'class': 'hp-map-card-foot' }, [
				E('p', {}, [ _('Direct and proxy rules are shown.') ])
			]));
			return card;
		}

		function buildDnsCard() {
			const card = E('section', {
				'class': 'hp-map-card',
				'aria-labelledby': 'hp-map-dns-title'
			}, []);
			card.appendChild(cardHead(_('DNS routing'), 'hp-map-dns-title'));
			const rows = dnsMapRows(data && data.dns, groups, nodes);
			if (!rows.length) {
				card.appendChild(E('div', { 'class': 'hp-map-empty' }, [
					_('No DNS routing rules were generated.')
				]));
				return card;
			}
			dnsScene = buildDnsBoard(rows);
			card.appendChild(dnsScene.board);
			const note = dnsInboundNote();
			if (note) {
				card.appendChild(E('div', { 'class': 'hp-map-card-foot' }, [
					E('p', {}, [ note ])
				]));
			}
			return card;
		}

		function renderBody() {
			if (!data) {
				dom.content(content, [
					E('div', { 'class': 'hp-map-alert' }, [ _('Failed to load traffic topology.') ])
				]);
				return;
			}
			mapScene = null;
			dnsScene = null;
			const cards = [ buildMapCard(), buildDnsCard() ];
			dom.content(content, cards);
			cards.forEach(bindCard);
			scheduleLayout();
			if (document.fonts && document.fonts.ready)
				document.fonts.ready.then(scheduleLayout);
		}

		function refresh(withGroups) {
			if (inFlight)
				return;
			inFlight = true;
			callTopologyStatus({ groups: !!withGroups, connections: false }).then((res) => {
				inFlight = false;
				if (!res || res.result === false) {
					if (!data)
						renderBody();
					return;
				}
				data = res;
				if (Array.isArray(res.group_order))
					groupOrder = res.group_order;
				if (res.groups_included) {
					groups = res.groups || {};
					nodes = res.nodes || {};
					apiAvailable = !!res.api_available;
				} else if (apiAvailable === null) {
					apiAvailable = !!res.api_available;
				}
				const sig = JSON.stringify({
					rules: res.rules || [],
					dns: res.dns || null,
					groups,
					nodes,
					groupOrder,
					api: apiAvailable
				});
				if (sig !== signature) {
					signature = sig;
					renderBody();
				}
			}).catch(() => {
				inFlight = false;
				if (!data)
					renderBody();
			});
		}

		const page = E('div', { 'class': 'hp-topo-page' }, [
			E('style', {}, [ css ]),
			E('div', { 'class': 'hp-topo-head' }, [
				E('span', { 'class': 'hp-topo-live-dot', 'aria-hidden': 'true' }),
				E('h2', { 'class': 'hp-map-title' }, [ _('Traffic Topology') ])
			]),
			content
		]);

		const onResize = () => scheduleLayout();
		window.addEventListener('resize', onResize);
		window.addEventListener('pagehide', () => {
			window.removeEventListener('resize', onResize);
			if (timer)
				window.clearInterval(timer);
			if (raf)
				window.cancelAnimationFrame(raf);
		});

		refresh(true);
		timer = window.setInterval(() => {
			if (inFlight || document.visibilityState === 'hidden')
				return;
			tick++;
			refresh(tick % GROUPS_EVERY === 0);
		}, REFRESH_MS);

		return page;
	},
	handleSaveApply: null,
	handleSave: null,
	handleReset: null
});
