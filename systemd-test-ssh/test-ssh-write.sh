#!/usr/bin/env bash
#
# Append exactly one `test-ssh` line to /home/test.txt.
#
# This script is intended to be installed as root and called by
# test-ssh.service.  It uses the same flock when called manually, so a manual
# invocation that overlaps a timer invocation exits without writing twice.
set -euo pipefail

readonly TARGET_DIR='/home'
readonly TARGET_FILE='/home/test.txt'
readonly LOCK_DIR='/run/test-ssh'
readonly LOCK_FILE="${LOCK_DIR}/write.lock"
readonly LINE='test-ssh'

die() {
  printf 'test-ssh-write: %s\n' "$*" >&2
  exit 1
}

require_root() {
  [[ "$(id -u)" -eq 0 ]] || die 'must run as root'
}

read_linux_stat() {
  # The deployment target is Linux.  Keep stat usage explicit so permission
  # checks do not depend on shell parsing of ls output.
  stat -c '%u %a' -- "$1"
}

check_secure_directory() {
  local path=$1
  local owner mode

  [[ -d "$path" && ! -L "$path" ]] || die "directory is missing or a symlink: ${path}"
  read -r owner mode < <(read_linux_stat "$path") || die "cannot inspect directory: ${path}"
  [[ "$owner" == '0' ]] || die "directory is not owned by root: ${path}"
  # A root-owned directory that is writable by group/others permits an
  # unprivileged process to replace the output path between checks.
  (( (0$mode & 0022) == 0 )) || die "directory is group/other writable: ${path}"
}

prepare_lock() {
  if [[ ! -e "$LOCK_DIR" ]]; then
    mkdir -m 0755 -- "$LOCK_DIR"
  fi
  check_secure_directory "$LOCK_DIR"

  [[ ! -L "$LOCK_FILE" ]] || die "lock path is a symlink: ${LOCK_FILE}"
  if [[ -e "$LOCK_FILE" && ! -f "$LOCK_FILE" ]]; then
    die "lock path is not a regular file: ${LOCK_FILE}"
  fi
  if [[ -e "$LOCK_FILE" ]]; then
    local owner mode
    read -r owner mode < <(read_linux_stat "$LOCK_FILE") || die "cannot inspect lock file"
    [[ "$owner" == '0' ]] || die "lock file is not owned by root: ${LOCK_FILE}"
    (( (0$mode & 0022) == 0 )) || chmod go-w -- "$LOCK_FILE"
  fi

  # Do not truncate the lock file.  flock(1) is provided by util-linux on the
  # Linux targets and is also used for manual invocations of this script.
  command -v flock >/dev/null 2>&1 || die 'flock(1) is required'
  exec 9>>"$LOCK_FILE"
  if ! flock -n 9; then
    printf 'test-ssh-write: another invocation holds the lock; skipping\n' >&2
    exit 0
  fi
}

prepare_target_file() {
  [[ -d "$TARGET_DIR" && ! -L "$TARGET_DIR" ]] || die "directory is missing or a symlink: ${TARGET_DIR}"
  check_secure_directory "$TARGET_DIR"

  [[ ! -L "$TARGET_FILE" ]] || die "target file is a symlink: ${TARGET_FILE}"
  if [[ -e "$TARGET_FILE" ]]; then
    [[ -f "$TARGET_FILE" ]] || die "target path is not a regular file: ${TARGET_FILE}"
    local owner mode
    read -r owner mode < <(read_linux_stat "$TARGET_FILE") || die "cannot inspect target file"
    [[ "$owner" == '0' ]] || die "target file is not owned by root: ${TARGET_FILE}"
    # Preserve read permissions while removing group/other write access.
    (( (0$mode & 0022) == 0 )) || chmod go-w -- "$TARGET_FILE"
  else
    # noclobber makes creation fail if a path appears between the symlink check
    # and redirection.  The file is made readable after it exists.
    ( umask 077; set -C; : > "$TARGET_FILE" ) || die "cannot create target file"
    chmod 0644 -- "$TARGET_FILE"
  fi
}

main() {
  require_root
  check_secure_directory "$TARGET_DIR"
  prepare_lock
  prepare_target_file

  # Append mode is intentional.  Each successful invocation contributes one
  # line and never replaces earlier lines.
  printf '%s\n' "$LINE" >> "$TARGET_FILE"
}

main "$@"
