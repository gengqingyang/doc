# test-ssh systemd timer

这组模板面向 Linux 目标机。它不会在当前工作机自动写入 `/etc` 或
`/home/test.txt`，也不包含密码或其他 service 环境变量。

## 行为

- `test-ssh.service` 以 root 身份运行 `/usr/local/libexec/test-ssh-write.sh`。
- 每次成功运行都以追加模式写入精确的一行 `test-ssh`，即字节序列
  `test-ssh\n`，不会覆盖已有内容。
- 脚本拒绝符号链接目标，要求 `/home` 和已有 `test.txt` 由 root 拥有，拒绝
  `/home` 或锁目录对组/其他用户可写。新建的文件权限为 `0644`。
- `/run/test-ssh/write.lock` 由脚本和手工执行共同使用 `flock -n`。如果另一
  次执行已经持锁，当前执行记录跳过并返回成功，不会重复追加或等待重叠。
- timer 使用 `OnCalendar=*:0/30`。systemd 口径下这是每小时第 00 和 30 分，
  等价于 cron 的 `0,30 * * * *`，使用目标机本地时区。`Persistent=true` 会在
  关机错过计划后于 timer 下次启动时补执行一次。

## 安装并启用

以下命令只应在拥有管理权限的 Linux 目标机执行。安装文件前可先执行语法和
单元检查，确认内容符合预期。

```sh
cd /path/to/doc/main/systemd-test-ssh
bash -n test-ssh-write.sh

sudo install -d -o root -g root -m 0755 /usr/local/libexec
sudo install -o root -g root -m 0755 test-ssh-write.sh \
  /usr/local/libexec/test-ssh-write.sh
sudo install -o root -g root -m 0644 test-ssh.service \
  /etc/systemd/system/test-ssh.service
sudo install -o root -g root -m 0644 test-ssh.timer \
  /etc/systemd/system/test-ssh.timer
sudo systemd-analyze verify /etc/systemd/system/test-ssh.service \
  /etc/systemd/system/test-ssh.timer
sudo systemctl daemon-reload
sudo systemctl enable --now test-ssh.timer
```

`enable --now` 使 timer 开机启动并立即开始等待日历事件。它不会额外手工启动
service，首次正常写入发生在下一个整点或半点；若主机停机错过了事件，
`Persistent=true` 负责补执行。

手工执行必须调用安装后的同一脚本，以共享锁并避免和 timer 重叠：

```sh
sudo /usr/local/libexec/test-ssh-write.sh
```

## 卸载

卸载只移除 timer、service 和脚本，不删除已经写入的 `/home/test.txt`。

```sh
sudo systemctl disable --now test-ssh.timer
sudo systemctl stop test-ssh.service 2>/dev/null || true
sudo rm -f /etc/systemd/system/test-ssh.timer \
  /etc/systemd/system/test-ssh.service
sudo systemctl daemon-reload
sudo rm -f /usr/local/libexec/test-ssh-write.sh
```

## 验证边界

本仓库内可运行 `bash -n test-ssh-write.sh` 并人工检查 unit 内容。当前工作机
不是目标 Linux systemd 主机，因此没有执行安装、`daemon-reload`、`enable`、
`start` 或真实写入 `/home/test.txt`；`systemd-analyze verify`、timer 调度、
权限检查和目标机上的实际追加结果仍需在目标机按上述命令验证。
