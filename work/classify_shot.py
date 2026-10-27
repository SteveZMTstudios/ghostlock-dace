#!/usr/bin/env python3
"""classify_shot.py -- 逐发归因，不做"成功率"。

用法:  python classify_shot.py e1-a1 e1-a2 ...

输入:
  hot-<tag>.out            hot.sh 的完整输出
  rn-<tag>-pstore.log      hot.sh 抓的 pstore 尾部（崩了才有内容）

输出列:
  tag  RESULT  walks(成功数)  失败walk  pc偏移  x27类  T+preW2  owners

判据（与 EXP-2026-10-27-controlled.md §3 一致）:
  V1 = 走完的 walk 数 / 失败发生在 walk#几
  V2 = 崩点偏移 + x27 类 (NULL / TS / PTR / -)
  V3 = [T+...ms] pre-W2 drain
  V4 = owners: N
  V5 = RESULT=

x27 分类规则（可证伪，不要凭印象）:
  == 0                -> NULL
  高 16 位 == 0xffff  -> PTR     （内核指针；实测等于该发日志里的 fake_lock）
  否则若与 oops 时间戳差 0~3ms -> TS  （纳秒时间戳被写进栈槽）
  其余                -> JUNK
"""
import re
import sys
import glob
import os

W = os.path.dirname(os.path.abspath(__file__))


def load(path):
    try:
        return open(path, 'rb').read().decode('utf-8', 'replace')
    except OSError:
        return ''


def classify(tag):
    out = load(os.path.join(W, 'hot-%s.out' % tag))
    pst = load(os.path.join(W, 'rn-%s-pstore.log' % tag))

    res = '?'
    m = re.search(r'RESULT=(\S+)', out)
    if m:
        res = m.group(1)

    # 第三类结果：payload 自己的页闸门拒绝点火（安全拒绝，不是崩溃也不是竞态）。
    # 实测 e1-a5/a6：REFUSING to ignite 各 4 次 -> attempt 5 failed -> TERMINAL，
    # 全程 0 次 walk。把这类混进"成功率"会把"没点火"算成"打输了"。
    refusals = len(re.findall(r'REFUSING to ignite', out))

    walks = re.findall(r'mcast route won seq=\d+ walk#(\d+)', out)
    # REFUSED only when the gate actually stopped the shot: it refused AND the
    # run ended TERMINAL AND no walk ever won.  An earlier version overrode the
    # result whenever the string appeared, which mislabelled f1 (MAGISK 65 s)
    # as REFUSED -- a retry can refuse and still succeed (rescue5/rescue9 did).
    if refusals and res == 'TERMINAL' and not walks:
        res = 'REFUSED'

    fail_walk = ''
    m = re.search(r'mcast route (?:seq=\d+ )?walk#(\d+)', out)
    if m and len(walks) < 4:
        fail_walk = 'walk#%s' % m.group(1)

    pc = x27 = ''
    # 关键：pstore 只有在该发自己 panic 时才属于它。成功/超时的发，
    # pstore 里是上一发的旧现场（实测 e1-a2 成功，却读到 a1 的
    # queued_spin_lock_slowpath+0x194）。不当心就会把旧现场记到新发头上。
    fresh = res in ("PANIC_REBOOT",)
    if fresh:
        m = re.search(r'pc : (\w+)\+0x([0-9a-f]+)', pst)
        if m:
            pc = '%s+0x%s' % (m.group(1), m.group(2))
    m = re.search(r'x27: ([0-9a-f]{16})', pst) if fresh else None
    cls = '-'
    if m:
        x27 = m.group(1)
        v = int(x27, 16)
        if v == 0:
            cls = 'NULL'
        elif v >> 48 == 0xffff:
            cls = 'PTR'
            # 只有在该发自己的日志里出现过这个值，才能断言"是我们的 fake_lock"；
            # 否则只是一个普通内核指针。2026-10-27 实测 5/5 都能对上。
            if x27 in out:
                cls = 'PTR*'
        else:
            mt = re.search(r'\[\s*(\d+\.\d+)\]', pst)
            if mt and 0 < float(mt.group(1)) * 1e9 - v < 3e6:
                cls = 'TS'
            else:
                cls = 'JUNK'

    # 被测 app 层的身份。hot.sh 2026-10-27 起每发都记 dex=；更早的日志没有这一列，
    # 那正是"以为在测 s33、实际测的是 6aa37e1e"能瞒一晚上的原因。
    m = re.search(r'dex=([0-9a-f]{16})', out)
    dex = m.group(1) if m else '?'

    t = ''
    m = re.search(r'T\+(\d+)ms\] pre-W2 drain', out)
    if m:
        t = m.group(1)

    own = ','.join(re.findall(r'owners: (\d+) fresh tasks', out))

    return dict(tag=tag, res=res, won=len(walks), fail=fail_walk,
                pc=pc, cls=cls, x27=x27, t=t, own=own, ref=refusals, dex=dex)


if __name__ == '__main__':
    tags = sys.argv[1:]
    if not tags:
        tags = ['e1-a%d' % i for i in range(1, 7)]
    print('%-10s %-14s %-17s %-4s %-7s %-34s %-5s %-7s %s' %
          ('tag', 'RESULT', 'dex', 'walks', 'fail', 'pc', 'x27', 'T+pre', 'owners'))
    tally = {}
    for tg in tags:
        r = classify(tg)
        if r['res'] == '?':
            continue
        print('%-10s %-14s %-17s %-4s %-7s %-34s %-5s %-7s %s' %
              (r['tag'], r['res'], r['dex'], r['won'], r['fail'] or '-',
               r['pc'] or '-', r['cls'], r['t'] or '-', r['own'] or '-'))
        tally[r['cls']] = tally.get(r['cls'], 0) + 1
    if tally:
        print('\nx27 类分布:', '  '.join('%s=%d' % kv for kv in sorted(tally.items())))
