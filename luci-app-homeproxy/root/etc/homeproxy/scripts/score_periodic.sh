#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
#
# 基础评分的「循环间隔」调度器。
# cron 每分钟调用一次；只有距上次基础评分完成（或上次启动）达到
# score_update_interval 分钟，才真正启动 score_nodes.uc。
# 这样 40/50 分钟等不能整除 60 的间隔不会退化成整点对齐。

CONF=homeproxy
HP=/etc/homeproxy
RUN=/var/run/homeproxy
STATE=$HP/score_state.json
STAMP=$RUN/score_periodic.stamp
LOCK=$RUN/score_periodic.lock
LOG=$RUN/homeproxy.log
CHECK=0
[ "$1" = "--check" ] && CHECK=1

mkdir -p "$RUN" 2>/dev/null

int="$(uci -q get "$CONF.config.score_update_interval")"
case "$int" in ''|*[!0-9]*) int=30 ;; esac
[ "$int" -ge 1 ] 2>/dev/null || int=30
[ "$int" -le 1440 ] 2>/dev/null || int=30

now="$(date +%s)"
last=0
if [ -r "$STATE" ]; then
	finished="$(jsonfilter -i "$STATE" -e '@.finished' 2>/dev/null)"
	case "$finished" in ''|*[!0-9]*) finished=0 ;; esac
	last="$finished"
fi
if [ -r "$STAMP" ]; then
	started="$(cat "$STAMP" 2>/dev/null)"
	case "$started" in ''|*[!0-9]*) started=0 ;; esac
	[ "$started" -gt "$last" ] && last="$started"
fi
# 时钟回拨：未来时间按 0 处理，避免长期不跑。
[ "$last" -gt $((now + 300)) ] && last=0
due=0
if [ "$last" -le 0 ] || [ $((now - last)) -ge $((int * 60)) ]; then
	due=1
fi

if [ "$CHECK" = "1" ]; then
	echo "interval=$int last=$last now=$now due=$due lock=$([ -d "$LOCK" ] && echo 1 || echo 0)"
	exit 0
fi

[ "$due" = "1" ] || exit 0

# 若评分/测速锁仍新鲜，下一分钟再试，不写 stamp；
# 否则一次与 quick/测速的冲突会让本轮白等一个完整间隔。
for _lock in "$RUN/score_nodes.lock" "$RUN/score_speedtest.lock"; do
	[ -d "$_lock" ] || continue
	_st="$(stat -c %Y "$_lock" 2>/dev/null)"
	case "$_st" in ''|*[!0-9]*) _st=0 ;; esac
	[ $((now - _st)) -lt 600 ] && exit 0
done

# 同一时间只允许一个周期调度器；异常退出留下的锁最多保留 10 分钟。
if ! mkdir "$LOCK" 2>/dev/null; then
	st="$(stat -c %Y "$LOCK" 2>/dev/null)"
	case "$st" in ''|*[!0-9]*) st=0 ;; esac
	if [ $((now - st)) -lt 600 ]; then
		exit 0
	fi
	rm -rf "$LOCK"
	mkdir "$LOCK" 2>/dev/null || exit 0
fi

date +%s > "$STAMP" 2>/dev/null
echo "$(date '+%Y-%m-%dT%H:%M:%S') [SCORE] [periodic] 基础评分循环间隔到（${int} 分钟），启动全量评分" >> "$LOG" 2>/dev/null

ucode -L "$HP/scripts" -S "$HP/scripts/score_nodes.uc" >/dev/null 2>&1
rmdir "$LOCK" 2>/dev/null
exit 0
