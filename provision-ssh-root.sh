#!/usr/bin/env bash
#
# provision-ssh-root.sh
# -----------------------------------------------------------------------------
# 云主机初始化：开启 root 的 SSH 登录，并注册为 systemd 开机自启服务。
#
# 适用场景：你自己拥有/有权管理的云主机、黄金镜像、批量部署。
# 行为完全透明、可审计：所有改动都写在明处，可随时查看 / 回滚。
#
# 用法：
#   sudo ./provision-ssh-root.sh install      # 安装并设置开机自启
#   sudo ./provision-ssh-root.sh apply        # 只应用一次配置（不装自启）
#   sudo ./provision-ssh-root.sh uninstall    # 移除开机自启服务
#
# 可通过环境变量配置（推荐用公钥，不要开密码登录）：
#   ROOT_AUTHORIZED_KEY="ssh-ed25519 AAAA... user@host"   # 注入 root 的公钥
#   ALLOW_PASSWORD_AUTH=0                                   # 1=允许密码登录(不推荐)
#   ROOT_PASSWORD=""                                        # 仅 ALLOW_PASSWORD_AUTH=1 时生效
# -----------------------------------------------------------------------------
set -euo pipefail

SERVICE_NAME="provision-ssh-root"
SCRIPT_INSTALL_PATH="/usr/local/sbin/provision-ssh-root.sh"
SERVICE_PATH="/etc/systemd/system/${SERVICE_NAME}.service"
SSHD_DROPIN_DIR="/etc/ssh/sshd_config.d"
SSHD_DROPIN="${SSHD_DROPIN_DIR}/99-provision-root.conf"

# ----- 可配置项（环境变量覆盖）-----
ROOT_AUTHORIZED_KEY="${ROOT_AUTHORIZED_KEY:-}"
ALLOW_PASSWORD_AUTH="${ALLOW_PASSWORD_AUTH:-0}"
ROOT_PASSWORD="${ROOT_PASSWORD:-}"

log() { echo "[$(date '+%F %T')] $*"; }

require_root() {
  if [[ "$(id -u)" -ne 0 ]]; then
    echo "错误：需要 root 权限运行（请用 sudo）。" >&2
    exit 1
  fi
}

restart_sshd() {
  # 不同发行版服务名不同：sshd / ssh
  if systemctl list-unit-files | grep -q '^sshd\.service'; then
    systemctl restart sshd
  elif systemctl list-unit-files | grep -q '^ssh\.service'; then
    systemctl restart ssh
  else
    log "警告：未找到 sshd/ssh 服务，请手动重启 SSH 服务。"
  fi
}

apply_config() {
  log "开始应用 SSH root 登录配置..."

  # 1) 确保 root 账户可登录（部分云镜像默认锁定 root）
  if passwd -S root 2>/dev/null | grep -qE ' L '; then
    log "root 账户被锁定，解锁中..."
    passwd -u root || true
  fi

  # 2) 注入 root 公钥（推荐方式）
  if [[ -n "$ROOT_AUTHORIZED_KEY" ]]; then
    log "注入 root 公钥到 /root/.ssh/authorized_keys ..."
    install -d -m 700 /root/.ssh
    touch /root/.ssh/authorized_keys
    chmod 600 /root/.ssh/authorized_keys
    if ! grep -qxF "$ROOT_AUTHORIZED_KEY" /root/.ssh/authorized_keys; then
      echo "$ROOT_AUTHORIZED_KEY" >> /root/.ssh/authorized_keys
    fi
  fi

  # 3) 可选：设置 root 密码（默认关闭，不推荐）
  if [[ "$ALLOW_PASSWORD_AUTH" == "1" && -n "$ROOT_PASSWORD" ]]; then
    log "设置 root 密码（已启用密码登录，注意安全风险）..."
    echo "root:${ROOT_PASSWORD}" | chpasswd
  fi

  # 4) 写 sshd drop-in 配置（优先于主配置，便于回滚：删文件即可）
  mkdir -p "$SSHD_DROPIN_DIR"
  if [[ "$ALLOW_PASSWORD_AUTH" == "1" ]]; then
    PERMIT_ROOT="yes"
    PASSWD_AUTH="yes"
  else
    # 只允许公钥登录 root
    PERMIT_ROOT="prohibit-password"
    PASSWD_AUTH="no"
  fi

  cat > "$SSHD_DROPIN" <<EOF
# Managed by ${SERVICE_NAME}. 删除本文件并重启 sshd 即可回滚。
PermitRootLogin ${PERMIT_ROOT}
PubkeyAuthentication yes
PasswordAuthentication ${PASSWD_AUTH}
EOF
  chmod 644 "$SSHD_DROPIN"

  # 5) 校验配置并重启
  if sshd -t; then
    restart_sshd
    log "SSH 配置已生效（PermitRootLogin=${PERMIT_ROOT}, PasswordAuthentication=${PASSWD_AUTH}）。"
  else
    log "错误：sshd 配置校验失败，已保留文件但未重启，请检查 ${SSHD_DROPIN}。"
    exit 1
  fi
}

install_service() {
  require_root

  # 把自身复制到系统目录，供开机自启调用
  log "安装脚本到 ${SCRIPT_INSTALL_PATH} ..."
  install -m 755 "$0" "$SCRIPT_INSTALL_PATH"

  # 生成 systemd 服务：开机执行一次 apply，确保配置持久生效
  log "写入 systemd 服务 ${SERVICE_PATH} ..."
  cat > "$SERVICE_PATH" <<EOF
[Unit]
Description=Provision SSH root login on boot
After=network.target sshd.service
Wants=network.target

[Service]
Type=oneshot
RemainAfterExit=yes
Environment=ROOT_AUTHORIZED_KEY=${ROOT_AUTHORIZED_KEY}
Environment=ALLOW_PASSWORD_AUTH=${ALLOW_PASSWORD_AUTH}
Environment=ROOT_PASSWORD=${ROOT_PASSWORD}
ExecStart=${SCRIPT_INSTALL_PATH} apply

[Install]
WantedBy=multi-user.target
EOF
  chmod 644 "$SERVICE_PATH"

  systemctl daemon-reload
  systemctl enable "${SERVICE_NAME}.service"

  # 立即应用一次
  apply_config

  log "完成。开机自启已启用：systemctl status ${SERVICE_NAME}"
}

uninstall_service() {
  require_root
  log "移除开机自启服务..."
  systemctl disable "${SERVICE_NAME}.service" 2>/dev/null || true
  rm -f "$SERVICE_PATH"
  systemctl daemon-reload
  rm -f "$SCRIPT_INSTALL_PATH"
  log "已移除服务与脚本。注意：SSH 配置 ${SSHD_DROPIN} 未自动删除。"
  log "如需回滚 SSH 配置：rm ${SSHD_DROPIN} && systemctl restart sshd"
}

main() {
  case "${1:-}" in
    install)   install_service ;;
    apply)     require_root; apply_config ;;
    uninstall) uninstall_service ;;
    *)
      echo "用法: sudo $0 {install|apply|uninstall}" >&2
      exit 1
      ;;
  esac
}

main "$@"
