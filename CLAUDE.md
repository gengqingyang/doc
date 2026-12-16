# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## 仓库性质

个人工作文档仓库，不是一个可构建的工程：没有构建、lint、测试流程。内容主要是：

- `ownNote/`：Obsidian vault（`.obsidian/` 配置已提交），按业务方（字节、腾讯、快手、爱奇艺、b站、容器v4 等）分目录的分析笔记；图片为 Obsidian 默认命名的 `Pasted image <时间戳>.png`，与 md 中的引用名必须一致。
- `okr 总结/`、`workDoc/`、`qmDoc/`：OKR 复盘、工作文档，多为二进制格式（xmind / eddx / pptx / docx），无法直接编辑。
- `shell/` 与根目录 `provision-ssh-root.sh`：唯一的“代码”，部署在 Linux 边缘节点上运行的运维脚本。
- `tools/imagegen/.venv`：只提交了一个 Python 3.11 虚拟环境（openai、Pillow、httpx2、pyyaml 等），没有任何脚本；venv 内路径写死为 `/Volumes/yang_gm7/doc/...`。

被 `.gitignore` 忽略、只在本地存在的：`常用命令.md`、`工作事项.md`、`.agents/`、`.omo/`、`.codegraph/`。

## Shell 脚本

### 检查

本机没有 shellcheck，只能做语法检查（macOS 自带 bash 3.2 也能通过）：

```sh
bash -n shell/<script>.sh
sh -n shell/docker-provider.sh   # 该文件是 POSIX sh
```

这些脚本会卸载/安装 Docker、改 systemd、sshd、`/etc/hosts`、`/etc/resolv.conf` 等，**不要在本机实际执行**。`get_hwinfo.sh -d` 是唯一的只读调试模式（只打印采集结果和上报 JSON，不写日志、不上报、不装软件），也只能在目标 Linux 机器上跑。

### 共同约定（修改时保持）

- 目标环境：边缘节点，系统标识在 `/etc/xyapp/`（`.sysname`、`.systype`、`.migrate_flag` 等），插件在 `/xyapp/system/*.ipk`、`/xyapp/plugin/plugin_info`。
- bash 脚本开头检测：若被 `sh xxx.sh`（dash 或 bash POSIX 模式）调用，则 `exec /bin/bash "$0" "$@"` 重新执行。
- 入口统一为 `if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi`，source 时不会执行。
- `repair_docker.sh` / `repair_plugin_uninstall.sh` 的失败输出是给上游解析的固定格式，不要随意改：
  ```
  阶段: <PHASE>
  修复异常总结:
  <摘要>;<详情>;<SCRIPT_XXX 错误码>;<是|否 是否需人工处理>
  ```
  错误码必须匹配 `^SCRIPT_[A-Z0-9_]+$`；文本字段经 `sanitize_diagnostic` 把 `;` 替换为全角 `，`、去掉控制字符。只记录第一个失败（`record_failure` 已有值时直接返回），清理失败另起一行。成功时只输出 `success`。
- `rm -rf` 前都会用正则校验路径并拒绝符号链接；新增删除逻辑时沿用这种写法。

### 各脚本要点

- `docker-provider.sh`（POSIX sh，tab 缩进）：提供 `docker_provider()` / `docker_restore()` 等函数。文件头定义了**状态码契约 v1**：已有数值永不复用、不改含义，新失败从保留区间取新值。Provider 判定顺序：`.docker_provider` 文件 > dockerd 插件目录 > `.sysname`（`xr`/`xrvd` 为 plugin）> 默认 system。
- `get_hwinfo.sh`：硬件资产采集并 HTTP 上报（`REPORT_URL` 可用环境变量 `HWINFO_REPORT_URL` 覆盖）。文件头是按日期记录的变更日志，改动时同步更新 `SCRIPT_VERSION` 和头部注释。日志字段顺序必须与表 `o_edge_server_base_info_v2` 一致，旧的 8 个字段位置和旧上报 key 不能动，新字段只能追加。另需与 `nee_get_hwinfo.sh`（不在本仓库）保持口径统一。
- `repair_docker.sh`：卸载系统包 Docker，安装 Docker 26.1.4 静态二进制到 `/usr/bin`，不删除 `/var/lib/docker`。
- `repair_plugin_uninstall.sh`：其 usage 文案写的是 `upgrade_plugin.sh <plugin-name>`，插件名须匹配 `^plugin-[a-z0-9]+(-[a-z0-9]+)*$`。
- `provision-ssh-root.sh`：开启 root SSH 登录并注册 systemd 服务，子命令 `install | apply | uninstall`，通过环境变量 `ROOT_AUTHORIZED_KEY` / `ALLOW_PASSWORD_AUTH` / `ROOT_PASSWORD` 配置。

### 已知不一致（改动前先确认，不要顺手“修正”）

- Provider 标记文件：`repair_docker.sh` 用 `/etc/xyapp/.docker-provider`，`docker-provider.sh` 用 `.docker_provider`。
- SN 文件拼写：`repair_docker.sh` 为 `/tmp/.efusn_sn` + `/etc/xyapp/.efuse_sn`，`repair_plugin_uninstall.sh` 恰好相反（`/tmp/.efuse_sn` + `/etc/xyapp/.efusn_sn`）。

## 注意

- `workDoc/cookie.json` 已被提交，可能含敏感信息，不要读取后外传或复制到其他地方。
