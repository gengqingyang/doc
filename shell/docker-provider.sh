#!/bin/sh

# Public status-code contract, version 1.
# Existing values must never be reused or change meaning; new failures get a
# new value from the reserved gaps or a new range.
#
#   0  success
#   1  generic_error (reserved for backward compatibility)
#   2  provider_conflict
#   3  provider_unknown
#  10  restore_dispatch_failed
# 20-26 dockerd plugin restore failures
# 30-43 system Docker restore failures
# 44-69 reserved for future restore failures
#  70  internal_error
# docker_provider() returns only 0, 2, or 3.
# docker_restore() returns only 0, 10, 20-26, 30-43, or 70 in API v1.
# Callers must treat every unknown nonzero value as a failure so future status
# additions remain backward compatible.
docker_api_version()
{
	printf '%s\n' 1
}

docker_status_name()
{
	case "${1:-}" in
		0) printf '%s\n' success ;;
		1) printf '%s\n' generic_error ;;
		2) printf '%s\n' provider_conflict ;;
		3) printf '%s\n' provider_unknown ;;
		10) printf '%s\n' restore_dispatch_failed ;;
		20) printf '%s\n' plugin_command_missing ;;
		21) printf '%s\n' plugin_blacklist_failed ;;
		22) printf '%s\n' plugin_install_failed ;;
		23) printf '%s\n' plugin_start_script_missing ;;
		24) printf '%s\n' plugin_restart_failed ;;
		25) printf '%s\n' plugin_system_service_stop_failed ;;
		26) printf '%s\n' plugin_cli_install_failed ;;
		30) printf '%s\n' system_precheck_failed ;;
		31) printf '%s\n' system_download_failed ;;
		32) printf '%s\n' system_package_invalid ;;
		33) printf '%s\n' system_plugin_conflict ;;
		34) printf '%s\n' system_stop_failed ;;
		35) printf '%s\n' system_uninstall_failed ;;
		36) printf '%s\n' system_binary_install_failed ;;
		37) printf '%s\n' system_config_failed ;;
		38) printf '%s\n' system_enable_failed ;;
		39) printf '%s\n' system_start_failed ;;
		40) printf '%s\n' system_verify_failed ;;
		41) printf '%s\n' system_cleanup_failed ;;
		42) printf '%s\n' system_plugin_blacklist_failed ;;
		43) printf '%s\n' system_plugin_stop_failed ;;
		70) printf '%s\n' internal_error ;;
		*) printf '%s\n' unknown_status; return 1 ;;
	esac
}

# Parse xycall blacklistshow with POSIX awk (also supported by BusyBox awk).
# Only a top-level blacklist array/null is accepted; malformed input fails.
docker_provider_parse_blacklist()
{
	LC_ALL=C awk '
		function fail() { exit 1 }
		function next_token(    c) {
			sub(/^[ \t\r\n]+/, "", input)
			c = substr(input, 1, 1)
			if (c == "\"") {
				if (!match(input, /^"([^"\\[:cntrl:]]|\\(["\\\/bfnrt]|u[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]))*"/)) fail()
			} else if (c ~ /[0-9-]/ && c != "") {
				if (!match(input, /^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?/)) fail()
			} else if (match(input, /^(null|true|false)/)) {
				# Literal length is supplied by match().
			} else {
				if (c != "" && c !~ /^[{}\[\],:]$/) fail()
				token = c
				input = substr(input, 2)
				return
			}
			token = substr(input, 1, RLENGTH)
			input = substr(input, RLENGTH + 1)
		}
		function blacklist() {
			if (seen++) fail()
			if (token == "null") { next_token(); return }
			if (token != "[") fail()
			next_token()
			if (token != "]") {
				while (1) {
					# xycall emits plain plugin identifiers. Fail on escaped
					# names rather than silently misinterpreting membership.
					if (substr(token, 1, 1) != "\"" || index(token, "\\")) fail()
					if (token == "\"plugin-dockerd\"") blocked = 1
					next_token()
					if (token != ",") break
					next_token()
				}
			}
			if (token != "]") fail()
			next_token()
		}
		function value(depth,    key, closing) {
			if (depth > 32) fail()
			if (token == "{" || token == "[") {
				closing = token == "{" ? "}" : "]"
				next_token()
				if (token != closing) {
					while (1) {
						key = ""
						if (closing == "}") {
							if (substr(token, 1, 1) != "\"") fail()
							key = token
							if (depth == 0 && index(key, "\\")) fail()
							next_token()
							if (token != ":") fail()
							next_token()
						}
						if (depth == 0 && key == "\"blacklist\"") blacklist()
						else value(depth + 1)
						if (token != ",") break
						next_token()
					}
				}
				if (token != closing) fail()
				next_token()
			} else {
				if (token == "" || token ~ /^[}\],:]$/) fail()
				next_token()
			}
		}
		{ input = input $0 "\n" }
		END {
			next_token()
			if (token != "{") fail()
			value(0)
			if (token != "" || !seen) fail()
			print blocked ? "blocked" : "unblocked"
		}
	'
}

# Print: system, plugin, conflict, or unknown.
# Return: 0 when identified, 2 on conflict, 3 when unknown.
# A running system dockerd conflicts with plugin dockerd/monitor processes or
# an unblocked dockerd plugin (except on xybk/xybm systems).
# Checking the blacklist requires xycall and awk.
# Optional arguments are a filesystem root and a proc root (useful for tests).
docker_provider()
(
	dp_root=${1:-}
	[ "${dp_root}" = / ] && dp_root=
	dp_root=${dp_root%/}
	dp_proc=${2:-${dp_root}/proc}

	dp_plugin=
	dp_monitor=
	dp_system=
	dp_unknown=
	for dp_dir in "${dp_proc}"/[0-9]*
	do
		[ -d "${dp_dir}" ] || continue
		dp_comm=
		{ IFS= read -r dp_comm < "${dp_dir}/comm"; } 2>/dev/null || :
		dp_exe=$(readlink "${dp_dir}/exe" 2>/dev/null || :)
		case "${dp_comm}:${dp_exe}" in
			dockerd_monitor:*|*:*/dockerd_monitor|*:*/dockerd_monitor\ \(deleted\))
				dp_monitor=1
				continue
				;;
		esac
		dp_cmd=$({ tr '\000' ' ' < "${dp_dir}/cmdline"; } 2>/dev/null || :)
		# An explicitly invoked shell may keep its own comm/exe. Inspect its
		# script argument, not arbitrary arguments of grep or other processes.
		case "${dp_exe}" in
			*/sh|*/ash|*/dash|*/bash|*/busybox)
				set -f
				set -- ${dp_cmd}
				[ "$#" -eq 0 ] || shift
				case "${dp_exe}:${1:-}" in
					*/busybox:sh|*/busybox:ash) shift ;;
				esac
				while [ "$#" -gt 0 ]; do
					case "$1" in
						-c|*-c*) break ;;
						--) shift; break ;;
						-*) shift ;;
						*) break ;;
					esac
				done
				set +f
				case "${1:-}" in
					*/miner.plugin-dockerd.ipk/dockerd_monitor|*/plugin-dockerd*.ipk/dockerd_monitor)
						dp_monitor=1
						continue
						;;
				esac
				;;
		esac
		case "${dp_comm}:${dp_exe}" in
			dockerd:*|*:*/dockerd|*:*/dockerd\ \(deleted\)) ;;
			*) continue ;;
		esac

		case "${dp_exe}" in
			*/miner.plugin-dockerd.ipk/*|*/plugin-dockerd*.ipk/*)
				dp_plugin=1
				;;
			*/usr/bin/dockerd|*/usr/bin/dockerd\ \(deleted\)|\
			*/usr/sbin/dockerd|*/usr/sbin/dockerd\ \(deleted\))
				dp_system=1
				;;
			*)
				case "${dp_cmd}" in
					*/miner.plugin-dockerd.ipk/bin/dockerd*|*/plugin-dockerd*.ipk/bin/dockerd*) dp_plugin=1 ;;
					/usr/bin/dockerd*|/usr/sbin/dockerd*) dp_system=1 ;;
					*)
						if [ -r "${dp_dir}/cgroup" ] &&
							grep -Fq 'docker.service' "${dp_dir}/cgroup" 2>/dev/null
						then
							dp_system=1
						else
							dp_unknown=1
						fi
						;;
				esac
				;;
		esac
	done

	if [ -n "${dp_system}" ] && { [ -n "${dp_plugin}" ] || [ -n "${dp_monitor}" ]; }; then
		printf '%s\n' conflict
		return 2
	elif [ -n "${dp_unknown}" ]; then
		printf '%s\n' unknown
		return 3
	elif [ -n "${dp_plugin}" ]; then
		printf '%s\n' plugin
		return 0
	elif [ -n "${dp_system}" ]; then
		if dp_blacklist=$(xycall blacklistshow 2>/dev/null) &&
			dp_blocked=$(printf '%s\n' "${dp_blacklist}" | docker_provider_parse_blacklist 2>/dev/null)
		then
			if [ "${dp_blocked}" = blocked ]; then
				printf '%s\n' system
				return 0
			fi
			dp_sysname=$(cat "${dp_root}/etc/xyapp/.sysname" 2>/dev/null || :)
			case "${dp_sysname}" in
				xybk|xybm)
					printf '%s\n' system
					return 0
					;;
			esac
			printf '%s\n' conflict
			return 2
		fi
		printf '%s\n' unknown
		return 3
	elif [ -n "${dp_monitor}" ]; then
		printf '%s\n' plugin
		return 0
	fi

	for dp_file in \
		"${dp_root}/etc/xyapp/.docker_provider" \
		"${dp_root}/.docker_provider"
	do
		[ -f "${dp_file}" ] && [ ! -L "${dp_file}" ] || continue
		dp_value=$(tr '[:upper:]' '[:lower:]' < "${dp_file}" 2>/dev/null |
			tr -d '[:space:]')
		case "${dp_value}" in
			system|plugin) printf '%s\n' "${dp_value}"; return 0 ;;
		esac
	done

	for dp_file in "${dp_root}"/xyapp/system/*dockerd*.ipk/bin/dockerd
	do
		[ -f "${dp_file}" ] && printf '%s\n' plugin && return 0
	done
	for dp_file in "${dp_root}/usr/bin/dockerd" "${dp_root}/usr/sbin/dockerd"
	do
		[ -f "${dp_file}" ] && printf '%s\n' system && return 0
	done

	for dp_file in "${dp_root}/etc/xyapp/.systype" "${dp_root}/.systype"
	do
		[ -f "${dp_file}" ] && [ ! -L "${dp_file}" ] || continue
		dp_value=$(tr '[:upper:]' '[:lower:]' < "${dp_file}" 2>/dev/null |
			tr -d '[:space:]')
		[ -n "${dp_value}" ] || continue
		case "${dp_value}" in
			fastinstall|xybk) printf '%s\n' system ;;
			*) printf '%s\n' plugin ;;
		esac
		return 0
	done

	printf '%s\n' unknown
	return 3
)

docker_restore_plugin_system_dockerd_running()
{
	for drp_process_dir in /proc/[0-9]*
	do
		[ -d "${drp_process_dir}" ] || continue
		drp_comm=
		{ IFS= read -r drp_comm < "${drp_process_dir}/comm"; } 2>/dev/null || :
		drp_executable=$(readlink "${drp_process_dir}/exe" 2>/dev/null || :)
		case "${drp_comm}:${drp_executable}" in
			dockerd:/usr/bin/dockerd|dockerd:/usr/bin/dockerd\ \(deleted\)|\
			dockerd:/usr/sbin/dockerd|dockerd:/usr/sbin/dockerd\ \(deleted\)|\
			*:/usr/bin/dockerd|*:/usr/bin/dockerd\ \(deleted\)|\
			*:/usr/sbin/dockerd|*:/usr/sbin/dockerd\ \(deleted\))
				return 0
				;;
		esac
	done
	return 1
}

docker_restore_plugin_stop_system_services()
{
	if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
		docker_restore_log_info '正在停止系统 Docker 服务'
		for drp_unit in docker.service containerd.service
		do
			if systemctl is-active --quiet "${drp_unit}" 2>/dev/null; then
				systemctl stop "${drp_unit}" >&2 || {
					docker_restore_log_error SCRIPT_PLUGIN_SYSTEM_SERVICE_STOP \
						"无法停止系统服务 ${drp_unit}"
					return 1
				}
			fi
		done
		docker_restore_log_info '正在禁用系统 Docker 开机启动'
		for drp_unit in docker.service containerd.service
		do
			if systemctl is-enabled --quiet "${drp_unit}" 2>/dev/null; then
				systemctl disable --no-reload "${drp_unit}" >&2 || {
					docker_restore_log_error SCRIPT_PLUGIN_SYSTEM_SERVICE_DISABLE \
						"无法禁用系统服务 ${drp_unit}"
					return 1
				}
			fi
		done
		systemctl reset-failed docker.service containerd.service >/dev/null 2>&1 || :
	elif command -v service >/dev/null 2>&1; then
		for drp_service in docker containerd
		do
			service "${drp_service}" status >/dev/null 2>&1 || continue
			service "${drp_service}" stop >&2 || {
				docker_restore_log_error SCRIPT_PLUGIN_SYSTEM_SERVICE_STOP \
					"无法停止系统服务 ${drp_service}"
				return 1
			}
		done
	else
		docker_restore_log_error SCRIPT_PLUGIN_SYSTEM_SERVICE_MANAGER \
			'未找到可用的系统服务管理命令'
		return 1
	fi

	if docker_restore_plugin_system_dockerd_running; then
		docker_restore_log_error SCRIPT_PLUGIN_SYSTEM_DOCKER_RUNNING \
			'系统 dockerd 进程仍在运行，拒绝启动 dockerd 插件'
		return 1
	fi
	return 0
}

docker_restore_plugin_running()
{
	for drp_process_dir in /proc/[0-9]*
	do
		[ -d "${drp_process_dir}" ] || continue
		drp_comm=
		{ IFS= read -r drp_comm < "${drp_process_dir}/comm"; } 2>/dev/null || :
		[ "${drp_comm}" = dockerd ] || continue
		drp_executable=$(readlink "${drp_process_dir}/exe" 2>/dev/null || :)
		case "${drp_executable}" in
			*/miner.plugin-dockerd.ipk/bin/dockerd|\
			*/miner.plugin-dockerd.ipk/bin/dockerd\ \(deleted\)|\
			*/plugin-dockerd*.ipk/bin/dockerd|\
			*/plugin-dockerd*.ipk/bin/dockerd\ \(deleted\))
				return 0
				;;
		esac
	done
	return 1
}

docker_restore_plugin_wait_running()
{
	drp_attempt=0
	while [ "${drp_attempt}" -lt 30 ]
	do
		docker_restore_plugin_running && return 0
		sleep 1
		drp_attempt=$((drp_attempt + 1))
	done
	return 1
}

# Install the plugin CLI without truncating a binary that may be in use.
# Arguments: filesystem root, optional plugin directory.
# Return 26 on failure; leave the existing CLI intact until replacement.
docker_restore_plugin_install_cli()
(
	drpc_root=${1:-}
	[ "${drpc_root}" = / ] && drpc_root=
	drpc_root=${drpc_root%/}
	drpc_dir=${2:-}
	if [ -z "${drpc_dir}" ]; then
		for drpc_candidate in "${drpc_root}"/xyapp/system/*dockerd*.ipk
		do
			[ -d "${drpc_candidate}" ] || continue
			drpc_dir=${drpc_candidate}
			break
		done
	fi
	if [ -z "${drpc_dir}" ] || [ ! -f "${drpc_dir}/bin/docker" ] ||
		[ ! -x "${drpc_dir}/bin/docker" ]; then
		printf 'dockerd plugin CLI missing or not executable: %s\n' \
			"${drpc_dir:-<plugin not found>}/bin/docker" >&2
		return 26
	fi
	drpc_target=${drpc_root}/usr/bin/docker
	if [ ! -d "${drpc_root}/usr/bin" ] || [ -d "${drpc_target}" ]; then
		printf 'invalid Docker CLI target: %s\n' "${drpc_target}" >&2
		return 26
	fi
	drpc_stage=$(mktemp -d "${drpc_root}/usr/bin/.plugin-docker-cli.XXXXXX") || return 26
	trap 'rm -f "${drpc_stage}/docker"; rmdir "${drpc_stage}"' 0
	trap 'exit 26' HUP INT TERM
	if ! cp "${drpc_dir}/bin/docker" "${drpc_stage}/docker" ||
		! chmod 0755 "${drpc_stage}/docker" ||
		! cmp -s "${drpc_dir}/bin/docker" "${drpc_stage}/docker" ||
		! mv -f "${drpc_stage}/docker" "${drpc_target}"; then
		printf 'failed to install plugin Docker CLI: %s\n' "${drpc_target}" >&2
		return 26
	fi
	docker_restore_log_info "已将 dockerd 插件 Docker CLI 覆盖至 ${drpc_target}"
	return 0
)

# Restore the dockerd plugin and synchronize /usr/bin/docker with its CLI.
# Optional argument is a filesystem root (useful for tests).
docker_restore_plugin()
(
	drp_root=${1:-}
	[ "${drp_root}" = / ] && drp_root=
	drp_root=${drp_root%/}

	if ! docker_restore_plugin_stop_system_services; then
		return 25
	fi
	if docker_restore_plugin_running; then
		docker_restore_log_info 'dockerd 插件已在运行，无需安装或重启'
		docker_restore_plugin_install_cli "${drp_root}"
		return $?
	fi
	if ! command -v xycall >/dev/null 2>&1; then
		printf '%s\n' 'xycall command not found' >&2
		return 20
	fi
	if ! xycall blacklistdel plugin-dockerd; then
		printf '%s\n' 'failed to remove plugin-dockerd from blacklist' >&2
		return 21
	fi

	drp_dir=
	for drp_candidate in "${drp_root}"/xyapp/system/*dockerd*.ipk
	do
		[ -d "${drp_candidate}" ] || continue
		drp_dir=${drp_candidate}
		break
	done

	if [ -z "${drp_dir}" ]; then
		if ! xycall -f install plugin-dockerd; then
			return 22
		fi
		# Installation creates the plugin directory; discover it again.
		docker_restore_plugin_install_cli "${drp_root}"
		return $?
	fi

	if [ ! -f "${drp_dir}/start.sh" ]; then
		printf 'dockerd plugin start script not found: %s\n' \
			"${drp_dir}/start.sh" >&2
		return 23
	fi

	# xycall may return 137 even when the plugin has restarted successfully.
	xycall restart plugin-dockerd || :
	docker_restore_plugin_install_cli "${drp_root}" "${drp_dir}"
	return $?
)

docker_restore_log_info()
{
	printf '[信息] %s\n' "$*" >&2
}

docker_restore_log_warn()
{
	printf '[警告] %s\n' "$*" >&2
}

docker_restore_log_error()
{
	case "$1" in
		SCRIPT_ROOT_REQUIRED|SCRIPT_COMMAND_MISSING|SCRIPT_DOWNLOADER_UNAVAILABLE|\
		SCRIPT_WORKSPACE_*) drs_public_status=30 ;;
		SCRIPT_PACKAGE_DOWNLOAD|SCRIPT_PACKAGE_FILE|SCRIPT_PACKAGE_SIZE)
			drs_public_status=31
			;;
		SCRIPT_ARCHIVE_*|SCRIPT_ARCH_UNSUPPORTED|SCRIPT_PACKAGE_EXTRACT|\
		SCRIPT_EXTRACT_LAYOUT|SCRIPT_BINARY_TYPE|SCRIPT_BINARY_ARCH)
			drs_public_status=32
			;;
		SCRIPT_PLUGIN_SYSTEM_*) drs_public_status=25 ;;
		SCRIPT_PLUGIN_DOCKER_*) drs_public_status=33 ;;
		SCRIPT_SERVICE_STOP|SCRIPT_PROCESS_CLEANUP|SCRIPT_RUNTIME_*)
			drs_public_status=34
			;;
		SCRIPT_PACKAGE_UNINSTALL) drs_public_status=35 ;;
		SCRIPT_TARGET_DIRECTORY|SCRIPT_INSTALL_STAGE|SCRIPT_INSTALL_STAGE_COPY|\
		SCRIPT_BINARY_INSTALL|SCRIPT_INSTALL_VERIFY)
			drs_public_status=36
			;;
		SCRIPT_DOCKER_CONFIG_INSTALL|SCRIPT_SYSTEMD_DIRECTORY|\
		SCRIPT_CONTAINERD_CONFIG_VERIFY)
			drs_public_status=37
			;;
		SCRIPT_SERVICE_ENABLE|SCRIPT_SYSTEMD_RELOAD) drs_public_status=38 ;;
		SCRIPT_CONTAINERD_START|SCRIPT_SERVICE_START|SCRIPT_LOG_DIRECTORY|\
		SCRIPT_LOG_FILE)
			drs_public_status=39
			;;
		SCRIPT_DOCKER_VERIFY) drs_public_status=40 ;;
		SCRIPT_SYSTEM_PLUGIN_BLACKLIST) drs_public_status=42 ;;
		SCRIPT_SYSTEM_PLUGIN_STOP) drs_public_status=43 ;;
		*)
			[ "${drs_public_status:-0}" -ne 0 ] || drs_public_status=70
			;;
	esac
	printf '[错误] %s: %s\n' "$1" "$2" >&2
	return 1
}

docker_restore_system_scan_plugin_processes()
{
	drs_plugin_control_pids=
	for drs_process_dir in /proc/[0-9]*
	do
		[ -d "${drs_process_dir}" ] || continue
		drs_pid=${drs_process_dir##*/}
		drs_executable=$(readlink "${drs_process_dir}/exe" 2>/dev/null || :)
		drs_cmdline=$({ tr '\000' ' ' < "${drs_process_dir}/cmdline"; } 2>/dev/null || :)
		case "${drs_executable}:${drs_cmdline}" in
			*/miner.plugin-dockerd.ipk/*:*|*/plugin-dockerd*.ipk/*:*|\
			*:*/miner.plugin-dockerd.ipk/dockerd_monitor*|\
			*:*/plugin-dockerd*.ipk/dockerd_monitor*)
				case " ${drs_plugin_control_pids} " in
					*" ${drs_pid} "*) ;;
					*)
						drs_plugin_control_pids="${drs_plugin_control_pids}${drs_plugin_control_pids:+ }${drs_pid}"
						;;
				esac
				;;
		esac
	done
}

docker_restore_system_plugin_pid_is_current()
{
	case "${1:-}" in
		''|*[!0-9]*) return 1 ;;
	esac
	[ -d "/proc/$1" ] || return 1
	drs_executable=$(readlink "/proc/$1/exe" 2>/dev/null || :)
	drs_cmdline=$({ tr '\000' ' ' < "/proc/$1/cmdline"; } 2>/dev/null || :)
	case "${drs_executable}:${drs_cmdline}" in
		*/miner.plugin-dockerd.ipk/*:*|*/plugin-dockerd*.ipk/*:*|\
		*:*/miner.plugin-dockerd.ipk/dockerd_monitor*|\
		*:*/plugin-dockerd*.ipk/dockerd_monitor*) return 0 ;;
	esac
	return 1
}

docker_restore_system_stop_plugin()
{
	if ! command -v xycall >/dev/null 2>&1; then
		docker_restore_log_error SCRIPT_SYSTEM_PLUGIN_BLACKLIST \
			'找不到 xycall，无法拉黑 dockerd 插件'
		return 1
	fi
	if ! xycall blacklistadd plugin-dockerd; then
		docker_restore_log_error SCRIPT_SYSTEM_PLUGIN_BLACKLIST \
			'dockerd 插件加入黑名单失败'
		return 1
	fi

	drs_plugin_stop_status=0
	xycall stop plugin-dockerd || drs_plugin_stop_status=$?
	docker_restore_system_scan_plugin_processes
	if [ -z "${drs_plugin_control_pids}" ]; then
		if [ "${drs_plugin_stop_status}" -ne 0 ]; then
			docker_restore_log_warn \
				"xycall stop 返回 ${drs_plugin_stop_status}，但 dockerd 插件已停止"
		fi
		return 0
	fi

	docker_restore_log_warn \
		"dockerd 插件仍有残余进程，正在停止，PID: ${drs_plugin_control_pids}"
	for drs_pid in ${drs_plugin_control_pids}
	do
		docker_restore_system_plugin_pid_is_current "${drs_pid}" &&
			kill -TERM "${drs_pid}" 2>/dev/null || :
	done
	drs_attempt=0
	while [ "${drs_attempt}" -lt 10 ]
	do
		sleep 1
		docker_restore_system_scan_plugin_processes
		[ -n "${drs_plugin_control_pids}" ] || return 0
		drs_attempt=$((drs_attempt + 1))
	done

	docker_restore_log_warn \
		"插件进程未按时退出，正在强制停止，PID: ${drs_plugin_control_pids}"
	for drs_pid in ${drs_plugin_control_pids}
	do
		docker_restore_system_plugin_pid_is_current "${drs_pid}" &&
			kill -KILL "${drs_pid}" 2>/dev/null || :
	done
	sleep 1
	docker_restore_system_scan_plugin_processes
	if [ -n "${drs_plugin_control_pids}" ]; then
		docker_restore_log_error SCRIPT_SYSTEM_PLUGIN_STOP \
			"dockerd 插件进程无法停止，PID: ${drs_plugin_control_pids}"
		return 1
	fi
	return 0
}

docker_restore_system_cleanup()
{
	drs_cleanup_failed=0
	if [ -n "${drs_stage_dir:-}" ]; then
		case "${drs_stage_dir}" in
			/usr/bin/.docker-restore.[0-9]*)
				if [ -L "${drs_stage_dir}" ]; then
					drs_cleanup_failed=1
				elif [ -e "${drs_stage_dir}" ] &&
					! rm -rf -- "${drs_stage_dir}" 2>/dev/null; then
					drs_cleanup_failed=1
				fi
				;;
		esac
	fi
	if [ -n "${drs_temp_dir:-}" ]; then
		case "${drs_temp_dir}" in
			/var/tmp/docker-restore.*)
				if [ -L "${drs_temp_dir}" ]; then
					drs_cleanup_failed=1
				elif [ -e "${drs_temp_dir}" ] &&
					! rm -rf -- "${drs_temp_dir}" 2>/dev/null; then
					drs_cleanup_failed=1
				fi
				;;
		esac
	fi
	[ "${drs_cleanup_failed}" -eq 0 ] ||
		docker_restore_log_warn 'Docker 修复临时文件清理失败'
	return "${drs_cleanup_failed}"
}

docker_restore_system_scan_processes()
{
	drs_system_pids=
	drs_system_dockerd_pids=
	drs_plugin_pids=
	for drs_process_dir in /proc/[0-9]*
	do
		[ -d "${drs_process_dir}" ] || continue
		drs_comm=
		{ IFS= read -r drs_comm < "${drs_process_dir}/comm"; } 2>/dev/null || :
		drs_executable=$(readlink "${drs_process_dir}/exe" 2>/dev/null || :)
		case "${drs_comm}" in
			dockerd|containerd|containerd-shim*|docker-proxy) ;;
			*)
				case "${drs_executable}" in
					*/dockerd|*/dockerd\ \(deleted\)|*/containerd|\
					*/containerd\ \(deleted\)|*/containerd-shim*|*/docker-proxy|\
					*/docker-proxy\ \(deleted\)) ;;
					*) continue ;;
				esac
				;;
		esac

		drs_pid=${drs_process_dir##*/}
		case "${drs_executable}" in
			/xyapp/*|/app/*|*/miner.plugin-dockerd.ipk/*|*/plugin-dockerd*.ipk/*)
				drs_plugin_pids="${drs_plugin_pids}${drs_plugin_pids:+ }${drs_pid}"
				;;
			*)
				drs_system_pids="${drs_system_pids}${drs_system_pids:+ }${drs_pid}"
				case "${drs_comm}:${drs_executable}" in
					dockerd:*|*:*/dockerd|*:*/dockerd\ \(deleted\))
						drs_system_dockerd_pids="${drs_system_dockerd_pids}${drs_system_dockerd_pids:+ }${drs_pid}"
						;;
				esac
				;;
		esac
	done
}

docker_restore_system_pid_is_current()
{
	case "${1:-}" in
		''|*[!0-9]*) return 1 ;;
	esac
	[ -d "/proc/$1" ] || return 1
	drs_current_comm=
	{ IFS= read -r drs_current_comm < "/proc/$1/comm"; } 2>/dev/null || return 1
	case "${drs_current_comm}" in
		dockerd|containerd|containerd-shim*|docker-proxy) ;;
		*) return 1 ;;
	esac
	drs_current_executable=$(readlink "/proc/$1/exe" 2>/dev/null || :)
	case "${drs_current_executable}" in
		/xyapp/*|/app/*|*/miner.plugin-dockerd.ipk/*|*/plugin-dockerd*.ipk/*)
			return 1
			;;
	esac
	return 0
}

docker_restore_system_stop_processes()
{
	docker_restore_system_scan_processes
	if [ -n "${drs_plugin_pids}" ]; then
		docker_restore_log_error SCRIPT_PLUGIN_DOCKER_RUNNING \
			"检测到 dockerd 插件进程，拒绝按系统 Docker 修复，PID: ${drs_plugin_pids}"
		return 1
	fi
	[ -n "${drs_system_pids}" ] || return 0

	docker_restore_log_warn "正在终止系统 Docker 残余进程，PID: ${drs_system_pids}"
	for drs_pid in ${drs_system_pids}
	do
		docker_restore_system_pid_is_current "${drs_pid}" &&
			kill -TERM "${drs_pid}" 2>/dev/null || :
	done

	drs_attempt=0
	while [ "${drs_attempt}" -lt 10 ]
	do
		sleep 1
		docker_restore_system_scan_processes
		if [ -n "${drs_plugin_pids}" ]; then
			docker_restore_log_error SCRIPT_PLUGIN_DOCKER_STARTED \
				"清理期间检测到 dockerd 插件进程，PID: ${drs_plugin_pids}"
			return 1
		fi
		[ -n "${drs_system_pids}" ] || return 0
		drs_attempt=$((drs_attempt + 1))
	done

	docker_restore_log_warn "系统 Docker 进程未按时退出，正在强制终止，PID: ${drs_system_pids}"
	for drs_pid in ${drs_system_pids}
	do
		docker_restore_system_pid_is_current "${drs_pid}" &&
			kill -KILL "${drs_pid}" 2>/dev/null || :
	done
	sleep 1
	docker_restore_system_scan_processes
	if [ -n "${drs_system_pids}${drs_plugin_pids}" ]; then
		docker_restore_log_error SCRIPT_PROCESS_CLEANUP \
			"Docker 相关进程清理失败"
		return 1
	fi
	return 0
}

docker_restore_system_uninstall_debian()
{
	command -v dpkg-query >/dev/null 2>&1 || return 2
	command -v apt-get >/dev/null 2>&1 || return 2
	set --
	for drs_package in \
		docker-ce docker-ce-cli docker-ce-rootless-extras docker-buildx-plugin \
		docker-compose-plugin docker.io docker-doc docker-compose \
		containerd.io containerd runc
	do
		drs_package_status=$(dpkg-query -W -f='${Status}' "${drs_package}" 2>/dev/null || :)
		[ "${drs_package_status}" = 'install ok installed' ] &&
			set -- "$@" "${drs_package}"
	done
	[ "$#" -gt 0 ] || return 3
	docker_restore_log_info "正在卸载系统 Docker 软件包: $*"
	DEBIAN_FRONTEND=noninteractive apt-get remove -y "$@" >&2 || return 1
	return 0
}

docker_restore_system_uninstall_rpm()
{
	command -v rpm >/dev/null 2>&1 || return 2
	if command -v dnf >/dev/null 2>&1; then
		drs_package_manager=dnf
	elif command -v yum >/dev/null 2>&1; then
		drs_package_manager=yum
	elif command -v zypper >/dev/null 2>&1; then
		drs_package_manager=zypper
	else
		return 2
	fi

	set --
	for drs_package in \
		docker-ce docker-ce-cli docker-ce-rootless-extras docker-buildx-plugin \
		docker-compose-plugin docker docker-client docker-common docker-engine \
		containerd.io containerd runc
	do
		rpm -q "${drs_package}" >/dev/null 2>&1 && set -- "$@" "${drs_package}"
	done
	[ "$#" -gt 0 ] || return 3
	docker_restore_log_info "正在卸载系统 Docker 软件包: $*"
	if [ "${drs_package_manager}" = zypper ]; then
		zypper --non-interactive remove "$@" >&2 || return 1
	else
		"${drs_package_manager}" -y remove "$@" >&2 || return 1
	fi
	return 0
}

docker_restore_system_uninstall_opkg()
{
	command -v opkg >/dev/null 2>&1 || return 2
	set --
	for drs_package in docker dockerd docker-compose containerd runc
	do
		drs_package_status=$(opkg status "${drs_package}" 2>/dev/null || :)
		case "${drs_package_status}" in
			*'Status: install ok installed'*) set -- "$@" "${drs_package}" ;;
		esac
	done
	[ "$#" -gt 0 ] || return 3
	docker_restore_log_info "正在卸载系统 Docker 软件包: $*"
	opkg remove "$@" >&2 || return 1
	return 0
}

docker_restore_system_uninstall_packages()
{
	drs_manager_found=0
	drs_packages_removed=0

	docker_restore_system_uninstall_debian
	drs_uninstall_status=$?
	case "${drs_uninstall_status}" in
		0) drs_manager_found=1; drs_packages_removed=1 ;;
		1) return 1 ;;
		3) drs_manager_found=1 ;;
	esac

	if [ "${drs_packages_removed}" -eq 0 ]; then
		docker_restore_system_uninstall_rpm
		drs_uninstall_status=$?
		case "${drs_uninstall_status}" in
			0) drs_manager_found=1; drs_packages_removed=1 ;;
			1) return 1 ;;
			3) drs_manager_found=1 ;;
		esac
	fi

	if [ "${drs_packages_removed}" -eq 0 ]; then
		docker_restore_system_uninstall_opkg
		drs_uninstall_status=$?
		case "${drs_uninstall_status}" in
			0) drs_manager_found=1; drs_packages_removed=1 ;;
			1) return 1 ;;
			3) drs_manager_found=1 ;;
		esac
	fi

	if [ "${drs_packages_removed}" -eq 0 ]; then
		if [ "${drs_manager_found}" -eq 1 ]; then
			docker_restore_log_warn '未检测到已安装的系统 Docker 软件包，将直接替换旧二进制'
		else
			docker_restore_log_warn '未检测到支持的软件包管理器，将直接替换旧二进制'
		fi
	fi
	return 0
}

docker_restore_system_prepare_directory()
{
	drs_directory=$1
	drs_directory_mode=${2:-0755}
	if [ -L "${drs_directory}" ]; then
		rm -f -- "${drs_directory}" || return 1
	elif [ -e "${drs_directory}" ] && [ ! -d "${drs_directory}" ]; then
		return 1
	fi
	install -d -o root -g root -m "${drs_directory_mode}" "${drs_directory}"
}

docker_restore_system_replace_file()
{
	drs_source_file=$1
	drs_destination_file=$2
	if [ -e "${drs_destination_file}" ] &&
		[ ! -f "${drs_destination_file}" ] && [ ! -L "${drs_destination_file}" ]; then
		return 1
	fi
	if [ -L "${drs_destination_file}" ]; then
		rm -f -- "${drs_destination_file}" || return 1
	fi
	install -o root -g root -m 0644 "${drs_source_file}" "${drs_destination_file}"
}

docker_restore_system_server_version()
{
	[ -f /usr/bin/docker ] && [ ! -L /usr/bin/docker ] &&
		[ -x /usr/bin/docker ] || return 1
	if command -v timeout >/dev/null 2>&1; then
		DOCKER_HOST=unix:///var/run/docker.sock timeout 10 \
			/usr/bin/docker version --format '{{.Server.Version}}' 2>/dev/null
	else
		DOCKER_HOST=unix:///var/run/docker.sock /usr/bin/docker version \
			--format '{{.Server.Version}}' 2>/dev/null
	fi
}

# Download, install, start, and verify system Docker 26.1.4 without an
# external repair script. /var/lib/docker is intentionally preserved.
docker_restore_system()
(
	drs_target_version='26.1.4'
	drs_package_name="docker-${drs_target_version}.tgz"
	drs_package_url="http://302-galaxy-rpm.xinqiucc.com/migrate/docker/${drs_package_name}"
	drs_binaries='containerd containerd-shim-runc-v2 ctr docker dockerd docker-init docker-proxy runc'
	drs_max_package_bytes=268435456
	drs_temp_dir=
	drs_stage_dir=
	drs_public_status=30

	trap 'drs_exit=$?; trap - 0 HUP INT TERM; if ! docker_restore_system_cleanup; then [ "${drs_exit}" -ne 0 ] || drs_exit=41; fi; if [ "${drs_exit}" -ne 0 ] && [ "${drs_public_status:-0}" -ne 0 ]; then drs_exit=${drs_public_status}; fi; exit "${drs_exit}"' 0
	trap 'exit 1' HUP INT TERM

	if [ "$(id -u 2>/dev/null || printf 1)" -ne 0 ]; then
		docker_restore_log_error SCRIPT_ROOT_REQUIRED '系统 Docker 修复必须以 root 用户执行'
		return 1
	fi
	for drs_command in readlink tr kill sleep
	do
		if ! command -v "${drs_command}" >/dev/null 2>&1; then
			docker_restore_log_error SCRIPT_COMMAND_MISSING \
				"缺少必要命令: ${drs_command}"
			return 1
		fi
	done
	docker_restore_system_stop_plugin || return 1

	drs_current_server_version=
	drs_current_server_version=$(docker_restore_system_server_version 2>/dev/null || :)
	drs_current_server_version=$(printf '%s' "${drs_current_server_version}" |
		tr -d '\015\012')
	if [ "${drs_current_server_version}" = "${drs_target_version}" ]; then
		docker_restore_system_scan_processes
		if [ -n "${drs_system_dockerd_pids}" ] && [ -z "${drs_plugin_pids}" ]; then
			docker_restore_log_info \
				"系统 Docker 已是最新版本 ${drs_target_version}，无需下载升级"
			printf '%s\n' success
			drs_public_status=0
			return 0
		fi
	fi
	if [ -n "${drs_current_server_version}" ]; then
		docker_restore_log_info \
			"当前 Docker 服务端版本为 ${drs_current_server_version}，将升级到 ${drs_target_version}"
	else
		docker_restore_log_warn '无法取得系统 Docker 服务端版本，将执行完整升级修复'
	fi

	for drs_command in tar mktemp mkdir chmod install mv rm wc tr od readlink \
		uname cmp kill sleep nohup id
	do
		if ! command -v "${drs_command}" >/dev/null 2>&1; then
			docker_restore_log_error SCRIPT_COMMAND_MISSING \
				"缺少必要命令: ${drs_command}"
			return 1
		fi
	done
	if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
		docker_restore_log_error SCRIPT_DOWNLOADER_UNAVAILABLE '系统中未找到 curl 或 wget'
		return 1
	fi
	if [ ! -d /var/tmp ] || [ -L /var/tmp ]; then
		docker_restore_log_error SCRIPT_WORKSPACE_BASE '/var/tmp 不是安全的临时目录'
		return 1
	fi

	drs_temp_dir=$(mktemp -d /var/tmp/docker-restore.XXXXXX) || {
		docker_restore_log_error SCRIPT_WORKSPACE_CREATE '无法创建临时工作目录'
		return 1
	}
	case "${drs_temp_dir}" in
		/var/tmp/docker-restore.*) ;;
		*)
			docker_restore_log_error SCRIPT_WORKSPACE_UNSAFE \
				"临时工作目录路径异常: ${drs_temp_dir}"
			return 1
			;;
	esac
	[ -d "${drs_temp_dir}" ] && [ ! -L "${drs_temp_dir}" ] &&
		chmod 700 "${drs_temp_dir}" || {
		docker_restore_log_error SCRIPT_WORKSPACE_PERMISSION '临时工作目录不可用'
		return 1
	}
	drs_archive_path="${drs_temp_dir}/${drs_package_name}"
	drs_extract_dir="${drs_temp_dir}/extracted"

	drs_public_status=31
	docker_restore_log_info "正在下载 Docker ${drs_target_version} 静态二进制包"
	docker_restore_log_warn '安装包使用 HTTP 下载，将校验压缩包结构和二进制架构'
	if command -v curl >/dev/null 2>&1; then
		curl --fail --location --silent --show-error \
			--connect-timeout 15 --max-time 1800 --max-filesize "${drs_max_package_bytes}" \
			--proto '=http,https' --proto-redir '=http,https' \
			--output "${drs_archive_path}" --url "${drs_package_url}" || {
			docker_restore_log_error SCRIPT_PACKAGE_DOWNLOAD \
				"Docker ${drs_target_version} 安装包下载失败"
			return 1
		}
	else
		wget --quiet --timeout=30 --tries=3 \
			--output-document="${drs_archive_path}" "${drs_package_url}" || {
			docker_restore_log_error SCRIPT_PACKAGE_DOWNLOAD \
				"Docker ${drs_target_version} 安装包下载失败"
			return 1
		}
	fi
	if [ ! -f "${drs_archive_path}" ] || [ -L "${drs_archive_path}" ]; then
		docker_restore_log_error SCRIPT_PACKAGE_FILE '下载结果不是普通文件'
		return 1
	fi
	drs_package_size=$(wc -c < "${drs_archive_path}" 2>/dev/null | tr -d '[:space:]')
	case "${drs_package_size}" in
		''|*[!0-9]*)
			docker_restore_log_error SCRIPT_PACKAGE_SIZE '无法确定 Docker 安装包大小'
			return 1
			;;
	esac
	if [ "${drs_package_size}" -eq 0 ] ||
		[ "${drs_package_size}" -gt "${drs_max_package_bytes}" ]; then
		docker_restore_log_error SCRIPT_PACKAGE_SIZE \
			"Docker 安装包大小异常: ${drs_package_size}"
		return 1
	fi

	drs_public_status=32
	drs_archive_list="${drs_temp_dir}/archive.list"
	drs_archive_verbose="${drs_temp_dir}/archive.verbose"
	drs_archive_normalized="${drs_temp_dir}/archive.normalized"
	tar -tzf "${drs_archive_path}" > "${drs_archive_list}" 2>/dev/null &&
		tar -tvzf "${drs_archive_path}" > "${drs_archive_verbose}" 2>/dev/null || {
		docker_restore_log_error SCRIPT_ARCHIVE_READ 'Docker 安装包不是有效的 gzip tar 文件'
		return 1
	}
	: > "${drs_archive_normalized}" || return 1
	while IFS= read -r drs_verbose_line || [ -n "${drs_verbose_line}" ]
	do
		case "${drs_verbose_line}" in
			[-d]*) ;;
			*)
				docker_restore_log_error SCRIPT_ARCHIVE_TYPE \
					'Docker 安装包包含符号链接、硬链接或其他不安全成员'
				return 1
				;;
		esac
	done < "${drs_archive_verbose}"
	while IFS= read -r drs_member || [ -n "${drs_member}" ]
	do
		drs_normalized=${drs_member#./}
		case "${drs_normalized}" in
			docker|docker/) ;;
			docker/containerd|docker/containerd-shim-runc-v2|docker/ctr|\
			docker/docker|docker/dockerd|docker/docker-init|docker/docker-proxy|docker/runc) ;;
			*)
				docker_restore_log_error SCRIPT_ARCHIVE_MEMBER \
					"Docker 安装包包含白名单外路径: ${drs_normalized}"
				return 1
				;;
		esac
		printf '%s\n' "${drs_normalized}" >> "${drs_archive_normalized}" || return 1
	done < "${drs_archive_list}"
	for drs_binary in ${drs_binaries}
	do
		drs_binary_count=0
		while IFS= read -r drs_member || [ -n "${drs_member}" ]
		do
			[ "${drs_member}" = "docker/${drs_binary}" ] &&
				drs_binary_count=$((drs_binary_count + 1))
		done < "${drs_archive_normalized}"
		if [ "${drs_binary_count}" -ne 1 ]; then
			docker_restore_log_error SCRIPT_ARCHIVE_CONTENT \
				"docker/${drs_binary} 应出现一次，实际出现 ${drs_binary_count} 次"
			return 1
		fi
	done

	case "$(uname -m 2>/dev/null)" in
		x86_64|amd64) drs_expected_machine=62 ;;
		aarch64|arm64) drs_expected_machine=183 ;;
		armv6l|armv7l|arm) drs_expected_machine=40 ;;
		*)
			docker_restore_log_error SCRIPT_ARCH_UNSUPPORTED \
				"不支持的系统架构: $(uname -m 2>/dev/null || printf unknown)"
			return 1
			;;
	esac
	mkdir -m 700 "${drs_extract_dir}" &&
		tar -xzf "${drs_archive_path}" -C "${drs_extract_dir}" || {
		docker_restore_log_error SCRIPT_PACKAGE_EXTRACT 'Docker 安装包解压失败'
		return 1
	}
	if [ ! -d "${drs_extract_dir}/docker" ] || [ -L "${drs_extract_dir}/docker" ]; then
		docker_restore_log_error SCRIPT_EXTRACT_LAYOUT 'Docker 安装包目录结构异常'
		return 1
	fi
	for drs_binary in ${drs_binaries}
	do
		drs_binary_path="${drs_extract_dir}/docker/${drs_binary}"
		if [ ! -f "${drs_binary_path}" ] || [ -L "${drs_binary_path}" ]; then
			docker_restore_log_error SCRIPT_BINARY_TYPE \
				"docker/${drs_binary} 不是普通文件"
			return 1
		fi
		set -- $(od -An -tu1 -N4 "${drs_binary_path}" 2>/dev/null)
		if [ "$#" -ne 4 ] || [ "$1 $2 $3 $4" != '127 69 76 70' ]; then
			docker_restore_log_error SCRIPT_BINARY_ARCH \
				"docker/${drs_binary} 不是 ELF 二进制"
			return 1
		fi
		set -- $(od -An -tu1 -j18 -N2 "${drs_binary_path}" 2>/dev/null)
		if [ "$#" -ne 2 ] || [ "$1" != "${drs_expected_machine}" ] || [ "$2" != 0 ]; then
			docker_restore_log_error SCRIPT_BINARY_ARCH \
				"docker/${drs_binary} 与当前系统架构不匹配"
			return 1
		fi
		chmod 755 "${drs_binary_path}" || return 1
	done
	rm -f -- "${drs_archive_path}" || return 1
	docker_restore_log_info 'Docker 安装包结构和二进制架构校验通过'

	drs_public_status=36
	if [ ! -d /usr/bin ] || [ -L /usr/bin ]; then
		docker_restore_log_error SCRIPT_TARGET_DIRECTORY '/usr/bin 不是安全的安装目录'
		return 1
	fi
	drs_stage_dir="/usr/bin/.docker-restore.$$"
	if [ -e "${drs_stage_dir}" ] || [ -L "${drs_stage_dir}" ] ||
		! mkdir -m 700 "${drs_stage_dir}"; then
		docker_restore_log_error SCRIPT_INSTALL_STAGE '无法创建二进制安装暂存目录'
		return 1
	fi
	for drs_binary in ${drs_binaries}
	do
		install -m 0755 "${drs_extract_dir}/docker/${drs_binary}" \
			"${drs_stage_dir}/${drs_binary}" || {
			docker_restore_log_error SCRIPT_INSTALL_STAGE_COPY \
				"无法暂存 Docker 二进制: ${drs_binary}"
			return 1
		}
	done

	drs_public_status=34
	docker_restore_system_scan_processes
	if [ -n "${drs_plugin_pids}" ]; then
		docker_restore_log_error SCRIPT_PLUGIN_DOCKER_RUNNING \
			"检测到 dockerd 插件进程，PID: ${drs_plugin_pids}"
		return 1
	fi
	if command -v systemctl >/dev/null 2>&1; then
		for drs_unit in docker.service containerd.service
		do
			if systemctl is-active --quiet "${drs_unit}" 2>/dev/null; then
				docker_restore_log_info "正在停止 ${drs_unit}"
				systemctl stop "${drs_unit}" >&2 || {
					docker_restore_log_error SCRIPT_SERVICE_STOP \
						"无法停止 ${drs_unit}"
					return 1
				}
			fi
		done
	elif command -v service >/dev/null 2>&1; then
		for drs_service in docker containerd
		do
			service "${drs_service}" status >/dev/null 2>&1 || continue
			service "${drs_service}" stop >&2 || return 1
		done
	fi
	docker_restore_system_stop_processes || return 1
	drs_public_status=35
	docker_restore_system_uninstall_packages || {
		docker_restore_log_error SCRIPT_PACKAGE_UNINSTALL '系统 Docker 软件包卸载失败'
		return 1
	}
	drs_public_status=34
	docker_restore_system_stop_processes || return 1

	for drs_runtime_path in /var/run/docker.pid /var/run/docker.sock \
		/run/docker.pid /run/docker.sock
	do
		if [ -e "${drs_runtime_path}" ] || [ -L "${drs_runtime_path}" ]; then
			rm -f -- "${drs_runtime_path}" || {
				docker_restore_log_error SCRIPT_RUNTIME_CLEANUP \
					"无法删除残留运行时文件: ${drs_runtime_path}"
				return 1
			}
		fi
	done

	drs_public_status=36
	for drs_binary in ${drs_binaries}
	do
		mv -f -- "${drs_stage_dir}/${drs_binary}" "/usr/bin/${drs_binary}" || {
			docker_restore_log_error SCRIPT_BINARY_INSTALL \
				"无法安装 Docker 二进制: ${drs_binary}"
			return 1
		}
	done
	for drs_binary in ${drs_binaries}
	do
		if [ ! -f "/usr/bin/${drs_binary}" ] || [ -L "/usr/bin/${drs_binary}" ] ||
			[ ! -x "/usr/bin/${drs_binary}" ] ||
			! cmp -s "${drs_extract_dir}/docker/${drs_binary}" "/usr/bin/${drs_binary}"; then
			docker_restore_log_error SCRIPT_INSTALL_VERIFY \
				"Docker 二进制安装校验失败: ${drs_binary}"
			return 1
		fi
	done
	docker_restore_log_info "Docker ${drs_target_version} 二进制已安装到 /usr/bin"
	docker_restore_log_info 'Docker 数据目录未删除'

	drs_public_status=37
	drs_docker_config_source="${drs_temp_dir}/daemon.json"
	printf '%s\n' \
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
		'  "hosts": ["unix:///var/run/docker.sock"],' \
		'  "group": "root",' \
		'  "exec-opts": ["native.cgroupdriver=cgroupfs"],' \
		'  "selinux-enabled": false' \
		'}' > "${drs_docker_config_source}" || return 1
	docker_restore_system_prepare_directory /etc/docker || return 1
	docker_restore_system_prepare_directory /var/lib/docker 0711 || return 1
	docker_restore_system_replace_file "${drs_docker_config_source}" /etc/docker/daemon.json || {
		docker_restore_log_error SCRIPT_DOCKER_CONFIG_INSTALL 'Docker 配置安装失败'
		return 1
	}

	if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
		drs_containerd_config_source="${drs_temp_dir}/config.toml"
		drs_docker_unit_source="${drs_temp_dir}/docker.service"
		drs_containerd_unit_source="${drs_temp_dir}/containerd.service"
		printf '%s\n' \
			'version = 2' \
			'root = "/var/lib/containerd"' \
			'state = "/run/containerd"' \
			'disabled_plugins = ["io.containerd.grpc.v1.cri"]' \
			'' \
			'[grpc]' \
			'  address = "/run/containerd/containerd.sock"' \
			> "${drs_containerd_config_source}" || return 1
		printf '%s\n' \
			'[Unit]' \
			'Description=Docker Application Container Engine' \
			'Requires=containerd.service' \
			'After=network-online.target firewalld.service containerd.service' \
			'Wants=network-online.target' \
			'' \
			'[Service]' \
			'Type=notify' \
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
			'WantedBy=multi-user.target' > "${drs_docker_unit_source}" || return 1
		printf '%s\n' \
			'[Unit]' \
			'Description=containerd container runtime' \
			'After=network.target local-fs.target' \
			'' \
			'[Service]' \
			'Type=notify' \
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
			'WantedBy=multi-user.target' > "${drs_containerd_unit_source}" || return 1

		docker_restore_system_prepare_directory /etc/containerd || return 1
		docker_restore_system_prepare_directory /var/lib/containerd 0711 || return 1
		if [ ! -d /etc/systemd/system ] || [ -L /etc/systemd/system ]; then
			docker_restore_log_error SCRIPT_SYSTEMD_DIRECTORY \
				'/etc/systemd/system 不是安全的目录'
			return 1
		fi
		docker_restore_system_replace_file "${drs_containerd_config_source}" \
			/etc/containerd/config.toml || return 1
		docker_restore_system_replace_file "${drs_docker_unit_source}" \
			/etc/systemd/system/docker.service || return 1
		docker_restore_system_replace_file "${drs_containerd_unit_source}" \
			/etc/systemd/system/containerd.service || return 1
		for drs_override_path in \
			/etc/systemd/system/docker.service.d \
			/etc/systemd/system/containerd.service.d
		do
			[ ! -e "${drs_override_path}" ] && [ ! -L "${drs_override_path}" ] ||
				rm -rf -- "${drs_override_path}" || return 1
		done

		drs_public_status=38
		systemctl unmask --no-reload containerd.service docker.service >/dev/null 2>&1 || :
		systemctl daemon-reload >&2 || {
			docker_restore_log_error SCRIPT_SYSTEMD_RELOAD 'systemd 配置重载失败'
			return 1
		}
		if ! systemctl enable --no-reload containerd.service docker.service >&2; then
			if systemctl is-enabled --quiet containerd.service 2>/dev/null &&
				systemctl is-enabled --quiet docker.service 2>/dev/null; then
				docker_restore_log_warn \
					'systemctl enable 返回失败，但两个 Docker 服务均已启用，继续启动'
			else
				docker_restore_log_error SCRIPT_SERVICE_ENABLE \
					'Docker 服务无法设置为开机启动'
				return 1
			fi
		fi
		drs_public_status=37
		/usr/bin/containerd --config /etc/containerd/config.toml \
			config dump >/dev/null 2>&1 || {
			docker_restore_log_error SCRIPT_CONTAINERD_CONFIG_VERIFY \
				'containerd 配置校验失败'
			return 1
		}
		drs_public_status=39
		systemctl reset-failed containerd.service docker.service >/dev/null 2>&1 || :
		systemctl start containerd.service >&2 || {
			systemctl status --no-pager containerd.service >&2 || :
			docker_restore_log_error SCRIPT_CONTAINERD_START 'containerd.service 启动失败'
			return 1
		}
		systemctl start docker.service >&2 || {
			systemctl status --no-pager docker.service >&2 || :
			docker_restore_log_error SCRIPT_SERVICE_START 'docker.service 启动失败'
			return 1
		}
	else
		drs_public_status=39
		if [ ! -d /var/log ] || [ -L /var/log ]; then
			docker_restore_log_error SCRIPT_LOG_DIRECTORY '/var/log 不是安全的目录'
			return 1
		fi
		if [ -e /var/log/docker-restore-dockerd.log ] &&
			{ [ ! -f /var/log/docker-restore-dockerd.log ] ||
				[ -L /var/log/docker-restore-dockerd.log ]; }; then
			docker_restore_log_error SCRIPT_LOG_FILE 'Docker 日志文件类型异常'
			return 1
		fi
		docker_restore_log_warn '系统未使用 systemd，将直接启动 dockerd'
		nohup /usr/bin/dockerd --config-file=/etc/docker/daemon.json \
			>> /var/log/docker-restore-dockerd.log 2>&1 < /dev/null &
	fi

	drs_public_status=40
	drs_attempt=0
	while [ "${drs_attempt}" -lt 30 ]
	do
		drs_server_version=$(DOCKER_HOST=unix:///var/run/docker.sock \
			/usr/bin/docker version --format '{{.Server.Version}}' 2>/dev/null || :)
		drs_server_version=$(printf '%s' "${drs_server_version}" | tr -d '\015\012')
		if [ "${drs_server_version}" = "${drs_target_version}" ]; then
			docker_restore_system_scan_processes
			if [ -n "${drs_system_dockerd_pids}" ] && [ -z "${drs_plugin_pids}" ]; then
				docker_restore_log_info \
					"Docker 服务启动成功，服务端版本为 ${drs_target_version}"
				printf '%s\n' success
				drs_public_status=0
				return 0
			fi
		fi
		sleep 1
		drs_attempt=$((drs_attempt + 1))
	done
	if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
		systemctl status --no-pager docker.service >&2 || :
		command -v journalctl >/dev/null 2>&1 &&
			journalctl --no-pager -n 50 -u docker.service >&2 || :
	fi
	docker_restore_log_error SCRIPT_DOCKER_VERIFY \
		"30 秒内未检测到 Docker ${drs_target_version} 服务端"
	return 1
)

# Selection priority for restore:
#   .docker_provider > dockerd plugin directory > .sysname > system default.
# Optional argument is a filesystem root (useful for tests).
# Return values follow the public API v1 contract at the top of this file.
docker_restore()
(
	dr_root=${1:-}
	[ "${dr_root}" = / ] && dr_root=
	dr_root=${dr_root%/}

	dr_provider=
	for dr_file in \
		"${dr_root}/etc/xyapp/.docker_provider" \
		"${dr_root}/.docker_provider"
	do
		[ -f "${dr_file}" ] && [ ! -L "${dr_file}" ] || continue
		dr_value=$(tr '[:upper:]' '[:lower:]' < "${dr_file}" 2>/dev/null |
			tr -d '[:space:]')
		case "${dr_value}" in
			plugin|system)
				dr_provider=${dr_value}
				break
				;;
		esac
	done

	if [ -z "${dr_provider}" ]; then
		for dr_dir in "${dr_root}"/xyapp/system/*dockerd*.ipk
		do
			[ -d "${dr_dir}" ] || continue
			dr_provider=plugin
			break
		done
	fi

	if [ -z "${dr_provider}" ]; then
		for dr_file in \
			"${dr_root}/etc/xyapp/.sysname" \
			"${dr_root}/.sysname"
		do
			[ -f "${dr_file}" ] && [ ! -L "${dr_file}" ] || continue
			dr_value=$(tr '[:upper:]' '[:lower:]' < "${dr_file}" 2>/dev/null |
				tr -d '[:space:]')
			case "${dr_value}" in
				xr|xrvd) dr_provider=plugin ;;
				*) dr_provider=system ;;
			esac
			break
		done
	fi

	case "${dr_provider:-system}" in
		plugin) docker_restore_plugin "${dr_root}" ;;
		system) docker_restore_system "${dr_root}" ;;
		*) return 10 ;;
	esac
)
