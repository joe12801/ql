#!/usr/bin/env bash
#===============================================================================
# TigerVNC + XFCE 一键安装脚本 (改进版)
#
# 适配：Debian 12 / Debian 13 (trixie) / Ubuntu 22.04+，x86_64 与 arm64
# 特性：
#   - 完全非交互（可无人值守执行，密码通过环境变量注入）
#   - 自动适配 TigerVNC 1.13+ 新版配置目录（~/.config/tigervnc）
#   - systemd 服务带正确 PIDFile，规避 Debian 13 启动超时
#   - 幂等：重复执行不会破坏已有环境
#   - 自动修复旧版残留（~/.vnc 迁移失败导致的重启循环）
#
# 用法：
#   VNC_PASS='你的密码' bash install_vnc.sh
#
#   可选环境变量：
#     VNC_USER        用户名，默认 joe1280
#     VNC_PASS        VNC 密码（必填，6-8 位，超过 8 位会被截断）
#     DISPLAY_NUM     显示号，默认 1（端口 5901）
#     GEOMETRY        分辨率，默认 1920x1080
#     DEPTH           色深，默认 24
#     LOCALHOST_ONLY  1=仅本机(SSH 隧道)  0=允许公网直连，默认 0
#     INSTALL_CN_FONTS 1=安装中文字体，默认 1
#     LOCALE_UTF8     默认 zh_CN.UTF-8
#     SUDO_USER_GROUP 是否把用户加入 sudo 组，默认 1
#     INSTALL_BROWSER 1=安装 Chromium 浏览器，默认 1
#
# 注意：VNC 密码最长 8 位，超出部分会被 TigerVNC 静默截断。
#===============================================================================

set -euo pipefail

# ---------- 参数（环境变量可覆盖） ----------
VNC_USER="${VNC_USER:-joe1280}"
VNC_PASS="${VNC_PASS:-}"
DISPLAY_NUM="${DISPLAY_NUM:-1}"
GEOMETRY="${GEOMETRY:-1920x1080}"
DEPTH="${DEPTH:-24}"
LOCALHOST_ONLY="${LOCALHOST_ONLY:-0}"
INSTALL_CN_FONTS="${INSTALL_CN_FONTS:-1}"
LOCALE_UTF8="${LOCALE_UTF8:-zh_CN.UTF-8}"
SUDO_USER_GROUP="${SUDO_USER_GROUP:-1}"
INSTALL_BROWSER="${INSTALL_BROWSER:-1}"

VNC_DISPLAY=":${DISPLAY_NUM}"
VNC_PORT=$((5900 + DISPLAY_NUM))
SERVICE_NAME="vncserver@${DISPLAY_NUM}.service"
SERVICE_FILE="/etc/systemd/system/vncserver@.service"

# ---------- 输出 ----------
log()  { printf '\033[32m[%s]\033[0m %s\n' "$(date +'%F %T')" "$*"; }
warn() { printf '\033[33m[%s] WARN:\033[0m %s\n' "$(date +'%F %T')" "$*"; }
die()  { printf '\033[31m[%s] ERROR:\033[0m %s\n' "$(date +'%F %T')" "$*" >&2; exit 1; }

# ---------- 前置检查 ----------
[ "${EUID}" -eq 0 ] || die "请用 root 执行：sudo bash $0"
[ -n "${VNC_USER}" ] || die "VNC_USER 不能为空"
[ -n "${VNC_PASS}" ] || die "VNC_PASS 未设置。请这样执行：VNC_PASS='你的密码' bash $0"

if [ "${#VNC_PASS}" -gt 8 ]; then
    warn "VNC 密码最多 8 位，超出部分会被截断（当前 ${#VNC_PASS} 位）"
fi
if [ "${#VNC_PASS}" -lt 6 ]; then
    warn "VNC 密码建议至少 6 位（当前 ${#VNC_PASS} 位）"
fi

case "${LOCALHOST_ONLY}" in 0|1) ;; *) die "LOCALHOST_ONLY 只能是 0 或 1" ;; esac

# Debian 系检查
command -v apt-get >/dev/null 2>&1 || die "本脚本仅支持 Debian/Ubuntu（未找到 apt-get）"

log "目标：user=${VNC_USER} display=${VNC_DISPLAY} port=${VNC_PORT} 公网直连=$([ "${LOCALHOST_ONLY}" = 0 ] && echo 是 || echo 否)"

export DEBIAN_FRONTEND=noninteractive

# ---------- 基础依赖 ----------
log "安装基础依赖..."
apt-get update -qq
apt-get install -y -qq \
    sudo curl wget git ca-certificates jq \
    xz-utils openssl gawk file procps dbus-x11 locales \
    >/dev/null

# ---------- 创建用户 ----------
if id -u "${VNC_USER}" >/dev/null 2>&1; then
    log "用户已存在：${VNC_USER}"
else
    log "创建用户：${VNC_USER}"
    # -m 建 home，-s 指定 shell，全程非交互
    useradd -m -s /bin/bash "${VNC_USER}" || die "创建用户 ${VNC_USER} 失败"
    # 系统账号没有可用密码，设置一个随机登录密码避免被锁定
    printf '%s:%s\n' "${VNC_USER}" "$(openssl rand -base64 18)" | chpasswd
fi

if [ "${SUDO_USER_GROUP}" = "1" ]; then
    usermod -aG sudo "${VNC_USER}" 2>/dev/null || warn "加入 sudo 组失败（可忽略）"
fi

VNC_HOME="$(getent passwd "${VNC_USER}" | cut -d: -f6)"
[ -n "${VNC_HOME}" ] || die "无法获取用户 ${VNC_USER} 的 home 目录"
[ -d "${VNC_HOME}" ] || die "home 目录不存在：${VNC_HOME}"

# ---------- 安装桌面与 VNC ----------
log "安装 XFCE + TigerVNC（首次安装耗时较长，请耐心等待）..."
apt-get install -y -qq \
    xfce4 xfce4-goodies xorg \
    tigervnc-standalone-server tigervnc-common tigervnc-tools \
    >/dev/null

command -v vncserver >/dev/null 2>&1 || die "vncserver 安装失败"
command -v startxfce4 >/dev/null 2>&1 || die "startxfce4 安装失败（xfce4 未装好）"

# ---------- 浏览器 ----------
# Chromium 是 XFCE 下最稳的选择：ARM64 有官方包，中文支持好，不依赖 sandbox 权限。
# 注意：chromium 自带沙箱在非特权用户下可正常工作，无需 --no-sandbox。
if [ "${INSTALL_BROWSER}" = "1" ]; then
    if command -v chromium >/dev/null 2>&1; then
        log "浏览器已存在：$(chromium --version 2>/dev/null | head -1)"
    else
        log "安装 Chromium 浏览器（约 122MB，含依赖）..."
        # 完整安装（含推荐包），确保 VNC 下字体渲染与 CJK 显示正常
        if apt-get install -y chromium >/dev/null 2>&1; then
            log "Chromium 安装成功：$(chromium --version 2>/dev/null | head -1)"
        else
            warn "Chromium 安装失败，尝试 firefox-esr 兜底..."
            if apt-get install -y firefox-esr >/dev/null 2>&1; then
                log "Firefox ESR 安装成功（兜底方案）"
            else
                warn "浏览器安装失败，不影响 VNC 使用。可稍后手动安装：apt install chromium"
            fi
        fi
    fi
fi

# ---------- 中文字体 + locale ----------
if [ "${INSTALL_CN_FONTS}" = "1" ]; then
    log "安装中文字体与 UTF-8 locale..."
    apt-get install -y -qq fontconfig fonts-noto-cjk fonts-wqy-zenhei fonts-wqy-microhei \
        >/dev/null 2>&1 || warn "部分中文字体安装失败（不影响 VNC 使用）"

    if ! locale -a 2>/dev/null | grep -qi "^${LOCALE_UTF8}$"; then
        sed -i "s/^# *\(${LOCALE_UTF8} UTF-8\)/\1/" /etc/locale.gen 2>/dev/null || true
        locale-gen "${LOCALE_UTF8}" >/dev/null 2>&1 || locale-gen >/dev/null 2>&1 || true
    fi
    update-locale LANG="${LOCALE_UTF8}" >/dev/null 2>&1 || true
    fc-cache -f >/dev/null 2>&1 || true
fi

# ---------- 判定配置目录（关键：兼容 TigerVNC 新旧版本） ----------
# 不同发行版/版本的 TigerVNC 配置目录不同：
#   1.13.x 及更早 → ~/.vnc
#   1.14/1.15+    → ~/.config/tigervnc
# 绝不能靠版本号猜（1.13.1 用 .vnc，1.15 用 .config/tigervnc，
# 且各发行版打包策略不同）。最可靠的方式是直接问 TigerVNC 自己。
TIGERVNC_VER="$(dpkg-query -W -f='${Version}' tigervnc-common 2>/dev/null | grep -oE '^[0-9]+\.[0-9]+' || true)"
log "TigerVNC 版本：${TIGERVNC_VER:-未知}"

# 方法一：从 Config.pm 里读出编译期写死的 vncUserDir 默认值
CONF_PM=""
for cand in /usr/share/perl5/TigerVNC/Config.pm \
            /usr/lib/*/perl5/TigerVNC/Config.pm; do
    [ -f "${cand}" ] && CONF_PM="${cand}" && break
done

DETECTED_DIR=""
if [ -n "${CONF_PM}" ]; then
    # 匹配形如： vncUserDir => File::Spec->catfile($ENV{HOME}, ".vnc"),
    #          vncUserDir => File::Spec->catfile($ENV{HOME}, ".config", "tigervnc"),
    if grep -A3 'vncUserDir' "${CONF_PM}" 2>/dev/null | grep -q '\.config'; then
        DETECTED_DIR="${VNC_HOME}/.config/tigervnc"
    elif grep -A3 'vncUserDir' "${CONF_PM}" 2>/dev/null | grep -q '"\.vnc"'; then
        DETECTED_DIR="${VNC_HOME}/.vnc"
    fi
fi

# 方法二：兜底 —— 看 dpkg 包版本，1.14+ 才用新目录
if [ -z "${DETECTED_DIR}" ]; then
    VER_MAJOR="${TIGERVNC_VER%%.*}"
    VER_MINOR="${TIGERVNC_VER#*.}"
    if [ -n "${VER_MAJOR}" ] && [ "${VER_MAJOR}" -ge 1 ] 2>/dev/null; then
        if [ "${VER_MAJOR}" -gt 1 ] || [ "${VER_MINOR}" -ge 14 ] 2>/dev/null; then
            DETECTED_DIR="${VNC_HOME}/.config/tigervnc"
        else
            DETECTED_DIR="${VNC_HOME}/.vnc"
        fi
    fi
fi

# 方法三：最终兜底
[ -n "${DETECTED_DIR}" ] || DETECTED_DIR="${VNC_HOME}/.vnc"

VNC_CONF_DIR="${DETECTED_DIR}"
log "配置目录：${VNC_CONF_DIR}$([ -n "${CONF_PM}" ] && echo "（从 ${CONF_PM} 探测）" || echo "（按版本推断）")"

mkdir -p "${VNC_CONF_DIR}"
chown -R "${VNC_USER}:${VNC_USER}" "$(dirname "${VNC_CONF_DIR}")" 2>/dev/null || true
chown "${VNC_USER}:${VNC_USER}" "${VNC_CONF_DIR}"

# ---------- 清理旧版 ~/.vnc 残留（会触发迁移失败） ----------
if [ "${VNC_CONF_DIR}" != "${VNC_HOME}/.vnc" ] && [ -d "${VNC_HOME}/.vnc" ]; then
    # 旧目录里的 passwd 若存在，迁移过来，避免用户重设密码
    if [ -f "${VNC_HOME}/.vnc/passwd" ] && [ ! -f "${VNC_CONF_DIR}/passwd" ]; then
        cp -f "${VNC_HOME}/.vnc/passwd" "${VNC_CONF_DIR}/passwd"
        chown "${VNC_USER}:${VNC_USER}" "${VNC_CONF_DIR}/passwd"
        log "已迁移旧密码文件到新目录"
    fi
    log "清理旧配置目录 ${VNC_HOME}/.vnc（避免迁移失败导致启动循环）"
    rm -rf "${VNC_HOME}/.vnc"
fi

# ---------- 写 VNC 密码（非交互） ----------
log "写入 VNC 密码文件（非交互）..."
printf '%s\n' "${VNC_PASS}" | tigervncpasswd -f > "${VNC_CONF_DIR}/passwd" \
    || die "tigervncpasswd 执行失败"
chmod 600 "${VNC_CONF_DIR}/passwd"
chown "${VNC_USER}:${VNC_USER}" "${VNC_CONF_DIR}/passwd"

# ---------- 写 xstartup ----------
log "写入 xstartup..."
cat > "${VNC_CONF_DIR}/xstartup" <<XSTARTUP
#!/bin/sh
unset SESSION_MANAGER
unset DBUS_SESSION_BUS_ADDRESS

export LANG=${LOCALE_UTF8}
export LC_ALL=${LOCALE_UTF8}
export LANGUAGE=zh_CN:zh

[ -f "\$HOME/.Xresources" ] && xrdb "\$HOME/.Xresources"
exec dbus-launch --exit-with-session startxfce4
XSTARTUP

chmod 755 "${VNC_CONF_DIR}/xstartup"
chown "${VNC_USER}:${VNC_USER}" "${VNC_CONF_DIR}/xstartup"

# ---------- 清理残留进程与锁文件 ----------
cleanup_vnc() {
    log "清理残留 VNC 进程与锁文件..."
    systemctl stop "${SERVICE_NAME}" 2>/dev/null || true
    sleep 1
    # 用 -x 精确匹配进程名，绝不能用 -f：
    # -f 匹配完整命令行，会把执行本脚本的 shell 自己杀掉
    # （其命令行里可能含 vncserver 字样），导致 SSH 会话中断。
    for pname in Xtigervnc Xvnc vncserver Xvnc-core; do
        pkill -9 -x "${pname}" 2>/dev/null || true
    done
    sleep 2
    rm -rf /tmp/.X11-unix/X* 2>/dev/null || true
    rm -f /tmp/.X*-lock 2>/dev/null || true
    rm -f "${VNC_CONF_DIR}"/*.pid "${VNC_CONF_DIR}"/*.log 2>/dev/null || true
    return 0
}
cleanup_vnc

# ---------- 生成 systemd 服务 ----------
# 注意：-interface 与 -localhost 会互相影响，二者需保持一致，
#       否则 TigerVNC 可能拒绝启动或行为异常。
if [ "${LOCALHOST_ONLY}" = "1" ]; then
    LISTEN_ARGS="-interface 127.0.0.1 -localhost yes"
    CONN_HINT="SSH 隧道（更安全）：ssh -L${VNC_PORT}:127.0.0.1:${VNC_PORT} ${VNC_USER}@<服务器IP>
            然后 VNC 客户端连 127.0.0.1:${VNC_PORT}"
else
    LISTEN_ARGS="-interface 0.0.0.0 -localhost no"
    CONN_HINT="公网直连：<服务器IP>:${VNC_PORT}"
fi

log "写入 systemd 服务：${SERVICE_FILE}"
cat > "${SERVICE_FILE}" <<SERVICE
[Unit]
Description=TigerVNC Server for ${VNC_USER} (display :%i)
After=network.target

[Service]
Type=forking
User=${VNC_USER}
Group=${VNC_USER}
WorkingDirectory=${VNC_HOME}
Environment=HOME=${VNC_HOME}
Environment=USER=${VNC_USER}
PIDFile=${VNC_CONF_DIR}/__SHORT_HOST__:%i.pid

ExecStartPre=-/usr/bin/vncserver -kill :%i
ExecStart=/usr/bin/vncserver ${LISTEN_ARGS} -geometry ${GEOMETRY} -depth ${DEPTH} :%i
ExecStop=/usr/bin/vncserver -kill :%i

Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
SERVICE

# TigerVNC 的 pid 文件名为 "<短主机名>:<display>.pid"，且不含域名后缀。
# systemd 在 PIDFile 中不会展开 %H，因此这里用实际短主机名替换占位符。
SHORT_HOST="$(hostname -s 2>/dev/null || hostname | cut -d. -f1)"
[ -n "${SHORT_HOST}" ] || SHORT_HOST="localhost"
sed -i "s|__SHORT_HOST__|${SHORT_HOST}|" "${SERVICE_FILE}"
log "PIDFile 主机名：${SHORT_HOST}"

# ---------- 启动 ----------
log "重载 systemd 并启动 ${SERVICE_NAME}..."
systemctl daemon-reload
systemctl enable "${SERVICE_NAME}" >/dev/null 2>&1 || warn "设置开机自启失败"
systemctl restart "${SERVICE_NAME}"

# ---------- 健康检查（带重试） ----------
log "等待服务就绪..."
READY=0
for i in $(seq 1 20); do
    sleep 3
    if ! systemctl is-active --quiet "${SERVICE_NAME}"; then
        warn "第 ${i} 次检查：服务未运行"
        continue
    fi
    # 用 lsof/ss 都尝试，兼容仅监听 127.0.0.1 的情况
    if ss -tln 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${VNC_PORT}$"; then
        READY=1
        break
    fi
done

echo
echo "==================================================================="
if [ "${READY}" = "1" ]; then
    log "安装成功"
    echo
    echo "  服务     : ${SERVICE_NAME}"
    echo "  状态     : $(systemctl is-active "${SERVICE_NAME}") / $(systemctl is-enabled "${SERVICE_NAME}" 2>/dev/null || echo unknown)"
    echo "  VNC 用户 : ${VNC_USER}"
    echo "  display  : ${VNC_DISPLAY}"
    echo "  端口     : ${VNC_PORT}（监听 0.0.0.0）"
    echo "  分辨率   : ${GEOMETRY} @ ${DEPTH}bit"
    echo "  密码     : VNC_PASS 中设置的值"
    if command -v chromium >/dev/null 2>&1; then
        echo "  浏览器   : $(chromium --version 2>/dev/null | head -1)"
    elif command -v firefox-esr >/dev/null 2>&1; then
        echo "  浏览器   : $(firefox-esr --version 2>/dev/null | head -1)"
    else
        echo "  浏览器   : 未安装（apt install chromium）"
    fi
    echo
    echo "  连接方式 : ${CONN_HINT}"
else
    echo "  ⚠️  服务未能正常监听 ${VNC_PORT} 端口"
    echo
    echo "  请执行下面命令排查："
    echo "  systemctl status ${SERVICE_NAME} --no-pager"
    echo "  journalctl -u ${SERVICE_NAME} -n120 --no-pager"
    echo "  cat ${VNC_CONF_DIR}/*.log 2>/dev/null"
    echo
    echo "  常见原因："
    echo "   - 密码文件损坏 → tigervncpasswd -f 重设"
    echo "   - 旧进程占用 5901 → pkill -9 Xtigervnc"
    echo "   - xstartup 无执行权限 → chmod 755 ${VNC_CONF_DIR}/xstartup"
fi
echo "==================================================================="

# ---------- 公网直连安全提示 ----------
if [ "${LOCALHOST_ONLY}" = "0" ] && [ "${READY}" = "1" ]; then
    echo
    warn "VNC 端口 ${VNC_PORT} 已对公网开放。VncAuth 加密强度较弱，建议："
    echo "     1) 用强密码（8 位，含大小写+数字+符号）"
    echo "     2) 有条件时改用 SSH 隧道（设置 LOCALHOST_ONLY=1 重跑）"
    echo "     3) 用防火墙限制来源 IP"
    if command -v nft >/dev/null 2>&1; then
        echo "     nft 限源示例："
        echo "       nft add rule inet filter input tcp dport ${VNC_PORT} ip saddr != <你的IP> drop"
    fi
fi

exit $([ "${READY}" = "1" ] && echo 0 || echo 1)
