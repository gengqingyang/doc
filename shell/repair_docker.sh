#!/bin/bash

# `sh repair-docker.sh` ignores the shebang. Re-enter non-POSIX Bash before
# the current shell reaches Bash-only arrays, [[ ]], or process substitution.
repair_docker_need_bash=0
if [ -z "${BASH_VERSION:-}" ]; then
    repair_docker_need_bash=1
else
    case ":${SHELLOPTS:-}:" in
        *:posix:*) repair_docker_need_bash=1 ;;
    esac
fi
if [ "$repair_docker_need_bash" -eq 1 ]; then
    if [ ! -x /bin/bash ]; then
        printf '阶段: COMMAND_CHECK\n'
        printf '修复异常总结:\n'
        printf '%s\n' '缺少必要命令;/bin/bash 不存在，Docker 修复脚本无法运行;SCRIPT_COMMAND_MISSING;否'
        exit 1
    fi
    exec /bin/bash "$0" "$@"
fi
unset repair_docker_need_bash

set -uo pipefail

readonly PACKAGE_URL="http://302-galaxy-rpm.xinqiucc.com/migrate/docker/docker-26.1.4.tgz"
readonly PACKAGE_NAME="docker-26.1.4.tgz"
readonly TARGET_DIR="/usr/bin"
readonly DOCKER_SYSTEMD_UNIT="/etc/systemd/system/docker.service"
readonly CONTAINERD_SYSTEMD_UNIT="/etc/systemd/system/containerd.service"
readonly DOCKER_CONFIG="/etc/docker/daemon.json"
readonly CONTAINERD_CONFIG="/etc/containerd/config.toml"
readonly DOCKER_LOG="/var/log/docker-repair-dockerd.log"
readonly DOCKER_PROVIDER_FILE="/etc/xyapp/.docker-provider"
readonly PRIMARY_SN_FILE="/tmp/.efusn_sn"
readonly SECONDARY_SN_FILE="/etc/xyapp/.efuse_sn"
readonly DOCKER_PLUGIN_NAME="plugin-dockerd"
readonly WORK_BASE="/var/tmp"
readonly MAX_PACKAGE_BYTES=268435456
readonly PROCESS_STOP_TIMEOUT=10
readonly START_TIMEOUT=30
readonly DOCKER_BINARIES=(
    containerd
    containerd-shim-runc-v2
    ctr
    docker
    dockerd
    docker-init
    docker-proxy
    runc
)

PHASE="ARGUMENT_CHECK"
TEMP_DIR=""
ARCHIVE_PATH=""
EXTRACT_DIR=""
STAGE_DIR=""
TEMP_CREATED=0
STAGE_CREATED=0
FAILURE_CODE=""
FAILURE_SUMMARY=""
FAILURE_DETAIL=""
FAILURE_REMEDIATION="否"
FAILURE_PHASE=""
CLEANUP_CODE=""
CLEANUP_SUMMARY=""
CLEANUP_DETAIL=""
CLEANUP_REMEDIATION="是"
REPORT_PRINTED=0
FINALIZED=0
INTERRUPTED=0
SIGNAL_NAME=""
RUNNING_SYSTEM_PIDS=""
RUNNING_PLUGIN_PIDS=""

log_info() {
    printf '[信息] %s\n' "$*" >&2
}

log_warn() {
    printf '[警告] %s\n' "$*" >&2
}

usage() {
    printf '%s\n' \
        '用法: repair_docker.sh' \
        '' \
        '卸载系统软件包提供的 Docker，并将 Docker 26.1.4 静态二进制安装到 /usr/bin。' \
        '不会删除 /var/lib/docker；安装后会重建系统配置、启动并验证 Docker 26.1.4。'
}

sanitize_diagnostic() {
    local value="$1"
    local cleaned=""
    local char
    local index

    for ((index = 0; index < ${#value}; index++)); do
        char=${value:index:1}
        case "$char" in
            ';') cleaned="${cleaned}，" ;;
            [[:cntrl:]]) cleaned="${cleaned} " ;;
            *) cleaned="${cleaned}${char}" ;;
        esac
    done
    while [[ "$cleaned" == *"  "* ]]; do
        cleaned=${cleaned//  / }
    done
    printf '%s' "$cleaned"
}

record_failure() {
    local code="$1"
    local summary="$2"
    local detail="$3"
    local remediation="${4:-否}"

    [[ -z "$FAILURE_CODE" ]] || return 0
    [[ "$code" =~ ^SCRIPT_[A-Z0-9_]+$ ]] || code="SCRIPT_INTERNAL_ERROR_CODE"
    case "$remediation" in
        是|否) ;;
        *) remediation="否" ;;
    esac
    FAILURE_CODE="$code"
    FAILURE_PHASE="$PHASE"
    FAILURE_SUMMARY="$(sanitize_diagnostic "$summary")"
    FAILURE_DETAIL="$(sanitize_diagnostic "$detail")"
    FAILURE_REMEDIATION="$remediation"
    printf '[错误] %s: %s\n' "$FAILURE_CODE" "$FAILURE_DETAIL" >&2
}

record_cleanup_failure() {
    local detail="$1"

    [[ -z "$CLEANUP_CODE" ]] || return 0
    CLEANUP_CODE="SCRIPT_CLEANUP_SECONDARY"
    CLEANUP_SUMMARY="清理临时文件失败"
    CLEANUP_DETAIL="$(sanitize_diagnostic "$detail")"
    printf '[错误] %s: %s\n' "$CLEANUP_CODE" "$CLEANUP_DETAIL" >&2
}

print_failure_report() {
    [[ "$REPORT_PRINTED" -eq 0 ]] || return 0
    REPORT_PRINTED=1
    if [[ -z "$FAILURE_CODE" ]]; then
        record_failure "SCRIPT_UNEXPECTED_EXIT_REPORT" "脚本意外退出" \
            "脚本在阶段 $PHASE 未记录明确原因即退出" "否"
    fi
    printf '阶段: %s\n' "$(sanitize_diagnostic "${FAILURE_PHASE:-$PHASE}")"
    if [[ "$INTERRUPTED" -eq 1 ]]; then
        printf '中断信号: %s\n' "$(sanitize_diagnostic "$SIGNAL_NAME")"
    fi
    printf '修复异常总结:\n'
    printf '%s;%s;%s;%s\n' \
        "$FAILURE_SUMMARY" "$FAILURE_DETAIL" "$FAILURE_CODE" "$FAILURE_REMEDIATION"
    if [[ -n "$CLEANUP_CODE" ]]; then
        printf '%s;%s;%s;%s\n' \
            "$CLEANUP_SUMMARY" "$CLEANUP_DETAIL" "$CLEANUP_CODE" "$CLEANUP_REMEDIATION"
    fi
}

cleanup_paths() {
    local cleanup_failed=0

    if [[ "$STAGE_CREATED" -eq 1 && -n "$STAGE_DIR" ]]; then
        if [[ "$STAGE_DIR" =~ ^/usr/bin/\.repair-docker\.[0-9]+$ &&
              -d "$STAGE_DIR" && ! -L "$STAGE_DIR" ]]; then
            rm -rf -- "$STAGE_DIR" || {
                record_cleanup_failure "无法删除安装暂存目录: $STAGE_DIR"
                cleanup_failed=1
            }
        elif [[ -e "$STAGE_DIR" || -L "$STAGE_DIR" ]]; then
            record_cleanup_failure "安装暂存路径不安全，拒绝递归删除: $STAGE_DIR"
            cleanup_failed=1
        fi
        STAGE_CREATED=0
    fi

    if [[ "$TEMP_CREATED" -eq 1 && -n "$TEMP_DIR" ]]; then
        if [[ "$TEMP_DIR" =~ ^/var/tmp/repair-docker\.[A-Za-z0-9]+$ &&
              -d "$TEMP_DIR" && ! -L "$TEMP_DIR" ]]; then
            rm -rf -- "$TEMP_DIR" || {
                record_cleanup_failure "无法删除临时工作目录: $TEMP_DIR"
                cleanup_failed=1
            }
        elif [[ -e "$TEMP_DIR" || -L "$TEMP_DIR" ]]; then
            record_cleanup_failure "临时工作路径不安全，拒绝递归删除: $TEMP_DIR"
            cleanup_failed=1
        fi
        TEMP_CREATED=0
    fi
    return "$cleanup_failed"
}

on_signal() {
    local signal_name="$1"

    INTERRUPTED=1
    SIGNAL_NAME="$signal_name"
    record_failure "SCRIPT_INTERRUPT" "Docker 修复被信号中断" \
        "收到 $signal_name 信号，当前阶段为 $PHASE" "是"
    exit 1
}

on_exit() {
    local status=$?

    trap - EXIT HUP INT TERM
    if [[ "$FINALIZED" -eq 0 ]]; then
        if [[ -z "$FAILURE_CODE" ]]; then
            record_failure "SCRIPT_UNEXPECTED_EXIT" "脚本意外退出" \
                "脚本在阶段 $PHASE 以状态 $status 意外退出" "是"
        fi
        cleanup_paths || true
        print_failure_report
        exit 1
    fi
    return "$status"
}

check_commands() {
    local command_name

    for command_name in tar mktemp mkdir chmod install mv rm wc tr od readlink uname cmp \
            kill sleep nohup; do
        if ! command -v "$command_name" >/dev/null 2>&1; then
            record_failure "SCRIPT_COMMAND_MISSING" "缺少必要命令" \
                "Docker 修复前检查发现命令不可用: $command_name" "否"
            return 1
        fi
    done
    if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
        record_failure "SCRIPT_DOWNLOADER_UNAVAILABLE" "下载工具不可用" \
            "系统中未找到 curl 或 wget，无法下载安装包" "否"
        return 1
    fi
    return 0
}

create_workspace() {
    if [[ ! -d "$WORK_BASE" || -L "$WORK_BASE" ]]; then
        record_failure "SCRIPT_WORKSPACE_BASE" "临时工作目录不可用" \
            "$WORK_BASE 不存在、不是目录或属于符号链接" "否"
        return 1
    fi
    if ! TEMP_DIR="$(mktemp -d "$WORK_BASE/repair-docker.XXXXXX")"; then
        TEMP_DIR=""
        record_failure "SCRIPT_WORKSPACE_CREATE" "临时工作目录创建失败" \
            "mktemp 无法在 $WORK_BASE 创建 Docker 修复工作目录" "否"
        return 1
    fi
    if [[ ! "$TEMP_DIR" =~ ^/var/tmp/repair-docker\.[A-Za-z0-9]+$ ||
          ! -d "$TEMP_DIR" || -L "$TEMP_DIR" ]]; then
        record_failure "SCRIPT_WORKSPACE_UNSAFE" "临时工作目录不安全" \
            "mktemp 返回了不符合预期的路径: $TEMP_DIR" "否"
        return 1
    fi
    TEMP_CREATED=1
    chmod 700 "$TEMP_DIR" || {
        record_failure "SCRIPT_WORKSPACE_PERMISSION" "临时工作目录权限设置失败" \
            "无法将 $TEMP_DIR 权限设置为 0700" "否"
        return 1
    }
    ARCHIVE_PATH="$TEMP_DIR/$PACKAGE_NAME"
    EXTRACT_DIR="$TEMP_DIR/extracted"
    return 0
}

download_package() {
    local size

    log_info "正在下载 Docker 26.1.4 静态二进制包"
    log_warn "安装包使用 HTTP 下载且未提供可信校验值，将严格校验压缩包结构和二进制架构"
    if command -v curl >/dev/null 2>&1; then
        if ! curl --fail --location --silent --show-error \
                --connect-timeout 15 --max-time 1800 --max-filesize "$MAX_PACKAGE_BYTES" \
                --proto '=http,https' --proto-redir '=http,https' \
                --output "$ARCHIVE_PATH" --url "$PACKAGE_URL"; then
            record_failure "SCRIPT_PACKAGE_DOWNLOAD" "Docker 安装包下载失败" \
                "无法从固定地址下载 $PACKAGE_NAME" "否"
            return 1
        fi
    elif ! wget --quiet --timeout=30 --tries=3 \
            --output-document="$ARCHIVE_PATH" "$PACKAGE_URL"; then
        record_failure "SCRIPT_PACKAGE_DOWNLOAD" "Docker 安装包下载失败" \
            "无法从固定地址下载 $PACKAGE_NAME" "否"
        return 1
    fi

    if [[ ! -f "$ARCHIVE_PATH" || -L "$ARCHIVE_PATH" ]]; then
        record_failure "SCRIPT_PACKAGE_FILE" "Docker 安装包类型异常" \
            "下载结果不是普通文件: $ARCHIVE_PATH" "否"
        return 1
    fi
    size=$(wc -c < "$ARCHIVE_PATH" 2>/dev/null) || size=0
    size=${size//[[:space:]]/}
    if [[ ! "$size" =~ ^[0-9]+$ || "$size" -eq 0 ||
          "$size" -gt "$MAX_PACKAGE_BYTES" ]]; then
        record_failure "SCRIPT_PACKAGE_SIZE" "Docker 安装包大小异常" \
            "下载文件大小不在允许范围 1..$MAX_PACKAGE_BYTES 字节内: ${size:-unknown}" "否"
        return 1
    fi
    log_info "Docker 安装包下载完成，大小为 $size 字节"
    return 0
}

validate_archive_members() {
    local member
    local normalized
    local verbose_line
    local binary
    local count
    local list_file="$TEMP_DIR/archive.list"
    local normalized_file="$TEMP_DIR/archive.normalized"
    local verbose_file="$TEMP_DIR/archive.verbose"

    if ! tar -tzf "$ARCHIVE_PATH" > "$list_file" 2>/dev/null ||
            ! tar -tvzf "$ARCHIVE_PATH" > "$verbose_file" 2>/dev/null; then
        record_failure "SCRIPT_ARCHIVE_READ" "Docker 安装包无法读取" \
            "$PACKAGE_NAME 不是可正常读取的 gzip tar 压缩包" "否"
        return 1
    fi
    : > "$normalized_file" || {
        record_failure "SCRIPT_ARCHIVE_LIST" "无法记录压缩包成员" \
            "临时目录中的成员清单文件不可写" "否"
        return 1
    }

    while IFS= read -r verbose_line || [[ -n "$verbose_line" ]]; do
        case "${verbose_line:0:1}" in
            -|d) ;;
            *)
                record_failure "SCRIPT_ARCHIVE_TYPE" "Docker 安装包包含不安全成员" \
                    "压缩包包含符号链接、硬链接或其他非普通文件成员" "否"
                return 1
                ;;
        esac
    done < "$verbose_file"

    while IFS= read -r member || [[ -n "$member" ]]; do
        normalized=${member#./}
        case "$normalized" in
            docker|docker/) ;;
            docker/containerd|docker/containerd-shim-runc-v2|docker/ctr|\
            docker/docker|docker/dockerd|docker/docker-init|docker/docker-proxy|docker/runc) ;;
            *)
                record_failure "SCRIPT_ARCHIVE_MEMBER" "Docker 安装包成员异常" \
                    "压缩包包含白名单外路径: $normalized" "否"
                return 1
                ;;
        esac
        printf '%s\n' "$normalized" >> "$normalized_file" || return 1
    done < "$list_file"

    for binary in "${DOCKER_BINARIES[@]}"; do
        count=0
        while IFS= read -r member || [[ -n "$member" ]]; do
            [[ "$member" == "docker/$binary" ]] && count=$((count + 1))
        done < "$normalized_file"
        if [[ "$count" -ne 1 ]]; then
            record_failure "SCRIPT_ARCHIVE_CONTENT" "Docker 安装包内容不完整" \
                "压缩包成员 docker/$binary 应出现一次，实际出现 $count 次" "否"
            return 1
        fi
    done
    return 0
}

expected_elf_machine() {
    case "$(uname -m 2>/dev/null)" in
        x86_64|amd64) printf '62\n' ;;
        aarch64|arm64) printf '183\n' ;;
        armv6l|armv7l|arm) printf '40\n' ;;
        *) return 1 ;;
    esac
}

validate_extracted_binaries() {
    local expected_machine
    local binary
    local magic1 magic2 magic3 magic4 machine_low machine_high

    if ! expected_machine=$(expected_elf_machine); then
        record_failure "SCRIPT_ARCH_UNSUPPORTED" "当前系统架构不受支持" \
            "无法识别系统架构: $(uname -m 2>/dev/null || printf unknown)" "否"
        return 1
    fi
    if ! mkdir -m 700 "$EXTRACT_DIR"; then
        record_failure "SCRIPT_EXTRACT_DIRECTORY" "解压目录创建失败" \
            "无法创建临时解压目录: $EXTRACT_DIR" "否"
        return 1
    fi
    if ! tar -xzf "$ARCHIVE_PATH" -C "$EXTRACT_DIR"; then
        record_failure "SCRIPT_PACKAGE_EXTRACT" "Docker 安装包解压失败" \
            "无法将 $PACKAGE_NAME 解压到临时工作目录" "否"
        return 1
    fi
    if [[ ! -d "$EXTRACT_DIR/docker" || -L "$EXTRACT_DIR/docker" ]]; then
        record_failure "SCRIPT_EXTRACT_LAYOUT" "Docker 安装包目录结构异常" \
            "解压结果缺少非符号链接目录 docker" "否"
        return 1
    fi

    for binary in "${DOCKER_BINARIES[@]}"; do
        if [[ ! -f "$EXTRACT_DIR/docker/$binary" || -L "$EXTRACT_DIR/docker/$binary" ]]; then
            record_failure "SCRIPT_BINARY_TYPE" "Docker 二进制文件类型异常" \
                "docker/$binary 不是普通文件或属于符号链接" "否"
            return 1
        fi
        read -r magic1 magic2 magic3 magic4 < <(
            od -An -tu1 -N4 "$EXTRACT_DIR/docker/$binary" 2>/dev/null
        ) || true
        read -r machine_low machine_high < <(
            od -An -tu1 -j18 -N2 "$EXTRACT_DIR/docker/$binary" 2>/dev/null
        ) || true
        if [[ "$magic1 $magic2 $magic3 $magic4" != "127 69 76 70" ||
              "$machine_low" != "$expected_machine" || "$machine_high" != "0" ]]; then
            record_failure "SCRIPT_BINARY_ARCH" "Docker 二进制架构不匹配" \
                "docker/$binary 不是当前系统架构对应的 ELF 二进制" "否"
            return 1
        fi
        chmod 755 "$EXTRACT_DIR/docker/$binary" || {
            record_failure "SCRIPT_BINARY_MODE" "Docker 二进制权限设置失败" \
                "无法为 docker/$binary 设置可执行权限" "否"
            return 1
        }
    done
    if ! rm -f -- "$ARCHIVE_PATH"; then
        record_failure "SCRIPT_ARCHIVE_CLEANUP" "Docker 安装包临时文件清理失败" \
            "解压校验后无法删除临时安装包: $ARCHIVE_PATH" "否"
        return 1
    fi
    log_info "Docker 安装包结构和二进制架构校验通过"
    return 0
}

scan_docker_processes() {
    local process_dir
    local comm
    local executable
    local pid

    RUNNING_SYSTEM_PIDS=""
    RUNNING_PLUGIN_PIDS=""
    for process_dir in /proc/[0-9]*; do
        [[ -d "$process_dir" ]] || continue
        comm=""
        { IFS= read -r comm < "$process_dir/comm"; } 2>/dev/null || true
        executable=$(readlink "$process_dir/exe" 2>/dev/null || true)
        case "$comm" in
            dockerd|containerd|containerd-shim*|docker-proxy) ;;
            *)
                case "$executable" in
                    */dockerd|*/dockerd\ \(deleted\)|*/containerd|\
                    */containerd\ \(deleted\)|*/containerd-shim*|*/docker-proxy|\
                    */docker-proxy\ \(deleted\)) ;;
                    *) continue ;;
                esac
                ;;
        esac
        pid=${process_dir##*/}
        case "$executable" in
            /xyapp/*|/app/*|*/miner.plugin-dockerd.ipk/*|*/plugin-dockerd*.ipk/*)
                RUNNING_PLUGIN_PIDS="${RUNNING_PLUGIN_PIDS}${RUNNING_PLUGIN_PIDS:+,}$pid"
                ;;
            *)
                RUNNING_SYSTEM_PIDS="${RUNNING_SYSTEM_PIDS}${RUNNING_SYSTEM_PIDS:+,}$pid"
                ;;
        esac
    done
}

is_current_system_docker_pid() {
    local pid="$1"
    local comm=""
    local executable=""

    [[ "$pid" =~ ^[0-9]+$ && -d "/proc/$pid" ]] || return 1
    { IFS= read -r comm < "/proc/$pid/comm"; } 2>/dev/null || return 1
    executable=$(readlink "/proc/$pid/exe" 2>/dev/null || true)
    case "$comm" in
        dockerd|containerd|containerd-shim*|docker-proxy) ;;
        *) return 1 ;;
    esac
    case "$executable" in
        /xyapp/*|/app/*|*/miner.plugin-dockerd.ipk/*|*/plugin-dockerd*.ipk/*)
            return 1
            ;;
    esac
    return 0
}

cleanup_system_docker_processes() {
    local attempt
    local pid
    local -a process_pids=()

    scan_docker_processes
    if [[ -n "$RUNNING_PLUGIN_PIDS" ]]; then
        record_failure "SCRIPT_PLUGIN_DOCKER_RUNNING" "检测到插件 Docker 进程" \
            "插件目录中的 Docker 相关进程仍在运行，PID: $RUNNING_PLUGIN_PIDS；拒绝误杀" "否"
        return 1
    fi
    if [[ -z "$RUNNING_SYSTEM_PIDS" ]]; then
        log_info "未发现系统 Docker 残余进程"
        return 0
    fi

    IFS=, read -r -a process_pids <<< "$RUNNING_SYSTEM_PIDS"
    log_warn "正在终止系统 Docker 残余进程，PID: $RUNNING_SYSTEM_PIDS"
    for pid in "${process_pids[@]}"; do
        is_current_system_docker_pid "$pid" && kill -TERM "$pid" 2>/dev/null || true
    done

    for ((attempt = 0; attempt < PROCESS_STOP_TIMEOUT; attempt++)); do
        sleep 1
        scan_docker_processes
        if [[ -n "$RUNNING_PLUGIN_PIDS" ]]; then
            record_failure "SCRIPT_PLUGIN_DOCKER_STARTED" "清理期间检测到插件 Docker" \
                "插件目录中的 Docker 相关进程正在运行，PID: $RUNNING_PLUGIN_PIDS" "是"
            return 1
        fi
        [[ -z "$RUNNING_SYSTEM_PIDS" ]] && {
            log_info "系统 Docker 残余进程已退出"
            return 0
        }
    done

    IFS=, read -r -a process_pids <<< "$RUNNING_SYSTEM_PIDS"
    log_warn "Docker 进程在 ${PROCESS_STOP_TIMEOUT} 秒内未退出，正在强制终止，PID: $RUNNING_SYSTEM_PIDS"
    for pid in "${process_pids[@]}"; do
        is_current_system_docker_pid "$pid" && kill -KILL "$pid" 2>/dev/null || true
    done
    sleep 1
    scan_docker_processes
    if [[ -n "$RUNNING_PLUGIN_PIDS" ]]; then
        record_failure "SCRIPT_PLUGIN_DOCKER_STARTED" "清理期间检测到插件 Docker" \
            "插件目录中的 Docker 相关进程正在运行，PID: $RUNNING_PLUGIN_PIDS" "是"
        return 1
    fi
    if [[ -n "$RUNNING_SYSTEM_PIDS" ]]; then
        record_failure "SCRIPT_PROCESS_CLEANUP" "Docker 残余进程清理失败" \
            "发送 KILL 后仍检测到系统 Docker 相关进程，PID: $RUNNING_SYSTEM_PIDS" "是"
        return 1
    fi
    log_info "系统 Docker 残余进程已强制清理"
    return 0
}

prepare_install_stage() {
    local binary

    if [[ ! -d "$TARGET_DIR" || -L "$TARGET_DIR" ]]; then
        record_failure "SCRIPT_TARGET_DIRECTORY" "Docker 安装目录不安全" \
            "$TARGET_DIR 不存在、不是目录或属于符号链接" "是"
        return 1
    fi
    STAGE_DIR="$TARGET_DIR/.repair-docker.$$"
    if [[ -e "$STAGE_DIR" || -L "$STAGE_DIR" ]] || ! mkdir -m 700 "$STAGE_DIR"; then
        record_failure "SCRIPT_INSTALL_STAGE" "安装暂存目录创建失败" \
            "无法安全创建安装暂存目录: $STAGE_DIR" "是"
        return 1
    fi
    STAGE_CREATED=1
    for binary in "${DOCKER_BINARIES[@]}"; do
        [[ -f "$EXTRACT_DIR/docker/$binary" &&
           ! -L "$EXTRACT_DIR/docker/$binary" &&
           -x "$EXTRACT_DIR/docker/$binary" ]] || {
            record_failure "SCRIPT_INSTALL_STAGE_COPY" "Docker 二进制暂存失败" \
                "安装前检查发现 docker/$binary 不可用" "是"
            return 1
        }
    done
    log_info "新 Docker 二进制已完成安装前检查"
    return 0
}

stop_system_docker() {
    local unit
    local service_name

    scan_docker_processes
    if [[ -n "$RUNNING_PLUGIN_PIDS" ]]; then
        record_failure "SCRIPT_PLUGIN_DOCKER_RUNNING" "检测到插件 Docker 进程" \
            "插件目录中的 Docker 相关进程正在运行，PID: $RUNNING_PLUGIN_PIDS；拒绝按系统 Docker 修复" "否"
        return 1
    fi
    if command -v systemctl >/dev/null 2>&1; then
        for unit in docker.service docker.socket containerd.service; do
            if systemctl is-active --quiet "$unit" 2>/dev/null; then
                log_info "正在停止 $unit"
                if ! systemctl stop "$unit" >&2; then
                    record_failure "SCRIPT_SERVICE_STOP" "Docker 服务停止失败" \
                        "systemctl 无法停止 $unit" "是"
                    return 1
                fi
            fi
        done
    elif command -v service >/dev/null 2>&1; then
        for service_name in docker containerd; do
            if service "$service_name" status >/dev/null 2>&1; then
                log_info "正在停止 $service_name 服务"
                if ! service "$service_name" stop >&2; then
                    record_failure "SCRIPT_SERVICE_STOP" "Docker 服务停止失败" \
                        "service 无法停止 $service_name" "是"
                    return 1
                fi
            fi
        done
    fi
    return 0
}

uninstall_debian_packages() {
    local package
    local status
    local -a installed=()
    local -a candidates=(
        docker-ce docker-ce-cli docker-ce-rootless-extras docker-buildx-plugin
        docker-compose-plugin docker.io docker-doc docker-compose
        containerd.io containerd runc
    )

    command -v dpkg-query >/dev/null 2>&1 || return 2
    command -v apt-get >/dev/null 2>&1 || return 2
    for package in "${candidates[@]}"; do
        status=$(dpkg-query -W -f='${Status}' "$package" 2>/dev/null || true)
        [[ "$status" == "install ok installed" ]] && installed+=("$package")
    done
    if [[ "${#installed[@]}" -eq 0 ]]; then
        return 3
    fi
    log_info "正在卸载系统 Docker 软件包: ${installed[*]}"
    if ! DEBIAN_FRONTEND=noninteractive apt-get remove -y "${installed[@]}" >&2; then
        record_failure "SCRIPT_PACKAGE_UNINSTALL" "系统 Docker 卸载失败" \
            "apt-get 无法卸载已安装的 Docker 相关软件包" "是"
        return 1
    fi
    return 0
}

uninstall_rpm_packages() {
    local package
    local manager=""
    local -a installed=()
    local -a candidates=(
        docker-ce docker-ce-cli docker-ce-rootless-extras docker-buildx-plugin
        docker-compose-plugin docker docker-client docker-common docker-engine
        containerd.io containerd runc
    )

    command -v rpm >/dev/null 2>&1 || return 2
    if command -v dnf >/dev/null 2>&1; then
        manager="dnf"
    elif command -v yum >/dev/null 2>&1; then
        manager="yum"
    elif command -v zypper >/dev/null 2>&1; then
        manager="zypper"
    else
        return 2
    fi
    for package in "${candidates[@]}"; do
        rpm -q "$package" >/dev/null 2>&1 && installed+=("$package")
    done
    if [[ "${#installed[@]}" -eq 0 ]]; then
        return 3
    fi
    log_info "正在卸载系统 Docker 软件包: ${installed[*]}"
    if [[ "$manager" == "zypper" ]]; then
        zypper --non-interactive remove "${installed[@]}" >&2
    else
        "$manager" -y remove "${installed[@]}" >&2
    fi
    if [[ "$?" -ne 0 ]]; then
        record_failure "SCRIPT_PACKAGE_UNINSTALL" "系统 Docker 卸载失败" \
            "$manager 无法卸载已安装的 Docker 相关软件包" "是"
        return 1
    fi
    return 0
}

uninstall_opkg_packages() {
    local package
    local status
    local -a installed=()
    local -a candidates=(docker dockerd docker-compose containerd runc)

    command -v opkg >/dev/null 2>&1 || return 2
    for package in "${candidates[@]}"; do
        status=$(opkg status "$package" 2>/dev/null || true)
        [[ "$status" == *"Status: install ok installed"* ]] && installed+=("$package")
    done
    if [[ "${#installed[@]}" -eq 0 ]]; then
        return 3
    fi
    log_info "正在卸载系统 Docker 软件包: ${installed[*]}"
    if ! opkg remove "${installed[@]}" >&2; then
        record_failure "SCRIPT_PACKAGE_UNINSTALL" "系统 Docker 卸载失败" \
            "opkg 无法卸载已安装的 Docker 相关软件包" "是"
        return 1
    fi
    return 0
}

uninstall_system_docker() {
    local status
    local manager_found=0
    local packages_removed=0

    uninstall_debian_packages
    status=$?
    case "$status" in
        0) manager_found=1; packages_removed=1 ;;
        1) return 1 ;;
        3) manager_found=1 ;;
    esac

    if [[ "$packages_removed" -eq 0 ]]; then
        uninstall_rpm_packages
        status=$?
        case "$status" in
            0) manager_found=1; packages_removed=1 ;;
            1) return 1 ;;
            3) manager_found=1 ;;
        esac
    fi

    if [[ "$packages_removed" -eq 0 ]]; then
        uninstall_opkg_packages
        status=$?
        case "$status" in
            0) manager_found=1; packages_removed=1 ;;
            1) return 1 ;;
            3) manager_found=1 ;;
        esac
    fi

    if [[ "$packages_removed" -eq 0 ]]; then
        if [[ "$manager_found" -eq 1 ]]; then
            log_warn "未检测到已安装的系统 Docker 软件包，将替换 /usr/bin 中的旧二进制"
        else
            log_warn "未检测到支持的软件包管理器，将替换 /usr/bin 中的旧二进制"
        fi
    else
        log_info "系统 Docker 软件包卸载完成"
    fi

    cleanup_system_docker_processes
}

install_binaries() {
    local binary

    for binary in "${DOCKER_BINARIES[@]}"; do
        if ! install -m 0755 "$EXTRACT_DIR/docker/$binary" "$STAGE_DIR/$binary"; then
            record_failure "SCRIPT_INSTALL_STAGE_COPY" "Docker 二进制暂存失败" \
                "无法将 $binary 写入 $STAGE_DIR" "是"
            return 1
        fi
        if ! mv -f -- "$STAGE_DIR/$binary" "$TARGET_DIR/$binary"; then
            record_failure "SCRIPT_BINARY_INSTALL" "Docker 二进制安装失败" \
                "无法将 $binary 移动到 $TARGET_DIR" "是"
            return 1
        fi
    done
    for binary in "${DOCKER_BINARIES[@]}"; do
        if [[ ! -f "$TARGET_DIR/$binary" || -L "$TARGET_DIR/$binary" ||
              ! -x "$TARGET_DIR/$binary" ]] ||
                ! cmp -s "$EXTRACT_DIR/docker/$binary" "$TARGET_DIR/$binary"; then
            record_failure "SCRIPT_INSTALL_VERIFY" "Docker 二进制安装校验失败" \
                "$TARGET_DIR/$binary 不存在、类型异常、不可执行或内容不一致" "是"
            return 1
        fi
    done
    log_info "Docker 26.1.4 二进制已安装到 $TARGET_DIR"
    log_info "Docker 数据目录未删除"
    return 0
}

remove_stale_runtime_files() {
    local runtime_path

    scan_docker_processes
    if [[ -n "$RUNNING_SYSTEM_PIDS" || -n "$RUNNING_PLUGIN_PIDS" ]]; then
        record_failure "SCRIPT_RUNTIME_IN_USE" "Docker 运行时文件仍在使用" \
            "清理 pid 和 socket 前仍检测到 Docker 相关进程" "是"
        return 1
    fi
    for runtime_path in /var/run/docker.pid /var/run/docker.sock \
            /run/docker.pid /run/docker.sock; do
        if [[ -e "$runtime_path" || -L "$runtime_path" ]]; then
            if ! rm -f -- "$runtime_path"; then
                record_failure "SCRIPT_RUNTIME_CLEANUP" "Docker 运行时残留清理失败" \
                    "无法删除无进程使用的残留路径: $runtime_path" "是"
                return 1
            fi
            log_info "已清理 Docker 运行时残留: $runtime_path"
        fi
    done
    return 0
}

prepare_managed_directory() {
    local directory="$1"
    local mode="${2:-0755}"

    if [[ -L "$directory" ]]; then
        if ! rm -f -- "$directory"; then
            record_failure "SCRIPT_CONFIG_DIRECTORY_REPLACE" "Docker 配置目录替换失败" \
                "无法移除旧的目录符号链接: $directory" "是"
            return 1
        fi
    elif [[ -e "$directory" && ! -d "$directory" ]]; then
        record_failure "SCRIPT_CONFIG_DIRECTORY" "Docker 配置目录类型异常" \
            "$directory 不是安全的目录" "是"
        return 1
    fi
    if ! install -d -o root -g root -m "$mode" "$directory"; then
        record_failure "SCRIPT_CONFIG_DIRECTORY_CREATE" "Docker 配置目录创建失败" \
            "无法创建配置目录: $directory" "是"
        return 1
    fi
    return 0
}

replace_managed_file() {
    local source="$1"
    local destination="$2"

    if [[ -e "$destination" && ! -f "$destination" && ! -L "$destination" ]]; then
        record_failure "SCRIPT_MANAGED_FILE_TYPE" "Docker 配置文件类型异常" \
            "$destination 不是普通文件或符号链接" "是"
        return 1
    fi
    if [[ -L "$destination" ]] && ! rm -f -- "$destination"; then
        record_failure "SCRIPT_MANAGED_FILE_REPLACE" "Docker 配置文件替换失败" \
            "无法移除旧的配置符号链接: $destination" "是"
        return 1
    fi
    if ! install -o root -g root -m 0644 "$source" "$destination"; then
        record_failure "SCRIPT_MANAGED_FILE_INSTALL" "Docker 配置文件安装失败" \
            "无法安装配置文件: $destination" "是"
        return 1
    fi
    return 0
}

remove_systemd_override() {
    local path="$1"

    case "$path" in
        /etc/systemd/system/docker.service.d|\
        /etc/systemd/system/containerd.service.d|\
        /etc/systemd/system/docker.socket.d|\
        /etc/systemd/system/docker.socket)
            ;;
        *)
            record_failure "SCRIPT_SYSTEMD_OVERRIDE_PATH" "systemd 覆盖路径异常" \
                "拒绝删除非白名单路径: $path" "是"
            return 1
            ;;
    esac
    if [[ -e "$path" || -L "$path" ]]; then
        if ! rm -rf -- "$path"; then
            record_failure "SCRIPT_SYSTEMD_OVERRIDE_REMOVE" "systemd 覆盖配置清理失败" \
                "无法删除旧的 Docker systemd 覆盖配置: $path" "是"
            return 1
        fi
    fi
    return 0
}

enable_docker_services() {
    if systemctl enable --no-reload containerd.service docker.service >&2; then
        return 0
    fi

    if systemctl is-enabled --quiet containerd.service 2>/dev/null &&
            systemctl is-enabled --quiet docker.service 2>/dev/null; then
        log_warn "systemctl enable 返回失败，但 containerd.service 和 docker.service 已启用，继续启动服务"
        return 0
    fi

    record_failure "SCRIPT_SERVICE_ENABLE" "Docker 服务启用失败" \
        "systemctl 无法设置 containerd.service 和 docker.service 开机启动" "是"
    return 1
}

install_runtime_configuration() {
    local docker_config_source="$TEMP_DIR/daemon.json"
    local containerd_config_source="$TEMP_DIR/config.toml"
    local docker_unit_source="$TEMP_DIR/docker.service"
    local containerd_unit_source="$TEMP_DIR/containerd.service"
    local override_path

    if [[ ! -d /etc/systemd/system || -L /etc/systemd/system ]]; then
        record_failure "SCRIPT_SYSTEMD_DIRECTORY" "systemd 配置目录不安全" \
            "/etc/systemd/system 不存在、不是目录或属于符号链接" "是"
        return 1
    fi
    prepare_managed_directory /etc/docker || return 1
    prepare_managed_directory /etc/containerd || return 1
    prepare_managed_directory /var/lib/docker 0711 || return 1
    prepare_managed_directory /var/lib/containerd 0711 || return 1

    if ! printf '%s\n' \
            '{' \
            '  "data-root": "/var/lib/docker",' \
            '  "storage-driver": "overlay2",' \
            '  "log-driver": "json-file",' \
            '  "log-opts": {' \
            '    "max-size": "20m",' \
            '    "max-file": "3",' \
            '    "compress": "true"' \
            '  },' \
            '  "live-restore": false,' \
            '  "hosts": [' \
            '    "unix:///var/run/docker.sock"' \
            '  ],' \
            '  "group": "root",' \
            '  "exec-opts": [' \
            '    "native.cgroupdriver=cgroupfs"' \
            '  ],' \
            '  "selinux-enabled": false' \
            '}' > "$docker_config_source"; then
        record_failure "SCRIPT_DOCKER_CONFIG_CREATE" "Docker 配置生成失败" \
            "无法在临时目录生成 daemon.json" "是"
        return 1
    fi
    if ! printf '%s\n' \
            'version = 2' \
            'root = "/var/lib/containerd"' \
            'state = "/run/containerd"' \
            'disabled_plugins = ["io.containerd.grpc.v1.cri"]' \
            '' \
            '[grpc]' \
            '  address = "/run/containerd/containerd.sock"' \
            > "$containerd_config_source"; then
        record_failure "SCRIPT_CONTAINERD_CONFIG_CREATE" "containerd 配置生成失败" \
            "无法在临时目录生成 config.toml" "是"
        return 1
    fi
    if ! printf '%s\n' \
            '[Unit]' \
            'Description=Docker Application Container Engine' \
            'Documentation=https://docs.docker.com' \
            'Requires=containerd.service' \
            'After=network-online.target firewalld.service containerd.service' \
            'Wants=network-online.target' \
            '' \
            '[Service]' \
            'Type=notify' \
            'StartLimitInterval=60s' \
            'StartLimitBurst=3' \
            'ExecStart=/usr/bin/dockerd --config-file=/etc/docker/daemon.json --containerd=/run/containerd/containerd.sock' \
            'ExecReload=/bin/kill -s HUP $MAINPID' \
            'LimitNOFILE=infinity' \
            'LimitNPROC=infinity' \
            'LimitCORE=infinity' \
            'TimeoutStartSec=0' \
            'Delegate=yes' \
            'KillMode=process' \
            'Restart=always' \
            'RestartSec=5s' \
            'OOMScoreAdjust=-999' \
            '' \
            '[Install]' \
            'WantedBy=multi-user.target' > "$docker_unit_source"; then
        record_failure "SCRIPT_SYSTEMD_UNIT_CREATE" "Docker 服务配置生成失败" \
            "无法在临时目录生成 docker.service" "是"
        return 1
    fi
    if ! printf '%s\n' \
            '[Unit]' \
            'Description=containerd container runtime' \
            'Documentation=https://containerd.io' \
            'After=network.target local-fs.target' \
            '' \
            '[Service]' \
            'Type=notify' \
            'StartLimitInterval=60s' \
            'StartLimitBurst=3' \
            'ExecStart=/usr/bin/containerd --config /etc/containerd/config.toml' \
            'Delegate=yes' \
            'KillMode=process' \
            'Restart=always' \
            'RestartSec=5s' \
            'OOMScoreAdjust=-999' \
            'LimitNOFILE=infinity' \
            'LimitNPROC=infinity' \
            'LimitCORE=infinity' \
            '' \
            '[Install]' \
            'WantedBy=multi-user.target' > "$containerd_unit_source"; then
        record_failure "SCRIPT_CONTAINERD_UNIT_CREATE" "containerd 服务配置生成失败" \
            "无法在临时目录生成 containerd.service" "是"
        return 1
    fi

    replace_managed_file "$docker_config_source" "$DOCKER_CONFIG" || return 1
    replace_managed_file "$containerd_config_source" "$CONTAINERD_CONFIG" || return 1
    replace_managed_file "$docker_unit_source" "$DOCKER_SYSTEMD_UNIT" || return 1
    replace_managed_file "$containerd_unit_source" "$CONTAINERD_SYSTEMD_UNIT" || return 1

    for override_path in \
            /etc/systemd/system/docker.service.d \
            /etc/systemd/system/containerd.service.d \
            /etc/systemd/system/docker.socket.d \
            /etc/systemd/system/docker.socket; do
        remove_systemd_override "$override_path" || return 1
    done
    if ! systemctl daemon-reload >&2; then
        record_failure "SCRIPT_SYSTEMD_RELOAD" "systemd 配置重载失败" \
            "systemctl daemon-reload 执行失败" "是"
        return 1
    fi
    systemctl unmask containerd.service docker.service >/dev/null 2>&1 || true
    systemctl disable docker.socket >/dev/null 2>&1 || true
    enable_docker_services || return 1
    return 0
}

start_new_docker() {
    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        install_runtime_configuration || return 1
        if ! "$TARGET_DIR/containerd" --config "$CONTAINERD_CONFIG" \
                config dump >/dev/null 2>&1; then
            record_failure "SCRIPT_CONTAINERD_CONFIG_VERIFY" "containerd 配置校验失败" \
                "$CONTAINERD_CONFIG 无法被新 containerd 正常解析" "是"
            return 1
        fi
        log_info "正在通过 systemd 启动新 Docker"
        systemctl reset-failed containerd.service docker.service >/dev/null 2>&1 || true
        if ! systemctl start containerd.service >&2; then
            systemctl status --no-pager containerd.service >&2 || true
            record_failure "SCRIPT_CONTAINERD_START" "新 containerd 启动失败" \
                "systemctl 无法启动 containerd.service" "是"
            return 1
        fi
        if ! systemctl start docker.service >&2; then
            systemctl status --no-pager docker.service >&2 || true
            record_failure "SCRIPT_SERVICE_START" "新 Docker 启动失败" \
                "systemctl 无法启动 docker.service" "是"
            return 1
        fi
    else
        prepare_managed_directory /etc/docker || return 1
        prepare_managed_directory /var/lib/docker 0711 || return 1
        if [[ ! -d /var/log || -L /var/log ]]; then
            record_failure "SCRIPT_LOG_DIRECTORY" "Docker 日志目录不安全" \
                "/var/log 不存在、不是目录或属于符号链接" "是"
            return 1
        fi
        if [[ -e "$DOCKER_LOG" && ( ! -f "$DOCKER_LOG" || -L "$DOCKER_LOG" ) ]]; then
            record_failure "SCRIPT_LOG_FILE" "Docker 日志文件类型不安全" \
                "$DOCKER_LOG 不是普通文件或属于符号链接" "是"
            return 1
        fi
        log_warn "系统未使用 systemd，将直接后台启动 dockerd，日志写入 $DOCKER_LOG"
        nohup "$TARGET_DIR/dockerd" --data-root=/var/lib/docker \
            >> "$DOCKER_LOG" 2>&1 < /dev/null &
    fi
    return 0
}

read_control_file_value() {
    local control_file="$1"

    tr '[:upper:]' '[:lower:]' < "$control_file" 2>/dev/null |
        tr -d '[:space:]'
}

stop_plugin_docker_if_needed() {
    local provider_file="${1:-$DOCKER_PROVIDER_FILE}"
    local primary_sn_file="${2:-$PRIMARY_SN_FILE}"
    local secondary_sn_file="${3:-$SECONDARY_SN_FILE}"
    local provider_value=""
    local sn_file
    local sn_value
    local should_stop=0

    if [[ -e "$provider_file" ]]; then
        if ! provider_value="$(read_control_file_value "$provider_file")"; then
            log_warn "无法读取 $provider_file，跳过 dockerd 插件控制"
            return 0
        fi
        if [[ "$provider_value" == "plugin" ]]; then
            should_stop=1
        fi
    else
        for sn_file in "$primary_sn_file" "$secondary_sn_file"; do
            if [[ ! -e "$sn_file" ]]; then
                continue
            fi
            if ! sn_value="$(read_control_file_value "$sn_file")"; then
                log_warn "无法读取 $sn_file，继续检查下一个 SN 回退文件"
                continue
            fi
            if [[ "$sn_value" == xrvd* ]]; then
                should_stop=1
                break
            fi
        done
    fi

    if [[ "$should_stop" -eq 0 ]]; then
        return 0
    fi

    if ! command -v xycall >/dev/null 2>&1; then
        record_failure "SCRIPT_PLUGIN_DOCKER_CONTROL" "dockerd 插件控制失败" \
            "需要控制 $DOCKER_PLUGIN_NAME，但系统中找不到 xycall 命令" "是"
        return 1
    fi
    log_warn "检测到 dockerd 插件提供 Docker，加入黑名单并停止 $DOCKER_PLUGIN_NAME"
    if ! xycall blacklistadd "$DOCKER_PLUGIN_NAME" >&2; then
        record_failure "SCRIPT_PLUGIN_DOCKER_CONTROL" "dockerd 插件控制失败" \
            "xycall blacklistadd $DOCKER_PLUGIN_NAME 执行失败" "是"
        return 1
    fi
    xycall stop "$DOCKER_PLUGIN_NAME" >&2 || true
    log_info "$DOCKER_PLUGIN_NAME 已加入黑名单并停止"
    return 0
}

verify_new_docker() {
    local attempt
    local server_version=""

    for ((attempt = 0; attempt < START_TIMEOUT; attempt++)); do
        server_version=$(DOCKER_HOST=unix:///var/run/docker.sock \
            "$TARGET_DIR/docker" version --format '{{.Server.Version}}' 2>/dev/null || true)
        server_version=${server_version//$'\r'/}
        server_version=${server_version//$'\n'/}
        if [[ "$server_version" == "26.1.4" ]]; then
            scan_docker_processes
            if [[ -n "$RUNNING_SYSTEM_PIDS" && -z "$RUNNING_PLUGIN_PIDS" ]]; then
                log_info "Docker 服务启动成功，服务端版本为 $server_version"
                return 0
            fi
        fi
        sleep 1
    done

    if command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
        systemctl status --no-pager docker.service >&2 || true
        if command -v journalctl >/dev/null 2>&1; then
            journalctl --no-pager -n 50 -u docker.service >&2 || true
        fi
    elif command -v tail >/dev/null 2>&1 && [[ -f "$DOCKER_LOG" ]]; then
        tail -n 50 "$DOCKER_LOG" >&2 || true
    fi
    record_failure "SCRIPT_DOCKER_VERIFY" "新 Docker 未正常运行" \
        "等待 ${START_TIMEOUT} 秒后仍无法通过 /var/run/docker.sock 取得 26.1.4 服务端版本" "是"
    return 1
}

run_repair() {
    if [[ "$#" -ne 0 ]]; then
        usage >&2
        record_failure "SCRIPT_ARGUMENT_COUNT" "脚本参数数量错误" \
            "repair_docker.sh 不接收参数，实际参数数量为 $#" "否"
        return 1
    fi
    if [[ "$EUID" -ne 0 ]]; then
        record_failure "SCRIPT_ROOT_REQUIRED" "需要 root 权限" \
            "卸载系统 Docker 和写入 $TARGET_DIR 必须以 root 用户执行" "否"
        return 1
    fi

    PHASE="COMMAND_CHECK"
    check_commands || return 1

    PHASE="WORKSPACE_CREATE"
    create_workspace || return 1

    PHASE="DOWNLOAD"
    download_package || return 1

    PHASE="PACKAGE_VALIDATE"
    validate_archive_members || return 1
    validate_extracted_binaries || return 1

    PHASE="INSTALL_STAGE"
    prepare_install_stage || return 1

    PHASE="SERVICE_STOP"
    stop_system_docker || return 1

    PHASE="PROCESS_CLEANUP"
    cleanup_system_docker_processes || return 1

    PHASE="UNINSTALL"
    uninstall_system_docker || return 1

    PHASE="RUNTIME_CLEANUP"
    remove_stale_runtime_files || return 1

    PHASE="INSTALL"
    install_binaries || return 1

    PHASE="SERVICE_START"
    start_new_docker || return 1

    PHASE="PLUGIN_DOCKER_CONTROL"
    stop_plugin_docker_if_needed || return 1

    PHASE="SERVICE_VERIFY"
    verify_new_docker || return 1
    return 0
}

main() {
    trap 'on_exit' EXIT
    trap 'on_signal HUP' HUP
    trap 'on_signal INT' INT
    trap 'on_signal TERM' TERM

    if ! run_repair "$@"; then
        return 1
    fi

    PHASE="CLEANUP"
    if ! cleanup_paths; then
        record_failure "SCRIPT_CLEANUP_FAILED" "清理临时文件失败" \
            "Docker 已安装，但无法完整清理临时工作目录" "是"
        return 1
    fi

    PHASE="SUCCESS"
    trap '' HUP INT TERM
    FINALIZED=1
    printf 'success\n'
    return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
