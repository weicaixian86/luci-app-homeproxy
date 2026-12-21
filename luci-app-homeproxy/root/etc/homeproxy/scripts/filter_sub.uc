#!/usr/bin/ucode
/*
 * SPDX-License-Identifier: GPL-2.0-only
 *
 * 用法：ucode -S filter_sub.uc <body_file> <mode> <keywords_file>
 * 解析、过滤与编码由 homeproxy-native 完成，此处仅保留兼容入口。
 */

'use strict';

import { access } from 'fs';
import { shellQuote } from 'homeproxy';

const body_file = ARGV[0],
      mode = ARGV[1] || 'blacklist',
      kw_file = ARGV[2];

if (!body_file || !kw_file)
	exit(2);

const binary = '/usr/bin/homeproxy-native';
const args = sprintf('%s %s %s',
	shellQuote(body_file), shellQuote(mode), shellQuote(kw_file));

if (access(binary))
	exit(system(sprintf('%s filter-sub %s', shellQuote(binary), args)));

exit(system(sprintf('%s -S filter_sub_legacy.uc %s',
	shellQuote('/usr/bin/ucode'), args)));
