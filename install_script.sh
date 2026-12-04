#!/usr/bin/env bash
PATH=/bin:/sbin:/usr/bin:/usr/sbin:/usr/local/bin:/usr/local/sbin:~/bin
export PATH

# Keep the original one-command entry compatible, including source <(curl ...).
if [[ "${XWARP_SOURCE_ONLY:-0}" != "1" ]]; then
  if public_bootstrap=$(curl -fsSL --retry 3 https://raw.githubusercontent.com/howellxuKing/xwarp-install/main/bootstrap.sh) && [[ -n "$public_bootstrap" ]]; then
    bash -c "$public_bootstrap"
    public_result=$?
  else
    echo "无法下载安装入口，请检查服务器网络后重试。" >&2
    public_result=1
  fi
  return "$public_result" 2>/dev/null || exit "$public_result"
fi

# Release tools: Debian/Ubuntu x86_64, Python 3, Docker, systemd
# Version: v2.5.12
# Description: One click Install XWarp server
# Author: jonssonyan <https://jonssonyan.com>
# Github: https://github.com/trojanpanel/install-script


XWARP_INSTALL_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
normalize_menu_choice() {
  local choice="$1"
  choice="${choice//$'\r'/}"
  choice="${choice//０/0}"; choice="${choice//１/1}"; choice="${choice//２/2}"
  choice="${choice//３/3}"; choice="${choice//４/4}"; choice="${choice//５/5}"
  choice="${choice//６/6}"; choice="${choice//７/7}"; choice="${choice//８/8}"; choice="${choice//９/9}"
  choice="${choice//[[:space:]]/}"
  printf '%s' "$choice"
}
read_menu_choice() {
  local target="$1" prompt="$2" minimum="$3" maximum="$4" choice
  while read -r -p "$prompt" choice; do
    choice="$(normalize_menu_choice "$choice")"
    if [[ "$choice" =~ ^[0-9]{1,2}$ ]] && (( 10#$choice >= minimum && 10#$choice <= maximum )); then
      printf -v "$target" '%s' "$((10#$choice))"
      return 0
    fi
    echo "选项无效，请输入 ${minimum} 到 ${maximum} 之间的数字。" >&2
  done
  return 1
}

# ---------------------------------------------------------------------------
# Installation credentials
#
# The database passwords are generated once and kept in a private file, so the
# backend, the core and any later repair all use the same value. A mismatch
# shows up as "the panel logs in but every node is offline", the hardest
# failure to diagnose, so no path is allowed to ask for them twice.
# ---------------------------------------------------------------------------
XWARP_INSTALL_ENV="${XWARP_INSTALL_ENV:-/opt/xwarp/install.env}"
XWARP_AUTO="${XWARP_AUTO:-0}"
XWARP_AUTO_DONE=0

random_secret() {
  local value=""
  if command -v openssl >/dev/null 2>&1; then
    value="$(openssl rand -base64 48 2>/dev/null | tr -dc 'A-Za-z0-9' | head -c 24)"
  fi
  if [[ -z "$value" ]]; then
    value="$(head -c 64 /dev/urandom | tr -dc 'A-Za-z0-9' | head -c 24)"
  fi
  printf '%s' "$value"
}

load_install_env() {
  [[ -f "$XWARP_INSTALL_ENV" ]] || return 1
  local saved_domain="${domain-}"
  # shellcheck disable=SC1090
  . "$XWARP_INSTALL_ENV"
  # The stored domain must never silently replace an answer the operator is
  # about to type; only the passwords and the port are reused.
  domain="$saved_domain"
  [[ -n "${mariadb_pas:-}" && -n "${redis_pass:-}" ]] || return 1
  return 0
}

save_install_env() {
  install -d -m 700 "$(dirname "$XWARP_INSTALL_ENV")"
  (
    umask 077
    cat >"$XWARP_INSTALL_ENV" <<EOF
# XWarp installation credentials. Keep this file private: it is required to
# repair, restore or migrate this server.
mariadb_user=${mariadb_user:-root}
mariadb_pas=${mariadb_pas}
redis_pass=${redis_pass}
domain=${domain}
created=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF
  )
  chmod 600 "$XWARP_INSTALL_ENV"
}

# ask <variable> <prompt> <default>
# Manual mode always prompts, exactly like before. Auto mode takes the current
# value or the default without ever touching the keyboard.
ask() {
  local varname="$1" prompt="$2" default="$3" value=""
  if [[ "${XWARP_AUTO}" == "1" ]]; then
    value="${!varname-}"
    [[ -n "$value" ]] || value="$default"
    printf -v "$varname" '%s' "$value"
    return 0
  fi
  read -r -p "$prompt" value
  [[ -z "$value" ]] && value="${!varname-}"
  [[ -z "$value" ]] && value="$default"
  printf -v "$varname" '%s' "$value"
}

# ask_required <variable> <prompt> [error message]
# Passwords only prompt when nothing was supplied by install.env or auto mode.
ask_required() {
  local varname="$1" prompt="$2" message="${3:-密码不能为空}" value=""
  if [[ -n "${!varname-}" ]]; then
    return 0
  fi
  while read -r -p "$prompt" value; do
    if [[ -z "$value" ]]; then
      echo_content red "$message"
    else
      printf -v "$varname" '%s' "$value"
      return 0
    fi
  done
  return 1
}

security_tool() {
  [[ -f "$XWARP_INSTALL_DIR/tools/$1" ]] || { echo "请先克隆完整的私有安装仓库。" >&2; return 1; }
  local tool="$1"; shift
  case "$tool" in
    panel_port.py)
      flock --nonblock /run/xwarp-maintenance.lock python3 "$XWARP_INSTALL_DIR/tools/$tool" "$@"
      return $?
      ;;
    public_surface.py)
      if [[ "${1:-}" != "--apply" ]]; then
        python3 "$XWARP_INSTALL_DIR/tools/$tool" "$@"
        return $?
      fi
      ;&
    snapshot.py|upgrade.py)
      # A client can reach SSH through the very core that this task stops.
      # systemd owns the worker so a disconnected terminal cannot kill recovery.
      command -v systemd-run >/dev/null && command -v flock >/dev/null || { echo "持久维护需要 systemd-run 和 flock；未停止任何服务。" >&2; return 1; }
      stage_security_runtime || return 1
      local task_unit="xwarp-maintenance-$(date -u +%Y%m%dT%H%M%S)-$$-$RANDOM"
      local task_log_dir="${XWARP_MAINTENANCE_LOG_DIR:-/root/xwarp-maintenance}"
      install -d -m 700 "$task_log_dir" || return 1
      local task_log="$task_log_dir/$task_unit.log" task_result=0
      (umask 077; : > "$task_log") || return 1
      local -a task_env=()
      [[ -z "${DOCKER_CONFIG:-}" ]] || task_env+=("--setenv=DOCKER_CONFIG=$DOCKER_CONFIG")
      echo "维护任务：${task_unit}。SSH 断开后任务会继续；日志：${task_log}" >&2
      systemd-run --quiet --wait --collect --service-type=exec --unit="$task_unit" "${task_env[@]}" \
        "--property=StandardOutput=append:$task_log" "--property=StandardError=append:$task_log" \
        flock --nonblock /run/xwarp-maintenance.lock python3 "/opt/xwarp-install/tools/$tool" "$@" </dev/null || task_result=$?
      if (( task_result == 0 )); then cat "$task_log"; else cat "$task_log" >&2; fi
      return "$task_result"
      ;;
  esac
  python3 "$XWARP_INSTALL_DIR/tools/$tool" "$@"
}
pull_immutable_image() {
  docker pull "$1" || return 1
  XWARP_PINNED_IMAGE="$(docker image inspect "$1" --format '{{index .RepoDigests 0}}')" || return 1
  [[ "$XWARP_PINNED_IMAGE" =~ ^[a-z0-9./_:-]+@sha256:[a-f0-9]{64}$ ]] || { echo "镜像没有仓库摘要，已拒绝使用可变的容器引用。" >&2; return 1; }
}
stage_security_runtime() {
  [[ -d "$XWARP_INSTALL_DIR/tools" && -d "$XWARP_INSTALL_DIR/systemd" ]] || { echo "请使用完整的私有仓库检出。" >&2; return 1; }
  if [[ "$XWARP_INSTALL_DIR" != /opt/xwarp-install ]]; then
    install -d -m 755 /opt/xwarp-install/tools /opt/xwarp-install/systemd
    cp "$XWARP_INSTALL_DIR"/tools/*.py /opt/xwarp-install/tools/
    cp "$XWARP_INSTALL_DIR"/systemd/* /opt/xwarp-install/systemd/
  fi
}
protect_new_core() {
  local -a args=(--apply --ports "$trojan_panel_core_port,$grpc_port")
  [[ -n "${XWARP_CORE_ALLOW:-}" ]] && args+=(--allow "$XWARP_CORE_ALLOW")
  stage_security_runtime || return 1
  security_tool firewall.py "${args[@]}" || return 1
  umask 077
  printf 'XWARP_CORE_FIREWALL_ARGS=--ports %s%s\n' "$trojan_panel_core_port,$grpc_port" "${XWARP_CORE_ALLOW:+ --allow $XWARP_CORE_ALLOW}" > /etc/xwarp-core-firewall.env
  cp "$XWARP_INSTALL_DIR/systemd/xwarp-core-firewall.service" /etc/systemd/system/
  systemctl daemon-reload
  systemctl enable xwarp-core-firewall.service
}

show_panel_access() {
  if [[ -f /tpdata/trojan-panel/config/gateway.json ]] && python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get("panel_domain") else 1)' /tpdata/trojan-panel/config/gateway.json; then
    # Print only to the installer's terminal, never to a maintenance worker log.
    security_tool panel_access.py "$@"
  elif [[ -f "${UI_NGINX_CONFIG:-/nonexistent}" ]] && grep -Eq '^\s*server_name\s+[^; ]+;' "${UI_NGINX_CONFIG}" && ! grep -Eq '^\s*server_name\s+localhost;' "${UI_NGINX_CONFIG}"; then
    security_tool panel_access.py --legacy-config "${UI_NGINX_CONFIG}" "$@"
  elif [[ -n "${https_flag:-}" && -n "${domain_or_ip:-}" && -n "${trojan_panel_ui_port:-}" ]]; then
    echo_content yellow "Web 管理面板地址：${https_flag}://${domain_or_ip}:${trojan_panel_ui_port}"
    security_tool panel_access.py --credentials-only "$@"
  fi
}
reviewed_upgrade() {
  local kind="$1" digest kind_label="$1"
  case "$kind" in
    backend) digest="${XWARP_BACKEND_IMAGE:-}"; kind_label="后端" ;;
    ui) digest="${XWARP_UI_IMAGE:-}"; kind_label="前端" ;;
    core) digest="${XWARP_CORE_IMAGE:-}"; kind_label="核心" ;;
  esac
  if [[ -z "$digest" ]]; then
    read -r -p "已审核的 ${kind_label} 镜像 repository@sha256 摘要：" digest || return 1
  fi
  security_tool upgrade.py "--${kind}-image" "$digest" --apply || return 1
  [[ "$kind" != ui ]] || show_panel_access --existing
}
secure_gateway() {
  local panel_domain panel_port subscription_port certificate private_key entry_mode knock_enabled
  read -r -p "面板/订阅域名：" panel_domain
  read -r -p "证书绝对路径：" certificate
  read -r -p "私钥绝对路径：" private_key
  read -r -p "面板 HTTPS 端口（留空：模式 1 自动随机 49152-65535；否则保留已安装端口）：" panel_port
  read -r -p "订阅 HTTPS 端口（默认 443）：" subscription_port
  read -r -p "面板入口：1=简洁域名:端口，2=随机路径 + 密钥（留空：保留现有设置，新安装使用 1）：" entry_mode || return 1
  [[ -z "$entry_mode" || "$entry_mode" == 1 || "$entry_mode" == 2 ]] || { echo "入口模式无效。" >&2; return 1; }
  read_menu_choice knock_enabled "是否生成可选的 IP 门禁端点？0=否 1=是：" 0 1 || return 1
  local -a args=(--panel-domain "$panel_domain" --certificate "$certificate" --private-key "$private_key" --subscription-port "${subscription_port:-443}")
  if [[ -z "$panel_port" && "$entry_mode" == 1 ]]; then
    args+=(--random-port)
  elif [[ -z "$panel_port" && ! -f /tpdata/trojan-panel/config/gateway.json && -f "${UI_NGINX_CONFIG}" ]]; then
    panel_port=$(python3 -c 'import re,sys; s=open(sys.argv[1]).read(); p=set(re.findall(r"(?m)^\s*listen\s+(?:\[::\]:)?(\d+)",s)); print(p.pop() if len(p)==1 else "")' "${UI_NGINX_CONFIG}") || return 1
  fi
  [[ -z "$panel_port" ]] || args+=(--panel-port "$panel_port")
  if [[ -s ${CADDY_CONFIG} ]] && { [[ ! -f ${UI_NGINX_CONFIG} ]] || ! grep -Eq '^[[:space:]]*listen[[:space:]]+(\[::\]:)?443([^0-9]|$)' "${UI_NGINX_CONFIG}"; }; then
    args+=(--public-frontend caddy)
  fi
  if [[ "$entry_mode" == 1 || ( -z "$entry_mode" && ! -f /tpdata/trojan-panel/config/gateway.json ) ]]; then
    args+=(--simple-panel)
  elif [[ "$entry_mode" == 2 ]]; then
    args+=(--entry-key)
  fi
  [[ "$knock_enabled" == 1 ]] && args+=(--knock)
  docker inspect trojan-panel-ui --format '{{range .Mounts}}{{println .Destination}}{{end}}' | grep -qx '/etc/nginx/conf.d' || { echo "配置网关前，请先将 UI 容器升级为目录挂载。" >&2; return 1; }
  local gateway_snapshot
  gateway_snapshot="$(security_tool snapshot.py backup --quiesce)" || return 1
  security_tool gateway.py "${args[@]}" || { security_tool snapshot.py restore "$gateway_snapshot" --confirm "$(basename "$gateway_snapshot")"; return 1; }
  if ! docker exec trojan-panel-ui nginx -t; then
    echo "生成的配置未通过校验，正在恢复变更前的快照。" >&2
    security_tool snapshot.py restore "$gateway_snapshot" --confirm "$(basename "$gateway_snapshot")"
    return 1
  fi
  docker exec trojan-panel-ui nginx -s reload || return 1
  # Proxy first. subscription_base is written only if 443 then answers the allowlist.
  security_tool public_surface.py --apply --domain "$panel_domain" || echo "公开 443 站点未完成。面板端口未更改，也未写入 subscription_base。" >&2
  show_panel_access
}
install_security_units() {
  [[ -d "$XWARP_INSTALL_DIR/systemd" ]] || return 1
  [[ "$XWARP_INSTALL_DIR" == /opt/xwarp-install ]] || { echo "请先将完整检出放到 /opt/xwarp-install。" >&2; return 1; }
  case "$1" in
    timers) cp "$XWARP_INSTALL_DIR"/systemd/xwarp-health.* "$XWARP_INSTALL_DIR"/systemd/xwarp-certificates.* /etc/systemd/system/
            systemctl daemon-reload; systemctl enable --now xwarp-health.timer xwarp-certificates.timer ;;
    knock) [[ -f /etc/systemd/system/xwarp-core-firewall.service ]] || { echo "请先使用菜单 29 配置持久管理策略。" >&2; return 1; }
           systemctl enable xwarp-core-firewall.service
           cp "$XWARP_INSTALL_DIR/systemd/xwarp-knock.service" /etc/systemd/system/
           systemctl daemon-reload; systemctl enable --now xwarp-knock.service ;;
  esac
}

init_var() {
  ECHO_TYPE="echo -e"

  package_manager=""
  release=""
  get_arch=""
  can_google=0

  # Docker
  DOCKER_MIRROR='"https://hub-mirror.c.163.com","https://ccr.ccs.tencentyun.com","https://mirror.baidubce.com","https://dockerproxy.com"'

  # Project directory
  TP_DATA="/tpdata/"

  STATIC_HTML="https://github.com/trojanpanel/install-script/releases/download/v1.0/html.tar.gz"

  # Web
  WEB_PATH="/tpdata/web/"

  # Cert
  CERT_PATH="/tpdata/cert/"
  DOMAIN_FILE="/tpdata/domain.lock"
  domain=""
  crt_path=""
  key_path=""

  # Caddy2
  CADDY_DATA="/tpdata/caddy/"
  CADDY_CONFIG="${CADDY_DATA}config.json"
  CADDY_LOG="${CADDY_DATA}logs/"
  CADDY_CERT_DIR="${CERT_PATH}certificates/acme-v02.api.letsencrypt.org-directory/"
  caddy_port=80
  caddy_remote_port=8863
  your_email=""
  ssl_option=1
  ssl_module_type=1
  ssl_module="acme"

  # Nginx
  NGINX_DATA="/tpdata/nginx/"
  NGINX_CONFIG="${NGINX_DATA}default.conf"
  nginx_port=80
  nginx_remote_port=8863
  nginx_https=1

  # MariaDB
  MARIA_DATA="/tpdata/mariadb/"
  mariadb_ip="127.0.0.1"
  mariadb_bind="${XWARP_MARIADB_BIND:-127.0.0.1}"
  mariadb_port=9507
  mariadb_user="root"
  mariadb_pas=""

  # Redis
  REDIS_DATA="/tpdata/redis/"
  redis_host="127.0.0.1"
  redis_bind="${XWARP_REDIS_BIND:-127.0.0.1}"
  redis_port=6378
  redis_pass=""

  # XWarp Frontend
  TROJAN_PANEL_UI_DATA="/tpdata/trojan-panel-ui/"
  # Nginx
  UI_NGINX_DATA="${TROJAN_PANEL_UI_DATA}nginx/"
  UI_NGINX_CONFIG="${UI_NGINX_DATA}default.conf"
  trojan_panel_ui_port=""
  ui_https=1
  trojan_panel_ip="127.0.0.1"
  trojan_panel_server_port=8081

  # XWarp Backend
  TROJAN_PANEL_DATA="/tpdata/trojan-panel/"
  TROJAN_PANEL_WEBFILE="${TROJAN_PANEL_DATA}webfile/"
  TROJAN_PANEL_LOGS="${TROJAN_PANEL_DATA}logs/"
  TROJAN_PANEL_CONFIG="${TROJAN_PANEL_DATA}config/"
  trojan_panel_config_path="${TROJAN_PANEL_DATA}config/config.ini"
  trojan_panel_port=8081

  # XWarp Core
  TROJAN_PANEL_CORE_DATA="/tpdata/trojan-panel-core/"
  TROJAN_PANEL_CORE_LOGS="${TROJAN_PANEL_CORE_DATA}logs/"
  TROJAN_PANEL_CORE_CONFIG="${TROJAN_PANEL_CORE_DATA}config/"
  trojan_panel_core_config_path="${TROJAN_PANEL_CORE_DATA}config/config.ini"
  database="trojan_panel_db"
  account_table="account"
  grpc_port=8100
  trojan_panel_core_port=8082

  # Version
  trojan_panel_ui_current_version=""
  trojan_panel_ui_latest_version="v2.4.8"
  trojan_panel_current_version=""
  trojan_panel_latest_version="v2.5.12"
  trojan_panel_core_current_version=""
  trojan_panel_core_latest_version="v2.3.1"

  # SQL
  sql_215="alter table account change validity_period preset_expire int unsigned default 0 not null comment '预设过期时长';alter table account add preset_quota bigint default 0 not null comment '预设配额' after preset_expire;update account set preset_quota = quota where last_login_time = 0;update account set quota = 0 where last_login_time = 0;alter table node add priority int default 100 not null comment '优先级' after port;INSERT INTO casbin_rule (p_type, v0, v1, v2, v3, v4, v5) VALUES ('p', 'sysadmin', '/api/account/clashSubscribeForSb', 'GET', 'default', 'default', 'default');alter table node_hysteria add server_name varchar(64) default '' not null comment '用于验证服务端证书的 hostname' after down_mbps;alter table node_hysteria add insecure tinyint(1) default 0 not null comment '忽略一切证书错误' after server_name;alter table node_hysteria add fast_open tinyint(1) default 0 not null comment '启用 Fast Open (降低连接建立延迟)' after insecure;"
  sql_230="CREATE TABLE node_hysteria2 ( id bigint(20) unsigned NOT NULL AUTO_INCREMENT COMMENT '自增主键', obfs_password varchar(64) NOT NULL DEFAULT '' COMMENT '混淆密码', up_mbps int(10) NOT NULL DEFAULT '100' COMMENT '单客户端最大上传速度 单位:Mbps', down_mbps int(10) NOT NULL DEFAULT '100' COMMENT '单客户端最大下载速度 单位:Mbps', server_name varchar(64) NOT NULL DEFAULT '' COMMENT '用于验证服务端证书的 hostname', insecure tinyint(1) NOT NULL DEFAULT '0' COMMENT '忽略一切证书错误', create_time datetime NOT NULL DEFAULT CURRENT_TIMESTAMP COMMENT '创建时间', update_time datetime NOT NULL DEFAULT CURRENT_TIMESTAMP ON UPDATE CURRENT_TIMESTAMP COMMENT '更新时间', PRIMARY KEY (id) ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='Hysteria2节点';INSERT INTO node_type (id, name, create_time, update_time) VALUES (5, 'hysteria2', '2022-04-01 00:00:00', '2022-04-01 00:00:00');"
  sql_243="ALTER TABLE system MODIFY COLUMN template_config TEXT NOT NULL COMMENT '模板设置';"
}

echo_content() {
  case $1 in
  "red")
    ${ECHO_TYPE} "\033[31m$2\033[0m"
    ;;
  "green")
    ${ECHO_TYPE} "\033[32m$2\033[0m"
    ;;
  "yellow")
    ${ECHO_TYPE} "\033[33m$2\033[0m"
    ;;
  "blue")
    ${ECHO_TYPE} "\033[34m$2\033[0m"
    ;;
  "purple")
    ${ECHO_TYPE} "\033[35m$2\033[0m"
    ;;
  "skyBlue")
    ${ECHO_TYPE} "\033[36m$2\033[0m"
    ;;
  "white")
    ${ECHO_TYPE} "\033[37m$2\033[0m"
    ;;
  esac
}

mkdir_tools() {
  # Project directory
  mkdir -p ${TP_DATA}

  # Web
  mkdir -p ${WEB_PATH}

  # Cert
  mkdir -p ${CERT_PATH}
  touch ${DOMAIN_FILE}

  # Caddy2
  mkdir -p ${CADDY_DATA}
  touch ${CADDY_CONFIG}
  mkdir -p ${CADDY_LOG}

  # Nginx
  mkdir -p ${NGINX_DATA}
  touch ${NGINX_CONFIG}

  # MariaDB
  mkdir -p ${MARIA_DATA}

  # Redis
  mkdir -p ${REDIS_DATA}

  # XWarp Frontend
  mkdir -p ${TROJAN_PANEL_UI_DATA}
  # Nginx
  mkdir -p ${UI_NGINX_DATA}
  touch ${UI_NGINX_CONFIG}

  # XWarp Backend
  mkdir -p ${TROJAN_PANEL_DATA}
  mkdir -p ${TROJAN_PANEL_LOGS}

  # XWarp Core
  mkdir -p ${TROJAN_PANEL_CORE_DATA}
  mkdir -p ${TROJAN_PANEL_CORE_LOGS}
}

can_connect() {
  ping -c2 -i0.3 -W1 "$1" &>/dev/null
  if [[ "$?" == "0" ]]; then
    return 0
  else
    return 1
  fi
}

# query .ini configuration file information
get_ini_value() {
  local config_file="$1"
  local key="$2"
  local section=""
  local section_flag=0

  # split group and key names
  IFS='.' read -r group_name key_name <<<"$key"

  while IFS='=' read -r name val; do
    # processing section name
    if [[ $name =~ ^\[(.*)\]$ ]]; then
      section="${BASH_REMATCH[1]}"
      if [[ $section == $group_name ]]; then
        section_flag=1
      else
        section_flag=0
      fi
      continue
    fi

    # extract the value of the configuration item
    if [[ $section_flag -eq 1 && $name == $key_name ]]; then
      echo "$val"
      return
    fi
  done <"$config_file"
}

# Version number comparison greater than or equal to
version_ge() {
  local v1=${1#v}
  local v2=${2#v}

  local v1_parts=(${v1//./ })
  local v2_parts=(${v2//./ })

  for ((i = 0; i < 3; i++)); do
    if ((${v1_parts[i]} < ${v2_parts[i]})); then
      echo false
      return 0
    elif ((${v1_parts[i]} > ${v2_parts[i]})); then
      echo true
      return 0
    fi
  done
  echo true
}

check_sys() {
  if [[ $(command -v yum) ]]; then
    package_manager='yum'
  elif [[ $(command -v dnf) ]]; then
    package_manager='dnf'
  elif [[ $(command -v apt) ]]; then
    package_manager='apt'
  elif [[ $(command -v apt-get) ]]; then
    package_manager='apt-get'
  fi

  if [[ -z "${package_manager}" ]]; then
    echo_content red "暂不支持该系统"
    exit 0
  fi

  if [[ -n $(find /etc -name "redhat-release") ]] || grep </proc/version -q -i "centos"; then
    release="centos"
  elif grep </etc/issue -q -i "debian" && [[ -f "/etc/issue" ]] || grep </etc/issue -q -i "debian" && [[ -f "/proc/version" ]]; then
    release="debian"
  elif grep </etc/issue -q -i "ubuntu" && [[ -f "/etc/issue" ]] || grep </etc/issue -q -i "ubuntu" && [[ -f "/proc/version" ]]; then
    release="ubuntu"
  fi

  if [[ -z "${release}" ]]; then
    echo_content red "操作系统仅支持 CentOS 7+/Ubuntu 18+/Debian 10+"
    exit 0
  fi

  if [[ $(arch) =~ ("x86_64"|"amd64"|"arm64"|"aarch64"|"arm"|"s390x") ]]; then
    get_arch=$(arch)
  fi

  if [[ -z "${get_arch}" ]]; then
    echo_content red "处理器架构仅支持 amd64/arm64/arm/s390x"
    exit 0
  fi

  can_connect www.google.com
  [[ "$?" == "0" ]] && can_google=1
}

depend_install() {
  if [[ "${package_manager}" != 'yum' && "${package_manager}" != 'dnf' ]]; then
    ${package_manager} update -y
  fi
  ${package_manager} install -y \
    curl \
    wget \
    tar \
    lsof \
    systemd \
    python3 \
    openssl \
    iptables \
    ipset
}

# Install Docker
install_docker() {
  if [[ ! $(docker -v 2>/dev/null) ]]; then
    echo_content green "---> 安装 Docker"

    # Preserve the host firewall; installation must not globally disable its policy.

    # set time zone
    timedatectl set-timezone Asia/Shanghai

    if [[ ${can_google} == 0 ]]; then
      sh <(curl -sL https://get.docker.com) --mirror Aliyun
      mkdir -p /etc/docker &&
        cat >/etc/docker/daemon.json <<EOF
{
  "registry-mirrors":[${DOCKER_MIRROR}],
  "log-driver":"json-file",
  "log-opts":{
      "max-size":"50m",
      "max-file":"3"
  }
}
EOF
    else
      sh <(curl -sL https://get.docker.com)
      mkdir -p /etc/docker &&
        cat >/etc/docker/daemon.json <<EOF
{
  "log-driver":"json-file",
  "log-opts":{
      "max-size":"50m",
      "max-file":"3"
  }
}
EOF
    fi

    systemctl enable docker &&
      systemctl restart docker

    if [[ $(docker -v 2>/dev/null) ]]; then
      echo_content skyBlue "---> Docker 安装完成"
    else
      echo_content red "---> Docker 安装失败"
      exit 0
    fi
  else
    echo_content skyBlue "---> 你已经安装了 Docker"
  fi
}

# Custom Settings Certificate
install_custom_cert() {
  if [[ -z "$(cat "${DOMAIN_FILE}")" ]]; then
    while read -r -p "请输入证书 .crt 文件路径（必填）：" crt_path; do
      if [[ -z "${crt_path}" ]]; then
        echo_content red "路径不能为空"
      else
        if [[ ! -f "${crt_path}" ]]; then
          echo_content red "证书 .crt 文件路径不存在"
        else
          cp "${crt_path}" "${CERT_PATH}$1.crt"
          break
        fi
      fi
    done
    while read -r -p "请输入证书 .key 文件路径（必填）：" key_path; do
      if [[ -z "${key_path}" ]]; then
        echo_content red "路径不能为空"
      else
        if [[ ! -f "${key_path}" ]]; then
          echo_content red "证书 .key 文件路径不存在"
        else
          cp "${key_path}" "${CERT_PATH}$1.key"
          break
        fi
      fi
    done
    cat >${DOMAIN_FILE} <<EOF
$1
EOF
    echo_content red "\n=============================================================="
    echo_content skyBlue "---> 自定义证书设置完成"
    echo_content yellow "证书目录：${CERT_PATH}"
    echo_content red "\n=============================================================="
  fi
}

# Caddy2 https custom settings certificate configuration file
caddy2_https_config() {
  domain=$1
  cat >${CADDY_CONFIG} <<EOF
{
    "admin":{
        "disabled":true
    },
    "logging":{
        "logs":{
            "default":{
                "writer":{
                    "output":"file",
                    "filename":"${CADDY_LOG}error.log"
                },
                "level":"ERROR"
            }
        }
    },
    "storage":{
        "module":"file_system",
        "root":"${CERT_PATH}"
    },
    "apps":{
        "http":{
            "http_port": ${caddy_port},
            "servers":{
                "srv0":{
                    "listen":[
                        ":${caddy_port}"
                    ],
                    "routes":[
                        {
                            "match":[
                                {
                                    "host":[
                                        "${domain}"
                                    ]
                                }
                            ],
                            "handle":[
                                {
                                    "handler":"static_response",
                                    "headers":{
                                        "Location":[
                                            "https://{http.request.host}:${caddy_remote_port}{http.request.uri}"
                                        ]
                                    },
                                    "status_code":301
                                }
                            ]
                        }
                    ]
                },
                "srv1":{
                    "listen":[
                        ":${caddy_remote_port}"
                    ],
                    "routes":[
                        {
                            "handle":[
                                {
                                    "handler":"subroute",
                                    "routes":[
                                        {
                                            "match":[
                                                {
                                                    "host":[
                                                        "${domain}"
                                                    ]
                                                }
                                            ],
                                            "handle":[
                                                {
                                                    "handler":"file_server",
                                                    "root":"${WEB_PATH}",
                                                    "index_names":[
                                                        "index.html",
                                                        "index.htm"
                                                    ]
                                                }
                                            ],
                                            "terminal":true
                                        }
                                    ]
                                }
                            ]
                        }
                    ],
                    "tls_connection_policies":[
                        {
                            "match":{
                                "sni":[
                                    "${domain}"
                                ]
                            }
                        }
                    ],
                    "automatic_https":{
                        "disable":true
                    }
                }
            }
        },
        "tls":{
            "certificates":{
                "automate":[
                    "${domain}"
                ],
                "load_files":[
                    {
                        "certificate":"${CADDY_CERT_DIR}${domain}/${domain}.crt",
                        "key":"${CADDY_CERT_DIR}${domain}/${domain}.key"
                    }
                ]
            },
            "automation":{
                "policies":[
                    {
                        "issuers":[
                            {
                                "module":"${ssl_module}",
                                "email":"${your_email}"
                            }
                        ]
                    }
                ]
            }
        }
    }
}
EOF
  install_public_caddy_site || return 1
}

install_public_caddy_site() {
  [[ -f "$XWARP_INSTALL_DIR/tools/public_surface.py" ]] || { echo "缺少 Caddy 公开站点工具。" >&2; return 1; }
  python3 "$XWARP_INSTALL_DIR/tools/public_surface.py" \
    --patch-caddy "$CADDY_CONFIG" \
    --domain "$domain" \
    --web-root "${WEB_PATH%/}" \
    --register-page "${WEB_PATH%/}/register/index.html"
}

# Caddy2 https automatic application and renewal certificate configuration file
caddy2_https_auto_config() {
  domain=$1
  cat >${CADDY_CONFIG} <<EOF
{
    "admin":{
        "disabled":true
    },
    "logging":{
        "logs":{
            "default":{
                "writer":{
                    "output":"file",
                    "filename":"${CADDY_LOG}error.log"
                },
                "level":"ERROR"
            }
        }
    },
    "storage":{
        "module":"file_system",
        "root":"${CERT_PATH}"
    },
    "apps":{
        "http":{
            "http_port": ${caddy_port},
            "servers":{
                "srv0":{
                    "listen":[
                        ":${caddy_port}"
                    ],
                    "routes":[
                        {
                            "match":[
                                {
                                    "host":[
                                        "${domain}"
                                    ]
                                }
                            ],
                            "handle":[
                                {
                                    "handler":"static_response",
                                    "headers":{
                                        "Location":[
                                            "https://{http.request.host}:${caddy_remote_port}{http.request.uri}"
                                        ]
                                    },
                                    "status_code":301
                                }
                            ]
                        }
                    ]
                },
                "srv1":{
                    "listen":[
                        ":${caddy_remote_port}"
                    ],
                    "routes":[
                        {
                            "handle":[
                                {
                                    "handler":"subroute",
                                    "routes":[
                                        {
                                            "match":[
                                                {
                                                    "host":[
                                                        "${domain}"
                                                    ]
                                                }
                                            ],
                                            "handle":[
                                                {
                                                    "handler":"file_server",
                                                    "root":"${WEB_PATH}",
                                                    "index_names":[
                                                        "index.html",
                                                        "index.htm"
                                                    ]
                                                }
                                            ],
                                            "terminal":true
                                        }
                                    ]
                                }
                            ]
                        }
                    ],
                    "tls_connection_policies":[
                        {
                            "match":{
                                "sni":[
                                    "${domain}"
                                ]
                            }
                        }
                    ],
                    "automatic_https":{
                        "disable":true
                    }
                }
            }
        },
        "tls":{
            "certificates":{
                "automate":[
                    "${domain}"
                ]
            },
            "automation":{
                "policies":[
                    {
                        "issuers":[
                            {
                                "module":"${ssl_module}",
                                "email":"${your_email}"
                            }
                        ]
                    }
                ]
            }
        }
    }
}
EOF
  install_public_caddy_site || return 1
}

# Install Caddy2
install_caddy2() {
  if [[ -z $(docker ps -a -q -f "name=^trojan-panel-caddy$") ]]; then
    echo_content green "---> 安装 Caddy2+https"

    wget --no-check-certificate -O ${WEB_PATH}html.tar.gz -N ${STATIC_HTML} &&
      tar -zxvf ${WEB_PATH}html.tar.gz -k -C ${WEB_PATH}

    ask caddy_port "请输入 Caddy2 的端口（默认：80）：" 80
    ask caddy_remote_port "请输入 Caddy2 的转发端口（默认：8863）：" 8863

    echo_content yellow "提示：请确认域名已经解析到本机，否则可能安装失败"
    ask_required domain "请输入你的域名（必填）：" "域名不能为空"

    ask your_email "请输入你的邮箱（可选）：" ""

    ask ssl_option "请选择设置证书的方式（1/自动申请并续签证书 2/手动设置证书路径 默认：1）：" 1
    if [[ "${ssl_option}" == "2" ]]; then
      install_custom_cert "${domain}"
      caddy2_https_config "${domain}"
    else
      ask ssl_module_type "请选择申请证书的方式（1/acme 2/zerossl 默认：1）：" 1
      if [[ "${ssl_module_type}" == "2" ]]; then
        ssl_module="zerossl"
        CADDY_CERT_DIR="${CERT_PATH}certificates/acme.zerossl.com-v2-dv90/"
      else
        ssl_module="acme"
        CADDY_CERT_DIR="${CERT_PATH}certificates/acme-v02.api.letsencrypt.org-directory/"
      fi
      caddy2_https_auto_config "${domain}"
    fi

    # Caddy2 temporary listening port for automatic certificate application
    if lsof -nP -iTCP:"${caddy_port},${caddy_remote_port}" -sTCP:LISTEN -t >/dev/null; then
      echo_content red "Caddy 端口已被占用。未停止任何进程；请选择空闲端口。"
      return 1
    fi

    docker pull caddy:2.6.2 &&
      docker run -d --name trojan-panel-caddy --restart always \
        --network=host \
        -v "${CADDY_DATA}":"${CADDY_DATA}" \
        -v ${CERT_PATH}:"${CADDY_CERT_DIR}${domain}/" \
        -v ${WEB_PATH}:${WEB_PATH} \
        -v ${CADDY_LOG}:${CADDY_LOG} \
        caddy:2.6.2 caddy run --config ${CADDY_CONFIG}

    cat >${DOMAIN_FILE} <<EOF
${domain}
EOF

    if [[ -n $(docker ps -q -f "name=^trojan-panel-caddy$" -f "status=running") ]]; then
      echo_content red "\n=============================================================="
      echo_content skyBlue "---> Caddy2+https 安装完成"
      echo_content yellow "证书目录：${CERT_PATH}"
      echo_content red "\n=============================================================="
    else
      echo_content red "---> Caddy2+https 安装失败或运行异常，请尝试修复或卸载后重装"
      exit 0
    fi
  else
    echo_content skyBlue "---> 你已经安装了 Caddy2+https"
  fi
}

# Nginx http configuration file
nginx_http_config() {
  cat >${NGINX_CONFIG} <<-EOF
server {
    listen       ${nginx_port};
    server_name  localhost;
    access_log off;

    location / {
        root   ${WEB_PATH};
        index  index.html index.htm;
    }

    error_page  497               http://\$host:${nginx_port}\$request_uri;

    error_page   500 502 503 504  /50x.html;
    location = /50x.html {
        root   /usr/share/nginx/html;
    }
}
EOF
}

# Nginx https configuration file
nginx_https_config() {
  domain=$1
  cat >${NGINX_CONFIG} <<-EOF
server {
    listen ${nginx_port};
    server_name localhost;

    return 301 http://\$host:${nginx_remote_port}\$request_uri;
}

server {
    listen       ${nginx_remote_port} ssl;
    server_name  localhost;
    access_log off;

    ssl_certificate      ${CERT_PATH}${domain}.crt;
    ssl_certificate_key  ${CERT_PATH}${domain}.key;
    # cache validity period
    ssl_session_timeout  5m;
    # secure link optional encryption protocol
    ssl_protocols  TLSv1.2 TLSv1.3;
    # encryption algorithm
    ssl_ciphers  ECDHE-RSA-AES128-GCM-SHA256:ECDHE:ECDH:AES:HIGH:!NULL:!aNULL:!MD5:!ADH:!RC4;
    # use server-side preferred algorithm
    ssl_prefer_server_ciphers  on;

    # Access logs disabled: subscription URLs contain credentials.

    location / {
        root   ${WEB_PATH};
        index  index.html index.htm;
    }

    #error_page  404              /404.html;
    #497 http->https
    error_page  497               https://\$host:${nginx_remote_port}\$request_uri;

    # redirect server error pages to the static page /50x.html
    #
    error_page   500 502 503 504  /50x.html;
    location = /50x.html {
        root   /usr/share/nginx/html;
    }
}
EOF
}

# Install Nginx
install_nginx() {
  if [[ -z $(docker ps -a -q -f "name=^trojan-panel-nginx$") ]]; then
    echo_content green "---> 安装 Nginx"

    wget --no-check-certificate -O ${WEB_PATH}html.tar.gz -N ${STATIC_HTML} &&
      tar -zxvf ${WEB_PATH}html.tar.gz -k -C ${WEB_PATH}

    read -r -p "请输入 Nginx 的端口（默认：80）：" nginx_port
    [[ -z "${nginx_port}" ]] && nginx_port=80
    read -r -p "请输入 Nginx 的转发端口（默认：8863）：" nginx_remote_port
    [[ -z "${nginx_remote_port}" ]] && nginx_remote_port=8863

    while read -r -p "请选择 Nginx 是否开启 HTTPS？（0/关闭 1/开启 默认：1）：" nginx_https; do
      if [[ -z ${nginx_https} || ${nginx_https} == 1 ]]; then
        install_custom_cert "custom_cert"
        nginx_https_config "custom_cert"
        break
      elif [[ ${nginx_https} == 0 ]]; then
        nginx_http_config
        break
      else
        echo_content red "不可以输入除 0 和 1 之外的其他字符"
      fi
    done

    docker pull nginx:1.20-alpine &&
      docker run -d --name trojan-panel-nginx --restart always \
        --network=host \
        -v "${NGINX_CONFIG}":"/etc/nginx/conf.d/default.conf" \
        -v ${CERT_PATH}:${CERT_PATH} \
        -v ${WEB_PATH}:${WEB_PATH} \
        nginx:1.20-alpine

    if [[ -n $(docker ps -q -f "name=^trojan-panel-nginx$" -f "status=running") ]]; then
      echo_content skyBlue "---> Nginx 安装完成"
    else
      echo_content red "---> Nginx 安装失败或运行异常，请尝试修复或卸载后重装"
      exit 0
    fi
  else
    echo_content skyBlue "---> 你已经安装了 Nginx"
  fi
}

# Install a web server
install_reverse_proxy() {
  if [[ -z $(docker ps -a -q -f "name=^trojan-panel-caddy$|^trojan-panel-nginx$") ]]; then
    echo_content green "---> 安装 Web 服务器"

    while :; do
      echo_content yellow "1. 安装 Caddy2+https（推荐）"
      echo_content yellow "2. 安装 Nginx"
      echo_content yellow "3. 不安装"
      ask whether_install_reverse_proxy "请选择（默认：1）：" 1

      case ${whether_install_reverse_proxy} in
      1)
        install_caddy2
        break
        ;;
      2)
        install_nginx
        break
        ;;
      3)
        break
        ;;
      *)
        echo_content red "没有这个选项"
        continue
        ;;
      esac
    done

    echo_content skyBlue "---> Web 服务器安装完成"
  fi
}

# Set certificate
install_cert() {
  if [[ -z "$(cat "${DOMAIN_FILE}")" ]]; then
    echo_content green "---> 设置证书"

    while :; do
      echo_content yellow "1. 自定义证书"
      echo_content yellow "2. 不设置"
      ask whether_install_cert "请选择（默认：1）：" 1

      case ${whether_install_cert} in
      1)
        install_custom_cert "custom_cert"
        break
        ;;
      2)
        break
        ;;
      *)
        echo_content red "没有这个选项"
        continue
        ;;
      esac
    done

    echo_content green "---> 证书设置完成"
  fi
}

# Install MariaDB
install_mariadb() {
  if [[ -z $(docker ps -a -q -f "name=^trojan-panel-mariadb$") ]]; then
    echo_content green "---> 安装 MariaDB"

    ask mariadb_port "请输入 MariaDB 的端口（默认：9507）：" 9507
    ask mariadb_user "请输入 MariaDB 的用户名（默认：root）：" "root"
    ask_required mariadb_pas "请输入 MariaDB 的密码（必填）："

    # MariaDB 10.7.3 reserves 128M each for the InnoDB pool, MyISAM key buffer,
    # and Aria page cache. These caches fit the small InnoDB panel database on
    # a 1GB VPS. The chunk size keeps the 64M pool from being aligned to 128M.
    # Redo log size is left alone. Existing containers are not recreated here;
    # menus 8/9/10 apply the same options through tools/upgrade.py.
    local -a mariadb_memory_args=(
      --innodb-buffer-pool-chunk-size=64M
      --innodb-buffer-pool-size=64M
      --performance-schema=OFF
      --key-buffer-size=16M
      --aria-pagecache-buffer-size=16M
    )

    if [[ "${mariadb_user}" == "root" ]]; then
      docker pull mariadb:10.7.3 &&
        docker run -d --name trojan-panel-mariadb --restart always \
          --network=host \
          -e MYSQL_DATABASE="trojan_panel_db" \
          -e MYSQL_ROOT_PASSWORD="${mariadb_pas}" \
          -e TZ=Asia/Shanghai \
          mariadb:10.7.3 \
          --port ${mariadb_port} \
          --bind-address="${mariadb_bind}" \
          --character-set-server=utf8mb4 \
          --collation-server=utf8mb4_unicode_ci \
          "${mariadb_memory_args[@]}"
    else
      docker pull mariadb:10.7.3 &&
        docker run -d --name trojan-panel-mariadb --restart always \
          --network=host \
          -e MYSQL_DATABASE="trojan_panel_db" \
          -e MYSQL_ROOT_PASSWORD="${mariadb_pas}" \
          -e MYSQL_USER="${mariadb_user}" \
          -e MYSQL_PASSWORD="${mariadb_pas}" \
          -e TZ=Asia/Shanghai \
          mariadb:10.7.3 \
          --port ${mariadb_port} \
          --bind-address="${mariadb_bind}" \
          --character-set-server=utf8mb4 \
          --collation-server=utf8mb4_unicode_ci \
          "${mariadb_memory_args[@]}"
    fi

    if [[ -n $(docker ps -q -f "name=^trojan-panel-mariadb$" -f "status=running") ]]; then
      echo_content skyBlue "---> MariaDB 安装完成"
      echo_content yellow "---> root 的 MariaDB 密码（请妥善保存）：${mariadb_pas}"
      if [[ "${mariadb_user}" != "root" ]]; then
        echo_content yellow "---> ${mariadb_user} 的 MariaDB 密码（请妥善保存）：${mariadb_pas}"
      fi
    else
      echo_content red "---> MariaDB 安装失败或运行异常，请尝试修复或卸载后重装"
      exit 0
    fi
  else
    echo_content skyBlue "---> 你已经安装了 MariaDB"
  fi
}

# Install Redis
install_redis() {
  if [[ -z $(docker ps -a -q -f "name=^trojan-panel-redis$") ]]; then
    echo_content green "---> 安装 Redis"

    ask redis_port "请输入 Redis 的端口（默认：6378）：" 6378
    ask_required redis_pass "请输入 Redis 的密码（必填）："

    docker pull redis:6.2.7 &&
      docker run -d --name trojan-panel-redis --restart always \
        --network=host \
        redis:6.2.7 \
        redis-server --bind "${redis_bind}" --protected-mode yes --requirepass "${redis_pass}" --port "${redis_port}"

    if [[ -n $(docker ps -q -f "name=^trojan-panel-redis$" -f "status=running") ]]; then
      echo_content skyBlue "---> Redis 安装完成"
      echo_content yellow "---> Redis 密码（请妥善保存）：${redis_pass}"
    else
      echo_content red "---> Redis 安装失败或运行异常，请尝试修复或卸载后重装"
      exit 0
    fi
  else
    echo_content skyBlue "---> 你已经安装了 Redis"
  fi
}

# XWarp Frontend Nginx http configuration file
ui_http_config() {
  cat >${UI_NGINX_CONFIG} <<-EOF
server {
    listen       ${trojan_panel_ui_port};
    server_name  ${domain:-localhost};
    access_log off;

    location / {
        root   ${TROJAN_PANEL_UI_DATA};
        index  index.html index.htm;
    }

    location /api {
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_pass http://${trojan_panel_ip}:${trojan_panel_server_port};
    }

    error_page  497               http://\$host:${trojan_panel_ui_port}\$request_uri;

    error_page   500 502 503 504  /50x.html;
    location = /50x.html {
        root   /usr/share/nginx/html;
    }
}
EOF
}

# XWarp Frontend Nginx https configuration file
ui_https_config() {
  cat >${UI_NGINX_CONFIG} <<-EOF
server {
    listen       ${trojan_panel_ui_port} ssl;
    server_name  ${ui_panel_host:-${domain}};
    access_log off;

    ssl_certificate      ${CERT_PATH}${domain}.crt;
    ssl_certificate_key  ${CERT_PATH}${domain}.key;
    # cache validity period
    ssl_session_timeout  5m;
    # secure link optional encryption protocol
    ssl_protocols  TLSv1.2 TLSv1.3;
    # encryption algorithm
    ssl_ciphers  ECDHE-RSA-AES128-GCM-SHA256:ECDHE:ECDH:AES:HIGH:!NULL:!aNULL:!MD5:!ADH:!RC4;
    # use server-side preferred algorithm
    ssl_prefer_server_ciphers  on;

    # Access logs disabled: subscription URLs contain credentials.

    location / {
        root   ${TROJAN_PANEL_UI_DATA};
        index  index.html index.htm;
    }

    location /api {
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$remote_addr;
        proxy_pass http://${trojan_panel_ip}:${trojan_panel_server_port};
    }

    #error_page  404              /404.html;
    #497 http->https
    error_page  497               https://\$host:${trojan_panel_ui_port}\$request_uri;

    # redirect server error pages to the static page /50x.html
    #
    error_page   500 502 503 504  /50x.html;
    location = /50x.html {
        root   /usr/share/nginx/html;
    }
}
EOF
}

# Install XWarp Frontend
install_trojan_panel_ui() {
  local ui_panel_host=""
  if [[ -z $(docker ps -a -q -f "name=^trojan-panel-ui$") ]]; then
    echo_content green "---> 安装 XWarp 前端"

    ask trojan_panel_ip "请输入 XWarp 后端的 IP 地址（默认：本机）：" "127.0.0.1"
    ask trojan_panel_server_port "请输入 XWarp 后端的服务端口（默认：8081）：" 8081

    local requested_panel_port=""
    ask requested_panel_port "面板端口（留空：自动选择 49152-65535 的空闲高位端口）：" ""
    local -a panel_port_args=()
    [[ -z "$requested_panel_port" ]] || panel_port_args+=(--port "$requested_panel_port")
    trojan_panel_ui_port=$(security_tool ports.py "${panel_port_args[@]}") || return 1
    echo_content yellow "面板 TCP 端口：${trojan_panel_ui_port}。若已启用云防火墙，请放行该端口。"

    ask ui_https "请选择 XWarp 前端是否开启 HTTPS？（0/关闭 1/开启 默认：1）：" 1
    case "${ui_https}" in
    0)
      read -r -p "用于面板登录地址的公网域名或 IPv4 地址：" domain || return 1
      [[ "$domain" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || { echo "公网主机名无效。" >&2; return 1; }
      ui_http_config
      ;;
    *)
      ui_https=1
      install_custom_cert "custom_cert"
      domain=$(cat "${DOMAIN_FILE}")
      if [[ "$domain" == custom_cert ]]; then
        ask_required ui_panel_host "与已上传证书匹配的公网域名：" "公网主机名无效。"
        [[ "$ui_panel_host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || { echo "公网主机名无效。" >&2; return 1; }
      fi
      ui_https_config
      ;;
    esac

    pull_immutable_image "${XWARP_UI_IMAGE:-ghcr.io/howellxuking/xwarp-ui:test}" || return 1

      docker run -d --name trojan-panel-ui --restart always \
        --network=host \
        -v "${UI_NGINX_DATA}":"/etc/nginx/conf.d" \
        -v "${WEB_PATH}":"${WEB_PATH}":ro \
        -v ${CERT_PATH}:${CERT_PATH} \
        "$XWARP_PINNED_IMAGE"

    if [[ -n $(docker ps -q -f "name=^trojan-panel-ui$" -f "status=running") ]]; then
      echo_content skyBlue "---> XWarp 前端安装完成"

      https_flag=$([[ -z ${ui_https} || ${ui_https} == 1 ]] && echo "https" || echo "http")
      domain_or_ip=$([[ -z ${domain} || "${domain}" == "custom_cert" ]] && echo "ip" || echo "${domain}")

      echo_content red "\n=============================================================="
      echo_content skyBlue "XWarp 前端安装成功"
      show_panel_access
      echo_content red "\n=============================================================="
    else
      echo_content red "---> XWarp 前端安装失败或运行异常，请尝试修复或卸载后重装"
      exit 0
    fi
  else
    echo_content skyBlue "---> 你已经安装了 XWarp 前端"
    show_panel_access
  fi
}

# Install XWarp Backend
install_trojan_panel() {
  if [[ -z $(docker ps -a -q -f "name=^trojan-panel$") ]]; then
    echo_content green "---> 安装 XWarp 后端"

    ask trojan_panel_port "请输入 XWarp 后端的服务端口（默认：8081）：" 8081

    ask mariadb_ip "请输入 MariaDB 的 IP 地址（默认：本机）：" "127.0.0.1"
    ask mariadb_port "请输入 MariaDB 的端口（默认：9507）：" 9507
    ask mariadb_user "请输入 MariaDB 的用户名（默认：root）：" "root"
    ask_required mariadb_pas "请输入 MariaDB 的密码（必填）："

    docker exec trojan-panel-mariadb mysql --default-character-set=utf8 -h"${mariadb_ip}" -P"${mariadb_port}" -u"${mariadb_user}" -p"${mariadb_pas}" -e "create database if not exists trojan_panel_db;" &>/dev/null

    ask redis_host "请输入 Redis 的 IP 地址（默认：本机）：" "127.0.0.1"
    ask redis_port "请输入 Redis 的端口（默认：6378）：" 6378
    ask_required redis_pass "请输入 Redis 的密码（必填）："

    docker exec trojan-panel-redis redis-cli -h "${redis_host}" -p "${redis_port}" -a "${redis_pass}" -e "flushall" &>/dev/null

    pull_immutable_image "${XWARP_BACKEND_IMAGE:-ghcr.io/howellxuking/xwarp:test}" || return 1

      docker run -d --name trojan-panel --restart always \
        --network=host \
        -v ${WEB_PATH}:${TROJAN_PANEL_WEBFILE} \
        -v ${TROJAN_PANEL_LOGS}:${TROJAN_PANEL_LOGS} \
        -v ${TROJAN_PANEL_CONFIG}:${TROJAN_PANEL_CONFIG} \
        -v /etc/localtime:/etc/localtime \
        -e GIN_MODE=release \
        -e "XWARP_API_BIND=${XWARP_API_BIND:-127.0.0.1}" \
        -e "XWARP_TRUSTED_PROXIES=${XWARP_TRUSTED_PROXIES:-127.0.0.1,::1}" \
        -e "mariadb_ip=${mariadb_ip}" \
        -e "mariadb_port=${mariadb_port}" \
        -e "mariadb_user=${mariadb_user}" \
        -e "mariadb_pas=${mariadb_pas}" \
        -e "redis_host=${redis_host}" \
        -e "redis_port=${redis_port}" \
        -e "redis_pass=${redis_pass}" \
        -e "server_port=${trojan_panel_port}" \
        -e "XWARP_PUBLIC_LISTEN=1" \
        -e "XWARP_PUBLIC_BIND=127.0.0.1" \
        "$XWARP_PINNED_IMAGE"

    if [[ -n $(docker ps -q -f "name=^trojan-panel$" -f "status=running") ]]; then
      echo_content skyBlue "---> XWarp 后端安装完成"

      echo_content red "\n=============================================================="
      echo_content skyBlue "XWarp 后端安装成功"
      echo_content yellow "MariaDB ${mariadb_user} 的密码（请妥善保存）：${mariadb_pas}"
      echo_content yellow "Redis 密码（请妥善保存）：${redis_pass}"
      security_tool panel_access.py --credentials-only --wait-backend-port "$trojan_panel_port" || return 1
      echo_content yellow "请及时登录管理面板修改密码"
      echo_content red "\n=============================================================="
    else
      echo_content red "---> XWarp 后端安装失败或运行异常，请尝试修复或卸载后重装"
      exit 0
    fi
  else
    echo_content skyBlue "---> 你已经安装了 XWarp 后端"
  fi
}

# Install XWarp Core
install_trojan_panel_core() {
  if [[ -z $(docker ps -a -q -f "name=^trojan-panel-core$") ]]; then
    echo_content green "---> 安装 XWarp 核心"

    ask trojan_panel_core_port "请输入 XWarp 核心的服务端口（默认：8082）：" 8082

    ask mariadb_ip "请输入 MariaDB 的 IP 地址（默认：本机）：" "127.0.0.1"
    ask mariadb_port "请输入 MariaDB 的端口（默认：9507）：" 9507
    ask mariadb_user "请输入 MariaDB 的用户名（默认：root）：" "root"
    ask_required mariadb_pas "请输入 MariaDB 的密码（必填）："
    ask database "请输入数据库名称（默认：trojan_panel_db）：" "trojan_panel_db"
    ask account_table "请输入数据库的用户表名称（默认：account）：" "account"

    ask redis_host "请输入 Redis 的 IP 地址（默认：本机）：" "127.0.0.1"
    ask redis_port "请输入 Redis 的端口（默认：6378）：" 6378
    ask_required redis_pass "请输入 Redis 的密码（必填）："
    ask grpc_port "请输入 API 端口（默认：8100）：" 8100

    domain=$(cat "${DOMAIN_FILE}")

    pull_immutable_image "${XWARP_CORE_IMAGE:-jonssonyan/trojan-panel-core}" || return 1
    protect_new_core || return 1

      docker run -d --name trojan-panel-core --restart always \
        --network=host \
        -v ${TROJAN_PANEL_CORE_DATA}bin/xray/config/:${TROJAN_PANEL_CORE_DATA}bin/xray/config/ \
        -v ${TROJAN_PANEL_CORE_DATA}bin/trojango/config/:${TROJAN_PANEL_CORE_DATA}bin/trojango/config/ \
        -v ${TROJAN_PANEL_CORE_DATA}bin/hysteria/config/:${TROJAN_PANEL_CORE_DATA}bin/hysteria/config/ \
        -v ${TROJAN_PANEL_CORE_DATA}bin/naiveproxy/config/:${TROJAN_PANEL_CORE_DATA}bin/naiveproxy/config/ \
        -v ${TROJAN_PANEL_CORE_DATA}bin/hysteria2/config/:${TROJAN_PANEL_CORE_DATA}bin/hysteria2/config/ \
        -v ${TROJAN_PANEL_CORE_LOGS}:${TROJAN_PANEL_CORE_LOGS} \
        -v ${TROJAN_PANEL_CORE_CONFIG}:${TROJAN_PANEL_CORE_CONFIG} \
        -v ${CERT_PATH}:${CERT_PATH} \
        -v ${WEB_PATH}:${WEB_PATH} \
        -v /etc/localtime:/etc/localtime \
        -e GIN_MODE=release \
        -e "mariadb_ip=${mariadb_ip}" \
        -e "mariadb_port=${mariadb_port}" \
        -e "mariadb_user=${mariadb_user}" \
        -e "mariadb_pas=${mariadb_pas}" \
        -e "database=${database}" \
        -e "account-table=${account_table}" \
        -e "redis_host=${redis_host}" \
        -e "redis_port=${redis_port}" \
        -e "redis_pass=${redis_pass}" \
        -e "crt_path=${CERT_PATH}${domain}.crt" \
        -e "key_path=${CERT_PATH}${domain}.key" \
        -e "grpc_port=${grpc_port}" \
        -e "server_port=${trojan_panel_core_port}" \
        "$XWARP_PINNED_IMAGE"
    if [[ -n $(docker ps -q -f "name=^trojan-panel-core$" -f "status=running") ]]; then
      echo_content skyBlue "---> XWarp 核心安装完成"
    else
      echo_content red "---> XWarp 核心安装失败或运行异常，请尝试修复或卸载后重装"
      exit 0
    fi
  else
    echo_content skyBlue "---> 你已经安装了 XWarp 核心"
  fi
}

# Update XWarp database structure
update_trojan_panel_database() {
  echo_content skyBlue "---> 更新 XWarp 数据结构"

  version_214_215=("v2.1.4")
  if [[ "${version_214_215[*]}" =~ "${trojan_panel_current_version}" ]]; then
    docker exec trojan-panel-mariadb mysql --default-character-set=utf8 -h"${mariadb_ip}" -P"${mariadb_port}" -u"${mariadb_user}" -p"${mariadb_pas}" -Dtrojan_panel_db -e "${sql_215}" &>/dev/null &&
      trojan_panel_current_version="v2.1.5"
  fi
  version_215_230=("v2.1.5" "v2.1.6" "v2.1.7" "v2.1.8" "v2.2.0" "v2.2.1")
  if [[ "${version_215_230[*]}" =~ "${trojan_panel_current_version}" ]]; then
    docker exec trojan-panel-mariadb mysql --default-character-set=utf8 -h"${mariadb_ip}" -P"${mariadb_port}" -u"${mariadb_user}" -p"${mariadb_pas}" -Dtrojan_panel_db -e "${sql_230}" &>/dev/null &&
      trojan_panel_current_version="v2.3.0"
  fi

  # 可重复执行：修复旧安装中模板设置仅允许 512 字符的问题
  docker exec trojan-panel-mariadb mysql --default-character-set=utf8 -h"${mariadb_ip}" -P"${mariadb_port}" -u"${mariadb_user}" -p"${mariadb_pas}" -Dtrojan_panel_db -e "${sql_243}" &>/dev/null

  echo_content skyBlue "---> XWarp 数据结构更新完成"
}

# Update XWarp Core database structure
update_trojan_panel_core_database() {
  echo_content skyBlue "---> 更新 XWarp 核心数据结构"

  echo_content skyBlue "---> XWarp 核心数据结构更新完成"
}

# Update XWarp Frontend
update_trojan_panel_ui() {
  reviewed_upgrade ui
}

# Update XWarp Backend
update_trojan_panel() {
  reviewed_upgrade backend
}

# Update XWarp Core
update_trojan_panel_core() {
  reviewed_upgrade core
}

# Uninstall Caddy2+https
uninstall_caddy2() {
  if [[ -n $(docker ps -a -q -f "name=^trojan-panel-caddy$") ]]; then
    echo_content green "---> 卸载 Caddy2+https"

    docker rm -f trojan-panel-caddy &&
      rm -rf ${CADDY_DATA}

    echo_content skyBlue "---> Caddy2+https 卸载完成"
  else
    echo_content red "---> 请先安装 Caddy2+https"
  fi
}

# Uninstall Nginx
uninstall_nginx() {
  if [[ -n $(docker ps -a -q -f "name=^trojan-panel-nginx") ]]; then
    echo_content green "---> 卸载 Nginx"

    docker rm -f trojan-panel-nginx &&
      rm -rf ${NGINX_DATA}

    echo_content skyBlue "---> Nginx 卸载完成"
  else
    echo_content red "---> 请先安装 Nginx"
  fi
}

# Uninstall MariaDB
uninstall_mariadb() {
  if [[ -n $(docker ps -a -q -f "name=^trojan-panel-mariadb$") ]]; then
    echo_content green "---> 卸载 MariaDB"

    docker rm -f trojan-panel-mariadb &&
      rm -rf ${MARIA_DATA}

    echo_content skyBlue "---> MariaDB 卸载完成"
  else
    echo_content red "---> 请先安装 MariaDB"
  fi
}

# Uninstall Redis
uninstall_redis() {
  if [[ -n $(docker ps -a -q -f "name=^trojan-panel-redis$") ]]; then
    echo_content green "---> 卸载 Redis"

    docker rm -f trojan-panel-redis &&
      rm -rf ${REDIS_DATA}

    echo_content skyBlue "---> Redis 卸载完成"
  else
    echo_content red "---> 请先安装 Redis"
  fi
}

# Uninstall XWarp Frontend
uninstall_trojan_panel_ui() {
  if [[ -n $(docker ps -a -q -f "name=^trojan-panel-ui$") ]]; then
    echo_content green "---> 卸载 XWarp 前端"

    docker rm -f trojan-panel-ui &&
      docker rmi -f ghcr.io/howellxuking/xwarp-ui:test &&
      rm -rf ${TROJAN_PANEL_UI_DATA}

    echo_content skyBlue "---> XWarp 前端卸载完成"
  else
    echo_content red "---> 请先安装 XWarp 前端"
  fi
}

# Uninstall XWarp Backend
uninstall_trojan_panel() {
  if [[ -n $(docker ps -a -q -f "name=^trojan-panel$") ]]; then
    echo_content green "---> 卸载 XWarp 后端"

    docker rm -f trojan-panel &&
      docker rmi -f ghcr.io/howellxuking/xwarp:test &&
      rm -rf ${TROJAN_PANEL_DATA}

    echo_content skyBlue "---> XWarp 后端卸载完成"
  else
    echo_content red "---> 请先安装 XWarp 后端"
  fi
}

# Uninstall XWarp Core
uninstall_trojan_panel_core() {
  if [[ -n $(docker ps -a -q -f "name=^trojan-panel-core$") ]]; then
    echo_content green "---> 卸载 XWarp 核心"

    docker rm -f trojan-panel-core &&
      docker rmi -f jonssonyan/trojan-panel-core &&
      rm -rf ${TROJAN_PANEL_CORE_DATA}

    echo_content skyBlue "---> XWarp 核心卸载完成"
  else
    echo_content red "---> 请先安装 XWarp 核心"
  fi
}

# Uninstall all XWarp related containers
uninstall_all() {
  echo_content green "---> 卸载全部 XWarp 相关容器"

  docker rm -f $(docker ps -a -q -f "name=^trojan-panel")
  docker rmi -f $(docker images | grep "^ghcr.io/howellxuking/xwarp:test" | awk '{print $3}')
  rm -rf ${TP_DATA}

  echo_content skyBlue "---> 全部 XWarp 相关容器已卸载完成"
}

# Modify XWarp Frontend port
update_trojan_panel_ui_port() {
  if [[ -z $(docker ps -q -f "name=^trojan-panel-ui$" -f "status=running") ]]; then
    echo_content red "面板未运行，请先修复或安装面板。"
    return 1
  fi
  local new_panel_port legacy_host
  local -a args=()
  read -r -p "请输入新的面板端口（留空自动选择随机高位端口）：" new_panel_port || return 1
  new_panel_port="$(normalize_menu_choice "$new_panel_port")"
  if [[ -z "$new_panel_port" ]]; then
    args+=(--random)
  elif [[ "$new_panel_port" =~ ^[0-9]{1,5}$ ]]; then
    args+=(--port "$((10#$new_panel_port))")
  else
    echo_content red "端口必须是 1–65535 之间的数字。"
    return 1
  fi
  if [[ ! -f /tpdata/trojan-panel/config/gateway.json ]]; then
    read -r -p "请输入当前面板域名或 IP（用于显示新登录地址）：" legacy_host || return 1
    args+=(--host "$legacy_host")
  fi
  security_tool panel_port.py "${args[@]}"
}

# Refresh Redis cache
redis_flush_all() {
  if [[ -z $(docker ps -a -q -f "name=^trojan-panel-redis$") ]]; then
    echo_content red "---> 请先安装 Redis"
    exit 0
  fi

  if [[ -z $(docker ps -q -f "name=^trojan-panel-redis$" -f "status=running") ]]; then
    echo_content red "---> Redis 运行异常"
    exit 0
  fi

  echo_content green "---> 刷新 Redis 缓存"

  read -r -p "请输入 Redis 的 IP 地址（默认：本机）：" redis_host
  [[ -z "${redis_host}" ]] && redis_host="127.0.0.1"
  read -r -p "请输入 Redis 的端口（默认：6378）：" redis_port
  [[ -z "${redis_port}" ]] && redis_port=6378
  while read -r -p "请输入 Redis 的密码（必填）：" redis_pass; do
    if [[ -z "${redis_pass}" ]]; then
      echo_content red "密码不能为空"
    else
      break
    fi
  done

  docker exec trojan-panel-redis redis-cli -h "${redis_host}" -p "${redis_port}" -a "${redis_pass}" -e "flushall" &>/dev/null

  echo_content skyBlue "---> Redis 缓存刷新完成"
}

# Replace certificate
change_cert() {
  domain_1=$(cat "${DOMAIN_FILE}")

  if [[ -n $(docker ps -a -q -f "name=^trojan-panel-caddy$") ]]; then
    docker rm -f trojan-panel-caddy &&
      rm -rf ${CADDY_LOG}* &&
      echo "" >${CADDY_CONFIG} &&
      rm -rf ${WEB_PATH}*
  fi

  rm -rf ${CERT_PATH}* &&
    echo "" >${DOMAIN_FILE}

  install_reverse_proxy
  install_cert

  domain_2=$(cat "${DOMAIN_FILE}")
  if [[ -n "${domain_1}" && -n "${domain_2}" ]]; then
    if [[ -n $(docker ps -a -q -f "name=^trojan-panel-nginx$") ]]; then
      sed -i "s/${domain_1}/${domain_2}/g" ${NGINX_CONFIG} &&
        docker restart trojan-panel-nginx
    fi
    if [[ -n $(docker ps -a -q -f "name=^trojan-panel-ui$") ]]; then
      sed -i "s/${domain_1}/${domain_2}/g" ${UI_NGINX_DATA} &&
        docker restart trojan-panel-ui
    fi
    if [[ -n $(docker ps -a -q -f "name=^trojan-panel-core$") ]]; then
      find /tpdata/trojan-panel-core/bin/ -type f -exec sed -i "s/${domain_1}/${domain_2}/g" {} + &&
        sed -i "s/${domain_1}/${domain_2}/g" ${trojan_panel_core_config_path} &&
        docker restart trojan-panel-core
    fi
  fi
}

# Recovery affects only administrator login/MFA, never node credentials.
forget_pass() {
  docker exec trojan-panel ./trojan-panel -resetAdminPassword || return 1
  echo_content yellow "请在本机 /tpdata/trojan-panel/config 下查看 recovered-admin-*.txt；使用现有管理员用户名登录。修改密码后请删除该文件。"
}

# Fault detection
failure_testing() {
  echo_content green "---> 开始故障检测"
  if [[ ! $(docker -v 2>/dev/null) ]]; then
    echo_content red "---> Docker 运行异常"
  else
    if [[ -n $(docker ps -a -q -f "name=^trojan-panel-caddy$") ]]; then
      if [[ -z $(docker ps -q -f "name=^trojan-panel-caddy$" -f "status=running") ]]; then
        echo_content red "---> Caddy2 运行异常，运行日志如下："
        docker logs trojan-panel-caddy
      fi
      domain=$(cat "${DOMAIN_FILE}")
      if [[ -n ${domain} && ! -f "${CERT_PATH}${domain}.crt" ]]; then
        echo_content red "---> 证书申请异常，请尝试：1. 更换子域名后重建 2. 重启服务器重新申请证书 3. 重建并选择自定义证书"
        if [[ -f ${CADDY_LOG}error.log ]]; then
          echo_content red "Caddy2 错误日志如下："
          tail -n 20 ${CADDY_LOG}error.log | grep error
        fi
      fi
    fi
    if [[ -n $(docker ps -a -q -f "name=^trojan-panel-mariadb$") && -z $(docker ps -q -f "name=^trojan-panel-mariadb$" -f "status=running") ]]; then
      echo_content red "---> MariaDB 运行异常，运行日志如下："
      docker logs trojan-panel-mariadb
    fi
    if [[ -n $(docker ps -a -q -f "name=^trojan-panel-redis$") && -z $(docker ps -q -f "name=^trojan-panel-redis$" -f "status=running") ]]; then
      echo_content red "---> Redis 运行异常，运行日志如下："
      docker logs trojan-panel-redis
    fi
    if [[ -n $(docker ps -a -q -f "name=^trojan-panel$") && -z $(docker ps -q -f "name=^trojan-panel$" -f "status=running") ]]; then
      echo_content red "---> XWarp 后端运行异常，运行日志如下："
      if [[ -f ${TROJAN_PANEL_LOGS}trojan-panel.log ]]; then
        tail -n 20 ${TROJAN_PANEL_LOGS}trojan-panel.log | grep error
      else
        docker logs trojan-panel
      fi
    fi
    if [[ -n $(docker ps -a -q -f "name=^trojan-panel-ui$") && -z $(docker ps -q -f "name=^trojan-panel-ui$" -f "status=running") ]]; then
      echo_content red "---> XWarp 前端运行异常，运行日志如下："
      docker logs trojan-panel-ui
    fi
    if [[ -n $(docker ps -a -q -f "name=^trojan-panel-core$") && -z $(docker ps -q -f "name=^trojan-panel-core$" -f "status=running") ]]; then
      echo_content red "---> XWarp 核心运行异常，运行日志如下："
      if [[ -f ${TROJAN_PANEL_CORE_LOGS}trojan-panel.log ]]; then
        tail -n 20 ${TROJAN_PANEL_CORE_LOGS}trojan-panel.log | grep error
      else
        docker logs trojan-panel-core
      fi
    fi
  fi
  echo_content green "---> 故障检测结束"
}

log_query() {
  while :; do
    echo_content skyBlue "可查询日志的应用如下："
    echo_content yellow "1. XWarp 后端"
    echo_content yellow "2. XWarp 前端"
    echo_content yellow "3. 退出"
    read -r -p "请选择应用（默认：3）：" select_log_query_type
    [[ -z "${select_log_query_type}" ]] && select_log_query_type=3

    case ${select_log_query_type} in
    1)
      log_file_path=${TROJAN_PANEL_LOGS}trojan-panel.log
      ;;
    2)
      log_file_path=${TROJAN_PANEL_CORE_LOGS}trojan-panel-core.log
      ;;
    3)
      break
      ;;
    *)
      echo_content red "没有这个选项"
      continue
      ;;
    esac

    read -r -p "请输入要查询的行数（默认：20）：" select_log_query_line_type
    [[ -z "${select_log_query_line_type}" ]] && select_log_query_line_type=20

    if [[ -f ${log_file_path} ]]; then
      echo_content skyBlue "日志如下："
      tail -n ${select_log_query_line_type} ${log_file_path}
    else
      echo_content red "日志文件不存在"
    fi
  done
}

version_query() {
  if [[ -n $(docker ps -a -q -f "name=^trojan-panel-ui$") && -n $(docker ps -q -f "name=^trojan-panel-ui$" -f "status=running") ]]; then
    trojan_panel_ui_current_version=$(docker exec trojan-panel-ui cat ${TROJAN_PANEL_UI_DATA}version)
    echo_content yellow "XWarp 前端当前版本为 ${trojan_panel_ui_current_version}，最新版本为 ${trojan_panel_ui_latest_version}"
  fi
  if [[ -n $(docker ps -a -q -f "name=^trojan-panel$") && -n $(docker ps -q -f "name=^trojan-panel$" -f "status=running") ]]; then
    trojan_panel_current_version=$(docker exec trojan-panel ./trojan-panel -version)
    echo_content yellow "XWarp 后端当前版本为 ${trojan_panel_current_version}，最新版本为 ${trojan_panel_latest_version}"
  fi
  if [[ -n $(docker ps -a -q -f "name=^trojan-panel-core$") && -n $(docker ps -q -f "name=^trojan-panel-core$" -f "status=running") ]]; then
    trojan_panel_core_current_version=$(docker exec trojan-panel-core ./trojan-panel-core -version)
    echo_content yellow "XWarp 核心当前版本为 ${trojan_panel_core_current_version}，最新版本为 ${trojan_panel_core_latest_version}"
  fi
}

# ---------------------------------------------------------------------------
# Fully automatic installation
#
# Defaults to the same choices the manual menu recommends: Caddy2 with an
# ACME certificate, random high port for the panel, HTTPS on. Anything that
# needs a human answer is collected once, up front.
# ---------------------------------------------------------------------------
auto_preflight() {
  local failed=0 resolved="" busy="" mem_mb=0 disk_gb=0

  echo_content green "---> 安装前检查"

  if command -v getent >/dev/null 2>&1; then
    resolved="$(getent ahostsv4 "$domain" 2>/dev/null | awk '{print $1; exit}')"
  fi
  if [[ -n "$resolved" ]]; then
    echo_content skyBlue "    DNS：${domain} -> ${resolved}  正常"
  else
    echo_content red "    DNS：${domain} 尚无法解析"
    echo_content yellow "    请为 ${domain} 添加指向本服务器的 A 记录，并等待生效"
    failed=1
  fi

  if command -v lsof >/dev/null 2>&1; then
    busy="$(lsof -nP -iTCP:80 -sTCP:LISTEN -t 2>/dev/null | head -n1)"
  fi
  if [[ -n "$busy" ]]; then
    echo_content red "    80 端口已被占用（pid ${busy}）；Caddy 无法申请证书"
    echo_content yellow "    请停止该服务，或使用手动菜单选择其他端口"
    failed=1
  else
    echo_content skyBlue "    80 端口：空闲  正常"
  fi

  mem_mb="$(awk '/MemTotal/ {printf "%d", $2/1024}' /proc/meminfo 2>/dev/null)"
  [[ -n "$mem_mb" ]] || mem_mb=0
  if (( mem_mb > 0 && mem_mb < 1800 )); then
    echo_content yellow "    内存：${mem_mb} MB，正在添加 2 GB 交换文件"
    if [[ ! -f /swapfile ]]; then
      if fallocate -l 2G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none 2>/dev/null; then
        chmod 600 /swapfile && mkswap /swapfile >/dev/null 2>&1 && swapon /swapfile 2>/dev/null
        grep -q '^/swapfile' /etc/fstab 2>/dev/null || echo '/swapfile none swap sw 0 0' >>/etc/fstab
      fi
    fi
  else
    echo_content skyBlue "    内存：${mem_mb} MB  正常"
  fi

  disk_gb="$(df -P / 2>/dev/null | awk 'NR==2 {printf "%d", $4/1024/1024}')"
  [[ -n "$disk_gb" ]] || disk_gb=0
  if (( disk_gb > 0 && disk_gb < 5 )); then
    echo_content red "    磁盘：剩余 ${disk_gb} GB，至少需要 5 GB"
    failed=1
  else
    echo_content skyBlue "    磁盘：剩余 ${disk_gb} GB  正常"
  fi

  return $failed
}

auto_verify() {
  local failed=0
  echo_content green "---> 连通性检查"

  if docker exec trojan-panel-mariadb mysql -uroot -p"${mariadb_pas}" -e 'select 1' >/dev/null 2>&1; then
    echo_content skyBlue "    MariaDB 登录  正常"
  else
    echo_content red "    MariaDB 登录失败 - 面板可以连接，但内容会是空的"
    failed=1
  fi

  if docker exec trojan-panel-redis redis-cli -a "${redis_pass}" ping 2>/dev/null | grep -q PONG; then
    echo_content skyBlue "    Redis 登录  正常"
  else
    echo_content red "    Redis 登录失败"
    failed=1
  fi

  if command -v lsof >/dev/null 2>&1 && lsof -nP -iTCP:"${trojan_panel_port:-8081}" -sTCP:LISTEN -t >/dev/null 2>&1; then
    echo_content skyBlue "    后端 API 端口  正常"
  else
    echo_content yellow "    后端 API 端口尚未监听；服务可能仍在启动"
  fi

  return $failed
}

auto_summary() {
  local admin_pass_file="${TROJAN_PANEL_CONFIG}initial-admin-password.txt" admin_pass=""
  [[ -f "$admin_pass_file" ]] && admin_pass="$(cat "$admin_pass_file")"

  echo_content red "\n=============================================================="
  echo_content skyBlue "XWarp 安装完成"
  echo_content red "=============================================================="
  show_panel_access
  echo_content yellow "管理员用户名：sysadmin"
  if [[ -n "$admin_pass" ]]; then
    echo_content yellow "管理员密码：${admin_pass}"
  else
    echo_content yellow "管理员密码：见 ${admin_pass_file}"
  fi
  echo_content green "\n-- 请保存以下信息，之后不再显示 --"
  echo_content yellow "MariaDB 密码：${mariadb_pas}"
  echo_content yellow "Redis 密码：${redis_pass}"
  echo_content yellow "凭据文件：${XWARP_INSTALL_ENV}"
  echo_content red "=============================================================="
  echo_content yellow "首次登录后请修改管理员密码。"
  echo_content yellow "若无法访问面板，请在云防火墙中放行其端口。"
}

maybe_reuse_install_env() {
  [[ -f "$XWARP_INSTALL_ENV" ]] || return 0
  load_install_env || return 0
  echo_content yellow "---> 正在复用 ${XWARP_INSTALL_ENV} 中保存的数据库密码"
  echo_content yellow "    如需更换密码，请编辑该文件。"
}

run_auto_install() {
  local auto_domain="" auto_email=""

  clear
  echo_content red "\n=============================================================="
  echo_content skyBlue "全自动安装"
  echo_content yellow "只需填写域名，其余内容都会自动生成。"
  echo_content red "=============================================================="

  while :; do
    read -r -p "域名（A 记录已指向本服务器）：" auto_domain
    auto_domain="${auto_domain//[[:space:]]/}"
    if [[ "$auto_domain" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]]; then
      break
    fi
    echo_content red "域名无效，请重试"
  done
  read -r -p "证书邮箱（可选）：" auto_email

  domain="$auto_domain"
  your_email="$auto_email"
  ssl_option=1
  ssl_module_type=1

  if load_install_env; then
    echo_content yellow "---> 正在复用 ${XWARP_INSTALL_ENV} 中保存的数据库密码"
  else
    mariadb_pas="$(random_secret)"
    redis_pass="$(random_secret)"
    save_install_env
    echo_content yellow "---> 数据库密码已生成并保存在 ${XWARP_INSTALL_ENV}"
  fi

  export XWARP_AUTO=1

  if ! auto_preflight; then
    echo_content red "---> 安装前检查未通过。请先处理上面的问题再重新运行；尚未安装任何组件。"
    export XWARP_AUTO=0
    return 1
  fi

  if command -v docker >/dev/null 2>&1 && [[ -n "$(docker ps -aq -f 'name=^trojan-panel' 2>/dev/null)" ]]; then
    echo_content red "---> 检测到已有 XWarp 安装。"
    echo_content yellow "    自动模式只适用于全新服务器；请使用手动菜单"
    echo_content yellow "    （2 后端、3 核心、1 前端）进行修复或继续安装。"
    export XWARP_AUTO=0
    return 1
  fi

  install_docker || return 1
  install_mariadb || return 1
  install_redis || return 1
  install_trojan_panel || return 1
  install_reverse_proxy || return 1
  install_cert || return 1
  install_trojan_panel_core || return 1
  install_trojan_panel_ui || return 1

  save_install_env
  auto_verify
  auto_summary
  export XWARP_AUTO=0
  XWARP_AUTO_DONE=1
  return 0
}

choose_install_mode() {
  local mode=""
  echo_content red "\n=============================================================="
  echo_content skyBlue "XWarp 安装向导"
  echo_content red "=============================================================="
  echo_content yellow "1. 全自动（推荐）"
  echo_content yellow "   只需输入域名；密码和证书会自动生成。"
  echo_content yellow "2. 手动"
  echo_content yellow "   自行选择每个组件；即常规菜单。"
  while :; do
    read -r -p "请选择（默认：1）：" mode
    mode="$(normalize_menu_choice "${mode:-1}")"
    case "$mode" in
      1)
        run_auto_install
        return $?
        ;;
      2)
        maybe_reuse_install_env
        return 0
        ;;
      *)
        echo_content red "没有这个选项"
        ;;
    esac
  done
}

main() {
  cd "$HOME" || exit 0
  init_var
  mkdir_tools
  check_sys
  depend_install
  clear
  echo_content red "\n=============================================================="
  echo_content skyBlue "私有安全工具：Debian 11+/Ubuntu 20.04+、Python 3.8+、Docker、systemd"
  echo_content skyBlue "版本：v2.5.4"
  echo_content skyBlue "说明：一键安装 XWarp 服务端"
  echo_content skyBlue "作者：jonssonyan <https://jonssonyan.com>"
  echo_content skyBlue "Github：https://github.com/howellxuKing"
  echo_content skyBlue "文档：https://github.com/howellxuKing"
  echo_content red "\n=============================================================="

  # A fresh server gets the install-mode choice. An existing installation goes
  # straight to the maintenance menu, so upgrades are never interrupted.
  local fresh_install=1
  if command -v docker >/dev/null 2>&1; then
    [[ -z "$(docker ps -aq -f 'name=^trojan-panel' 2>/dev/null)" ]] || fresh_install=0
  fi
  if [[ "$fresh_install" == "1" ]]; then
    local mode_rc=0
    choose_install_mode || mode_rc=$?
    # Automatic mode finished (or stopped): there is nothing left to choose.
    if [[ "$mode_rc" -ne 0 || "${XWARP_AUTO_DONE}" == "1" ]]; then
      return 0
    fi
    clear
    echo_content red "\n=============================================================="
  fi

  echo_content yellow "1. 安装 XWarp 前端"
  echo_content yellow "2. 安装 XWarp 后端"
  echo_content yellow "3. 安装 XWarp 核心"
  echo_content yellow "4. 安装 Caddy2+https"
  echo_content yellow "5. 安装 Nginx"
  echo_content yellow "6. 安装 MariaDB"
  echo_content yellow "7. 安装 Redis"
  echo_content green "\n=============================================================="
  echo_content yellow "8. 更新 XWarp 前端"
  echo_content yellow "9. 更新 XWarp 后端"
  echo_content yellow "10. 更新 XWarp 核心"
  echo_content green "\n=============================================================="
  echo_content yellow "11. 卸载 XWarp 前端"
  echo_content yellow "12. 卸载 XWarp 后端"
  echo_content yellow "13. 卸载 XWarp 核心"
  echo_content yellow "14. 卸载 Caddy2+https"
  echo_content yellow "15. 卸载 Nginx"
  echo_content yellow "16. 卸载 MariaDB"
  echo_content yellow "17. 卸载 Redis"
  echo_content yellow "18. 卸载全部 XWarp 相关容器"
  echo_content green "\n=============================================================="
  echo_content yellow "19. 修改 XWarp 前端端口"
  echo_content yellow "20. 刷新 Redis 缓存"
  echo_content yellow "21. 更换证书"
  echo_content yellow "22. 忘记 sysadmin 密码"
  echo_content green "\n=============================================================="
  echo_content yellow "23. 故障检测"
  echo_content yellow "24. 日志查询"
  echo_content yellow "25. 版本查询"
  echo_content yellow "26. 配置私有 HTTPS 网关"
  echo_content yellow "27. 一致性数据库/配置/镜像备份"
  echo_content yellow "28. 恢复已审核的备份"
  echo_content yellow "29. 限制核心管理 TCP 端口"
  echo_content yellow "30. 服务器健康报告"
  echo_content yellow "31. 安装健康检查/证书定时器"
  echo_content yellow "32. 启用可选的 12 小时面板 IP 门禁"
  echo_content yellow "33. 在 443 端口启用公开注册与订阅"
  echo_content yellow "0. 退出"
  read_menu_choice selectInstall_type "请选择（0=退出）：" 0 33 || return 0
  case ${selectInstall_type} in
  1)
    install_docker
    install_reverse_proxy
    install_cert
    install_trojan_panel_ui
    ;;
  2)
    install_docker
    install_mariadb
    install_redis
    install_trojan_panel
    ;;
  3)
    install_docker
    install_reverse_proxy
    install_cert
    install_trojan_panel_core
    ;;
  4)
    install_docker
    install_caddy2
    ;;
  5)
    install_docker
    install_nginx
    ;;
  6)
    install_docker
    install_mariadb
    ;;
  7)
    install_docker
    install_redis
    ;;
  8)
    reviewed_upgrade ui
    ;;
  9)
    reviewed_upgrade backend
    ;;
  10)
    reviewed_upgrade core
    ;;
  11)
    uninstall_trojan_panel_ui
    ;;
  12)
    uninstall_trojan_panel
    ;;
  13)
    uninstall_trojan_panel_core
    ;;
  14)
    uninstall_caddy2
    ;;
  15)
    uninstall_nginx
    ;;
  16)
    uninstall_mariadb
    ;;
  17)
    uninstall_redis
    ;;
  18)
    uninstall_all
    ;;
  19)
    update_trojan_panel_ui_port
    ;;
  20)
    redis_flush_all
    ;;
  21)
    change_cert
    ;;
  22)
    forget_pass
    ;;
  23)
    security_tool diagnostics.py
    ;;
  24)
    log_query
    ;;
  25)
    version_query
    ;;
  26) secure_gateway ;;
  27) security_tool snapshot.py backup --quiesce ;;
  28) read -r -p "备份归档的绝对路径：" snapshot_archive
      read -r -p "请输入归档文件名以确认：" snapshot_confirm
      security_tool snapshot.py restore "$snapshot_archive" --confirm "$snapshot_confirm" ;;
  29) read -r -p "核心管理端口（默认 8082,8100）：" security_ports
      read -r -p "允许的后端 IP/CIDR（留空 = 仅本机）：" security_peer
      local -a security_args=(--apply --ports "${security_ports:-8082,8100}")
      [[ -n "$security_peer" ]] && security_args+=(--allow "$security_peer")
      security_tool firewall.py "${security_args[@]}" || return 1
      if [[ "$XWARP_INSTALL_DIR" == /opt/xwarp-install ]]; then
        umask 077
        printf 'XWARP_CORE_FIREWALL_ARGS=--ports %s%s\n' "${security_ports:-8082,8100}" "${security_peer:+ --allow $security_peer}" > /etc/xwarp-core-firewall.env
        cp "$XWARP_INSTALL_DIR/systemd/xwarp-core-firewall.service" /etc/systemd/system/
        systemctl daemon-reload; systemctl enable xwarp-core-firewall.service
      else
        echo "策略已应用于本次启动。请将检出目录放到 /opt/xwarp-install 后再次执行，以持久保存该策略。"
      fi ;;
  30) security_tool diagnostics.py ;;
  31) install_security_units timers ;;
  32) install_security_units knock ;;
  33) security_tool public_surface.py --apply ;;
  0) return 0 ;;
  *) echo_content red "没有这个选项" ;;
  esac
}

if [[ "${XWARP_SOURCE_ONLY:-0}" != "1" ]]; then
  main
fi
