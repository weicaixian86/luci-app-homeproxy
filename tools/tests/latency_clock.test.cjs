/*
 * Latency-probe clock test for luci-app-homeproxy.
 *
 * `monotonicMs()` in luci.homeproxy turns /proc/uptime into milliseconds for
 * the node latency probe. The kernel here prints only two decimals
 * ("2072.81 1987.41"), and the old code read the fractional part straight to
 * the end of the line: substr("2072.81 1987.41", 5) = "81 1987.41",
 * int(substr(frac, 0, 3)) = int("81 ") = 81 instead of 810. Centiseconds were
 * added as if they were milliseconds, so every sub-second ICMP latency was
 * reported ~10x too low (272 ms RTT → 28 ms, 29 ms → 3 ms).
 *
 * luci.homeproxy is an rpcd ucode plugin and cannot be require'd here, so the
 * function is sliced out verbatim and evaluated with fakes for the ucode
 * builtins it uses (readfile, trim, index, substr, int, length).
 *
 * Run: node tools/tests/latency_clock.test.cjs
 */

'use strict';

const fs = require('fs');
const path = require('path');

const PLUGIN = path.resolve(__dirname, '..', '..', 'luci-app-homeproxy',
	'root', 'usr', 'share', 'rpcd', 'ucode', 'luci.homeproxy');

const src = fs.readFileSync(PLUGIN, 'utf8');

/* Take a whole function by brace matching, so the slice cannot silently
   include the next function if the body is reformatted. */
function sliceFunction(signature) {
	const start = src.indexOf(signature);

	if (start < 0) {
		console.error('FAIL latency_clock: cannot locate `' + signature + '` in '
			+ 'luci.homeproxy (the helper was renamed or inlined again)');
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
		console.error('FAIL latency_clock: unbalanced braces after ' + signature);
		process.exit(1);
	}

	return src.slice(start, end);
}

const block = sliceFunction('const monotonicMs = () => {');

function makeApi(uptime) {
	return new Function('readfile', 'trim', 'index', 'substr', 'int', 'length', block + `
		return { monotonicMs };`)(
		() => uptime,
		(v) => String(v).trim(),
		(s, sub) => String(s).indexOf(sub),
		(s, off, len) => String(s).substr(off, len),
		(v) => {
			const n = parseInt(String(v), 10);
			return isNaN(n) ? 0 : n;
		},
		(v) => String(v).length);
}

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

/* ── the regression: two-decimal uptime like the kernel on 237 ─────────── */
check('two-decimal uptime (2072.81 1987.41) is 2072810 ms, not 2072081',
	makeApi('2072.81 1987.41\n').monotonicMs(), 2072810);

check('one-decimal uptime gets a zero-padded fraction (2072.8 -> .800)',
	makeApi('2072.8 1987.41\n').monotonicMs(), 2072800);

check('three decimals are used as-is (2072.812 -> 2072812)',
	makeApi('2072.812 1987.41\n').monotonicMs(), 2072812);

check('more than three decimals are truncated (2072.812345 -> 2072812)',
	makeApi('2072.812345 1987.41\n').monotonicMs(), 2072812);

check('no second field still works (17.29 -> 17290)',
	makeApi('17.29\n').monotonicMs(), 17290);

/* ── edge cases ─────────────────────────────────────────────────────────── */
check('no fractional part at all (12345 23456 -> 12345000)',
	makeApi('12345 23456\n').monotonicMs(), 12345000);

check('sub-second uptime returns null (0.50 0.50)',
	makeApi('0.50 0.50\n').monotonicMs(), null);

check('empty read returns null',
	makeApi('').monotonicMs(), null);

console.log('latency_clock: ' + passed + ' passed, ' + failed + ' failed');
process.exit(failed ? 1 : 0);
