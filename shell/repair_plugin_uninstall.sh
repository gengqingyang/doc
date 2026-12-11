#!/bin/bash
set -uo pipefail

readonly SYSNAME_FILE="/etc/xyapp/.sysname"
readonly XYAPP_MOUNTPOINT="/etc/xyapp"
readonly FSTAB_FILE="/etc/fstab"
readonly PRIMARY_SN_FILE="/tmp/.efuse_sn"
readonly SECONDARY_SN_FILE="/etc/xyapp/.efusn_sn"
readonly HOSTS_FILE="/etc/hosts"
readonly TARGET_ROOT="/xyapp/system"
readonly PLUGIN_INFO_ROOT="/xyapp/plugin/plugin_info"
readonly MAX_PLUGIN_NAME_BYTES=64
readonly MAX_METADATA_BYTES=16777216
readonly MAX_METADATA_UNCOMPRESSED_BYTES=67108864
readonly MAX_PACKAGE_BYTES=536870912
readonly MAX_PAYLOAD_BYTES=1073741824
readonly MAX_ARCHIVE_MEMBERS=10000
readonly MAX_ARCHIVE_PATH_BYTES=4096
readonly MAX_PLUGIN_INFO_BYTES=1048576
readonly PLUGIN_NAME_SUFFIX="_fixed"
readonly HTTPPROXY_PLUGIN_NAME="plugin-httpproxy"
readonly RESOLV_FILE="/etc/resolv.conf"
readonly RESOLV_NAMESERVER="223.5.5.5"
readonly MAX_RESOLV_BYTES=65536
readonly HTTPPROXY_BINARY_RELPATH="bin/httpproxy"
readonly HTTPPROXY_REQUIRED_EXEC="start.sh stop.sh httpproxy_monitor bin/httpproxy"
readonly HTTPPROXY_NONEMPTY_DIRS="scripts conf"
readonly HTTPPROXY_STATE_KEYS="PACKAGE_NAME SERVICE_DIR_NAME METADATA_URL BINARY_ROOT EXPECTED_ARCH PACKAGE_VERSION PACKAGE_ARCH PACKAGE_FILENAME PACKAGE_SIZE PACKAGE_MD5 TEMP_DIR METADATA_GZ PARSED_METADATA PACKAGE_PATH DATA_ARCHIVE SERVICE_PATH STOP_SCRIPT START_SCRIPT PLUGIN_INFO_FILE PHASE WORKSPACE_CREATED CLEANUP_ATTEMPTED"
readonly HTTPPROXY_FAILURE_KEYS="FAILURE_CODE FAILURE_SUMMARY FAILURE_DETAIL FAILURE_REMEDIATION FAILURE_PHASE CLEANUP_CODE CLEANUP_SUMMARY CLEANUP_DETAIL CLEANUP_REMEDIATION"

PACKAGE_NAME=""
SERVICE_DIR_NAME=""
PYTHON_BIN=""
DOWNLOADER=""
METADATA_URL=""
BINARY_ROOT=""
EXPECTED_ARCH=""
PACKAGE_VERSION=""
PACKAGE_ARCH=""
PACKAGE_FILENAME=""
PACKAGE_SIZE=""
PACKAGE_MD5=""
SYSNAME=""
TEMP_DIR=""
METADATA_GZ=""
PARSED_METADATA=""
PACKAGE_PATH=""
DATA_ARCHIVE=""
SERVICE_PATH=""
STOP_SCRIPT=""
START_SCRIPT=""
PLUGIN_INFO_FILE=""
PHASE="ARGUMENT_CHECK"
FAILURE_CODE=""
FAILURE_SUMMARY=""
FAILURE_DETAIL=""
FAILURE_REMEDIATION="否"
FAILURE_PHASE=""
CLEANUP_CODE=""
CLEANUP_SUMMARY=""
CLEANUP_DETAIL=""
CLEANUP_REMEDIATION="是"
INTERRUPTED=0
SIGNAL_NAME=""
REPORT_PRINTED=0
FINALIZED=0
CLEANUP_ATTEMPTED=0
WORKSPACE_CREATED=0
NESTED_RUN=0
HTTPPROXY_SELF_HEAL_DONE=0
OUTER_TEMP_DIR=""
OUTER_WORKSPACE_CREATED=0

log_info() {
    printf '[信息] %s\n' "$*" >&2
}

log_warn() {
    printf '[警告] %s\n' "$*" >&2
}

usage() {
    printf '%s\n' \
        '用法: upgrade_plugin.sh <plugin-name>' \
        '' \
        '从当前系统对应的固定 HTTPS 软件源选择并升级指定插件。' \
        'plugin-name 必须类似 plugin-agent 或 plugin-sysinfo。'
}

is_safe_plugin_name() {
    local LC_ALL=C
    local plugin_name="${1-}"

    [[ "$#" -eq 1 ]] || return 1
    [[ "${#plugin_name}" -le "$MAX_PLUGIN_NAME_BYTES" &&
       "$plugin_name" =~ ^plugin-[a-z0-9]+(-[a-z0-9]+)*$ ]]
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
    value="$cleaned"
    while [[ "$value" == *"  "* ]]; do
        value=${value//  / }
    done
    printf '%s' "$value"
}

record_failure() {
    local code="$1"
    local summary="$2"
    local detail="$3"
    local remediation="${4:-否}"

    [[ -z "$FAILURE_CODE" ]] || return 0
    if [[ ! "$code" =~ ^SCRIPT_[A-Z0-9_]+$ ]]; then
        code="SCRIPT_INTERNAL_ERROR_CODE"
    fi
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
    local remediation="${2:-是}"

    [[ -z "$CLEANUP_CODE" ]] || return 0
    CLEANUP_CODE="SCRIPT_CLEANUP_SECONDARY"
    CLEANUP_SUMMARY="清理临时文件失败"
    CLEANUP_DETAIL="$(sanitize_diagnostic "$detail")"
    CLEANUP_REMEDIATION="$remediation"
    printf '[错误] %s: %s\n' "$CLEANUP_CODE" "$CLEANUP_DETAIL" >&2
}

print_failure_report() {
    [[ "$REPORT_PRINTED" -eq 0 ]] || return 0
    REPORT_PRINTED=1
    if [[ -z "$FAILURE_CODE" ]]; then
        record_failure "SCRIPT_UNEXPECTED_EXIT_REPORT" "脚本意外退出" \
            "脚本在阶段 $PHASE 未记录明确原因即退出" "$FAILURE_REMEDIATION"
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

on_signal() {
    local signal_name="$1"

    INTERRUPTED=1
    SIGNAL_NAME="$signal_name"
    record_failure "SCRIPT_INTERRUPT" "升级被信号中断" \
        "收到 $signal_name 信号，当前阶段为 $PHASE" "$FAILURE_REMEDIATION"
    if [[ "$PHASE" != "CLEANUP" ]]; then
        PHASE="CLEANUP"
    fi
}

on_exit() {
    local status=$?

    trap - EXIT HUP INT TERM
    if [[ "$FINALIZED" -eq 0 ]]; then
        if [[ -z "$FAILURE_CODE" ]]; then
            record_failure "SCRIPT_UNEXPECTED_EXIT" "脚本意外退出" \
                "脚本在阶段 $PHASE 以状态 $status 意外退出" "$FAILURE_REMEDIATION"
        fi
        if [[ "$CLEANUP_ATTEMPTED" -eq 0 ]]; then
            CLEANUP_ATTEMPTED=1
            safe_cleanup
        fi
        cleanup_outer_workspace
        print_failure_report
    fi
    if [[ "$FINALIZED" -eq 1 && "$status" -eq 0 ]]; then
        return 0
    fi
    exit 1
}

select_python() {
    local candidate

    PYTHON_BIN=""
    for candidate in python2.7 python3 python; do
        if command -v "$candidate" >/dev/null 2>&1 &&
                "$candidate" -c 'from __future__ import print_function
import gzip
import hashlib
import json
import fcntl
import os
import posixpath
import re
import stat
import sys
import tarfile
import tempfile
import time
import zlib
required_os_features = (
    "O_DIRECTORY", "O_NOFOLLOW", "fchdir", "fstat", "fchmod", "fchown",
    "fsync", "rename", "geteuid",
)
sys.exit(0 if (sys.version_info >= (2, 7) and
               all(hasattr(os, name) for name in required_os_features) and
               hasattr(fcntl, "flock") and hasattr(fcntl, "LOCK_EX")) else 1)' \
                >/dev/null 2>&1; then
            PYTHON_BIN="$candidate"
            return 0
        fi
    done
    return 1
}

check_downloader() {
    local curl_help=""
    local curl_version=""
    local wget_help=""
    local wget_version=""

    DOWNLOADER=""
    if command -v curl >/dev/null 2>&1; then
        curl_help="$(LC_ALL=C curl --help all 2>&1)" || \
            curl_help="$(LC_ALL=C curl --help 2>&1)" || curl_help=""
        curl_version="$(LC_ALL=C curl --version 2>&1)" || curl_version=""
        if [[ "$curl_help" == *--fail* && "$curl_help" == *--silent* &&
                "$curl_help" == *--show-error* && "$curl_help" == *--connect-timeout* &&
                "$curl_help" == *--max-time* && "$curl_help" == *--max-filesize* &&
                "$curl_help" == *--proto* && "$curl_help" == *--proto-redir* &&
                "$curl_help" == *--max-redirs* && "$curl_help" == *--output* &&
                "$curl_help" == *--url* &&
                ( "$curl_version" == *https* || "$curl_version" == *HTTPS* ) ]]; then
            DOWNLOADER="curl"
            return 0
        fi
        log_warn "当前 curl 缺少协议、重定向或大小限制能力"
    fi

    if command -v wget >/dev/null 2>&1; then
        wget_help="$(LC_ALL=C wget --help 2>&1)" || wget_help=""
        wget_version="$(LC_ALL=C wget --version 2>&1)" || wget_version=""
        if [[ "$wget_help" == *--max-redirect* && "$wget_help" == *-q* &&
                "$wget_help" == *-T* && "$wget_help" == *-t* &&
                "$wget_help" == *-O* &&
                ( "$wget_help$wget_version" == *https* ||
                  "$wget_help$wget_version" == *HTTPS* ) ]]; then
            DOWNLOADER="wget"
            return 0
        fi
        log_warn "当前 wget 无法确认禁用重定向的能力"
    fi
    return 1
}

check_base_command_capability() {
    local command_name="$1"
    local help_text=""

    help_text="$(LC_ALL=C "$command_name" --help 2>&1)" || true
    if [[ -z "$help_text" ]]; then
        help_text="$(LC_ALL=C "$command_name" -h 2>&1)" || true
    fi
    [[ -n "$help_text" ]] || return 1

    case "$command_name" in
        ar)
            [[ "$help_text" == *ar* && "$help_text" == *p* && "$help_text" == *t* ]]
            ;;
        tar)
            [[ "$help_text" == *tar* && "$help_text" == *x* && "$help_text" == *z* &&
               "$help_text" == *f* && "$help_text" == *C* ]]
            ;;
        mktemp)
            [[ "$help_text" == *-d* && "$help_text" == *XXXXXX* ]]
            ;;
        chmod)
            [[ "$help_text" == *MODE* && "$help_text" == *FILE* ]]
            ;;
        rm)
            [[ "$help_text" == *rm* && "$help_text" == *r* && "$help_text" == *f* ]]
            ;;
        mkdir)
            [[ "$help_text" == *DIR* ]]
            ;;
        *)
            return 1
            ;;
    esac
}

map_sysname() {
    METADATA_URL=""
    BINARY_ROOT=""
    EXPECTED_ARCH=""

    case "$1" in
        xybk)
            METADATA_URL="https://update.xinqiucc.com/conf/mcloud_xybk_ipk/packages/Packages.gz"
            BINARY_ROOT="https://grayscale.peiluyou.com/grayscale/mcloud_xybk_ipk/packages"
            EXPECTED_ARCH="xybk"
            ;;
        xr|XRVD|xykj)
            METADATA_URL="https://update.xinqiucc.com/conf/mcloud_xykj_ipk/packages/Packages.gz"
            BINARY_ROOT="https://grayscale.peiluyou.com/grayscale/mcloud_xykj_ipk/packages"
            EXPECTED_ARCH="xykj"
            ;;
        *)
            return 1
            ;;
    esac
}

is_path_mounted() {
    local target_path="$1"
    local mountinfo_file="${2:-/proc/self/mountinfo}"
    local mounts_file="${3:-/proc/mounts}"
    local mount_id
    local parent_id
    local device_id
    local root_path
    local mount_path
    local remainder
    local source
    local filesystem
    local options

    if [[ -r "$mountinfo_file" ]]; then
        while IFS=' ' read -r mount_id parent_id device_id root_path mount_path remainder; do
            if [[ "$mount_path" == "$target_path" ]]; then
                return 0
            fi
        done < "$mountinfo_file"
        return 1
    fi

    if [[ -r "$mounts_file" ]]; then
        while IFS=' ' read -r source mount_path filesystem options remainder; do
            if [[ "$mount_path" == "$target_path" ]]; then
                return 0
            fi
        done < "$mounts_file"
    fi
    return 1
}

has_fstab_mount_entry() {
    local target_path="$1"
    local fstab_file="${2:-$FSTAB_FILE}"
    local source
    local mount_path
    local filesystem
    local options
    local dump
    local pass
    local remainder

    [[ -r "$fstab_file" && -f "$fstab_file" ]] || return 1
    while IFS=$' \t' read -r source mount_path filesystem options dump pass remainder; do
        [[ -n "$source" && "${source:0:1}" != "#" ]] || continue
        if [[ "$mount_path" == "$target_path" ]]; then
            return 0
        fi
    done < "$fstab_file"
    return 1
}

recover_xyapp_mount() {
    local target_path="${1:-$XYAPP_MOUNTPOINT}"
    local fstab_file="${2:-$FSTAB_FILE}"
    local mountinfo_file="${3:-/proc/self/mountinfo}"
    local mounts_file="${4:-/proc/mounts}"

    if is_path_mounted "$target_path" "$mountinfo_file" "$mounts_file"; then
        return 0
    fi
    if ! has_fstab_mount_entry "$target_path" "$fstab_file"; then
        log_warn "$target_path 未挂载，$fstab_file 中没有对应挂载信息，跳过重新挂载"
        return 0
    fi

    log_warn "$target_path 未挂载，检测到 $fstab_file 挂载信息，尝试重新挂载"
    if ! command -v mount >/dev/null 2>&1; then
        log_warn "系统缺少 mount 命令，无法重新挂载 $target_path，继续执行回退检查"
        return 0
    fi
    if ! mount "$target_path"; then
        log_warn "$target_path 重新挂载失败，继续执行回退检查"
        return 0
    fi
    if is_path_mounted "$target_path" "$mountinfo_file" "$mounts_file"; then
        log_info "$target_path 重新挂载成功"
    else
        log_warn "mount 命令执行成功，但未确认 $target_path 已挂载，继续执行回退检查"
    fi
    return 0
}

read_sysname() {
    "$PYTHON_BIN" - "$SYSNAME_FILE" <<'PY'
# -*- coding: utf-8 -*-
from __future__ import print_function
import sys

path = sys.argv[1]
try:
    with open(path, "rb") as handle:
        raw = handle.read(129)
except (IOError, OSError) as exc:
    sys.stderr.write("无法读取系统类型文件: %s\n" % exc)
    sys.exit(1)
if not raw or len(raw) > 128:
    sys.stderr.write("系统类型文件为空或过大: %s\n" % path)
    sys.exit(1)
try:
    value = raw.decode("ascii").strip()
except UnicodeDecodeError:
    sys.stderr.write("系统类型文件包含非 ASCII 内容: %s\n" % path)
    sys.exit(1)
if not value or any(char.isspace() for char in value):
    sys.stderr.write("系统类型不是单一有效标记: %s\n" % path)
    sys.exit(1)
print(value)
PY
}

read_device_sn() {
    local sn_file="$1"

    "$PYTHON_BIN" - "$sn_file" <<'PY'
# -*- coding: utf-8 -*-
from __future__ import print_function
import os
import stat
import sys

path = sys.argv[1]
descriptor = None
try:
    initial_stat = os.lstat(path)
    if not stat.S_ISREG(initial_stat.st_mode):
        raise OSError("SN path is not a regular file")
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    opened_stat = os.fstat(descriptor)
    if (not stat.S_ISREG(opened_stat.st_mode) or
            opened_stat.st_dev != initial_stat.st_dev or
            opened_stat.st_ino != initial_stat.st_ino):
        raise OSError("SN file changed while opening")
    raw = os.read(descriptor, 257)
except (IOError, OSError) as exc:
    sys.stderr.write("无法安全读取 SN 文件 %s: %s\n" % (path, exc))
    sys.exit(1)
finally:
    if descriptor is not None:
        os.close(descriptor)

if not raw or len(raw) > 256:
    sys.stderr.write("SN 文件为空或过大: %s\n" % path)
    sys.exit(1)
try:
    value = raw.decode("ascii").strip()
except UnicodeDecodeError:
    sys.stderr.write("SN 文件包含非 ASCII 内容: %s\n" % path)
    sys.exit(1)
if not value or any(char.isspace() for char in value):
    sys.stderr.write("SN 不是单一有效标记: %s\n" % path)
    sys.exit(1)
print(value)
PY
}

resolve_sysname_from_sn() {
    local sn_file
    local sn_value
    local primary_sn_file="${1:-$PRIMARY_SN_FILE}"
    local secondary_sn_file="${2:-$SECONDARY_SN_FILE}"

    for sn_file in "$primary_sn_file" "$secondary_sn_file"; do
        if [[ ! -e "$sn_file" && ! -L "$sn_file" ]]; then
            continue
        fi
        if [[ ! -f "$sn_file" || -L "$sn_file" ]]; then
            log_warn "跳过类型不安全的 SN 文件: $sn_file"
            continue
        fi
        if ! sn_value="$(read_device_sn "$sn_file" 2>/dev/null)"; then
            log_warn "无法从 $sn_file 安全读取有效 SN，继续检查下一个回退文件"
            continue
        fi
        case "$sn_value" in
            XYBM*)
                SYSNAME="xybk"
                log_warn "系统类型文件不存在，已根据 $sn_file 的 XYBM 前缀回退到 xybk 软件源"
                return 0
                ;;
            XRVD*)
                SYSNAME="xykj"
                log_warn "系统类型文件不存在，已根据 $sn_file 的 XRVD 前缀回退到 xykj 软件源"
                return 0
                ;;
            *)
                log_warn "$sn_file 中的 SN 前缀无法用于判断插件软件源"
                ;;
        esac
    done
    return 1
}

clean_httpproxy_hosts() {
    local hosts_file="${1:-$HOSTS_FILE}"

    "$PYTHON_BIN" - "$hosts_file" <<'PY'
# -*- coding: utf-8 -*-
from __future__ import print_function
import fcntl
import os
import stat
import sys

path = sys.argv[1]
expected_content = b"127.0.0.1 localhost\n"
file_descriptor = None

try:
    initial_stat = os.lstat(path)
    if not stat.S_ISREG(initial_stat.st_mode):
        raise OSError("hosts file is not a regular file")

    file_descriptor = os.open(path, os.O_RDWR | os.O_NOFOLLOW)
    opened_stat = os.fstat(file_descriptor)
    if (not stat.S_ISREG(opened_stat.st_mode) or
            opened_stat.st_dev != initial_stat.st_dev or
            opened_stat.st_ino != initial_stat.st_ino):
        raise OSError("hosts file changed while opening")

    fcntl.flock(file_descriptor, fcntl.LOCK_EX)
    current_stat = os.lstat(path)
    if (not stat.S_ISREG(current_stat.st_mode) or
            current_stat.st_dev != opened_stat.st_dev or
            current_stat.st_ino != opened_stat.st_ino):
        raise OSError("hosts file changed before writing")
    os.lseek(file_descriptor, 0, os.SEEK_SET)
    written = 0
    while written < len(expected_content):
        count = os.write(file_descriptor, expected_content[written:])
        if count <= 0:
            raise OSError("cannot write hosts file")
        written += count
    os.ftruncate(file_descriptor, len(expected_content))
    os.fsync(file_descriptor)

    os.lseek(file_descriptor, 0, os.SEEK_SET)
    if os.read(file_descriptor, len(expected_content) + 1) != expected_content:
        raise OSError("hosts file verification failed")
except (IOError, OSError) as exc:
    sys.stderr.write("无法安全清理 /etc/hosts: %s\n" % exc)
    sys.exit(1)
finally:
    if file_descriptor is not None:
        try:
            os.close(file_descriptor)
        except OSError:
            pass
PY
}

kill_dnsmasq() {
    local pids

    pids="$(pidof dnsmasq 2>/dev/null || true)"
    [[ -n "$pids" ]] || return 0
    [[ "$pids" =~ ^[0-9]+([[:space:]]+[0-9]+)*$ ]] || return 1
    kill -9 $pids || return 1
    log_info "已执行 kill -9 $pids 停止 dnsmasq"
}

ensure_resolver_nameserver() {
    local resolv_file="${1:-$RESOLV_FILE}"

    "$PYTHON_BIN" - "$resolv_file" "$RESOLV_NAMESERVER" "$MAX_RESOLV_BYTES" <<'PY'
# -*- coding: utf-8 -*-
from __future__ import print_function
import fcntl
import os
import re
import stat
import sys

path = sys.argv[1]
nameserver = sys.argv[2]
maximum_bytes = int(sys.argv[3])

if not re.match(r"^[0-9]{1,3}(?:\.[0-9]{1,3}){3}\Z", nameserver):
    sys.stderr.write("域名服务器地址不是合法 IPv4: %s\n" % nameserver)
    sys.exit(1)

entry = b"nameserver " + nameserver.encode("ascii") + b"\n"
pattern = re.compile(
    br"^[ \t]*nameserver[ \t]+" + re.escape(nameserver.encode("ascii")) + br"[ \t]*$",
    re.MULTILINE)

file_descriptor = None
try:
    # /etc/resolv.conf 在很多系统上是指向 /run 的符号链接，因此这里不使用
    # O_NOFOLLOW，改为打开后用 fstat 校验类型与权限位来保证目标可信。
    file_descriptor = os.open(path, os.O_RDWR | os.O_CREAT, 0o644)
    opened_stat = os.fstat(file_descriptor)
    if not stat.S_ISREG(opened_stat.st_mode):
        raise OSError("resolv.conf 不是普通文件")
    if opened_stat.st_mode & 0o022:
        raise OSError("resolv.conf 可被同组或其他用户写入")

    fcntl.flock(file_descriptor, fcntl.LOCK_EX)
    locked_stat = os.fstat(file_descriptor)
    if not stat.S_ISREG(locked_stat.st_mode):
        raise OSError("resolv.conf 在加锁后不再是普通文件")
    if locked_stat.st_size > maximum_bytes:
        raise OSError("resolv.conf 超过大小上限")

    os.lseek(file_descriptor, 0, os.SEEK_SET)
    content = b""
    while len(content) <= maximum_bytes:
        chunk = os.read(file_descriptor, 4096)
        if not chunk:
            break
        content += chunk
    if len(content) > maximum_bytes:
        raise OSError("resolv.conf 读取时超过大小上限")

    if pattern.search(content):
        print("present")
        sys.exit(0)

    payload = entry
    if content and not content.endswith(b"\n"):
        payload = b"\n" + entry
    os.lseek(file_descriptor, 0, os.SEEK_END)
    written = 0
    while written < len(payload):
        count = os.write(file_descriptor, payload[written:])
        if count <= 0:
            raise OSError("写入 resolv.conf 失败")
        written += count
    os.fsync(file_descriptor)

    os.lseek(file_descriptor, 0, os.SEEK_SET)
    verify = os.read(file_descriptor, maximum_bytes + len(payload) + 1)
    if not pattern.search(verify):
        raise OSError("追加后校验未通过")
    print("appended")
except (IOError, OSError) as exc:
    sys.stderr.write("无法确保 %s 含有 nameserver %s: %s\n" % (path, nameserver, exc))
    sys.exit(1)
finally:
    if file_descriptor is not None:
        try:
            os.close(file_descriptor)
        except OSError:
            pass
PY
}


httpproxy_is_healthy() {
    local service_dir="$TARGET_ROOT/miner.$HTTPPROXY_PLUGIN_NAME.ipk"
    local binary_path="$service_dir/$HTTPPROXY_BINARY_RELPATH"
    local binary_name="${HTTPPROXY_BINARY_RELPATH##*/}"
    local relative
    local sub_dir
    local entry
    local entry_name
    local pid
    local exe_target

    if [[ ! -d "$service_dir" || -L "$service_dir" ]]; then
        log_warn "${HTTPPROXY_PLUGIN_NAME} 插件目录缺失或不是普通目录: $service_dir"
        return 1
    fi

    # 关键脚本与二进制必须是非空、可执行的普通文件
    for relative in $HTTPPROXY_REQUIRED_EXEC; do
        entry="$service_dir/$relative"
        if [[ ! -f "$entry" || -L "$entry" ]]; then
            log_warn "${HTTPPROXY_PLUGIN_NAME} 缺少 ${relative} 或其不是普通文件"
            return 1
        fi
        if [[ ! -s "$entry" ]]; then
            log_warn "${HTTPPROXY_PLUGIN_NAME} 的 ${relative} 是空文件"
            return 1
        fi
        if [[ ! -x "$entry" ]]; then
            log_warn "${HTTPPROXY_PLUGIN_NAME} 的 ${relative} 不可执行"
            return 1
        fi
    done

    # scripts/ 与 conf/ 下不允许出现空文件；data/ 与 log/ 是运行时目录，不做检查
    for sub_dir in $HTTPPROXY_NONEMPTY_DIRS; do
        [[ -d "$service_dir/$sub_dir" && ! -L "$service_dir/$sub_dir" ]] || continue
        for entry in "$service_dir/$sub_dir"/*; do
            [[ -e "$entry" || -L "$entry" ]] || continue
            [[ -f "$entry" && ! -L "$entry" ]] || continue
            if [[ ! -s "$entry" ]]; then
                entry_name="${entry##*/}"
                log_warn "${HTTPPROXY_PLUGIN_NAME} 的 ${sub_dir}/${entry_name} 是空文件"
                return 1
            fi
        done
    done

    if ! command -v pidof >/dev/null 2>&1; then
        log_warn "缺少 pidof，无法确认 ${HTTPPROXY_PLUGIN_NAME} 服务进程状态，按正常处理"
        return 0
    fi

    # 进程必须确实由本插件目录下的二进制拉起，避免同名进程误判
    for pid in $(pidof "$binary_name" 2>/dev/null); do
        [[ "$pid" =~ ^[0-9]+$ ]] || continue
        # /proc/PID/exe 是符号链接，用 -L 判定其存在，再按 inode 比对，
        # 这样 /xyapp 本身是软链接时也不会因路径字符串不同而误判。
        if [[ -L "/proc/$pid/exe" ]]; then
            exe_target="$(readlink "/proc/$pid/exe" 2>/dev/null || true)"
            if [[ -n "$exe_target" ]] && ! [[ "$exe_target" -ef "$binary_path" ]]; then
                continue
            fi
        fi
        return 0
    done

    log_warn "${HTTPPROXY_PLUGIN_NAME} 服务进程 ${HTTPPROXY_BINARY_RELPATH} 未在运行"
    return 1
}

run_nested_httpproxy_repair() {
    local key
    local saved_ref
    local nested_status=0
    local nested_detail=""

    for key in $HTTPPROXY_STATE_KEYS $HTTPPROXY_FAILURE_KEYS; do
        printf -v "SAVED_$key" '%s' "${!key}"
    done
    OUTER_TEMP_DIR="$TEMP_DIR"
    OUTER_WORKSPACE_CREATED="$WORKSPACE_CREATED"

    for key in $HTTPPROXY_STATE_KEYS $HTTPPROXY_FAILURE_KEYS; do
        printf -v "$key" '%s' ""
    done
    WORKSPACE_CREATED=0
    CLEANUP_ATTEMPTED=0
    FAILURE_REMEDIATION="否"
    CLEANUP_REMEDIATION="是"
    PHASE="ARGUMENT_CHECK"

    NESTED_RUN=1
    run_phase_machine "$HTTPPROXY_PLUGIN_NAME"
    nested_status=$?
    NESTED_RUN=0
    nested_detail="$FAILURE_DETAIL"

    for key in $HTTPPROXY_STATE_KEYS; do
        saved_ref="SAVED_$key"
        printf -v "$key" '%s' "${!saved_ref}"
    done
    # 被信号中断时保留嵌套流程记录的中断原因，不还原外层的空失败状态。
    if [[ "$INTERRUPTED" -eq 0 ]]; then
        for key in $HTTPPROXY_FAILURE_KEYS; do
            saved_ref="SAVED_$key"
            printf -v "$key" '%s' "${!saved_ref}"
        done
    fi
    OUTER_TEMP_DIR=""
    OUTER_WORKSPACE_CREATED=0

    if [[ "$nested_status" -ne 0 ]]; then
        if [[ -n "$nested_detail" ]]; then
            log_warn "$HTTPPROXY_PLUGIN_NAME 修复失败: $(sanitize_diagnostic "$nested_detail")"
        fi
        return 1
    fi
    return 0
}

maybe_self_heal_httpproxy() {
    local download_status="$1"
    local subject="$2"

    [[ "$NESTED_RUN" -eq 0 ]] || return 1
    [[ "$INTERRUPTED" -eq 0 ]] || return 1
    [[ "$PACKAGE_NAME" != "$HTTPPROXY_PLUGIN_NAME" ]] || return 1
    [[ "$HTTPPROXY_SELF_HEAL_DONE" -eq 0 ]] || return 1

    HTTPPROXY_SELF_HEAL_DONE=1
    log_warn "$subject 下载失败（状态 ${download_status}），先检查 $HTTPPROXY_PLUGIN_NAME 是否正常"
    if httpproxy_is_healthy; then
        log_info "$HTTPPROXY_PLUGIN_NAME 正常，按原下载失败处理"
        return 1
    fi
    log_warn "$HTTPPROXY_PLUGIN_NAME 异常，先修复 $HTTPPROXY_PLUGIN_NAME 再继续修复 $PACKAGE_NAME"
    if ! run_nested_httpproxy_repair; then
        return 1
    fi
    log_info "$HTTPPROXY_PLUGIN_NAME 修复完成，重试 $subject 下载"
    return 0
}

download_file() {
    local url="$1"
    local destination="$2"
    local maximum="$3"
    local file_blocks

    case "$url" in
        https://update.xinqiucc.com/*|https://grayscale.peiluyou.com/*) ;;
        *) return 2 ;;
    esac
    [[ "$maximum" =~ ^[1-9][0-9]*$ ]] || return 3
    file_blocks=$(( (maximum + 1023) / 1024 ))

    case "$DOWNLOADER" in
        curl)
            (
                ulimit -f "$file_blocks" || exit 1
                curl --fail --silent --show-error \
                    --connect-timeout 15 --max-time 180 --retry 2 --max-filesize "$maximum" \
                    --proto '=https' --proto-redir '=https' --max-redirs 0 \
                    --output "$destination" --url "$url"
            ) || return 1
            ;;
        wget)
            (
                ulimit -f "$file_blocks" || exit 1
                wget -q -T 180 -t 2 --max-redirect=0 -O "$destination" "$url"
            ) || return 1
            ;;
        *)
            return 4
            ;;
    esac
    [[ -f "$destination" && ! -L "$destination" ]] || return 5
    return 0
}

verify_regular_file_size_limit() {
    local file_path="$1"
    local maximum="$2"

    "$PYTHON_BIN" - "$file_path" "$maximum" <<'PY'
# -*- coding: utf-8 -*-
from __future__ import print_function
import os
import stat
import sys

path = sys.argv[1]
maximum = int(sys.argv[2])
try:
    file_stat = os.lstat(path)
except OSError as exc:
    sys.stderr.write("无法读取文件状态: %s\n" % exc)
    sys.exit(1)
if not stat.S_ISREG(file_stat.st_mode):
    sys.stderr.write("文件不是普通文件\n")
    sys.exit(1)
size = file_stat.st_size
if size <= 0 or size > maximum:
    sys.stderr.write("文件大小 %d 超出允许范围 (1..%d)\n" % (size, maximum))
    sys.exit(1)
PY
}

parse_packages() {
    local packages_file="$1"
    local output_file="$2"

    "$PYTHON_BIN" - "$packages_file" "$output_file" "$PACKAGE_NAME" "$EXPECTED_ARCH" \
            "$MAX_METADATA_UNCOMPRESSED_BYTES" "$MAX_PACKAGE_BYTES" <<'PY'
# -*- coding: utf-8 -*-
from __future__ import print_function

import gzip
import re
import sys
import zlib


def fail(kind, message):
    sys.stderr.write("%s:%s\n" % (kind, message))
    sys.exit(1)


def parse_version(version):
    match = re.match(r"^(?:([0-9]+):)?([0-9][0-9A-Za-z.+:~-]*)\Z", version)
    if not match:
        raise ValueError("Version 不是有效的 Debian/IPK 版本")
    epoch = int(match.group(1) or "0")
    remainder = match.group(2)
    if ":" in remainder and match.group(1) is None:
        raise ValueError("没有 epoch 时 upstream version 不允许包含冒号")
    if "-" in remainder:
        upstream, revision = remainder.rsplit("-", 1)
        if not upstream or not revision or not re.match(r"^[0-9A-Za-z.+~]+\Z", revision):
            raise ValueError("Debian/IPK revision 无效")
    else:
        upstream = remainder
        revision = ""
    return epoch, upstream, revision


def order_char(char):
    if char == "~":
        return -1
    if not char:
        return 0
    if char.isdigit():
        return 0
    if char.isalpha() and ord(char) < 128:
        return ord(char)
    return ord(char) + 256


def compare_part(left, right):
    left_index = 0
    right_index = 0
    while left_index < len(left) or right_index < len(right):
        while ((left_index < len(left) and not left[left_index].isdigit()) or
               (right_index < len(right) and not right[right_index].isdigit())):
            left_char = left[left_index] if left_index < len(left) else ""
            right_char = right[right_index] if right_index < len(right) else ""
            left_order = order_char(left_char)
            right_order = order_char(right_char)
            if left_order != right_order:
                return -1 if left_order < right_order else 1
            if left_index < len(left):
                left_index += 1
            if right_index < len(right):
                right_index += 1

        left_end = left_index
        right_end = right_index
        while left_end < len(left) and left[left_end].isdigit():
            left_end += 1
        while right_end < len(right) and right[right_end].isdigit():
            right_end += 1
        left_digits = left[left_index:left_end].lstrip("0")
        right_digits = right[right_index:right_end].lstrip("0")
        if len(left_digits) != len(right_digits):
            return -1 if len(left_digits) < len(right_digits) else 1
        if left_digits != right_digits:
            return -1 if left_digits < right_digits else 1
        left_index = left_end
        right_index = right_end
    return 0


def compare_versions(left, right):
    left_epoch, left_upstream, left_revision = parse_version(left)
    right_epoch, right_upstream, right_revision = parse_version(right)
    if left_epoch != right_epoch:
        return -1 if left_epoch < right_epoch else 1
    upstream_result = compare_part(left_upstream, right_upstream)
    if upstream_result:
        return upstream_result
    return compare_part(left_revision, right_revision)


source_path, output_path, package_name, expected_arch = sys.argv[1:5]
max_uncompressed = int(sys.argv[5])
max_package = int(sys.argv[6])

try:
    handle = gzip.open(source_path, "rb")
    try:
        raw = handle.read(max_uncompressed + 1)
    finally:
        handle.close()
except (IOError, OSError, EOFError, zlib.error) as exc:
    fail("PARSE", "无法读取 Packages.gz: %s" % exc)
if len(raw) > max_uncompressed:
    fail("SIZE", "解压后的 Packages 内容超过安全上限")
try:
    text = raw.decode("utf-8")
except UnicodeDecodeError:
    fail("PARSE", "Packages 内容不是有效 UTF-8 文本")

text = text.replace("\r\n", "\n").replace("\r", "\n")
stanzas = re.split(r"\n[ \t]*\n", text) if text.strip(" \t\n") else []
matching_package_count = 0
matching_arch_count = 0
candidates = []
required_fields = ("Version", "Architecture", "Filename", "Size", "MD5Sum")

for stanza_number, stanza in enumerate(stanzas, 1):
    fields = []
    malformed = False
    for line in stanza.split("\n"):
        if not line:
            continue
        if any((ord(char) < 32 and char != "\t") or ord(char) == 127 for char in line):
            malformed = True
            continue
        if line[0] in " \t":
            if not fields:
                malformed = True
                continue
            key, value = fields[-1]
            fields[-1] = (key, value + "\n" + line[1:])
            continue
        if ":" not in line:
            malformed = True
            continue
        key, value = line.split(":", 1)
        if not re.match(r"^[A-Za-z0-9][A-Za-z0-9-]*\Z", key):
            malformed = True
            continue
        fields.append((key, value.lstrip(" \t")))

    package_values = [value for key, value in fields if key == "Package"]
    if package_name not in package_values:
        continue
    matching_package_count += 1
    if malformed or package_values != [package_name]:
        fail("RESULT", "匹配软件包的第 %d 个段格式损坏或 Package 字段重复" % stanza_number)

    architecture_values = [value for key, value in fields if key == "Architecture"]
    if len(architecture_values) != 1:
        fail("ARCH", "匹配软件包的 Architecture 必须且只能出现一次")
    if architecture_values[0] != expected_arch:
        continue
    matching_arch_count += 1

    values = {}
    for required in required_fields:
        found = [value for key, value in fields if key == required]
        if len(found) != 1:
            fail("RESULT", "匹配候选字段 %s 必须且只能出现一次" % required)
        values[required] = found[0]

    version = values["Version"]
    architecture = values["Architecture"]
    filename = values["Filename"]
    size_text = values["Size"]
    md5sum = values["MD5Sum"]
    try:
        parse_version(version)
    except ValueError as exc:
        fail("RESULT", "匹配候选无效: %s" % exc)
    filename_version = version.split(":", 1)[1] if re.match(r"^[0-9]+:", version) else version
    expected_filename = "%s_%s_%s.ipk" % (package_name, filename_version, architecture)
    if (not filename or len(filename.encode("ascii", "ignore")) != len(filename) or
            len(filename) > 255 or filename in (".", "..") or "/" in filename or
            "\\" in filename or ".." in filename or "?" in filename or "#" in filename or
            any(char.isspace() or ord(char) < 32 or ord(char) == 127 for char in filename)):
        fail("RESULT", "匹配候选的 Filename 不是安全的纯 ASCII 文件名")
    if filename != expected_filename:
        fail("RESULT", "Filename 与 Package/Version/Architecture 不一致，预期为 %s" % expected_filename)
    if not re.match(r"^[0-9]+\Z", size_text):
        fail("RESULT", "匹配候选的 Size 必须是正十进制整数")
    size = int(size_text, 10)
    if size <= 0 or size > max_package:
        fail("RESULT", "匹配候选的 Size 超出允许范围 (1..%d)" % max_package)
    if not re.match(r"^[0-9A-Fa-f]{32}\Z", md5sum):
        fail("RESULT", "匹配候选的 MD5Sum 必须是 32 位十六进制值")
    selected_fields = (version, architecture, filename, str(size), md5sum.lower())
    raw_fields = tuple(sorted(fields))
    candidates.append((selected_fields, raw_fields))

if matching_package_count == 0:
    fail("NOT_FOUND", "未找到精确的 Package: %s 段" % package_name)
if matching_arch_count == 0:
    fail("ARCH", "软件包 %s 没有架构为 %s 的候选" % (package_name, expected_arch))
if not candidates:
    fail("RESULT", "没有有效的软件包候选")

newest = candidates[0]
for candidate in candidates[1:]:
    comparison = compare_versions(candidate[0][0], newest[0][0])
    if comparison > 0:
        newest = candidate

for candidate in candidates:
    if compare_versions(candidate[0][0], newest[0][0]) == 0 and candidate[1] != newest[1]:
        fail("AMBIGUOUS", "最高版本 %s 存在不一致的重复元数据" % newest[0][0])

try:
    output = open(output_path, "wb")
    try:
        payload = "\n".join(newest[0]) + "\n"
        output.write(payload.encode("ascii"))
    finally:
        output.close()
except (IOError, OSError) as exc:
    fail("RESULT", "无法写入解析结果: %s" % exc)
PY
}

load_parsed_metadata() {
    local parsed_file="$1"
    local fields=()
    local value

    [[ -f "$parsed_file" && ! -L "$parsed_file" ]] || return 1
    while IFS= read -r value || [[ -n "$value" ]]; do
        fields+=("$value")
    done < "$parsed_file"
    [[ "${#fields[@]}" -eq 5 ]] || return 1
    PACKAGE_VERSION="${fields[0]}"
    PACKAGE_ARCH="${fields[1]}"
    PACKAGE_FILENAME="${fields[2]}"
    PACKAGE_SIZE="${fields[3]}"
    PACKAGE_MD5="${fields[4]}"
    [[ -n "$PACKAGE_VERSION" && -n "$PACKAGE_ARCH" && -n "$PACKAGE_FILENAME" &&
       -n "$PACKAGE_SIZE" && -n "$PACKAGE_MD5" ]]
}

verify_package() {
    local package_path="$1"
    local expected_size="$2"
    local expected_md5="$3"

    "$PYTHON_BIN" - "$package_path" "$expected_size" "$expected_md5" <<'PY'
# -*- coding: utf-8 -*-
from __future__ import print_function
import hashlib
import os
import stat
import sys

path, expected_size, expected_md5 = sys.argv[1:4]
try:
    file_stat = os.lstat(path)
except OSError as exc:
    sys.stderr.write("无法读取 IPK 文件状态: %s\n" % exc)
    sys.exit(1)
if not stat.S_ISREG(file_stat.st_mode):
    sys.stderr.write("IPK 不是普通文件\n")
    sys.exit(1)
actual_size = file_stat.st_size
if actual_size != int(expected_size):
    sys.stderr.write("IPK 大小校验失败: 实际 %d，预期 %s\n" % (actual_size, expected_size))
    sys.exit(1)

digest = hashlib.md5()
try:
    with open(path, "rb") as handle:
        while True:
            block = handle.read(1024 * 1024)
            if not block:
                break
            digest.update(block)
except (IOError, OSError) as exc:
    sys.stderr.write("无法读取 IPK: %s\n" % exc)
    sys.exit(1)
actual_md5 = digest.hexdigest()
if actual_md5.lower() != expected_md5.lower():
    sys.stderr.write("IPK MD5 校验失败: 实际 %s，预期 %s\n" % (actual_md5, expected_md5))
    sys.exit(1)
PY
}

extract_data_archive() {
    local package_path="$1"
    local data_archive="$2"
    local members_file="$TEMP_DIR/ar-members.txt"

    ar t "$package_path" > "$members_file" || return 1
    "$PYTHON_BIN" - "$members_file" <<'PY'
# -*- coding: utf-8 -*-
from __future__ import print_function
import sys

names = []
try:
    with open(sys.argv[1], "rb") as handle:
        raw_names = handle.read().splitlines()
except (IOError, OSError) as exc:
    sys.stderr.write("无法读取 ar 成员列表: %s\n" % exc)
    sys.exit(1)
for raw in raw_names:
    try:
        name = raw.decode("ascii")
    except UnicodeDecodeError:
        sys.stderr.write("IPK 包含非 ASCII 的 ar 成员名\n")
        sys.exit(1)
    if (not name or name in (".", "..") or "/" in name or "\\" in name or
            ".." in name or any(char.isspace() or ord(char) < 32 for char in name)):
        sys.stderr.write("IPK 包含不安全的 ar 成员名: %r\n" % name)
        sys.exit(1)
    names.append(name)
if names.count("data.tar.gz") != 1:
    sys.stderr.write("IPK 必须且只能包含一个 data.tar.gz\n")
    sys.exit(1)
PY
    [[ $? -eq 0 ]] || return 1
    ar p "$package_path" data.tar.gz > "$data_archive" || return 1
    verify_regular_file_size_limit "$data_archive" "$MAX_PACKAGE_BYTES"
}

validate_payload_archive() {
    local data_archive="$1"
    local target_root="$2"

    UPGRADE_SERVICE_DIR_NAME="$SERVICE_DIR_NAME" \
        "$PYTHON_BIN" - "$data_archive" "$target_root" \
            "$MAX_PAYLOAD_BYTES" "$MAX_ARCHIVE_MEMBERS" "$MAX_ARCHIVE_PATH_BYTES" <<'PY'
# -*- coding: utf-8 -*-
from __future__ import print_function

import os
import posixpath
import re
import stat
import sys
import tarfile


def fail(message):
    sys.stderr.write("数据归档校验失败: %s\n" % message)
    sys.exit(1)


try:
    service_dir = os.environ.pop("UPGRADE_SERVICE_DIR_NAME")
except KeyError:
    fail("缺少服务目录标识")
try:
    service_dir.encode("ascii")
except (UnicodeDecodeError, UnicodeEncodeError):
    fail("服务目录标识不是安全 ASCII")
if (len(service_dir) > 74 or
        not re.match(r"^miner\.plugin-[a-z0-9]+(?:-[a-z0-9]+)*\.ipk\Z", service_dir)):
    fail("服务目录标识格式无效")

archive_path, target_root = sys.argv[1:3]
max_payload = int(sys.argv[3])
max_members = int(sys.argv[4])
max_path_bytes = int(sys.argv[5])

try:
    archive = tarfile.open(archive_path, "r|gz")
except (tarfile.TarError, IOError, OSError) as exc:
    fail("无法读取 data.tar.gz: %s" % exc)

normalized = []
seen = set()
symlinks = set()
total_size = 0
start_member = None
member_count = 0

try:
    for member in archive:
        member_count += 1
        if member_count > max_members:
            fail("归档成员数量超过安全上限")
        name = member.name
        if (not name or len(name.encode("utf-8")) > max_path_bytes or "\\" in name or
                "\x00" in name or name.startswith("/") or
                any(ord(char) < 32 or ord(char) == 127 for char in name)):
            fail("成员路径不安全或过长: %r" % name)
        parts = [part for part in name.split("/") if part not in ("", ".")]
        if ".." in parts or any(len(part.encode("utf-8")) > 255 for part in parts):
            fail("成员路径包含目录穿越或过长分量: %r" % name)
        clean = posixpath.normpath(name)
        while clean.startswith("./"):
            clean = clean[2:]
        if clean == ".":
            if not member.isdir():
                fail("归档根成员必须是目录")
            normalized.append((clean, name))
            continue
        if clean != service_dir and not clean.startswith(service_dir + "/"):
            fail("成员不在 %s 目录内: %r" % (service_dir, name))
        if clean in seen:
            fail("成员路径重复: %r" % clean)
        seen.add(clean)
        if member.isdev() or member.isfifo() or member.islnk():
            fail("不允许设备、FIFO 或硬链接成员: %r" % name)
        if member.mode & 0o7000 or member.mode & 0o002:
            fail("成员包含特殊权限或全局写权限: %r" % name)
        if member.issym():
            link = member.linkname
            if (not link or len(link.encode("utf-8")) > max_path_bytes or "\\" in link or
                    "\x00" in link or link.startswith("/")):
                fail("符号链接目标不安全或过长: %r" % link)
            resolved = posixpath.normpath(posixpath.join(posixpath.dirname(clean), link))
            if resolved != service_dir and not resolved.startswith(service_dir + "/"):
                fail("符号链接指向服务目录之外: %r" % link)
            symlinks.add(clean)
        elif not (member.isdir() or member.isfile()):
            fail("不支持的归档成员类型: %r" % name)
        if clean == service_dir + "/start.sh":
            start_member = (member.isfile(), member.mode)
        if member.size < 0:
            fail("成员大小无效: %r" % name)
        total_size += member.size
        if total_size > max_payload:
            fail("归档展开大小超过安全上限")
        normalized.append((clean, name))
finally:
    archive.close()

if member_count == 0:
    fail("data.tar.gz 为空")

for clean, original_name in normalized:
    if clean == ".":
        continue
    parent = posixpath.dirname(clean)
    while parent and parent != ".":
        if parent in symlinks:
            fail("成员位于归档符号链接之下: %r" % original_name)
        parent = posixpath.dirname(parent)

    destination = target_root
    for part in clean.split("/"):
        destination = os.path.join(destination, part)
        try:
            mode = os.lstat(destination).st_mode
        except OSError:
            continue
        if stat.S_ISLNK(mode):
            fail("目标中已有符号链接会改变解压位置: %s" % destination)

if start_member is None or not start_member[0] or start_member[1] & 0o111 == 0:
    fail("归档缺少可执行的 %s/start.sh" % service_dir)
PY
}

validate_target_root() {
    local target_parent="${TARGET_ROOT%/*}"

    [[ -d "$target_parent" && ! -L "$target_parent" ]] || return 1
    if [[ -e "$TARGET_ROOT" || -L "$TARGET_ROOT" ]]; then
        [[ -d "$TARGET_ROOT" && ! -L "$TARGET_ROOT" ]] || return 1
    fi
    return 0
}

validate_target() {
    validate_target_root || return 1
    SERVICE_PATH="$TARGET_ROOT/$SERVICE_DIR_NAME"
    STOP_SCRIPT="$SERVICE_PATH/stop.sh"
    START_SCRIPT="$SERVICE_PATH/start.sh"
    if [[ -e "$SERVICE_PATH" || -L "$SERVICE_PATH" ]]; then
        [[ -d "$SERVICE_PATH" && ! -L "$SERVICE_PATH" ]] || return 3
    fi
    if [[ -e "$STOP_SCRIPT" || -L "$STOP_SCRIPT" ]]; then
        [[ -f "$STOP_SCRIPT" && ! -L "$STOP_SCRIPT" && -x "$STOP_SCRIPT" ]] || return 2
    fi
    return 0
}

update_plugin_info() {
    local file_path="$1"
    local package_name="$2"
    local package_version="$3"
    local package_md5="$4"

    UPGRADE_PLUGIN_INFO_FILE="$file_path" \
        UPGRADE_PACKAGE_NAME="$package_name" \
        UPGRADE_PACKAGE_VERSION="$package_version" \
        UPGRADE_PACKAGE_MD5="$package_md5" \
        "$PYTHON_BIN" - "$MAX_PLUGIN_INFO_BYTES" <<'PY'
# -*- coding: utf-8 -*-
from __future__ import print_function

import errno
import fcntl
import json
import os
import re
import stat
import sys
import tempfile
import time

environment_missing = object()
file_path_arg = os.environ.pop("UPGRADE_PLUGIN_INFO_FILE", environment_missing)
package_arg = os.environ.pop("UPGRADE_PACKAGE_NAME", environment_missing)
version_arg = os.environ.pop("UPGRADE_PACKAGE_VERSION", environment_missing)
md5_arg = os.environ.pop("UPGRADE_PACKAGE_MD5", environment_missing)

try:
    text_type = unicode
except NameError:
    text_type = str


class UpdateFailure(Exception):
    def __init__(self, kind, message):
        Exception.__init__(self, message)
        self.kind = kind
        self.message = message


def same_identity(left, right):
    return left.st_dev == right.st_dev and left.st_ino == right.st_ino


def content_signature(file_stat):
    return (
        file_stat.st_size,
        file_stat.st_mode,
        file_stat.st_uid,
        file_stat.st_gid,
        getattr(file_stat, "st_mtime_ns", file_stat.st_mtime),
        getattr(file_stat, "st_ctime_ns", file_stat.st_ctime),
    )


def verify_trusted_directory(directory_stat, effective_uid):
    if (not stat.S_ISDIR(directory_stat.st_mode) or
            directory_stat.st_mode & 0o022):
        raise UpdateFailure(
            "DIRECTORY", "plugin info path contains an untrusted directory")


def verify_trusted_target(file_stat):
    if not stat.S_ISREG(file_stat.st_mode):
        raise UpdateFailure(
            "FILE", "plugin info file has an untrusted owner, mode, or type")


ANCHOR_COMPONENTS = ("xyapp", "plugin", "plugin_info")
# O_NOFOLLOW 会让任何一个是软链接的路径段直接 ELOOP，xybk 上 /xyapp 常为软链接，故不使用。
ANCHOR_FLAGS = os.O_RDONLY | os.O_DIRECTORY


def describe_os_error(path, exc):
    code = getattr(exc, "errno", None)
    name = errno.errorcode.get(code, "UNKNOWN")
    detail = getattr(exc, "strerror", None) or "no detail"
    return "%s [%s(%s) %s]" % (path, name, code, detail)


def anchor_fixed_directory():
    flags = ANCHOR_FLAGS
    effective_uid = os.geteuid()
    anchors = []
    current_path = "/"
    try:
        root_fd = os.open("/", flags)
        try:
            root_stat = os.fstat(root_fd)
            verify_trusted_directory(root_stat, effective_uid)
        except Exception:
            os.close(root_fd)
            raise
        anchors.append(("/", root_fd, root_stat))
        os.fchdir(root_fd)
        for component in ANCHOR_COMPONENTS:
            current_path = (current_path.rstrip("/") + "/" + component)
            next_fd = os.open(component, flags)
            try:
                next_stat = os.fstat(next_fd)
                verify_trusted_directory(next_stat, effective_uid)
                os.fchdir(next_fd)
            except Exception:
                os.close(next_fd)
                raise
            anchors.append((component, next_fd, next_stat))
        return anchors
    except UpdateFailure:
        for _, directory_fd, _ in reversed(anchors):
            try:
                os.close(directory_fd)
            except OSError:
                pass
        raise
    except OSError as exc:
        described = describe_os_error(current_path, exc)
        for _, directory_fd, _ in reversed(anchors):
            try:
                os.close(directory_fd)
            except OSError:
                pass
        # 部分节点根本没有 plugin_info 目录，这属于可跳过的情况，不算失败。
        if getattr(exc, "errno", None) in (errno.ENOENT, errno.ENOTDIR):
            raise UpdateFailure("ABSENT", "plugin info directory does not exist: " + described)
        raise UpdateFailure(
            "DIRECTORY",
            "plugin info directory cannot be anchored safely: " + described)


def verify_anchor_chain(anchors):
    flags = ANCHOR_FLAGS
    effective_uid = os.geteuid()
    reopened_fd = None
    failure = None
    try:
        root_name, root_fd, expected_root_stat = anchors[0]
        retained_root_stat = os.fstat(root_fd)
        verify_trusted_directory(retained_root_stat, effective_uid)
        if root_name != "/" or not same_identity(retained_root_stat, expected_root_stat):
            raise UpdateFailure("DIRECTORY", "anchored filesystem root identity changed")
        reopened_fd = os.open("/", flags)
        reopened_root_stat = os.fstat(reopened_fd)
        verify_trusted_directory(reopened_root_stat, effective_uid)
        if not same_identity(reopened_root_stat, retained_root_stat):
            raise UpdateFailure("DIRECTORY", "filesystem root was replaced")
        os.close(reopened_fd)
        reopened_fd = None

        for index in range(1, len(anchors)):
            _, parent_fd, expected_parent_stat = anchors[index - 1]
            component, child_fd, expected_child_stat = anchors[index]
            retained_parent_stat = os.fstat(parent_fd)
            retained_child_stat = os.fstat(child_fd)
            verify_trusted_directory(retained_parent_stat, effective_uid)
            verify_trusted_directory(retained_child_stat, effective_uid)
            if (not same_identity(retained_parent_stat, expected_parent_stat) or
                    not same_identity(retained_child_stat, expected_child_stat)):
                raise UpdateFailure("DIRECTORY", "retained plugin info directory identity changed")
            os.fchdir(parent_fd)
            reopened_fd = os.open(component, flags)
            reopened_child_stat = os.fstat(reopened_fd)
            verify_trusted_directory(reopened_child_stat, effective_uid)
            if not same_identity(reopened_child_stat, retained_child_stat):
                raise UpdateFailure("DIRECTORY", "plugin info directory chain was replaced")
            os.close(reopened_fd)
            reopened_fd = None

        final_fd = anchors[-1][1]
        os.fchdir(final_fd)
        cwd_stat = os.lstat(".")
        final_stat = os.fstat(final_fd)
        verify_trusted_directory(cwd_stat, effective_uid)
        verify_trusted_directory(final_stat, effective_uid)
        if not same_identity(cwd_stat, final_stat):
            raise UpdateFailure("DIRECTORY", "plugin info directory became detached")
    except UpdateFailure as exc:
        failure = exc
    except OSError:
        failure = UpdateFailure(
            "DIRECTORY", "plugin info directory chain cannot be revalidated")
    finally:
        if reopened_fd is not None:
            try:
                os.close(reopened_fd)
            except OSError:
                pass
        try:
            os.fchdir(anchors[-1][1])
        except OSError:
            failure = UpdateFailure(
                "DIRECTORY", "cannot restore the anchored plugin info directory")
    if failure is not None:
        raise failure


def verify_target(path, expected_stat, expected_signature):
    try:
        current_stat = os.lstat(path)
    except OSError:
        raise UpdateFailure("FILE", "plugin info file is missing or cannot be inspected")
    verify_trusted_target(current_stat)
    if (not same_identity(current_stat, expected_stat) or
            content_signature(current_stat) != expected_signature):
        raise UpdateFailure("FILE", "plugin info file is unsafe, changed, or replaced")


def verify_temp(path, expected_stat):
    try:
        current_stat = os.lstat(path)
    except OSError:
        raise UpdateFailure("WRITE", "temporary plugin info file is missing")
    if not stat.S_ISREG(current_stat.st_mode) or not same_identity(current_stat, expected_stat):
        raise UpdateFailure("WRITE", "temporary plugin info file was replaced")


def read_bounded(file_descriptor, maximum):
    chunks = []
    remaining = maximum + 1
    try:
        while remaining > 0:
            chunk = os.read(file_descriptor, min(65536, remaining))
            if not chunk:
                break
            chunks.append(chunk)
            remaining -= len(chunk)
    except OSError:
        raise UpdateFailure("FILE", "plugin info file cannot be read")
    raw = b"".join(chunks)
    if len(raw) > maximum:
        raise UpdateFailure("CONTENT", "plugin info JSON exceeds the size limit")
    return raw


def reread_target(file_descriptor, maximum):
    try:
        os.lseek(file_descriptor, 0, os.SEEK_SET)
    except OSError:
        raise UpdateFailure("FILE", "plugin info file cannot be rewound for revalidation")
    chunks = []
    remaining = maximum + 1
    try:
        while remaining > 0:
            chunk = os.read(file_descriptor, min(65536, remaining))
            if not chunk:
                break
            chunks.append(chunk)
            remaining -= len(chunk)
    except OSError:
        raise UpdateFailure("FILE", "plugin info file cannot be reread before replacement")
    return b"".join(chunks)


def reject_constant(value):
    raise ValueError("non-standard JSON constant: %s" % value)


def reject_duplicate_pairs(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate JSON object key")
        result[key] = value
    return result


def scan_top_level(text):
    decoder = json.JSONDecoder(
        object_pairs_hook=reject_duplicate_pairs,
        parse_constant=reject_constant,
    )
    whitespace = u" \t\r\n"

    def skip_whitespace(index):
        while index < len(text) and text[index] in whitespace:
            index += 1
        return index

    index = skip_whitespace(0)
    if index >= len(text) or text[index] != u"{":
        raise UpdateFailure("CONTENT", "plugin info JSON must be a top-level object")
    index = skip_whitespace(index + 1)
    fields = {}
    if index < len(text) and text[index] == u"}":
        index += 1
    else:
        while True:
            try:
                key, key_end = decoder.raw_decode(text, index)
            except (TypeError, ValueError, RuntimeError):
                raise UpdateFailure("CONTENT", "plugin info JSON contains an invalid object key")
            if not isinstance(key, text_type):
                raise UpdateFailure("CONTENT", "plugin info JSON object key is not a string")
            index = skip_whitespace(key_end)
            if index >= len(text) or text[index] != u":":
                raise UpdateFailure("CONTENT", "plugin info JSON object key has no value separator")
            value_start = skip_whitespace(index + 1)
            try:
                value, value_end = decoder.raw_decode(text, value_start)
            except (TypeError, ValueError, RuntimeError):
                raise UpdateFailure("CONTENT", "plugin info JSON contains an invalid value")
            if key in fields:
                raise UpdateFailure("CONTENT", "top-level JSON object keys must be unique")
            fields[key] = (value, value_start, value_end)
            index = skip_whitespace(value_end)
            if index >= len(text):
                raise UpdateFailure("CONTENT", "plugin info JSON object is incomplete")
            if text[index] == u"}":
                index += 1
                break
            if text[index] != u",":
                raise UpdateFailure("CONTENT", "plugin info JSON object has an invalid delimiter")
            index = skip_whitespace(index + 1)

    if skip_whitespace(index) != len(text):
        raise UpdateFailure("CONTENT", "plugin info JSON has trailing non-whitespace content")
    return fields


def ascii_text(value, label):
    try:
        if isinstance(value, text_type):
            value.encode("ascii")
            return value
        return value.decode("ascii")
    except (UnicodeDecodeError, UnicodeEncodeError):
        raise UpdateFailure("CONTENT", "%s is not ASCII" % label)


def json_string(value):
    encoded = json.dumps(value, ensure_ascii=True)
    if not isinstance(encoded, text_type):
        encoded = encoded.decode("ascii")
    return encoded


def remove_created_temp(path, expected_stat):
    if path is None or expected_stat is None:
        return
    try:
        current_stat = os.lstat(path)
        if stat.S_ISREG(current_stat.st_mode) and same_identity(current_stat, expected_stat):
            os.unlink(path)
    except OSError:
        pass


def safe_temp_basename(created_path):
    try:
        basename = os.path.basename(os.path.normpath(created_path))
        if (not basename or
                basename in (u".", u"..") or
                os.sep in basename or
                (os.altsep and os.altsep in basename)):
            return None
        return basename
    except (AttributeError, TypeError, ValueError):
        return None


maximum_bytes = int(sys.argv[1])
anchors = []
directory_fd = None
target_fd = None
temp_fd = None
temp_handle = None
temp_path = None
temp_stat = None
failure = None

try:
    if file_path_arg is environment_missing or not file_path_arg:
        raise UpdateFailure("FILE", "plugin info file path is missing or empty")
    if package_arg is environment_missing or not package_arg:
        raise UpdateFailure("FILE", "package name is missing or empty")
    if version_arg is environment_missing or not version_arg:
        raise UpdateFailure("CONTENT", "package version is missing or empty")
    if md5_arg is environment_missing or not md5_arg:
        raise UpdateFailure("CONTENT", "package MD5 is missing or empty")
    package_name = ascii_text(package_arg, "package name")
    package_version = ascii_text(version_arg, "package version")
    package_md5 = ascii_text(md5_arg, "package MD5")
    try:
        file_path = ascii_text(file_path_arg, "plugin info file path")
    except UpdateFailure:
        raise UpdateFailure("FILE", "plugin info file path is not safe ASCII")
    if not re.match(r"^plugin-[a-z0-9]+(?:-[a-z0-9]+)*\Z", package_name):
        raise UpdateFailure("FILE", "package name cannot form a safe plugin info basename")
    target_basename = package_name + u"-info.json"
    expected_path = u"/xyapp/plugin/plugin_info/" + target_basename
    if file_path != expected_path:
        raise UpdateFailure("FILE", "plugin info file path does not match the fixed expected path")

    anchors = anchor_fixed_directory()
    directory_fd = anchors[-1][1]
    try:
        fcntl.flock(directory_fd, fcntl.LOCK_EX)
    except (IOError, OSError):
        raise UpdateFailure("DIRECTORY", "plugin info directory cannot be locked")
    verify_anchor_chain(anchors)

    try:
        target_stat = os.lstat(target_basename)
    except OSError as exc:
        # 文件不存在则无需更新版本信息，按可跳过处理；其余错误仍视为失败。
        if getattr(exc, "errno", None) in (errno.ENOENT, errno.ENOTDIR):
            raise UpdateFailure(
                "ABSENT",
                "plugin info file does not exist: " + describe_os_error(expected_path, exc))
        raise UpdateFailure(
            "FILE",
            "plugin info file cannot be inspected: " + describe_os_error(expected_path, exc))
    verify_trusted_target(target_stat)
    if target_stat.st_size > maximum_bytes:
        raise UpdateFailure("CONTENT", "plugin info JSON exceeds the size limit")

    target_flags = os.O_RDONLY | os.O_NOFOLLOW
    try:
        target_fd = os.open(target_basename, target_flags)
        opened_target_stat = os.fstat(target_fd)
    except OSError:
        raise UpdateFailure("FILE", "plugin info file cannot be opened safely")
    verify_trusted_target(opened_target_stat)
    if not same_identity(opened_target_stat, target_stat):
        raise UpdateFailure("FILE", "plugin info file was replaced while opening")

    target_stat = opened_target_stat
    target_signature = content_signature(opened_target_stat)
    raw = read_bounded(target_fd, maximum_bytes)
    try:
        read_target_stat = os.fstat(target_fd)
    except OSError:
        raise UpdateFailure("FILE", "plugin info file cannot be revalidated after reading")
    verify_trusted_target(read_target_stat)
    if (not same_identity(read_target_stat, target_stat) or
            content_signature(read_target_stat) != target_signature):
        raise UpdateFailure("FILE", "plugin info file changed while reading")

    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        raise UpdateFailure("CONTENT", "plugin info JSON is not valid UTF-8")
    fields = scan_top_level(text)
    required = (u"package", u"local_version", u"md5", u"install_time")
    for key in required:
        if key not in fields:
            raise UpdateFailure("CONTENT", "required top-level JSON keys must occur exactly once")
    package_value = fields[u"package"][0]
    if not isinstance(package_value, text_type) or package_value != package_name:
        raise UpdateFailure("CONTENT", "plugin info package does not match the selected package")

    replacements = []
    new_values = {
        u"local_version": json_string(package_version),
        u"md5": json_string(package_md5),
        u"install_time": text_type(int(time.time())),
    }
    for key, replacement in new_values.items():
        value_start, value_end = fields[key][1:3]
        replacements.append((value_start, value_end, replacement))
    for value_start, value_end, replacement in sorted(replacements, reverse=True):
        text = text[:value_start] + replacement + text[value_end:]
    try:
        updated_raw = text.encode("utf-8")
    except (UnicodeEncodeError, RuntimeError):
        raise UpdateFailure("CONTENT", "plugin info JSON cannot be encoded as valid UTF-8")
    if len(updated_raw) > maximum_bytes:
        raise UpdateFailure("CONTENT", "updated plugin info JSON exceeds the size limit")

    verify_anchor_chain(anchors)
    try:
        temp_fd, created_temp_path = tempfile.mkstemp(
            prefix=".%s." % target_basename, suffix=".tmp", dir=".")
    except (IOError, OSError):
        raise UpdateFailure("WRITE", "temporary plugin info file cannot be created")
    temp_path = safe_temp_basename(created_temp_path)
    try:
        temp_stat = os.fstat(temp_fd)
    except OSError:
        raise UpdateFailure("WRITE", "temporary plugin info file cannot be inspected")
    if temp_path is None:
        raise UpdateFailure("WRITE", "temporary plugin info path is not a safe relative basename")
    verify_anchor_chain(anchors)
    verify_temp(temp_path, temp_stat)

    try:
        owner_stat = os.fstat(temp_fd)
        if (owner_stat.st_uid != target_stat.st_uid or
                owner_stat.st_gid != target_stat.st_gid):
            os.fchown(temp_fd, target_stat.st_uid, target_stat.st_gid)
        owner_stat = os.fstat(temp_fd)
        if owner_stat.st_uid != target_stat.st_uid or owner_stat.st_gid != target_stat.st_gid:
            raise OSError("ownership mismatch")
        os.fchmod(temp_fd, stat.S_IMODE(target_stat.st_mode))
        mode_stat = os.fstat(temp_fd)
        if stat.S_IMODE(mode_stat.st_mode) != stat.S_IMODE(target_stat.st_mode):
            raise OSError("mode mismatch")
        temp_handle = os.fdopen(temp_fd, "wb")
        temp_fd = None
        temp_handle.write(updated_raw)
        temp_handle.flush()
        os.fsync(temp_handle.fileno())
        temp_handle.close()
        temp_handle = None
    except (IOError, OSError):
        raise UpdateFailure("WRITE", "plugin info temporary file cannot be written safely")

    verify_anchor_chain(anchors)
    verify_temp(temp_path, temp_stat)
    try:
        held_target_stat = os.fstat(target_fd)
    except OSError:
        raise UpdateFailure("FILE", "plugin info file cannot be revalidated before replacement")
    verify_trusted_target(held_target_stat)
    if (not same_identity(held_target_stat, target_stat) or
            content_signature(held_target_stat) != target_signature):
        raise UpdateFailure("FILE", "plugin info file changed before replacement")
    current_raw = reread_target(target_fd, maximum_bytes)
    try:
        reread_target_stat = os.fstat(target_fd)
    except OSError:
        raise UpdateFailure("FILE", "plugin info file cannot be revalidated after rereading")
    verify_trusted_target(reread_target_stat)
    if (current_raw != raw or
            not same_identity(reread_target_stat, target_stat) or
            content_signature(reread_target_stat) != target_signature):
        raise UpdateFailure("FILE", "plugin info file content changed before replacement")
    verify_target(target_basename, target_stat, target_signature)
    verify_anchor_chain(anchors)
    verify_temp(temp_path, temp_stat)
    try:
        os.rename(temp_path, target_basename)
    except OSError:
        raise UpdateFailure("WRITE", "atomic plugin info replacement failed")
    temp_path = None
    temp_stat = None
    verify_anchor_chain(anchors)
    try:
        os.fsync(directory_fd)
    except OSError:
        raise UpdateFailure(
            "WRITE", "replacement completed but directory durability is uncertain")
except UpdateFailure as exc:
    failure = exc
except Exception:
    failure = UpdateFailure("WRITE", "unexpected plugin info update failure")
finally:
    if temp_handle is not None:
        try:
            temp_handle.close()
        except (IOError, OSError):
            pass
    if temp_fd is not None:
        try:
            os.close(temp_fd)
        except OSError:
            pass
    remove_created_temp(temp_path, temp_stat)
    if target_fd is not None:
        try:
            os.close(target_fd)
        except OSError:
            pass
    for _, anchored_fd, _ in reversed(anchors):
        try:
            os.close(anchored_fd)
        except OSError:
            pass

if failure is not None:
    sys.stderr.write("%s:%s\n" % (failure.kind, failure.message))
    sys.exit(1)
PY
}

remove_workspace_path() {
    local cleanup_path="$1"
    local created="$2"

    [[ -n "$cleanup_path" ]] || return 0
    if [[ "$created" -ne 1 ]]; then
        record_cleanup_failure "临时路径未被确认由本脚本成功创建，拒绝递归删除: $cleanup_path"
        return 1
    fi
    case "$cleanup_path" in
        /tmp/upgrade-plugin.[A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9]) ;;
        *)
            record_cleanup_failure "临时目录路径不符合安全模式，拒绝递归删除: $cleanup_path"
            return 1
            ;;
    esac
    if [[ -L "$cleanup_path" ]]; then
        record_cleanup_failure "临时目录已变为符号链接，拒绝递归删除: $cleanup_path"
        return 1
    fi
    if [[ -e "$cleanup_path" ]]; then
        if [[ ! -d "$cleanup_path" ]]; then
            record_cleanup_failure "临时路径不再是目录，拒绝递归删除: $cleanup_path"
            return 1
        fi
        rm -rf "$cleanup_path" || {
            record_cleanup_failure "无法删除临时目录: $cleanup_path"
            return 1
        }
    fi
    return 0
}

safe_cleanup() {
    remove_workspace_path "$TEMP_DIR" "$WORKSPACE_CREATED" || return 1
    TEMP_DIR=""
    WORKSPACE_CREATED=0
    return 0
}

# 嵌套修复 httpproxy 期间外层工作目录被挂起保存，中途被信号打断时由退出钩子兜底回收。
cleanup_outer_workspace() {
    [[ -n "$OUTER_TEMP_DIR" ]] || return 0
    remove_workspace_path "$OUTER_TEMP_DIR" "$OUTER_WORKSPACE_CREATED" || return 1
    OUTER_TEMP_DIR=""
    OUTER_WORKSPACE_CREATED=0
    return 0
}

run_phase_machine() {
    local command_name
    local parse_output
    local parse_kind
    local download_status
    local target_status
    local payload_validation_status
    local plugin_info_output
    local plugin_info_kind
    local plugin_info_detail
    local plugin_info_line
    local resolver_output
    local resolver_status

    while :; do
        if [[ "$INTERRUPTED" -eq 1 && "$PHASE" != "CLEANUP" &&
                "$PHASE" != "FAILURE" ]]; then
            PHASE="CLEANUP"
        fi

        case "$PHASE" in
            ARGUMENT_CHECK)
                if [[ "$#" -ne 1 ]]; then
                    usage >&2
                    record_failure "SCRIPT_ARGUMENT_COUNT" "插件参数数量错误" \
                        "必须且只能提供一个 plugin-name 参数，实际数量为 $#" "否"
                    PHASE="FAILURE"
                    continue
                fi
                PACKAGE_NAME="$1"
                if ! is_safe_plugin_name "$PACKAGE_NAME"; then
                    usage >&2
                    record_failure "SCRIPT_ARGUMENT_INVALID" "插件名称无效" \
                        "plugin-name 必须是最长 64 字节的安全 ASCII 名称，例如 plugin-agent" "否"
                    PHASE="FAILURE"
                    continue
                fi
                SERVICE_DIR_NAME="miner.$PACKAGE_NAME.ipk"
                PLUGIN_INFO_FILE="$PLUGIN_INFO_ROOT/${PACKAGE_NAME}-info.json"
                PHASE="COMMAND_CHECK"
                ;;

            COMMAND_CHECK)
                for command_name in ar tar mktemp chmod rm mkdir; do
                    if ! command -v "$command_name" >/dev/null 2>&1; then
                        record_failure "SCRIPT_COMMAND_MISSING" "缺少必要命令" \
                            "升级前检查发现命令不可用: $command_name" "否"
                        break
                    fi
                    if ! check_base_command_capability "$command_name"; then
                        record_failure "SCRIPT_COMMAND_CAPABILITY" "必要命令能力不足" \
                            "升级前无法确认 $command_name 支持脚本所需的安全参数和操作" "否"
                        break
                    fi
                done
                if [[ -n "$FAILURE_CODE" ]]; then
                    PHASE="FAILURE"
                    continue
                fi
                if ! select_python; then
                    record_failure "SCRIPT_PYTHON_UNAVAILABLE" "Python 环境不满足要求" \
                        "需要 Python 2.7 或 Python 3 及 gzip、hashlib、tarfile 等标准模块" "否"
                    PHASE="FAILURE"
                    continue
                fi
                if ! check_downloader; then
                    record_failure "SCRIPT_DOWNLOADER_UNAVAILABLE" "安全下载工具不可用" \
                        "curl 或 wget 缺失，或不具备 HTTPS、无重定向和大小限制所需能力" "否"
                    PHASE="FAILURE"
                    continue
                fi
                PHASE="XYAPP_MOUNT_RECOVERY"
                ;;

            XYAPP_MOUNT_RECOVERY)
                recover_xyapp_mount
                PHASE="SYSNAME_READ"
                ;;

            SYSNAME_READ)
                if [[ ! -e "$SYSNAME_FILE" && ! -L "$SYSNAME_FILE" ]]; then
                    log_warn "系统类型文件不存在: $SYSNAME_FILE，尝试通过设备 SN 判断插件软件源"
                    if ! resolve_sysname_from_sn; then
                        record_failure "SCRIPT_SYSNAME_FALLBACK" "无法回退判断系统类型" \
                            "$SYSNAME_FILE 不存在，且 $PRIMARY_SN_FILE、$SECONDARY_SN_FILE 均未提供受支持的 SN 前缀" "否"
                        PHASE="FAILURE"
                        continue
                    fi
                    PHASE="SYSNAME_MAP"
                    continue
                fi
                if [[ ! -f "$SYSNAME_FILE" || -L "$SYSNAME_FILE" ]]; then
                    record_failure "SCRIPT_SYSNAME_FILE" "系统类型文件不安全" \
                        "系统类型文件不是普通文件或是符号链接: $SYSNAME_FILE" "否"
                    PHASE="FAILURE"
                    continue
                fi
                if ! SYSNAME="$(read_sysname 2> >(while IFS= read -r line; do log_warn "$line"; done))"; then
                    record_failure "SCRIPT_SYSNAME_VALUE" "系统类型值无效" \
                        "无法从 $SYSNAME_FILE 读取单一安全的 ASCII 系统类型" "否"
                    PHASE="FAILURE"
                    continue
                fi
                PHASE="SYSNAME_MAP"
                ;;

            SYSNAME_MAP)
                if ! map_sysname "$SYSNAME"; then
                    record_failure "SCRIPT_SYSNAME_UNSUPPORTED" "系统类型不受支持" \
                        "没有为系统类型 $SYSNAME 配置固定软件源和架构" "否"
                    PHASE="FAILURE"
                    continue
                fi
                log_info "检测到系统类型 ${SYSNAME}，软件包架构为 $EXPECTED_ARCH"
                PHASE="HOSTS_CLEANUP"
                ;;

            HOSTS_CLEANUP)
                if [[ "$PACKAGE_NAME" == "plugin-httpproxy" ]]; then
                    log_info "清理 ${HOSTS_FILE}，仅保留 127.0.0.1 localhost 映射"
                    if ! clean_httpproxy_hosts; then
                        record_failure "SCRIPT_HOSTS_CLEANUP" "hosts 文件清理失败" \
                            "修复 plugin-httpproxy 前无法将 $HOSTS_FILE 安全重写为本地主机映射" "否"
                        PHASE="FAILURE"
                        continue
                    fi
                    log_info "$HOSTS_FILE 清理完成"
                    if ! command -v pidof >/dev/null 2>&1; then
                        record_failure "SCRIPT_PIDOF_MISSING" "缺少 dnsmasq 检查命令" \
                            "清理 $HOSTS_FILE 后无法使用 pidof 定位 dnsmasq 进程" "否"
                        PHASE="FAILURE"
                        continue
                    fi
                    if ! kill_dnsmasq; then
                        record_failure "SCRIPT_DNSMASQ_KILL" "dnsmasq 停止失败" \
                            "清理 $HOSTS_FILE 后无法安全停止 dnsmasq 进程" "否"
                        PHASE="FAILURE"
                        continue
                    fi
                    log_info "检查 ${RESOLV_FILE} 是否含有 nameserver ${RESOLV_NAMESERVER}"
                    resolver_output=""
                    resolver_output="$(ensure_resolver_nameserver)"
                    resolver_status=$?
                    if [[ "$resolver_status" -ne 0 ]]; then
                        log_warn "无法确保 ${RESOLV_FILE} 含有 nameserver ${RESOLV_NAMESERVER}，继续修复流程"
                    else
                        case "$resolver_output" in
                            appended)
                                log_info "已向 ${RESOLV_FILE} 追加 nameserver ${RESOLV_NAMESERVER}"
                                ;;
                            present)
                                log_info "${RESOLV_FILE} 已含有 nameserver ${RESOLV_NAMESERVER}"
                                ;;
                            *)
                                log_warn "域名解析检查返回未知结果: $(sanitize_diagnostic "$resolver_output")"
                                ;;
                        esac
                    fi
                fi
                PHASE="WORKSPACE_CREATE"
                ;;

            WORKSPACE_CREATE)
                if ! TEMP_DIR="$(mktemp -d /tmp/upgrade-plugin.XXXXXX)"; then
                    TEMP_DIR=""
                    record_failure "SCRIPT_WORKSPACE_CREATE" "临时工作目录创建失败" \
                        "mktemp 无法在 /tmp 创建专用工作目录" "否"
                    PHASE="FAILURE"
                    continue
                fi
                case "$TEMP_DIR" in
                    /tmp/upgrade-plugin.[A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9]) ;;
                    *)
                        record_failure "SCRIPT_WORKSPACE_UNSAFE" "临时工作目录路径不安全" \
                            "mktemp 返回了不符合预期模式的路径: $TEMP_DIR" "否"
                        PHASE="CLEANUP"
                        continue
                        ;;
                esac
                if [[ ! -d "$TEMP_DIR" || -L "$TEMP_DIR" ]]; then
                    record_failure "SCRIPT_WORKSPACE_TYPE" "临时工作目录类型不安全" \
                        "mktemp 返回的路径不是非符号链接目录: $TEMP_DIR" "否"
                    PHASE="CLEANUP"
                    continue
                fi
                WORKSPACE_CREATED=1
                if ! chmod 700 "$TEMP_DIR"; then
                    record_failure "SCRIPT_WORKSPACE_PERMISSION" "临时工作目录不可安全使用" \
                        "临时目录无法设置为 0700: $TEMP_DIR" "否"
                    PHASE="CLEANUP"
                    continue
                fi
                METADATA_GZ="$TEMP_DIR/Packages.gz"
                PARSED_METADATA="$TEMP_DIR/package-fields"
                PHASE="METADATA_DOWNLOAD"
                ;;

            METADATA_DOWNLOAD)
                log_info "下载 $PACKAGE_NAME 软件包索引（单次超时 180 秒，最多重试 2 次）"
                download_file "$METADATA_URL" "$METADATA_GZ" "$MAX_METADATA_BYTES"
                download_status=$?
                if [[ "$download_status" -ne 0 ]]; then
                    if maybe_self_heal_httpproxy "$download_status" "软件包索引"; then
                        continue
                    fi
                    record_failure "SCRIPT_METADATA_DOWNLOAD" "软件包索引下载失败" \
                        "无法从固定 HTTPS 软件源下载 Packages.gz，状态为 $download_status" "否"
                    PHASE="CLEANUP"
                    continue
                fi
                if ! verify_regular_file_size_limit "$METADATA_GZ" "$MAX_METADATA_BYTES"; then
                    record_failure "SCRIPT_METADATA_COMPRESSED_SIZE" "软件包索引大小无效" \
                        "Packages.gz 为空、不是普通文件或超过 $MAX_METADATA_BYTES 字节" "否"
                    PHASE="CLEANUP"
                    continue
                fi
                PHASE="METADATA_PARSE"
                ;;

            METADATA_PARSE)
                parse_output="$TEMP_DIR/metadata-parse.stderr"
                if ! parse_packages "$METADATA_GZ" "$PARSED_METADATA" 2> "$parse_output"; then
                    parse_kind="PARSE"
                    if [[ -f "$parse_output" && ! -L "$parse_output" ]]; then
                        while IFS=: read -r parse_kind _; do
                            break
                        done < "$parse_output"
                        while IFS= read -r parse_output; do
                            log_warn "$parse_output"
                        done < "$TEMP_DIR/metadata-parse.stderr"
                    fi
                    case "$parse_kind" in
                        SIZE)
                            record_failure "SCRIPT_METADATA_EXPANDED_SIZE" "软件包索引展开大小无效" \
                                "Packages 内容超过 $MAX_METADATA_UNCOMPRESSED_BYTES 字节" "否"
                            ;;
                        NOT_FOUND)
                            record_failure "SCRIPT_METADATA_NOT_FOUND" "未找到指定插件" \
                                "索引中没有精确的 Package: $PACKAGE_NAME 段" "否"
                            ;;
                        ARCH)
                            record_failure "SCRIPT_METADATA_ARCH" "没有匹配架构的软件包" \
                                "$PACKAGE_NAME 没有架构为 $EXPECTED_ARCH 的有效候选" "否"
                            ;;
                        AMBIGUOUS)
                            record_failure "SCRIPT_METADATA_AMBIGUOUS" "最高版本元数据有歧义" \
                                "$PACKAGE_NAME 的相同最高版本具有不一致的元数据字段" "否"
                            ;;
                        RESULT)
                            record_failure "SCRIPT_METADATA_RESULT" "匹配候选元数据无效" \
                                "$PACKAGE_NAME 的匹配候选包含格式错误、不安全或不一致字段" "否"
                            ;;
                        *)
                            record_failure "SCRIPT_METADATA_PARSE" "软件包索引解析失败" \
                                "Packages.gz 无法安全解压或解析" "否"
                            ;;
                    esac
                    PHASE="CLEANUP"
                    continue
                fi
                if ! load_parsed_metadata "$PARSED_METADATA"; then
                    record_failure "SCRIPT_METADATA_OUTPUT" "元数据选择结果无效" \
                        "解析器未生成恰好五个完整的安全结果字段" "否"
                    PHASE="CLEANUP"
                    continue
                fi
                log_info "选择仓库最新版本 $PACKAGE_VERSION ($PACKAGE_ARCH)"
                PACKAGE_PATH="$TEMP_DIR/$PACKAGE_FILENAME"
                PHASE="PACKAGE_DOWNLOAD"
                ;;

            PACKAGE_DOWNLOAD)
                log_info "下载 ${PACKAGE_FILENAME}（单次超时 180 秒，最多重试 2 次）"
                download_file "$BINARY_ROOT/$PACKAGE_FILENAME" "$PACKAGE_PATH" "$PACKAGE_SIZE"
                download_status=$?
                if [[ "$download_status" -ne 0 ]]; then
                    if maybe_self_heal_httpproxy "$download_status" "$PACKAGE_FILENAME"; then
                        continue
                    fi
                    record_failure "SCRIPT_PACKAGE_DOWNLOAD" "插件软件包下载失败" \
                        "无法从固定 HTTPS 软件源下载 ${PACKAGE_FILENAME}，状态为 $download_status" "否"
                    PHASE="CLEANUP"
                    continue
                fi
                PHASE="PACKAGE_VERIFY"
                ;;

            PACKAGE_VERIFY)
                if ! verify_package "$PACKAGE_PATH" "$PACKAGE_SIZE" "$PACKAGE_MD5"; then
                    record_failure "SCRIPT_PACKAGE_VERIFY" "插件软件包完整性校验失败" \
                        "$PACKAGE_FILENAME 的实际大小或 MD5 与索引不完全一致" "否"
                    PHASE="CLEANUP"
                    continue
                fi
                log_info "IPK 精确大小和 MD5 校验通过"
                DATA_ARCHIVE="$TEMP_DIR/data.tar.gz"
                PHASE="IPK_EXTRACT"
                ;;

            IPK_EXTRACT)
                if ! extract_data_archive "$PACKAGE_PATH" "$DATA_ARCHIVE"; then
                    record_failure "SCRIPT_IPK_INVALID" "IPK 容器校验失败" \
                        "$PACKAGE_FILENAME 的 ar 成员或 data.tar.gz 不符合安全要求" "否"
                    PHASE="CLEANUP"
                    continue
                fi
                PHASE="PAYLOAD_VALIDATE"
                ;;

            PAYLOAD_VALIDATE)
                if ! validate_payload_archive "$DATA_ARCHIVE" "$TARGET_ROOT"; then
                    record_failure "SCRIPT_PAYLOAD_INVALID" "插件负载校验失败" \
                        "data.tar.gz 的路径、链接、权限、成员数量、展开大小或 start.sh 不安全" "否"
                    PHASE="CLEANUP"
                    continue
                fi
                log_info "IPK 与数据归档结构校验通过"
                PHASE="TARGET_VALIDATE"
                ;;

            TARGET_VALIDATE)
                validate_target
                target_status=$?
                case "$target_status" in
                    0)
                        PHASE="SERVICE_STOP"
                        ;;
                    2)
                        record_failure "SCRIPT_STOP_UNSAFE" "现有停止脚本不安全" \
                            "stop.sh 必须是非符号链接的可执行普通文件: $STOP_SCRIPT" "是"
                        PHASE="CLEANUP"
                        ;;
                    3)
                        record_failure "SCRIPT_TARGET_SERVICE_PATH" "现有服务目录不安全" \
                            "$SERVICE_PATH 必须是非符号链接目录" "是"
                        PHASE="CLEANUP"
                        ;;
                    *)
                        record_failure "SCRIPT_TARGET_UNSAFE" "安装目标路径不安全" \
                            "$TARGET_ROOT 或其父目录不存在、不是目录或是符号链接" "是"
                        PHASE="CLEANUP"
                        ;;
                esac
                ;;

            SERVICE_STOP)
                if [[ -e "$STOP_SCRIPT" || -L "$STOP_SCRIPT" ]]; then
                    if [[ ! -d "$SERVICE_PATH" || -L "$SERVICE_PATH" ]]; then
                        record_failure "SCRIPT_STOP_PATH_CHANGED" "现有服务目录在执行停止脚本前变得不安全" \
                            "$SERVICE_PATH 不再是非符号链接目录" "是"
                        PHASE="CLEANUP"
                        continue
                    fi
                    if [[ ! -f "$STOP_SCRIPT" || -L "$STOP_SCRIPT" || ! -x "$STOP_SCRIPT" ]]; then
                        record_failure "SCRIPT_STOP_CHANGED" "现有停止脚本在执行前变得不安全" \
                            "stop.sh 不再是非符号链接的可执行普通文件: $STOP_SCRIPT" "是"
                        PHASE="CLEANUP"
                        continue
                    fi
                    log_info "停止现有 $PACKAGE_NAME 服务"
                    FAILURE_REMEDIATION="是"
                    if ! "$STOP_SCRIPT" >&2; then
                        record_failure "SCRIPT_STOP_FAILED" "现有服务停止失败" \
                            "$STOP_SCRIPT 返回失败，未安装新负载" "是"
                        PHASE="CLEANUP"
                        continue
                    fi
                    log_info "现有 $PACKAGE_NAME 服务已停止"
                else
                    log_warn "未找到现有 stop.sh，按首次安装或恢复安装继续"
                fi
                PHASE="INSTALL"
                ;;

            INSTALL)
                if ! validate_target_root; then
                    record_failure "SCRIPT_TARGET_PRE_INSTALL" "安装目标在停止服务后变得不安全" \
                        "$TARGET_ROOT 或其父目录不再是非符号链接目录" "是"
                    PHASE="CLEANUP"
                    continue
                fi
                if [[ ! -e "$TARGET_ROOT" && ! -L "$TARGET_ROOT" ]]; then
                    FAILURE_REMEDIATION="是"
                    if ! mkdir "$TARGET_ROOT"; then
                        record_failure "SCRIPT_INSTALL_TARGET_CREATE" "创建安装目标失败" \
                            "无法创建安全安装目录 $TARGET_ROOT" "$FAILURE_REMEDIATION"
                        PHASE="CLEANUP"
                        continue
                    fi
                fi
                if [[ ! -d "$TARGET_ROOT" || -L "$TARGET_ROOT" ]]; then
                    record_failure "SCRIPT_TARGET_POST_CREATE" "安装目标在升级期间变得不安全" \
                        "$TARGET_ROOT 不再是非符号链接目录" "是"
                    PHASE="CLEANUP"
                    continue
                fi
                validate_payload_archive "$DATA_ARCHIVE" "$TARGET_ROOT"
                payload_validation_status=$?
                case "$payload_validation_status" in
                    0)
                        ;;
                    1)
                        record_failure "SCRIPT_TARGET_RACE" "安装目标在停止服务后变得不安全" \
                            "数据归档复验以状态 1 报告目标路径或归档内容不安全" "是"
                        PHASE="CLEANUP"
                        continue
                        ;;
                    143)
                        record_failure "SCRIPT_PAYLOAD_VALIDATION_TERMINATED" "停止服务后的负载校验被终止" \
                            "数据归档复验被 SIGTERM 终止，状态为 143，安全复验未完成" "是"
                        PHASE="CLEANUP"
                        continue
                        ;;
                    137)
                        record_failure "SCRIPT_PAYLOAD_VALIDATION_KILLED" "停止服务后的负载校验被强制结束" \
                            "数据归档复验被 SIGKILL 强制结束，状态为 137，安全复验未完成" "是"
                        PHASE="CLEANUP"
                        continue
                        ;;
                    *)
                        record_failure "SCRIPT_PAYLOAD_REVALIDATE_FAILED" "停止服务后的负载复验失败" \
                            "数据归档复验以非预期状态 $payload_validation_status 失败，安全复验未完成" "是"
                        PHASE="CLEANUP"
                        continue
                        ;;
                esac
                log_info "安装 $PACKAGE_NAME 内容到 $TARGET_ROOT"
                FAILURE_REMEDIATION="是"
                if ! tar -xzf "$DATA_ARCHIVE" -C "$TARGET_ROOT" >&2; then
                    record_failure "SCRIPT_INSTALL_EXTRACT" "插件负载安装失败" \
                        "tar 无法将已验证负载安装到 $TARGET_ROOT" "是"
                    PHASE="CLEANUP"
                    continue
                fi
                PHASE="SERVICE_START"
                ;;

            SERVICE_START)
                if ! validate_target_root || [[ ! -d "$SERVICE_PATH" || -L "$SERVICE_PATH" ||
                        ! -f "$START_SCRIPT" || -L "$START_SCRIPT" || ! -x "$START_SCRIPT" ]]; then
                    record_failure "SCRIPT_START_INVALID" "安装后启动脚本不安全" \
                        "未找到非符号链接的可执行普通文件: $START_SCRIPT" "是"
                    PHASE="CLEANUP"
                    continue
                fi
                log_info "启动 $PACKAGE_NAME 服务"
                if ! "$START_SCRIPT" >&2; then
                    record_failure "SCRIPT_START_FAILED" "插件服务启动失败" \
                        "$START_SCRIPT 返回失败，目标内容已经变更" "是"
                    PHASE="CLEANUP"
                    continue
                fi
                log_info "$PACKAGE_NAME 服务启动成功"
                PHASE="PLUGIN_INFO_UPDATE"
                ;;

            PLUGIN_INFO_UPDATE)
                plugin_info_output="$TEMP_DIR/plugin-info-update.stderr"
                if ! update_plugin_info "$PLUGIN_INFO_FILE" "$PACKAGE_NAME" \
                        "$PACKAGE_VERSION" "$PACKAGE_MD5" 2> "$plugin_info_output"; then
                    plugin_info_kind=""
                    plugin_info_detail=""
                    if [[ -f "$plugin_info_output" && ! -L "$plugin_info_output" ]]; then
                        IFS=: read -r plugin_info_kind plugin_info_detail < "$plugin_info_output" || true
                        if [[ "$plugin_info_kind" != "ABSENT" ]]; then
                            while IFS= read -r plugin_info_line || [[ -n "$plugin_info_line" ]]; do
                                log_warn "$(sanitize_diagnostic "$plugin_info_line")"
                            done < "$plugin_info_output"
                        fi
                    fi
                    case "$plugin_info_kind" in
                        ABSENT)
                            log_warn "跳过插件信息更新：${plugin_info_detail:-plugin info path absent}"
                            log_info "$PACKAGE_NAME $PACKAGE_VERSION 安装并启动成功（本节点无插件信息，未更新）"
                            ;;
                        DIRECTORY)
                            record_failure "SCRIPT_PLUGIN_INFO_DIRECTORY" "插件信息目录不安全" \
                                "无法安全使用 $PLUGIN_INFO_ROOT: ${plugin_info_detail:-directory validation failed}" "是"
                            ;;
                        FILE)
                            record_failure "SCRIPT_PLUGIN_INFO_FILE" "插件信息文件不安全" \
                                "无法安全更新 $PLUGIN_INFO_FILE: ${plugin_info_detail:-file validation failed}" "是"
                            ;;
                        CONTENT)
                            record_failure "SCRIPT_PLUGIN_INFO_CONTENT" "插件信息内容无效" \
                                "$PLUGIN_INFO_FILE 未通过内容校验: ${plugin_info_detail:-content validation failed}" "是"
                            ;;
                        WRITE)
                            record_failure "SCRIPT_PLUGIN_INFO_WRITE" "插件信息原子更新失败" \
                                "无法原子更新 $PLUGIN_INFO_FILE: ${plugin_info_detail:-atomic update failed}" "是"
                            ;;
                        *)
                            record_failure "SCRIPT_PLUGIN_INFO_WRITE" "插件信息原子更新失败" \
                                "插件信息更新器未返回可识别失败类型: ${plugin_info_detail:-no diagnostic output}" "是"
                            ;;
                    esac
                    PHASE="CLEANUP"
                    continue
                fi
                log_info "$PACKAGE_NAME $PACKAGE_VERSION 安装、启动并更新插件信息成功"
                PHASE="CLEANUP"
                ;;

            CLEANUP)
                if [[ "$CLEANUP_ATTEMPTED" -eq 0 ]]; then
                    CLEANUP_ATTEMPTED=1
                fi
                if [[ -n "$TEMP_DIR" ]] && ! safe_cleanup; then
                    if [[ -z "$FAILURE_CODE" ]]; then
                        record_failure "SCRIPT_CLEANUP_FAILED" "清理临时文件失败" \
                            "升级流程完成但无法安全清理临时工作目录" "是"
                        CLEANUP_CODE=""
                        CLEANUP_SUMMARY=""
                        CLEANUP_DETAIL=""
                    fi
                fi
                if [[ -n "$FAILURE_CODE" ]]; then
                    PHASE="FAILURE"
                else
                    PHASE="SUCCESS"
                fi
                ;;

            SUCCESS)
                if [[ "$NESTED_RUN" -eq 1 ]]; then
                    return 0
                fi
                trap '' HUP INT TERM
                FINALIZED=1
                printf 'success\n'
                return 0
                ;;

            FAILURE)
                if [[ -n "$TEMP_DIR" && "$CLEANUP_ATTEMPTED" -eq 0 ]]; then
                    PHASE="CLEANUP"
                    continue
                fi
                if [[ "$NESTED_RUN" -eq 1 ]]; then
                    return 1
                fi
                trap '' HUP INT TERM
                print_failure_report
                FINALIZED=1
                return 1
                ;;

            *)
                record_failure "SCRIPT_INTERNAL_STATE" "脚本进入未知阶段" \
                    "无法识别内部阶段: $PHASE" "$FAILURE_REMEDIATION"
                PHASE="CLEANUP"
                ;;
        esac
    done
}

close_private_fds() {
    local close_status=0

    exec 8<&- || close_status=1
    exec 9<&- || close_status=1
    return "$close_status"
}

record_private_reexec_failure() {
    local detail="$1"

    close_private_fds || true
    if [[ "$INTERRUPTED" -eq 1 ]]; then
        return 1
    fi
    record_failure "SCRIPT_PROCESS_REEXEC" "升级进程私有重执行失败" \
        "$detail" "否"
    PHASE="FAILURE"
    return 1
}

prepare_private_execution() {
    local plugin_name="$1"
    local exec_status
    local execfail_was_set=0

    if ! exec 9< "${BASH_SOURCE[0]}"; then
        record_private_reexec_failure "无法在文件描述符 9 上打开当前脚本源"
        return 1
    fi
    if ! exec 8<<< "$plugin_name"; then
        record_private_reexec_failure "无法在文件描述符 8 上准备已验证的插件名称"
        return 1
    fi
    if [[ ! -r /dev/fd/9 ]]; then
        record_private_reexec_failure "当前 Bash 无法通过 /dev/fd/9 读取已打开的脚本源"
        return 1
    fi
    if [[ -z "${BASH:-}" ]]; then
        record_private_reexec_failure "当前 Bash 未提供可用于私有重执行的解释器路径"
        return 1
    fi
    if shopt -q execfail; then
        execfail_was_set=1
    elif ! shopt -s execfail; then
        record_private_reexec_failure "无法启用 Bash execfail 以捕获重执行失败"
        return 1
    fi

    if [[ "$INTERRUPTED" -eq 1 ]]; then
        if [[ "$execfail_was_set" -eq 0 ]]; then
            shopt -u execfail || true
        fi
        close_private_fds || true
        return 1
    fi
    SCRIPT_PRIVATE_REEXEC=1 exec -a plugin-upgrade "$BASH" /dev/fd/9
    exec_status=$?
    unset SCRIPT_PRIVATE_REEXEC
    if [[ "$execfail_was_set" -eq 0 ]]; then
        shopt -u execfail || true
    fi
    if [[ "$INTERRUPTED" -eq 1 ]]; then
        close_private_fds || true
        return 1
    fi
    record_private_reexec_failure "Bash 私有重执行失败，状态为 $exec_status"
    return 1
}

run_private_entrypoint() {
    local LC_ALL=C
    local private_input=""
    local recovered_plugin=""

    if [[ "$#" -ne 0 ]]; then
        record_private_reexec_failure "私有重执行进程不得接收位置参数"
        run_phase_machine
        return $?
    fi
    if IFS= read -r -d '' -n "$((MAX_PLUGIN_NAME_BYTES + 2))" private_input <&8; then
        record_private_reexec_failure "文件描述符 8 包含 NUL 字节或超过单个安全插件行的长度"
        run_phase_machine
        return $?
    fi
    if [[ "$private_input" != *$'\n' ]]; then
        record_private_reexec_failure "文件描述符 8 未提供换行结尾的插件名称"
        run_phase_machine
        return $?
    fi
    recovered_plugin=${private_input%$'\n'}
    if [[ "$recovered_plugin" == *$'\n'* ]]; then
        record_private_reexec_failure "文件描述符 8 包含额外输入或第二行"
        run_phase_machine
        return $?
    fi
    if ! close_private_fds; then
        record_private_reexec_failure "无法在进入升级阶段前关闭私有文件描述符"
        run_phase_machine
        return $?
    fi
    if ! is_safe_plugin_name "$recovered_plugin"; then
        record_private_reexec_failure "文件描述符 8 提供的插件名称未通过重新验证"
        run_phase_machine
        return $?
    fi

    run_phase_machine "$recovered_plugin"
}

run_entrypoint() {
    local private_marker=""
    local private_marker_set=0
    local prepare_status

    if [[ "${SCRIPT_PRIVATE_REEXEC+x}" == "x" ]]; then
        private_marker_set=1
        private_marker="$SCRIPT_PRIVATE_REEXEC"
    fi
    unset SCRIPT_PRIVATE_REEXEC

    if [[ "$private_marker_set" -eq 1 ]]; then
        if [[ "$private_marker" == "1" ]]; then
            run_private_entrypoint "$@"
            return $?
        fi
        record_private_reexec_failure "SCRIPT_PRIVATE_REEXEC 标记值无效"
        run_phase_machine
        return $?
    fi

    if [[ "$#" -eq 1 ]]; then
        set -- "${1%"$PLUGIN_NAME_SUFFIX"}"
    fi

    if [[ "$#" -ne 1 ]] || ! is_safe_plugin_name "$1"; then
        run_phase_machine "$@"
        return $?
    fi

    prepare_private_execution "$1"
    prepare_status=$?
    if [[ "$prepare_status" -eq 0 ]]; then
        record_private_reexec_failure "私有重执行准备意外返回成功但未替换当前进程"
    fi
    run_phase_machine
}

main() {
    trap 'on_exit' EXIT
    trap 'on_signal HUP' HUP
    trap 'on_signal INT' INT
    trap 'on_signal TERM' TERM

    run_entrypoint "$@"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
