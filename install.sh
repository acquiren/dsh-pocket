#!/usr/bin/env bash
# DSH Pocket 自建中继安装包。由 deploy/relay/build-installer.sh 生成。
# 完整读到最后的右括号后，才会解包并运行安装。
(
  set -euo pipefail
  umask 077
  bundle_dir="$(mktemp -d)"
  cleanup_bundle() {
    rm -f -- "$bundle_dir/install.sh" "$bundle_dir/dsh_pocket_relay.py"
    rmdir -- "$bundle_dir"
  }
  trap cleanup_bundle EXIT
  cat > "$bundle_dir/install.sh" <<'DSH_POCKET_INSTALL_PAYLOAD'
#!/usr/bin/env bash
# dsh-pocket 自建服务器访问的可移植安装脚本（Ubuntu/Debian，root 执行）。
# 支持从本目录安装，也支持从 GitHub 的指定提交下载整套安装文件。
# 首次申请证书前，请先在云安全组和本机防火墙放行 TCP 80 与所选端口（默认 18444）。
set -euo pipefail

usage() {
  cat <<'USAGE'
用法：curl -fsSL GitHub-Raw单文件安装包链接 | sudo bash
      sudo bash install.sh --ip 新服务器公网IP [--port 18444] [--email 你的邮箱]
      bash install.sh --from-github 固定提交的GitHub-Raw链接 [--ip 公网IPv4]
      sudo /opt/dsh-pocket-relay/install.sh --pairing
  --ip    公网 IPv4（更新时沿用，首次安装时可自动检测）
  --port  手机访问和电脑 WSS 端口（更新时沿用，首次安装默认 18444）
  --email 可选：Let's Encrypt 通知邮箱；不填则无邮箱注册
USAGE
}

# 在当前权限下取齐安装文件，再交给原有安装流程。
install_from_github() (
  local url="${1:-}" download_dir source file
  local files=(install.sh dsh_pocket_relay.py)
  if ! [[ "$url" =~ ^https://raw\.githubusercontent\.com/[a-zA-Z0-9][a-zA-Z0-9-]*/[a-zA-Z0-9_][a-zA-Z0-9_.-]*/[0-9a-fA-F]{40}/deploy/relay/install\.sh$ ]]; then
    echo "请提供含 40 位提交 SHA 的 GitHub Raw 安装脚本链接。" >&2
    exit 2
  fi
  shift
  source="${url%/install.sh}"
  download_dir="$(mktemp -d)"
  cleanup_download() {
    for file in "${files[@]}"; do
      rm -f -- "$download_dir/$file"
    done
    rmdir -- "$download_dir"
  }
  trap cleanup_download EXIT

  for file in "${files[@]}"; do
    curl -q --proto '=https' --proto-redir '=https' -fsSL --retry 2 --connect-timeout 10 --max-time 45 \
      "$source/$file" -o "$download_dir/$file"
    if [ ! -s "$download_dir/$file" ]; then
      echo "安装文件下载后为空：$file" >&2
      exit 1
    fi
  done

  if [ "$(id -u)" -eq 0 ]; then
    bash "$download_dir/install.sh" "$@"
  else
    sudo bash "$download_dir/install.sh" "$@"
  fi
)

if [ "${1:-}" = "--from-github" ]; then
  shift
  install_from_github "$@"
  exit
fi

APP_DIR=/opt/dsh-pocket-relay
VENV="$APP_DIR/venv"
CFG=/etc/dsh-pocket-relay
CERTBOT_DIR="$CFG/certbot"
ACME_ROOT=/var/www/dsh-pocket-acme
UNIT_DIR=/etc/systemd/system
RELAY_SERVICE=dsh-pocket-relay.service
RENEW_SERVICE=dsh-pocket-certbot.service
RENEW_TIMER=dsh-pocket-certbot.timer
SERVICE_USER=dsh-pocket-relay
PUBLIC_CONFIG="$CFG/public-url"
TOKEN_FILE="$CFG/token"
CERT_FILE="$CFG/tls/fullchain.pem"
KEY_FILE="$CFG/tls/privkey.pem"

fail() {
  echo "$*" >&2
  exit 1
}

# 检查四段十进制数字及每段的取值范围。
valid_ipv4() {
  local address="$1" octet
  local -a octets
  [[ "$address" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
  IFS=. read -r -a octets <<< "$address"
  for octet in "${octets[@]}"; do
    (( 10#$octet <= 255 )) || return 1
  done
}

# 按顺序查询，首次拿到有效地址就结束。
detect_public_ipv4() {
  local endpoint address
  command -v curl >/dev/null || return 1
  for endpoint in \
    'https://api.ipify.org' \
    'https://ifconfig.me/ip' \
    'https://checkip.amazonaws.com'
  do
    if address="$(curl -q -4 -fsS --max-time 8 "$endpoint" 2>/dev/null)"; then
      address="${address%$'\r'}"
      if valid_ipv4 "$address"; then
        printf '%s\n' "$address"
        return 0
      fi
    fi
  done
  return 1
}

valid_relay_token() {
  local token="$1"
  [[ ${#token} -ge 32 && ${#token} -le 256 && "$token" =~ ^[A-Za-z0-9_-]+$ ]]
}

show_pairing() {
  local public_url token
  [ -s "$PUBLIC_CONFIG" ] && [ -s "$TOKEN_FILE" ] || fail "中继尚未部署。"
  public_url=$(<"$PUBLIC_CONFIG")
  token=$(<"$TOKEN_FILE")
  [[ "$public_url" =~ ^https://[0-9.]+:[0-9]+$ ]] && valid_relay_token "$token" || fail "中继地址或接入密钥无效。"
  printf '电脑在「手机访问 → 自建服务器访问」粘贴以下配对链接：\n%s/#key=%s\n手机公网地址：%s/\n' "$public_url" "$token" "$public_url"
}

port_listening() {
  ss -H -lnt "sport = :$1" | awk 'END { exit !NR }'
}

port_owned_by() {
  local port="$1" pid="$2"
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
  ss -H -lntp "sport = :$port" | grep -F "pid=$pid," >/dev/null
}

wait_for_port() {
  local port="$1" pid="$2"
  for _ in $(seq 1 30); do
    if port_owned_by "$port" "$pid"; then return 0; fi
    if ! kill -0 "$pid" 2>/dev/null; then return 1; fi
    sleep 0.2
  done
  return 1
}

restart_relay() {
  local port="$1" pid attempt
  systemctl restart "$RELAY_SERVICE" || return 1
  for attempt in $(seq 1 30); do
    pid=$(systemctl show -p MainPID --value "$RELAY_SERVICE")
    if systemctl is-active --quiet "$RELAY_SERVICE" && port_owned_by "$port" "$pid" && port_owned_by 80 "$pid"; then
      return 0
    fi
    sleep 0.2
  done
  journalctl -u "$RELAY_SERVICE" -n 20 --no-pager >&2 || true
  return 1
}

# 准备并校验完整证书对，再更新中继实际读取的文件。
stage_certificate() {
  local lineage="$1" ip="$2"
  install -m 0644 "$lineage/fullchain.pem" "$WORK_DIR/staged-fullchain.pem"
  install -m 0600 "$lineage/privkey.pem" "$WORK_DIR/staged-privkey.pem"
  openssl verify -verify_ip "$ip" -CAfile /etc/ssl/certs/ca-certificates.crt \
    -untrusted "$WORK_DIR/staged-fullchain.pem" "$WORK_DIR/staged-fullchain.pem" >/dev/null
  "$VENV/bin/python" -I -c 'import ssl,sys; ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER).load_cert_chain(*sys.argv[1:])' \
    "$WORK_DIR/staged-fullchain.pem" "$WORK_DIR/staged-privkey.pem"
}

publish_certificate() {
  install -m 0644 "$WORK_DIR/staged-fullchain.pem" "$CERT_FILE"
  install -m 0640 -g "$SERVICE_USER" "$WORK_DIR/staged-privkey.pem" "$KEY_FILE"
}

backup_files() {
  local target
  for target in "$@"; do
    if [ -f "$target" ]; then cp -p -- "$target" "$WORK_DIR/old-${target##*/}"; fi
    backed_up+=("$target")
  done
}

restore_files() {
  local target old
  for target in "${backed_up[@]}"; do
    old="$WORK_DIR/old-${target##*/}"
    if [ -f "$old" ]; then
      cp -p -- "$old" "$target" || echo "恢复失败：$target" >&2
    else
      rm -f -- "$target" || echo "清理失败：$target" >&2
    fi
  done
}

begin_work() {
  command -v flock >/dev/null || fail "系统缺少 flock，请安装 util-linux。"
  install -d -m 0755 "$CFG"
  exec 9>"$CFG/install.lock"
  flock -w 30 9 || fail "已有安装或证书更新正在运行，请稍后重试。"
  WORK_DIR="$(mktemp -d)"
  ACME_PID=''
  rollback=0
  update_units=0
  old_relay_active=0
  old_relay_enabled=0
  old_timer_active=0
  old_timer_enabled=0
  backed_up=()
  trap finish_work EXIT
}

stop_bootstrap_acme() {
  if [ -n "$ACME_PID" ]; then
    kill "$ACME_PID" 2>/dev/null || true
    wait "$ACME_PID" 2>/dev/null || true
    ACME_PID=''
  fi
}

finish_work() {
  local result=$? file
  stop_bootstrap_acme
  if [ "$rollback" -eq 1 ]; then
    echo "部署失败，正在恢复上一次中继配置。" >&2
    if [ "$update_units" -eq 1 ]; then
      if [ "$old_timer_enabled" -eq 0 ]; then systemctl disable "$RENEW_TIMER" >/dev/null 2>&1 || true; fi
      if [ "$old_relay_enabled" -eq 0 ]; then systemctl disable "$RELAY_SERVICE" >/dev/null 2>&1 || true; fi
      if [ "$old_timer_active" -eq 0 ]; then systemctl stop "$RENEW_TIMER" >/dev/null 2>&1 || true; fi
      if [ "$old_relay_active" -eq 0 ]; then systemctl stop "$RELAY_SERVICE" >/dev/null 2>&1 || true; fi
    fi
    restore_files
    if [ "$update_units" -eq 1 ]; then systemctl daemon-reload || true; fi
    if [ "$old_relay_active" -eq 1 ]; then
      systemctl restart "$RELAY_SERVICE" || echo "旧服务重启失败，请查看 systemd 日志。" >&2
    fi
    if [ "$update_units" -eq 1 ] && [ "$old_timer_active" -eq 1 ]; then
      systemctl restart "$RENEW_TIMER" || echo "旧续期定时器恢复失败，请查看 systemd 日志。" >&2
    fi
  fi
  for file in "$WORK_DIR"/*; do
    if [ -f "$file" ]; then rm -f -- "$file" || true; fi
  done
  rmdir -- "$WORK_DIR" || true
  return "$result"
}

# 每次续期检查成功后同步当前中继的证书，也能重试上次未完成的部署。
deploy_renewed_certificate() {
  local current host port lineage
  begin_work
  current=$(<"$PUBLIC_CONFIG")
  [[ "$current" =~ ^https://([0-9.]+):([0-9]+)$ ]] || fail "已部署的公网地址无效。"
  host="${BASH_REMATCH[1]}"
  port="${BASH_REMATCH[2]}"
  lineage="$CERTBOT_DIR/live/$host"
  [[ "${RENEWED_LINEAGE:-$lineage}" == "$lineage" ]] || fail "续期证书与当前中继配置不匹配。"
  if cmp -s "$lineage/fullchain.pem" "$CERT_FILE" && cmp -s "$lineage/privkey.pem" "$KEY_FILE"; then return; fi
  stage_certificate "$lineage" "$host"
  backup_files "$CERT_FILE" "$KEY_FILE"
  if systemctl is-active --quiet "$RELAY_SERVICE"; then old_relay_active=1; fi
  rollback=1
  publish_certificate
  if [ "$old_relay_active" -eq 1 ]; then restart_relay "$port"; fi
  rollback=0
}

IP=""
PORT=""
EMAIL=""
while [ $# -gt 0 ]; do
  case "$1" in
    --ip) IP="${2:?--ip 需要一个参数}"; shift 2;;
    --ip=*) IP="${1#*=}"; shift;;
    --port) PORT="${2:?--port 需要一个参数}"; shift 2;;
    --port=*) PORT="${1#*=}"; shift;;
    --email) EMAIL="${2:?--email 需要一个参数}"; shift 2;;
    --email=*) EMAIL="${1#*=}"; shift;;
    --pairing|--deploy-cert)
      [ "$#" -eq 1 ] || fail "此模式不接受其他参数。"
      [ "$(id -u)" -eq 0 ] || fail "此操作需要 root 权限。"
      if [ "$1" = "--pairing" ]; then show_pairing; else deploy_renewed_certificate; fi
      exit;;
    -h|--help) usage; exit 0;;
    *) echo "未知参数：$1" >&2; usage >&2; exit 2;;
  esac
done

if [ "$(id -u)" -ne 0 ]; then
  echo "请用 root 权限运行：sudo bash install.sh --ip 新公网IP" >&2
  exit 1
fi

if [ -z "${BASH_SOURCE[0]:-}" ]; then
  echo "通过标准输入安装时请使用 --from-github 固定提交的 GitHub Raw 链接。" >&2
  exit 2
fi
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
[ -f "$SCRIPT_DIR/dsh_pocket_relay.py" ] || fail "缺少同目录的 dsh_pocket_relay.py。"
begin_work

if [ -s "$PUBLIC_CONFIG" ]; then
  previous_url=$(<"$PUBLIC_CONFIG")
  [[ "$previous_url" =~ ^https://([0-9.]+):([0-9]+)$ ]] || fail "现有公网地址配置无效。"
  IP="${IP:-${BASH_REMATCH[1]}}"
  PORT="${PORT:-${BASH_REMATCH[2]}}"
fi
PORT="${PORT:-18444}"

if [ -z "$IP" ]; then
  IP="$(detect_public_ipv4)" || fail '无法自动获取有效的公网 IPv4，请重新运行安装命令并传入 --ip 你的公网IPv4。'
fi
valid_ipv4 "$IP" || fail "公网 IP 格式不对：$IP"
if ! [[ "$PORT" =~ ^[0-9]{1,5}$ ]]; then echo "端口必须是数字：$PORT" >&2; exit 1; fi
PORT=$((10#$PORT))
if [ "$PORT" -lt 1024 ] || [ "$PORT" -gt 65535 ] || [ "$PORT" -eq 80 ]; then
  echo "端口请选 1024-65535 且不能是 80：$PORT" >&2
  exit 1
fi

PUBLIC_URL="https://${IP}:${PORT}"

# 安装最小系统依赖；Python 虚拟环境里装 aiohttp 和 Certbot。
export DEBIAN_FRONTEND=noninteractive
echo "[1/6] 安装系统依赖（只包含本中继必要组件）..."
apt-get update -qq
apt-get install -y --no-install-recommends python3 python3-venv ca-certificates curl openssl iproute2 >"$WORK_DIR/apt.log" 2>&1 || { tail -n 30 "$WORK_DIR/apt.log" >&2; exit 1; }
if ! "$VENV/bin/python" -c 'import aiohttp' >/dev/null 2>&1 || [ ! -x "$VENV/bin/certbot" ]; then
  echo "[2/6] 创建隔离 Python 环境并安装 aiohttp + Certbot..."
  install -d -m 0755 "$APP_DIR"
  if [ ! -x "$VENV/bin/python" ]; then python3 -m venv "$VENV"; fi
  echo "正在从 PyPI 下载并安装 Python 依赖..."
  PIP_CONFIG_FILE=/dev/null "$VENV/bin/pip" --isolated install --disable-pip-version-check \
    --progress-bar on --index-url https://pypi.org/simple 'aiohttp>=3.9,<4' 'certbot>=5.4,<6'
else
  echo "[2/6] 复用已有 Python 环境（aiohttp + Certbot）"
fi
if ! "$VENV/bin/python" -c 'import ipaddress,sys; ip=ipaddress.IPv4Address(sys.argv[1]); assert ip.is_global and not ip.is_multicast and not ip.is_reserved and not ip.is_loopback' "$IP" >/dev/null 2>&1; then
  echo "IP 不是可公网路由的 IPv4：$IP" >&2; exit 1
fi

echo "[3/6] 创建专用服务账户、目录和接入密钥..."
if ! id -u "$SERVICE_USER" >/dev/null 2>&1; then
  useradd --system --home-dir /var/lib/dsh-pocket-relay --shell /usr/sbin/nologin --user-group "$SERVICE_USER"
fi
install -d -m 0755 "$APP_DIR" "$CFG" "$CFG/tls" "$ACME_ROOT/.well-known/acme-challenge"
install -d -m 0700 "$CERTBOT_DIR"
install -d -m 0750 -o "$SERVICE_USER" -g "$SERVICE_USER" /var/lib/dsh-pocket-relay
if [ ! -s "$TOKEN_FILE" ]; then
  (umask 077; "$VENV/bin/python" -c 'import secrets; print(secrets.token_urlsafe(32))' > "$TOKEN_FILE")
fi
valid_relay_token "$(<"$TOKEN_FILE")" || fail "已有中继接入密钥格式无效，请检查 $TOKEN_FILE。"
chown root:"$SERVICE_USER" "$TOKEN_FILE"
chmod 0640 "$TOKEN_FILE"

# 已运行的中继继续处理请求和 HTTP-01，等新配置就绪后再重启。
previous_pid=''
if systemctl is-active --quiet "$RELAY_SERVICE"; then
  previous_pid=$(systemctl show -p MainPID --value "$RELAY_SERVICE")
  old_relay_active=1
fi
if systemctl is-enabled --quiet "$RELAY_SERVICE"; then old_relay_enabled=1; fi
if systemctl is-active --quiet "$RENEW_TIMER"; then old_timer_active=1; fi
if systemctl is-enabled --quiet "$RENEW_TIMER"; then old_timer_enabled=1; fi
if systemctl is-active --quiet "$RENEW_SERVICE"; then fail "证书正在续期，请稍后再更新。"; fi
for listen_port in 80 "$PORT"; do
  if port_listening "$listen_port" && ! port_owned_by "$listen_port" "$previous_pid"; then
    fail "TCP $listen_port 已由其他程序占用，请释放该端口后重试。"
  fi
done

CERT_LIVE="$CERTBOT_DIR/live/$IP"
if [ ! -s "$CERT_LIVE/fullchain.pem" ] || [ ! -s "$CERT_LIVE/privkey.pem" ] || ! openssl x509 -in "$CERT_LIVE/fullchain.pem" -checkend 0 -noout >/dev/null; then
  echo "[4/6] 申请 Let's Encrypt IP 地址证书（需公网能访问此服务器的 TCP 80）..."
  if ! port_owned_by 80 "$previous_pid"; then
    "$VENV/bin/python" "$SCRIPT_DIR/dsh_pocket_relay.py" --acme-only --http-listen 0.0.0.0:80 --acme-root "$ACME_ROOT" \
      9>&- >"$WORK_DIR/acme.log" 2>&1 &
    ACME_PID=$!
    if ! wait_for_port 80 "$ACME_PID"; then
      cat "$WORK_DIR/acme.log" >&2
      fail "临时证书校验服务启动失败。"
    fi
  fi
  ACCOUNT_ARGS=(--register-unsafely-without-email)
  if [ -n "$EMAIL" ]; then ACCOUNT_ARGS=(--email "$EMAIL"); fi
  if ! "$VENV/bin/certbot" certonly --non-interactive --agree-tos "${ACCOUNT_ARGS[@]}" --webroot --webroot-path "$ACME_ROOT" --cert-name "$IP" --ip-address "$IP" --preferred-profile shortlived --config-dir "$CERTBOT_DIR" --work-dir "$APP_DIR/certbot-work" --logs-dir "$APP_DIR/certbot-logs"; then
    fail "证书申请失败。请确认 TCP 80 已放行，且 $IP 是这台服务器的公网 IP。"
  fi
  stop_bootstrap_acme
else
  echo "[4/6] 复用已有 IP 证书（$IP）"
fi
stage_certificate "$CERT_LIVE" "$IP"

echo "[5/6] 写入 systemd 服务并启动..."
backup_files "$APP_DIR/install.sh" "$APP_DIR/dsh_pocket_relay.py" "$PUBLIC_CONFIG" "$CERT_FILE" "$KEY_FILE" \
  "$UNIT_DIR/$RELAY_SERVICE" "$UNIT_DIR/$RENEW_SERVICE" "$UNIT_DIR/$RENEW_TIMER"
update_units=1
rollback=1
if [ "$old_timer_active" -eq 1 ]; then systemctl stop "$RENEW_TIMER"; fi
if systemctl is-active --quiet "$RENEW_SERVICE"; then fail "证书正在续期，请稍后再更新。"; fi
if ! [ "$SCRIPT_DIR" -ef "$APP_DIR" ]; then
  install -m 0644 "$SCRIPT_DIR/dsh_pocket_relay.py" "$APP_DIR/dsh_pocket_relay.py"
  install -m 0755 "$SCRIPT_DIR/install.sh" "$APP_DIR/install.sh"
fi
printf '%s\n' "$PUBLIC_URL" > "$PUBLIC_CONFIG"
chmod 0644 "$PUBLIC_CONFIG"
publish_certificate
cat > "$UNIT_DIR/$RELAY_SERVICE" <<EOF
[Unit]
Description=DSH Pocket self-hosted relay (HTTPS ${PORT} / ACME HTTP 80)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${SERVICE_USER}
Group=${SERVICE_USER}
ExecStart=${VENV}/bin/python ${APP_DIR}/dsh_pocket_relay.py --listen 0.0.0.0:${PORT} --http-listen 0.0.0.0:80 --public-url ${PUBLIC_URL} --cert ${CFG}/tls/fullchain.pem --key ${CFG}/tls/privkey.pem --token-file ${CFG}/token --acme-root ${ACME_ROOT} --acquire-timeout 6
Restart=on-failure
RestartSec=2
TimeoutStopSec=8
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectControlGroups=true
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF
cat > "$UNIT_DIR/$RENEW_SERVICE" <<EOF
[Unit]
Description=Renew the IP certificate for dsh-pocket self-hosted access
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
Environment=PYTHONWARNINGS=ignore
ExecStart=${VENV}/bin/certbot renew --quiet --cert-name ${IP} --config-dir ${CERTBOT_DIR} --work-dir ${APP_DIR}/certbot-work --logs-dir ${APP_DIR}/certbot-logs
ExecStartPost=${APP_DIR}/install.sh --deploy-cert
EOF
cat > "$UNIT_DIR/$RENEW_TIMER" <<EOF
[Unit]
Description=Twice-daily renewal check for the dsh-pocket IP certificate

[Timer]
OnCalendar=*-*-* 00,12:17:00
RandomizedDelaySec=30m
Persistent=true

[Install]
WantedBy=timers.target
EOF
systemctl daemon-reload
restart_relay "$PORT" || fail "中继启动失败。"
systemctl enable "$RELAY_SERVICE"
systemctl enable --now "$RENEW_TIMER"
systemctl is-active --quiet "$RENEW_TIMER" || fail "证书续期定时器没有启动。"
rollback=0

echo "[6/6] 部署完成，下面是服务器配对信息："
show_pairing
echo "请保持云安全组和防火墙放行 TCP 80（证书续期）和 TCP ${PORT}。"
DSH_POCKET_INSTALL_PAYLOAD
  cat > "$bundle_dir/dsh_pocket_relay.py" <<'DSH_POCKET_RELAY_PAYLOAD'
#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""dsh-pocket 自建兼容中继：在独立 HTTPS/WSS 端口连接电脑 Pocket 并向手机提供公网入口。"""
from __future__ import annotations

import argparse
import asyncio
import hmac
import json
import logging
import re
import signal
import ssl
from pathlib import Path
from ipaddress import ip_address
from urllib.parse import urlsplit

from aiohttp import WSMsgType, web

LOG = logging.getLogger("dsh-pocket-relay")
AGENT_PATH = "/_dsh_pocket/agent"
ACME_PREFIX = "/.well-known/acme-challenge/"
MAX_BODY = 64 * 1024 * 1024
MAX_WS_MESSAGE = 32 * 1024 * 1024
MAX_PUBLIC_REQUESTS = 32
MAX_PUBLIC_REQUESTS_PER_IP = 16
MAX_AGENT_CONNECTIONS = 2 * MAX_PUBLIC_REQUESTS
HTTP_IDLE_TIMEOUT = 30
HTTP_UPLOAD_TIMEOUT = 300
WS_HANDSHAKE_TIMEOUT = 20
HOP_BY_HOP = {"connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "proxy-connection", "te", "trailer", "trailers", "transfer-encoding", "upgrade"}
WS_HANDSHAKE_SKIP = {"host", "sec-websocket-key", "sec-websocket-version", "sec-websocket-extensions", "sec-websocket-accept", "sec-websocket-protocol"}


class AgentClosed(Exception):
    """电脑端中继 WebSocket 已断开。"""


class AgentTimeout(Exception):
    """等待空闲电脑连接超时。"""


def parse_host_port(value: str) -> tuple[str, int]:
    """解析监听地址字符串。

    功能：把 host:port 或纯端口拆分为绑定地址和端口。
    Args: value - 命令行传入的监听地址，如 0.0.0.0:18444。
    Returns: (host, port) 元组。
    """
    host, sep, port_text = value.rpartition(":")
    if not sep:
        host, port_text = "0.0.0.0", value
    port = int(port_text)
    if not 1 <= port <= 65535:
        raise argparse.ArgumentTypeError("端口必须在 1-65535 之间")
    return host or "0.0.0.0", port


def load_token(path: str) -> str:
    """从文件中读取接入密钥。

    功能：去掉首尾空白并检查长度，避免配置成弱口令。
    Args: path - 密钥文件路径。
    Returns: 可用的接入密钥字符串。
    """
    token = Path(path).read_text(encoding="utf-8").strip()
    if len(token) < 32 or not re.fullmatch(r"[A-Za-z0-9_-]{32,256}", token):
        raise ValueError("接入密钥文件内容无效（长度至少 32 位的 base64url 字符）")
    return token


def parse_public_url(value: str) -> tuple[str, str]:
    """规范化并验证公网入口地址。

    功能：确认使用 HTTPS、带显式端口，且不携带路径/账号。
    Args: value - 命令行 public-url。
    Returns: (规范化后的 origin, 传给 Pocket 的安全 Host authority)。
    """
    u = urlsplit(value.strip())
    if u.scheme != "https" or not u.hostname or u.port == 0 or u.username or u.password or u.query or u.fragment or u.path not in ("", "/"):
        raise ValueError("public-url 必须是 HTTPS origin，例如 https://pocket.example.com:18444")
    if ":" in u.hostname or "." not in u.hostname or u.hostname.endswith((".local", ".localhost")):
        raise ValueError("public-url 仅接受 IPv4 或普通域名")
    try:
        address = ip_address(u.hostname)
    except ValueError:
        address = None
    if address is not None and (not address.is_global or address.is_multicast):
        raise ValueError("public-url 必须使用公网地址")
    authority = f"{u.hostname}:{u.port}" if u.port not in (None, 443) else u.hostname
    return f"https://{authority}", authority


def build_forward_headers(request: web.Request, websocket: bool) -> list[list[str]]:
    """构建发往电脑 Pocket 的 HTTP 头列表。

    功能：去掉逐跳头部和原 Host；WebSocket 握手头交给电脑端 ws 客户端重新生成，
    服务端最终会把 Host 固定写成公网 authority，避免 Host 头伪造绕过 Pocket 认证。
    Args: request - aiohttp 入站请求；websocket - 是否为 WebSocket 升级请求。
    Returns: [name, value] 字符串对列表。
    """
    connection = {name.strip().lower() for value in request.headers.getall("Connection", []) for name in value.split(",")}
    skip = HOP_BY_HOP | connection | {"host", "forwarded", "cf-connecting-ip"}
    if websocket:
        skip |= WS_HANDSHAKE_SKIP
    out = []
    for raw_name, raw_value in request.raw_headers:
        name = raw_name.decode("latin-1").lower()
        if name in skip or name.startswith("x-forwarded-"):
            continue
        out.append([raw_name.decode("latin-1"), raw_value.decode("latin-1")])
    out.append(["X-Forwarded-Proto", "https"])
    if request.remote:
        out.append(["CF-Connecting-IP", request.remote])  # 复用 Pocket 的可信来源 IP 字段。
    return out


class AgentConnection:
    """一条由电脑主动建立的 WSS 长连接；每条只承载一个电话/浏览器连接。"""

    def __init__(self, ws: web.WebSocketResponse):
        """保存 WSS 引用并初始化入站消息队列。

        Args: ws - 电脑端已升级的 aiohttp WebSocketResponse。
        Returns: 无。
        """
        self.ws = ws
        self.inbox: asyncio.Queue = asyncio.Queue(maxsize=128)
        self.queued_bytes = 0
        self.closed = False

    async def send_text(self, payload: dict) -> None:
        """向电脑发送 JSON 控制消息。

        功能：序列化并发送控制帧，连接已断开则转为 AgentClosed。
        Args: payload - 可 JSON 序列化的字典。
        Returns: 无；失败抛 AgentClosed。
        """
        if self.closed or self.ws.closed:
            raise AgentClosed()
        try:
            encoded = json.dumps(payload, ensure_ascii=False, separators=(",", ":"))
            await asyncio.wait_for(self.ws.send_str(encoded), HTTP_IDLE_TIMEOUT)
        except Exception as exc:
            self.closed = True
            raise AgentClosed() from exc

    async def send_bytes(self, payload: bytes) -> None:
        """向电脑发送二进制数据块。

        功能：流式发送请求体或 WebSocket 消息，失败转为 AgentClosed。
        Args: payload - 非空字节串。
        Returns: 无；失败抛 AgentClosed。
        """
        if not payload:
            return
        if self.closed or self.ws.closed:
            raise AgentClosed()
        try:
            await asyncio.wait_for(self.ws.send_bytes(payload), HTTP_IDLE_TIMEOUT)
        except Exception as exc:
            self.closed = True
            raise AgentClosed() from exc

    async def recv(self):
        """取电脑发来的下一条消息。

        功能：等待入站队列中的文本或二进制帧；关闭时抛 AgentClosed。
        Args: 无。
        Returns: (kind, data) 元组，kind 为 text 或 binary。
        """
        if self.closed and self.inbox.empty():
            raise AgentClosed()
        item = await self.inbox.get()
        if item is None:
            raise AgentClosed()
        self.queued_bytes -= frame_size(item[1])
        return item

    async def close(self) -> None:
        """关闭当前电脑端连接并标记不可用。"""
        self.closed = True
        if not self.ws.closed:
            try:
                await self.ws.close(drain=False)
            except Exception:
                pass


# 计算帧在中继队列中占用的字节数。
def frame_size(data: str | bytes) -> int:
    """计算入站帧的 UTF-8 字节数。

    Args: data - 文本或二进制帧。
    Returns: 帧的字节数。
    """
    return len(data.encode("utf-8")) if isinstance(data, str) else len(data)  # 使用线上编码统计。


class RelayHub:
    """维护电脑端预先建立的空闲 WSS 池，并把浏览器连接一对一交给它们。"""

    def __init__(self, token: str, acquire_timeout: float):
        """初始化中继连接池。

        Args: token - 共享接入密钥；acquire_timeout - 等待电脑端空闲连接秒数。
        Returns: 无。
        """
        self.token = token
        self.idle: dict[AgentConnection, None] = {}
        self.idle_available = asyncio.Event()
        self.acquire_timeout = acquire_timeout
        self.connections: set[AgentConnection] = set()
        self.agent_handshakes = 0
        self.public_requests = 0
        self.public_requests_by_ip: dict[str, int] = {}

    def authorized(self, header: str | None) -> bool:
        """常量时间检查 Authorization: Bearer 接入密钥。"""
        expected = ("Bearer " + self.token).encode("utf-8")
        actual = (header or "").encode("utf-8")
        return hmac.compare_digest(actual, expected)

    async def attach(self, ws: web.WebSocketResponse) -> None:
        """接收电脑端连接并转发入站帧直到关闭。

        功能：把新连接放入空闲池；持续读入消息到 AgentConnection 队列供对应代理任务消费。
        Args: ws - 已认证并升级的电脑端 WebSocketResponse。
        Returns: 连接结束后的 None。
        """
        agent = AgentConnection(ws)
        self.connections.add(agent)
        self.idle[agent] = None
        self.idle_available.set()
        try:
            async for msg in ws:
                if msg.type in (WSMsgType.TEXT, WSMsgType.BINARY):
                    size = frame_size(msg.data)
                    if agent.inbox.full() or agent.queued_bytes + size > MAX_WS_MESSAGE + 1:
                        break
                    agent.inbox.put_nowait(("text" if msg.type == WSMsgType.TEXT else "binary", msg.data))
                    agent.queued_bytes += size
                elif msg.type == WSMsgType.ERROR:
                    break
        finally:
            agent.closed = True
            self.connections.discard(agent)
            self.idle.pop(agent, None)
            if not self.idle:
                self.idle_available.clear()
            if agent.inbox.empty():
                agent.inbox.put_nowait(None)

    async def close_all(self) -> None:
        """关闭所有电脑端 WSS 连接，供服务退出或重载时快速释放。"""
        current = list(self.connections)
        self.connections.clear()
        await asyncio.gather(*(agent.close() for agent in current))

    async def acquire(self) -> AgentConnection:
        """从池中取得一个仍然活着的电脑端连接，超时抛 AgentTimeout。"""
        loop = asyncio.get_running_loop()
        deadline = loop.time() + self.acquire_timeout
        while True:
            if self.idle:
                agent = next(iter(self.idle))
                del self.idle[agent]
                if not self.idle:
                    self.idle_available.clear()
                if not agent.closed and not agent.ws.closed:
                    return agent
            remaining = deadline - loop.time()
            if remaining <= 0:
                raise AgentTimeout()
            try:
                await asyncio.wait_for(self.idle_available.wait(), timeout=remaining)
            except asyncio.TimeoutError as exc:
                raise AgentTimeout() from exc


# 校验请求的 Host 与配置完全一致。
def has_expected_host(request: web.Request) -> bool:
    """仅接受提供了一个 Host 且匹配配置的请求。

    Args: request - aiohttp 入站请求。
    Returns: Host 匹配时返回 True。
    """
    hosts = request.headers.getall("Host", [])  # 保留重复字段以便拒绝歧义。
    return len(hosts) == 1 and hosts[0].lower() == request.app["public_host"].lower()  # 域名按大小写不敏感比较。


# 在代理改写头部前检查浏览器来源。
def browser_origin_allowed(request: web.Request, websocket: bool) -> bool:
    """限制 API、写请求及 WebSocket 的浏览器来源。

    Args: request - 已校验 Host 的请求；websocket - 是否为 WebSocket 升级。
    Returns: 来源可信或请求无需浏览器来源检查时返回 True。
    """
    api_request = request.path == "/api" or request.path.startswith("/api/")  # 覆盖 API 入口及其子路径。
    if not websocket and not api_request and request.method in {"GET", "HEAD"}:
        return True  # 允许从普通外部链接打开登录页面。
    fetch_site = request.headers.get("Sec-Fetch-Site", "").lower()
    origins = request.headers.getall("Origin", [])
    if fetch_site == "cross-site" or len(origins) > 1:
        return False  # 拒绝跨站浏览器请求及含歧义的来源字段。
    return not origins or origins[0].lower() == request.app["public_url"].lower()  # 兼容不带 Origin 的客户端。


async def agent_handler(request: web.Request) -> web.StreamResponse:
    """处理电脑端 WSS 连接（/_dsh_pocket/agent）。

    功能：先验证 Authorization: Bearer，再建立 WSS 并送入空闲连接池。
    Args: request - aiohttp 请求。
    Returns: WebSocket 握手响应或 Host 拒绝响应。
    """
    hub: RelayHub = request.app["hub"]
    if not has_expected_host(request):
        return web.Response(status=421, text="Misdirected Request")
    credentials = request.headers.getall("Authorization", [])
    if len(credentials) != 1 or not hub.authorized(credentials[0]):
        raise web.HTTPUnauthorized(text="unauthorized")
    if len(hub.connections) + hub.agent_handshakes >= MAX_AGENT_CONNECTIONS:
        raise web.HTTPServiceUnavailable(text="agent limit reached")
    ws = web.WebSocketResponse(heartbeat=20.0, timeout=3.0, compress=False, max_msg_size=MAX_WS_MESSAGE + 2)
    hub.agent_handshakes += 1  # 握手等待期间也占用电脑端连接名额。
    try:
        await ws.prepare(request)
    finally:
        hub.agent_handshakes -= 1
    await hub.attach(ws)
    return ws


async def proxy_http(request: web.Request) -> web.StreamResponse:
    """把普通 HTTP 请求经一条空闲电脑 WSS 转发到 Pocket 并流式写回响应。

    Args: request - 已验证 Host 的 aiohttp HTTP 请求。
    Returns: aiohttp 响应对象。
    """
    hub: RelayHub = request.app["hub"]
    public_host: str = request.app["public_host"]
    if request.content_length is not None and request.content_length > MAX_BODY:
        raise web.HTTPRequestEntityTooLarge(max_size=MAX_BODY, actual_size=request.content_length)
    try:
        agent = await hub.acquire()
    except AgentTimeout:
        return web.Response(status=503, text="电脑上的 dsh-pocket 当前离线，请先在电脑打开 DSH 并开启公网访问", content_type="text/plain")
    prepared = False
    try:
        await agent.send_text({"type": "http", "method": request.method, "path": request.raw_path, "headers": build_forward_headers(request, False), "host": public_host})
        received = 0
        loop = asyncio.get_running_loop()
        deadline = loop.time() + HTTP_UPLOAD_TIMEOUT
        while True:
            remaining = deadline - loop.time()
            if remaining <= 0:
                raise asyncio.TimeoutError()
            chunk = await asyncio.wait_for(request.content.read(65536), min(HTTP_IDLE_TIMEOUT, remaining))
            if not chunk:
                break
            received += len(chunk)
            if received > MAX_BODY:
                raise web.HTTPRequestEntityTooLarge(max_size=MAX_BODY, actual_size=received)
            await asyncio.wait_for(agent.send_bytes(chunk), max(0, deadline - loop.time()))
        await agent.send_text({"type": "http-end"})
        while True:
            kind, data = await asyncio.wait_for(agent.recv(), HTTP_IDLE_TIMEOUT)
            if kind == "binary":
                continue
            ctrl = json.loads(data)
            ctype = ctrl.get("type")
            if ctype == "error":
                return web.Response(status=502, text="无法连接电脑上的 dsh-pocket 代理", content_type="text/plain")
            if ctype == "http-response":
                break
        response = web.StreamResponse(status=int(ctrl["status"]))
        headers = ctrl.get("headers", [])
        connection = {name.strip().lower() for key, value in headers if key.lower() == "connection" for name in value.split(",")}
        for name, value in headers:
            if name.lower() in HOP_BY_HOP or name.lower() in connection:
                continue
            response.headers.add(name, value)
        # 保留同源登录表单的 Origin，同时阻止向外站发送 Referer。
        response.headers["Referrer-Policy"] = "same-origin"
        await response.prepare(request)
        prepared = True
        while True:
            kind, data = await agent.recv()
            if kind == "binary":
                await asyncio.wait_for(response.write(data), HTTP_IDLE_TIMEOUT)
                continue
            end = json.loads(data)
            if end.get("type") == "http-end":
                await asyncio.wait_for(response.write_eof(), HTTP_IDLE_TIMEOUT)
                break
            if end.get("type") == "error":
                LOG.warning("电脑端转发响应中断")
                if request.transport is not None:
                    request.transport.close()
                break
        return response
    except asyncio.TimeoutError:
        if not prepared:
            return web.Response(status=504, text="中继传输超时")
        if request.transport is not None:
            request.transport.close()
        return response
    except (AgentClosed, ConnectionError):
        if not prepared:
            return web.Response(status=502, text="电脑上的 dsh-pocket 中继连接已断开", content_type="text/plain")
        if request.transport is not None:
            request.transport.close()
        return response
    finally:
        await agent.close()


async def proxy_websocket(request: web.Request) -> web.StreamResponse:
    """把手机浏览器的 WebSocket 经电脑 WSS 转发到 Pocket 的上游 WebSocket。

    功能：等待电脑端确认上游 101 后再接受浏览器升级，随后双向转发消息帧。
    Args: request - 浏览器 WebSocket 升级请求。
    Returns: WebSocketResponse 或拒绝响应。
    """
    hub: RelayHub = request.app["hub"]
    public_host: str = request.app["public_host"]
    try:
        agent = await hub.acquire()
    except AgentTimeout:
        return web.Response(status=503, text="DSH Pocket 电脑端当前离线", content_type="text/plain")
    ws = None
    pump = None
    try:
        protocols_text = request.headers.get("Sec-WebSocket-Protocol", "")
        protocols = [p.strip() for p in protocols_text.split(",") if p.strip()]
        await agent.send_text({"type": "ws", "path": request.raw_path, "headers": build_forward_headers(request, True), "host": public_host, "protocols": protocols})
        kind, data = await asyncio.wait_for(agent.recv(), WS_HANDSHAKE_TIMEOUT)
        if kind != "text":
            raise AgentClosed()
        first = json.loads(data)
        if first.get("type") != "ws-open":
            return web.Response(status=int(first.get("status", 502)), text="上游 WebSocket 未接受连接", content_type="text/plain")
        upstream_protocol = first.get("protocol") or ""
        ws = web.WebSocketResponse(heartbeat=20.0, timeout=3.0, compress=False, max_msg_size=MAX_WS_MESSAGE, protocols=[upstream_protocol] if upstream_protocol else ())
        await ws.prepare(request)

        async def pump_browser() -> None:
            """读取浏览器 WebSocket 帧并加上类型字节转发给电脑；首字节 1=二进制、2=文本。"""
            try:
                async for msg in ws:
                    if msg.type == WSMsgType.BINARY:
                        await agent.send_bytes(b"\x01" + msg.data)
                    elif msg.type == WSMsgType.TEXT:
                        await agent.send_bytes(b"\x02" + msg.data.encode("utf-8"))
                    elif msg.type == WSMsgType.ERROR:
                        break
            except Exception:
                pass
            finally:
                try:
                    await agent.send_text({"type": "ws-client-close"})
                except Exception:
                    pass

        pump = asyncio.create_task(pump_browser())
        while True:
            kind, data = await agent.recv()
            if kind == "binary":
                if not data:
                    continue
                if data[0] == 1:
                    await asyncio.wait_for(ws.send_bytes(data[1:]), HTTP_IDLE_TIMEOUT)
                elif data[0] == 2:
                    await asyncio.wait_for(ws.send_str(data[1:].decode("utf-8")), HTTP_IDLE_TIMEOUT)
            else:
                ctrl = json.loads(data)
                if ctrl.get("type") in ("ws-close", "ws-upstream-close", "error"):
                    await ws.close()
                    break
        return ws
    except asyncio.TimeoutError:
        if ws is None:
            return web.Response(status=504, text="中继等待电脑响应超时")
        await ws.close(drain=False)
        return ws
    except (AgentClosed, ConnectionError):
        if ws is None:
            return web.Response(status=502, text="电脑上的 dsh-pocket 中继连接已断开", content_type="text/plain")
        await ws.close()
        return ws
    finally:
        if pump is not None:
            pump.cancel()
            await asyncio.gather(pump, return_exceptions=True)
        await agent.close()


async def public_handler(request: web.Request) -> web.StreamResponse:
    """处理 18444 端口的手机/浏览器入口。

    功能：只接受 Host 等于公网 authority 的请求；WebSocket 升级与非 WebSocket 分流。
    Args: request - aiohttp 请求。
    Returns: 响应。
    """
    if not has_expected_host(request):
        return web.Response(status=421, text="Misdirected Request")
    websocket = request.headers.get("Upgrade", "").lower() == "websocket"
    if not browser_origin_allowed(request, websocket):
        raise web.HTTPForbidden(text="cross-origin request denied")
    hub: RelayHub = request.app["hub"]
    if hub.public_requests >= MAX_PUBLIC_REQUESTS:
        raise web.HTTPServiceUnavailable(text="relay busy")
    peer = request.remote or ""  # 只使用直接 TCP 对端地址，不采信浏览器转发头。
    peer_requests = hub.public_requests_by_ip.get(peer, 0)
    if peer_requests >= MAX_PUBLIC_REQUESTS_PER_IP:
        raise web.HTTPTooManyRequests(text="too many concurrent connections")
    hub.public_requests += 1
    hub.public_requests_by_ip[peer] = peer_requests + 1
    try:
        if websocket:
            return await proxy_websocket(request)
        return await proxy_http(request)
    finally:
        hub.public_requests -= 1
        remaining = hub.public_requests_by_ip[peer] - 1
        if remaining:
            hub.public_requests_by_ip[peer] = remaining
        else:
            del hub.public_requests_by_ip[peer]


async def acme_challenge(request: web.Request) -> web.StreamResponse:
    """在 80 端口提供 Certbot webroot 写入的 HTTP-01 校验文件。"""
    name = request.match_info.get("name", "")
    if not re.fullmatch(r"[A-Za-z0-9_-]{22,256}", name):
        raise web.HTTPNotFound()
    target = Path(request.app["acme_root"]) / ".well-known" / "acme-challenge" / name
    if target.is_symlink() or not target.is_file():
        raise web.HTTPNotFound()
    try:
        with target.open("rb") as challenge_file:
            payload = challenge_file.read(513)
    except OSError as exc:
        raise web.HTTPNotFound() from exc
    if not payload or len(payload) > 512:
        raise web.HTTPNotFound()
    return web.Response(body=payload, content_type="text/plain", headers={"Cache-Control": "no-store"})


def build_https_app(hub: RelayHub, public_url: str, public_host: str) -> web.Application:
    """创建独立端口上的 aiohttp 应用。"""
    app = web.Application(client_max_size=MAX_BODY, handler_args={"auto_decompress": False})
    app["hub"] = hub
    app["public_host"] = public_host
    app["public_url"] = public_url
    app.router.add_get(AGENT_PATH, agent_handler)
    app.router.add_route("*", "/{tail:.*}", public_handler)
    return app


# 创建只提供 HTTP-01 校验文件的应用。
def build_http_app(acme_root: str) -> web.Application:
    """创建 HTTP-01 文件入口。

    Args: acme_root - Certbot webroot 目录。
    Returns: 仅注册了 ACME 路由的 aiohttp 应用。
    """
    app = web.Application()
    app["acme_root"] = acme_root
    app.router.add_get(ACME_PREFIX + "{name}", acme_challenge)
    return app


async def run_relay(args: argparse.Namespace) -> None:
    """启动 HTTPS 中继端口与可选 HTTP-01 端口，并等待退出信号。"""
    token = load_token(args.token_file)
    public_url, public_host = parse_public_url(args.public_url)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.minimum_version = ssl.TLSVersion.TLSv1_2
    tls.load_cert_chain(certfile=args.cert, keyfile=args.key)
    tls.set_alpn_protocols(["http/1.1"])
    listen_host, listen_port = parse_host_port(args.listen)
    hub = RelayHub(token, args.acquire_timeout)
    https_app = build_https_app(hub, public_url, public_host)
    runner = web.AppRunner(https_app, access_log=None, handler_cancellation=True)
    await runner.setup()
    site = web.TCPSite(runner, listen_host, listen_port, ssl_context=tls)
    await site.start()
    runner_http = None
    if args.http_listen:
        http_host, http_port = parse_host_port(args.http_listen)
        http_app = build_http_app(args.acme_root)
        runner_http = web.AppRunner(http_app, access_log=None, handler_cancellation=True)
        await runner_http.setup()
        await web.TCPSite(runner_http, http_host, http_port).start()
    LOG.info("dsh-pocket relay listening on %s:%d, public=%s, http80=%s", listen_host, listen_port, public_url, bool(runner_http))
    stop = asyncio.Event()
    loop = asyncio.get_running_loop()
    for sig in (signal.SIGTERM, signal.SIGINT):
        try:
            loop.add_signal_handler(sig, stop.set)
        except NotImplementedError:
            pass
    try:
        await stop.wait()
    finally:
        await hub.close_all()
        if runner_http is not None:
            await runner_http.cleanup()
        await runner.cleanup()


def main() -> None:
    """命令行入口：解析配置并启动中继。"""
    parser = argparse.ArgumentParser(description="dsh-pocket self-hosted relay")
    parser.add_argument("--listen", default="0.0.0.0:18444", help="HTTPS/WSS 监听地址（0.0.0.0:18444）")
    parser.add_argument("--http-listen", default="", help="HTTP-01 监听地址，例如 0.0.0.0:80，默认禁用")
    parser.add_argument("--acme-only", action="store_true", help="首次签发证书时只启动 HTTP-01 入口")
    parser.add_argument("--public-url", help="手机访问的 HTTPS origin，例如 https://203.0.113.10:18444")
    parser.add_argument("--cert", help="TLS 证书 PEM（叶子证书+中间证书）")
    parser.add_argument("--key", help="TLS 私钥 PEM")
    parser.add_argument("--token-file", help="电脑端接入密钥文件（只读）")
    parser.add_argument("--acme-root", default="/var/www/dsh-pocket-acme", help="Certbot webroot 目录")
    parser.add_argument("--acquire-timeout", type=float, default=6.0, help="等待电脑端空闲 WSS 的秒数")
    args = parser.parse_args()
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
    if args.acme_only:
        if not args.http_listen:
            parser.error("--acme-only 需要指定 --http-listen")
        host, port = parse_host_port(args.http_listen)  # 证书首次签发时只监听校验入口。
        web.run_app(build_http_app(args.acme_root), host=host, port=port, access_log=None, handler_cancellation=True)
        return
    if not all((args.public_url, args.cert, args.key, args.token_file)):
        parser.error("运行 HTTPS 中继需要 --public-url、--cert、--key 和 --token-file")
    asyncio.run(run_relay(args))


if __name__ == "__main__":
    main()
DSH_POCKET_RELAY_PAYLOAD
  bash "$bundle_dir/install.sh" "$@"
)
