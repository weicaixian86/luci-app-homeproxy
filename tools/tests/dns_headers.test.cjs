/*
 * DNS headers validator — exercised for real.
 *
 * `headers` is a LuCI DynamicList. LuCI binds the option's validate callback
 * both to the list contents and to the "add item" text field, and calls it
 * with the empty string when that add field is blank (on render and on save).
 *
 * A validator that rejects empty items therefore marks the add field
 * `.cbi-input-invalid` and blocks saving HTTPS/DoH3 DNS servers even when no
 * header is configured. That is the 0.4.62-1 bug: adding a header did not help
 * because clicking "+" clears the add field again.
 *
 * The callback is sliced out of client.js (the module itself cannot be
 * require'd without LuCI) and called with the values LuCI actually passes.
 *
 * Run: node tools/tests/dns_headers.test.cjs
 */

'use strict';

const fs = require('fs');
const path = require('path');

/* <repo>/tools/tests/ -> <repo>/luci-app-homeproxy/htdocs/... */
const CLIENT = path.resolve(__dirname, '..', '..',
	'luci-app-homeproxy', 'htdocs', 'luci-static', 'resources', 'view',
	'homeproxy', 'client.js');

const src = fs.readFileSync(CLIENT, 'utf8');
const start = src.indexOf("so = ss.option(form.DynamicList, 'headers'");
const vstart = (start >= 0) ? src.indexOf('so.validate = ', start) : -1;
const vend = (vstart >= 0) ? src.indexOf('\n\t\t};', vstart) : -1;

if (start < 0 || vstart < 0 || vend < 0) {
	console.error('could not locate the DNS headers validator in client.js');
	process.exit(1);
}

const expr = src.slice(vstart + 'so.validate = '.length, vend + '\n\t\t}'.length);

if (!expr.includes('Each header must be in')) {
	console.error('extracted DNS headers validator does not contain the expected message');
	process.exit(1);
}

let validate;

try {
	validate = new Function('_', 'return (' + expr + ');')((s) => s);
}
catch (e) {
	console.error('failed to evaluate the extracted validator: ' + e.message);
	process.exit(1);
}

let failed = 0;
let passed = 0;

function check(desc, value, wantValid) {
	const got = validate(null, value);

	if (wantValid ? got === true : typeof got === 'string') {
		passed++;
		console.log('  ok   ' + desc);
	}
	else {
		failed++;
		console.log('  FAIL ' + desc);
		console.log('         got  ' + JSON.stringify(got));
		console.log('         want ' + (wantValid ? 'true' : 'an error message'));
	}
}

check("empty add field passes (the save-blocking case)", '', true);
check("whitespace-only add field passes", '   ', true);
check('missing headers value passes', null, true);
check('empty headers array passes', [], true);
check('array with a blank entry passes', [''], true);
check('single valid header passes', 'Accept: application/dns-message', true);
check('valid header array passes', ['Accept: application/dns-message', 'X-Test=1'], true);
check('malformed header is rejected', 'malformed', false);
check('malformed header inside an array is rejected', ['Accept: application/dns-message', 'bad'], false);

console.log('');
console.log((failed ? 'FAIL' : 'OK') + ' dns_headers: ' + passed + ' passed, ' + failed + ' failed');

process.exit(failed ? 1 : 0);
