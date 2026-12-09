#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
#
# 统一生成综合评分 / 主动测速的 cron 行。
# init.d 的 setup_auto_update_cron 和 LuCI 保存设置都调用这里，避免两套
# cron 格式各写一遍后逐渐漂移。只改 /etc/crontabs/root，不碰生产内核。

CONF=homeproxy
HP=/etc/homeproxy
CRON=/etc/crontabs/root
changed=0

cron_expr() {
	local n="$1"
	case "$n" in ''|*[!0-9]*) return 1 ;; esac
	[ "$n" -eq 0 ] && return 1
	if [ "$n" -le 59 ]; then
		echo "*/$n * * * *"
		return 0
	fi
	if [ $((n % 60)) -ne 0 ] || [ "$n" -gt 1440 ]; then
		return 1
	fi
	local h=$((n / 60))
	if [ "$h" -eq 1 ]; then
		echo "0 * * * *"
	elif [ "$h" -eq 24 ]; then
		echo "0 0 * * *"
	else
		echo "0 */$h * * *"
	fi
}

# 定点 cron：$1="HH:MM"，$2=星期（0-6，空=每天）。
# 用 case 做字符级校验，再 #0 去掉前导零——BusyBox ash 的 $((09)) 会被
# 当成八进制而报错，所以必须先归一化再算。
cron_at() {
	local at="$1" wd="$2" hh mm
	case "$at" in
		[0-9]:[0-9][0-9]|[0-9][0-9]:[0-9][0-9]) ;;
		*) return 1 ;;
	esac
	hh="${at%%:*}"
	mm="${at##*:}"
	hh="${hh#0}"; [ -n "$hh" ] || hh=0
	mm="${mm#0}"; [ -n "$mm" ] || mm=0
	[ "$hh" -ge 0 ] && [ "$hh" -le 23 ] || return 1
	[ "$mm" -ge 0 ] && [ "$mm" -le 59 ] || return 1
	if [ -n "$wd" ]; then
		case "$wd" in [0-6]) ;; *) return 1 ;; esac
		echo "$mm $hh * * $wd"
	else
		echo "$mm $hh * * *"
	fi
	return 0
}

# 速度分调度的可读描述（日志用）。
describe_at() {
	local wd="$1"
	case "$wd" in
		0) echo "每周日" ;; 1) echo "每周一" ;; 2) echo "每周二" ;;
		3) echo "每周三" ;; 4) echo "每周四" ;; 5) echo "每周五" ;;
		6) echo "每周六" ;; *) echo "每天" ;;
	esac
}

has_score_group=0
for sec in $(uci -q show "$CONF" 2>/dev/null | grep '=routing_node$' | cut -d. -f2 | cut -d= -f1); do
	[ "$(uci -q get "$CONF.$sec.node")" = "score" ] || continue
	[ "$(uci -q get "$CONF.$sec.enabled")" = "0" ] && continue
	has_score_group=1
done

# 旧的评分/测速行全部清掉，再按当前 UCI 重建（幂等）。
if grep -Eq "#${CONF}_score|#${CONF}_speed" "$CRON" 2>/dev/null; then
	changed=1
fi
sed -i "/#${CONF}_score/d; /#${CONF}_speed/d" "$CRON" 2>/dev/null

if [ "$has_score_group" != "1" ]; then
	echo "综合评分/主动测速未登记：没有启用中的综合评分策略组。"
	[ "$changed" = "1" ] && /etc/init.d/cron restart >/dev/null 2>&1
	exit 0
fi

# 基础评分是必做项（2026-12-07 用户定稿）：不再支持 0=关闭。
# 老配置里残留的 0（或非法值）一律按默认 30 分钟登记，避免升级后
# 「基础评分再也没跑过」这种静默失效。
score_int="$(uci -q get "$CONF.config.score_update_interval")"
[ -n "$score_int" ] || score_int=30
if [ "$score_int" = "0" ]; then
	echo "基础评分定时为 0（旧配置的「关闭」）：已按默认 30 分钟登记，基础评分是必做项。"
	score_int=30
fi
score_time="$(cron_expr "$score_int")"
if [ -n "$score_time" ]; then
	# 基础评分按「上次完成/启动 + N 分钟」循环，不按整点对齐。
	# cron 每分钟只做一次轻量判断，真正到点才启动 score_nodes.uc；
	# 否则 40/50 分钟会退化成每小时 :00/:40、:00/:50 两次。
	echo "* * * * * sh $HP/scripts/score_periodic.sh >/dev/null 2>&1 #${CONF}_score" >> "$CRON"
	echo "*/3 * * * * ucode -L $HP/scripts -S $HP/scripts/score_nodes.uc --quick >/dev/null 2>&1 #${CONF}_score_quick" >> "$CRON"
	changed=1
	echo "综合评分自动调度已登记：每 $score_int 分钟循环（按上次完成时间计时）；另每 3 分钟 --quick"
else
	echo "综合评分间隔无效（$score_int 分钟）：请用 1-59，或 60/120/240 等 60 的倍数（上限 1440）。"
fi

# 速度分调度：off / interval / daily / weekly。
# 老配置只有 score_speed_enable + score_speed_interval，这里做兼容映射：
#   enable=1 且 interval>0 → interval；enable=1 且 interval=0 → off（仅手动）。
speed_mode="$(uci -q get "$CONF.config.score_speed_schedule")"
speed_int="$(uci -q get "$CONF.config.score_speed_interval")"
speed_at="$(uci -q get "$CONF.config.score_speed_at")"
speed_wd="$(uci -q get "$CONF.config.score_speed_weekday")"
[ -n "$speed_int" ] || speed_int=0

if [ -z "$speed_mode" ]; then
	if [ "$(uci -q get "$CONF.config.score_speed_enable")" = "1" ] && [ "$speed_int" != "0" ]; then
		speed_mode=interval
	else
		speed_mode=off
	fi
fi

speed_time=""
case "$speed_mode" in
	interval)
		speed_time="$(cron_expr "$speed_int")"
		;;
	daily)
		speed_time="$(cron_at "$speed_at" "")"
		;;
	weekly)
		speed_time="$(cron_at "$speed_at" "$speed_wd")"
		;;
	off) ;;
	*)
		echo "速度分调度模式无效（$speed_mode），按关闭处理。"
		speed_mode=off
		;;
esac

if [ "$speed_mode" != "off" ] && [ -n "$speed_time" ]; then
	# 测速结束后立即只用已有基础样本重算速度分/排行（--speed-only），
	# 不等下一轮基础评分；两条命令用 `;` 串联，测速失败也照样重算。
	echo "$speed_time ucode -L $HP/scripts -S $HP/scripts/score_speedtest.uc >/dev/null 2>&1; ucode -L $HP/scripts -S $HP/scripts/score_nodes.uc --speed-only >/dev/null 2>&1 #${CONF}_speed" >> "$CRON"
	changed=1
	case "$speed_mode" in
		interval) echo "速度分自动测速已登记：每 $speed_int 分钟（$speed_time），测速后自动重算综合分" ;;
		daily) echo "速度分自动测速已登记：每天 $speed_at（$speed_time），测速后自动重算综合分" ;;
		weekly) echo "速度分自动测速已登记：$(describe_at "$speed_wd") $speed_at（$speed_time），测速后自动重算综合分" ;;
	esac
else
	case "$speed_mode" in
		off) echo "速度分自动测速未启用（仅手动触发）。" ;;
		interval) echo "速度分间隔无效（$speed_int 分钟），未登记 cron。" ;;
		*) echo "速度分时间点无效（$speed_at / 周 $speed_wd），未登记 cron。" ;;
	esac
fi

[ "$changed" = "1" ] && /etc/init.d/cron restart >/dev/null 2>&1
exit 0
