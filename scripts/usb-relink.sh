#!/bin/sh
# usb-relink.sh - 空闲自动重连 (给车机造一次真正的"拔出->插入")
#
# 为什么需要:
#   车机休眠/停录前会先卸载外挂盘 (exFAT VolumeDirty 清 0), 之后才断外设。
#   此后盒子一直在线, D+ 保持高电平, "插入"这个边沿再也不会出现。
#   车机醒来后看到的是"设备已枚举", 但它自己的挂载状态已清空,
#   没有新的插入事件就不会 mount → 页面永远停在最后一段录像上。
#   现象: 实时预览/最近一小时不更新, 但盒子上 UDC/LUN/镜像/空间全部正常。
#
# 本脚本在"长时间无写入"时主动 UDC unbind -> 保持 DOWN 秒 -> rebind,
# 给车机一次真实的拔出再插入。车机醒着就会立刻重新挂载。
#
# 关键: 断开时长必须 >= 5s。短于 host 的 disconnect 判定窗口, 那只是一次
#       "重新配置", 不产生插入事件 (实测 2s 重绑无效, 默认给 8s)。
#
# 安全:
#   - 只在无写入超过 IDLE 秒时才动作, 正常录制期间绝不打断;
#   - 动作前二次确认, 复查窗口内出现写入就放弃;
#   - 与网页U盘管理 / usb-selfheal.sh 共用 /tmp/tsf-usb.lock;
#   - 失败指数退避 (GAP → GAPMAX), 不会无限折腾。

[ -f /etc/tesla-sentry.conf ] && . /etc/tesla-sentry.conf

: "${TSF_DIR:=/opt/tesla-sentry}"
: "${TSF_IMG:=$TSF_DIR/teslacam.img}"
: "${TSF_MNT:=/tmp/teslamnt}"
: "${TSF_USB_LOCK:=/tmp/tsf-usb.lock}"
: "${TSF_LOG_DIR:=$TSF_DIR}"

IMG="$TSF_IMG"
MNT="$TSF_MNT"
LOCK="$TSF_USB_LOCK"
LOG="$TSF_LOG_DIR/usb-relink.log"

IDLE="${TSF_RELINK_IDLE:-300}"
DOWN="${TSF_RELINK_DOWN:-8}"
GAP="${TSF_RELINK_GAP:-600}"
GAPMAX="${TSF_RELINK_GAPMAX:-3600}"
TICK="${TSF_RELINK_TICK:-30}"
CONFIRM="${TSF_RELINK_CONFIRM:-20}"
MAX="${TSF_RELINK_MAX:-0}"
DRY="${TSF_RELINK_DRY:-0}"
STRATEGY="${TSF_RELINK_STRATEGY:-lun}"

[ "$DOWN" -ge 5 ] 2>/dev/null || DOWN=5

log() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" >> "$LOG"; }

find_gadget() {
    if [ -n "${TSF_GADGET:-}" ] && [ -d "$TSF_GADGET" ]; then echo "$TSF_GADGET"; return 0; fi
    for d in /sys/kernel/config/usb_gadget/*/; do
        [ -d "$d/configs" ] && { echo "${d%/}"; return 0; }
    done
    return 1
}

GADGET=""
LUN=""
UDC_NAME=""

log "启动: idle=${IDLE}s down=${DOWN}s gap=${GAP}s tick=${TICK}s confirm=${CONFIRM}s max=${MAX} strategy=${STRATEGY} dry=${DRY}"

last=0
gap="$GAP"
mark=0
rounds=0

while :; do
    sleep "$TICK"
    rounds=$((rounds + 1))
    if [ "$MAX" -gt 0 ] && [ "$rounds" -gt "$MAX" ]; then
        log "达到轮次上限 MAX=$MAX, 退出"
        break
    fi

    if [ -z "$GADGET" ] || [ ! -d "$GADGET/configs" ]; then
        GADGET=$(find_gadget) || continue
        LUN="$GADGET/functions/mass_storage.0/lun.0/file"
        log "已就绪: gadget=${GADGET##*/} udc=${UDC_NAME:-?}"
    fi
    if [ -z "$UDC_NAME" ]; then
        UDC_NAME=$(ls /sys/class/udc/ 2>/dev/null | head -1)
        [ -n "$UDC_NAME" ] || continue
    fi

    [ -f "$IMG" ] || continue
    mt=$(date -r "$IMG" +%s 2>/dev/null) || continue
    now=$(date +%s)

    if [ "$mark" -gt 0 ] && [ "$mt" -gt "$mark" ]; then
        log "已恢复: 出现新写入 (静默 $((now - mt))s), 退避复位为 ${GAP}s"
        mark=0
        gap="$GAP"
    fi

    idle=$((now - mt))
    [ "$idle" -lt "$IDLE" ] && continue
    if [ "$last" -gt 0 ] && [ $((now - last)) -lt "$gap" ]; then
        continue
    fi

    grep -q " $MNT " /proc/mounts && continue
    [ -z "$(cat "$LUN" 2>/dev/null)" ] && continue

    [ "$CONFIRM" -gt 0 ] && sleep "$CONFIRM"
    mt2=$(date -r "$IMG" +%s 2>/dev/null) || continue
    if [ "$mt2" != "$mt" ]; then
        log "跳过: 复查窗口内出现写入"
        continue
    fi

    if [ "$DRY" = "1" ]; then
        log "DRY: 无写入已 ${idle}s, 本应 unbind ${DOWN}s 后 rebind (gap=${gap}s)"
        last=$now
        gap=$((gap * 2))
        [ "$gap" -gt "$GAPMAX" ] && gap="$GAPMAX"
        continue
    fi

    exec 9>"$LOCK" 2>/dev/null || continue
    if ! flock -n 9; then
        exec 9>&-
        continue
    fi

    if [ "$STRATEGY" = "udc" ]; then
        log "重连(udc): 静默 ${idle}s, unbind 并保持 ${DOWN}s"
        echo "" > "$GADGET/UDC" 2>/dev/null
        sleep "$DOWN"
        if [ -n "$(cat "$GADGET/UDC" 2>/dev/null)" ]; then
            log "重连(udc): unbind 未生效, 跳过本轮"
            exec 9>&-
            continue
        fi
        ok=0
        for i in 1 2 3; do
            echo "$UDC_NAME" > "$GADGET/UDC" 2>/dev/null
            sleep 3
            if [ -n "$(cat "$GADGET/UDC" 2>/dev/null)" ]; then ok=1; break; fi
            log "重连(udc): rebind 第 ${i} 次未成功, 重试"
        done
    else
        log "重连(lun): 静默 ${idle}s, 介质退出并保持 ${DOWN}s"
        echo 1 > "$GADGET/functions/mass_storage.0/lun.0/forced_eject" 2>/dev/null \
            || echo "" > "$LUN" 2>/dev/null
        sleep "$DOWN"
        ok=1
    fi

    if [ "$ok" = "1" ]; then
        [ -z "$(cat "$LUN" 2>/dev/null)" ] && echo "$IMG" > "$LUN" 2>/dev/null
        sleep 3
        st=$(cat "/sys/class/udc/$UDC_NAME/state" 2>/dev/null)
        log "重连完成: strategy=${STRATEGY} state=${st:-?} lun=$(cat "$LUN" 2>/dev/null)"
        mark=$mt
        last=$(date +%s)
        gap=$((gap * 2))
        [ "$gap" -gt "$GAPMAX" ] && gap="$GAPMAX"
    else
        log "重连失败: rebind 三次都没成功, 下一轮 gap=${GAPMAX}s"
        last=$(date +%s)
        gap="$GAPMAX"
    fi
    exec 9>&-
done
