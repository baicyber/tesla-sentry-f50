#!/bin/sh
# Tesla Sentry F50 - 一键安装脚本
# 用法: sudo ./install.sh [选项]
#   --size GB        虚拟U盘容量, 默认 64
#   --port PORT      网页端口, 默认 8080
#   --archive DIR    归档区路径, 默认 /archive
#   --dir DIR        安装目录, 默认 /opt/tesla-sentry
#   -h, --help       显示帮助
set -e

SIZE_GB=64
PORT=8080
ARCHIVE=/archive
TSF_DIR=/opt/tesla-sentry

while [ $# -gt 0 ]; do
    case "$1" in
        --size)    SIZE_GB="$2"; shift 2 ;;
        --port)    PORT="$2"; shift 2 ;;
        --archive) ARCHIVE="$2"; shift 2 ;;
        --dir)     TSF_DIR="$2"; shift 2 ;;
        -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
        *) echo "未知参数: $1 (用 --help 查看)"; exit 1 ;;
    esac
done

IMG="$TSF_DIR/teslacam.img"
CONF=/etc/tesla-sentry.conf

say() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; exit 1; }

# ---------------- 0. 权限与环境 ----------------
[ "$(id -u)" = "0" ] || die "请用 root 运行 (sudo ./install.sh)"
SRC_DIR=$(cd "$(dirname "$0")" && pwd)
[ -f "$SRC_DIR/sentry-viewer.py" ] || die "找不到 sentry-viewer.py, 请在项目根目录运行"

PYTHON=$(command -v python3 || true)
[ -n "$PYTHON" ] || die "需要 python3 (OpenWrt: opkg install python3-light)"

say "检查 USB Gadget 支持..."
GADGET=""
for d in /sys/kernel/config/usb_gadget/*/; do
    [ -d "$d/configs" ] && { GADGET="${d%/}"; break; }
done
[ -n "$GADGET" ] || die "未发现 USB gadget (configfs 未挂载或设备不支持 Device 模式)"
[ -n "$(ls /sys/class/udc/ 2>/dev/null | head -1)" ] || die "未发现 UDC 控制器"

if ! grep -qw exfat /proc/filesystems 2>/dev/null; then
    modprobe exfat 2>/dev/null || true
    grep -qw exfat /proc/filesystems 2>/dev/null || die "内核不支持 exFAT (需要 CONFIG_EXFAT_FS)"
fi

if [ -r /proc/config.gz ]; then
    zcat /proc/config.gz 2>/dev/null | grep -q "CONFIG_USB_F_MASS_STORAGE=y" \
        || echo "  [警告] 内核配置未见 CONFIG_USB_F_MASS_STORAGE, 仍会尝试 (见 README 硬件要求)"
fi

FREE_MB=$(df -Pm "$(dirname "$TSF_DIR")" 2>/dev/null | awk 'NR==2{print $4}')
[ -z "$FREE_MB" ] && FREE_MB="?"
say "存储空闲: ${FREE_MB}MB, 计划镜像 ${SIZE_GB}G (稀疏文件, 按实际写入占用)"

# 容量余量: 镜像是稀疏文件, 预置文件系统后初始只占几十 KB; 但车机持续录像会
# 逐步把它写满, 镜像 + 归档 + 系统必须留出余量, 否则磁盘写满后块设备返回
# I/O 错误, 车机会把 U 盘判为「读不出/需要格式化」。
# 经验值: 64G 镜像在哨兵 4 路约 8.4G/小时下可滚动录制 7 小时以上, 足够日常使用。
if [ "$FREE_MB" != "?" ]; then
    NEED_MB=$((SIZE_GB * 1024 + 20480))    # 镜像满容量 + 至少 20G 归档/系统余量
    if [ "$FREE_MB" -lt "$NEED_MB" ]; then
        echo "  [警告] 空闲 ${FREE_MB}MB 可能放不下 ${SIZE_GB}G 镜像+归档余量(约 ${NEED_MB}MB)"
        echo "         车机录像会逐步写满镜像; 空间紧张请降低容量, 例如:"
        echo "           sudo ./install.sh --size 32"
    fi
fi

# 缓存目录 (缩略图/遥测/合成临时文件): F50 沿用 /opt/mu300, 其它设备放安装目录下
if [ -d /opt/mu300 ]; then CACHE_DIR=/opt/mu300; else CACHE_DIR="$TSF_DIR/cache"; fi
mkdir -p "$CACHE_DIR/thumbs" "$CACHE_DIR/tel-cache" 2>/dev/null || true

# ffmpeg 探测: 缩略图与部分导出功能依赖, 缺了只是没有缩略图
FFMPEG="$(command -v ffmpeg 2>/dev/null || echo /opt/mu300/ffmpeg/ffmpeg)"
FFPROBE="$(command -v ffprobe 2>/dev/null || echo /opt/mu300/ffmpeg/ffprobe)"
if [ -x "$FFMPEG" ]; then say "ffmpeg: $FFMPEG"
else echo "  [提示] 未找到 ffmpeg, 列表缩略图会缺失 (装一个即可: opkg/apt install ffmpeg)"; fi

# ---------------- 1. 目录与文件 ----------------
say "安装到 $TSF_DIR ..."
mkdir -p "$TSF_DIR"
cp "$SRC_DIR/sentry-viewer.py"      "$TSF_DIR/sentry-viewer.py"
cp "$SRC_DIR/tesla-live-sync.py"    "$TSF_DIR/tesla-live-sync.py"
cp "$SRC_DIR/storage_allocation.py" "$TSF_DIR/storage_allocation.py"
cp "$SRC_DIR/storage_resize.py"     "$TSF_DIR/storage_resize.py"
cp "$SRC_DIR/scripts/tesla-gadget.sh" "$TSF_DIR/tesla-gadget.sh"
cp "$SRC_DIR/scripts/tesla-usb-start.sh" "$TSF_DIR/tesla-usb-start.sh"
cp "$SRC_DIR/scripts/tesla-sync.sh"   "$TSF_DIR/tesla-sync.sh"
cp "$SRC_DIR/scripts/usb-selfheal.sh" "$TSF_DIR/usb-selfheal.sh"
cp "$SRC_DIR/scripts/usb-relink.sh"  "$TSF_DIR/usb-relink.sh"
cp "$SRC_DIR/scripts/tesla-img.sh"    "$TSF_DIR/tesla-img.sh"
cp "$SRC_DIR/scripts/tsf-check.sh"    "$TSF_DIR/tsf-check.sh"
cp "$SRC_DIR/scripts/tsf-storage.sh"  "$TSF_DIR/tsf-storage.sh"
cp "$SRC_DIR/scripts/tsf-maintenance.sh" "$TSF_DIR/tsf-maintenance.sh"
cp "$SRC_DIR/scripts/mkexfat.py"     "$TSF_DIR/mkexfat.py"
chmod +x "$TSF_DIR"/*.sh "$TSF_DIR"/*.py

mkdir -p "$ARCHIVE"/SentryClips "$ARCHIVE"/SavedClips "$ARCHIVE"/RecentClips \
         "$ARCHIVE"/.skins "$ARCHIVE"/boombox-queue "$ARCHIVE"/boombox-done "$ARCHIVE"/files

# ---------------- 2. 镜像 ----------------
# 已经在跑的设备: 复用当前正在导出的镜像, 避免重装后车机看到一块空盘
CUR_EXPORT=""
for f in "$GADGET"/functions/mass_storage*/lun.0/file; do
    [ -f "$f" ] || continue
    CUR_EXPORT=$(cat "$f" 2>/dev/null)
    [ -n "$CUR_EXPORT" ] && break
done
if [ -n "$CUR_EXPORT" ] && [ -f "$CUR_EXPORT" ]; then
    IMG="$CUR_EXPORT"
    say "检测到已在导出的镜像, 沿用它: $IMG"
fi

# 新部署: 直接生成完整的 exFAT 文件系统 + TeslaCam 目录, 车机插上就能
# 识别容量并开始录制, 不再弹「格式化 USB 设备」。
# 旧版只建了全零空盘, 这里检测到没有 exFAT 签名也会补写一次 (安全: 镜像里
# 已有任何数据时 mkexfat.py 会拒绝覆盖)。
if [ -f "$IMG" ]; then
    MAGIC=$(dd if="$IMG" bs=1 skip=3 count=5 2>/dev/null)
    if [ "$MAGIC" = "EXFAT" ]; then
        say "镜像已存在且有 exFAT, 跳过: $IMG"
    else
        say "镜像没有文件系统 (旧版空盘), 补写 exFAT + TeslaCam: $IMG"
        "$PYTHON" "$SRC_DIR/scripts/mkexfat.py" "$IMG" "$SIZE_GB"
        sync
    fi
else
    say "创建 ${SIZE_GB}G 稀疏镜像并预置 exFAT + TeslaCam 目录 ..."
    "$PYTHON" "$SRC_DIR/scripts/mkexfat.py" "$IMG" "$SIZE_GB"
    sync
fi
ls -lh "$IMG"

# ---------------- 3. 配置 ----------------
say "写入配置 $CONF ..."
cat > "$CONF" <<EOF
# Tesla Sentry F50 配置 (由 install.sh 生成)
TSF_DIR=$TSF_DIR
TSF_IMG=$IMG
TSF_ARCHIVE=$ARCHIVE
TSF_MNT=/tmp/teslamnt
TSF_LOOP=/dev/loop3
TSF_PORT=$PORT
TSF_IDLE=600
TSF_USB_TIMEOUT=300
TSF_LOSETUP=
TSF_GADGET=$GADGET
TSF_CACHE=$CACHE_DIR
TSF_FFMPEG=$FFMPEG
TSF_FFPROBE=$FFPROBE
TSF_USB_LOCK=/tmp/tsf-usb.lock

# ---- 归档清理 / 在线同步参数 (改完重启服务生效; 0 = 关闭对应策略) ----
# 这些参数以前没写进 conf, OpenWrt 启动脚本又只导出固定变量,
# 导致在 F50 上照 README 改清理窗口/保留天数完全不生效。
TSF_RECENT_ROLL_MIN=60
TSF_RECENT_KEEP_MIN=60
TSF_BOX_KEEP_DAYS=14
TSF_BOX_MAX_GB=12
TSF_FREE_MIN_MB=4096
TSF_FREE_TARGET_MB=10240
TSF_LIVE_INTERVAL=15
EOF

# ---------------- 3.5 访问认证 ----------------
AUTH_CONF="$TSF_DIR/auth.conf"
if [ -f "$AUTH_CONF" ]; then
    say "认证配置已存在, 保持不动: $AUTH_CONF"
else
    AUTH_PASS=$(head -c 96 /dev/urandom | tr -dc 'a-z2-9' | head -c 10)
    cat > "$AUTH_CONF" <<EOF
# 网页登录凭据 (改完执行 /etc/init.d/tesla-viewer restart 生效)
# 删掉本文件 = 关闭认证, 只有内网使用时才建议这么干
user=admin
pass=$AUTH_PASS
ttl=2592000
EOF
    chmod 600 "$AUTH_CONF"
    say "已生成网页登录账号 -> admin / $AUTH_PASS   (已写入 $AUTH_CONF, 请记好)"
fi

# ---------------- 4. 服务 ----------------
if [ -f /etc/rc.common ]; then
    say "安装 OpenWrt procd 服务 ..."
    cat > /etc/init.d/tesla-gadget <<'EOF'
#!/bin/sh /etc/rc.common
START=99
USE_PROCD=1
start_service() {
    set -a; [ -f /etc/tesla-sentry.conf ] && . /etc/tesla-sentry.conf; set +a
    if [ -f /etc/mu300/usb-storage-boot ] && [ -x "$TSF_DIR/tesla-usb-start.sh" ]; then
        setsid /bin/sh "$TSF_DIR/tesla-usb-start.sh" </dev/null >/dev/null 2>&1 &
    else
        setsid /bin/sh "$TSF_DIR/tesla-gadget.sh" on </dev/null >/dev/null 2>&1 &
    fi
}
stop_service() {
    set -a; [ -f /etc/tesla-sentry.conf ] && . /etc/tesla-sentry.conf; set +a
    setsid /bin/sh "$TSF_DIR/tesla-gadget.sh" off </dev/null >/dev/null 2>&1 &
}
EOF
    cat > /etc/init.d/tesla-viewer <<EOF
#!/bin/sh /etc/rc.common
START=99
USE_PROCD=1
start_service() {
    # set -a 兼容会继承 shell 环境的 init; procd 不继承 export,
    # 程序启动时会自己读 conf 补齐, 因此自定义清理/同步参数在 F50 上也能生效。
    set -a; [ -f $CONF ] && . $CONF; set +a
    procd_open_instance
    procd_set_param command $PYTHON "\$TSF_DIR/sentry-viewer.py"
    procd_set_param respawn 3600 5 0
    procd_set_param stdout 1
    procd_set_param stderr 1
    procd_close_instance
}
EOF
    # 旧版服务名统一成 tesla-viewer, 避免两个 procd 实例抢 8080
    if [ -f /etc/init.d/sentry-viewer ]; then
        /etc/init.d/sentry-viewer disable 2>/dev/null || true
        rm -f /etc/init.d/sentry-viewer
    fi
    cat > /etc/init.d/tesla-relink <<'EOF'
#!/bin/sh /etc/rc.common
# 空闲自动重连: 车机丢失"插入事件"后主动造一次介质变更/重新枚举, 让它重新挂载 U 盘
START=98
STOP=10
USE_PROCD=1
start_service() {
    set -a; [ -f /etc/tesla-sentry.conf ] && . /etc/tesla-sentry.conf; set +a
    TSF_DIR="${TSF_DIR:-/opt/tesla-sentry}"
    [ -x "$TSF_DIR/usb-relink.sh" ] || return 0
    procd_open_instance
    procd_set_param command /bin/sh "$TSF_DIR/usb-relink.sh"
    procd_set_param respawn 3600 5 0
    procd_set_param stdout 1
    procd_set_param stderr 1
    procd_close_instance
}
stop_service() { :; }
EOF
    chmod +x /etc/init.d/tesla-gadget /etc/init.d/tesla-viewer /etc/init.d/tesla-relink
    /etc/init.d/tesla-gadget enable
    /etc/init.d/tesla-viewer enable
    /etc/init.d/tesla-relink enable

    # 车机在线只读同步 (不挂载镜像, 车机无感, 新片段秒级进网页)
    cat > /etc/init.d/tesla-live <<EOF
#!/bin/sh /etc/rc.common
START=99
USE_PROCD=1
start_service() {
    set -a; [ -f $CONF ] && . $CONF; set +a
    procd_open_instance
    procd_set_param command $PYTHON "\$TSF_DIR/tesla-live-sync.py"
    procd_set_param respawn 3600 5 0
    procd_set_param stdout 1
    procd_set_param stderr 1
    procd_close_instance
}
EOF
    chmod +x /etc/init.d/tesla-live
    /etc/init.d/tesla-live enable

    # 归档定时任务 + U盘自愈(主机 eject 后自动重新导出)
    mkdir -p /etc/crontabs
    touch /etc/crontabs/root
    sed -i '/tesla-sync.sh/d;/usb-selfheal.sh/d' /etc/crontabs/root 2>/dev/null || true
    echo "*/10 * * * * /bin/sh $TSF_DIR/tesla-sync.sh >/dev/null 2>&1" >> /etc/crontabs/root
    echo "*/2 * * * * /bin/sh $TSF_DIR/usb-selfheal.sh >/dev/null 2>&1" >> /etc/crontabs/root
    /etc/init.d/cron enable 2>/dev/null || true
    /etc/init.d/cron restart 2>/dev/null || true

elif [ -d /etc/systemd/system ]; then
    say "安装 systemd 服务 ..."
    cat > /etc/systemd/system/tesla-gadget.service <<EOF
[Unit]
Description=Tesla Sentry virtual USB drive
After=local-fs.target
[Service]
Type=oneshot
RemainAfterExit=yes
EnvironmentFile=-$CONF
ExecStart=/bin/sh $TSF_DIR/tesla-gadget.sh on
ExecStop=/bin/sh $TSF_DIR/tesla-gadget.sh off
[Install]
WantedBy=multi-user.target
EOF
    cat > /etc/systemd/system/sentry-viewer.service <<EOF
[Unit]
Description=Tesla Sentry web viewer
After=network.target tesla-gadget.service
[Service]
Type=simple
EnvironmentFile=-$CONF
ExecStart=$PYTHON $TSF_DIR/sentry-viewer.py
Restart=always
RestartSec=5
[Install]
WantedBy=multi-user.target
EOF
    cat > /etc/systemd/system/tesla-live.service <<EOF
[Unit]
Description=Tesla Sentry live read-only sync (no mount)
After=tesla-gadget.service
[Service]
Type=simple
EnvironmentFile=-$CONF
ExecStart=$PYTHON $TSF_DIR/tesla-live-sync.py
Restart=always
RestartSec=5
[Install]
WantedBy=multi-user.target
EOF
    mkdir -p /etc/cron.d
    cat > /etc/cron.d/tesla-sentry <<EOF
*/10 * * * * root /bin/sh $TSF_DIR/tesla-sync.sh >/dev/null 2>&1
*/2 * * * * root /bin/sh $TSF_DIR/usb-selfheal.sh >/dev/null 2>&1
EOF
    systemctl daemon-reload
    systemctl enable tesla-gadget.service sentry-viewer.service tesla-live.service >/dev/null 2>&1
else
    # 通用分支: OpenRC / BusyBox init / runit / s6 等, 用 rc.local 拉起 + crontab 定时
    say "未识别的 init 系统, 安装为通用启动脚本 (rc.local + crontab) ..."
    cat > "$TSF_DIR/tsf-start.sh" <<EOF
#!/bin/sh
# 通用启动入口 (rc.local / 手动 / supervisor 均可调用)
set -a; [ -f $CONF ] && . $CONF; set +a
sh "\$TSF_DIR/tesla-gadget.sh" on >/dev/null 2>&1
pgrep -f tesla-live-sync.py >/dev/null 2>&1 || setsid $PYTHON "\$TSF_DIR/tesla-live-sync.py" </dev/null >>"\$TSF_DIR/tesla-live.log" 2>&1 &
sleep 1
pgrep -f sentry-viewer.py >/dev/null 2>&1 || setsid $PYTHON "\$TSF_DIR/sentry-viewer.py" </dev/null >>"\$TSF_DIR/sentry-viewer.log" 2>&1 &
EOF
    chmod +x "$TSF_DIR/tsf-start.sh"

    # rc.local
    if [ -f /etc/rc.local ]; then
        grep -q 'tsf-start.sh' /etc/rc.local || \
            sed -i "/^exit 0/i $TSF_DIR/tsf-start.sh" /etc/rc.local
    else
        cat > /etc/rc.local <<EOF
#!/bin/sh -e
$TSF_DIR/tsf-start.sh
exit 0
EOF
        chmod +x /etc/rc.local
    fi

    # 定时任务: BusyBox crontab (/etc/crontabs/root) 优先, 否则系统 /etc/crontab
    if [ -d /etc/crontabs ]; then
        CRONF=/etc/crontabs/root
        touch "$CRONF"
        sed -i '/tesla-sync.sh/d;/usb-selfheal.sh/d' "$CRONF" 2>/dev/null || true
        echo "*/10 * * * * /bin/sh $TSF_DIR/tesla-sync.sh >/dev/null 2>&1" >> "$CRONF"
        echo "*/2 * * * * /bin/sh $TSF_DIR/usb-selfheal.sh >/dev/null 2>&1" >> "$CRONF"
        (rc-service cron restart || /etc/init.d/cron restart) >/dev/null 2>&1 || true
    elif [ -f /etc/crontab ]; then
        sed -i '/tesla-sync.sh/d;/usb-selfheal.sh/d' /etc/crontab 2>/dev/null || true
        echo "*/10 * * * * root /bin/sh $TSF_DIR/tesla-sync.sh >/dev/null 2>&1" >> /etc/crontab
        echo "*/2 * * * * root /bin/sh $TSF_DIR/usb-selfheal.sh >/dev/null 2>&1" >> /etc/crontab
        (rc-service crond restart || service cron restart) >/dev/null 2>&1 || true
    else
        echo "  [提示] 没有找到 cron, 请自行把下面两行加到定时任务:"
        echo "    */10 * * * * /bin/sh $TSF_DIR/tesla-sync.sh"
        echo "    */2  * * * * /bin/sh $TSF_DIR/usb-selfheal.sh"
    fi
    echo "  [提示] 已写入 /etc/rc.local 与 crontab; 若系统用 OpenRC/runit," \
         "可把 $TSF_DIR/tsf-start.sh 包一层 service 以获得开机自启与守护"
fi

# ---------------- 5. 启动 ----------------
say "启动虚拟U盘 ..."
if [ -f /etc/rc.common ] && [ -f /etc/mu300/usb-storage-boot ] && [ -x "$TSF_DIR/tesla-usb-start.sh" ]; then
    sh "$TSF_DIR/tesla-usb-start.sh" || echo "  [警告] 虚拟U盘启动失败, 见 $TSF_DIR/tesla-gadget.log"
else
    sh "$TSF_DIR/tesla-gadget.sh" on || echo "  [警告] 虚拟U盘启动失败, 见 $TSF_DIR/tesla-gadget.log"
fi

# 中文字体: 设备端烧录行车信息水印时由 libass 使用。
# 没有字体时导出会明确提示"缺少中文字体"(也可以在导出面板点「安装字体」补), 不影响其它功能。
if ! ls "$TSF_DIR"/fonts/*.ttf "$TSF_DIR"/fonts/*.otf >/dev/null 2>&1; then
    say "下载中文字体 (水印用, 约 17MB) ..."
    mkdir -p "$TSF_DIR/fonts"
    FT="$TSF_DIR/fonts/NotoSansSC.ttf"
    for U in \
        "https://cdn.jsdelivr.net/gh/google/fonts@main/ofl/notosanssc/NotoSansSC%5Bwght%5D.ttf" \
        "https://gcore.jsdelivr.net/gh/google/fonts@main/ofl/notosanssc/NotoSansSC%5Bwght%5D.ttf" \
        "https://ghfast.top/https://raw.githubusercontent.com/google/fonts/main/ofl/notosanssc/NotoSansSC%5Bwght%5D.ttf" \
        "https://raw.githubusercontent.com/google/fonts/main/ofl/notosanssc/NotoSansSC%5Bwght%5D.ttf"
    do
        curl -sL --max-time 600 -o "$FT.part" "$U" 2>/dev/null || continue
        SZ=$(wc -c < "$FT.part" 2>/dev/null || echo 0)
        if [ "$SZ" -gt 2000000 ]; then
            mv -f "$FT.part" "$FT"
            echo "  [OK] 字体已安装 ($((SZ/1048576))MB)"
            break
        fi
        rm -f "$FT.part"
    done
    [ -f "$FT" ] || echo "  [提示] 字体下载失败, 不影响其它功能; 进网页 → 导出面板 → 点「安装字体」即可补上"
fi

say "启动查看器 ..."
if [ -f /etc/rc.common ]; then
    /etc/init.d/tesla-viewer restart >/dev/null 2>&1 || true
elif [ -d /etc/systemd/system ]; then
    systemctl restart sentry-viewer.service || true
fi

say "启动实时同步 (车机无感读取) ..."
if [ -f /etc/rc.common ]; then
    /etc/init.d/tesla-live restart >/dev/null 2>&1 || true
elif [ -d /etc/systemd/system ]; then
    systemctl restart tesla-live.service || true
else
    sh "$TSF_DIR/tsf-start.sh"    # 通用分支: 一次拉起全部
fi
sleep 2

IP=$(ip route 2>/dev/null | awk '/default/{print $3; exit}')
say "完成!"
echo
echo "  虚拟U盘镜像 : $IMG ($(du -sh "$IMG" 2>/dev/null | cut -f1) 实际占用)"
echo "  归档区      : $ARCHIVE"
echo "  查看器      : http://<设备IP>:$PORT"
[ -n "$IP" ] && echo "  当前网关    : $IP"
echo
echo "  下一步: 把设备插到车上 -> 车机提示格式化USB -> 确认 -> 哨兵正常录制"
echo "  状态检查: sh $TSF_DIR/tesla-gadget.sh status"
echo "  归档日志: $TSF_DIR/tesla-sync.log"
