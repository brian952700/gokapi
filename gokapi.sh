#!/usr/bin/env bash
# Save the remaining input before installing a local copy when invoked with curl | bash -s.
if [[ -z ${BASH_SOURCE[0]:-} ]]; then
  set -eu
  src=$(mktemp)
  trap 'rm -f -- "$src"' EXIT
  cat >"$src"
  [[ $(tail -n 1 "$src") == 'main "$@"' ]] || { echo "脚本下载不完整" >&2; exit 1; }
  bash "$src" "$@"
  exit
fi
#!/usr/bin/env bash
set -Eeuo pipefail
IFS=$'\n\t'

readonly GOKAPI_VERSION="2.2.4"
readonly SERVICE_NAME="gokapi"
readonly SERVICE_USER="gokapi"
readonly BINARY_PATH="/usr/local/bin/gokapi"
readonly UNIT_PATH="/etc/systemd/system/gokapi.service"
readonly ENV_PATH="/etc/default/gokapi"
readonly CONFIG_DIR="/etc/gokapi"
readonly DATA_DIR="/var/lib/gokapi"
readonly DEFAULT_PORT="${GOKAPI_PORT:-53842}"
readonly MANAGER=/usr/local/sbin/gk
readonly STATE=/var/lib/gokapi-installer
readonly VERSION_FILE=$STATE/version
readonly SOURCE_URL=https://raw.githubusercontent.com/brian952700/gokapi/main/gokapi.sh
readonly CONFIG=$CONFIG_DIR/config.json

tmp_dir=""
rollback_dir=""
was_active=false
was_enabled=false
migration=false
installed_version=""
effective_port=""
base_url=""
route=/setup
scheme=http
profile=standard
account_origin=new
started=$SECONDS

lock_operations() {
  exec 9>/run/lock/gokapi-installer.lock
  flock -n 9 || die "另一个 Gokapi 管理操作正在运行，请稍后重试。"
}

if [[ -t 1 && -z ${NO_COLOR:-} && ${TERM:-dumb} != "dumb" ]]; then
  readonly RESET=$'\033[0m'
  readonly BOLD=$'\033[1m'
  readonly DIM=$'\033[2m'
  readonly RED=$'\033[31m'
  readonly GREEN=$'\033[32m'
  readonly YELLOW=$'\033[33m'
  readonly BLUE=$'\033[34m'
  readonly CYAN=$'\033[36m'
else
  readonly RESET="" BOLD="" DIM="" RED="" GREEN="" YELLOW="" BLUE="" CYAN=""
fi

print_rule() { printf '%s\n' "  ${DIM}────────────────────────────────────────────${RESET}"; }
info() { printf '  %s●%s %s\n' "$BLUE" "$RESET" "$*"; }
success() { printf '  %s✓%s %s\n' "$GREEN" "$RESET" "$*"; }
warning() { printf '  %s!%s %s\n' "$YELLOW" "$RESET" "$*" >&2; }
error() { printf '  %s✗ %s%s\n' "$RED" "$*" "$RESET" >&2; }
step() { printf '\n  %s[%s/5] %s%s\n' "$CYAN$BOLD" "$1" "$2" "$RESET"; }
# All labels have four full-width characters.
detail() { printf '  %s%s%s    %s\n' "$DIM" "$1" "$RESET" "$2"; }

banner() {
  printf '\n  %sGokapi%s  ·  Debian 文件分享管理工具\n' "$CYAN$BOLD" "$RESET"
  print_rule
}

die() { error "$*"; exit 1; }

usage() {
  banner
  cat <<'EOF'
  gk                         交互菜单
  gk status                  状态与访问地址
  gk start | stop | restart  管理服务
  gk logs                    跟踪日志（Ctrl+C 退出）
  gk backup                  备份配置和环境文件
  gk update [--force]        获取仓库脚本并更新
  gk uninstall               卸载程序，保留设置和数据
  gk purge --yes             清除本脚本管理的本地数据

  bash gokapi.sh install [--light | --force]
  bash gokapi.sh update [--force]  使用当前脚本固定的版本
EOF
}

require_root() {
  [[ ${EUID} -eq 0 ]] || die "请使用 root 运行，或在命令前加 sudo。"
}

check_debian_version() {
  [[ -r /etc/os-release ]] || die "无法读取 /etc/os-release。"
  # shellcheck disable=SC1091
  source /etc/os-release
  [[ ${ID:-} == "debian" ]] ||
    die "本脚本仅支持 Debian；当前系统为 ${PRETTY_NAME:-未知}。"
  [[ ${VERSION_ID:-} =~ ^[0-9]+([.][0-9]+)?$ ]] ||
    die "无法识别 Debian 版本：${VERSION_ID:-未知}。"
  local major_version="${VERSION_ID%%.*}"
  ((10#${major_version} >= 12)) ||
    die "本脚本仅支持 Debian 12 及以上版本；当前系统为 ${PRETTY_NAME:-未知}。"
  systemctl show -p Version --value >/dev/null 2>&1 ||
    die "无法连接 systemd 服务管理器。"
}

validate_port() {
  [[ "$effective_port" =~ ^[0-9]{1,5}$ ]] ||
    die "GOKAPI_PORT 必须是 1 到 65535 之间的整数。"
  ((10#$effective_port >= 1 && 10#$effective_port <= 65535)) ||
    die "GOKAPI_PORT 必须是 1 到 65535 之间的整数。"
}

install_dependencies() {
  local missing=() IFS=' '
  command -v jq >/dev/null 2>&1 || missing+=(jq)
  command -v curl >/dev/null 2>&1 || missing+=(curl)
  command -v unzip >/dev/null 2>&1 || missing+=(unzip)
  command -v ss >/dev/null 2>&1 || missing+=(iproute2)
  dpkg-query -W -f='${Status}' ca-certificates 2>/dev/null | grep -q 'ok installed' || missing+=(ca-certificates)
  if ((${#missing[@]} > 0)); then
    info "需要安装：${missing[*]}"
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${missing[@]}"
    success "依赖安装完成"
  else
    success "系统依赖已就绪"
  fi
}

release_for_arch() {
  local deb_arch
  deb_arch="$(dpkg --print-architecture)"
  case "$deb_arch" in
    amd64)
      RELEASE_ARCH="amd64"
      RELEASE_SHA256="51dbf724c94f8afa0b40fb1ef63a1fe418e7996e7b9536e1f0a5da695b8e18ef"
      ;;
    arm64)
      RELEASE_ARCH="arm64"
      RELEASE_SHA256="9f82cfb96fc48ac9bdfb94584dc6ba4648de1ac4fcd1276d2dd5a7e0f80398f7"
      ;;
    armhf)
      RELEASE_ARCH="arm"
      RELEASE_SHA256="274428207bc4c7946b03f1857d25f5ff40365f82325cf07e41bd5058dce05b72"
      ;;
    riscv64)
      RELEASE_ARCH="riscv64"
      RELEASE_SHA256="8b47cfce6f66f19bea03f4c6256d5a5760819b4308f5a507969b2173cec67136"
      ;;
    *) die "Gokapi v${GOKAPI_VERSION} 没有受支持的 Debian ${deb_arch} 发布包。" ;;
  esac
}

get_temp() {
  if [[ -z "$tmp_dir" ]]; then tmp_dir=$(mktemp -d -t gokapi.XXXXXXXX); fi
}

download_binary() {
  local archive url
  local display=(--silent --show-error)
  get_temp
  archive=$tmp_dir/gokapi.zip
  url="https://github.com/Forceu/Gokapi/releases/download/v${GOKAPI_VERSION}/gokapi-${GOKAPI_VERSION}_linux-${RELEASE_ARCH}.zip"
  if [[ -t 2 && ${TERM:-dumb} != dumb ]]; then display=(--progress-bar --show-error); fi
  curl -q --proto '=https' --proto-redir '=https' --fail --location "${display[@]}" --retry 3 --retry-delay 2 --connect-timeout 10 \
    --max-time 120 --retry-max-time 150 --output "$archive" "$url"
  printf '%s  %s\n' "$RELEASE_SHA256" "$archive" | sha256sum --check --status ||
    die "发布包 SHA-256 校验失败，已停止安装。"
  success "官方发布包校验通过"
}

render_unit() {
  cat <<EOF
[Unit]
Description=Gokapi lightweight file sharing server
Documentation=https://gokapi.readthedocs.io/
Wants=network-online.target
After=network-online.target

[Service]
Type=exec
User=${SERVICE_USER}
Group=${SERVICE_USER}
WorkingDirectory=${DATA_DIR}
EnvironmentFile=-${ENV_PATH}
ExecStart=${BINARY_PATH}
Restart=on-failure
RestartSec=5s
TimeoutStopSec=30s
UMask=0077

NoNewPrivileges=true
PrivateDevices=true
PrivateTmp=true
ProtectControlGroups=true
ProtectHome=true
ProtectKernelModules=true
ProtectKernelTunables=true
ProtectSystem=strict
ReadWritePaths=${CONFIG_DIR} ${DATA_DIR}
RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX
RestrictNamespaces=true
RestrictSUIDSGID=true
LockPersonality=true
CapabilityBoundingSet=

[Install]
WantedBy=multi-user.target
EOF
}

identity() {
  printf '%s:%s:%s:%s\n' "$(id -u gokapi)" "$(getent group gokapi | cut -d: -f3)" \
    "$(stat -c %d-%i "$CONFIG_DIR")" "$(stat -c %d-%i "$DATA_DIR")"
}

check_ownership() {
  local path fragment
  for path in "$STATE" "$MANAGER" "$UNIT_PATH" "$BINARY_PATH" "$ENV_PATH" "$CONFIG_DIR" "$DATA_DIR"; do
    [[ ! -L "$path" ]] || die "存在符号链接，拒绝自动修改 $path"
  done
  fragment=$(systemctl show -p FragmentPath --value "$SERVICE_NAME")
  [[ -z "$fragment" || "$fragment" == "$UNIT_PATH" ]] || die "发现其他来源的服务 $fragment"
  if [[ -e "$UNIT_PATH" ]]; then
    cmp -s "$UNIT_PATH" <(render_unit) || die "服务文件与本脚本不一致，请先核实 $UNIT_PATH"
  fi
  if [[ -d "$STATE" && -f "$STATE/identity" ]]; then
    [[ $(stat -c %u:%a "$STATE") == 0:700 && $(identity) == "$(<"$STATE/identity")" ]] ||
      die "服务账户或数据目录已变更，已停止操作。"
    account_origin=$(<"$STATE/origin")
    if [[ -f "$VERSION_FILE" ]]; then installed_version=$(<"$VERSION_FILE"); fi
    if [[ -e "$MANAGER" ]]; then
      grep -Fxq 'readonly STATE=/var/lib/gokapi-installer' "$MANAGER" || die "已有其他 gk 命令。"
    fi
    if [[ -f "$STATE/removed" && ( -e "$UNIT_PATH" || -e "$BINARY_PATH" ) ]]; then
      die "卸载后发现新的程序或服务，请先核实来源。"
    fi
    return
  fi
  [[ ! -e "$STATE" && ! -e "$MANAGER" ]] || die "管理目录或 gk 已存在，请检查安装来源。"
  # Recognise the previous installer only by its exact root-managed unit and layout.
  if [[ -f "$UNIT_PATH" && -x "$BINARY_PATH" && -f "$ENV_PATH" &&
        -f "$CONFIG_DIR/installed-version" && ! -L "$CONFIG_DIR/installed-version" &&
        $(stat -c %u "$CONFIG_DIR/installed-version") == 0 ]] &&
      grep -Fxq "GOKAPI_CONFIG_DIR=$CONFIG_DIR" "$ENV_PATH" &&
      grep -Fxq "GOKAPI_DATA_DIR=$DATA_DIR/data" "$ENV_PATH" &&
      [[ $(getent passwd gokapi | cut -d: -f6,7) == "$DATA_DIR:/usr/sbin/nologin" ]]; then
    installed_version=$(<"$CONFIG_DIR/installed-version")
    [[ "$installed_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "旧版安装记录异常。"
    account_origin=legacy
    return
  fi
  for path in "$UNIT_PATH" "$BINARY_PATH" "$ENV_PATH" "$CONFIG_DIR" "$DATA_DIR"; do
    [[ ! -e "$path" ]] || die "发现未受本脚本管理的 $path，已停止操作。"
  done
  if id gokapi >/dev/null 2>&1 || getent group gokapi >/dev/null; then
    die "同名账户或组已存在，拒绝自动接管。"
  fi
}

register_installation() {
  [[ ! -f "$STATE/identity" ]] || return 0
  if [[ "$account_origin" == new ]]; then
    useradd --system --user-group --home-dir "$DATA_DIR" --shell /usr/sbin/nologin gokapi
    install -d -o gokapi -g gokapi -m 0750 "$CONFIG_DIR" "$DATA_DIR" "$DATA_DIR/data"
  fi
  install -d -m 0700 "$STATE"
  identity >"$STATE/identity"
  printf '%s\n' "$account_origin" >"$STATE/origin"
  if [[ -n "$installed_version" ]]; then printf '%s\n' "$installed_version" >"$VERSION_FILE"; fi
}

read_settings() {
  local row bind tls chunk parallel memory
  if [[ -f $ENV_PATH ]] && ! grep -Fxq "GOKAPI_CONFIG_DIR=$CONFIG_DIR" "$ENV_PATH"; then
    die "请检查 $ENV_PATH 中的配置目录，本脚本仅管理 $CONFIG_DIR。"
  fi
  if [[ -e "$CONFIG" || -L "$CONFIG" ]]; then
    [[ -f "$CONFIG" && ! -L "$CONFIG" ]] || die "配置文件类型异常。"
    row=$(runuser -u gokapi -- jq -er '
      [.Port, .ServerUrl, .UseSsl, .ChunkSize, .MaxParallelUploads, .MaxMemory] | @tsv
    ' "$CONFIG") || die "无法读取 $CONFIG，请检查 JSON 和权限。"
    IFS=$'\t' read -r bind base_url tls chunk parallel memory <<<"$row"
    effective_port=${bind##*:}
    [[ "$bind" == ":$effective_port" || "$bind" == "127.0.0.1:$effective_port" ||
       "$bind" == "localhost:$effective_port" || "$bind" == "0.0.0.0:$effective_port" ]] ||
      die "无法识别本机监听地址，请检查 config.json 的 Port。"
    [[ "$base_url" =~ ^https?://[^[:space:]@?#]+$ && "$base_url" != *[[:cntrl:]]* ]] ||
      die "请检查 config.json 的 ServerUrl。"
    if [[ "$tls" == true ]]; then scheme=https; fi
    route=/admin
    profile=custom
    if [[ $chunk:$parallel:$memory == 16:2:20 ]]; then profile=light; fi
    if [[ $chunk:$parallel:$memory == 45:3:50 ]]; then profile=standard; fi
  elif [[ -f "$ENV_PATH" ]]; then
    effective_port=$(awk -F= '/^GOKAPI_PORT=/{p=$2} END{print (p=="" ? 53842 : p)}' "$ENV_PATH")
    if grep -Fxq GOKAPI_CHUNK_SIZE_MB=16 "$ENV_PATH"; then profile=light; fi
  else
    effective_port=$DEFAULT_PORT
  fi
  validate_port
  effective_port=$((10#$effective_port))
}

addresses() {
  local ip
  if [[ $route == /admin ]]; then
    detail "管理后台" "${base_url%/}/admin"
  else
    ip=$(hostname -I 2>/dev/null | awk '{print $1}') || ip=""
    ip=${ip:-服务器IP}
    if [[ $ip == *:* ]]; then ip="[$ip]"; fi
    detail "首次配置" "http://$ip:$effective_port/setup"
    detail "管理后台" "完成配置后访问站点的 /admin"
    warning "请先限制配置端口访问，尽快设置管理员。上方为本机地址，公网访问请核对 IP。"
  fi
}

show_settings() {
  local mode=标准
  case $profile in
    light) mode=轻量 ;;
    custom) mode=自定义 ;;
  esac
  detail "上传模式" "$mode"
  detail "监听端口" "$effective_port"
}

listeners() { ss -H -ltnp "sport = :$effective_port"; }

probe_web() {
  local pid sockets code
  pid=$(systemctl show -p MainPID --value "$SERVICE_NAME") || return 1
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
  sockets=$(listeners) || return 1
  [[ "$sockets" == *"pid=$pid,"* ]] || return 1
  code=$(curl -q --insecure --silent --noproxy '*' --max-time 2 \
    --output /dev/null --write-out '%{http_code}' \
    "$scheme://127.0.0.1:$effective_port$route") || return 1
  [[ "$code" == 200 || "$code" == 30[12378] ]] &&
    [[ "$(systemctl show -p MainPID --value "$SERVICE_NAME")" == "$pid" ]]
}

wait_until_ready() {
  local deadline=$((SECONDS + ${1:-30}))
  while ((SECONDS < deadline)); do
    if probe_web; then return 0; fi
    sleep 1
  done
  return 1
}

preflight() {
  local sockets pid path free
  sockets=$(listeners)
  if [[ -n "$sockets" ]]; then
    pid=$(systemctl show -p MainPID --value "$SERVICE_NAME")
    [[ $pid != 0 && $sockets == *"pid=$pid,"* ]] || die "端口 $effective_port 已被其他进程占用。"
  fi
  get_temp
  for path in "$tmp_dir" /usr/local/bin; do
    free=$(df -Pk "$path" | awk 'END {print $4}')
    ((free >= 98304)) || die "$path 可用空间不足 96 MiB。"
  done
}

write_environment() {
  [[ ! -e "$ENV_PATH" ]] || return 0
  {
    printf 'GOKAPI_CONFIG_DIR=%s\nGOKAPI_DATA_DIR=%s/data\nGOKAPI_PORT=%s\n' "$CONFIG_DIR" "$DATA_DIR" "$effective_port"
    if [[ $profile == light ]]; then
      printf '%s\n' GOKAPI_CHUNK_SIZE_MB=16 GOKAPI_MAX_PARALLEL_UPLOADS=2 GOKAPI_MAX_MEMORY_UPLOAD=20
    fi
  } >"$tmp_dir/env"
  install -m 0640 -o root -g gokapi "$tmp_dir/env" "$ENV_PATH"
}

managed_files=("$BINARY_PATH" "$UNIT_PATH" "$ENV_PATH" "$VERSION_FILE" "$MANAGER" "$STATE/removed")

snapshot_installation() {
  local path dest
  for path in "${managed_files[@]}"; do
    if [[ -e "$path" ]]; then
      dest=$stage/${path//\//_}
      # The executable is replaced by rename, never written in place.
      if [[ $path == "$BINARY_PATH" ]] && ln -- "$path" "$dest" 2>/dev/null; then continue; fi
      cp -a -- "$path" "$dest"
    fi
  done
  if systemctl is-active --quiet gokapi; then was_active=true; fi
  if systemctl is-enabled --quiet gokapi; then was_enabled=true; fi
  rollback_dir=$stage
}

restore_installation() {
  local path old
  if [[ -f $UNIT_PATH ]]; then
    systemctl stop gokapi || return 1
    if [[ $was_enabled == false || $migration == true ]]; then systemctl disable gokapi || return 1; fi
  fi
  for path in "${managed_files[@]}"; do
    old=$rollback_dir/${path//\//_}
    if [[ -e $old ]]; then
      if [[ "$old" -ef "$path" ]]; then continue; fi
      if [[ $path == "$BINARY_PATH" ]]; then
        mv -fT -- "$old" "$path" || return 1
      else
        cp -a --remove-destination -- "$old" "$path" || return 1
      fi
    else
      rm -f -- "$path" || return 1
    fi
  done
  systemctl daemon-reload || return 1
  if [[ $migration == true ]]; then
    warning "可能已迁移数据库，服务保持停止并禁用。请核对或恢复备份后再手动启动。"
  elif [[ $was_active == true ]]; then
    systemctl reset-failed gokapi || true
    systemctl start gokapi || return 1
    wait_until_ready || return 1
  fi
}

stage=""
manager_tmp=""
cleanup() {
  local status=$?
  trap - ERR INT TERM
  set +e
  if [[ -n $rollback_dir && $status != 0 ]]; then
    if restore_installation; then
      warning "已还原程序和服务文件。"
    else
      error "自动恢复未完成，请检查备份 $rollback_dir"
      stage=""
    fi
  fi
  if [[ -n $stage ]]; then rm -rf -- "$stage"; fi
  if [[ -n $manager_tmp ]]; then rm -f -- "$manager_tmp"; fi
  if [[ -n $tmp_dir ]]; then rm -rf -- "$tmp_dir"; fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'error "第 $LINENO 行执行失败（退出码 $?）。"' ERR

install_manager() {
  if [[ -f "$MANAGER" ]] && cmp -s "$0" "$MANAGER"; then return 0; fi
  manager_tmp=$(mktemp /usr/local/sbin/.gk.XXXXXXXX)
  install -m 0755 -o root -g root "$0" "$manager_tmp"
  mv -fT "$manager_tmp" "$MANAGER"
  manager_tmp=""
}

install_gokapi() {
  local option=${1:-} cross=false
  banner
  step 1 "核对系统和安装记录"
  check_debian_version
  release_for_arch
  check_ownership
  if [[ $option == --light ]]; then
    [[ ! -e $ENV_PATH && ! -e $CONFIG ]] || die "已有设置，未覆盖上传参数。请根据 README 调整。"
    profile=light
  fi
  if [[ -s "$CONFIG" && "$installed_version" != "$GOKAPI_VERSION" ]]; then
    [[ ${GOKAPI_BACKUP_CONFIRMED:-} == 1 ]] ||
      die "请先完整备份配置、上传文件和数据库，然后用 GOKAPI_BACKUP_CONFIRMED=1 重试。"
    cross=true
  fi
  detail "系统版本" "$PRETTY_NAME · $RELEASE_ARCH"
  detail "目标版本" "v$GOKAPI_VERSION"

  step 2 "检查依赖和配置"
  install_dependencies
  read_settings
  show_settings
  if [[ $option != --force && $installed_version == "$GOKAPI_VERSION" && ! -f $STATE/removed ]]; then
    [[ -x $BINARY_PATH && -f $UNIT_PATH && -f $ENV_PATH ]] ||
      die "安装文件缺失，请检查后使用 install --force 修复。"
    register_installation
    install_manager
    systemctl is-active --quiet gokapi || die "服务未运行。请用 gk status 检查，或用 gk start 启动。"
    wait_until_ready 5 || die "服务暂未响应，未重装或重启。请用 gk logs 检查日志。"
    success "当前版本已就绪，跳过下载和重启。"
  else
    preflight
    step 3 "下载并验证 Gokapi"
    download_binary
    stage=$(mktemp -d "$BINARY_PATH.stage.XXXXXXXX")
    unzip -p "$tmp_dir/gokapi.zip" gokapi >"$stage/new"
    [[ -s $stage/new ]] || die "发布包内缺少程序。"
    chmod 0755 "$stage/new"
    step 4 "安装程序和管理命令"
    register_installation
    snapshot_installation
    mv -fT "$stage/new" "$BINARY_PATH"
    write_environment
    render_unit >"$tmp_dir/unit"
    install -m 0644 "$tmp_dir/unit" "$UNIT_PATH"
    install_manager
    step 5 "验证本机服务"
    systemctl daemon-reload
    migration=$cross
    systemctl restart gokapi
    if ! wait_until_ready; then
      journalctl -u gokapi -n 15 --no-pager >&2 || true
      die "服务未就绪，请检查日志和端口。"
    fi
    if [[ $was_enabled == true || -z $installed_version || -f $STATE/removed ]]; then
      systemctl enable gokapi
    fi
    printf '%s\n' "$GOKAPI_VERSION" >"$STATE/version.new"
    mv -fT "$STATE/version.new" "$VERSION_FILE"
    rm -f "$STATE/removed"
    rollback_dir=""
    success "Gokapi v$GOKAPI_VERSION 已就绪"
  fi
  print_rule
  addresses
  detail "管理命令" "gk"
  detail "本次耗时" "$((SECONDS - started)) 秒"
  print_rule
}

show_status() {
  local key value active=未知 enabled=未知 ram=未知 since=未知
  read_settings
  while IFS='=' read -r key value; do
    case $key in
      ActiveState) active=$value ;;
      UnitFileState) enabled=$value ;;
      MemoryCurrent) if [[ $value =~ ^[0-9]+$ ]]; then ram="$((value/1048576)) MiB"; fi ;;
      ActiveEnterTimestamp) since=${value:-无} ;;
    esac
  done < <(systemctl show gokapi -p ActiveState -p UnitFileState -p MemoryCurrent -p ActiveEnterTimestamp)
  banner
  detail "当前版本" "v$installed_version"
  local running=false
  case $active in
    active) running=true; active="${GREEN}运行中${RESET}" ;;
    inactive) active="${YELLOW}已停止${RESET}" ;;
    failed) active="${RED}启动失败${RESET}" ;;
  esac
  case $enabled in enabled) enabled=已启用 ;; disabled) enabled=已禁用 ;; esac
  detail "服务状态" "$active"
  detail "开机启动" "$enabled"
  if [[ $running == true ]]; then
    detail "服务内存" "$ram"
    detail "启动时间" "$since"
    if probe_web; then success "本机 Web 服务响应正常"; else warning "本机 Web 服务未就绪，请用 gk logs 检查。"; fi
  fi
  show_settings
  addresses
  print_rule
}

backup_config() {
  local out
  install -d -m 0700 /var/backups/gokapi
  out=$(mktemp /var/backups/gokapi/config-XXXXXXXX.tar.gz)
  if ! tar -czf "$out" -C / etc/gokapi etc/default/gokapi; then
    rm -f "$out"
    die "配置备份失败。"
  fi
  success "配置备份 $out"
  warning "备份包含敏感设置。数据库及上传文件请另做一致性备份。"
}

uninstall_gokapi() {
  if [[ -f $UNIT_PATH ]]; then systemctl disable --now gokapi; fi
  touch "$STATE/removed"
  rm -f -- "$UNIT_PATH" "$BINARY_PATH" "$MANAGER"
  systemctl daemon-reload
  success "程序和管理命令已卸载。"
  if [[ $1 == purge ]]; then
    rm -rf -- "$CONFIG_DIR" "$DATA_DIR"
    rm -f -- "$ENV_PATH"
    if [[ $account_origin == new ]]; then
      userdel gokapi
      if getent group gokapi >/dev/null; then groupdel gokapi; fi
    else
      warning "旧版安装账户的来源无法验证，保留账户和组。"
    fi
    rm -rf -- "$STATE"
    success "已清除本地配置和数据。外部存储及独立备份未删除。"
  else
    warning "保留 $CONFIG_DIR、$ENV_PATH、$DATA_DIR 和安装记录。"
  fi
}

update_manager() {
  get_temp
  local src=$tmp_dir/gokapi.sh
  info "正在获取 brian952700/gokapi 主分支脚本"
  curl -q -fsSL --proto '=https' --proto-redir '=https' --max-time 60 --retry 2 -o "$src" "$SOURCE_URL"
  [[ $(tail -n 1 "$src") == 'main "$@"' ]] || die "脚本不完整。"
  bash -n "$src"
  bash "$src" update "$@"
}

menu() {
  local choice confirm
  show_status
  printf '%s\n' '  1  启动服务      2  停止服务      3  重启服务' \
    '  4  查看状态      5  实时日志      6  检查并更新' \
    '  7  备份配置      8  卸载程序      0  退出' ''
  read -rp '  请选择 [0-8]  ' choice || return 0
  case $choice in
    1) main start ;;
    2) main stop ;;
    3) main restart ;;
    4) main status ;;
    5) main logs ;;
    6) main update ;;
    7) main backup ;;
    8) read -rp '  确认卸载并保留数据？[y/N] ' confirm || return 0
       if [[ $confirm == [yY] ]]; then main uninstall; fi ;;
    0|"") return 0 ;;
    *) die "请选择 0 至 8。" ;;
  esac
}

main() {
  local action=${1:-}
  if [[ -z $action && $0 -ef $MANAGER && -t 0 ]]; then action=menu; fi
  case $action in
    ""|-h|--help|help) usage; return ;;
    install|update)
      [[ $# == 1 || ( $# == 2 && ( $2 == --force || ( $action == install && $2 == --light ) ) ) ]] ||
        die "参数错误，请查看 --help。"
      require_root
      if [[ $action == update && $0 -ef $MANAGER ]]; then
        update_manager "${@:2}"
      else
        lock_operations
        install_gokapi "${2:-}"
      fi
      return ;;
    purge) [[ $# == 2 && $2 == --yes ]] || die "将删除本地配置和全部上传文件，确认后运行 purge --yes。" ;;
    status|start|stop|restart|logs|backup|uninstall|menu) (( $# <= 1 )) || die "多余参数。" ;;
    *) usage >&2; exit 2 ;;
  esac
  require_root
  case $action in status|logs|menu) ;; *) lock_operations ;; esac
  check_ownership
  [[ -f $STATE/identity ]] || die "未发现新版安装记录，请先运行 install。"
  if [[ $action != purge && $action != uninstall && -f $STATE/removed ]]; then
    die "程序已卸载，请重新安装。"
  fi
  case $action in
    menu) menu ;;
    status) show_status ;;
    logs) journalctl -u gokapi -n 50 -f ;;
    backup) backup_config ;;
    stop) systemctl stop gokapi; success "服务已停止" ;;
    start|restart)
      read_settings
      systemctl "$action" gokapi
      wait_until_ready || die "服务未就绪，请用 gk logs 查看日志。"
      success "服务已就绪"
      addresses ;;
    uninstall|purge) uninstall_gokapi "$action" ;;
  esac
}

main "$@"
