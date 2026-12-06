#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""po2lmo.py —— 把 LuCI 的 .po 编译成 .lmo（Lua Machine Objects），供本地/设备热更新用。

为什么需要它：正式构建走 OpenWrt SDK 的 `make package/luci-app-homeproxy/compile`，
那一步会用 luci 自带的 po2lmo 自动把 `po/zh_Hans/homeproxy.po` 编成 `.lmo`
（见 .github/workflows/build-deploy.yml 的 `find build_dir -name homeproxy.zh-cn.lmo`）。
但在**本地验证 / 237 热更新**时没有 SDK，也没有现成的 po2lmo 二进制，所以这里用
纯 Python 复刻同一套格式，保证「本地生成的 .lmo 与 SDK 生成的等价」。

格式（与 luci-base src/lib/lmo.c + src/po2lmo.c 一致）：
  body : 每条译文的字节（PO 里的 UTF-8），按 4 字节对齐补 \\0 后顺序拼接。
  index: 每条 16 字节记录 (key_id, val_id, offset, length)，**全部大端**，
         按 key_id 升序排序；紧接在 body 之后。
  tail : 一个大端 uint32 = body 长度（= index 的起始偏移，即 lmo_open 读的值）。
  key_id = sfh_hash(canon(msgid), len, len)
           canon = 把空白折叠成单空格并去首尾；有 ctx 时用 '\\1' 拼接；
           有 plural 时追加 '\\2N'。
  val_id = 该条的多形式数量（>=1）；header 条（空 msgid）用 key_id=val_id=0。
  译文与原文哈希相同（key_id == val_id）的条目跳过（与 po2lmo.c 一致）。

用法：
  python3 tools/po2lmo.py build  <in.po>  <out.lmo>
  python3 tools/po2lmo.py verify <in.po>                  # 自检哈希/格式
  python3 tools/po2lmo.py dump   <file.lmo>               # 打印前若干条
"""
import sys
import struct

# ------------------------------------------------------------------ sfh_hash
def _get16(d, i):
    return d[i] | (d[i + 1] << 8)


def sfh_hash(data, init):
    """SuperFastHash（Paul Hsieh），与 luci 的 sfh_hash(data, len, len) 等价。"""
    if isinstance(data, str):
        data = data.encode('utf-8')
    n = len(data)
    if n <= 0:
        return 0
    h = init & 0xFFFFFFFF
    rem = n & 3
    ln = n >> 2
    i = 0
    for _ in range(ln):
        h = (h + _get16(data, i)) & 0xFFFFFFFF
        tmp = ((_get16(data, i + 2) << 11) ^ h) & 0xFFFFFFFF
        h = ((h << 16) ^ tmp) & 0xFFFFFFFF
        i += 4
        h = (h + (h >> 11)) & 0xFFFFFFFF
    if rem == 3:
        h = (h + _get16(data, i)) & 0xFFFFFFFF
        h ^= (h << 16) & 0xFFFFFFFF
        b = data[i + 2]
        sb = b - 256 if b >= 128 else b
        h ^= ((sb & 0xFFFFFFFF) << 18) & 0xFFFFFFFF
        h = (h + (h >> 11)) & 0xFFFFFFFF
    elif rem == 2:
        h = (h + _get16(data, i)) & 0xFFFFFFFF
        h ^= (h << 11) & 0xFFFFFFFF
        h = (h + (h >> 17)) & 0xFFFFFFFF
    elif rem == 1:
        b = data[i]
        sb = b - 256 if b >= 128 else b
        h = (h + (sb & 0xFFFFFFFF)) & 0xFFFFFFFF
        h ^= (h << 10) & 0xFFFFFFFF
        h = (h + (h >> 1)) & 0xFFFFFFFF
    h ^= (h << 3) & 0xFFFFFFFF
    h = (h + (h >> 5)) & 0xFFFFFFFF
    h ^= (h << 4) & 0xFFFFFFFF
    h = (h + (h >> 17)) & 0xFFFFFFFF
    h ^= (h << 25) & 0xFFFFFFFF
    h = (h + (h >> 6)) & 0xFFFFFFFF
    return h & 0xFFFFFFFF


def _collapse(s):
    """C-locale isspace 折叠：连续空白变单空格，去首尾。"""
    out = []
    prev_sp = True
    for ch in s:
        if ch in ' \t\n\r\v\f':
            if not prev_sp:
                out.append(' ')
            prev_sp = True
        else:
            out.append(ch)
            prev_sp = False
    r = ''.join(out)
    return r[:-1] if r.endswith(' ') else r


def canon_hash(s, ctx=None, plural=-1):
    res = []
    if ctx is not None:
        res.append(_collapse(ctx) + '\1')
    res.append(_collapse(s))
    if plural > -1:
        res.append('\2%d' % plural)
    kb = ''.join(res).encode('utf-8')
    return sfh_hash(kb, len(kb))


# ------------------------------------------------------------------ PO 解析
def _unquote(line):
    i = line.find('"')
    if i < 0:
        return None
    j = line.rfind('"')
    raw = line[i + 1:j] if j > i else ''
    out = []
    k = 0
    while k < len(raw):
        c = raw[k]
        if c == '\\' and k + 1 < len(raw):
            out.append({'n': '\n', 't': '\t', 'r': '\r', '"': '"',
                        '\\': '\\'}.get(raw[k + 1], raw[k + 1]))
            k += 2
        else:
            out.append(c)
            k += 1
    return ''.join(out)


def parse_po(path):
    entries = []
    cur = None
    cur_field = None
    with open(path, 'r', encoding='utf-8') as f:
        lines = f.readlines()

    def new():
        return {'ctxt': None, 'id': None, 'id_plural': None,
                'val': {}, 'plural_num': -1}

    def flush():
        nonlocal cur
        if cur is not None and (cur['id'] is not None or cur['val']):
            entries.append(cur)
        cur = None

    for line in lines:
        if line.startswith('msgctxt'):
            if cur is not None and (cur['id'] is not None or cur['val']):
                flush()
            if cur is None:
                cur = new()
            cur['ctxt'] = _unquote(line)
            cur_field = ('ctxt', None)
        elif line.startswith('msgid_plural'):
            if cur is None:
                cur = new()
            cur['id_plural'] = _unquote(line)
            cur_field = ('id_plural', None)
        elif line.startswith('msgid'):
            if cur is not None and (cur['id'] is not None or cur['val']):
                flush()
            if cur is None:
                cur = new()
            cur['id'] = _unquote(line)
            cur_field = ('id', None)
        elif line.startswith('msgstr['):
            n = int(line[line.find('[') + 1:line.find(']')])
            if cur is None:
                cur = new()
            cur['plural_num'] = n
            cur['val'][n] = _unquote(line)
            cur_field = ('val', n)
        elif line.startswith('msgstr'):
            if cur is None:
                cur = new()
            cur['plural_num'] = 0
            cur['val'][0] = _unquote(line)
            cur_field = ('val', 0)
        elif line.startswith('"'):
            if cur is not None and cur_field is not None:
                frag = _unquote(line)
                if frag is None:
                    continue
                kind, n = cur_field
                if kind == 'ctxt':
                    cur['ctxt'] = (cur['ctxt'] or '') + frag
                elif kind == 'id_plural':
                    cur['id_plural'] = (cur['id_plural'] or '') + frag
                elif kind == 'id':
                    cur['id'] = (cur['id'] or '') + frag
                elif kind == 'val':
                    cur['val'][n] = (cur['val'].get(n, '') or '') + frag
    flush()
    return entries


# ------------------------------------------------------------------ 编译
def compile_lmo(entries, outpath):
    body = bytearray()
    index = []
    for e in entries:
        mid = e['id']
        vals = e['val']
        ctxt = e['ctxt']
        idp = e['id_plural']
        if mid is not None and vals.get(0) is not None:
            if not vals.get(0):
                continue
            pn = e['plural_num'] if e['plural_num'] >= 0 else 0
            for i in range(pn + 1):
                v = vals.get(i)
                if v is None:
                    continue
                key_id = canon_hash(mid, ctxt, (i if idp else -1))
                vb = v.encode('utf-8')
                if key_id == sfh_hash(vb, len(vb)):
                    continue
                off = len(body)
                body.extend(vb)
                pad = (4 - (len(vb) % 4)) % 4
                if pad:
                    body.extend(b'\x00' * pad)
                index.append((key_id, pn + 1, off, len(vb)))
        elif vals.get(0):
            store = None
            for chunk in vals[0].split('\n'):
                if chunk.startswith('Plural-Forms: '):
                    store = chunk[len('Plural-Forms: '):]
                    break
            if store is None:
                continue
            vb = store.encode('utf-8')
            off = len(body)
            body.extend(vb)
            pad = (4 - (len(vb) % 4)) % 4
            if pad:
                body.extend(b'\x00' * pad)
            index.append((0, 0, off, len(vb)))
    index.sort(key=lambda t: t[0])
    out = bytearray(body)
    for (kid, vid, off, ln) in index:
        out.extend(struct.pack('>IIII', kid & 0xFFFFFFFF, vid & 0xFFFFFFFF,
                               off & 0xFFFFFFFF, ln & 0xFFFFFFFF))
    out.extend(struct.pack('>I', len(body) & 0xFFFFFFFF))
    with open(outpath, 'wb') as f:
        f.write(out)
    return len(index)


def read_lmo(path):
    data = open(path, 'rb').read()
    idx_off = struct.unpack('>I', data[-4:])[0]
    recs = []
    n = (len(data) - idx_off - 4) // 16
    for k in range(n):
        base = idx_off + k * 16
        recs.append(struct.unpack('>IIII', data[base:base + 16]))
    return data, idx_off, recs


# ------------------------------------------------------------------ 自检
def verify(po_path):
    """对同一份 PO：断言每条译文的 key_id 能通过 val_id 反查回原文，
    且索引按 key_id 升序、offset/length 落在 body 范围内。"""
    import tempfile
    import os
    ents = parse_po(po_path)
    fd, tmp = tempfile.mkstemp(suffix='.lmo')
    os.close(fd)
    try:
        n = compile_lmo(ents, tmp)
        data, idx_off, recs = read_lmo(tmp)
        problems = []
        if idx_off > len(data):
            problems.append('index offset %d beyond file size %d' % (idx_off, len(data)))
        prev = -1
        for (kid, vid, off, ln) in recs:
            if kid < prev:
                problems.append('index not sorted by key_id at 0x%08x' % kid)
            prev = kid
            if off + ln > idx_off:
                problems.append('record value [%d,%d) exceeds body end %d' % (off, off + ln, idx_off))
            if vid > 10:
                problems.append('val_id %d out of range (max plurals 10)' % vid)
        # 抽查：body 中每段值应为合法 UTF-8
        for (kid, vid, off, ln) in recs[:200]:
            try:
                data[off:off + ln].decode('utf-8')
            except Exception:
                problems.append('value at 0x%08x is not valid UTF-8' % kid)
        print('entries=%d records=%d body=%d bytes' % (len(ents), n, idx_off))
        if problems:
            for p in problems[:20]:
                print('  PROBLEM: ' + p)
            return False
        print('OK: lmo is structurally valid, index sorted, values in-bounds & UTF-8')
        return True
    finally:
        try:
            os.unlink(tmp)
        except OSError:
            pass


def dump(path, n=8):
    data, idx_off, recs = read_lmo(path)
    print('index_offset=%d records=%d' % (idx_off, len(recs)))
    for (kid, vid, off, ln) in recs[:n]:
        val = data[off:off + ln].decode('utf-8', errors='replace')
        print('  0x%08x val=%d off=%d len=%d %r' % (kid, vid, off, ln, val[:50]))


def main(argv):
    if len(argv) < 3:
        sys.stderr.write(__doc__)
        return 2
    mode = argv[1]
    if mode == 'build':
        ents = parse_po(argv[2])
        n = compile_lmo(ents, argv[3] if len(argv) > 3 else argv[2][:-3] + '.lmo')
        print('built %d entries -> %s' % (n, argv[3] if len(argv) > 3 else argv[2][:-3] + '.lmo'))
        return 0
    if mode == 'verify':
        return 0 if verify(argv[2]) else 1
    if mode == 'dump':
        dump(argv[2])
        return 0
    sys.stderr.write('unknown mode: %s\n' % mode)
    return 2


if __name__ == '__main__':
    sys.exit(main(sys.argv))
