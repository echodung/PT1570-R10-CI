#!/bin/sh
# pamsguard.sh — WAN 自愈阶梯 (PT1570-R10)
# 打包版(12-30 拍板): 随 CI 仓库 package/pt1570-pamsguard 烘入固件,
#   本体 /usr/libexec/pamsguard.sh(squashfs 只读);旋钮/marker 仍在
#   /root/pamsguard/(overlay,sysupgrade 保留配置幸存)。
# canonical copy: PAMS-Infra deploy/pamsguard.sh(199.1 手工部署版同源)
# 依据 2026-12-29 8h24m 楔死案(memory: router-freeze-20261229)定案:
#   内核全程存活(绿 PON 闪=定时器活),楔死=PON 注册后 OAM/业务层,断电=唯一已证解法。
#   内核活 ⇒ 本脚本(纯用户态)在楔死期间必能跑 ⇒ 自愈可行。
# 阶梯: 探针(默认路由设备 ping 3 个公共 IP,任一通=健康)
#   连续 TRIGGER 轮全败 → STEP1 ifdown/ifup wan(重启 PPPoE)
#   仍败 → STEP2 epon_deregister(强制 EPON MPCP 注销+重注册+OAM 重握手)
#   仍败 → STEP3 reboot(1 小时上限,持久 marker)
# STEP2 API(源自 rtl9617c-pon mpc.c,实测 20:22 验证通过):
#   epon_deregister 是 9 字节二进制写: [channel u8][epoch u64 大端]
#   epoch 从 mpcp 属性 epochs= 字段读(channel0=第一个),须与驱动现值一致否则 -ESTALE;
#   echo 数字必 EINVAL(count!=9)。成功=OFFLINE 位→100ms 掉线→500ms 后 mpcp_work 重注册。
# onu_mac 刻意不自动化:改 MAC 动 ONU 身份,有 ISP 绑定风险,仅手动(见 memory)。
# 日志: transition-only 写 /root/pamsguard/events.log(持久,256KB 自截)+ logger -t pamsguard
#       (#1 远程 syslog 上线后,事件同步远送 199.2)。
# 测试旋钮:
#   /root/pamsguard/conf   覆盖下方默认(start 时 source 一次)
#   /root/pamsguard/simfail 内容=强制判败的轮数,每轮自减,归零自删(用于演练)
#   /root/pamsguard/DRYRUN 只记不执行(ladder 影子验证)
#   /root/pamsguard/DISABLED 只探不动(急停)
# 状态: /tmp/pamsguard.status 每轮刷新(tmpfs,无 NAND 磨损)

DIR=/root/pamsguard
LOG=$DIR/events.log
SIMF=$DIR/simfail
STATUS=/tmp/pamsguard.status
PIDF=/var/run/pamsguard.pid

# ---- 默认参数(生产) ----
INTERVAL=15          # 探针间隔(失败时每轮另加最多 ~6s ping 超时)
TRIGGER=8            # 连续全败轮数 → 触发动作(8*15s≈2min)
EXTRA1=6             # STEP1 后额外宽限轮数(下一步=TRIGGER+6≈3.5min 后)
EXTRA2=8             # STEP2 后额外宽限轮数(epon 重注册+重拨需更久,≈4.5min)
MAX_STEP=3
REBOOT_COOLDOWN=3600 # reboot 间隔下限(防风暴)
LADDER_COOLDOWN=1800 # 阶梯耗尽后静默期
IFACE=wan            # netifd 接口名(/etc/config/network)
P1=223.5.5.5
P2=119.29.29.29
P3=114.114.114.114

[ -f "$DIR/conf" ] && . "$DIR/conf"

EPON=$(ls /sys/bus/platform/devices/*/epon_deregister 2>/dev/null | head -n1)

# ---- 单实例 ----
if [ -s "$PIDF" ]; then
    OPID=$(cat "$PIDF" 2>/dev/null)
    if [ -n "$OPID" ] && kill -0 "$OPID" 2>/dev/null; then
        logger -t pamsguard "instance already running (pid $OPID), exit"
        exit 0
    fi
fi
echo $$ > "$PIDF"

now() { date '+%Y-%m-%d %H:%M:%S'; }

log() {
    echo "$(now) $*" >> "$LOG"
    logger -t pamsguard "$*"
    local sz
    sz=$(wc -c < "$LOG" 2>/dev/null)
    if [ -n "$sz" ] && [ "$sz" -gt 262144 ]; then
        tail -c 131072 "$LOG" > "$LOG.tmp" && mv "$LOG.tmp" "$LOG"
    fi
}

set_status() { echo "$(now)|$*" > "$STATUS" 2>/dev/null; }

wan_dev() { ip -4 route show default 2>/dev/null | awk '{print $5; exit}'; }

# STEP2 弹药: epon_deregister 是 9 字节二进制 API [channel u8][epoch u64 大端],
# epoch 取自 mpcp 属性 epochs= 第一个字段(channel0),须与驱动现值一致否则 -ESTALE;
# 写后驱动注销 LLID 并 +500ms 自动重注册(MPCP+OAM subscriber_auth 全跑一遍)。
# 重试 3 次: 注册事件会让 epoch 跳变(实测 2→4),读-写间有竞态属预期。
step2_dereg() {
    local PD ep hex rc try
    PD=${EPON%/*}
    for try in 1 2 3; do
        ep=$(cat "$PD/mpcp" 2>/dev/null | tr ' ' '\n' | sed -n 's/^epochs=//p' | cut -d, -f1)
        case "$ep" in ''|*[!0-9a-f]*) return 1 ;; esac
        hex=$(printf '%s' "$ep" | sed 's/../\\x&/g')
        printf "\x00$hex" > /tmp/.pamsguard.dereg 2>/dev/null || return 1
        if [ "$(wc -c < /tmp/.pamsguard.dereg)" -ne 9 ]; then
            rm -f /tmp/.pamsguard.dereg
            return 1
        fi
        cat /tmp/.pamsguard.dereg > "$EPON" 2>>"$LOG"
        rc=$?
        rm -f /tmp/.pamsguard.dereg
        if [ "$rc" -eq 0 ]; then
            log "epon_deregister ok (try=$try epoch=$ep)"
            return 0
        fi
        log "epon_deregister try=$try failed rc=$rc (epoch=$ep), retrying"
        sleep 1
    done
    return 1
}

probe_once() {
    OK=0
    SIMN=0
    if [ -f "$SIMF" ]; then
        SIMN=$(cat "$SIMF" 2>/dev/null)
        case "$SIMN" in ''|*[!0-9]*) SIMN=0;; esac
        rm -f "$SIMF"
        if [ "$SIMN" -gt 0 ]; then
            echo $((SIMN-1)) > "$SIMF"
            return
        fi
    fi
    local DEV d
    DEV=$(wan_dev)
    [ -z "$DEV" ] && return
    for d in "$P1" "$P2" "$P3"; do
        if ping -c1 -W2 -I "$DEV" "$d" >/dev/null 2>&1; then OK=1; return; fi
    done
}

log "=== pamsguard start pid=$$ iv=${INTERVAL}s trig=${TRIGGER} extra1=${EXTRA1} extra2=${EXTRA2} max_step=${MAX_STEP} iface=${IFACE} epon=${EPON:-NONE} dryrun=$([ -f $DIR/DRYRUN ] && echo 1 || echo 0)"
[ -f "$DIR/DISABLED" ] && log "DISABLED flag present → probe-only mode"

NOWS=$(date +%s)
LASTRB=$(cat "$DIR/last_reboot" 2>/dev/null)
case "$LASTRB" in ''|*[!0-9]*) LASTRB=0;; esac
QUIET_UNTIL=0
if [ "$LASTRB" -gt 0 ] && [ $((NOWS-LASTRB)) -lt $REBOOT_COOLDOWN ]; then
    QUIET_UNTIL=$((LASTRB+REBOOT_COOLDOWN))
    log "recent reboot $(((NOWS-LASTRB)/60))min ago → quiet (no actions) for $((( REBOOT_COOLDOWN-(NOWS-LASTRB))/60))min"
fi

FAIL=0
STEP=0
while :; do
    probe_once
    NOWS=$(date +%s)
    if [ "$OK" -eq 1 ]; then
        if [ "$STEP" -gt 0 ]; then
            log "WAN RECOVERED → healed by STEP$STEP (streak=$FAIL)"
        elif [ "$FAIL" -gt 0 ]; then
            log "WAN RECOVERED (self-healed, streak was $FAIL)"
        fi
        FAIL=0
        STEP=0
        set_status "healthy"
    else
        FAIL=$((FAIL+1))
        set_status "FAIL streak=$FAIL step=$STEP sim=$SIMN"
        if [ ! -f "$DIR/DISABLED" ] && [ "$FAIL" -ge "$TRIGGER" ] && [ "$NOWS" -ge "$QUIET_UNTIL" ]; then
            STEP=$((STEP+1))
            if [ "$STEP" -gt "$MAX_STEP" ]; then
                log "ladder exhausted (step>$MAX_STEP) → cooldown ${LADDER_COOLDOWN}s"
                sleep "$LADDER_COOLDOWN"
                FAIL=0
                STEP=0
                continue
            fi
            if [ "$STEP" -eq 1 ]; then
                log "STEP1: restart PPPoE (ifdown/ifup $IFACE) after $FAIL failing cycles"
                if [ -f "$DIR/DRYRUN" ]; then
                    log "[dryrun] would: ifdown $IFACE; sleep 2; ifup $IFACE"
                else
                    ifdown "$IFACE" 2>>"$LOG"
                    log "ifdown rc=$?"
                    sleep 2
                    ifup "$IFACE" 2>>"$LOG"
                    log "ifup rc=$?"
                fi
                FAIL=$((0-EXTRA1))
            elif [ "$STEP" -eq 2 ]; then
                if [ -z "$EPON" ] || [ ! -w "$EPON" ]; then
                    log "STEP2: epon_deregister UNAVAILABLE ($EPON) → escalate next loop"
                    FAIL=$TRIGGER
                else
                    log "STEP2: epon_deregister forced re-handshake (9B epoch API)"
                    if [ -f "$DIR/DRYRUN" ]; then
                        log "[dryrun] would: write 9-byte epoch payload to $EPON"
                    elif step2_dereg; then
                        FAIL=$((0-EXTRA2))
                    else
                        log "epon_deregister FAILED after retries → escalate next loop"
                        FAIL=$TRIGGER
                    fi
                fi
            elif [ "$STEP" -eq 3 ]; then
                LASTRB=$(cat "$DIR/last_reboot" 2>/dev/null)
                case "$LASTRB" in ''|*[!0-9]*) LASTRB=0;; esac
                if [ -f "$DIR/DRYRUN" ]; then
                    log "[dryrun] would: REBOOT (last_reboot marker=$LASTRB, cap=${REBOOT_COOLDOWN}s)"
                    FAIL=$((0-EXTRA2))
                elif [ $((NOWS-LASTRB)) -lt "$REBOOT_COOLDOWN" ]; then
                    log "STEP3 reboot SUPPRESSED (last reboot $(((NOWS-LASTRB)/60))min ago < cap) → ladder cooldown"
                    sleep "$LADDER_COOLDOWN"
                    FAIL=0
                    STEP=0
                else
                    echo "$NOWS" > "$DIR/last_reboot"
                    log "STEP3: REBOOT NOW (WAN dead through PPPoE+epon ladder)"
                    sync
                    sleep 2
                    rm -f "$PIDF"
                    reboot
                    sleep 120
                    exit 0
                fi
            fi
        fi
    fi
    sleep "$INTERVAL"
done
