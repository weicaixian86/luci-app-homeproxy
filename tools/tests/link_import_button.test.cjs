/*
 * "Import share links" modal: the Import button must not be clickable while
 * the textarea is empty (and whitespace-only counts as empty), and the click
 * handler must refuse an empty input with a warning instead of silently
 * closing the modal. An empty click used to close the dialog with no feedback.
 *
 * node.js cannot be require'd, so handleLinkImport is sliced out verbatim and
 * evaluated against tiny fakes for ui/E/uci.
 *
 * Run: node tools/tests/link_import_button.test.cjs
 */

'use strict';

if (!String.prototype.format) {
	String.prototype.format = function() {
		let i = 0;
		const args = arguments;

		return this.replace(/%s/g, () => (args[i] !== undefined ? args[i++] : ''));
	};
}

const fs = require('fs');
const path = require('path');

const NODE_JS = path.resolve(__dirname, '..', '..', 'luci-app-homeproxy',
	'htdocs', 'luci-static', 'resources', 'view', 'homeproxy', 'node.js');

const src = fs.readFileSync(NODE_JS, 'utf8');

function sliceFunction(signature) {
	const start = src.indexOf(signature);

	if (start < 0) {
		console.error('FAIL link_import_button: cannot locate `' + signature + '` in node.js');
		process.exit(1);
	}

	let depth = 0, end = -1;
	let i = src.indexOf('{', start);

	while (i < src.length) {
		const ch = src[i];

		if (ch === "'" || ch === '"' || ch === '`') {
			const quote = ch;
			i++;
			while (i < src.length && src[i] !== quote) {
				if (src[i] === '\\') i++;
				i++;
			}
			i++;
			continue;
		}

		if (ch === '/' && src[i + 1] === '*') {
			const close = src.indexOf('*/', i + 2);
			i = close < 0 ? src.length : close + 2;
			continue;
		}

		if (ch === '/' && src[i + 1] === '/') {
			const nl = src.indexOf('\n', i + 2);
			i = nl < 0 ? src.length : nl + 1;
			continue;
		}

		if (ch === '{') {
			depth++;
		}
		else if (ch === '}') {
			depth--;
			if (depth === 0) { end = i + 1; break; }
		}

		i++;
	}

	if (end < 0) {
		console.error('FAIL link_import_button: unbalanced braces after ' + signature);
		process.exit(1);
	}

	return src.slice(start, end);
}

const block = sliceFunction('ss.handleLinkImport = function() {');

let failed = 0;
let passed = 0;

function check(desc, got, want) {
	const g = JSON.stringify(got);
	const w = JSON.stringify(want);

	if (g === w) {
		passed++;
		console.log('  ok   ' + desc);
	}
	else {
		failed++;
		console.log('  FAIL ' + desc);
		console.log('         got  ' + g);
		console.log('         want ' + w);
	}
}

function makeHarness() {
	const state = {
		notes: [],
		added: [],
		sets: [],
		saved: 0,
		hidden: false,
		modal: null,
		parsed: []
	};

	function E(tag, attrs, children) {
		if (typeof attrs === 'string' || typeof attrs === 'number') {
			children = [attrs];
			attrs = {};
		}

		const el = {
			tag: tag,
			children: children || [],
			listeners: {},
			addEventListener: function(ev, fn) {
				(this.listeners[ev] = this.listeners[ev] || []).push(fn);
			},
			focus: function() { this.focused = true; }
		};

		Object.assign(el, attrs || {});
		return el;
	}

	const ui = {
		Textarea: function() {
			this.el = {
				value: '',
				listeners: {},
				addEventListener: function(ev, fn) {
					(this.listeners[ev] = this.listeners[ev] || []).push(fn);
				},
				focus: function() { this.focused = true; }
			};
			this.frame = {
				firstElementChild: this.el,
				querySelector: (sel) => (sel === 'textarea' ? this.el : null)
			};
			this.render = () => this.frame;
			this.getValue = () => this.el.value;
		},
		createHandlerFn: function(ctx, fn) {
			return fn.bind(ctx);
		},
		showModal: function(title, children) {
			state.modal = { title: title, children: children };
		},
		hideModal: function() {
			state.hidden = true;
		},
		addNotification: function(title, content, type) {
			state.notes.push({ text: content?.children?.[0], type: type || null });
		}
	};

	const L = {
		bind: function(fn, ctx) { return fn.bind(ctx); },
		ui: { hideModal: ui.hideModal }
	};

	const uci = {
		get: function(conf, sid, opt) {
			if (opt !== undefined)
				return '0';

			return null;
		},
		add: function(conf, type, sid) {
			state.added.push([type, sid]);
			return sid;
		},
		set: function(conf, sid, opt, val) {
			state.sets.push([sid, opt, val]);
		},
		save: function() {
			state.saved++;
			return Promise.resolve();
		}
	};

	const ss = {
		map: {
			load: () => Promise.resolve(),
			reset: () => Promise.resolve()
		}
	};

	new Function('ui', 'E', '_', 'uci', 'data', 'hp', 'L', 'features', 'parseShareLink',
		'ss', block + '\nreturn ss;')(
		ui, E, s => s, uci, ['homeproxy'],
		{ calcStringMD5: () => 'hash1' },
		L,
		{},
		(link) => {
			state.parsed.push(link);
			return { label: 'Test node', type: 'vless', server: '1.2.3.4', server_port: '443' };
		},
		ss);

	ss.handleLinkImport();

	const link_input = state.modal.children[1];
	const link_textarea = link_input.querySelector('textarea');
	const import_button = state.modal.children[2].children[2];

	return { ss, state, link_input, link_textarea, import_button, E, ui };
}

(async () => {
	const h = makeHarness();

	check('Import button starts disabled', h.import_button.disabled, true);

	h.link_textarea.value = '   \n\t ';
	h.link_textarea.listeners.input.forEach(fn => fn());
	check('whitespace-only keeps Import disabled', h.import_button.disabled, true);

	h.link_textarea.value = 'vless://uuid@1.2.3.4:443?type=tcp#node';
	h.link_textarea.listeners.input.forEach(fn => fn());
	check('typing a link enables Import', h.import_button.disabled, false);

	h.link_textarea.value = '';
	h.link_textarea.listeners.input.forEach(fn => fn());
	check('clearing the textarea disables Import again', h.import_button.disabled, true);

	h.state.notes.length = 0;
	h.state.hidden = false;
	h.link_textarea.value = '  ';
	h.import_button.click();
	await Promise.resolve();

	check('empty click warns instead of closing',
		[h.state.notes[0]?.type, h.state.notes[0]?.text, h.state.hidden],
		['warning', 'Please enter at least one share link.', false]);
	check('empty click focuses the textarea', h.link_textarea.focused, true);
	check('empty click imports nothing', [h.state.added.length, h.state.saved], [0, 0]);

	h.link_textarea.value = 'vless://uuid@1.2.3.4:443?type=tcp#node\nvless://uuid@1.2.3.4:443?type=tcp#node';
	await h.import_button.click();
	await new Promise(r => setImmediate(r));

	check('duplicate links collapse to one imported node',
		h.state.added.length, 1);
	check('a successful import saves and closes the modal',
		[h.state.saved, h.state.hidden], [1, true]);

	console.log('link_import_button: ' + passed + ' passed, ' + failed + ' failed');
	process.exit(failed ? 1 : 0);
})();
