#!/bin/bash
# version:2026.12.23
# 独立安装工具，采集限时等待。保留 SN 原值，分别转义上报 JSON 与分列日志。
# 按有效值选取同批节点标识。核对整机、CPU 和多路径盘身份，1078 按 Device Id 读取并保留控制器故障。
# 无参定时采集在插件原有 300 秒限制内预留 45 秒发送 Host。无可确认的磁盘清单时标记未知。
# 在计盘前核实路径身份，保留读取失败的已知归属，隔离冲突设备和逻辑卷。按选定的 NVMe 设备核对容量。
# 双 HBA 用 SMART 核对截短 SN，冲突路径独立采集。SG 排除逻辑卷，单 NSID 补齐容量和厂商。
# 双 HBA 按唯一 SAS 地址补充缺失的路径归属；SG、NVMe 保留同盘备用入口，SAS 复用同盘身份与容量。
# 合并双 HBA 的同盘记录，按物理盘核验 SG 和块设备候选，跨路径保留 SMART 故障及有效身份、容量。
# IRCU 按 WWID 归并 SAS 路径，独立核对盘位和 SMART，SG 补读也检查设备标识。
# NVMe 首个命名空间只返回部分数据时继续读取，保留已确认的故障。
# 分开核对 IRCU 盘位、设备与 SMART，按 NVMe 子系统统计物理盘。排除虚拟网口和同卡伪序列号。
# 物理机跳过 VF，按同槽 MAC 核验板卡序列号。IRCU 仅关联序列号核对通过的 SMART 和设备名。
# ext_info 精简批次和设备属性键。保留所有字段值及类型，接收端需支持新短名。
# 物理网卡无可信 SN 时，以同卡最小永久 MAC 或本口永久 MAC 标识，分开记录来源和范围。
# 分开记录 SMART 原始退出码、属性校验和错误与控制器不透传状态。
# 增加连接失败的限时重试，区分 RAID 控制器的 SMART 限制，补充已核实的标签信息。
# 区分固定电口的模块读取错误，唯一识别的 Dell rNDC 以板卡 FRU 归并。
# 补充整机及网卡 FRU、逐路 CPU、厂商料号和配件发送缺口，保留原始端口及批次字段。
# 网口的 ob 按 SMBIOS 41/9 匹配，独立于 VPD 和槽位归并。
# 同次采集共用 ext_info.rid，Host 汇总采集与发送结果。
# 2023.12.18 更新支持云主机硬件采集。
# 2024.2.22  解决在debian系统运行时出现的语法错误。
# 2024.6.20  兼容x86系统，主机名使用hostname或sn.
# 2026.11.23 资产管理改造：
#   1. 新增采集类型：Board(主板) BMC GPU(GPU/加速卡)，云主机补充CPU
#   2. 硬盘补充：接口/尺寸/转速/健康度/固件/通电时长/剩余寿命/温度/槽位；支持 eMMC、HP Smart Array、
#      RAID 卡之外的板载盘、MegaCli 不支持的新 MegaRAID 卡(smartctl --scan 兜底)
#   3. 内存补充：频率/槽位/Rank；网卡补充：驱动/固件/PCI地址/链路状态/当前速率/IP
#   4. 日志字段顺序与表 o_edge_server_base_info_v2 字段顺序一致；保留旧的 8 个字段位置，修正网卡等字段的取值，
#      新字段依次追加在后面；HTTP 上报保留旧 key，新字段 key 与表字段英文名一致
#   5. 端口模块按 ethtool -m 分为 Optic光模块 / AOC线 / DAC线，保留 DDM 告警与健康状态
#   6. 修复：raid 卡判断 -N 写错、smartctl 漏 -d、网卡最大速率按字符串排序、100Mb 判断用错变量、
#      IPv6 运营商判断永远不命中、lscpu 新版本缩进导致 Socket 取不到、内存 dmidecode 新版本多个 Size 行导致漏采 等
#   7. 与 nee_get_hwinfo.sh(2026.3.5) 统一：asset_status 为资产生命周期状态（由参数指定），日志文件 hwinfo_v2.log，
#      上报地址、硬盘健康度判定规则、9~13 号字段取不到时填 UNKNOWN、mem_freq 格式、NVMe 厂商/型号/容量取法
#   8. 物理网卡优先使用有效 VPD 或已匹配 FRU。永久 MAC 兜底时标记 ss 和 scope。
#   9. 去掉 OS、Fan、IP 三种类型：OS 信息并入 Host 的 ext_info；IP 并入网卡的 ext_info(ipv4/ipv6/ipv6_isp，含 bond/VLAN/macvlan 上层设备)
#  10. fw gb pci drv link poh life temp 不单独成列，
#      有值时放在 ext_info 最前面；上报字段为 旧 8 个 + disk_interface..asset_status + slot + host_ip..sys_version
#  11. 去掉 BIOS 类型：厂商/版本/发布日期/Revision 并入 Host 的 ext_info(bios_mft bios_v bios_dt bios_r bios_fw)
#  12. slot 单独成列，表示物理位置：内存 DIMM 槽位、RAID/HBA 下硬盘的 Enclosure:Slot；
#      PCIe 设备(网卡/NVMe/光模块/AOC/DAC/RAID卡/GPU)填 PCIe 物理插槽号(lspci PhySlot)，取不到为空；
#      不再输出 phy_slot，原来 slot 里的逻辑名改放 ext_info：网卡 ifn、NVMe dev、光模块 nic
#  13. 去掉 RaidVolume(RAID 逻辑盘)、FC、IB 三种类型
#  14. Host 的 ext_info.img 优先按 /etc/xyapp/.migrate_flag 识别云主机迁移。
#      无迁移标识时按 .systype 判断（fastinstall 为装机版，其他为通用镜像）。
#      缺少 .systype 时，加密系统盘为通用镜像，未加密为装机版。
#  15. 上报结果校验：curl 返回码为 0 且 HTTP 状态码为 2xx 才算成功；失败的逐条打印原因，原始 JSON 写入 <日志>.fail，
#      结束时打印 total/ok/fail 汇总和失败明细，有失败时退出码为 1
#
# 用法: get_hwinfo.sh [状态码] [-n] [-d]
#   状态码 (大小写兼容，写入 asset_status):
#     Rep  故障替换入库 (FAILED_REPLACE)
#     Pur  采购入库     (PURCHASE_IN)
#     New  新建机房出库 (NEW_DC_OUT)
#     Act  线上资产     (ONLINE)
#     Rec  撤点回收入库 (DECOM_RETURN)
#     无参时装机版填 ONLINE，其他镜像留空；只传 -n 或 -d 等选项时，各类镜像均填 ONLINE
#   -n  不做随机等待（默认最多随机等待60秒，打散上报；指定非 Act 状态码时不等待）
#   -d  调试模式：只打印采集结果和上报 JSON，不写日志、不上报、不安装软件
#   -h, --help  查看说明
# 示例:
#   ./get_hwinfo.sh        # 定时任务，仅装机版填 ONLINE
#   ./get_hwinfo.sh Pur    # 采购入库
#   ./get_hwinfo.sh New    # 新机房部署
#   ./get_hwinfo.sh Rep    # 故障替换
#   ./get_hwinfo.sh Rec    # 撤点回收

# 用 sh 调用时（dash 或 bash 的 POSIX 模式）自动切换为 bash 重新执行
if [ -z "$BASH_VERSION" ] || [ -n "$POSIXLY_CORRECT" ] || case ":$SHELLOPTS:" in *:posix:*) true ;; *) false ;; esac; then
    exec /bin/bash "$0" "$@"
fi

SCRIPT_VERSION="2026.12.23"
# 从脚本入口计时，随机等待、依赖安装和探测均算在内。带参数及调试调用没有插件时限。
HWINFO_DEADLINE=""
if [ "$#" -eq 0 ]; then HWINFO_DEADLINE=$((SECONDS + 255)); fi
REPORT_URL="${HWINFO_REPORT_URL:-https://xyajs-data.xycdn.com/o_edge_server_base_info}"
# https://xyajs-data.xycdn.com/o_edge_server_base_info
# http://121.228.177.1/o_edge_server_base_info
LOG_DIR=/usr/local/op-base/log

# ⚙️ 配置开关：是否允许空参数
# true  = 允许空参数(默认ONLINE) - 适用于线上定时任务
# false = 强制要求参数(无参数报错) - 适用于人工操作环境
ALLOW_EMPTY_PARAM=true

ASSET_STATUS="ONLINE"  # 默认值
STATUS_CODE=""
NO_SLEEP=0
DRY_RUN=0

show_help() {
    cat << 'EOF'
硬件信息采集工具 - 资产状态参数说明
用法: ./get_hwinfo.sh [状态码] [-n] [-d]

状态码 (大小写兼容):
  Rep  故障替换入库 (FAILED_REPLACE)
  Pur  采购入库 (PURCHASE_IN)
  New  新建机房出库 (NEW_DC_OUT)
  Act  线上资产 (ONLINE)
  Rec  撤点回收入库 (DECOM_RETURN)
  无参时装机版填 ONLINE，其他镜像留空
  只传 -n 或 -d 等选项时，各类镜像均填 ONLINE

选项:
  -n   不做随机等待
  -d   调试模式：只打印，不写日志、不上报

示例:
  ./get_hwinfo.sh        # 定时任务，仅装机版填 ONLINE
  ./get_hwinfo.sh Pur    # 采购入库
  ./get_hwinfo.sh New    # 新机房部署
  ./get_hwinfo.sh Rep    # 故障替换
  ./get_hwinfo.sh Rec    # 撤点回收
EOF
}

for arg in "$@"; do
    case "$arg" in
        -n) NO_SLEEP=1 ;;
        -d) DRY_RUN=1; NO_SLEEP=1 ;;
        -nd|-dn) DRY_RUN=1; NO_SLEEP=1 ;;
        -h|--help) show_help; exit 0 ;;
        *)
            if [ -n "$STATUS_CODE" ]; then
                echo "错误: 只能指定一个状态码，已指定 '$STATUS_CODE'，又出现 '$arg'"
                exit 1
            fi
            STATUS_CODE=$arg ;;
    esac
done

# 检查参数要求
if [ "$ALLOW_EMPTY_PARAM" = "false" ] && [ -z "$STATUS_CODE" ]; then
    echo "错误: 当前环境要求必须指定资产状态参数"
    echo "用法: $0 [Rep|Pur|New|Act|Rec]"
    echo "使用 --help 查看详细说明"
    exit 1
fi

# 解析状态码(大小写兼容)
if [ -n "$STATUS_CODE" ]; then
    case "${STATUS_CODE,,}" in
        rep) ASSET_STATUS="FAILED_REPLACE" ;;
        pur) ASSET_STATUS="PURCHASE_IN" ;;
        new) ASSET_STATUS="NEW_DC_OUT" ;;
        act) ASSET_STATUS="ONLINE" ;;
        rec) ASSET_STATUS="DECOM_RETURN" ;;
        *)
            echo "错误: 无效的状态码 '$STATUS_CODE'"
            echo "有效值: Rep Pur New Act Rec (大小写兼容)"
            exit 1 ;;
    esac
fi

# 人工操作（非线上状态）不需要打散，直接执行
[ "$ASSET_STATUS" != "ONLINE" ] && NO_SLEEP=1

[ "$NO_SLEEP" -eq 0 ] && sleep $((RANDOM % 60))

# 防止重复运行
if command -v flock >/dev/null 2>&1; then
    exec 9>>/tmp/.get_hwinfo.lock || exit 1
    flock -n 9 || exit 1
else
    n=$(ps aux | grep -v grep | grep "get_hwinfo.sh" | wc -l)
    [ "$n" -gt 2 ] && exit 1
fi

if [ -f /etc/debian_version ]; then
    system=debian
else
    system=centos
    [ -f /etc/profile ] && source /etc/profile >/dev/null 2>&1
fi
export PATH=/bin:/sbin:/usr/bin:/usr/sbin:/usr/local/sbin:/usr/local/bin:$PATH
# 固定英文输出，避免 lscpu 等命令在中文环境下输出中文导致解析失败
export LC_ALL=C LANG=C

# 超时保护，防止 smartctl/MegaCli/ipmitool 卡死
TO=""
if command -v timeout >/dev/null 2>&1; then
    TO="timeout 60"
    # GNU timeout 默认另建进程组。让探测命令随采集子进程一起停止。
    if timeout --help 2>&1 | grep -q -- --foreground; then TO="timeout --foreground -k 5 60"; fi
fi

#################### 依赖安装 ####################
# 只限制本轮采集等待工具的时间，不能把 timeout、采集组的 TERM/KILL 施加到包管理器。
# 同一批的所有安装共享等待预算。锁忙、无法隔离或安装慢时，本轮按实际可用工具采集。
INSTALL_WAIT_SECONDS=15
# 部分 Bash 在 PATH 中只找到不可执行的旧文件时，command -v 也会成功。
tool_available() {
    local path
    path=$(command -v "$1" 2>/dev/null) || return 1
    [[ $path != */* || ( -f $path && -s $path && -x $path ) ]]
}

run_installer() {
    [ "$DRY_RUN" -eq 0 ] && tool_available flock || return 1
    local pid started=$SECONDS
    set -m || return 1
    (
        set +m
        trap - EXIT
        trap '' HUP
        # Bash 4+ 可在子进程中核实独立进程组。锁与安装临时文件都不能占用本批 WORKDIR。
        if [ -n "$BASHPID" ]; then kill -0 -- "-$BASHPID" 2>/dev/null || exit 1; fi
        exec 8>>"$LOG_DIR/.hwinfo-install.lock" || exit 1
        flock -n 8 || exit 1
        "$@" 8>&-
        exit $?
    ) </dev/null >/dev/null 2>&1 9>&- &
    pid=$!
    set +m
    while kill -0 "$pid" 2>/dev/null; do
        if (( SECONDS - started >= INSTALL_WAIT_SECONDS )); then
            INSTALL_WAIT_SECONDS=0
            return 1
        fi
        sleep 0.2
    done
    INSTALL_WAIT_SECONDS=$((INSTALL_WAIT_SECONDS - SECONDS + started))
    wait "$pid" 2>/dev/null
}

install_packages() {
    local p
    if [ "$system" = debian ]; then
        ps -eo comm= | grep -Eq '^[[:space:]]*(apt|apt-get|dpkg)$' && return 1
        for p in "$@"; do DEBIAN_FRONTEND=noninteractive apt-get install -y "$p"; done
    else
        ps -eo comm= | grep -Eq '^[[:space:]]*(yum|dnf|rpm)$' && return 1
        for p in "$@"; do yum install -y "$p"; done
    fi
}

install_deps() {
    [ "$DRY_RUN" -eq 0 ] || return 0
    local need=() missing=() tool tools=(smartctl unzip lshw bc ethtool lspci dmidecode)
    # ipmitool 默认不装（部分老机器加载 ipmi 模块可能卡顿）。
    [ "$INSTALL_IPMITOOL" = 1 ] && tools+=(ipmitool)
    for tool in "${tools[@]}"; do
        tool_available "$tool" && continue
        case "$tool" in
            smartctl) need+=(smartmontools) ;;
            lspci) need+=(pciutils) ;;
            *) need+=("$tool") ;;
        esac
        missing+=("$tool")
    done
    [ ${#need[@]} -gt 0 ] || return 0
    run_installer install_packages "${need[@]}"
    for tool in "${missing[@]}"; do
        # 辅助工具本身不代表设备漏采。各类采集失败仍由实际探测路径判断。
        case "$tool" in bc|unzip) continue ;; esac
        tool_available "$tool" || collection_error "deps_$tool"
    done
}

install_megacli() {
    local download
    [ ! -x "$MEGACLI" ] && ! tool_available MegaCli64 || return 0
    download=$(mktemp /tmp/MegeCli_inst.XXXXXXXX) || return 1
    $TO wget -q http://thunder:xunlei@apt.sandai.net/basic_setup/dkj/MegeCli_inst.sh -O "$download" &&
        [ -s "$download" ] && sh "$download"
    local rc=$?
    rm -f "$download"
    return "$rc"
}

install_ircu() {
    local tool=$1 url=$2 download
    case "$tool" in sas2ircu|sas3ircu) ;; *) return 1 ;; esac
    tool_available "$tool" && return 0
    # 同目录下载后原子替换。失败时不留下半个可执行文件。
    download=$(mktemp "/usr/bin/.$tool.XXXXXXXX") || return 1
    $TO wget -q "$url" -O "$download" && [ -s "$download" ] &&
        chmod 755 "$download" && mv -f "$download" "/usr/bin/$tool" && return 0
    rm -f "$download"
    return 1
}
TIME=$(date +%Y%m%d%H%M%S)
report_time=$(date +%F" "%T)
logfile=$LOG_DIR/hwinfo_v2.log$(date "+%Y%m%d")
WORKDIR=$(mktemp -d /tmp/hwInfo_XXXXXX) || exit 1
trap 'rm -rf "$WORKDIR"' EXIT

if [ "$DRY_RUN" -eq 0 ]; then
    mkdir -p "$LOG_DIR"
    find "$LOG_DIR/" -name 'hwinfo*.log*' -mtime +90 -exec rm -f {} \; 2>/dev/null
fi

#################### 通用函数 ####################
trim() { sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'; }

# 字段值只清理首尾空白。引号、反斜杠等可能属于硬件身份，不能删掉。
clean() {
    local v="$*"
    v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"
    printf '%s' "$v"
}

# 一次生成 JSON 字符串内容和单行显示值。Bash 变量不包含 NUL。
# 先处理字面量反斜杠，再编码控制字符，区分真实换行与设备返回的 \n 等文本。
encode_field() {
    local prefix c escape LC_ALL=C
    field_text=$1
    field_json=${1//\\/\\\\}
    field_json=${field_json//\"/\\\"}
    # 不用 =~，避免覆盖调用方拆分硬盘型号时的 BASH_REMATCH。
    while [[ $field_text == *[[:cntrl:]]* ]]; do
        prefix=${field_text%%[[:cntrl:]]*}
        c=${field_text:${#prefix}:1}
        printf -v escape '\\u%04x' "'$c"
        field_text=${field_text//"$c"/"$escape"}
        field_json=${field_json//"$c"/"$escape"}
    done
}

# 是否为厂商未填写的占位值
is_junk() {
    local v
    v=$(printf '%s' "$1" | tr 'A-Z' 'a-z' | tr -d '[:space:]._-')
    [[ $v =~ ^(0x)?0+$ ]] && return 0
    case "$v" in
        ""|none|null|unknown|notspecified|notavailable|notprovided|notreported|tobefilled|tobefilledbyoem|defaultstring|\
        systemserialnumber|systemproductname|systemmanufacturer|baseboardserialnumber|0123456789|123456789|sernum*|serialnum*|\
        na|nodimm|nomoduleinstalled|unspecified|empty|notsettable|n/a|\
        "<badindex>"|"<outofspec>"|unknown\(*|type1sku*|type1family|type1productconfigid|sku|family) return 0 ;;
    esac
    return 1
}
# 值有效则输出值，否则输出默认值
nz() { if is_junk "$1"; then printf '%s\n' "$2"; else printf '%s\n' "$1"; fi; }

# 厂商名规范化：把 dmidecode / lspci / lscpu 里的全称、Vendor ID、JEDEC 编码统一成简称，
# 保证同一厂商在 Host/Board/Nic/GPU/Memory 等类型里写法一致；认不出的原样返回，空/占位值返回空
vendor_short() {
    local v u
    v=$(echo "$1" | trim); is_junk "$v" && return 0
    u=$(echo "$v" | tr 'a-z' 'A-Z')
    case "$u" in
        GENUINEINTEL|*INTEL*) echo Intel ;;
        AUTHENTICAMD|"ADVANCED MICRO DEVICES"*|AMD|"AMD "*|"ATI TECHNOLOGIES"*) echo AMD ;;
        HYGONGENUINE|*HYGON*) echo Hygon ;;
        *HISILICON*) echo HiSilicon ;;
        *PHYTIUM*) echo Phytium ;;
        *XFUSION*) echo xFusion ;;
        *HUAWEI*) echo Huawei ;;
        *INSPUR*) echo Inspur ;;
        *DELL*) echo Dell ;;
        "HEWLETT PACKARD ENTERPRISE"*|HPE|"HPE "*) echo HPE ;;
        HEWLETT*|HP|"HP "*) echo HP ;;
        *LENOVO*) echo Lenovo ;;
        *SUPERMICRO*|"SUPER MICRO"*) echo Supermicro ;;
        *H3C*) echo H3C ;;
        ZTE|"ZTE "*) echo ZTE ;;
        *SUGON*) echo Sugon ;;
        *POWERLEADER*) echo Powerleader ;;
        *NETTRIX*) echo Nettrix ;;
        *GIGABYTE*) echo Gigabyte ;;
        *QUANTA*) echo Quanta ;;
        *MELLANOX*) echo Mellanox ;;
        *NVIDIA*) echo NVIDIA ;;
        *BROADCOM*|*LSI*|*AVAGO*) echo Broadcom ;;
        *REALTEK*) echo Realtek ;;
        *MARVELL*) echo Marvell ;;
        *QLOGIC*) echo QLogic ;;
        *EMULEX*) echo Emulex ;;
        *CHELSIO*) echo Chelsio ;;
        *SOLARFLARE*) echo Solarflare ;;
        *NETSWIFT*|*WANGXUN*) echo Wangxun ;;
        *MOTORCOMM*) echo Motorcomm ;;
        "RED HAT"*) echo "Red Hat" ;;
        *VMWARE*) echo VMware ;;
        *MICROSOFT*) echo Microsoft ;;
        *ALIBABA*) echo Alibaba ;;
        *BAIDU*) echo Baidu ;;
        *TENCENT*) echo Tencent ;;
        *AMAZON*) echo Amazon ;;
        *CTYUN*) echo ctyun ;;
        *QEMU*) echo QEMU ;;
        # 内存：厂商全称或 JEDEC 编码（BIOS 不认识时只报编码，如 80AD / 00CE00B3）
        *HYNIX*|80AD*|00AD*) echo Hynix ;;
        *SAMSUNG*|80CE*|00CE*) echo Samsung ;;
        *MICRON*|802C*|002C*) echo Micron ;;
        *CRUCIAL*|859B*|059B*) echo Crucial ;;
        *KINGSTON*|0198*|8198*) echo Kingston ;;
        *NANYA*|830B*|030B*) echo Nanya ;;
        *CXMT*|*CHANGXIN*|8A91*|0A91*) echo CXMT ;;
        *) echo "$v" ;;
    esac
}

# 取第一个数字
num() { echo "$1" | grep -Eo '[0-9]+(\.[0-9]+)?' | head -1; }

# 从标准输入取 "Key: Value" 的值，Key 精确匹配（忽略缩进）
kv() {
    awk -v k="$1" '{ i=index($0,":"); if(!i) next; key=substr($0,1,i-1); gsub(/^[ \t]+|[ \t]+$/,"",key);
        if(key==k){ v=substr($0,i+1); gsub(/^[ \t]+|[ \t]+$/,"",v); print v; exit } }'
}

# dmidecode -s 取值，取不到时读 /sys/class/dmi/id 兜底（ARM/无 dmidecode 场景）
dmi() {
    local v=""
    command -v dmidecode >/dev/null 2>&1 && v=$(dmidecode -s "$1" 2>/dev/null | grep -v "^#" | head -1 | trim)
    if [ -n "$2" ] && [ -r "/sys/class/dmi/id/$2" ] && is_junk "$v"; then
        v=$(head -1 "/sys/class/dmi/id/$2" 2>/dev/null | trim)
    fi
    printf '%s\n' "$v"
}

# 按 DMI 类型逐块输出指定字段，字段之间用 | 分隔
# 用法: dmi_blocks 17 "Size" "Locator" ...
dmi_blocks() {
    local t=$1; shift
    local keys; keys=$(IFS='|'; echo "$*")
    command -v dmidecode >/dev/null 2>&1 || return 0
    dmidecode -t "$t" 2>/dev/null | awk -v keys="$keys" '
        BEGIN { nk=split(keys,K,"|") }
        function out(   j,s) { if(!inb) return; s=""; for(j=1;j<=nk;j++) s = s (j>1?"|":"") F[K[j]]; print s; inb=0; split("",F) }
        /^Handle / { out(); inb=1; next }
        /^\t[^\t]/ { if(!inb) next; i=index($0,":"); if(!i) next; k=substr($0,2,i-2); v=substr($0,i+1);
                     gsub(/^[ \t]+|[ \t]+$/,"",v); gsub(/\|/,"/",v); F[k]=v }
        END { out() }'
    (( PIPESTATUS[0] == 0 && PIPESTATUS[1] == 0 ))
}

# PCI 物理槽位号
pci_physlot() { [ -n "$1" ] && lspci -vmm -D -s "$1" 2>/dev/null | kv "PhySlot"; }

#################### 上报 ####################
# 新增字段（顺序与表字段顺序一致，追加在旧 8 个字段之后）
EXTRA_KEYS=(disk_interface disk_form_factor disk_rpm mem_freq disk_health asset_status slot
            host_ip machine_type script_version ext_info sys_sn sys_version)
# 以下字段只对部分类型有意义，不单独成列，有值时放进 ext_info 最前面
EXT_FIRST_KEYS=(firmware cap_gb pci_addr driver link_status poh life_left temperature)

# 各采集函数在调用 emit 前设置以下扩展变量，emit 之后自动清空
reset_x() {
    X_IFACE=""; X_FORM=""; X_RPM=""; X_MEMFREQ=""; X_HEALTH=""; X_STATUS=""
    X_SLOT=""; X_FW=""; X_CAP=""; X_PCI=""; X_DRIVER=""; X_LINK=""; X_DISK_BYTES=""
    X_POH=""; X_LIFE=""; X_TEMP=""; X_ZERO=""; X_EXT=""
}
# 追加扩展信息到 ext_info(JSON)，空值忽略
ext() {
    local key=$1 v field_json field_text
    [ -n "$2" ] || return 0
    v=$(clean "$2")
    [ -z "$v" ] && return 0
    # 只改写字符串属性的顶层键，批次中的对象、布尔值和计数由 batch_fields 直接追加。
    case "$key" in
        # 身份、采集与批次
        sn_src)                 key=ss ;;
        id_src)                 key=ids ;;
        card_src)               key=cs ;;
        method)                 key=mth ;;
        ifname)                 key=ifn ;;
        vpd_pn)                 key=v_pn ;;
        collection_started_at)  key=ts ;;
        collection_finished_at) key=te ;;
        collection_errors)      key=err ;;
        disk_count)             key=ndisk ;;
        optic_port_status)      key=ops ;;
        sn_scope)               key=scope ;;
        sn_via)                 key=via ;;
        # 通用
        firmware)               key=fw ;;
        cap_gb)                 key=gb ;;
        pci_addr)               key=pci ;;
        driver)                 key=drv ;;
        link_status)            key=link ;;
        life_left)              key=life ;;
        temperature)            key=temp ;;
        asset_tag)              key=tag ;;
        vendor)                 key=vnd ;;
        driver_version)         key=drv_v ;;
        # 网卡
        onboard_status)         key=ob ;;
        onboard_source)         key=ob_src ;;
        onboard_peer)           key=ob_peer ;;
        onboard_designation)    key=ob_name ;;
        pci_subdevice)          key=subdev ;;
        pci_device)             key=pdev ;;
        vpd_product_name)       key=vpd_name ;;
        vpd_sn_rejected)        key=vpd_bad ;;
        permanent_mac)          key=pmac ;;
        current_mac)            key=cmac ;;
        mac_conflict)           key=mac_err ;;
        card_mac)               key=bmac ;;
        max_speed)              key=max_spd ;;
        # 板卡
        board_src)              key=b_src ;;
        board_fru)              key=b_fru ;;
        board_vendor)           key=b_vnd ;;
        board_model)            key=b_mod ;;
        board_pn)               key=b_pn ;;
        board_sn)               key=b_sn ;;
        board_form)             key=b_form ;;
        board_conflict)         key=b_err ;;
        # 磁盘
        model_raw)              key=raw_m ;;
        sn_raw)                 key=raw_s ;;
        disk_series)            key=series ;;
        disk_pn)                key=dpn ;;
        sata_version)           key=sata ;;
        raid_adapter)           key=raid ;;
        device_id)              key=did ;;
        fw_state)               key=fws ;;
        inquiry_data)           key=inq ;;
        controller)             key=ctrl ;;
        controllers)            key=ctrls ;;
        duplicate_sn)           key=dup_sn ;;
        nvme_namespaces)        key=ns_devs ;;
        sas_paths)              key=sas_devs ;;
        rotational)             key=rot ;;
        # 健康
        smart_exit_code)        key=sm_rc ;;
        smart_checksum_error)   key=sm_crc ;;
        smart_status_source)    key=sm_src ;;
        smart_status_limit)     key=sm_lim ;;
        reallocated_sectors)    key=realloc ;;
        pending_sectors)        key=pend ;;
        uncorrectable)          key=unc ;;
        crc_errors)             key=crc ;;
        media_errors)           key=media_err ;;
        critical_warning)       key=crit ;;
        grown_defects)          key=grown ;;
        media_error_count)      key=me_cnt ;;
        predictive_failure)     key=pred ;;
        # 内存
        label_pn)               key=lpn ;;
        label_pn_src)           key=lpn_src ;;
        bank_locator)           key=bank ;;
        type_detail)            key=td ;;
        type_raw)               key=raw_t ;;
        cfg_speed)              key=cfg ;;
        form_factor)            key=ff ;;
        voltage)                key=volt ;;
        aggregate)              key=agg ;;
        # 处理器
        vendor_id)              key=vid ;;
        socket_serials)         key=cpu_sn ;;
        total_cores)            key=cores ;;
        total_threads)          key=threads ;;
        architecture)           key=cpu_arch ;;
        base_speed)             key=base_mhz ;;
        virtualization)         key=vt ;;
        # 整机
        fru_vendor)             key=f_vnd ;;
        fru_model)              key=f_mod ;;
        fru_pn)                 key=f_pn ;;
        fru_sn)                 key=f_sn ;;
        fru_sn_conflict)        key=f_err ;;
        sys_manufacturer)       key=sys_mft ;;
        sys_product)            key=sys_mod ;;
        image_type)             key=img ;;
        product_version)        key=prod_v ;;
        chassis_type)           key=ch_type ;;
        chassis_sn)             key=ch_sn ;;
        bios_version)           key=bios_v ;;
        bios_vendor)            key=bios_mft ;;
        bios_release_date)      key=bios_dt ;;
        bios_revision)          key=bios_r ;;
        bios_firmware_revision) key=bios_fw ;;
        os_version_id)          key=os_v ;;
        machine_id)             key=mid ;;
        # 汇总
        cpu_model)              key=cpu ;;
        cpu_sockets)            key=cpus ;;
        cpu_cores)              key=ncore ;;
        cpu_threads)            key=nth ;;
        mem_total_gb)           key=mem_gb ;;
        mem_installed_gb)       key=dimm_gb ;;
        mem_slots)              key=slots ;;
        mem_slots_used)         key=used ;;
        disk_total_gb)          key=disk_gb ;;
        gpu_count)              key=ngpu ;;
        psu_count)              key=npsu ;;
        optic_count)            key=nopt ;;
        aoc_count)              key=naoc ;;
        dac_count)              key=ndac ;;
        nic_count)              key=nnic ;;
        failed_components)      key=failed ;;
        connect_retries)        key=retries ;;
        # 其他
        product_name)           key=prod ;;
        fw_package)             key=fw_pkg ;;
        controller_type)        key=ctrl_t ;;
        ip_source)              key=ip_src ;;
        module_status)          key=mod_st ;;
        connector)              key=conn ;;
        wavelength)             key=wave ;;
        br_nominal)             key=br ;;
        vendor_oui)             key=oui ;;
        date_code)              key=dc ;;
        cable_type)             key=cable ;;
    esac
    encode_field "$v"
    X_EXT+=",\"$key\":\"$field_json\""
}

declare -A CNT
REPORT_OK=0
REPORT_FAIL=0
REPORT_FAIL_LIST=()
FAILED_COMPONENTS=""
CONNECT_RETRIES=0
CONNECT_RETRY_SECONDS=0
FRU_LOADED=0
FRU_DUMP=""; FRU_NETWORK=""; FRU_SYSTEM=""
# UUID 的 16 个字节直接送入 Base64URL，避免 shell 变量吞掉二进制零字节。
compact_rid() {
    local hex=
    [[ $1 =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] || return 1
    hex=$(printf '%s\n' "$1" | sed 's/-//g;s/../\\x&/g')
    printf '%b' "$hex" | base64 | tr '+/' '-_' | tr -d '=\r\n'
}
REPORT_ID=$(compact_rid "$(cat /proc/sys/kernel/random/uuid 2>/dev/null || uuidgen)")
if ! [[ "$REPORT_ID" =~ ^[a-zA-Z0-9_-]{22}$ ]]; then
    echo "无法生成硬件上报批次号" >&2
    exit 1
fi
COMPONENT_COUNT=0
COLLECTION_ERRORS=""
COLLECTION_STARTED_AT=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
NIC_CARDS=()
MODULE_COUNT=""
OPTIC_PORT_STATUS=""
collection_error() {
    case ",$COLLECTION_ERRORS," in
        *",$1,"*) return 0 ;;
    esac
    [ -z "$COLLECTION_ERRORS" ] || COLLECTION_ERRORS+=","
    COLLECTION_ERRORS+="$1"
}

# 计数和替代标识使用同一组板卡证据。MAC 只用于标识，不能反过来证明两个端口同卡。
add_nic_card() {
    local serial=$VPD_SN pn=$VPD_PN src=vpd
    # Dell rNDC 上的不同控制器可有不同 VPD PN，按唯一匹配的 FRU 归并。
    if [ "$NIC_FRU_METHOD" = fru_ndc ] && [ -n "$NIC_FRU_SN" ]; then
        serial=$NIC_FRU_SN; pn=$NIC_FRU_PN; src=fru
    fi
    # 分组行使用 TAB 分列。异常身份不传播给同槽其他端口，原读值仍随本口上报。
    if [[ $serial$pn$X_SLOT == *[[:cntrl:]]* ]]; then
        collection_error nic_identity
        NIC_CARDS+=($'\t\t\t\t\tconflict')
        return
    fi
    NIC_CARDS+=("$(clean "$serial")"$'\t'"$(clean "$X_SLOT")"$'\t'"$(clean "$pn")"$'\t'"$NIC_PERM_MAC"$'\t'"$src"$'\t'"$NIC_GROUP_BLOCKED")
}

nic_card_count() {
    printf '%s\n' "${NIC_CARDS[@]}" | nic_group_fields "${1:-count}"
}

# 槽位占位值和大小写必须按同一规则处理，避免 MAC 校验与后续归并使用不同的端口集合。
nic_group_fields() {
    LC_ALL=C awk -F '\t' -v mode="$1" '
        function field(v) {
            v=tolower(v); gsub(/[[:space:]]+/, " ", v); sub(/^ /,"",v); sub(/ $/,"",v)
            return (v ~ /^(0+|-|--|\/|null|unknown|n\/a|none|na|not specified|not available|default string|to be filled by o\.e\.m\.|system serial number|未知)$/) ? "" : v
        }
        mode=="slots" { print field($0); next }
        {
            sn=serial[NR]=field($1); pos=slot[NR]=field($2); pn[NR]=field($3)
            raw[NR]=$1; source[NR]=$5; mac[NR]=toupper($4)
            if (mac[NR]!="") freq[mac[NR]]++
            if ($6!="" && pos!="") unsafe[pos]=1
            if (sn=="" && pos=="") missing=1
            if (sn=="" || pos=="") next
            if ((pos in bySlot && bySlot[pos]!=sn) || (sn in bySN && bySN[sn]!=pos)) {
                conflict=1; unsafe[pos]=1; unsafe[bySN[sn]]=1
            }
            peer[pos]=NR
            bySlot[pos]=sn; bySN[sn]=pos
        }
        END {
            if (mode=="slots") exit
            for (i=1;i<=NR;i++) {
                sn=serial[i]!="" ? serial[i] : bySlot[slot[i]]
                key=sn!="" ? "vpd:" sn : "slot:" slot[i]
                if (!(key in seen)) { seen[key]=1; count++ }
                groupKey[i]=key
                m=mac[i]
                if (m!="" && freq[m]==1 && (!(key in lowest) || m<lowest[key])) lowest[key]=m
                if (pn[i]=="") continue
                if (key in part && part[key]!=pn[i]) { conflict=1; bad[key]=1 }
                part[key]=pn[i]
            }
            if (mode=="identity") {
                for (i=1;i<=NR;i++) {
                    pos=slot[i]; key=groupKey[i]; m=mac[i]
                    # 已有真实序列号的端口保留原证据。冲突时仅允许用本口永久地址。
                    if (serial[i]!="") print "keep"
                    else if (pos!="" && !unsafe[pos] && !bad[key] && (pos in peer))
                        print source[peer[pos]] "|" raw[peer[pos]]
                    else if (pos!="" && !unsafe[pos] && !bad[key] && (key in lowest))
                        print "card|" lowest[key]
                    else if (m!="" && freq[m]==1) print "port|" m
                    else if (m!="") print "duplicate"
                    else print "none"
                }
                exit
            }
            if (conflict) print "nic_card_conflict"
            else if (missing) print "nic_card_missing"
            else print count
        }'
}

# 已读到一部分时保留实测数。完全无法判断时不把未知写成零。
category_fields() {
    local key=$1 prefix=$2 count=$3 state=complete
    case ",$COLLECTION_ERRORS" in
        *",$prefix"_*) state=partial ;;
    esac
    # 中断时只保留已知数量。WMS 仍可独立核对已送达的可信硬盘。
    [ "$RECOVER_HOST" != 1 ] || state=partial
    if [ "$state" = partial ] && [ "$count" = 0 ]; then count=""; fi
    if [[ $count =~ ^(0|[1-9][0-9]*)$ ]]; then
        counts+=",\"$key\":$count"
    else
        state=unknown
    fi
    states+=",\"$key\":\"$state\""
}

# Host 在所有配件之后发送，汇总不包含 Host 自身。重试沿用原 JSON 和序号。
batch_fields() {
    local complete=true states="" counts="" cards=""
    ext rid "$REPORT_ID"
    if [ "$1" != Host ]; then
        case "$1" in
            Optic|DAC|AOC) MODULE_COUNT=$((MODULE_COUNT + 1)) ;;
        esac
        COMPONENT_COUNT=$((COMPONENT_COUNT + 1))
        X_EXT+=",\"idx\":$COMPONENT_COUNT"
        return
    fi
    is_junk "$2" && collection_error host_sn
    if [ "$MACHINE_TYPE" = physical ] && [ "$RECOVER_HOST" != 1 ]; then
        is_junk "$CPU_MODEL" && collection_error cpu_model
        [[ $CPU_SOCKETS =~ ^[1-9][0-9]*$ ]] || collection_error cpu_sockets
        [ "$MEM_SLOTS_USED" -gt 0 ] 2>/dev/null || collection_error memory_inventory
        if [ "${#NIC_CARDS[@]}" -gt 0 ]; then
            cards=$(nic_card_count) || cards=nic_card_missing
            case "$cards" in nic_*) collection_error "$cards"; cards="" ;; esac
        else
            collection_error nic_inventory
        fi
    fi
    ext collection_started_at "$COLLECTION_STARTED_AT"
    ext collection_finished_at "$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
    # 采集完整性与发送完整性分别记录，不将网络错误当成设备故障。
    ext failed_components "$FAILED_COMPONENTS"
    if [ "$CONNECT_RETRIES" -gt 0 ]; then ext connect_retries "$CONNECT_RETRIES"; fi
    category_fields Host host 1
    category_fields CPU cpu "$CPU_SOCKETS"
    category_fields Memory memory "$MEM_SLOTS_USED"
    category_fields Disk disk "$DISK_COUNT"
    category_fields Nic nic "$cards"
    category_fields Module optic "$MODULE_COUNT"
    # cats / catn 为分类状态和数量。ok 表示采集完整，cnt / sent / fail 为配件总数、发送成功数、失败数。
    X_EXT+=",\"cats\":{${states#,}},\"catn\":{${counts#,}}"
    [ "$RECOVER_HOST" = 1 ] || ext nic_count "${#NIC_CARDS[@]}"
    if [ -n "$COLLECTION_ERRORS" ]; then
        complete=false
        ext collection_errors "$COLLECTION_ERRORS"
    fi
    ext optic_port_status "$OPTIC_PORT_STATUS"
    X_EXT+=",\"ok\":$complete,\"cnt\":$COMPONENT_COUNT"
    X_EXT+=",\"sent\":$REPORT_OK,\"fail\":$REPORT_FAIL"
}
# 上报一条 JSON，按 curl 返回码 + HTTP 状态码(2xx) 判断成败；
# 失败时打印原因，并把原始 JSON 写入失败日志 ${logfile}.fail（方便补报）
# report_json <htype> <sn> <json>
report_json() {
    local htype=$1 sn=$2 json=$3 out rc code body reason retry_window=30
    # 重试窗口之外还可能有最后一次请求（10 秒）与未建连补试（6 秒）。
    if [ "$htype" = Host ] && [ -n "$HWINFO_DEADLINE" ]; then retry_window=20; fi
    out=$(curl -s -w $'\n%{http_code}' --connect-timeout 5 --max-time 10 --retry 2 --retry-max-time "$retry_window" \
        -H "Content-type: application/json" -X POST -d "$json" "$REPORT_URL" 2>/dev/null)
    rc=$?
    code=${out##*$'\n'}; body=${out%$'\n'*}
    # curl 7 且没有 HTTP 应答表示未建连。仅补试一次，沿用原 rid、idx 和 JSON。
    # 整批额外开销不超过约 20 秒，避免挤占后续采集和 Host 汇总时间。
    if [ "$rc" -eq 7 ] && [ "$code" = 000 ] && [ "$CONNECT_RETRY_SECONDS" -lt 15 ]; then
        local started=$SECONDS
        CONNECT_RETRIES=$((CONNECT_RETRIES + 1))
        sleep 1
        out=$(curl -s -w $'\n%{http_code}' --connect-timeout 3 --max-time 5 \
            -H "Content-type: application/json" -X POST -d "$json" "$REPORT_URL" 2>/dev/null)
        rc=$?
        code=${out##*$'\n'}; body=${out%$'\n'*}
        CONNECT_RETRY_SECONDS=$((CONNECT_RETRY_SECONDS + SECONDS - started))
    fi
    [ "$body" = "$out" ] && body=""
    if [ $rc -eq 0 ] && [[ "$code" =~ ^2[0-9][0-9]$ ]]; then
        REPORT_OK=$((REPORT_OK + 1))
        return 0
    fi
    case $rc in
        0)  reason="HTTP $code" ;;
        6)  reason="curl=6 无法解析主机" ;;
        7)  reason="curl=7 连接失败" ;;
        28) reason="curl=28 超时" ;;
        52) reason="curl=52 服务端无响应" ;;
        56) reason="curl=56 接收数据失败" ;;
        *)  reason="curl=$rc http=${code:-000}" ;;
    esac
    local field_json field_text
    encode_field "${body:0:200}"
    [ -n "$field_text" ] && reason+=" resp=$field_text"
    encode_field "$sn"
    sn=$field_text
    REPORT_FAIL=$((REPORT_FAIL + 1))
    if [ "$htype" != Host ]; then
        FAILED_COMPONENTS+="${FAILED_COMPONENTS:+,}$COMPONENT_COUNT=$htype"
    fi
    REPORT_FAIL_LIST+=("${htype} SN:${sn} -> ${reason}")
    printf '  !! 上报失败: %s SN:%s -> %s\n' "$htype" "$sn" "$reason" >&2
    printf '%s\x01%s\x01%s\x01%s\n' "$(date +%F" "%T)" "$htype" "$reason" "$json" >> "${logfile}.fail"
    return 1
}

# 进度只在本批私有工作目录保存。按字段读取，不把硬件值当作 shell 代码。
# 发送前后分别替换，超时时尚未取得 HTTP 应答的配件不能算成功。
PROGRESS_FIELDS=(ASSET_STATUS MACHINE_TYPE HOST_SN HOST_SN_SOURCE FRU_SYSTEM
    SYS_SN SYS_VERSION SYS_MFT SYS_MOD HOST_IP IMAGE_TYPE
    COMPONENT_COUNT REPORT_OK REPORT_FAIL DISK_COUNT CPU_SOCKETS MEM_SLOTS_USED MODULE_COUNT
    CONNECT_RETRIES CONNECT_RETRY_SECONDS FAILED_COMPONENTS COLLECTION_ERRORS
    PENDING_COMPONENT PENDING_JSON)
save_progress() {
    local field PENDING_COMPONENT=$1 PENDING_JSON=$2
    local -a fields=()
    for field in "${PROGRESS_FIELDS[@]}"; do fields+=("${!field}"); done
    if [ "$#" -ge 2 ]; then shift 2; fi
    printf '%s\0' "${fields[@]}" "$@" > "$WORKDIR/progress.tmp" &&
        mv -f "$WORKDIR/progress.tmp" "$WORKDIR/progress"
}

log_and_report() {
    printf '%s\n' "$4"
    printf '%s\n' "$5" >> "$logfile"
    report_json "$1" "$2" "$3"
}

# emit <hardware_type> <manufacturer> <sn> <model> <son_type> <specification>
emit() {
    local htype mft sn mod stype spec status extinfo line json i message field_json field_text
    htype=$(clean "$1"); mft=$(clean "$2"); sn=$(clean "$3")
    mod=$(clean "$4"); stype=$(clean "$5"); spec=$(clean "$6")
    # asset_status = 资产生命周期状态（参数指定），与 nee_get_hwinfo.sh 一致；配件故障只体现在 disk_health
    status=$ASSET_STATUS
    # 已采集的零值合并为一项，缺失的计数不推断为零。
    [ -n "$X_ZERO" ] && ext zero "${X_ZERO#,}"
    local k fv attrs="$X_EXT"
    X_EXT=""
    for k in "${EXT_FIRST_KEYS[@]}"; do
        case $k in
            firmware) fv=$X_FW ;; cap_gb) fv=$X_CAP ;; pci_addr) fv=$X_PCI ;;
            driver) fv=$X_DRIVER ;; link_status) fv=$X_LINK ;; poh) fv=$X_POH ;;
            life_left) fv=$X_LIFE ;; temperature) fv=$X_TEMP ;; *) fv="" ;;
        esac
        ext "$k" "$fv"
    done
    X_EXT+="$attrs"
    batch_fields "$htype" "$sn"
    extinfo=""; [ -n "$X_EXT" ] && extinfo="{${X_EXT#,}}"
    # 9~13 号字段取不到时填 UNKNOWN（与 nee_get_hwinfo.sh 一致），其余新字段取不到时为空
    local f_iface f_form f_rpm f_mem f_health
    f_iface=$(clean "$X_IFACE");   f_iface=${f_iface:-UNKNOWN}
    f_form=$(clean "$X_FORM");     f_form=${f_form:-UNKNOWN}
    f_rpm=$(clean "$X_RPM");       f_rpm=${f_rpm:-UNKNOWN}
    f_mem=$(clean "$X_MEMFREQ");   f_mem=${f_mem:-UNKNOWN}
    f_health=$(clean "$X_HEALTH"); f_health=${f_health:-UNKNOWN}
    # ext_info 在日志中是 JSON 对象文本，在 HTTP 中是外层 JSON 的一个字符串值。
    local -a keys=(host htype manuf sn model stype spec "${EXTRA_KEYS[@]}")
    local -a values=(
        "$HOST" "$htype" "$mft" "$sn" "$mod" "$stype" "$spec"
        "$f_iface" "$f_form" "$f_rpm" "$f_mem" "$f_health" "$status" "$(clean "$X_SLOT")"
        "$HOST_IP" "$MACHINE_TYPE" "$SCRIPT_VERSION" "$extinfo" "$SYS_SN" "$SYS_VERSION"
    )
    json=""
    for i in "${!keys[@]}"; do
        encode_field "${values[i]}"
        json+=",\"${keys[i]}\":\"$field_json\""
        values[i]=$field_text
    done
    json="{${json#,}}"

    if [ "$DRY_RUN" -eq 1 ]; then
        # TSV 跳过 host，保留原来的 19 列。
        printf '%s\n' "$json"
        printf -v line '%s\t' "${values[@]:1}"
        printf '%s\n' "${line%$'\t'}" >> "$WORKDIR/xls_rows.tsv"
    else
        message="${values[0]}, Hardware_type:$htype, Manufacturer:${values[2]}, SN:${values[3]}, Model:${values[4]}, Type:${values[5]}, Form:${values[6]}"
        for ((i=7; i<${#keys[@]}; i++)); do
            case "${keys[i]}" in host_ip|machine_type|script_version|asset_status|sys_sn|sys_version) continue ;; esac
            [ -n "${values[i]}" ] && [ "${values[i]}" != UNKNOWN ] && message+=", ${keys[i]}:${values[i]}"
        done
        message+=", AssetStatus:$status"
        # 日志：\x01 分隔，字段顺序 = 表字段顺序
        printf -v line '%s\x01' "$report_time" "${values[@]}"
        line=${line%$'\x01'}
        if [ "$COLLECTOR_WORKER" = 1 ]; then
            if [ "$htype" = Host ]; then
                # 只把准备好的整机报文交给外层。即使此刻子进程退出，发送方也只有一个。
                local summary="Host=1 "
                for k in "${!CNT[@]}"; do summary+="$k=${CNT[$k]} "; done
                save_progress Host "$json" "$sn" "$message" "$line" "$summary" "${REPORT_FAIL_LIST[@]}" || exit 1
                return 0
            fi
            save_progress "$htype" "$json" || exit 1
        fi
        log_and_report "$htype" "$sn" "$json" "$message" "$line"
        if [ "$COLLECTOR_WORKER" = 1 ]; then save_progress || exit 1; fi
    fi
    CNT[$htype]=$(( ${CNT[$htype]:-0} + 1 ))
    reset_x
}

#################### 主机基础信息 ####################
#获取主机名/SN/IP/机器类型（作为每条记录的公共字段）
# 系统盘（根分区 / 所在的盘）是否加密：根分区链路上有 crypt 层（dm-crypt/LUKS，含 LVM on LUKS），
# 或系统盘上有 crypto_LUKS 分区
sysdisk_encrypted() {
    local src disk
    src=$(findmnt -no SOURCE / 2>/dev/null); src=${src%%\[*}   # 去掉 btrfs 子卷后缀 [/@]
    [ -n "$src" ] || return 1
    lsblk -nrso TYPE "$src" 2>/dev/null | grep -qx crypt && return 0
    for disk in $(lsblk -nrso NAME,TYPE "$src" 2>/dev/null | awk '$2=="disk"{print $1}' | sort -u); do
        lsblk -nro FSTYPE,TYPE "/dev/$disk" 2>/dev/null | grep -Eqw 'crypto_LUKS|crypt' && return 0
    done
    return 1
}

# 云主机迁移可能保留原主机的 .systype，优先检查迁移标识。
detect_image_type() {
    local t
    if [ -f /etc/xyapp/.migrate_flag ]; then
        echo "镜像迁移"
    elif [ -f /etc/xyapp/.systype ]; then
        t=$(tr -d '[:space:]' < /etc/xyapp/.systype 2>/dev/null)
        if [ "${t,,}" = fastinstall ]; then echo "装机版"; else echo "通用镜像"; fi
    elif sysdisk_encrypted; then
        echo "通用镜像"
    else
        echo "装机版"
    fi
}

detect_machine_type() {
    if echo "$SYS_MFT" | grep -Eqw "Alibaba|Baidu|Vmware|ctyun"; then
        MACHINE_TYPE=vm
    elif echo "$SYS_MFT $SYS_MOD" | grep -Eqi "VMware|QEMU|KVM|OpenStack|Xen|VirtualBox|Bochs|Alibaba Cloud|Tencent Cloud|Amazon EC2|Google Compute|Microsoft Corporation Virtual|ctyun|JDCloud|UCloud|Volcengine"; then
        MACHINE_TYPE=vm
    elif command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt --vm -q 2>/dev/null; then
        MACHINE_TYPE=vm
    else
        MACHINE_TYPE=physical
    fi
}

# 同一批的配件和收尾 Host 必须共用同一份节点标识。空文件、占位值不能挡住后续来源。
node_identifier() {
    local value
    if [ -n "$1" ]; then
        [ -f "$1" ] && [ -r "$1" ] || return 1
        value=$(cat "$1" 2>/dev/null) || return 1
    else
        value=$(hostname 2>/dev/null) || return 1
    fi
    # 节点编号可能是纯数字，不能套用 DMI 序列号的厂商占位串规则。
    case "$value" in *'"'*|*\\*) return 1 ;; esac
    value=$(clean "$value")
    case "$value" in *[[:space:][:cntrl:]]*|/|未知) return 1 ;; esac
    [[ $value =~ ^(0[xX])?0+$ ]] && return 1
    case "$(printf '%s' "$value" | tr 'A-Z' 'a-z')" in
        ""|-|--|null|none|'(none)'|unknown|n/a|na) return 1 ;;
    esac
    printf '%s' "$value"
}

init_node_identity() {
    SYS_SN=$(node_identifier /etc/xyapp/.efuse_sn) || SYS_SN=""
    HOST=$(node_identifier /etc/xyapp/hostname) ||
        HOST=$(node_identifier /etc/xyapp/.device_id) || HOST=$SYS_SN
    if [ -z "$HOST" ]; then
        HOST=$(node_identifier) || HOST=$(node_identifier /proc/sys/kernel/hostname) ||
            collection_error host_node_missing
    fi
}

# 依赖安装和完整 DMI 读取之前先保留本机文件中的身份。不能用业务 SN 替代物理机 SN。
cache_boot_identity() {
    local ASSET_STATUS=$ASSET_STATUS HOST_SN="" HOST_SN_SOURCE=dmi_serial
    local SYS_MFT="" SYS_MOD="" MACHINE_TYPE=""
    IMAGE_TYPE=""
    if [ -r /sys/class/dmi/id/product_serial ]; then
        HOST_SN=$(clean "$(< /sys/class/dmi/id/product_serial)")
    fi
    if is_junk "$HOST_SN" && [ -r /proc/device-tree/serial-number ]; then
        HOST_SN=$(clean "$(tr -d '\0' < /proc/device-tree/serial-number)")
        HOST_SN_SOURCE=device_tree
    fi
    if is_junk "$HOST_SN"; then HOST_SN=""; HOST_SN_SOURCE=unavailable; fi
    if [ -r /sys/class/dmi/id/sys_vendor ]; then SYS_MFT=$(clean "$(< /sys/class/dmi/id/sys_vendor)"); fi
    if [ -r /sys/class/dmi/id/product_name ]; then SYS_MOD=$(clean "$(< /sys/class/dmi/id/product_name)"); fi
    if [ "$#" -eq 0 ]; then ASSET_STATUS=""; fi
    save_progress || exit 1
    if [ -n "$SYS_MFT$SYS_MOD" ]; then detect_machine_type; fi
    IMAGE_TYPE=$(detect_image_type)
    if [ "$#" -eq 0 ] && [ "$IMAGE_TYPE" = 装机版 ]; then ASSET_STATUS=ONLINE; fi
    save_progress || exit 1
}

init_host_common() {
    SYS_VERSION=$(clean "$(cat /.sysver 2>/dev/null)")
    if [ "$COLLECTOR_WORKER" = 1 ]; then
        cache_boot_identity "$@"
        install_deps
    else
        IMAGE_TYPE=$(detect_image_type)
    fi
    HOST_SN_SOURCE=dmi_serial
    HOST_SN=$(clean "$(dmi system-serial-number product_serial)")
    if is_junk "$HOST_SN" && [ -r /proc/device-tree/serial-number ]; then
        HOST_SN=$(clean "$(tr -d '\0' < /proc/device-tree/serial-number)")
        HOST_SN_SOURCE=device_tree
    fi
    if is_junk "$HOST_SN"; then
        HOST_SN=""
        HOST_SN_SOURCE=unavailable
    fi
    HOST_IP=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
    [ -z "$HOST_IP" ] && HOST_IP=$(hostname -I 2>/dev/null | awk '{print $1}')

    SYS_MFT=$(nz "$(dmi system-manufacturer sys_vendor)" "")
    SYS_MOD=$(nz "$(dmi system-product-name product_name)" "")
    detect_machine_type
    if [ "$MACHINE_TYPE" = vm ]; then
        # 云主机厂商：云厂商简称；型号：产品名（如 Alibaba Cloud ECS / OpenStack Nova / KVM Virtual Machine），
        # 取不到时用虚拟化类型。旧规则取主机名前两段（如 c-henan），不是型号，已修正
        VM_MFT=$(vendor_short "$SYS_MFT"); VM_MFT=${VM_MFT:-NULL}
        VM_MOD=$SYS_MOD
        if is_junk "$VM_MOD"; then
            VM_MOD=$(systemd-detect-virt --vm 2>/dev/null | tr 'a-z' 'A-Z')
            { [ -z "$VM_MOD" ] || [ "$VM_MOD" = NONE ]; } && VM_MOD=NULL
        fi
    else
        # 先核实整机归属，再发送第一件配件。中断时沿用同一结论。
        load_label_fru
    fi
}

#获取硬盘信息
Micron=(
MTFDDAK480TDC-1AT1ZABYY
MTFDDAK960TDC-1AT1ZABYY
MTFDDAK1T9TDC-1AT1ZABYY
MTFDDAK3T8TDC-1AT1ZABYY
MTFDDAK7T6TDC-1AT1ZABYY
MTFDDAK960TDD-1AT1ZABYY
MTFDDAK1T9TDD-1AT1ZABYY
)
declare -x -A SERVER=(
[SA5112M4]=1U
[SA5212M4]=2U
[SA5212M5]=2U
[SA5212H2]=2U
[NF5270M3]=2U
[ProLiant_DL380p_Gen8]=2U
[ProLiant_DL380_Gen9]=2U
[ProLiant_DL360p_Gen8]=2U
[ProLiant_DL360_G7]=1U
[XH320_V2]=2U
[PR2012GS]=2U
[PR2012GS2]=2U
[PR2014RS]=2U
[PR1710G]=1U
[PR1715G]=1U
[PowerEdge_R430]=2U
[PowerEdge_R510]=2U
[PowerEdge_R620]=1U
[PowerEdge_R630]=1U
[PowerEdge_R720xd]=2U
[PowerEdge_R730]=2U
[PowerEdge_R730xd]=2U
[PowerEdge_R730XD]=2U
[PowerEdge_R720]=2U
[RH2288H_V2-12L]=2U
[RH1288_V3]=1U
[RH2288_V3]=2U
[RH2288H_V3]=2U
[RH2288_V2-12]=2U
[RH1288_V2-8S]=1U
[1288H_V5]=1U
[RH2285_V2-12L]=2U
[Tecal_RH2285]=2U
[Tecal_RH1288_V2-8S]=1U
[Tecal_RH2288H_V2-12L]=2U
[XH321_V2]=2U
[RD450X]=2U
[ThinkServer_RD540_]=1U
)

#################### 硬盘 ####################
SMART=""; SMART_ARGS=(); SMART_RC=0
DISK_COUNT=0
DISK_CAPS=""
HANDLED_DRIVERS=""
DISK_SERIAL_ROWS=""
MEGACLI=/opt/MegaRAID/MegaCli/MegaCli64

# 每次读取同时保存输出、退出码和调用参数，后续解析共用同一份结果。
smart_load() {
    SMART_ARGS=("$@"); SMART_RC=0
    # 截短序列号预检只读一次，后续解析和故障判定复用同一份原始结果。
    if [ "$#" -eq 1 ] && [[ $1 =~ ^/dev/sd[a-z]+$ ]] && [ -f "$WORKDIR/ircu_${1##*/}.smart" ]; then
        { read -r SMART_RC; SMART=$(cat); } < "$WORKDIR/ircu_${1##*/}.smart"
        return 0
    fi
    SMART=$($TO smartctl -a "$@" 2>/dev/null) || SMART_RC=$?
}
sm() { printf '%s\n' "$SMART" | grep "$@"; }
smart_serial() { sm -iE '^[[:space:]]*Serial [Nn]umber[[:space:]]*:' | head -1 | cut -d: -f2- | trim; }

# 检测最终采用的读取结果，避免把探测空槽或中间重试当作缺盘。
# smartctl 位 0~2 为命令或读取失败，位 3~7 为健康和历史告警。
check_smart_read() {
    if [ "$SMART_RC" -gt 0 ] 2>/dev/null; then ext smart_exit_code "$SMART_RC"; fi
    if [[ $SMART == *"invalid SMART checksum"* ]]; then
        ext smart_checksum_error true
        collection_error disk_smart_checksum
    fi
    # 控制器只返回属性表，未透传 ATA 健康状态。保留部分采集告警和 UNKNOWN。
    # 位 5～7 可与位 2 同时出现，不能因历史错误而丢失本次状态读取的限制。
    if (( (SMART_RC & 31) == 4 )) && [[ $SMART == *"SMART Status not supported: ATA return descriptor not supported by controller firmware"* ]] &&
        [[ $SMART == *"This result is based on an Attribute check."* ]]; then
        ext smart_status_source attribute_check
        ext smart_status_limit controller_ata_descriptor
        collection_error disk_smart_status_unsupported
        return 0
    fi
    if [ -z "$SMART" ] || (( SMART_RC & 7 )); then
        collection_error disk_smartctl
    fi
}

# 保留旧 sn 的回退语义，同时明确区分可核对的序列号、盘符和槽位。
disk_serial() {
    local method=$1 source=$2 value=$3 fallback_source=$4 fallback=$5
    ext method "$method"
    if is_junk "$value" || [[ "$value" =~ ^(0x)?0+$ ]]; then
        ext sn_raw "$value"
        SN=$fallback; DISK_SN_SOURCE=$fallback_source
    else
        SN=$value; DISK_SN_SOURCE=$source
    fi
    ext sn_src "$DISK_SN_SOURCE"
}
# SATA 属性表取值：smart_attr <ID> <列号: 4=当前值 10=原始值>
smart_attr() { printf '%s\n' "$SMART" | awk -v id="$1" -v c="$2" '$1==id && NF>=10 {print $c; exit}'; }

# 磨损和累计计数独立上报。只有 SMART 当前健康结论才可判定通过。
disk_health_check() {
    [ -z "$SMART" ] && { echo UNKNOWN; return 0; }
    # smartctl 位 3/4 表示当前失败，位 5~7 仅表示历史记录。
    # timeout 和 shell 的执行错误退出码也会置位，不能当成磁盘故障。
    printf '%s\n' "$SMART" | awk -v rc="$SMART_RC" '
        BEGIN {
            exec_error = (rc >= 124 && rc <= 127) || rc == 137 || rc == 143 || rc == 255
            read_error = rc % 8 != 0 || exec_error
            if (!exec_error && int(rc / 8) % 4) failed = 1
        }
        {
            line = toupper($0)
            if (line ~ /INVALID SMART CHECKSUM/) read_error = 1
            if (line ~ /^SMART (OVERALL-HEALTH[^:]*|HEALTH STATUS):/) {
                sub(/^[^:]+:[[:space:]]*/, "", line)
                if (line ~ /^(FAIL(ED|ING)?|BAD|NOT OK|.*FAILURE PREDICTION THRESHOLD EXCEEDED)([[:space:]!,.]|$)/) failed = 1
                else if (line ~ /^(PASSED|OK)[[:space:]]*$/) passed = 1
            }
            if (line ~ /^CRITICAL WARNING:/) {
                sub(/^CRITICAL WARNING:[[:space:]]*/, "", line)
                sub(/[[:space:]].*$/, "", line)
                if (line ~ /^(0X[0-9A-F]+|[0-9]+)$/ && line !~ /^(0X)?0+$/) failed = 1
            }
            if ($1 ~ /^[0-9]+$/ && $9 == "FAILING_NOW") failed = 1
        }
        END { print failed ? "FAILED" : (passed && !read_error ? "PASSED" : "UNKNOWN") }'
}

# SATA 零值用属性 ID，其余用下方定义的短码。异常值保留原字段和原值。
disk_counter() {
    if [[ $3 =~ ^(0[xX])?0+$ ]]; then
        X_ZERO="$X_ZERO,$2"
    else
        ext "$1" "$3"
    fi
}

# 多命名空间只认 Total NVM Capacity，不能把单个命名空间的容量当成整盘容量。
smart_capacity_bytes() {
    sm -E '^(User Capacity|Total NVM Capacity|Namespace 1 Size/Capacity):' | awk -F: -v scope="$1" '
        scope=="nvme_total" && $1!="Total NVM Capacity" {next}
        {split($2,a," "); gsub(/,/,"",a[1])
         if (a[1] ~ /^[0-9]+$/ && a[1]+0 > 0 && (a[2]=="bytes" || a[2] ~ /^\[/ || a[2]=="")) {
             if ($1=="Total NVM Capacity") {bytes=a[1]; exit}
             if (!bytes) bytes=a[1]
         }}
        END {if (bytes) print bytes}'
}

# 从 SMART 信息中补充扩展字段
smart_ext() {
    X_HEALTH=$(disk_health_check)
    [ -z "$SMART" ] && return 0
    local v id
    if sm -qE '^NVMe Version|^PCI Vendor'; then X_IFACE=NVMe
    elif sm -qiE '^Transport protocol:.*SAS'; then X_IFACE=SAS
    elif sm -qE '^SATA Version'; then X_IFACE=SATA
    fi
    ext sata_version "$(sm -E '^SATA Version' | cut -d: -f2- | trim)"
    v=$(sm -E '^Form Factor:' | cut -d: -f2- | trim | sed 's/ inches//'); [ -n "$v" ] && X_FORM=$v
    v=$(sm -E '^Rotation Rate:' | cut -d: -f2- | trim)
    if echo "$v" | grep -qi solid; then X_RPM=0; elif [ -n "$v" ]; then X_RPM=$(num "$v"); fi
    [ "$X_IFACE" = NVMe ] && X_RPM=0
    v=$(sm -E '^(Firmware Version|Revision):' | head -1 | cut -d: -f2- | trim); [ -n "$v" ] && X_FW=$v
    X_DISK_BYTES=$(smart_capacity_bytes "$1")
    # 通电时长(小时)
    v=$(sm -E '^Power On Hours:' | cut -d: -f2 | tr -d ', ')
    [ -z "$v" ] && v=$(smart_attr 9 10 | grep -Eo '^[0-9]+')
    [ -z "$v" ] && v=$(sm -E 'number of hours powered up' | awk -F= '{print int($2)}')
    [ -z "$v" ] && v=$(sm -E 'Accumulated power on time' | grep -Eo '[0-9]+:[0-9]+' | cut -d: -f1)
    X_POH=$v
    # SSD 剩余寿命(%)
    v=$(sm -E '^Percentage Used:|Percentage used endurance indicator:' | grep -Eo '[0-9]+%' | tr -d '%' | head -1)
    if [ -n "$v" ]; then
        X_LIFE=$((100 - 10#$v)); [ "$X_LIFE" -lt 0 ] && X_LIFE=0
    elif [ "$X_RPM" = 0 ]; then
        for id in 231 233 202 177 169; do
            v=$(smart_attr "$id" 4)
            if [[ "$v" =~ ^[0-9]+$ ]]; then
                X_LIFE=$((10#$v)); [ "$X_LIFE" -gt 100 ] && X_LIFE=100
                break
            fi
        done
        # OEM 固件（如 HPE 的 Intel SSD）没有寿命属性时，从 Device Statistics 取 "Percentage Used Endurance Indicator"
        if [ -z "$X_LIFE" ] && [ ${#SMART_ARGS[@]} -gt 0 ]; then
            v=$($TO smartctl -l devstat "${SMART_ARGS[@]}" 2>/dev/null | awk '/Percentage Used Endurance Indicator/ {print $4; exit}')
            [[ "$v" =~ ^[0-9]+$ ]] && { X_LIFE=$((100 - 10#$v)); [ "$X_LIFE" -lt 0 ] && X_LIFE=0; }
        fi
    fi
    # 错误计数
    disk_counter reallocated_sectors 5 "$(smart_attr 5 10)"
    disk_counter pending_sectors 197 "$(smart_attr 197 10)"
    disk_counter uncorrectable 198 "$(smart_attr 198 10)"
    disk_counter crc_errors 199 "$(smart_attr 199 10)"
    disk_counter media_errors media "$(sm -E '^Media and Data Integrity Errors:' | cut -d: -f2 | tr -d ', ')"
    disk_counter critical_warning crit "$(sm -E '^Critical Warning:' | awk '{print $3; exit}')"
    disk_counter grown_defects grown "$(sm -E 'Elements in grown defect list' | cut -d: -f2 | trim)"
    ext wwn "$(sm -E '^(LU WWN Device Id|Logical Unit id):' | head -1 | cut -d: -f2- | trim)"
}

blk_tran()  { lsblk -dn -o TRAN /dev/$1 2>/dev/null | trim | tr 'a-z' 'A-Z'; }
blk_bytes() { lsblk -dbn -o SIZE "/dev/$1" 2>/dev/null | trim; }
# sdX 所在 SCSI host 的驱动名（megaraid_sas/mpt3sas/hpsa/ahci...）
scsi_host_of() {
    readlink -f "/sys/block/$1/device" 2>/dev/null | grep -Eo 'host[0-9]+' | head -1
}

scsi_driver_of() {
    local host
    host=$(scsi_host_of "$1")
    [ -n "$host" ] && cat "/sys/class/scsi_host/$host/proc_name" 2>/dev/null
}

scsi_hosts_for_driver() {
    local path
    for path in /sys/class/scsi_host/host*; do
        if [ "$(cat "$path/proc_name" 2>/dev/null)" = "$1" ]; then
            printf '%s\n' "${path##*/host}"
        fi
    done
}
# 是否为 RAID 卡虚拟出来的逻辑盘
is_raid_volume() {
    local vm
    vm="$(cat /sys/block/$1/device/vendor /sys/block/$1/device/model 2>/dev/null | tr '\n' ' ')"
    echo "$vm" | grep -Eqi 'LSI|AVAGO|BROADCOM|MegaRAID|PERC|LOGICAL VOLUME|Virtual Disk|MR9[0-9]{3}|RAID|ServeRAID|Adaptec|ASR[0-9]|Smart Array|9[0-9]{3}-[0-9]+i'
}
smart_disk_model() {
    # Product 与 Add. Product Id 是两个独立字段。
    printf '%s\n' "$SMART" | awk '
        tolower($0) ~ /^[[:space:]]*(device model|model number|product)[[:space:]]*:/ {
            product = (tolower($0) ~ /^[[:space:]]*product[[:space:]]*:/)
            sub(/^[^:]*:[[:space:]]*/, ""); sub(/[[:space:]]+$/, "")
            if (tolower($0) ~ /^(unknown|null|n\/a|0)?$/) next
            if (!product) {model=$0; exit}
            if (!model) model=$0
        }
        END {if (model) print model}'
}

guess_vendor() {
    case "$(printf '%s' "$1" | trim | tr 'a-z' 'A-Z')" in
        *SAMSUNG*|MZ*) echo SAMSUNG ;;
        *INTEL*|SSDPE*|SSDSC*) echo Intel ;;
        *SOLIDIGM*|SSDPF*) echo Solidigm ;;
        *MICRON*|CRUCIAL*|MTFD*|CT[0-9]*) echo Micron ;;
        *KIOXIA*|KXG*|KCD*|KCM*) echo KIOXIA ;;
        *TOSHIBA*|MG[0-9][0-9][AS]CA[0-9]*) echo TOSHIBA ;;
        *WDC*|*WESTERN*|WUS[0-9]*|WUH[0-9]*) echo WDC ;;
        *SEAGATE*|ST[0-9]*NM[0-9]*) echo SEAGATE ;;
        *HGST*|HUS*|HUH[0-9]*) echo HGST ;;
        NETAC\ *) echo Netac ;;
        DAPUSTOR\ *) echo DapuStor ;;
        COLORFUL\ *) echo Colorful ;;
        DERLER\ *) echo Derler ;;
        HP\ *) echo HP ;;
        DELL\ *) echo Dell ;;
        *HUAWEI*|HWE*) echo HUAWEI ;;
        *MEMBLAZE*) echo Memblaze ;;
        *DERA*) echo DERA ;;
        *HYNIX*|HFS*) echo SK_hynix ;;
        *KINGSTON*) echo Kingston ;;
        *ZHITAI*|*YMTC*) echo YMTC ;;
        *SANDISK*) echo SanDisk ;;
        *) echo NULL ;;
    esac
}

# 仅处理含独立容量词的描述，保留型号内的 1T9、P5E-2TB 等编码。
disk_model_without_specs() {
    printf '%s\n' "$1" | awk '{
        for (i=1;i<=NF;i++) {
            word=toupper($i)
            if (word ~ /^[0-9]+([.][0-9]+)?[MGT]I?B$/) {capacity=1; continue}
            if (word ~ /^[0-9]+([.][0-9]+)?$/ && toupper($(i+1)) ~ /^[MGT]I?B$/) {capacity=1; i++; continue}
            if (word ~ /^(SSD|HDD|SATA|SAS|NVME|SFF|LFF|U[.]2|U[.]3)$/) continue
            model=model (model=="" ? "" : " ") $i
        }
        print capacity ? (model=="" ? "NULL" : model) : $0
    }'
}

# 统一的硬盘上报出口（使用全局变量 MFT SN MOD TYPE SIZE）
disk_emit() {
    local identity pn
    # 只在本次采集检查真实 SN。不同槽位的冲突也要保留原行，不能静默吞掉。
    case "$DISK_SN_SOURCE" in
        device|slot|megacli_inquiry) ;;
        *)
            if ! is_junk "$SN"; then
                case "$DISK_SERIAL_ROWS" in
                    *$'\n'"$SN"$'\n'*) ext duplicate_sn true; collection_error disk_duplicate_sn ;;
                    *) DISK_SERIAL_ROWS+=$'\n'"$SN"$'\n' ;;
                esac
            fi ;;
    esac
    if [ -z "$X_CAP" ]; then collection_error disk_capacity; fi
    # 厂商兜底（所有采集路径统一）：先按型号推断，再识别 HPE OEM 盘
    # 仅凭固件内出现 HP 不能确认厂商。
    # ATA 和 NVMe 控制器编号只作最后回退，不能挡住型号识别。
    if is_junk "$MFT" || [ "$MFT" = ATA ] || [[ "$X_IFACE" = NVMe && "$MFT" =~ ^0[xX][[:xdigit:]]{4}$ ]]; then
        local inferred
        inferred=$(guess_vendor "$MOD")
        if [ "$inferred" != NULL ]; then
            MFT=$inferred
        elif echo "$MOD" | grep -Eq '^(VK|MK|EK|VO|MO|EO|VR|MB|MM|EG|EH|EF)[0-9]{6}'; then
            MFT=HPE
        fi
    fi
    if ! is_junk "$MOD"; then
        ext model_raw "$MOD"
        # 仅按厂商和完整型号比对，保留 OEM 后缀。系列、料号均不替换设备型号。
        identity=$(printf '%s:%s' "$MFT" "$MOD" | tr 'a-z' 'A-Z')
        case "$identity" in
            SAMSUNG:*)
                pn=${identity#SAMSUNG:}
                pn=${pn#SAMSUNG }
                case "$pn" in
                    MZ7LH240HAHQ-00005|MZ7LH960HAJR-00005)
                        ext disk_series PM883
                        ext disk_pn "$pn" ;;
                esac ;;
            INTEL:*)
                # D3-S4510 的订货码另带 01，设备未上报该后缀，不补作 PN。
                identity=${identity#INTEL:}
                case "${identity#INTEL }" in
                    SSDSC2KB480G8|SSDSC2KB960G8) ext disk_series D3-S4510 ;;
                esac ;;
        esac
    fi
    if [[ "$MOD" =~ [0-9][[:space:]]*[mMgGtT][iI]?[bB] ]]; then
        MOD=$(disk_model_without_specs "$MOD")
    fi
    [ -z "$X_RPM" ] && [ "$TYPE" = SSD ] && X_RPM=0
    DISK_COUNT=$((DISK_COUNT + 1)); DISK_CAPS="$DISK_CAPS $X_CAP"
    emit Disk "$MFT" "$SN" "$MOD" "$TYPE" "$SIZE"
}

# 用法: get_diskinfo_smartctl <盘名/标识> [smartctl 参数...]，不传参数时默认 /dev/<盘名>
get_diskinfo_smartctl() {
    local dev=$1 method=smartctl fallback=device; shift
    case "$dev" in
        cciss,*) method=cciss; fallback=slot ;; # collect_cciss 已读入 SMART
        megaraid,*) method=megaraid_scan; fallback=slot; smart_load "$@" ;;
        *) if [ $# -gt 0 ]; then smart_load "$@"; else smart_load /dev/$dev; fi ;;
    esac
    emit_smartctl_disk "$dev" "$method" "$fallback"
}

emit_smartctl_disk() {
    local dev=$1 method=$2 fallback=$3
    local path_sn=$4 path_model=$5 path_bytes=$6 path_vendor=$7
    check_smart_read
    if sm -E "Model Family" | grep -Eiq "Intel"; then
        MFT=Intel
    elif sm -i "Model" | grep -Eiq "TOSHIBA|MG04ACA600E"; then
        MFT=TOSHIBA
    else
        MFT=$(sm -E "Model Family" | tr -s " " | awk -F":" '{print $2}' | awk '{print $1}')
    fi
    is_junk "$MFT" && MFT=$(printf '%s\n' "$SMART" | kv Vendor | awk '{print $1}')
    if [ -n "$path_vendor" ] && is_junk "$MFT"; then MFT=$path_vendor; fi
    MOD=$(smart_disk_model)
    if [ -n "$path_model" ] && is_junk "$MOD"; then MOD=$path_model; fi
    if echo "$MOD" | grep -qi "HUS"; then
        [ ! -n "$MFT" ] && MFT=HGST
    elif echo "$MOD" | grep -qi "SSDSC"; then
        [ ! -n "$MFT" ] && MFT=Intel
    elif echo "$MOD" | grep -qi "P5E-2TB"; then
        [ ! -n "$MFT" ] && MFT=KingSpec
    elif echo "$MOD" | grep -q "MK0800GCTZB"; then
        [ ! -n "$MFT" ] && MFT=Intel
    elif echo "$MOD" | grep -qi "KIOXIA"; then
        [ ! -n "$MFT" ] && MFT=KIOXIA
    elif echo "$MOD" | grep -qiE "MTFDDAK|Crucial|Micron"; then
        [ ! -n "$MFT" ] && MFT=Micron
    elif echo "$MOD" | grep -Ewqi "GLOWAY|tigo|HP|WD|WDC|Samsung|Gomos"; then
        [ ! -n "$MFT" ] && MFT=$(echo "$MOD" | grep -Ewoi "GLOWAY|tigo|HP|WD|WDC|Samsung|Gomos" | head -1)
    fi
    MEDIA=$(sm -E "Rotation Rate" | awk -F":" '{print $2}')
    SIZE=$(sm -E "Capacity" | grep -Eio "[0-9.]* TB|[0-9]* GB")
    disk_serial "$method" smartctl "${path_sn:-$(smart_serial)}" "$fallback" "$dev"
    [ ! -n "$MFT" ] && MFT=NULL
    [ ! -n "$MOD" ] && MOD=NULL
    if echo $MFT | grep -iq SSD || echo $MEDIA | grep -iq Solid; then
        TYPE=SSD
    elif [ -z "$MEDIA" ] && [ "$(cat /sys/block/$dev/queue/rotational 2>/dev/null)" = 0 ]; then
        TYPE=SSD
    else
        TYPE=HDD
    fi
    smart_ext
    [ -z "$X_IFACE" ] && X_IFACE=$(blk_tran $dev)
    [ -z "$X_SLOT" ] && X_SLOT=$dev
    disk_capacity smart "$SIZE" "${X_DISK_BYTES:-${path_bytes:-$(blk_bytes "$dev")}}"
    disk_emit
}

get_diskinfo_sas() {
    local raw=$1 smart_sn smart_model
    MFT=$2; MOD=$3
    if [[ "$raw" =~ ^([0-9]+)[[:space:]]*/[[:space:]]*[0-9]+$ ]]; then
        raw="${BASH_REMATCH[1]}MB"
    fi
    if printf '%s\n' "$MOD" | grep -iq intel; then
        MOD=$(printf '%s\n' "$MOD" | awk '{print $2}')
    fi
    smart_sn=$(smart_serial)
    # IRCU 按序列号关联设备，模糊匹配的结果不能直接覆盖控制器序列号。
    disk_serial ircu ircu "$4" slot "$X_SLOT"
    if [ -n "$4" ] && [ "$4" = "$smart_sn" ]; then
        smart_model=$(smart_disk_model)
        is_junk "$smart_model" || MOD=$smart_model
    fi
    if printf '%s\n' "$5" | grep -qi SSD; then
        TYPE=SSD
    else
        TYPE=HDD
    fi
    # SATA 盘在 sas2ircu/sas3ircu 里厂商显示为 ATA，用 SMART 的 Model Family 或型号推断真实厂商
    if [ "$MFT" = ATA ] || [ -z "$MFT" ]; then
        local fam gv; fam=$(sm -E "^Model Family" | cut -d: -f2- | awk '{print $1}')
        # OEM 盘的 Model Family 以 OEM 厂商开头（如 "Dell Certified Intel S3520..."，型号 SSDSC2BB800G7R），
        # 型号能认出原厂时用原厂，OEM 厂商记到 ext_info；其余情况保持 Model Family 的取值不变
        gv=$(guess_vendor "$MOD")
        if [ "$gv" != NULL ]; then
            case "$fam" in
                "") fam=$gv ;;
                Dell|DELL|HP|HPE|Lenovo|IBM|Huawei|HUAWEI|Inspur|INSPUR) ext oem "$fam"; fam=$gv ;;
            esac
        fi
        # HPE OEM 盘：型号 VK/MK/EK/MB/MM/EG... + 6 位数字
        if [ -z "$fam" ] || [ "$fam" = NULL ]; then
            echo "$MOD" | grep -Eq '^(VK|MK|EK|VO|MO|EO|VR|MB|MM|EG|EH|EF)[0-9]{6}' && fam=HPE
        fi
        [ -n "$fam" ] && [ "$fam" != NULL ] && MFT=$fam
    fi
    [ -z "$MFT" ] && MFT=NULL
    # IRCU 可能通过模糊 SN 找到其他盘，只接受精确匹配的字节数。
    if [ -z "$4" ] || [ "$4" != "$smart_sn" ]; then X_DISK_BYTES=""; fi
    disk_capacity raid "$raw" "$X_DISK_BYTES"
    disk_emit
}

# MegaCli -PDList 或 -LdPdInfo 的一块盘
get_diskinfo_mega() {
    local line="$1" smart_sn smart_model inquiry source=megacli_inquiry
    inquiry=${2:-${line#*Inquiry Data: }}
    inquiry=${inquiry%,Media Type:*}
    ext inquiry_data "$inquiry"
    if echo $line | grep -q "MTFDDAK"; then
        MFT=Micron
        MOD=$(echo $line | grep -Eo "MTFDDAK[0-9A-Z-]*")
        SN=$(echo $line | awk -F"," '{print $3}' | awk '{print $3}' | awk -F"MTFDDAK" '{print $1}')
    elif echo $line | grep -Eq "CT1000|CT960"; then
        MFT=Micron
        MOD=$(echo $line | awk -F"," '{print $3}' | awk '{print $4}')
        SN=$(echo $line | awk -F"," '{print $3}' | awk '{print $3}')
    elif echo $line | grep -iq "SEAGATE"; then
        MFT=SEAGATE
        MOD=$(echo $line | awk -F"," '{print $3}' | awk '{print $4}')
        SN=$(echo $line | awk -F"," '{print $3}' | awk '{print $5}')
    elif echo $line | grep -iq "HGST"; then
        MFT=HGST
        MOD=$(echo $line | awk -F"," '{print $3}' | awk '{print $4}')
        SN=$(echo $line | awk -F"," '{print $3}' | awk '{print $3}' | awk -F "HGST" '{print $1}')
    elif echo $line | grep -iqE "SSDSC|INTEL"; then
        MFT=Intel
        MOD=$(echo $line | grep -Eo "SSDSC[0-9A-Z]*")
        SN=$(echo $line | awk -F"," '{print $3}' | awk '{print $3}' | awk -F"SSDSC" '{print $1}' | sed -e 's/INTEL//' -e 's/ATA//')
        [[ "$MOD" == *PHDV* || "$MOD" == *BTWA* ]] && MOD=$(echo $MOD | awk -F"PHDV|BTWA" '{print $1}') && SN=$(echo $line | grep -Eo "PHDV[0-9A-Z]*|BTWA[0-9A-Z]*")
    elif echo $line | grep -iqE "VK0800GDJYA"; then
        MFT=Intel
        MOD=$(echo $line | awk -F"," '{print $3}' | awk '{print $4}')
        SN=$(echo $line | awk -F"," '{print $3}' | awk '{print $3}')
    elif echo $line | grep -iqE "SAMSUNG"; then
        MFT=SAMSUNG
        MOD=$(echo $line | awk -F"," '{print $3}' | awk -F"SAMSUNG" '{print $2}' | awk '{print $1}')
        SN=$(echo $line | awk -F"," '{print $3}' | awk -F"SAMSUNG" '{print $1}' | awk '{print $3}')
    elif echo $line | grep -iqE "SDLF1DAM"; then
        MFT=SanDisk
        MOD=$(echo $line | awk -F"," '{print $3}' | grep -Eo "SDLF1DAM[0-9A-Z-]*")
        SN=$(echo $line | awk -F"," '{print $3}' | awk -F"SDLF1DAM" '{print $1}')
    else
        # SATA 为 SN+型号+固件，SAS 常为厂商+型号+固件+SN。不能按列号把固件当厂商。
        local first second third rest
        read -r first second third rest <<< "$inquiry"
        SN=$first; MFT=""; MOD=""
        if [[ "$first" = TOSHIBA && "$second" =~ ^MG[0-9][0-9][AS]CA[0-9] ]]; then
            MFT=TOSHIBA; MOD=$second; SN=""
            # 仅在固件有独立佐证时，从合并的固件与 SN 中取其余部分。
            if [ -n "$X_FW" ] && [[ "$third" = "$X_FW"* ]]; then
                SN=${third#"$X_FW"}
                if [ -z "$SN" ] && [[ "$rest" =~ ^[A-Za-z0-9]+$ ]]; then SN=$rest; fi
            fi
        elif [[ "$second" =~ ^(WUS|WUH|HUH|HUS|ST|MZ7L|HFS)[0-9] ]]; then
            MOD=$second
        elif [[ "$first" =~ ^ST[0-9]+NM[0-9]+ ]]; then
            MOD=$first; SN=""
        elif [ "$second" = ATA ]; then
            MOD=$third
        fi
    fi
    # 固定前后两段的完整格式，避免在 SN 内遇到任意型号子串就截断。
    local samsung_pair='^(S[A-Z0-9]{13,14})(MZ7L[0-9][0-9A-Z]{3}[A-Z]{4,6}[0-9](-[0-9A-Z]+)?)$'
    local seagate_pair='^([A-Z0-9]{8})(ST[0-9]{4,5}NM[0-9]{4}(-[A-Z0-9]{6})?)$'
    local hynix_pair='^([A-Z0-9]{17})(HFS480G3H2X069N)$'
    if [[ "$SN" =~ $samsung_pair || "$SN" =~ $seagate_pair || "$SN" =~ $hynix_pair ]]; then
        local combined=$SN
        SN=${BASH_REMATCH[1]}; MOD=${BASH_REMATCH[2]}
        ext sn_raw "$combined"
        MFT=$(guess_vendor "$MOD")
        source=megacli_inquiry_split
    fi
    smart_sn=$(smart_serial)
    smart_model=$(smart_disk_model)
    if ! is_junk "$smart_sn" && ! [[ "$smart_sn" =~ ^(0x)?0+$ ]]; then
        SN=$smart_sn; source=smartctl
    fi
    if ! is_junk "$smart_model"; then
        MOD=$smart_model
    fi
    local vendor
    vendor=$(printf '%s\n' "$SMART" | kv Vendor)
    if ! is_junk "$vendor" && [ "$vendor" != ATA ]; then
        MFT=$vendor
    elif is_junk "$MFT" || [ "$MFT" = ATA ] || [ "$MFT" = "$X_FW" ]; then
        MFT=$(guess_vendor "$MOD")
    fi
    disk_serial "${3:-megacli}" "$source" "$SN" slot "${X_SLOT:-NULL}"
    SIZE=$(printf '%s\n' "$line" | awk -F, '{sub(/^Raw Size:[[:space:]]*/,"",$2); sub(/[[:space:]]*\[.*/,"",$2); print $2}')
    [ ! -n "$MFT" ] && MFT=NULL
    [ ! -n "$MOD" ] && MOD=NULL
    disk_capacity raid "$SIZE" "$X_DISK_BYTES"
    echo $line | awk -F"," '{print $4}' | grep -iq solid && TYPE=SSD || TYPE=HDD
    [[ "$MOD" == *SSD* || "$X_RPM" = 0 ]] && TYPE=SSD
    disk_emit
}

# Linux 的 namespace 可能同时有子系统设备和多个控制器路径。内核确认的同一
# 子系统内按 NSID 计容量，保留每个 NSID 的全部读取入口。不同子系统不按 SN 合并。
nvme_namespace_rows() {
    local dev owner group nsid link id
    while IFS= read -r dev; do
        [[ $dev == nvme* ]] || continue
        if ! [[ $dev =~ ^nvme([0-9]+)(c[0-9]+)?n([0-9]+)$ ]]; then
            printf '%s %s %s\n' "$dev" 1 "$dev"
            continue
        fi
        group=nvme${BASH_REMATCH[1]}; nsid=${BASH_REMATCH[3]}
        owner=$(readlink -f "/sys/block/$dev/device" 2>/dev/null)
        case "${owner##*/}" in
            nvme-subsys[0-9]*) group=${owner##*/} ;;
            nvme[0-9]*)
                group=${owner##*/}
                for link in /sys/class/nvme-subsystem/nvme-subsys*/"$group"; do
                    [ "$link" -ef "$owner" ] || continue
                    group=${link%/*}; group=${group##*/}
                    break
                done ;;
        esac
        if [ -r "/sys/block/$dev/nsid" ]; then
            read -r id < "/sys/block/$dev/nsid" && [[ $id =~ ^[1-9][0-9]*$ ]] && nsid=$id
        fi
        printf '%s %s %s\n' "$group" "$nsid" "$dev"
    done < "$WORKDIR/disks.txt"
}

collect_nvme() {
    local groups
    local -a devices
    groups=$(nvme_namespace_rows | awk '
        {
            if (!($1 in seen)) { seen[$1]=1; groups[++n]=$1 }
            k=$1 SUBSEP $2
            if (listed[k,$3]++) next
            if (!(k in dev)) {
                ids[$1,++count[$1]]=k
                nsid[k]=$2
                dev[k]=$3
            } else if ($3 !~ /c[0-9]+n/ && dev[k] ~ /^nvme[0-9]+c[0-9]+n/) {
                dev[k]=$3 "," dev[k]
            } else dev[k]=dev[k] "," $3
        }
        END {
            for (i=1;i<=n;i++) {
                g=groups[i]
                for (j=1;j<=count[g];j++) {
                    k=ids[g,j]
                    printf "%s%s=%s", (j==1 ? "" : " "), nsid[k], dev[k]
                }
                print ""
            }
        }') || { collection_error disk_nvme_inventory; return; }
    while read -r -a devices; do
        [ "${#devices[@]}" -gt 0 ] || continue
        reset_x
        get_diskinfo_nvme "${devices[@]}"
    done <<< "$groups"
}

# 只有一个 NSID 时才返回该命名空间的容量。精确字节与显示值分开，整盘容量始终优先。
nvme_path_info() {
    awk -F: -v nsid="$1" '
        function size_text(v) {
            if (match(v, /[0-9]+([.][0-9]+)?[[:space:]]*[KMGT]i?B/)) {
                v=substr(v,RSTART,RLENGTH)
                if (v+0>0) return v
            }
            return ""
        }
        function size_bytes(v, f) {
            split(v,f," "); gsub(/,/,"",f[1])
            if (f[1]~/^[0-9]+$/ && f[1]+0>0 && (f[2]=="bytes" || f[2]~/^\[/ || f[2]=="")) return f[1]
            return ""
        }
        function vendor_text(v, key) {
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
            gsub(/\|/, " ", v)
            gsub(/[[:space:]]+/, " ", v)
            key=tolower(v)
            gsub(/[[:space:]._-]/, "", key)
            if (key=="" || key ~ /^(ata|n\/?a|none|null|unknown.*|unspecified|not(available|specified|provided|reported|settable|applicable)|default(string)?|tobefilled(byoem)?|empty|0+|0x[[:xdigit:]]+)$/) return ""
            return v
        }
        {
            label=tolower($1)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", label)
            if (label=="total nvm capacity") total=size_text($2)
            if (nsid!="" && label=="namespace " nsid " size") {split_capacity=1; rank=1}
            else if (nsid!="" && label=="namespace " nsid " capacity") {split_capacity=1; rank=3}
            else if (nsid!="" && label=="namespace " nsid " size/capacity") rank=3
            else if (nsid!="" && label=="user capacity") rank=2
            else rank=0
            if (rank) {
                b=size_bytes($2); s=size_text($2)
                if (rank>=capacity_rank && (b!="" || s!="")) {
                    bytes=b; size=s; capacity_rank=rank
                }
            }
            if (label=="vendor" && vendor=="") vendor=vendor_text($2)
            if (label=="model family" && family=="") family=vendor_text($2)
            if ((label=="pci vendor id" || label=="pci vendor/subsystem id") && pci=="") {
                split(tolower($2),parts," ")
                if (parts[1] ~ /^0x[[:xdigit:]]+$/ && length(parts[1])==6 && parts[1]!="0x0000" && parts[1]!="0xffff")
                    pci=parts[1]
            }
        }
        END {
            print bytes "|" size "|" capacity_rank+0 "|" split_capacity+0 "|" total "|" vendor "|" family "|" pci
        }
    ' <<< "$SMART"
}

# 同一物理设备各入口的健康结论、退出码和读取参数必须取自同一次调用。
# IRCU 仅接收 SN 匹配的结果。1 为不可读，2 为全组 SN 不符，3 为部分不可读且其余不符。
smart_load_best() {
    local scope=$1 dev verdict quality best=-1 best_data best_rc best_serial expected="" actual bytes model vendor
    local order best_order
    local mismatch=0 unreadable=0 conflict=0
    local nsid="" ns_bytes ns_size ns_rank ns_split ns_best_rank=0 total_size family pci vendor_key first_vendor_key=""
    local -a best_args namespace_bytes_by_rank=() namespace_conflict_by_rank=() nvme_path_serials=()
    shift
    if [ "$scope" = ircu ]; then expected=$1; shift; fi
    if [ "$scope" = nvme_total ]; then nsid=$1; shift; fi
    # 身份与容量只在调用方确认的同一组内补齐，健康状态始终取自选中的原始输出。
    SMART_PATH_SN=""; SMART_PATH_MODEL=""; SMART_PATH_BYTES=""; SMART_PATH_VENDOR=""
    NVME_NS_BYTES=""; NVME_NS_SIZE=""; NVME_NS_SPLIT=0
    NVME_TOTAL_SIZE=""; NVME_PATH_FAMILY=""; NVME_PATH_PCI=""; NVME_PATH_CONFLICT=0; NVME_PATH_ALTERNATE_SN=""
    # 同盘其他入口可能返回故障，不能遇到首个 PASSED 就提前结束。
    for dev in "$@"; do
        dev=/dev/${dev#/dev/}
        smart_load "$dev"
        if [ "$scope" != ircu ] && [ "$#" -eq 1 ]; then
            if [ "$scope" = nvme_total ]; then
                IFS='|' read -r NVME_NS_BYTES NVME_NS_SIZE ns_rank NVME_NS_SPLIT \
                    NVME_TOTAL_SIZE SMART_PATH_VENDOR NVME_PATH_FAMILY NVME_PATH_PCI <<< "$(nvme_path_info "$nsid")"
            fi
            return 0
        fi
        actual=$(smart_serial)
        if [[ $dev = /dev/sg[0-9]* && -z $actual ]]; then
            smart_load -d sat "$dev"
            actual=$(smart_serial)
        fi
        is_junk "$actual" && actual=""
        if [ "$scope" = ircu ]; then
            if [ -z "$actual" ]; then unreadable=1; continue; fi
            if [ "$actual" != "$expected" ]; then mismatch=1; continue; fi
            [ "$#" -gt 1 ] || return 0
        fi
        bytes=$(smart_capacity_bytes "$scope")
        if [ "$scope" = nvme_total ] || [ "$scope" = sas ]; then
            model=$(smart_disk_model)
            [ -n "$model" ] || model=$(printf '%s\n' "$SMART" | kv Model)
            is_junk "$model" && model=""
            if [[ -n $actual && -n $SMART_PATH_SN && $actual != "$SMART_PATH_SN" ]] ||
               [[ -n $model && -n $SMART_PATH_MODEL && $model != "$SMART_PATH_MODEL" ]] ||
               [[ -n $bytes && -n $SMART_PATH_BYTES && $bytes != "$SMART_PATH_BYTES" ]]; then
                conflict=1
            fi
            SMART_PATH_SN=${SMART_PATH_SN:-$actual}
            SMART_PATH_MODEL=${SMART_PATH_MODEL:-$model}
            SMART_PATH_BYTES=${SMART_PATH_BYTES:-$bytes}
            if [ "$scope" = nvme_total ]; then
                [ -z "$actual" ] || nvme_path_serials+=("$actual")
                IFS='|' read -r ns_bytes ns_size ns_rank ns_split total_size vendor family pci <<< "$(nvme_path_info "$nsid")"
                if [ -n "$ns_bytes" ]; then
                    if [[ -n ${namespace_bytes_by_rank[ns_rank]} && $ns_bytes != "${namespace_bytes_by_rank[ns_rank]}" ]]; then
                        namespace_conflict_by_rank[ns_rank]=1
                    fi
                    namespace_bytes_by_rank[ns_rank]=$ns_bytes
                fi
                if (( ns_rank > ns_best_rank )); then
                    ns_best_rank=$ns_rank; NVME_NS_BYTES=$ns_bytes; NVME_NS_SIZE=$ns_size
                elif (( ns_rank == ns_best_rank )); then
                    NVME_NS_BYTES=${NVME_NS_BYTES:-$ns_bytes}; NVME_NS_SIZE=${NVME_NS_SIZE:-$ns_size}
                fi
                if (( ns_split )); then NVME_NS_SPLIT=1; fi
                NVME_TOTAL_SIZE=${NVME_TOTAL_SIZE:-$total_size}
                if [ -n "$vendor" ]; then
                    vendor_key=$(printf '%s' "$vendor" | tr '[:lower:]' '[:upper:]')
                    if [[ -n $first_vendor_key && $vendor_key != "$first_vendor_key" ]]; then conflict=1; fi
                    first_vendor_key=${first_vendor_key:-$vendor_key}
                fi
                NVME_PATH_FAMILY=${NVME_PATH_FAMILY:-$family}; NVME_PATH_PCI=${NVME_PATH_PCI:-$pci}
            else
                vendor=$(printf '%s\n' "$SMART" | kv Vendor)
            fi
            if [ -z "$SMART_PATH_VENDOR" ] && ! is_junk "$vendor"; then SMART_PATH_VENDOR=$vendor; fi
        fi
        # 故障优先于通过，通过优先于未知。低三位分别表示 SN、容量、读取成功。
        verdict=$(disk_health_check)
        case "$verdict" in
            FAILED) quality=16 ;;
            PASSED) quality=8 ;;
            *)      quality=0 ;;
        esac
        [ -z "$actual" ] || quality=$((quality + 4))
        [ -z "$bytes" ] || quality=$((quality + 2))
        if [ -n "$SMART" ] && (( (SMART_RC & 7) == 0 )); then quality=$((quality + 1)); fi
        # 同分时按设备名稳定选择，优先使用 NVMe 子系统入口。
        order=0$dev
        [[ $dev =~ ^/dev/nvme[0-9]+c[0-9]+n ]] && order=1$dev
        if (( quality > best )) || { (( quality == best )) && [[ $order < $best_order ]]; }; then
            best_order=$order
            best=$quality; best_args=("${SMART_ARGS[@]}"); best_data=$SMART; best_rc=$SMART_RC; best_serial=$actual
        fi
    done
    if (( best < 0 )); then
        SMART=""; SMART_RC=0; SMART_ARGS=()
        (( mismatch && unreadable )) && return 3
        (( mismatch )) && return 2
        return 1
    fi
    SMART=$best_data; SMART_RC=$best_rc; SMART_ARGS=("${best_args[@]}")
    if [ "${namespace_conflict_by_rank[ns_best_rank]}" = 1 ]; then conflict=1; fi
    if (( conflict )); then
        SMART_PATH_SN=""; SMART_PATH_MODEL=""; SMART_PATH_BYTES=""; SMART_PATH_VENDOR=""
        if [ "$scope" = nvme_total ]; then
            NVME_PATH_CONFLICT=1
            if [ -n "$best_serial" ]; then
                for actual in "${nvme_path_serials[@]}"; do
                    [ "$actual" != "$best_serial" ] || continue
                    if [[ -z $NVME_PATH_ALTERNATE_SN || $actual < $NVME_PATH_ALTERNATE_SN ]]; then
                        NVME_PATH_ALTERNATE_SN=$actual
                    fi
                done
            fi
            IFS='|' read -r NVME_NS_BYTES NVME_NS_SIZE ns_rank NVME_NS_SPLIT \
                NVME_TOTAL_SIZE SMART_PATH_VENDOR NVME_PATH_FAMILY NVME_PATH_PCI <<< "$(nvme_path_info "$nsid")"
        fi
        collection_error "disk_${scope%_total}_identity_conflict"
    fi
    return 0
}

get_diskinfo_nvme() {
    local dev p member bytes total sum=0 details="" complete=1 ns nsid=""
    local namespace_dev namespace_bytes namespace_conflict
    local -a probes=() paths
    # 每个参数是 NSID=路径1,路径2，多个 NSID 时不给命名空间容量兜底。
    if [ "$#" -eq 1 ]; then nsid=${1%%=*}; fi
    for ns in "$@"; do
        IFS=, read -r -a paths <<< "${ns#*=}"
        probes+=("${paths[@]}")
    done
    smart_load_best nvme_total "$nsid" "${probes[@]}"
    dev=${SMART_ARGS[0]##*/}
    check_smart_read
    # 厂商/型号/容量/SN 取法与 nee_get_hwinfo.sh 一致：型号取完整 Model Number，厂商按型号识别
    MOD=$(smart_disk_model)
    [ -z "$MOD" ] && MOD=$(printf '%s\n' "$SMART" | kv Model)
    if is_junk "$MOD"; then MOD=$SMART_PATH_MODEL; fi
    if echo "$MOD" | grep -Eqi "^WUS|^WDS|^WD|Western Digital|WDC"; then
        MFT=WDC
    elif echo "$MOD" | grep -Eqi "CT1000|CT2000|CT960|MTFDDAK|Crucial|Micron"; then
        MFT=Micron
    elif echo "$MOD" | grep -Eqi "INTEL|SSDSC"; then
        MFT=Intel
    elif echo "$MOD" | grep -Eqi "KIOXIA"; then
        MFT=KIOXIA
    elif echo "$MOD" | grep -Eqi "SAMSUNG"; then
        MFT=SAMSUNG
    else
        MFT=${SMART_PATH_VENDOR:-${NVME_PATH_FAMILY:-$NVME_PATH_PCI}}
        MFT=${MFT%%[[:space:]]*}
    fi
    if (( NVME_PATH_CONFLICT )); then
        # 保留选中入口的原始 SN 与故障证据，供人工核对。
        disk_serial nvme unavailable "$(smart_serial)" unavailable "$dev"
        ext sn_raw "$NVME_PATH_ALTERNATE_SN"
    else
        disk_serial nvme smartctl "${SMART_PATH_SN:-$(smart_serial)}" device "$dev"
    fi
    [ ! -n "$MFT" ] && MFT=NULL
    [ ! -n "$MOD" ] && MOD=$dev
    TYPE=SSD
    smart_ext nvme_total
    SIZE=$NVME_TOTAL_SIZE
    X_IFACE=NVMe; X_RPM=0
    p=$(readlink -f /sys/block/$dev/device/device 2>/dev/null); p=${p##*/}
    echo "$p" | grep -Eq '^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-9]$' && X_PCI=$p
    # slot = 物理插槽（PCIe PhySlot）；盘符放 ext_info.dev
    X_SLOT=$(pci_physlot "$X_PCI")
    ext dev "$dev"
    total=${SMART_PATH_BYTES:-$X_DISK_BYTES}
    if [ "$#" -eq 1 ] && [ -z "$total$SIZE" ]; then
        total=$NVME_NS_BYTES
        SIZE=$NVME_NS_SIZE
        if (( NVME_NS_SPLIT )); then collection_error disk_nvme_total_missing; fi
    fi
    if [ "${#probes[@]}" -gt 1 ] || [ -z "$total$SIZE" ]; then
        # 同一 NSID 的不同入口必须有一致的块容量。身份冲突时只读 SMART 选中的入口。
        for ns in "$@"; do
            IFS=, read -r -a paths <<< "${ns#*=}"
            namespace_dev=""; namespace_bytes=""; namespace_conflict=0
            for member in "${paths[@]}"; do
                if (( NVME_PATH_CONFLICT )) && [ "$member" != "$dev" ]; then continue; fi
                namespace_dev=${namespace_dev:-$member}
                bytes=$(blk_bytes "$member")
                [[ $bytes =~ ^[1-9][0-9]*$ ]] || continue
                if [ -z "$namespace_bytes" ]; then
                    namespace_dev=$member; namespace_bytes=$bytes
                elif [ "$bytes" != "$namespace_bytes" ]; then
                    namespace_conflict=1
                fi
            done
            if (( namespace_conflict )); then
                collection_error disk_nvme_namespace_capacity_conflict
                namespace_bytes=""
            fi
            if [ -n "$namespace_bytes" ]; then
                sum=$((sum + namespace_bytes))
            else
                complete=0
            fi
            if [ -n "$namespace_dev" ]; then details="${details:+$details,}$namespace_dev${namespace_bytes:+=$namespace_bytes}"; fi
        done
        if [ "$#" -gt 1 ]; then ext nvme_namespaces "$details"; fi
        if [ -z "$total$SIZE" ]; then
            [ "$complete" = 1 ] && total=$sum
            [ "$#" -eq 1 ] || collection_error disk_nvme_total_missing
        fi
    fi
    disk_capacity smart "$SIZE" "$total"
    disk_emit
}

# eMMC/SD（ARM 边缘设备）
mmc_vendor() {
    case "$1" in
        0x000015) echo Samsung ;; 0x000090) echo SK_hynix ;; 0x000013|0x0000fe) echo Micron ;;
        0x000045) echo SanDisk ;; 0x000011) echo Toshiba ;; 0x000070) echo Kingston ;;
        0x000088|0x0000d6) echo Foresee ;; 0x00009b) echo YMTC ;; "") echo NULL ;; *) echo "$1" ;;
    esac
}
get_diskinfo_emmc() {
    local dev=$1 d=/sys/block/$1/device v
    MFT=$(mmc_vendor "$(cat $d/manfid 2>/dev/null)")
    MOD=$(cat $d/name 2>/dev/null); [ -z "$MOD" ] && MOD=NULL
    SN=$(cat $d/serial 2>/dev/null) || collection_error disk_mmc_serial
    disk_serial mmc sysfs "$SN" device "$dev"
    disk_capacity block "" "$(blk_bytes "$dev")"
    v=$(cat $d/type 2>/dev/null)
    [ "$v" = SD ] && TYPE=SD || TYPE=eMMC
    X_IFACE=${v:-MMC}; X_RPM=0; X_SLOT=$dev
    X_FW=$(cat $d/fwrev 2>/dev/null || cat $d/firmware_version 2>/dev/null)
    # life_time: 0x01=已用0-10% ... 0x0a=90-100% 0x0b=超出寿命
    v=$(awk '{a=$1; b=$2; print (b>a?b:a)}' $d/life_time 2>/dev/null)
    if [ -n "$v" ]; then
        v=$((v)); [ "$v" -gt 0 ] && { X_LIFE=$(( (11 - v) * 10 )); [ "$X_LIFE" -lt 0 ] && X_LIFE=0; }
    fi
    v=$(cat $d/pre_eol_info 2>/dev/null)
    case "$v" in 0x01) X_HEALTH=PASSED ;; 0x02) X_HEALTH=PASSED; ext pre_eol warning ;; 0x03) X_HEALTH=FAILED ;; esac
    ext oemid "$(cat $d/oemid 2>/dev/null)"
    ext manfid "$(cat $d/manfid 2>/dev/null)"
    ext date "$(cat $d/date 2>/dev/null)"
    disk_emit
}

get_diskinfo_vm() {
    local dev=$1
    # 厂商为云厂商；型号取虚拟磁盘自身型号（如 QEMU HARDDISK），virtio-blk 没有型号时为 NULL
    MFT=$VM_MFT
    MOD=$(lsblk -dn -o MODEL /dev/$dev 2>/dev/null | trim); is_junk "$MOD" && MOD=NULL
    disk_capacity block "" "$(blk_bytes "$dev")"
    SN=$dev
    ext method vm_lsblk; ext sn_src device
    # 系统盘：旧规则 vda，或根分区 / 实际所在的盘（兼容 virtio-scsi 的 sda、LVM 等）
    if [ -z "${ROOT_DISKS+x}" ]; then
        ROOT_DISKS=" $(lsblk -nso NAME,TYPE "$(findmnt -no SOURCE / 2>/dev/null)" 2>/dev/null | awk '$2=="disk"{gsub(/[^A-Za-z0-9]/,"",$1); print $1}' | tr '\n' ' ')"
    fi
    if [ "$dev" == "vda" ] || [[ "$ROOT_DISKS" == *" $dev "* ]]; then
        TYPE=sysdisk
    else
        TYPE=datadisk
    fi
    # 虚拟机磁盘字段（与 nee_get_hwinfo.sh 一致）：接口 VIRTIO，尺寸/转速 VIRTUAL，健康度 UNKNOWN
    X_IFACE=VIRTIO
    case "$(scsi_driver_of $dev)" in vmw_pvscsi) X_IFACE=PVSCSI ;; ata_piix|ahci) X_IFACE=SATA ;; esac
    X_FORM=VIRTUAL; X_RPM=VIRTUAL
    X_SLOT=$dev
    ext serial "$(lsblk -dn -o SERIAL /dev/$dev 2>/dev/null | trim)"
    ext rotational "$(cat /sys/block/$dev/queue/rotational 2>/dev/null)"
    DISK_COUNT=$((DISK_COUNT + 1)); DISK_CAPS="$DISK_CAPS $X_CAP"
    emit Disk "$MFT" "$SN" "$MOD" "$TYPE" "$SIZE"
}

# SMART 和 lsblk 的字节数优先。MegaCLI、IRCU 把二进制容量标作 TB/GB/MB。
# 规格与汇总都从同一个未舍入的数计算，不能从两位小数的 TB 反推 GB。
disk_capacity() {
    local source=$1 raw=$2 bytes=$3
    read -r SIZE X_CAP <<EOF
$(LC_ALL=C awk -v source="$source" -v raw="$raw" -v bytes="$bytes" 'BEGIN {
    if (bytes ~ /^[0-9]+$/ && bytes+0 > 0) {
        gb = bytes/1e9
    } else {
        raw = toupper(raw)
        gsub(/[[:space:]]/, "", raw)
        if (raw !~ /^[0-9]+([.][0-9]+)?[KMGT]I?B?$/) {print "NULL"; exit}
        step = (source == "raid" || raw ~ /IB$/) ? 1024 : 1000
        match(raw, /[KMGT]/)
        gb = (raw+0) * step^index("KMGT", substr(raw,RSTART,1)) / 1e9
    }
    if (gb <= 0) {print "NULL"; exit}
    if (gb >= 1000) printf "%.2fTB ", gb/1000
    else if (gb >= 1) printf "%.0fGB ", gb
    else printf "%.0fMB ", gb*1000
    printf "%.0f\n", int(gb+0.5)
}')
EOF
}

# MegaRAID 卡下的物理盘
collect_megaraid() {
    local controllers=$1 cnt=0 ad enc slot did pdtype raw inq media fwstate merr pfail fwlvl line dev t d
    local rc=0 mode method=megacli conflict
    local host_map_error=0
    local -a MR_HOSTS
    if [ ! -x "$MEGACLI" ]; then
        if ! tool_available MegaCli64 && [ "$DRY_RUN" -eq 0 ]; then
            run_installer install_megacli
        fi
        if tool_available MegaCli64; then MEGACLI=$(command -v MegaCli64); fi
    fi
    # megaraid_sas 驱动对应的 SCSI host，用于 smartctl -d megaraid,N /dev/bus/<host>
    MR_HOSTS=( $(scsi_hosts_for_driver megaraid_sas) )
    local MR_DEV=""
    [ -n "${MR_HOSTS[0]}" ] && MR_DEV=/dev/bus/${MR_HOSTS[0]}
    # MegaCli 的 Adapter # 是控制器编号，不保证与 Linux host 编号相同。
    # 只有单控制器时才能安全复用原来的设备路径。多控制器禁止猜测，
    # 否则同一个 Device Id 可能从另一张卡读到并错误覆盖 SN。
    if (( controllers > 1 || ${#MR_HOSTS[@]} != 1 )); then
        host_map_error=1
        collection_error disk_megaraid_host_map
    fi

    if [ -x "$MEGACLI" ]; then
        if printf '%s\n' "$pci" | grep -i 'MegaRAID SAS 1078' | grep -qi Dell; then
            method=megacli_1078
        fi
        # 1078 优先枚举所有物理盘。旧卡无可用 -PDList 输出时才回退到逻辑盘成员，
        # 避免重复计盘，也避免用成员清单覆盖 -PDList 已读到的故障或部分结果。
        for mode in -PDList -LdPdInfo; do
            $TO "$MEGACLI" "$mode" -aALL -NoLog 2>/dev/null | awk '
                function out(    did) {
                    if (!has) return
                    did=F["device id"]
                    state=tolower(F["firmware state"])
                    if (did!="" || F["inquiry data"]!="" || F["predictive failure count"]+0>0 || state !~ /missing|empty/) {
                        if (did!="" || F["inquiry data"]!="" || state!="" || F["predictive failure count"]+0>0) usable=1
                        rows[++n]=ad "|" F["enclosure device id"] "|" F["slot number"] "|" did "|" F["pd type"] \
                            "|" F["raw size"] "|" F["inquiry data"] "|" F["media type"] "|" F["firmware state"] \
                            "|" F["media error count"] "|" F["predictive failure count"] "|" F["device firmware level"]
                        key[n]=(ad+0) ":" (did+0)
                        if (did ~ /^[0-9]+$/) seen[key[n]]++
                        bad[n]=conflict
                    }
                    has=conflict=0; split("",F)
                }
                /^[ \t]*Adapter[ \t]+#?[ \t]*[0-9]+/ {
                    out(); ad=$0; sub(/^[ \t]*Adapter[ \t]+#?[ \t]*/,"",ad); sub(/[^0-9].*/,"",ad); next
                }
                /^[ \t]*PD[ \t]*:[ \t]*[0-9]+[ \t]+Information/ { out(); next }
                {
                    i=index($0,":"); if (!i) next
                    k=tolower(substr($0,1,i-1)); v=substr($0,i+1)
                    gsub(/^[[:space:]]+|[[:space:]]+$/,"",k); gsub(/^[[:space:]]+|[[:space:]]+$/,"",v); gsub(/\|/," ",v)
                    if (k=="enclosure device id" || (k=="slot number" && k in F)) out()
                    if (k=="enclosure device id" || k=="slot number" || k=="device id") has=1
                    if (!has) next
                    if (k=="device id" && k in F && F[k]!=v) conflict=1
                    if (!(k in F) || (k=="firmware state" && tolower(v) ~ /failed|offline|bad/) ||
                        (k=="predictive failure count" && v+0>F[k]+0)) F[k]=v
                }
                END {
                    out()
                    if (!usable) exit
                    for (i=1;i<=n;i++) print rows[i] "|" (bad[i] || seen[key[i]]>1 ? 1 : 0)
                }' > "$WORKDIR/mega_pd.txt"
            rc=$(( PIPESTATUS[0] | PIPESTATUS[1] ))
            if [ "$method" != megacli_1078 ] || [ -s "$WORKDIR/mega_pd.txt" ]; then break; fi
        done
        while IFS='|' read -r -u 3 ad enc slot did pdtype raw inq media fwstate merr pfail fwlvl conflict; do
            if [ -z "$did$inq$fwstate$pfail" ] && [ -z "$slot" ]; then
                collection_error disk_megacli_record
                continue
            fi
            if [ -z "$enc" ] || ! [[ "$slot" =~ ^[0-9]+$ ]]; then
                collection_error disk_megacli_record
            fi
            reset_x
            # 拼成与旧版本相同格式的行，沿用原有的厂商/型号/SN 解析逻辑
            line=$(echo "PD Type: $pdtype,Raw Size: $raw,Inquiry Data: $inq,Media Type: $media" | tr -s " ")
            dev=$MR_DEV
            if [ "$host_map_error" -eq 1 ]; then
                # 无法映射到该控制器时不能误用第一块卡上的同号盘。
                dev=""
            elif [ "${ad:-0}" != 0 ]; then
                dev=""
                collection_error disk_megaraid_host_map
            fi
            SMART=""; SMART_ARGS=(); SMART_RC=0
            # 槽位号只用于展示。缺失、矛盾或重复的 Device Id 无法唯一定位 SMART。
            if [ "$conflict" = 1 ] || ! [[ "$did" =~ ^[0-9]{1,3}$ ]] || (( 10#$did > 255 )); then
                collection_error disk_megacli_record
            elif [ -n "$dev" ]; then
                smart_load -d "megaraid,$did" "$dev"
                check_smart_read
            elif [ -z "$inq" ]; then
                collection_error disk_megacli_record
            fi
            smart_ext
            [ -z "$X_IFACE" ] && X_IFACE=$pdtype
            [ -z "$X_FW" ] && X_FW=$fwlvl
            # 控制器明确报错时不能被 SMART PASSED 覆盖。
            case "$(printf '%s' "$fwstate" | tr 'a-z' 'A-Z')" in
                *FAILED*|*OFFLINE*|*MISSING*|*BAD*) X_HEALTH=FAILED ;;
            esac
            [[ "$pfail" =~ ^[0-9]+$ && ! "$pfail" =~ ^0+$ ]] && X_HEALTH=FAILED
            X_SLOT="${enc:+$enc:}$slot"
            ext raid_adapter "$ad"; ext device_id "$did"; ext fw_state "$fwstate"
            disk_counter media_error_count me "$merr"
            disk_counter predictive_failure pf "$pfail"
            get_diskinfo_mega "$line" "$inq" "$method"
            cnt=$((cnt + 1))
        done 3< "$WORKDIR/mega_pd.txt"
    fi
    # MegaCli 不可用或不支持新卡（如 9460/9560、PERC H755）时，用 smartctl --scan 兜底
    if [ $cnt -eq 0 ]; then
        local scan_rc=0
        $TO smartctl --scan-open > $WORKDIR/smart_scan.txt 2>/dev/null || scan_rc=$?
        while read -r -u 3 d _ t _; do
            case "$t" in *megaraid,*) ;; *) continue ;; esac
            reset_x; X_SLOT=${t#*+}
            get_diskinfo_smartctl "${t#*+}" "$d" -d "$t"
            cnt=$((cnt + 1))
        done 3< $WORKDIR/smart_scan.txt
        if (( cnt == 0 )); then
            # 命令成功但没有可解析盘记录同样是不完整采集，不能静默当作空卡。
            collection_error disk_megaraid
        elif (( scan_rc != 0 )); then
            collection_error disk_megaraid_scan
        fi
    elif [ "$rc" -ne 0 ] || [ "$mode" = -LdPdInfo ]; then
        # 逻辑盘成员清单不能证明未配置的物理盘也已覆盖。
        collection_error disk_megacli_partial
    fi
    [ $cnt -gt 0 ] && HANDLED_DRIVERS="$HANDLED_DRIVERS megaraid_sas"
}

# 候选表按“设备 SN”排列。精确比较保留序列号中的空格和前导零。
ircu_sn_candidates() {
    IRCU_LOOKUP_SN="$1" awk '
    BEGIN {s=ENVIRON["IRCU_LOOKUP_SN"]}
    NF>=2 {
        device=$1
        sub(/^[[:space:]]*[^[:space:]]+[[:space:]]+/, "")
        sub(/[[:space:]]+$/, "")
        serial=$0
        if (("x" serial) == ("x" s)) print "exact", device
        else if (length(serial)>=6 && (index(serial,s) || index(s,serial))) print "partial", device
    }'
}

# sysfs 的 WWID 和终端设备 SAS 地址分别与 IRCU 的 GUID、SAS Address 对照。
ircu_block_ids() {
    local dev=${1##*/} path wwid="" sas="" class=block
    [[ $dev = sg[0-9]* ]] && class=scsi_generic
    local device="/sys/class/$class/$dev/device"
    if [ -r "$device/wwid" ]; then
        read -r wwid < "$device/wwid"
    fi
    path=$(readlink -f "$device" 2>/dev/null)
    if [[ "$path" =~ /(end_device-[^/]+)/ ]]; then
        local endpoint="/sys/class/sas_device/${BASH_REMATCH[1]}"
        if [ -r "$endpoint/sas_address" ]; then
            read -r sas < "$endpoint/sas_address"
        elif [ -r "$endpoint/device/sas_address" ]; then
            read -r sas < "$endpoint/device/sas_address"
        fi
    fi
    printf '%s|%s\n' "$wwid" "$sas"
}

# 普通枚举和 SG 别名补读使用相同的物理设备过滤条件。
ircu_physical_block() {
    [[ $1 =~ ^sd[a-z]+$ ]] || return 1
    case "$2" in mpt2sas|mpt3sas|"") ;; *) return 1 ;; esac
    ! is_raid_volume "$1"
}

ircu_block_inventory() {
    local row dev serial driver bytes
    lsblk -dn -o NAME,SERIAL 2>/dev/null | while IFS= read -r row; do
        read -r dev _ <<< "$row"
        # 仅考虑能走普通 SCSI 采集的真实磁盘，不让命名空间、分区映射或 loop 抢占候选。
        [[ $dev =~ ^sd[a-z]+$ ]] || continue
        driver=$(scsi_driver_of "$dev")
        ircu_physical_block "$dev" "$driver" || continue
        serial=$(printf '%s\n' "${row#*"$dev"}" | trim)
        is_junk "$serial" && serial=""
        bytes=""
        if [ -z "$driver" ]; then bytes=$(blk_bytes "$dev"); fi
        printf '%s|%s|%s|%s|%s\n' "$dev" "${serial//|/ }" "$(ircu_block_ids "$dev")" "$driver" "$bytes"
    done
    (( PIPESTATUS[0] == 0 && PIPESTATUS[1] == 0 ))
}

# 盘位匹配和 SG 补读共用标识规则。加前缀强制按字符串比较长数字，排除填充值。
ircu_awk() {
    local program=$1
    shift
    awk -F'|' '
        function id(s) {
            s=tolower(s)
            sub(/^(naa\.|eui\.|0x)/, "", s)
            gsub(/[[:space:]:-]/, "", s)
            return s ~ /^[0-9a-f]+$/ && s !~ /^(0+|f+)$/ && (length(s)==16 || length(s)==32) ? "x" s : ""
        }
        function ports(s,    v,n,j,p,out) {
            n=split(s,v,",")
            for (j=1;j<=n;j++) {
                p=id(v[j])
                if (p!="") out=out (out!="" ? "," : "") p
            }
            return out
        }
        function has_port(a,b) {return b!="" && index("," a ",", "," b ",")>0}
        function conflicts(g,a,w,b) {
            return (g!="" && w!="" && g!=w) || (a!="" && b!="" && !has_port(a,b))
        }
        function known(s) {
            s=tolower(s)
            gsub(/[[:space:]._-]/, "", s)
            return s!="" && s!="unknown" && s!="null" && s!="none" && s !~ /^(0x)?0+$/
        }
        function physical_key(    g) {
            g=id($10)
            if (g=="" || !known($9) || $2=="" || $3!~/^[0-9]+$/) return ""
            return g SUBSEP ("x" $9) SUBSEP $2 SUBSEP $3 SUBSEP $5
        }
    '"$program" "$@"
}

# 先查唯一的控制器记录，再分配读取入口。第七列是候选组，原始 WWID 和 SAS 地址始终保留。
# 只有原始 WWID 缺失时，才允许唯一端口推断 GUID。缺 SAS 地址时仍可用唯一的 WWID 核对 SN。
ircu_path_candidates() {
    local records="$WORKDIR/ircu_records.txt"
    [ -s "$records" ] || records=/dev/null
    ircu_block_inventory | ircu_awk '
        FILENAME==ARGV[1] {
            a=id($13); g=id($10); k=physical_key()
            if (k=="") k="row" FNR
            if (known($9)) serial[k]=$9
            if (g!="") {
                if (g in guid_owner && guid_owner[g]!=k) unsafe_guid[g]=1
                guid_owner[g]=k
            }
            if (a!="") {
                if (a in owner && owner[a]!=k) unsafe[a]=1
                owner[a]=k; disk[a]=g; port[g,a]=1
            }
            next
        }
        $1!="" && !seen[$1]++ {
            row[++n]=$0; w=id($3); a=address[n]=id($4)
            group[n]=w
            by_port=(a in owner && !unsafe[a]) ? owner[a] : ""
            by_guid=(w in guid_owner && !unsafe_guid[w]) ? guid_owner[w] : ""
            if (by_port!="") {
                g=disk[a]
                if (w!="" && g!="" && w!=g) {reject[n]=1; next}
                if (w=="" && g!="" && !unsafe_guid[g]) {group[n]=g; inferred[g]=1}
            }
            k=(by_port!="" ? by_port : by_guid)
            expected[n]=serial[k]
            if (group[n]!="") count[group[n]]++
        }
        END {
            for (j=1;j<=n;j++) {
                g=group[j]; a=address[j]
                if (inferred[g] && a!="" && (!port[g,a] || unsafe[a])) reject[j]=1
                # 没有控制器记录时，也要在去重前检查同 WWID 各入口的真实 SN。
                check=(expected[j]!="" || count[g]>1) ? "verify" : ""
                if (count[g]>1 && expected[j]!="" && a!="" && !(a in owner)) check="peer"
                print row[j] "|" g "|" expected[j] "|" (reject[j] ? "separate" : "") "|" check
            }
        }' "$records" -
    (( PIPESTATUS[0] == 0 && PIPESTATUS[1] == 0 ))
}

# 预读结果保留到本批结束。先核验全部路径，再生成槽位计划，避免先标记覆盖后丢掉独立故障盘。
ircu_prepare_blocks() {
    local dev serial wwid addr driver bytes group expected flag check actual rc
    ircu_path_candidates > "$WORKDIR/ircu_candidates.txt" || collection_error disk_ircu_coverage
    while IFS='|' read -r -u 3 dev serial wwid addr driver bytes group expected flag check; do
        if [ -z "$flag" ] && [ -n "$check" ]; then
            smart_load "/dev/$dev"
            if ! printf '%s\n%s' "$SMART_RC" "$SMART" > "$WORKDIR/ircu_$dev.smart"; then
                rm -f "$WORKDIR/ircu_$dev.smart"
                collection_error disk_ircu_coverage
            fi
            actual=$(smart_serial)
            if ! is_junk "$actual"; then
                serial=${actual//|/ }
                if [ -n "$expected" ] && [ "$actual" != "$expected" ]; then
                    flag=separate
                elif [ "$check" = peer ]; then
                    # 另一端口没有控制器记录。只有完整 SMART SN 相同才可作为已确认物理盘的备用入口。
                    flag=peer
                fi
            elif [ -n "$expected" ] && [ "$serial" != "$expected" ]; then
                # 读取失败时截短值不能拆散已确认的设备，保留原始读取失败供后续 SG 补读。
                if [[ "$expected" == *"$serial"* ]]; then
                    serial=""
                else
                    flag=separate
                fi
            fi
        fi
        if [ "$flag" = separate ]; then
            group=""
            collection_error disk_ircu_id_conflict
        fi
        printf '%s|%s|%s|%s|%s|%s|%s|%s\n' "$dev" "$serial" "$wwid" "$addr" "$driver" "$bytes" "$group" "$flag"
    done 3< "$WORKDIR/ircu_candidates.txt" > "$WORKDIR/ircu_verified.txt"
    awk -F'|' '
        {
            row[++n]=$1 "|" $2 "|" $3 "|" $4 "|" $5 "|" $6
            dev[n]=$1; sn[n]=$2; w=wwid[n]=$7; flag[n]=$8
            if (w!="" && $2!="") {
                if (w in serial && serial[w]!=("x" $2)) collision[w]=conflict=1
                serial[w]="x" $2
            }
        }
        END {
            # 同一 WWID 出现多个 SN 时，只在已知的同 SN 路径内合并。缺 SN 的路径各自保留。
            for (j=1; j<=n; j++) {
                w=wwid[j]
                if (collision[w]) w=(sn[j]!="" ? w SUBSEP sn[j] : "")
                key[j]=w
                if (w!="") paths[w]=paths[w] (paths[w]!="" ? " " : "") dev[j]
            }
            for (j=1; j<=n; j++)
                print row[j] "|" (key[j]!="" ? paths[key[j]] : dev[j]) "|" flag[j]
            if (conflict) exit 10
        }' "$WORKDIR/ircu_verified.txt" > "$WORKDIR/ircu_blocks.txt"
    rc=$?
    case "$rc" in
        0) ;;
        10) collection_error disk_sas_identity_conflict ;;
        *) collection_error disk_ircu_coverage ;;
    esac
}

# 一行输出一个盘位：匹配方式、可读路径、去重覆盖的盘符、原始 IRCU 字段。
# 设备身份按组匹配，SAS 地址按路径核对。
ircu_disk_plan() {
    ircu_awk '
        FILENAME==ARGV[1] {
            if ($8=="separate") next
            dev[++nb]=$1; bsn[nb]=$2; bg[nb]=id($3); ba[nb]=id($4); driver[nb]=$5; bytes[nb]=$6
            peer[nb]=($8=="peer")
            k=group[nb]=($7!="" ? $7 : $1)
            if (!seen[k]++) keys[++ng]=k
            if (known($2)) group_sn[k]=$2
            next
        }
        {
            # 控制器编号和端口地址属于路径。只合并有效 GUID、SN、机框槽位及容量一致的记录。
            g=id($10)
            key=physical_key()
            merge=(key!="")
            if (merge && key in physical) {
                i=physical[key]
            } else {
                i=++nr
                if (merge) physical[key]=i
                record[i]=$0; rsn[i]=$9; rg[i]=g
                slots["x" $9]++
            }
            # 工具各自从 0 编号。同一工具保留旧数字列表，混合工具时附带工具名。
            if (!controller[i,$14,$1]++) {
                if (tool[i]!="" && tool[i]!=$14) mixed[i]=1
                tool[i]=$14
                ctrls[i]=ctrls[i] (ctrls[i]!="" ? "," : "") $1
                qualified[i]=qualified[i] (qualified[i]!="" ? "," : "") $14 ":" $1
            }
            if (id($13)!="" && !port_seen[i,id($13)]++) addr[i]=addr[i] (addr[i]!="" ? "," : "") $13
            if ($4~/FLD|Failed|MIS|Missing/) failed[i]=$4
            # 驱动不可读时，只有控制器扇区数和 MiB 同时吻合才用容量佐证。
            if (split($5,size,"/")==2 && size[1]+0>0 && size[2]+0>0) {
                for (sector=512;sector<=4096;sector*=8)
                    if (int(size[2]*sector/1048576)==size[1]+0) capacity[i]=size[2]*sector
            }
        }
        END {
            OFS="|"
            for (i=1; i<=nr; i++) {
                $0=record[i]
                if (failed[i]!="") $4=failed[i]
                $13=addr[i]; $14=(mixed[i] ? qualified[i] : ctrls[i])
                record[i]=$0; ra[i]=ports(addr[i])
            }
            for (i=1; i<=nr; i++) for (j=1; j<=nb; j++) {
                k=group[j]
                same=known(rsn[i]) && ("x" rsn[i])==("x" bsn[j])
                if (conflicts(rg[i],ra[i],bg[j],ba[j])) {
                    # 未在 IRCU 列出的另一端口不能自行认领槽位。只有同组其他路径确认归属后才读它。
                    if (peer[j] && same && rg[i]!="" && rg[i]==bg[j]) {
                        usable[i,k]=usable[i,k] (usable[i,k]!="" ? " " : "") dev[j]
                    }
                    if (same || (known(rsn[i]) && length(bsn[j])>=6 && (index(bsn[j],rsn[i]) || index(rsn[i],bsn[j])))) conflict[i]=1
                    continue
                }
                linked=(rg[i]!="" && rg[i]==bg[j]) || has_port(ra[i],ba[j])
                if (!linked && !same && index(k," ")==0) continue
                usable[i,k]=usable[i,k] (usable[i,k]!="" ? " " : "") dev[j]
                if (linked) {
                    if (!matched[i,k]++) {strong[i]=k; sc[i]++; owners[k]++}
                }
                if (same) {
                    if (!equal[i,k]++) {exact[i]=k; ec[i]++}
                    if (driver[j]!="" || (capacity[i]>0 && bytes[j]+0==capacity[i])) links[i,k]=1
                }
            }
            for (i=1; i<=nr; i++) {
                if (sc[i]==1 && owners[strong[i]]==1) {
                    k=strong[i]
                    mode=known(rsn[i]) && known(group_sn[k]) && ("x" rsn[i])!=("x" group_sn[k]) ? "conflict" : "strong"
                    print mode "|" usable[i,k] "|" k "|" record[i]
                } else if (sc[i]==0 && slots["x" rsn[i]]==1 && ec[i]==1 && owners[exact[i]]==0) {
                    k=exact[i]
                    mode=links[i,k] ? "exact" : "exact_unknown"
                    print mode "|" usable[i,k] "|" k "|" record[i]
                } else if (sc[i]==0 && slots["x" rsn[i]]==1 && ec[i]>1) {
                    candidates=""; n=0
                    for (j=1; j<=ng; j++) {
                        k=keys[j]
                        if (links[i,k] && owners[k]==0) {candidates=candidates " " usable[i,k]; n++}
                    }
                    if (n==ec[i]) print "verify||" candidates "|" record[i]
                    else print "ambiguous|||" record[i]
                } else if (sc[i] || ec[i] || conflict[i] || (known(rsn[i]) && slots["x" rsn[i]]>1)) {
                    covered=""
                    # 多个矛盾盘位共同指向同一物理盘时保留盘位告警，普通枚举不再追加该盘。
                    if (sc[i]==1 && owners[strong[i]]>1) covered=" " strong[i]
                    if (ec[i]<=slots["x" rsn[i]]) {
                        for (j=1; j<=ng; j++) {
                            k=keys[j]
                            if (links[i,k] && owners[k]==0) covered=covered " " k
                        }
                    }
                    print "ambiguous||" covered "|" record[i]
                } else {
                    print "unmatched|||" record[i]
                }
            }
        }' "$WORKDIR/ircu_blocks.txt" "$WORKDIR/ircu_records.txt"
}

# 对应逻辑卷的 SG 不能参与候选或补读。没有块设备别名的物理成员盘仍可通过 SG 读取。
ircu_physical_sg() {
    local block
    for block in $1; do
        ircu_physical_block "$block" "$(scsi_driver_of "$block")" || return 1
    done
    return 0
}

# 按 SN 找 /dev/sgN（RAID 成员盘不暴露盘符时使用），结果缓存
sg_by_sn() {
    [ -z "$1" ] && return 0
    local g s
    if [ ! -f "$WORKDIR/sg_map.txt" ]; then
        for g in /dev/sg*; do
            [ -e "$g" ] || continue
            ircu_physical_sg "$(ircu_sg_block "$g")" || continue
            s=$(SMART=$($TO smartctl -i "$g" 2>/dev/null); smart_serial)
            [ -z "$s" ] && s=$(SMART=$($TO smartctl -i -d sat "$g" 2>/dev/null); smart_serial)
            [ -n "$s" ] && printf '%s %s\n' "$g" "$s"
        done > "$WORKDIR/sg_map.txt"
    fi
    ircu_sn_candidates "$1" < "$WORKDIR/sg_map.txt"
}

# SG 与块设备是同一路径时，记录内核确认的别名。
ircu_sg_block() {
    local path
    for path in "/sys/class/scsi_generic/${1##*/}/device/block/"*; do
        [ -e "$path" ] && printf '%s\n' "${path##*/}"
    done
}

# 将块设备别名还原为物理盘的完整路径组。不把无法证明同盘的多个别名合并。
ircu_path_group() {
    awk -F'|' -v names="$*" '
        {paths[$1]=($7!="" ? $7 : $1)}
        END {
            n=split(names,v," ")
            for (i=1; i<=n; i++) {
                k=(v[i] in paths ? paths[v[i]] : v[i])
                if (group!="" && group!=k) exit 1
                group=k
            }
            print group
        }' "$WORKDIR/ircu_blocks.txt"
}

ircu_accept_smart() {
    check_smart_read
    ext dev "$1"
    if [ -n "$2" ]; then
        handled_disks+=" $2"
        if [[ $2 == *" "* ]]; then ext sas_paths "${2// /,}"; fi
    elif [[ "$1" = /dev/sg[0-9]* ]]; then
        local block
        for block in $(ircu_sg_block "$1"); do handled_disks+=" $block"; done
    else
        handled_disks+=" $1"
    fi
}

# 每组只读通过路径校验的入口，去重时则覆盖该组全部盘符。没有设备证据时各自独立。
ircu_candidate_groups() {
    local dev aliases group key
    for dev in "$@"; do
        aliases=$dev
        if [[ $dev = /dev/sg[0-9]* ]]; then aliases=$(ircu_sg_block "$dev" | tr '\n' ' '); fi
        if [ -n "$aliases" ]; then
            group=$(ircu_path_group $aliases) || { echo invalid; break; }
            key=$group
        else
            group=""
            key=$(ircu_block_ids "$dev" | ircu_awk '{print id($1)}')
            key=${key:-$dev}
        fi
        printf '%s|%s|%s\n' "$key" "$group" "$dev"
    done | awk -F'|' '
        NF!=3 {invalid=1; exit}
        !seen[$3]++ {
            if (!($1 in members)) {order[++n]=$1; paths[$1]=$2}
            members[$1]=members[$1] (members[$1]!="" ? " " : "") $3
        }
        END {
            if (invalid) exit 1
            for (i=1;i<=n;i++) {k=order[i]; print paths[k] "|" members[k]}
        }'
}

# 逐组验证同 SN 候选。组内可换路径，组间必须唯一，不能排除的其他盘仍按歧义处理。
ircu_verify_candidates() {
    local sn=$1 devices=$2 group members groups selected="" data rc status source
    local -a args
    groups=$(ircu_candidate_groups $devices) || groups=""
    while IFS='|' read -r group members; do
        [ -n "$members" ] || continue
        smart_load_best ircu "$sn" $members
        status=$?
        [ "$status" = 2 ] && continue
        if [ "$status" != 0 ] || [ -n "$source" ]; then source=""; break; fi
        selected=$group; data=$SMART; rc=$SMART_RC; args=("${SMART_ARGS[@]}")
        source=${args[${#args[@]}-1]}
        [[ $source == /dev/sg* ]] || source=${source##*/}
    done <<< "$groups"
    if [ -n "$source" ] && ! is_junk "$sn"; then
        SMART=$data; SMART_RC=$rc; SMART_ARGS=("${args[@]}")
        ircu_accept_smart "$source" "$selected"
        return 0
    else
        SMART=""; SMART_ARGS=(); SMART_RC=0
        collection_error disk_ircu_sn_mismatch
        return 1
    fi
}

# 对 SG 本身和内核确认的块设备别名同时检查。即使 lsblk 没有 SN，也不能绕过已知冲突。
ircu_paths_compatible() {
    local guid=$1 sas=$2 path
    shift 2
    {
        printf '%s|%s\n' "$guid" "$sas"
        # 热插拔期间 sysfs 可能消失。保留初次枚举时已知的反证，再检查当前路径。
        if [ -s "$WORKDIR/ircu_blocks.txt" ]; then
            awk -F'|' -v names=" $* " 'index(names," " $1 " ") {print $3 "|" $4 "|" $8}' "$WORKDIR/ircu_blocks.txt"
        fi
        for path in "$@"; do ircu_block_ids "$path"; done
    } | ircu_awk '
        NR==1 {g=id($1); a=ports($2); next}
        $3=="separate" {exit 1}
        {
            w=id($1)
            if (conflicts(g,a,w,id($2))) exit 1
            if (g=="") g=w
        }'
}

read_ircu_smart() {
    local association=$1 paths=$2 sn=$3 guid=$4 sas=$5 covered=$6
    local mode candidate block aliases tried="" mismatch=0 status
    local sg_group="" groups="" members partial_data="" partial_rc partial_dev
    local -a sg_exact=() partial=() entries=()
    SMART=""; SMART_ARGS=(); SMART_RC=0
    [ "$association" = ambiguous ] && return 0
    if [ "$association" = conflict ] || is_junk "$sn"; then
        [ -z "$paths" ] || collection_error disk_ircu_sn_mismatch
        return 0
    fi
    if [ -n "$paths" ]; then
        smart_load_best ircu "$sn" $paths
        status=$?
        if [ "$status" = 0 ]; then
            if [ "$(disk_health_check)" != UNKNOWN ]; then
                ircu_accept_smart "${SMART_ARGS[0]##*/}" "$covered"
                return 0
            fi
            # 同盘其他入口也不能给出健康结论时，保留已核实的原始读取结果。
            partial_dev=${SMART_ARGS[0]}; partial_data=$SMART; partial_rc=$SMART_RC
        elif [ "$status" -ge 2 ]; then
            mismatch=1
        fi
    fi

    # 先过滤归属不符的 SG，再判断是否存在多个无法区分的精确候选。
    while read -r mode candidate; do
        [[ "$candidate" = /dev/sg[0-9]* ]] || continue
        aliases=$(ircu_sg_block "$candidate" | tr '\n' ' ')
        ircu_physical_sg "$aliases" || continue
        if [ -n "$paths" ] && [ -z "$aliases" ]; then continue; fi
        for block in $aliases; do
            if [ -n "$paths" ]; then
                [[ " $paths " == *" $block "* ]] || continue 2
            else
                [[ " $ircu_reserved $handled_disks " != *" $block "* ]] || continue 2
            fi
        done
        if ! ircu_paths_compatible "$guid" "$sas" "$candidate" $aliases; then
            collection_error disk_ircu_id_conflict
            continue
        fi
        if [ "$mode" = exact ]; then sg_exact+=("$candidate"); else partial+=("$candidate"); fi
    done < <(sg_by_sn "$sn")

    # 已确认的盘位只能补读同设备的 SG。未确认的盘位不能抢占其他槽预留的设备。
    if [ "${#sg_exact[@]}" -gt 0 ]; then
        groups=$(ircu_candidate_groups "${sg_exact[@]}") || groups=""
    fi
    if [ "${#sg_exact[@]}" -gt 0 ] && [[ -z $groups || $groups == *$'\n'* ]]; then
        collection_error disk_ircu_sn_mismatch
    else
        if [ -n "$groups" ]; then
            IFS='|' read -r sg_group members <<< "$groups"
            read -r -a entries <<< "$members"
            # 唯一 SG 组确认了设备归属。即使 lsblk 的 SN 不完整，也尝试同盘块设备；
            # 每个入口仍需通过标识检查和完整 SMART SN 校验。
            if [ -z "$paths" ]; then
                for block in $sg_group; do
                    [[ " $ircu_reserved $handled_disks " != *" $block "* ]] || continue
                    ircu_physical_block "$block" "$(scsi_driver_of "$block")" || continue
                    if ircu_paths_compatible "$guid" "$sas" "$block"; then
                        entries+=("$block")
                    else
                        collection_error disk_ircu_id_conflict
                    fi
                done
            fi
            smart_load_best ircu "$sn" "${entries[@]}"
            status=$?
            if [ "$status" = 0 ]; then
                candidate=${SMART_ARGS[${#SMART_ARGS[@]}-1]}
                [[ $candidate = /dev/sg* ]] || candidate=${candidate##*/}
                ircu_accept_smart "$candidate" "${covered:-$sg_group}"
                return 0
            fi
            if [ "$status" = 1 ] && [ -z "$paths" ] && [ -n "$sg_group" ]; then
                # 组内所有可信入口都不可读，仍保留去重结果。
                handled_disks+=" $sg_group"
                [[ $sg_group == *" "* ]] && ext sas_paths "${sg_group// /,}"
                collection_error disk_smartctl
                return 0
            fi
            tried=sg
            [ "$status" -lt 2 ] || mismatch=1
        fi
        if [ -z "$paths" ]; then
            while read -r mode candidate; do
                [ "$mode" = partial ] || continue
                [[ " $ircu_reserved $handled_disks " != *" $candidate "* ]] || continue
                if ircu_paths_compatible "$guid" "$sas" "$candidate"; then
                    partial+=("$candidate")
                else
                    collection_error disk_ircu_id_conflict
                fi
            done < <(awk -F'|' '$5!="" {print $1, $2}' "$WORKDIR/ircu_blocks.txt" | ircu_sn_candidates "$sn")
        fi
        if [ "${#partial[@]}" -gt 0 ]; then
            ircu_verify_candidates "$sn" "${partial[*]}" && return 0
        fi
    fi
    if [ -n "$partial_data" ]; then
        SMART=$partial_data; SMART_RC=$partial_rc; SMART_ARGS=("$partial_dev")
        ircu_accept_smart "${partial_dev##*/}" "$covered"
        return 0
    fi
    SMART=""; SMART_ARGS=(); SMART_RC=0
    if [[ "$association" = exact || "$association" = strong ]] && [ "$mismatch" = 0 ]; then
        handled_disks+=" $covered"
        collection_error disk_smartctl
    elif [ -n "$paths$tried" ]; then
        collection_error disk_ircu_sn_mismatch
    fi
}

# LSI SAS2/SAS3 HBA(IT/IR) 下的物理盘。先收集控制器记录，再确定各槽的设备归属。
list_ircu_disks() {
    local tool=$1 url=$2 c
    local expected=$3 controller_count=0
    [ "$expected" -gt 0 ] || return 0
    if ! tool_available "$tool" && [ "$DRY_RUN" -eq 0 ]; then
        run_installer install_ircu "$tool" "$url"
    fi
    tool_available "$tool" || { collection_error disk_ircu_missing; return 0; }
    local ctrls listing
    listing=$($TO $tool LIST 2>/dev/null) || collection_error disk_ircu_list
    ctrls=$(echo "$listing" | awk '$1 ~ /^[0-9]+$/ && NF>3 && !seen[$1]++ {print $1}')
    if [ -z "$ctrls" ]; then
        collection_error disk_ircu_list
        ctrls=0
    fi
    for c in $ctrls; do
        controller_count=$((controller_count + 1))
        $TO $tool $c DISPLAY 2>/dev/null | awk -v controller="$c" '
            function out() { if(hd) print controller "|" F["Enclosure #"] "|" F["Slot #"] "|" F["State"] "|" F["Size (in MB)/(in sectors)"] "|" F["Manufacturer"] "|" F["Model Number"] "|" F["Firmware Revision"] "|" F["Serial No"] "|" F["GUID"] "|" F["Protocol"] "|" F["Drive Type"] "|" F["SAS Address"]; hd=0; split("",F) }
            /^[ \t]*Device is a/ { out(); hd = ($0 ~ /Hard disk/); next }
            /information/ { out(); next }
            hd { i=index($0,":"); if(!i) next; k=substr($0,1,i-1); v=substr($0,i+1);
                 gsub(/^[ \t]+|[ \t]+$/,"",k); gsub(/^[ \t]+|[ \t]+$/,"",v); gsub(/\|/," ",v); F[k]=v }
            END { out() }' > "$WORKDIR/ircu_controller.txt"
        (( PIPESTATUS[0] == 0 && PIPESTATUS[1] == 0 )) || collection_error disk_ircu_display
        awk -F'|' -v tool="$tool" '($7 $9 $10 $13)=="" {invalid=1; next} { print $0 "|" tool; found=1 }
            END {exit (!found)*2+invalid}' "$WORKDIR/ircu_controller.txt" >> "$WORKDIR/ircu_records.txt"
        local rc=$?
        (( rc & 1 )) && collection_error disk_ircu_record
        (( rc & 2 )) && collection_error disk_ircu_empty
    done
    [ "$controller_count" -lt "$expected" ] && collection_error disk_ircu_coverage
}

collect_ircu() {
    local association paths covered c enc slot state size mft mod fw sn guid proto dtype sas ctrls
    : > "$WORKDIR/ircu_records.txt"
    while [ "$#" -ge 3 ]; do
        list_ircu_disks "$1" "$2" "$3"
        shift 3
    done
    ircu_prepare_blocks
    [ -s "$WORKDIR/ircu_records.txt" ] || return 0
    local plan ircu_reserved
    plan=$(ircu_disk_plan) || { collection_error disk_ircu_coverage; return; }
    [ -n "$plan" ] || { collection_error disk_ircu_empty; return; }
    ircu_reserved=$(awk -F'|' '{printf "%s %s ", $2, $3}' <<< "$plan")
    while IFS='|' read -r -u 3 association paths covered c enc slot state size mft mod fw sn guid proto dtype sas ctrls; do
        reset_x
        # 强标识已双向确认归属，缺 SN 或 SN 冲突只影响 SMART 采信，不再重复枚举。
        case "$association" in
            strong|conflict) handled_disks+=" $covered" ;;
            ambiguous) handled_disks+=" $covered"; collection_error disk_ircu_sn_mismatch ;;
        esac
        if [ "$association" = verify ]; then
            ircu_verify_candidates "$sn" "$covered"
        else
            read_ircu_smart "$association" "$paths" "$sn" "$guid" "$sas" "$covered"
        fi
        if [[ -z $SMART && -n $paths && $covered == *" "* ]]; then ext sas_paths "${covered// /,}"; fi
        smart_ext
        [ -z "$X_IFACE" ] && X_IFACE=$proto
        [ -z "$X_FW" ] && X_FW=$fw
        case "$state" in *FLD*|*Failed*|*MIS*|*Missing*) X_HEALTH=FAILED ;; esac
        X_SLOT="${enc}:${slot}"
        ext controller "$c"; ext state "$state"; ext guid "$guid"
        [[ $ctrls == *,* ]] && ext controllers "$ctrls"
        get_diskinfo_sas "$size" "$mft" "$mod" "$sn" "$dtype"
    done 3<<< "$plan"
}

# HP Smart Array (hpsa)
collect_cciss() {
    local expected=$1 base d i miss cnt host hosts="" controller_count=0
    for d in $(cat $WORKDIR/disks.txt); do
        [ "$(scsi_driver_of "$d")" = hpsa ] || continue
        host=$(scsi_host_of "$d")
        [ -n "$host" ] || continue
        case " $hosts " in *" $host "*) continue ;; esac
        hosts="$hosts $host"
        controller_count=$((controller_count + 1))
        base=/dev/$d; miss=0; cnt=0
        for i in $(seq 0 63); do
            smart_load -d cciss,$i "$base"
            if ! sm -qiE '^(Serial|Device Model:|Product:)'; then
                if (( SMART_RC & 7 )) && ! sm -qiE 'No (such )?device|does not exist|out of range'; then
                    collection_error disk_cciss_read
                fi
                miss=$((miss + 1)); [ $miss -ge 8 ] && break; continue
            fi
            miss=0; reset_x; X_SLOT=cciss,$i
            get_diskinfo_smartctl "cciss,$i"
            cnt=$((cnt + 1))
        done
        [ "$cnt" -eq 0 ] && collection_error disk_cciss_empty
    done
    if [ "$controller_count" -lt "$expected" ]; then
        collection_error disk_cciss_base
    else
        HANDLED_DRIVERS="$HANDLED_DRIVERS hpsa"
    fi
}

# RAID 卡之外的盘（板载 SATA 系统盘、HBA 直通盘、无 RAID 卡机器上的盘）
collect_remaining_disks() {
    local dev drv paths member
    for dev in $(grep -Ev '^(nvme|mmcblk)' $WORKDIR/disks.txt); do
        case " $handled_disks " in *" $dev "*) continue ;; esac
        drv=$(scsi_driver_of $dev)
        if [ -n "$drv" ] && echo " $HANDLED_DRIVERS " | grep -q " $drv "; then continue; fi
        is_raid_volume $dev && continue
        if [[ $drv = mpt2sas || $drv = mpt3sas ]] && [ ! -f "$WORKDIR/ircu_blocks.txt" ]; then
            ircu_prepare_blocks
        fi
        paths=""
        if [ -s "$WORKDIR/ircu_blocks.txt" ]; then
            paths=$(awk -F'|' -v d="$dev" '$1==d {print $7; exit}' "$WORKDIR/ircu_blocks.txt")
        fi
        reset_x
        if [[ "$paths" == *" "* ]]; then
            for member in $paths; do
                [[ " $handled_disks " == *" $member "* ]] && continue 2
            done
            handled_disks+=" $paths"
            ext sas_paths "${paths// /,}"
            smart_load_best sas $paths
            emit_smartctl_disk "${SMART_ARGS[0]##*/}" smartctl device \
                "$SMART_PATH_SN" "$SMART_PATH_MODEL" "$SMART_PATH_BYTES" "$SMART_PATH_VENDOR"
        else
            get_diskinfo_smartctl "$dev"
        fi
    done
}

get_diskinfo() {
    local dev pci mega sas2 sas3 smart_array handled_disks=""
    # 获取系统能识别到的磁盘（排除光驱/loop/zram/软RAID/eMMC 的 boot、rpmb 分区等）
    lsblk -dn -o NAME,TYPE 2>/dev/null | awk '$2=="disk"{print $1}' \
        | grep -Ev '^(sr|fd|loop|zram|ram|nbd|rbd|drbd|dm-|md)|boot[0-9]+$|rpmb$' | sort -u > $WORKDIR/disks.txt
    (( PIPESTATUS[0] == 0 && PIPESTATUS[1] == 0 && PIPESTATUS[2] <= 1 && PIPESTATUS[3] == 0 )) || collection_error disk_lsblk
    collect_nvme
    for dev in $(grep '^mmcblk' $WORKDIR/disks.txt); do reset_x; get_diskinfo_emmc $dev; done

    pci=$(lspci -m 2>/dev/null) || collection_error disk_lspci
    mega=$(printf '%s\n' "$pci" | grep -ic MegaRAID)
    sas2=$(printf '%s\n' "$pci" | grep -iv MegaRAID | grep -i lsi | grep -ic SAS-2)
    sas3=$(printf '%s\n' "$pci" | grep -iv MegaRAID | grep -i lsi | grep -ic SAS-3)
    smart_array=$(printf '%s\n' "$pci" | grep -ic "Smart Array")
    if (( mega + sas2 + sas3 + smart_array == 0 )) &&
        { [ "$MACHINE_TYPE" = vm ] || echo "$pci" | grep -iE "sas|raid|sata|scsi" | grep -qEi "QEMU|Virtual|Virtio"; }; then
        for dev in $(grep -Ev '^(nvme|mmcblk)' $WORKDIR/disks.txt); do reset_x; get_diskinfo_vm $dev; done
        return 0
    fi
    # 同机的每类控制器各自枚举，数量用于发现工具漏识别的控制器。
    [ "$mega" -gt 0 ] && collect_megaraid "$mega"
    if (( sas2 + sas3 > 0 )); then
        collect_ircu sas2ircu http://thunder:xunlei@apt.sandai.net/initos/down/sas/sas2ircu "$sas2" \
            sas3ircu http://thunder:xunlei@apt.sandai.net/initos/down/sas/sas3ircu "$sas3"
    fi
    [ "$smart_array" -gt 0 ] && collect_cciss "$smart_array"
    collect_remaining_disks
}

#################### 主机 ####################
#获取物理主机信息（放在最后执行，附带整机汇总信息）
get_hostinfo() {
    reset_x
    MFT=$(vendor_short "$SYS_MFT"); MFT=${MFT:-NULL}
    # 整机仅使用系统级标识，主板和机箱各自保留独立 SN。
    MOD=$SYS_MOD
    is_junk "$MOD" && [ -r /proc/device-tree/model ] && MOD=$(tr -d '\0' < /proc/device-tree/model | trim)
    MOD=$(nz "$MOD" NULL)
    SN=$HOST_SN
    ext sn_src "$HOST_SN_SOURCE"
    # U 数对照表的 key 是下划线格式（如 RH2288_V3），仅查表时转换
    SIZE=${SERVER[$(printf '%s\n' "$MOD" | sed -E 's/[[:space:]]+/_/g')]}
    if [ -z "$SIZE" ]; then
        # SMBIOS 2.7+ 机箱信息带高度，如 "2 U"
        SIZE=$(command -v dmidecode >/dev/null 2>&1 && dmidecode -t 3 2>/dev/null | kv "Height" |
            sed -nE 's/^([1-9][0-9]*)[[:space:]]*[Uu]$/\1U/p')
    fi
    [ -z "$SIZE" ] && SIZE=NULL
    TYPE=NULL
    host_summary_ext
    emit Host "$MFT" "$SN" "$MOD" "$TYPE" "$SIZE"
}
get_vm_hostinfo() {
    reset_x
    MFT=$VM_MFT; MOD=$VM_MOD
    SN=$HOST_SN
    if [ -z "$SN" ] && ! is_junk "$SYS_SN"; then
        SN=$SYS_SN
        ext sn_src system_sn
    else
        ext sn_src "$HOST_SN_SOURCE"
    fi
    cpu=$(lscpu | grep -i "^CPU(s):" | awk '{print $2}')
    # 内存取实际可用内存（旧规则取 dmidecode 的 Maximum Capacity，是虚拟主板最大支持容量，不是实际内存）
    mem=$(awk '/^MemTotal/{printf "%d", $2/1024/1024+0.5}' /proc/meminfo)
    TYPE=NULL
    SIZE=${cpu}C${mem}G
    host_summary_ext
    emit Host "$MFT" "$SN" "$MOD" "$TYPE" "$SIZE"
}
# 整机信息/汇总写入 ext_info
host_summary_ext() {
    local v disk_total
    if [ "$MACHINE_TYPE" = physical ]; then host_label_fru; fi
    disk_total=$(echo "$DISK_CAPS" | awk '{s=0; for(i=1;i<=NF;i++) s+=$i; if(s>0) printf "%d", s+0.5}')
    ext sys_manufacturer "$SYS_MFT"
    ext sys_product "$SYS_MOD"
    ext image_type "$IMAGE_TYPE"
    v=$(dmi system-uuid product_uuid); is_junk "$v" || ext uuid "$v"
    v=$(dmi system-version product_version); is_junk "$v" || ext product_version "$v"
    v=$(dmi system-sku-number product_sku); is_junk "$v" || ext sku "$v"
    v=$(dmi system-family product_family); is_junk "$v" || ext family "$v"
    v=$(dmi chassis-type chassis_type); is_junk "$v" || ext chassis_type "$v"
    v=$(dmi chassis-serial-number chassis_serial); is_junk "$v" || ext chassis_sn "$v"
    v=$(dmi chassis-asset-tag chassis_asset_tag); is_junk "$v" || ext asset_tag "$v"
    ext bios_version "$(dmi bios-version bios_version)"
    # 原 BIOS 类型的信息并入 Host（启动方式见 boot_mode）
    ext bios_vendor "$BIOS_VENDOR"
    ext bios_release_date "$BIOS_DATE"
    ext bios_revision "$BIOS_REVISION"
    ext bios_firmware_revision "$BIOS_FW_REVISION"
    ext cpu_model "$CPU_MODEL"
    ext cpu_sockets "$CPU_SOCKETS"
    ext cpu_cores "$CPU_CORES"
    ext cpu_threads "$CPU_TOTAL"
    ext mem_total_gb "$(awk '/^MemTotal/{printf "%d", $2/1024/1024+0.5}' /proc/meminfo)"
    ext mem_installed_gb "$MEM_INSTALLED_GB"
    ext mem_slots "$MEM_SLOTS"
    ext mem_slots_used "$MEM_SLOTS_USED"
    # 控制器补读结束后仍没有 Disk 行，无法确认是否确实无盘。ndisk 保留行数，
    # category_fields 根据磁盘错误标记 unknown 并省略 catn.Disk。
    if [[ $DISK_COUNT == 0 && ,$COLLECTION_ERRORS != *,disk_* ]]; then
        collection_error disk_inventory
    fi
    ext disk_count "$DISK_COUNT"
    ext disk_total_gb "$disk_total"
    ext gpu_count "${CNT[GPU]}"
    ext psu_count "${CNT[PSU]}"
    ext optic_count "${CNT[Optic]}"
    ext aoc_count "${CNT[AOC]}"
    ext dac_count "${CNT[DAC]}"
    ext os "$OS_NAME"
    # 原 OS 类型的信息并入 Host
    ext os_id "$OS_ID"
    ext os_version_id "$OS_VERSION_ID"
    ext arch "$(uname -m)"
    ext machine_id "$OS_MACHINE_ID"
    ext virt "$OS_VIRT"
}

#################### CPU ####################
# 仅比较可辨认的服务器处理器型号。品牌前缀、主频、核数和缺失的代次不构成反证。
cpu_model_conflict() {
    printf '%s\n' "$@" | LC_ALL=C awk '
        {
            m=toupper($0)
            sub(/@.*/, "", m)
            sub(/[0-9]+[- ]+CORE.*/, "", m)
            gsub(/[0-9.]+[[:space:]]*[GM]HZ/, "", m)
            gsub(/\((R|TM)\)|INTEL|XEON|CPU|AMD|EPYC|PROCESSOR|PLATINUM|GOLD|SILVER|BRONZE|[-_[:space:]]/, "", m)
            # Xeon E5410、E5-2682 v4、Platinum 8269CY、EPYC 7B13 等。保留型号字母后缀。
            prefix=""
            if (m ~ /^[ELXW][1-9][0-9][0-9][0-9]$/) prefix=substr(m,1,1)
            else if (m ~ /^E[357][1-9][0-9][0-9][0-9][A-Z]*(V[1-9])?$/) prefix=substr(m,1,2)
            else if (m !~ /^[1-9][0-9A-Z][0-9][0-9][A-Z]*(V[1-9])?$/) next
            if (prefix!="") {
                if (series && series != prefix) conflict=1
                series=prefix; m=substr(m,length(prefix)+1)
            }
            if (match(m, /V[1-9]$/)) {
                if (rev && rev != substr(m,RSTART)) conflict=1
                rev=substr(m,RSTART); m=substr(m,1,RSTART-1)
            }
            if (model && model != m) conflict=1
            model=m
        }
        END { exit !conflict }'
}

get_cpuinfo() {
    reset_x
    local lc v cpu_sockets spec=""
    lc=$(lscpu 2>/dev/null)
    # 厂商：Vendor ID（GenuineIntel / AuthenticAMD）转成厂商名，原值记 ext_info.vid
    MFT=$(vendor_short "$(echo "$lc" | kv "Vendor ID")"); MFT=${MFT:-NULL}
    ext vendor_id "$(echo "$lc" | kv "Vendor ID")"
    MOD=$(echo "$lc" | kv "Model name")
    [ -z "$MOD" ] && MOD=$(grep -i "model name" /proc/cpuinfo | head -1 | cut -d: -f2- | trim)
    cpu_sockets=$(echo "$lc" | kv "Socket(s)")
    [[ $cpu_sockets =~ ^[1-9][0-9]*$ ]] || cpu_sockets=""
    CPU_TOTAL=$(echo "$lc" | kv "CPU(s)")
    [ "$CPU_TOTAL" -gt 0 ] 2>/dev/null || CPU_TOTAL=$(grep -c '^processor' /proc/cpuinfo)
    SN=NULL
    # CPU 按整机汇总。只有单路可用一条 SN 标识，多路按 DMI 插槽记录。
    local cpu_status cpu_slot cpu_sn cpu_version cpu_pn cpu_sn_src cpu_n=0 serials="" source=unavailable
    if [ "$MACHINE_TYPE" = physical ]; then
        local cpu_dmi uncertain=0 versions=()
        cpu_dmi=$(dmi_blocks 4 "Status" "Socket Designation" "Serial Number" "Version" "Part Number") || uncertain=1
        while IFS='|' read -r cpu_status cpu_slot cpu_sn cpu_version cpu_pn; do
            case "$cpu_status" in
                Populated*) ;; # 包括 Disabled By BIOS，实装数可能多于系统可见数。
                Unpopulated*|"Not Populated"*) continue ;;
                *) uncertain=1; continue ;;
            esac
            cpu_n=$((cpu_n + 1))
            if is_junk "$cpu_sn"; then
                cpu_sn=UNKNOWN
                cpu_sn_src=unavailable
            else
                cpu_sn_src=dmi_serial
                serials+="${serials:+,}${cpu_slot:-$cpu_n}=$cpu_sn"
                SN=$cpu_sn
            fi
            # 已安装顺序与物理槽名分开。DMI 4 的序列值不代表封装刻字，缺型号不套用整机型号。
            # dmi_blocks 已替换字段内的竖线，依次记录槽名、Version、SN、SN 来源、Part Number。
            # 槽名允许从 0 开始编号。
            if ! [[ $cpu_slot =~ ^[0-9]+$ ]] && is_junk "$cpu_slot"; then cpu_slot=UNKNOWN; fi
            is_junk "$cpu_version" && cpu_version=UNKNOWN
            versions+=("$cpu_version")
            is_junk "$cpu_pn" && cpu_pn=UNKNOWN
            ext "socket_$cpu_n" "$cpu_slot|$cpu_version|$cpu_sn|$cpu_sn_src|$cpu_pn"
        done <<< "$cpu_dmi"
        if (( cpu_n > 0 )); then
            if [ -z "$cpu_sockets" ]; then
                cpu_sockets=$cpu_n
                (( uncertain == 0 )) || collection_error cpu_inventory
            elif (( cpu_n > cpu_sockets || (cpu_n < cpu_sockets && !uncertain) )); then
                collection_error cpu_sockets_conflict
            fi
            cpu_model_conflict "$MOD" "${versions[@]}" && collection_error cpu_model_conflict
        fi
        if [ "$cpu_sockets" = 1 ] && [ "$cpu_n" = 1 ] && [ -n "$serials" ]; then
            source=dmi_serial
        else
            SN=NULL
            if [ -n "$serials" ]; then
                ext socket_serials "$serials"
                source=per_socket
            fi
        fi
    elif [ -z "$cpu_sockets" ]; then
        cpu_sockets=$(dmi_blocks 4 "Status" | grep -ci '^Populated')
        [ "$cpu_sockets" -gt 0 ] 2>/dev/null || cpu_sockets=""
    fi
    ext sn_src "$source"
    v=$(echo "$lc" | kv "Core(s) per socket"); [ "$v" -gt 0 ] 2>/dev/null || v=$(echo "$lc" | kv "Core(s) per cluster")
    CPU_CORES=""
    if [[ $v =~ ^[1-9][0-9]*$ ]] && [ -n "$cpu_sockets" ]; then
        CPU_CORES=$((v * cpu_sockets))
    fi
    CPU_SOCKETS=$cpu_sockets; CPU_MODEL=$MOD
    X_FW=$(grep -m1 '^microcode' /proc/cpuinfo 2>/dev/null | awk -F: '{print $2}' | trim)
    ext cps "$v"
    ext tpc "$(echo "$lc" | kv "Thread(s) per core")"
    ext total_cores "$CPU_CORES"
    ext total_threads "$CPU_TOTAL"
    ext architecture "$(echo "$lc" | kv "Architecture")"
    ext base_speed "$(dmi_blocks 4 "Current Speed" | grep -Eo '^[0-9]+ MHz' | head -1)"
    ext virtualization "$(echo "$lc" | kv "Virtualization")"
    # 线程数不能代替物理核数，无法读取时留空。
    if [ "$v" -gt 0 ] 2>/dev/null; then
        spec="${v}C"
    fi
    emit CPU "$MFT" "$SN" "$MOD" "${cpu_sockets:+${cpu_sockets}P}" "$spec"
}

#################### 内存 ####################
get_memoryinfo() {
    local size loc bank type tdetail speed cms ccs mft sn pn rank ff volt asset source
    MEM_SLOTS=0; MEM_SLOTS_USED=0; MEM_INSTALLED_GB=0
    dmi_blocks 17 "Size" "Locator" "Bank Locator" "Type" "Type Detail" "Speed" "Configured Memory Speed" \
        "Configured Clock Speed" "Manufacturer" "Serial Number" "Part Number" "Rank" "Form Factor" \
        "Configured Voltage" "Asset Tag" > "$WORKDIR/mem.txt" || collection_error memory_dmi
    while IFS='|' read -r -u 3 size loc bank type tdetail speed cms ccs mft sn pn rank ff volt asset; do
        MEM_SLOTS=$((MEM_SLOTS + 1))
        case "$size" in
            "No Module Installed"|"Not Installed"|"No DIMM"|0|0\ *) continue ;;
            [0-9]*) ;;
            *) collection_error memory_size; continue ;;
        esac
        reset_x
        SIZE=$(echo "$size" | tr -d ' ')
        if echo $SIZE | egrep -qi "MB"; then
            SIZE=$(echo $SIZE | awk -F "M|m" '{print int($1/1024)"GB"}')
        elif echo $SIZE | egrep -qi "GB"; then
            SIZE=$(echo $SIZE | awk -F "G|g" '{print int($1)"GB"}')
        elif echo $SIZE | egrep -qi "TB"; then
            SIZE=$(echo $SIZE | awk -F "T|t" '{print int($1*1024)"GB"}')
        fi
        TYPE=$(echo "$type" | trim)
        # 部分 BIOS 只报 DRAM/Other，按电压推断代次：DDR3 1.5/1.35V，DDR4 1.2V，DDR5 1.1V
        case "$TYPE" in
            DRAM|Other|Unknown|"<OUTOFSPEC>"|"")
                ext type_raw "$type"
                case "$(num "$volt")" in
                    1.2) TYPE=DDR4 ;; 1.1) TYPE=DDR5 ;; 1.5|1.35|1.25) TYPE=DDR3 ;;
                esac ;;
        esac
        MFT=$(vendor_short "$mft"); MFT=${MFT:-NULL}
        SN=$(echo "$sn" | trim)
        MOD=$(nz "$(printf '%s\n' "$pn" | trim)" NULL)
        # 仅使用与美光官方 SPD 的 MODULE PART NUMBER 逐项核过的目录 PN。
        case "$MFT:$MOD" in
        Micron:72ASS8G72LZ-2G6D2|Micron:18ASF2G72PZ-2G3B1|Micron:36ASF4G72PZ-2G6D1|Micron:36ASF2G72PZ-2G1A2|\
        Micron:36ASF4G72PZ-2G3B1|Micron:72ASS8G72LZ-2G6B2|Micron:72ASS8G72LZ-2G3B2)
            ext label_pn "MTA$MOD"
            ext label_pn_src micron_spd
            ;;
        esac
        if is_junk "$SN"; then
            SN=""; source=unavailable
        else
            source=dmi_serial
        fi
        ext sn_src "$source"
        # 普通内存 ids 继承 ss，汇总记录显式标记 aggregate。
        # 格式与 nee_get_hwinfo.sh 一致：去空格保留单位（2133MT/s、2133MHz），纯数字补 MHz
        X_MEMFREQ=$(echo "$speed" | tr -d "[:space:]"); is_junk "$X_MEMFREQ" && X_MEMFREQ=""
        [[ "$X_MEMFREQ" =~ ^[0-9]+$ ]] && X_MEMFREQ="${X_MEMFREQ}MHz"
        X_SLOT=$loc
        X_CAP=${SIZE%GB}
        MEM_SLOTS_USED=$((MEM_SLOTS_USED + 1))
        [ "${X_CAP%%.*}" -ge 0 ] 2>/dev/null && MEM_INSTALLED_GB=$((MEM_INSTALLED_GB + ${X_CAP%%.*}))
        ext bank_locator "$bank"
        ext type_detail "$tdetail"
        ext cfg_speed "$(num "${cms:-$ccs}")"
        ext rank "$rank"
        ext form_factor "$ff"
        ext voltage "$volt"
        is_junk "$asset" || ext asset_tag "$asset"
        emit Memory "$MFT" "$SN" "$MOD" "$TYPE" "$SIZE"
    done 3< $WORKDIR/mem.txt
    # 取不到内存条信息（ARM 板载内存/无 dmidecode）时，按总内存上报一条
    if [ "$MEM_SLOTS_USED" -eq 0 ]; then
        reset_x
        SIZE=$(awk '/^MemTotal/{printf "%d", $2/1024/1024+0.5}' /proc/meminfo)
        X_CAP=$SIZE; X_SLOT=onboard
        ext source meminfo
        ext aggregate true
        ext sn_src unavailable
        ext id_src aggregate
        emit Memory NULL "" NULL NULL "${SIZE}GB"
    fi
}

# 整机、网卡和电源共用一次只读 FRU。读取失败不采信残缺的设备块。
load_label_fru() {
    [ "$MACHINE_TYPE" = physical ] && [ "$FRU_LOADED" != 1 ] || return 0
    FRU_LOADED=1
    FRU_DUMP=""; FRU_SYSTEM=""; FRU_NETWORK=""
    has_ipmi || return 0
    local TO="$TO" line
    TO=${TO/% 60/ 10}
    # 个别 FRU 不可读时 ipmitool 可能非零退出。仅保留有下一块边界的完整输出给原电源回退逻辑。
    FRU_DUMP=$($TO ipmitool fru print 2>/dev/null) || {
        FRU_DUMP=$(awk '/^FRU Device Description/ { printf "%s", block; block="" } { block=block $0 "\n" }' <<< "$FRU_DUMP")
        return 0
    }
    while IFS= read -r line; do
        case "$line" in
            host\|*) FRU_SYSTEM=${line#*|} ;;
            nic\|*) FRU_NETWORK+="${line#*|}"$'\n' ;;
        esac
    done < <(awk '
        function pick(k,alt) { return length(f[k]) ? f[k] : f[alt] }
        function flush(   board) {
            if (toupper(desc) ~ /^BUILTIN FRU DEVICE *\(ID 0\)$/) {
                # 不能把主板料号当作整机料号。
                print "host|" f["Product Manufacturer"] "|" f["Product Name"] "|" f["Product Part Number"] "|" f["Product Serial"]
            } else {
                board=toupper(desc " " f["Board Product"] " " f["Product Name"])
                if (board ~ /(^|[^A-Z])(NDC|RNDC|NIC|LOM|NETWORK|ETHERNET|CONNECTX|BC11NHBA|BC11ETHA|SM380)([^A-Z]|$)/)
                    print "nic|" desc "|" pick("Board Mfg","Product Manufacturer") "|" pick("Board Product","Product Name") "|" pick("Board Part Number","Product Part Number") "|" pick("Board Serial","Product Serial")
            }
            split("",f)
        }
        {
            i=index($0,":"); if (!i) next
            key=substr($0,1,i-1); val=substr($0,i+1)
            gsub(/^[ \t]+|[ \t]+$/,"",key); gsub(/^[ \t]+|[ \t]+$/,"",val)
            gsub(/[|[:cntrl:]]/," ",val)
            if (key=="FRU Device Description") { flush(); desc=val } else f[key]=val
        }
        END { flush() }' <<< "$FRU_DUMP")
    local serial=${FRU_SYSTEM##*|}
    if ! is_junk "$serial" && ! is_junk "$HOST_SN" &&
       [ "$(printf '%s' "${serial//[[:space:]]/}" | tr 'a-z' 'A-Z')" != \
         "$(printf '%s' "${HOST_SN//[[:space:]]/}" | tr 'a-z' 'A-Z')" ]; then
        # partial 单独不能拦住逐盘验收。保留两份 SN，禁止将此批归到任一实物自动验收。
        HOST_SN_SOURCE=unavailable
        collection_error host_sn_conflict
    fi
}

host_label_fru() {
    local brand model pn serial line n=0
    if [ -n "$FRU_SYSTEM" ]; then
        IFS='|' read -r brand model pn serial <<< "$FRU_SYSTEM"
        is_junk "$brand" || ext fru_vendor "$brand"
        is_junk "$model" || ext fru_model "$model"
        is_junk "$pn" || ext fru_pn "$pn"
        if ! is_junk "$serial"; then
            ext fru_sn "$serial"
            case ",$COLLECTION_ERRORS," in *,host_sn_conflict,*) ext fru_sn_conflict true ;; esac
        fi
    fi
    # 独立列出 FRU 证据，不能按输出顺序指派给网口。
    while IFS= read -r line; do
        [ -n "$line" ] || continue
        n=$((n+1))
        ext "nic_fru_$n" "$line"
    done <<< "$FRU_NETWORK"
}

#################### 网卡 ####################
# 宿主机的 SR-IOV 虚拟功能不代表物理网口或模块。虚拟机仍按来宾可见接口采集。
is_physical_vf() {
    [ "$MACHINE_TYPE" = physical ] && [ -L "/sys/class/net/$1/device/physfn" ]
}

list_nics() {
    local n
    if [ "$MACHINE_TYPE" = physical ]; then
        # 接口名可任意修改。纯软件接口没有设备归属，不能参与板卡计数或模块探测。
        for n in /sys/class/net/*; do
            [ -e "$n/device" ] || continue
            printf '%s\n' "${n##*/}"
        done | sort -u
        return
    fi
    { ls /sys/class/net/ | grep -E "eth|ens|em|enp|eno|p[0-9]+p[0-9]+" | grep -Ev ":|\.|veth"
      for n in /sys/class/net/*; do [ -e $n/device ] && echo ${n##*/}; done
    } | grep -Ev '^(lo|veth|docker|virbr|br-|tun|tap|bond|team|vnet|cali|flannel|cni|kube|dummy|macvlan|ppp|wg)' \
      | grep -Ev ':|\.' | sort -u
}

# 读网卡 PCI VPD（网卡标签上的 SN/PN），设置 VPD_SN VPD_PN VPD_EC VPD_MN VPD_NAME；多口网卡各端口共用同一份 VPD
nic_vpd() {
    VPD_SN=""; VPD_PN=""; VPD_EC=""; VPD_MN=""; VPD_NAME=""; VPD_V0=""; VPD_REJECTED=""
    [ -n "$1" ] || return 0
    local k v
    while IFS='|' read -r k v; do
        case "$k" in SN) VPD_SN=$v ;; PN) VPD_PN=$v ;; EC) VPD_EC=$v ;; MN) VPD_MN=$v ;; NAME) VPD_NAME=$v ;; V0) VPD_V0=$v ;; esac
    done < <($TO lspci -vv -s "$1" 2>/dev/null | awk '
        /Vital Product Data/ { f=1; next }
        f && (/Capabilities:/ || /Kernel driver/ || /^[ \t]*End[ \t]*$/) { exit }
        # PCI VPD 的产品名可能包含连续 0xff 填充，不能直接写入 UTF-8 JSON。
        f && /Product Name:/ { v=$0; sub(/.*Product Name:[ \t]*/,"",v); gsub(/[^ -~]+/," ",v); gsub(/ +/," ",v); gsub(/^ +| +$/,"",v); print "NAME|" v; next }
        f && match($0, /\[(SN|PN|EC|MN|V0)\]/) { k=substr($0,RSTART+1,2); v=$0; sub(/^[^:]*:[ \t]*/,"",v); gsub(/[^ -~]/," ",v); gsub(/[ \t]+$/,"",v); print k "|" v }')
    if ! valid_board_serial "$VPD_SN" || [ "$VPD_SN" = "$VPD_PN" ]; then
        VPD_REJECTED=$VPD_SN; VPD_SN=""
    fi
    return 0
}

# 取与网口逻辑名精确匹配的 lshw 设备块；同机多张卡分别读取。
nic_lshw_block() {
    awk -v nic="$1" '
        /^[[:space:]]*\*-/ { if (found) exit; block=""; found=0 }
        { block=block $0 "\n"; if ($1=="logical" && $2=="name:" && $3==nic) found=1 }
        END { if (found) printf "%s", block }
    ' "$2"
}

# pci.ids 缺项时 lspci 可能只给出编号，不能当作厂商名。
nic_vendor_name() {
    [[ $1 =~ ^(Vendor[[:space:]]+)?[[:xdigit:]]{4}$ ]] || nz "$1" ""
}

valid_nic_mac() {
    [[ $1 =~ ^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$ || $1 =~ ^([[:xdigit:]]{2}:){19}[[:xdigit:]]{2}$ ]] &&
        [[ $1 =~ [1-9a-fA-F] ]]
}

# 优先匹配本口，固件只列同一 PCI 设备的另一网口时核对物理功能和设备标识。
# PhySlot 只用于端口归并，不能证明是插卡。虚拟功能不继承物理端口的位置。
nic_onboard_info() {
    local bus=$1 status source designation matched dev peer key value peers=""
    [[ $bus != *[A-F]* ]] || bus=$(printf '%s' "$bus" | tr A-F a-f)
    dev="/sys/bus/pci/devices/$bus"
    if [ "$MACHINE_TYPE" = physical ] && [ -n "$bus" ] && [ ! -L "$dev/physfn" ]; then
        if [ -d "$dev/net" ] && [ -n "$nic_dmi41$nic_dmi9" ]; then
            for peer in "${dev%.*}".[0-7]; do
                [[ $peer != "$dev" && -d "$peer/net" && ! -L "$peer/physfn" ]] || continue
                for key in class vendor device subsystem_vendor subsystem_device; do
                    [[ -r "$dev/$key" && -r "$peer/$key" ]] || continue 2
                    value=$(<"$dev/$key")
                    [[ -n $value && $value == "$(<"$peer/$key")" ]] || continue 2
                    [[ $key != class || $value == 0x020000 ]] || continue 2
                done
                peers+="${peer##*/} "
            done
        fi
        IFS='|' read -r status source matched designation <<< "$(
            printf '%s\n' "$nic_dmi41" '--' "$nic_dmi9" | awk -F '|' -v bus="$bus" -v peers="$peers" '
                BEGIN { bus=tolower(bus); split(peers,addr," "); for (i in addr) allowed[addr[i]]=1 }
                /^--$/ { slots=1; next }
                NF != 4 { next }
                {
                    bdf=tolower($1)
                    if (bdf!=bus && !(bdf in allowed)) next
                    if (bdf==bus) direct=1
                    label=tolower($4)
                    if (label ~ /mezz|ocp|daughter|ndc/) next
                    if (!slots) {
                        if ($2!="Ethernet" || $3!="Enabled") next
                        kind="onboard"; src="smbios_type41"
                    } else {
                        # Type 9 也可能描述子卡，仅接受明确编号的在用 PCIe 扩展槽。
                        if ($2 !~ /PCI Express/ || $3!="In Use" ||
                            label !~ /(^|[^a-z])(slot|pci[- ]?e)[ #:_-]*[0-9]+([ (]|$)/ ||
                            label ~ /on[ -]?board|integrated|lom/) next
                        kind="add_in_card"; src="smbios_type9"
                    }
                    # Type 41 的各端口名称可以不同，Type 9 的物理槽必须一致。
                    if (prev!="" && (prev!=kind || (slots && slot!=$4))) conflict=1
                    if (bdf in names && names[bdf]!=$4) conflict=1
                    prev=kind; slot=$4; names[bdf]=$4
                    if (chosen=="" || bdf==bus) chosen=bdf
                }
                END {
                    if (conflict) print "unknown|conflict||"
                    else if (chosen==bus) print prev "|" src "||" names[chosen]
                    else if (chosen!="" && !direct) print prev "|" src "_peer|" chosen "|" names[chosen]
                }'
        )"
    fi
    if [ "$source" = conflict ] && [ -z "$NIC_GROUP_BLOCKED" ]; then NIC_GROUP_BLOCKED=conflict; fi
    ext onboard_status "${status:-unknown}"
    ext onboard_source "$source"
    ext onboard_peer "$matched"
    ext onboard_designation "$designation"
}

# 设备可能把品牌、MAC 或填充值放进 VPD 的 SN 字段。
valid_board_serial() {
    is_junk "$1" && return 1
    local j candidate devices=" ${bus%.*} "
    local -a rejected=() addresses=("$eth_mac" "$cur_mac")
    # 同槽核对各口原始证据。缺槽时只用合法 PCI 全地址的同设备关系排伪，
    # 不写入槽位，不据此继承 SN、共享 MAC 或合并板卡。
    if [ -n "$nic_slot_key" ]; then
        # 多控制器板卡上，缺槽口的反证也必须覆盖同槽所有 SN 来源。
        for j in "${!nic_slot_keys[@]}"; do
            [ "${nic_slot_keys[j]}" = "$nic_slot_key" ] && devices+="${pcis[j]%.*} "
        done
    fi
    for j in "${!nic_slot_keys[@]}"; do
        if [ -n "$nic_slot_key" ] && [ -n "${nic_slot_keys[j]}" ]; then
            [ "${nic_slot_keys[j]}" = "$nic_slot_key" ] || continue
        else
            [[ -n ${pcis[j]} && $devices == *" ${pcis[j]%.*} "* ]] || continue
        fi
        rejected+=("${vpd_pns[j]}" "${vpd_rejected[j]}")
        addresses+=("${permanent_macs[j]}" "${current_macs[j]}")
    done
    candidate=$(clean "$1")
    if [ "${#rejected[@]}" -gt 0 ]; then
        printf '%s\n' "${rejected[@]}" | grep -Fxi -- "$candidate" >/dev/null && return 1
    fi
    if [[ $candidate =~ ^[[:xdigit:]]{12}$ ]]; then
        printf '%s\n' "${addresses[@]}" | tr -d ':' | grep -iqx "$candidate" && return 1
    fi
    printf '%s\n' "$1" | grep -Eqi '^(.)\1+$|^not ?(available|applicable)$|^(huawei|dell|hp|hpe|intel|mellanox|broadcom|lenovo|inspur|supermicro|nvidia|oem|example vpd)$|^([[:xdigit:]]{2}[:-]){5}[[:xdigit:]]{2}$' && return 1
    return 0
}

# 端口、控制器和板卡分开。FRU 仅接受唯一序列号匹配，或经核实的 Dell 四口子卡组合。
nic_board_label() {
    local sub=$1 oem=$2 desc brand model pn serial found="" method=""
    NIC_FRU_SN=""; NIC_FRU_PN=""; NIC_FRU_METHOD=""
    ext pci_subdevice "$sub"
    ext vpd_sn_rejected "$VPD_REJECTED"
    while IFS='|' read -r desc brand model pn serial; do
        [ -n "$desc" ] && [ "$serial" != "$pn" ] && valid_board_serial "$serial" || continue
        if [ -n "$VPD_SN" ]; then
            [ "$serial" = "$VPD_SN" ] || continue
            method=fru_vpd
        elif [ "$oem" = Dell ] && [[ $sub == *X540/I350*rNDC* ]] &&
             [[ $desc == NDC\ * && $model == *X540*I350*rNDC* ]] && [ "$(vendor_short "$brand")" = Dell ]; then
            method=fru_ndc
        else
            continue
        fi
        if [ -n "$found" ]; then
            if [ -z "$NIC_GROUP_BLOCKED" ]; then NIC_GROUP_BLOCKED=conflict; fi
            ext board_conflict true
            return
        fi
        found="$desc|$brand|$model|$pn|$serial"
    done <<< "$FRU_NETWORK"
    if [ -n "$found" ]; then
        IFS='|' read -r desc brand model pn serial <<< "$found"
        ext board_src "$method"
        ext board_fru "$desc"
        is_junk "$brand" || ext board_vendor "$brand"
        is_junk "$model" || ext board_model "$model"
        is_junk "$pn" || ext board_pn "$pn"
        ext board_sn "$serial"
        NIC_FRU_SN=$serial
        NIC_FRU_PN=$pn
        NIC_FRU_METHOD=$method
    elif [ -n "$VPD_SN" ]; then
        ext board_src vpd
        ext board_sn "$VPD_SN"
        if ! is_junk "$VPD_NAME" && [ "$VPD_NAME" != "Example VPD" ]; then ext board_model "$VPD_NAME"; fi
        is_junk "$VPD_PN" || ext board_pn "$VPD_PN"
    fi
}

# 第一遍读取地址、PCI 归属和本口 VPD。结果由 get_nicinfo 缓存，第二遍不再探测。
nic_probe() {
    local nic=$1 path eth_mac
    local pci_addr_re='^[[:xdigit:]]{4}:[[:xdigit:]]{2}:[[:xdigit:]]{2}\.[0-7]$'
    cur_mac=$(cat "/sys/class/net/$nic/address" 2>/dev/null)
    perm_mac=$(ethtool -P "$nic" 2>/dev/null) || perm_mac=""
    perm_mac=$(printf '%s\n' "$perm_mac" | kv "Permanent address")
    valid_nic_mac "$perm_mac" || perm_mac=""
    valid_nic_mac "$cur_mac" || cur_mac=""
    info=$(ethtool -i "$nic" 2>/dev/null)
    bus=$(echo "$info" | kv "bus-info")
    if ! [[ $bus =~ $pci_addr_re ]]; then
        path=$(readlink -f "/sys/class/net/$nic/device" 2>/dev/null)
        # virtio 网口的 device 指向 PCI 设备下面的 virtioN。
        [[ ${path##*/} =~ ^virtio[0-9]+$ ]] && path=${path%/*}
        bus=${path##*/}
        [[ $bus =~ $pci_addr_re ]] || bus=""
    fi
    pci=""; X_SLOT=""
    if [ -n "$bus" ]; then
        [[ $bus != *[A-F]* ]] || bus=$(printf '%s' "$bus" | tr A-F a-f)
        pci=$(lspci -vmm -D -s "$bus" 2>/dev/null)
        X_SLOT=$(echo "$pci" | kv "PhySlot")
    fi
    eth_mac=${perm_mac:-$cur_mac}
    nic_vpd "$bus"
}

nic_common() {
    local nic=$1 hw=$2 et master eth_mac mac_source vendor sv
    NIC_PERM_MAC=""; NIC_GROUP_BLOCKED=""
    eth_mac=""; mac_source=unavailable
    if [ -n "$perm_mac" ]; then
        eth_mac=$perm_mac; mac_source=permanent_mac
    elif [ -n "$cur_mac" ]; then
        eth_mac=$cur_mac; mac_source=current_mac
    fi
    et=$(ethtool "$nic" 2>/dev/null)
    # 端口类型：ethtool "Supported ports: [ TP MII ]" → TP/MII（旧规则去掉所有空格保留括号，多个类型会粘成 [TPMII]）
    eth_port=$(echo "$et" | kv "Supported ports" | tr -d '[]' | awk '{$1=$1; gsub(/ /,"/"); print}')
    is_junk "$eth_port" && eth_port=""
    # 只读本端支持的模式。对端通告和当前协商速率不能代表本卡的最大速率。
    SPEED=$(echo "$et" | awk '
        /Supported link modes:/ { sub(/^.*Supported link modes:/,""); modes=1 }
        /:/ { modes=0 }
        modes { for (i=1;i<=NF;i++) if ($i ~ /^[0-9]+base/ && $i+0>max) max=$i+0 }
        END { if (max>=1000) print max/1000 "Gb"; else if (max>0) print max "Mb"; else print "NULL" }')

    X_DRIVER=$(echo "$info" | kv "driver")
    X_FW=$(echo "$info" | kv "firmware-version")
    # 部分驱动版本(如 ixgbe 5.9.x)会带上 Option ROM 版本："0x800003e2, 255.65535.255"，
    # firmware 只保留前半段，保证不同驱动版本下取值一致。
    X_FW=${X_FW%%, *}
    X_PCI=$bus
    # 仅接受 ethtool -P 返回的有效以太网单播地址。
    if [ "$MACHINE_TYPE" = physical ] && [[ $perm_mac =~ ^[[:xdigit:]][02468aAcCeE](:[[:xdigit:]]{2}){5}$ ]]; then
        NIC_PERM_MAC=$perm_mac
    fi
    X_LINK=$(cat "/sys/class/net/$nic/operstate" 2>/dev/null)
    ext ifname "$nic"
    vendor=$(nic_vendor_name "$(echo "$pci" | kv Vendor)")
    [ -n "$vendor" ] || vendor=$(nic_vendor_name "$(echo "$hw" | kv vendor)")
    NIC_VENDOR=$(vendor_short "$vendor")
    ext vendor "$vendor"
    sv=$(vendor_short "$(nic_vendor_name "$(echo "$pci" | kv SVendor)")")
    [ -n "$sv" ] && [ "$sv" != "$NIC_VENDOR" ] && ext oem "$sv"
    local pci_model
    pci_model=$(echo "$pci" | kv Device)
    ext pci_device "$pci_model"
    NIC_MODEL=$(echo "$hw" | kv product)
    is_junk "$NIC_MODEL" && NIC_MODEL=$(nz "$pci_model" "")
    ext driver_version "$(echo "$info" | kv "version")"
    ext port "$(echo "$et" | kv "Port")"
    ext mtu "$(cat /sys/class/net/$nic/mtu 2>/dev/null)"
    # 优先记录出厂 MAC，驱动未提供时使用当前有效地址。
    ext mac "$eth_mac"
    # 两个有效地址相同时仅发 mac，单侧缺失和地址不同仍保留来源。
    if [ "$perm_mac" != "$cur_mac" ]; then
        ext permanent_mac "$perm_mac"
        ext current_mac "$cur_mac"
    fi
    master=$(readlink /sys/class/net/$nic/master 2>/dev/null); ext master "${master##*/}"
    nic_ips "$nic"
    # 保留 PCI/VPD 原始字段；FRU 的板卡料号不能替换控制器的 VPD PN。
    if [ -n "$VPD_SN" ] && [ "$MACHINE_TYPE" = physical ] && ! valid_board_serial "$VPD_SN"; then
        VPD_REJECTED=$VPD_SN; VPD_SN=""
    fi
    local subsystem
    subsystem=$(echo "$pci" | kv SDevice)
    nic_board_label "$subsystem" "$sv"
    # 固件可能将可拆子卡也列作 Integrated NIC。仅使用本端口的明确形态描述。
    if [ "$MACHINE_TYPE" = physical ] && printf '%s\n' "$subsystem" "$VPD_NAME" "$VPD_V0" |
            grep -Eqi '(^|[^[:alpha:]])(r?NDC|OCP|mezzanine|flexible NIC adapter|network daughter card)([^[:alpha:]]|$)'; then
        ext onboard_status unknown
        ext onboard_source board_form
        ext board_form daughter_card
        ext vpd_v0 "$VPD_V0"
    else
        nic_onboard_info "$bus"
    fi
    if is_junk "$NIC_MODEL" && [ "$VPD_NAME" != "Example VPD" ]; then NIC_MODEL=$(nz "$VPD_NAME" ""); fi
    # 仅识别明确写出额定速率的本端型号，不能根据 X722 系列名、当前链路或对端推断。
    if [ "$SPEED" = NULL ] && [ "$NIC_VENDOR" = Intel ]; then
        case "$NIC_MODEL" in
            "Ethernet Connection X722 for 10GbE SFP+") SPEED=10Gb ;;
        esac
    fi
    if [ -n "$VPD_SN" ]; then
        NIC_SN=$VPD_SN; ext sn_src vpd
        ext id_src vpd
        ext card "$VPD_SN"
        ext card_src vpd
    else
        if [ -n "$NIC_FRU_SN" ]; then
            NIC_SN=$NIC_FRU_SN; ext sn_src fru; ext id_src fru
        else
            NIC_SN=""
            if [ "$MACHINE_TYPE" = vm ]; then
                if [ -n "$eth_mac" ]; then NIC_SN=$eth_mac; ext sn_src mac
                else ext sn_src unavailable; fi
            fi
            ext id_src "$mac_source"
        fi
        if [ -n "$X_SLOT" ]; then
            ext card "$X_SLOT"
            ext card_src pci_slot
        fi
    fi
    ext vpd_pn "$VPD_PN"
    ext vpd_ec "$VPD_EC"
    ext vpd_mn "$VPD_MN"
    ext vpd_product_name "$VPD_NAME"
}

get_nicinfo() {
    local lshwfile="$WORKDIR/lshw_network.log" nic hw stype spec ports
    local nic_dmi41="" nic_dmi9="" i=0 decision value
    local cur_mac perm_mac info bus pci nic_slot_key slot
    local -a names current_macs permanent_macs infos pci_records nic_slot_keys
    local -a vpd_sns vpd_pns vpd_rejected vpd_names vpd_ecs vpd_mns vpd_v0s
    local -a vendors serials models types specs slots pcis drivers firmwares links extras identities
    load_label_fru
    ports=$(list_nics) || collection_error nic_enumeration
    # 每台物理机每种表只读一次。丢弃失败命令的残缺输出，不影响原有网卡计数。
    if [ "$MACHINE_TYPE" = physical ]; then
        nic_dmi41=$(dmi_blocks 41 "Bus Address" Type Status "Reference Designation") || nic_dmi41=""
        nic_dmi9=$(dmi_blocks 9 "Bus Address" Type "Current Usage" Designation) || nic_dmi9=""
    fi
    $TO lshw -class network > "$lshwfile" 2>/dev/null
    for nic in $ports; do
        is_physical_vf "$nic" && continue
        nic_probe "$nic"
        names[i]=$nic; current_macs[i]=$cur_mac; permanent_macs[i]=$perm_mac
        infos[i]=$info; pci_records[i]=$pci; pcis[i]=$bus
        slots[i]=$(clean "$X_SLOT")
        vpd_sns[i]=$VPD_SN; vpd_pns[i]=$(clean "$VPD_PN"); vpd_rejected[i]=$(clean "$VPD_REJECTED")
        vpd_names[i]=$VPD_NAME; vpd_ecs[i]=$VPD_EC; vpd_mns[i]=$VPD_MN; vpd_v0s[i]=$VPD_V0
        i=$((i+1))
    done
    if [ "$i" -eq 0 ]; then
        [ "$MACHINE_TYPE" != physical ] || collection_error nic_inventory
        return
    fi
    if [ "$MACHINE_TYPE" = physical ]; then
        while IFS= read -r slot; do nic_slot_keys+=("$slot"); done < <(printf '%s\n' "${slots[@]}" | nic_group_fields slots)
        if [ "${#nic_slot_keys[@]}" -ne "$i" ]; then collection_error nic_identity; return; fi
    fi
    for ((i=0; i<${#names[@]}; i++)); do
        reset_x
        nic=${names[i]}; cur_mac=${current_macs[i]}; perm_mac=${permanent_macs[i]}
        info=${infos[i]}; pci=${pci_records[i]}; bus=${pcis[i]}
        X_SLOT=${slots[i]}; nic_slot_key=${nic_slot_keys[i]}
        VPD_SN=${vpd_sns[i]}; VPD_PN=${vpd_pns[i]}; VPD_REJECTED=${vpd_rejected[i]}
        VPD_NAME=${vpd_names[i]}; VPD_EC=${vpd_ecs[i]}; VPD_MN=${vpd_mns[i]}; VPD_V0=${vpd_v0s[i]}
        hw=$(nic_lshw_block "$nic" "$lshwfile")
        nic_common "$nic" "$hw"
        stype=${eth_port:-NULL}
        spec=$SPEED
        if [ "$MACHINE_TYPE" = vm ]; then
            # 云主机 stype/spec 已用于网口名和 MNC/SNC 业务分类。
            stype=$nic
            if [ "$nic" = eth0 ]; then spec=MNC; else spec=SNC; fi
            [ "$SPEED" != NULL ] && ext max_speed "$SPEED"
        fi
        # 先缓存同批网口，避免遍历顺序决定替代 SN。每个端口只探测一次。
        add_nic_card
        vendors[i]=$NIC_VENDOR; serials[i]=$NIC_SN; models[i]=$NIC_MODEL
        types[i]=$stype; specs[i]=$spec
        drivers[i]=$X_DRIVER; firmwares[i]=$X_FW; links[i]=$X_LINK; extras[i]=$X_EXT
    done
    if [ "$MACHINE_TYPE" = physical ]; then
        while IFS= read -r decision; do identities+=("$decision"); done < <(nic_card_count identity)
        if [ "${#identities[@]}" -ne "$i" ]; then identities=(); collection_error nic_identity; fi
    fi
    for ((i=0; i<${#vendors[@]}; i++)); do
        reset_x
        X_EXT=${extras[i]}; X_SLOT=${slots[i]}; X_PCI=${pcis[i]}
        X_DRIVER=${drivers[i]}; X_FW=${firmwares[i]}; X_LINK=${links[i]}
        if [ "$MACHINE_TYPE" = physical ] && [ -z "${serials[i]}" ]; then
            decision=${identities[i]%%|*}; value=${identities[i]#*|}
            case "$decision" in
                vpd|fru)
                    serials[i]=$value
                    ext sn_src "$decision"; ext sn_via pci_slot; ext sn_scope card ;;
                card|port)
                    serials[i]=$value
                    ext sn_src permanent_mac; ext sn_scope "$decision"
                    # card/cs 保持 WMS 的槽位契约，另列同卡共享的永久地址。
                    if [ "$decision" = card ]; then ext card_mac "$value"; fi ;;
                *)
                    ext sn_src unavailable
                    if [ "$decision" = duplicate ]; then ext mac_conflict true; fi ;;
            esac
        fi
        emit Nic "${vendors[i]:-NULL}" "${serials[i]:-NULL}" "${models[i]:-NULL}" "${types[i]}" "${specs[i]}"
    done
}

#################### 网卡 IP ####################
# 网卡及其上层设备（bond / VLAN 子接口 / macvlan，按 /sys/class/net/<dev>/upper_* 递归）上的 IP，写入网卡的 ext_info：
#   ipv4      所有 IPv4（含内网），"地址/掩码"，不在网卡本身上的加 "@设备名"
#   ipv6      全局 IPv6（排除 ::1、fe80::、fc/fd 本地地址），格式同上
#   ipv6_isp  与 ipv6 一一对应的运营商：240e:=tel 2408:8=cnc 2409:8=mob 其他=other
# 注：PPPoE 拨号口(ppp*)与物理网卡没有 sysfs 关联，不在此统计
nic_ips() {
    local nic=$1 d u i=0 v4="" v6="" isp="" a tag
    local -a devs=("$nic")
    while [ $i -lt ${#devs[@]} ] && [ $i -lt 32 ]; do
        for u in /sys/class/net/${devs[$i]}/upper_*; do
            [ -e "$u" ] || continue
            u=${u##*/upper_}
            [[ " ${devs[*]} " == *" $u "* ]] || devs+=("$u")
        done
        i=$((i + 1))
    done
    for d in "${devs[@]}"; do
        tag=""; [ "$d" != "$nic" ] && tag="@$d"
        for a in $(ip -4 -o addr show dev "$d" 2>/dev/null | awk '{print $4}' | grep -v '^127\.'); do
            v4="$v4,$a$tag"
        done
        for a in $(ip -6 -o addr show dev "$d" scope global 2>/dev/null | awk '{print $4}' | grep -Eiv '^(::1|fe80:|f[cd])'); do
            v6="$v6,$a$tag"
            case "$a" in 240e:*) isp="$isp,tel" ;; 2408:8*) isp="$isp,cnc" ;; 2409:8*) isp="$isp,mob" ;; *) isp="$isp,other" ;; esac
        done
    done
    ext ipv4 "${v4#,}"
    ext ipv6 "${v6#,}"
    ext ipv6_isp "${isp#,}"
}

#################### RAID 卡 / HBA ####################
#获取raid卡信息（每张卡一条）
get_raidcard() {
    local line addr class mr_idx=0 sas2_idx=0 sas3_idx=0 info tool idx
    declare -A MRINFO
    if [ -x $MEGACLI ]; then
        $TO $MEGACLI -AdpAllInfo -aALL -NoLog 2>/dev/null | awk '
            function out() { if(a!="") print a "|" F["Product Name"] "|" F["Serial No"] "|" F["FW Package Build"] "|" F["FW Version"] "|" F["Memory Size"] "|" F["BBU"]; split("",F) }
            /^Adapter #/ { out(); a=$0; sub(/^Adapter #/,"",a); gsub(/[ \t]/,"",a); next }
            { i=index($0,":"); if(!i) next; k=substr($0,1,i-1); v=substr($0,i+1); gsub(/^[ \t]+|[ \t]+$/,"",k); gsub(/^[ \t]+|[ \t]+$/,"",v); gsub(/\|/,"/",v); if(!(k in F)) F[k]=v }
            END { out() }' > $WORKDIR/mr_adp.txt
        while IFS='|' read -r -u 3 a pname psn pkg fw mem bbu; do
            MRINFO[$a]="$pname|$psn|$pkg|$fw|$mem|$bbu"
        done 3< $WORKDIR/mr_adp.txt
    fi
    lspci -D -m 2>/dev/null | grep -E '"(RAID bus controller|Serial Attached SCSI controller|SCSI storage controller)"' \
        | grep -Eiv 'Virtio|QEMU|VMware|Red Hat|Hyper-V' > $WORKDIR/raid.txt
    while read -r -u 3 line; do
        reset_x
        addr=$(echo "$line" | awk '{print $1}')
        class=$(echo "$line" | awk 'BEGIN{FS="\""}{print $2}')
        FORM=$(echo "$line" | grep -Eo "SAS[- 23]*[0-9]{2,}" | head -1 | trim)
        case "$class" in *RAID*) TYPE=RAID ;; *SCSI*) TYPE=SAS ;; *) TYPE=NULL ;; esac
        SN=NULL
        MFT=$(echo "$line" | awk 'BEGIN{FS="\""}{print $8}'); [ -z "$MFT" ] && MFT=$(echo "$line" | awk 'BEGIN{FS="\""}{print $4}')
        MOD=$(echo "$line" | awk 'BEGIN{FS="\""}{print $10}'); [ -z "$MOD" ] && MOD=$(echo "$line" | awk 'BEGIN{FS="\""}{print $6}')
        MFT=$(vendor_short "$MFT"); [ -z "$MFT" ] && MFT=NULL
        MOD=$(echo "$MOD" | trim); [ -z "$MOD" ] && MOD=NULL
        X_PCI=$addr
        X_SLOT=$(pci_physlot $addr)
        X_DRIVER=$(basename "$(readlink /sys/bus/pci/devices/$addr/driver 2>/dev/null)" 2>/dev/null)
        ext vendor "$(echo "$line" | awk 'BEGIN{FS="\""}{print $4}')"
        ext device "$(echo "$line" | awk 'BEGIN{FS="\""}{print $6}')"
        if echo "$line" | grep -qi MegaRAID; then
            info=${MRINFO[$mr_idx]}
            if [ -n "$info" ]; then
                IFS='|' read -r pname psn pkg fw mem bbu <<< "$info"
                is_junk "$psn" || SN=$psn
                X_FW=$fw
                ext product_name "$pname"; ext fw_package "$pkg"; ext cache "$mem"; ext bbu "$bbu"
            fi
            mr_idx=$((mr_idx + 1))
        elif echo "$line" | grep -qi "SAS-2\|SAS-3"; then
            if echo "$line" | grep -qi "SAS-2"; then tool=sas2ircu; idx=$sas2_idx; sas2_idx=$((sas2_idx + 1))
            else tool=sas3ircu; idx=$sas3_idx; sas3_idx=$((sas3_idx + 1)); fi
            if tool_available "$tool"; then
                info=$($TO $tool $idx DISPLAY 2>/dev/null)
                X_FW=$(echo "$info" | kv "Firmware version")
                ext bios_version "$(echo "$info" | kv "BIOS version")"
                ext controller_type "$(echo "$info" | kv "Controller type")"
            fi
        fi
        emit RaidCard "$MFT" "$SN" "$MOD" "$TYPE" "$FORM"
    done 3< $WORKDIR/raid.txt
}

#################### GPU / 加速卡 ####################
get_gpuinfo() {
    local line addr class vendor dev id
    declare -A NV
    if command -v nvidia-smi >/dev/null 2>&1; then
        $TO nvidia-smi --query-gpu=pci.bus_id,name,serial,uuid,vbios_version,memory.total,driver_version,temperature.gpu --format=csv,noheader,nounits > $WORKDIR/nv.txt 2>/dev/null
        while IFS=',' read -r -u 3 id rest; do
            id=$(echo "$id" | trim | tr 'A-Z' 'a-z'); id=${id: -12}
            NV[$id]=$rest
        done 3< $WORKDIR/nv.txt
    fi
    lspci -D -m 2>/dev/null | grep -E '"(VGA compatible controller|3D controller|Display controller|Processing accelerators)"' \
        | grep -Eiv 'ASPEED|Matrox|Hi171|G200|Cirrus|QXL|SVGA|Bochs|Virtio|Red Hat' > $WORKDIR/gpu.txt
    while read -r -u 3 line; do
        reset_x
        addr=$(echo "$line" | awk '{print $1}')
        class=$(echo "$line" | awk 'BEGIN{FS="\""}{print $2}')
        vendor=$(echo "$line" | awk 'BEGIN{FS="\""}{print $4}')
        dev=$(echo "$line" | awk 'BEGIN{FS="\""}{print $6}')
        MFT=$(vendor_short "$vendor"); MFT=${MFT:-NULL}
        MOD=$dev; SN=$addr; SIZE=NULL
        case "$class" in *Processing*) TYPE=Accelerator ;; *) TYPE=GPU ;; esac
        X_PCI=$addr; X_SLOT=$(pci_physlot $addr)
        X_DRIVER=$(basename "$(readlink /sys/bus/pci/devices/$addr/driver 2>/dev/null)" 2>/dev/null)
        if [ -n "${NV[$addr]}" ]; then
            IFS=',' read -r name serial uuid vbios memt drv temp <<< "${NV[$addr]}"
            MOD=$(echo "$name" | trim)
            serial=$(echo "$serial" | trim); is_junk "$serial" || echo "$serial" | grep -qi "N/A" || SN=$serial
            memt=$(echo "$memt" | trim); [ -n "$memt" ] && SIZE="${memt}MiB"
            X_FW=$(echo "$vbios" | trim); X_TEMP=$(echo "$temp" | trim)
            ext uuid "$(echo "$uuid" | trim)"; ext driver_version "$(echo "$drv" | trim)"
        fi
        ext vendor "$vendor"
        emit GPU "$MFT" "$SN" "$MOD" "$TYPE" "$SIZE"
    done 3< $WORKDIR/gpu.txt
}

#################### 主板 / BIOS / BMC / 操作系统 ####################
get_boardinfo() {
    reset_x
    local mft mod sn ver
    mft=$(vendor_short "$(dmi baseboard-manufacturer board_vendor)")
    mod=$(dmi baseboard-product-name board_name)
    sn=$(dmi baseboard-serial-number board_serial)
    ver=$(dmi baseboard-version board_version)
    is_junk "$mod" && is_junk "$sn" && return 0
    ext asset_tag "$(nz "$(dmi baseboard-asset-tag board_asset_tag)" "")"
    emit Board "$(nz "$mft" NULL)" "$(nz "$sn" NULL)" "$(nz "$mod" NULL)" "$(nz "$ver" NULL)" NULL
}

# BIOS 信息：不单独上报，供 Host 的 ext_info 使用（BIOS_VENDOR BIOS_DATE BIOS_REVISION BIOS_FW_REVISION）
get_biosinfo() {
    local t0
    BIOS_VENDOR=$(dmi bios-vendor bios_vendor)
    BIOS_DATE=$(dmi bios-release-date bios_date)
    BIOS_REVISION=""; BIOS_FW_REVISION=""
    if command -v dmidecode >/dev/null 2>&1; then
        t0=$(dmidecode -t 0 2>/dev/null)
        BIOS_REVISION=$(echo "$t0" | kv "BIOS Revision")
        BIOS_FW_REVISION=$(echo "$t0" | kv "Firmware Revision")
    fi
    return 0
}

get_bmcinfo() {
    has_ipmi || return 0
    reset_x
    local mc lan ch mft prod fw ver bip mac
    mc=$($TO ipmitool mc info 2>/dev/null)
    [ -z "$mc" ] && return 0
    for ch in 1 2 8 3; do
        lan=$($TO ipmitool lan print $ch 2>/dev/null)
        echo "$lan" | kv "IP Address" | grep -q '[0-9]' && break
    done
    mft=$(iana_vendor "$(echo "$mc" | kv "Manufacturer Name")")
    is_junk "$mft" && mft=$SYS_MFT
    prod=$(echo "$mc" | kv "Product Name")
    is_junk "$prod" && prod=$SYS_MOD
    fw=$(echo "$mc" | kv "Firmware Revision")
    ver=$(echo "$mc" | kv "IPMI Version")
    bip=$(echo "$lan" | kv "IP Address")
    mac=$(echo "$lan" | kv "MAC Address")
    X_FW=$fw
    ext channel "$ch"
    ext ip_source "$(echo "$lan" | kv "IP Address Source")"
    ext netmask "$(echo "$lan" | kv "Subnet Mask")"
    ext gateway "$(echo "$lan" | kv "Default Gateway IP")"
    ext vlan "$(echo "$lan" | kv "802.1q VLAN ID")"
    emit BMC "$(nz "$mft" NULL)" "$(nz "$mac" NULL)" "$(nz "$prod" NULL)" "IPMI${ver}" "$(nz "$bip" NULL)"
}

# IPMI 厂商编号(IANA) → 厂商名，ipmitool 不认识时会显示 "Unknown (0x7DB)"
iana_vendor() {
    local id; id=$(echo "$1" | grep -Eo '0x[0-9A-Fa-f]+' | head -1)
    [ -z "$id" ] && { echo "$1"; return; }
    case $((id)) in
        674) echo Dell ;; 11) echo HP ;; 47196) echo HPE ;; 2) echo IBM ;; 19046) echo Lenovo ;;
        2011) echo Huawei ;; 58132) echo xFusion ;; 10876) echo Supermicro ;; 343) echo Intel ;;
        37945) echo Inspur ;; 25506) echo H3C ;; 3902) echo ZTE ;; 27500) echo Sugon ;;
        7244) echo Quanta ;; 15370) echo Gigabyte ;; 40981) echo Nettrix ;; 49769) echo Powerleader ;;
        *) echo "$1" ;;
    esac
}

# 操作系统信息：不单独上报，供 Host 的 ext_info 使用（OS_NAME OS_ID OS_VERSION_ID OS_MACHINE_ID OS_VIRT）
get_osinfo() {
    osr() { [ -r /etc/os-release ] && awk -v k="$1" 'index($0,k"=")==1 { v=substr($0,length(k)+2); gsub(/^"|"$/,"",v); print v; exit }' /etc/os-release; }
    OS_ID=$(osr ID); OS_NAME=$(osr PRETTY_NAME); OS_VERSION_ID=$(osr VERSION_ID)
    [ -z "$OS_NAME" ] && [ -r /etc/redhat-release ] && OS_NAME=$(cat /etc/redhat-release)
    [ -z "$OS_NAME" ] && [ -r /etc/debian_version ] && OS_NAME="Debian $(cat /etc/debian_version)"
    [ -z "$OS_ID" ] && OS_ID=$system
    OS_MACHINE_ID=$(cat /etc/machine-id 2>/dev/null || cat /var/lib/dbus/machine-id 2>/dev/null)
    OS_VIRT=""
    command -v systemd-detect-virt >/dev/null 2>&1 && OS_VIRT=$(systemd-detect-virt 2>/dev/null)
    return 0
}

#################### 电源 ####################
get_psuinfo() {
    local TO="$TO"
    TO=${TO/% 60/ 10}
    local loc name mft sn pn rev cap status ptype hot plugged
    dmi_blocks 39 "Location" "Name" "Manufacturer" "Serial Number" "Model Part Number" "Revision" \
        "Max Power Capacity" "Status" "Type" "Hot Replaceable" "Plugged" > "$WORKDIR/psu.txt"
    while IFS='|' read -r -u 3 loc name mft sn pn rev cap status ptype hot plugged; do
        echo "$status" | grep -qi "Not Present" && continue
        is_junk "$sn" && is_junk "$pn" && continue
        reset_x
        X_SLOT=$(nz "$loc" "$name")
        X_FW=$(nz "$rev" "")
        case "$status" in *OK*) X_HEALTH=PASSED ;; *Critical*|*critical*|*Fail*) X_HEALTH=FAILED ;; esac
        cap=$(echo "$cap" | grep -Eo '^[0-9]+'); [ -n "$cap" ] && cap="${cap}W" || cap=NULL
        ext source dmi; ext name "$name"; ext status "$status"; ext type "$ptype"; ext plugged "$plugged"
        [ "$hot" = Yes ] && hot=HotSwap || hot=NULL
        emit PSU "$(nz "$mft" NULL)" "$(nz "$sn" "")" "$(nz "$pn" NULL)" "$hot" "$cap"
    done 3< "$WORKDIR/psu.txt"
    [ -n "${CNT[PSU]}" ] && return 0
    has_ipmi || return 0

    # dmidecode 没有电源信息时（如华为服务器），先从 BMC 的 FRU 里取电源的厂商/型号/SN
    local desc pmft pname psn ppn ppart
    load_label_fru
    printf '%s\n' "$FRU_DUMP" | awk '
        function out() { if(toupper(d) ~ /(^|[^A-Z])(PSU?|POWER[ _-]*SUPPLY|POWER[ _-]*[0-9]+)([^A-Z]|$)/) {
                m = F["Product Manufacturer"]; if(m=="") m=F["Board Mfg"];
                n = F["Product Name"];         if(n=="") n=F["Board Product"];
                s = F["Product Serial"];       if(s=="") s=F["Board Serial"];
                p = F["Product Part Number"];  if(p=="") p=F["Board Part Number"];
                print d "|" m "|" n "|" s "|" p }
            d=""; split("",F) }
        /^FRU Device Description/ { out(); d=substr($0,index($0,":")+1); gsub(/^[ \t]+|[ \t]+$/,"",d); next }
        { i=index($0,":"); if(!i) next; k=substr($0,1,i-1); v=substr($0,i+1); gsub(/^[ \t]+|[ \t]+$/,"",k); gsub(/^[ \t]+|[ \t]+$/,"",v); gsub(/\|/," ",v); F[k]=v }
        END { out() }' > "$WORKDIR/psu_fru.txt"

    while IFS='|' read -r -u 3 desc pmft pname psn ppn; do
        is_junk "$psn" && is_junk "$pname" && is_junk "$ppn" && continue
        reset_x
        X_SLOT=$desc
        ext source fru; ext name "$pname"
        ppart=$(printf '%s\n' "$pname" | grep -Eio '[0-9]+ ?W\b' | head -1 | tr -d ' ' | tr w W)
        case "$(echo "$pmft" | tr 'a-z' 'A-Z')" in HUAWE|HUAWEI*) pmft=Huawei ;; esac
        is_junk "$ppn" && ppn=$pname
        emit PSU "$(nz "$pmft" NULL)" "$(nz "$psn" "")" "$(nz "$ppn" NULL)" NULL "$(nz "$ppart" NULL)"
    done 3< "$WORKDIR/psu_fru.txt"
    [ -n "${CNT[PSU]}" ] && return 0

    # FRU 也没有时，用电源传感器兜底（只有在位/状态，没有 SN）
    local sname sid sstatus sent sread key seen=""
    $TO ipmitool sdr type "Power Supply" 2>/dev/null > "$WORKDIR/psu_sdr.txt"
    while IFS='|' read -r -u 3 sname sid sstatus sent sread; do
        sname=$(echo "$sname" | trim); sstatus=$(echo "$sstatus" | trim); sread=$(echo "$sread" | trim)
        [ "$sstatus" = ns ] && continue
        [[ "$sname" =~ ^(PSU?|Power[[:space:]]Supply|PWR)[[:space:]_-]*[0-9]+([[:space:]_-]+(Status|Presence))?$ ]] || continue
        [[ "$sread" =~ [Aa]bsent|[Nn]ot[[:space:]]+[Pp]resent ]] && continue
        [[ "$sread" =~ [Pp]resence[[:space:]]+detected|[Pp]resent|[Ff]ailure[[:space:]]+detected ]] || continue
        key=$(echo "$sname" | grep -Eo '[0-9]+' | head -1)
        [[ " $seen " == *" $key "* ]] && continue
        seen+=" $key"
        reset_x
        X_SLOT=$sname
        if [[ "$sread" =~ [Ff]ailure[[:space:]]+detected ]] || [[ "$sstatus" =~ ^(cr|nr)$ ]]; then
            X_HEALTH=FAILED
        elif [ "$sstatus" = ok ]; then
            X_HEALTH=PASSED
        fi
        ext source sdr; ext reading "$sread"
        emit PSU NULL "" NULL "$sstatus" NULL
    done 3< "$WORKDIR/psu_sdr.txt"
}

#################### BMC / 端口模块 ####################
has_ipmi() {
    command -v ipmitool >/dev/null 2>&1 || return 1
    [ -e /dev/ipmi0 ] || [ -e /dev/ipmi/0 ] || [ -e /dev/ipmidev/0 ]
}

# 端口模块分类：读到的是可插拔光模块、AOC(有源光缆) 还是 DAC(铜缆)，输出 "类型|cable_type"
# 判定依据（ethtool -m 原文）：
#   仅有 Active Cable、Copper pigtail 或不可分离接头无法确定介质。
#   Optic：LC/MPO 等可插拔光模块；无法识别时返回 Unknown。
port_module_kind() {
    local m=$1 conn tech compliance
    conn=$(echo "$m" | kv "Connector")
    tech=$(echo "$m" | kv "Transmitter technology")
    compliance=$(echo "$m" | grep -Ei '^[[:space:]]*(Transceiver type|.*[Cc]ompliance|Cable technology)[[:space:]]*:')
    if echo "$conn" | grep -Eqi '\((LC|SC|FC|ST|MT-RJ|MU|MPO[^)]*)\)$'; then
        if echo "$compliance $tech" | grep -Eqi 'Active Optical|AOC|Copper|Twinax|Base-CR|Cu cmplnce'; then
            echo "Unknown|"
        else
            echo "Optic|"
        fi
    elif echo "$compliance" | grep -Eqi 'Passive Cu cmplnce|Passive Cable|Base-CR|Twin Axial|Twinax'; then
        echo "DAC|passive"
    elif echo "$tech" | grep -qi copper; then
        echo "$tech" | grep -qi active && echo "DAC|active" || echo "DAC|passive"
    elif echo "$compliance" | grep -Eqi 'Active Cu cmplnce'; then
        echo "DAC|active"
    elif echo "$compliance" | grep -Eqi '(^|[^[:alnum:]])AOC([^[:alnum:]]|$)|Active Optical' ||
         echo "$conn" | grep -Eqi 'Optical pigtail'; then
        echo "AOC|active"
    else
        echo "Unknown|"
    fi
}

# Host 扩展字段保留未产出模块记录的端口及诊断状态。
optic_port_status() {
    OPTIC_PORT_STATUS="${OPTIC_PORT_STATUS:+$OPTIC_PORT_STATUS,}$1=$2"
}

get_optic_probe_failure() {
    local nic=$1 message=$2 status=$3 ports info
    if [ "$status" -eq 124 ]; then
        optic_port_status "$nic" timeout
        collection_error optic_timeout
    elif echo "$message" | grep -Eqi 'no module (present|plugged|inserted|detected)|module (is )?(not present|not plugged|not inserted|absent)'; then
        optic_port_status "$nic" no_module
    elif echo "$message" | grep -Eqi 'not supported|unsupported|Input/output error'; then
        info=$($TO ethtool "$nic" 2>/dev/null) || info=""
        ports=$(echo "$info" | kv "Supported ports")
        # ixgbe 固定 RJ45 口也可能返回 EIO。光口、混合口或介质不明时不豁免。
        if [[ $ports =~ ^\[[[:space:]]*(TP|MII)([[:space:]]+(TP|MII))?[[:space:]]*\]$ ]] &&
            { ! echo "$message" | grep -qi 'Input/output error' ||
              { [ "$(echo "$info" | kv Port)" = "Twisted Pair" ] && [ "$(echo "$info" | kv Transceiver)" = internal ]; }; }; then
            optic_port_status "$nic" not_applicable
        elif echo "$message" | grep -qi 'Input/output error'; then
            optic_port_status "$nic" read_failed
            collection_error optic_read
        else
            optic_port_status "$nic" unsupported
            collection_error optic_unsupported
        fi
    else
        optic_port_status "$nic" read_failed
        collection_error optic_read
    fi
}

# 端口模块分为光模块、AOC 和 DAC，按网口读取 EEPROM。
get_opticinfo() {
    command -v ethtool >/dev/null 2>&1 || { collection_error optic_ethtool_missing; return 0; }
    local nic m id ttype br alarms v kind ctype status ports
    ports=$(list_nics) || collection_error optic_enumeration
    [ -n "$ports" ] || { collection_error optic_enumeration; return 0; }
    # 采集器有整批超时限制，避免多个端口依次超时拖延 Host 汇总。
    local TO="$TO" deadline=$((SECONDS + 30))
    TO=${TO/% 60/ 5}
    MODULE_COUNT=0
    for nic in $ports; do
        is_physical_vf "$nic" && continue
        # 无线接口仍上报 Nic，但不适用光模块探测。接口可改名，只认内核标识。
        if [ -d "/sys/class/net/$nic/wireless" ] || [ -d "/sys/class/net/$nic/phy80211" ]; then
            optic_port_status "$nic" not_applicable
            continue
        fi
        if [ "$SECONDS" -ge "$deadline" ]; then
            optic_port_status "$nic" timeout
            collection_error optic_timeout
            continue
        fi
        m=$($TO ethtool -m "$nic" 2>&1)
        status=$?
        if [ "$status" -ne 0 ]; then
            get_optic_probe_failure "$nic" "$m" "$status"
            continue
        fi
        IFS='|' read -r kind ctype <<< "$(port_module_kind "$m")"
        if [ -z "$(echo "$m" | kv Identifier)" ] || [ "$kind" = Unknown ]; then
            optic_port_status "$nic" unknown
            collection_error optic_classification
            continue
        fi
        reset_x
        id=$(echo "$m" | kv "Identifier" | grep -Eo '\([^)]*\)' | head -1 | tr -d '()')
        ttype=$(echo "$m" | kv "Transceiver type" | awk -F': ' '{print $NF}')
        br=$(echo "$m" | kv "BR, Nominal")
        MFT=$(echo "$m" | kv "Vendor name")
        SN=$(echo "$m" | kv "Vendor SN")
        if is_junk "$SN"; then ext sn_src unavailable; else ext sn_src eeprom; fi
        MOD=$(echo "$m" | kv "Vendor PN")
        X_FW=$(echo "$m" | kv "Vendor rev")
        X_LINK=$(cat /sys/class/net/$nic/operstate 2>/dev/null)
        v=$($TO ethtool -i "$nic" 2>/dev/null | kv "bus-info")
        echo "$v" | grep -Eq '^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-9]$' && X_PCI=$v
        # slot = 所在网卡的物理插槽（PCIe PhySlot）；所在网口见 ext_info.nic
        X_SLOT=$(pci_physlot "$X_PCI")
        local module_temp=$(echo "$m" | kv "Module temperature" | grep -Eo '^-?[0-9]+')
        # DDM 无效判断：很多 DAC/AOC 线缆不支持 DDM，读出来全是 0xFFFF（电压 6.5535V、偏置 131.07mA），此时不判告警
        local ddm=1
        if echo "$m" | kv "Module voltage" | grep -q '^6\.553' || echo "$m" | grep -v threshold | grep -Eq 'bias current[^:]*:[[:space:]]*131\.07'; then
            ddm=0
        fi
        # DDM 告警：出现 alarm On 视为异常（如收光过低、温度过高）
        alarms=$(echo "$m" | grep -Ei '(alarm|warning)[[:space:]]*:[[:space:]]*On' | awk -F: '{print $1}' | trim | paste -sd';' -)
        if [ $ddm -eq 0 ]; then
            ext ddm unsupported
        elif echo "$alarms" | grep -qi alarm; then
            X_HEALTH=FAILED
        elif [ -n "$module_temp" ] || echo "$m" | grep -qi 'alarm'; then
            X_HEALTH=PASSED
        fi
        ext nic "$nic"
        ext module_status classified
        ext connector "$(echo "$m" | kv "Connector" | grep -Eo '\([^)]*\)' | head -1 | tr -d '()')"
        ext wavelength "$(echo "$m" | kv "Laser wavelength")"
        ext length "$(echo "$m" | grep -E '^[[:space:]]*Length \(' | grep -Ev ':[[:space:]]*0(km|m)?[[:space:]]*$' | sed 's/[[:space:]]*:[[:space:]]*/=/' | trim | paste -sd';' -)"
        ext br_nominal "$br"
        ext vendor_oui "$(echo "$m" | kv "Vendor OUI")"
        ext date_code "$(echo "$m" | kv "Date code")"
        if [ $ddm -eq 1 ]; then
            ext alarms "$alarms"
        fi
        ext cable_type "$ctype"
        emit "$kind" "$(nz "$MFT" NULL)" "$(nz "$SN" NULL)" "$(nz "$MOD" NULL)" "${id:-NULL}" "$(nz "${ttype:-$br}" NULL)"
    done
}

#################### 调试模式导出 Excel ####################
# 生成 Excel 2003 XML 表格(.xls)，单个工作表：
#   概览区：主机公共信息 + 各类型数量
#   每种硬件类型一个区域：
#     主表 —— 列固定为上报的全部字段，顺序与表 o_edge_server_base_info_v2 / 日志一致
#             (report_time host htype manuf sn model stype spec + EXTRA_KEYS)，所有类型列完全相同，方便横向对比；
#             第 1 行表头为字段英文名（= JSON key），第 2 行为中文说明；UNKNOWN/NULL 灰色，FAILED 红色
#     ext_info 明细 —— 紧跟在主表后，把 ext_info 的 JSON 按 key 拆成列，行与主表一一对应（首列为 sn 便于对照；fw/gb 等也在其中）
write_xls() {
    local rows=$WORKDIR/xls_rows.tsv dir file
    [ -s "$rows" ] || return 0
    dir=${HWINFO_XLS_DIR:-$PWD}
    [ -d "$dir" ] && [ -w "$dir" ] || dir=/tmp
    file="$dir/hwinfo_$(printf '%s' "$HOST" | tr -c 'A-Za-z0-9._-' '_')_${TIME}.xls"
    # 用环境变量传原文，避免 awk -v 把 SN 中的 \t 等字面量还原成分隔符。
    local field_text field_json name summary=""
    for name in HOST HOST_SN HOST_IP MACHINE_TYPE SYS_SN SYS_VERSION ASSET_STATUS SCRIPT_VERSION report_time; do
        encode_field "${!name}"
        summary+=$'\t'"$field_text"
    done
    HWINFO_SUMMARY="${summary#$'\t'}" awk -F'\t' -v ekeys="${EXTRA_KEYS[*]}" '
    function detail(s,   out) {
        while (match(s, /\\["\\]/)) {
            out=out substr(s,1,RSTART-1) substr(s,RSTART+1,1)
            s=substr(s,RSTART+2)
        }
        return out s
    }
    function esc(s) { gsub(/&/,"\\&amp;",s); gsub(/</,"\\&lt;",s); gsub(/>/,"\\&gt;",s); return s }
    function cell(v, st) { return "<Cell ss:StyleID=\"" st "\"><Data ss:Type=\"String\">" esc(v) "</Data></Cell>" }
    function fit(j, v,   n) { n=length(v); if (n>W[j]) W[j]=n; if (j>maxc) maxc=j }
    function title(t, span, st) {
        out[++no]="<Row ss:Height=\"20\"><Cell ss:StyleID=\"" st "\" ss:MergeAcross=\"" (span>1?span-1:0) "\"><Data ss:Type=\"String\">" esc(t) "</Data></Cell></Row>" }
    function hrow(n, arr, st,   j,s) { s="<Row>"; for(j=1;j<=n;j++){ s=s cell(arr[j],st); fit(j,arr[j]) } out[++no]=s "</Row>" }
    function vrow(n, arr,   j,s,st) { s="<Row>"; for(j=1;j<=n;j++){
            st=(arr[j] ~ /^(FAILED|WARNING|fault)/)?"bad":(arr[j]=="UNKNOWN" || arr[j]=="NULL")?"na":"cell"
            s=s cell(arr[j],st); if (j!=EXTCOL) fit(j,arr[j]) } out[++no]=s "</Row>" }
    BEGIN {
        # 列 = report_time host htype manuf sn model stype spec + EXTRA_KEYS（与日志字段顺序一致）
        nc=split("report_time host htype manuf sn model stype spec " ekeys, K, " ")
        split("report_time=采集时间,host=主机名,htype=硬件类型,manuf=厂商,sn=SN,model=型号,stype=子类型,spec=规格," \
              "disk_interface=接口,disk_form_factor=尺寸,disk_rpm=转速,mem_freq=内存频率,disk_health=健康度," \
              "asset_status=资产状态,slot=槽位,fw=固件,gb=容量(GB),pci=PCI地址,drv=驱动," \
              "link=链路状态,poh=通电时长(h),life=剩余寿命(%),temp=温度(℃)," \
              "host_ip=主机IP,machine_type=机器类型,script_version=脚本版本,ext_info=扩展信息(明细见下方)," \
              "sys_sn=业务SN,sys_version=系统版本", LB, ",")
        for (i in LB) { p=index(LB[i],"="); CN[substr(LB[i],1,p-1)]=substr(LB[i],p+1) }
        for (j=1;j<=nc;j++) { if (K[j]=="ext_info") EXTCOL=j; CNH[j]=(K[j] in CN)?CN[K[j]]:K[j] }
        EXTF=EXTCOL-2     # TSV 中 ext_info 所在字段（TSV 不含 report_time/host 两列）
    }
    {
        t=$1
        if (!(t in N)) { order[++nt]=t; N[t]=0 }
        r=++N[t]
        for (i=1;i<=NF;i++) V[t,r,i]=$i
        # 按完整的转义字符串匹配，明细还原 \" 和 \\，控制字符保留为可见文本。
        s=$EXTF
        while (match(s, /"[A-Za-z0-9_]+":"([^"\\]|\\.)*"/)) {
            kvp=substr(s, RSTART+1, RLENGTH-2); s=substr(s, RSTART+RLENGTH)
            k=substr(kvp, 1, index(kvp, "\":\"")-1); v=substr(kvp, index(kvp, "\":\"")+3)
            if (!((t,k) in EK)) { EK[t,k]=1; ek[t, ++nek[t]]=k }
            E[t,r,k]=detail(v)
        }
    }
    END {
        # 概览区
        n=split("主机名,主机SN,主机IP,机器类型,业务SN,系统版本,资产状态,脚本版本,采集时间", H, ",")
        split(ENVIRON["HWINFO_SUMMARY"], R, "\t")
        host=R[1]; rtime=R[9]
        title("概览", n, "title"); hrow(n, H, "hdr"); vrow(n, R)
        for (i=1;i<=nt;i++) { H[i]=order[i]; R[i]=N[order[i]] }
        hrow(nt, H, "hdr"); vrow(nt, R)
        out[++no]="<Row/>"
        for (o=1;o<=nt;o++) {
            t=order[o]
            # 主表：全部字段，列固定
            title(t " (" N[t] ")", nc, "title")
            for (j=1;j<=nc;j++) H[j]=K[j];   hrow(nc, H, "hdr")
            for (j=1;j<=nc;j++) H[j]=CNH[j]; hrow(nc, H, "hdr2")
            for (r=1;r<=N[t];r++) {
                R[1]=rtime; R[2]=host
                for (j=3;j<=nc;j++) R[j]=V[t,r,j-2]
                vrow(nc, R)
            }
            # ext_info 明细：sn / slot + 该类型出现过的全部 key
            m=1+nek[t]
            title(t " · ext_info 明细" (nek[t] ? "" : "（该类型无 ext_info）"), (m>2?m:2), "subtitle")
            if (nek[t]) {
                H[1]="sn"; for (e=1;e<=nek[t];e++) H[1+e]=ek[t,e]; hrow(m, H, "hdr")
                H[1]="SN"; for (e=1;e<=nek[t];e++) H[1+e]=(ek[t,e] in CN)?CN[ek[t,e]]:""; hrow(m, H, "hdr2")
                for (r=1;r<=N[t];r++) {
                    R[1]=V[t,r,3]
                    for (e=1;e<=nek[t];e++) R[1+e]=E[t,r,ek[t,e]]
                    vrow(m, R)
                }
            }
            out[++no]="<Row/>"
        }
        print "<?xml version=\"1.0\" encoding=\"UTF-8\"?>"
        print "<?mso-application progid=\"Excel.Sheet\"?>"
        print "<Workbook xmlns=\"urn:schemas-microsoft-com:office:spreadsheet\" xmlns:o=\"urn:schemas-microsoft-com:office:office\" xmlns:x=\"urn:schemas-microsoft-com:office:excel\" xmlns:ss=\"urn:schemas-microsoft-com:office:spreadsheet\">"
        b="<Borders><Border ss:Position=\"Top\" ss:LineStyle=\"Continuous\" ss:Weight=\"1\" ss:Color=\"#BFBFBF\"/><Border ss:Position=\"Bottom\" ss:LineStyle=\"Continuous\" ss:Weight=\"1\" ss:Color=\"#BFBFBF\"/><Border ss:Position=\"Left\" ss:LineStyle=\"Continuous\" ss:Weight=\"1\" ss:Color=\"#BFBFBF\"/><Border ss:Position=\"Right\" ss:LineStyle=\"Continuous\" ss:Weight=\"1\" ss:Color=\"#BFBFBF\"/></Borders>"
        f="ss:FontName=\"微软雅黑\" ss:Size=\"10\""
        print "<Styles>"
        print "<Style ss:ID=\"Default\" ss:Name=\"Normal\"><Alignment ss:Vertical=\"Center\"/><Font " f "/></Style>"
        print "<Style ss:ID=\"title\"><Alignment ss:Vertical=\"Center\"/><Font ss:FontName=\"微软雅黑\" ss:Size=\"11\" ss:Bold=\"1\" ss:Color=\"#FFFFFF\"/><Interior ss:Color=\"#2F5597\" ss:Pattern=\"Solid\"/></Style>"
        print "<Style ss:ID=\"subtitle\"><Alignment ss:Vertical=\"Center\"/><Font " f " ss:Bold=\"1\" ss:Color=\"#1F3864\"/><Interior ss:Color=\"#FCE4D6\" ss:Pattern=\"Solid\"/></Style>"
        print "<Style ss:ID=\"hdr\">" b "<Font " f " ss:Bold=\"1\"/><Interior ss:Color=\"#D9E1F2\" ss:Pattern=\"Solid\"/></Style>"
        print "<Style ss:ID=\"hdr2\">" b "<Font " f " ss:Color=\"#595959\"/><Interior ss:Color=\"#EDF1F9\" ss:Pattern=\"Solid\"/></Style>"
        print "<Style ss:ID=\"cell\">" b "</Style>"
        print "<Style ss:ID=\"na\">" b "<Font " f " ss:Color=\"#A6A6A6\"/></Style>"
        print "<Style ss:ID=\"bad\">" b "<Font " f " ss:Bold=\"1\" ss:Color=\"#C00000\"/></Style>"
        print "</Styles>"
        print "<Worksheet ss:Name=\"硬件信息\"><Table>"
        for (j=1;j<=maxc;j++) { w=W[j]; if (w<8) w=8; if (w>45) w=45; printf "<Column ss:Width=\"%d\"/>\n", w*6.5+12 }
        for (i=1;i<=no;i++) print out[i]
        print "</Table><WorksheetOptions xmlns=\"urn:schemas-microsoft-com:office:excel\"><DoNotDisplayGridlines/></WorksheetOptions></Worksheet></Workbook>"
    }' "$rows" > "$file" && echo "excel: $file" >&2
}

collect_hardware() {
    reset_x
    init_host_common "$@"
    if [ "$#" -eq 0 ] && [ "$IMAGE_TYPE" != "装机版" ]; then
        ASSET_STATUS=""
    fi
    if [ "$COLLECTOR_WORKER" = 1 ]; then save_progress || exit 1; fi
    if [ "$MACHINE_TYPE" = vm ]; then
        get_cpuinfo
        get_diskinfo
        get_nicinfo
        get_gpuinfo
        get_osinfo
        get_biosinfo
        get_vm_hostinfo
    else
        get_cpuinfo
        get_memoryinfo
        get_diskinfo
        get_nicinfo
        get_opticinfo
        get_raidcard
        get_gpuinfo
        get_boardinfo
        get_biosinfo
        get_bmcinfo
        get_psuinfo
        get_osinfo
        get_hostinfo
    fi
}

finish_batch() {
    local summary=$1 k field_json field_text details
    if [ -z "$summary" ]; then
        for k in "${!CNT[@]}"; do summary+="$k=${CNT[$k]} "; done
    fi
    encode_field "machine_type=$MACHINE_TYPE sys_sn=$SYS_SN sys_version=$SYS_VERSION asset_status=$ASSET_STATUS $summary"
    details=$field_text
    if [ "$DRY_RUN" -eq 1 ]; then
        # 调试模式：标准输出只保留 JSON，汇总信息和 Excel 路径打到 stderr
        printf 'done: %s\n' "$details" >&2
        if [ "$HWINFO_JSON_ONLY" != 1 ]; then write_xls; fi
    else
        printf 'done: rid=%s %s\n' "$REPORT_ID" "$details"
        echo "report: url=$REPORT_URL total=$((REPORT_OK + REPORT_FAIL)) ok=$REPORT_OK fail=$REPORT_FAIL"
        if [ "$REPORT_FAIL" -gt 0 ]; then
            echo "上报失败明细（原始 JSON 见 ${logfile}.fail）:"
            for f in "${REPORT_FAIL_LIST[@]}"; do printf '  %s\n' "$f"; done
        fi
        if [ -n "$COLLECTION_ERRORS" ]; then
            echo "采集不完整: $COLLECTION_ERRORS" >&2
        fi
        if [ "$REPORT_FAIL" -gt 0 ] || [ -n "$COLLECTION_ERRORS" ]; then
            exit 1
        fi
    fi
}

# 不重新执行引起阻塞的 DMI、FRU、SMART 等命令。汇总只使用同批已保存的身份和发送结果。
recover_host() {
    local sn source
    RECOVER_HOST=1
    if [ -n "$PENDING_COMPONENT" ]; then
        REPORT_FAIL=$((REPORT_FAIL + 1))
        FAILED_COMPONENTS+="${FAILED_COMPONENTS:+,}$COMPONENT_COUNT=$PENDING_COMPONENT"
        collection_error report_interrupted
        # 请求可能已经抵达服务端，留存同一个 rid/idx，不能自动判定为未收到。
        if ! grep -Fq -- "$PENDING_JSON" "${logfile}.fail" 2>/dev/null; then
            printf '%s\x01%s\x01%s\x01%s\n' "$(date '+%F %T')" "$PENDING_COMPONENT" \
                "请求中断，未确认应答" "$PENDING_JSON" >> "${logfile}.fail"
        fi
    fi
    collection_error "$1"
    reset_x
    sn=$HOST_SN; source=${HOST_SN_SOURCE:-unavailable}
    if [ "$MACHINE_TYPE" = vm ] && [ -z "$sn" ] && ! is_junk "$SYS_SN"; then
        sn=$SYS_SN; source=system_sn
    fi
    ext sn_src "$source"
    if [ -n "$FRU_SYSTEM" ]; then host_label_fru; fi
    ext image_type "$IMAGE_TYPE"
    ext disk_count "$DISK_COUNT"
    emit Host "${SYS_MFT:-NULL}" "$sn" "${SYS_MOD:-NULL}" NULL NULL
    echo "采集异常收尾: rid=$REPORT_ID err=$COLLECTION_ERRORS sent=$REPORT_OK fail=$REPORT_FAIL" >&2
}

# 独立进程组允许停止阻塞中的探测及其子进程，不影响插件或其他批次。
stop_collection() {
    trap '' USR1 TERM HUP INT
    stop_reason=$1
    if [ -n "$worker" ]; then
        kill -TERM -- "-$worker" 2>/dev/null || kill -TERM "$worker" 2>/dev/null
    fi
}

supervise_collection() {
    local worker="" timer="" remaining stop_reason="" field PENDING_COMPONENT="" PENDING_JSON=""
    local sn message line summary failure
    trap 'stop_collection host_timeout' USR1
    trap 'stop_collection host_interrupted' TERM HUP INT
    set -m
    (
        set +m
        trap - EXIT
        exec 9>&-
        COLLECTOR_WORKER=1
        collect_hardware "$@"
    ) &
    worker=$!
    # Bash 的 wait 可以被信号打断。为计时器单独建组，正常完成时一并取消 sleep。
    if [ -n "$HWINFO_DEADLINE" ]; then
        remaining=$((HWINFO_DEADLINE - SECONDS))
        if [ "$remaining" -gt 0 ]; then
            (
                set +m
                trap - EXIT
                exec 9>&-
                sleep "$remaining" || exit 1
                # 监督进程已被外部终止时，不向可能已被复用的 PID 发信号。
                if [ -r /proc/self/stat ]; then
                    read -r _ _ _ parent _ < /proc/self/stat
                    [ "$parent" = "$$" ] || exit 0
                fi
                [ -d "$WORKDIR" ] && kill -USR1 "$$"
            ) &
            timer=$!
        else
            stop_collection host_timeout
        fi
    fi
    set +m
    if [ -z "$stop_reason" ]; then
        wait "$worker"
    fi
    trap '' USR1 TERM HUP INT
    if [ -n "$timer" ]; then
        kill -TERM -- "-$timer" 2>/dev/null
        wait "$timer" 2>/dev/null
    fi
    # wait 被信号打断或采集进程先行退出时，清理仍在等待的同组工具。
    if kill -0 -- "-$worker" 2>/dev/null; then
        kill -TERM -- "-$worker" 2>/dev/null
        sleep 0.2
        kill -KILL -- "-$worker" 2>/dev/null
    fi
    if [ -s "$WORKDIR/progress" ]; then
        {
            for field in "${PROGRESS_FIELDS[@]}"; do
                IFS= read -r -d '' "$field" || break
            done
            if [ "$PENDING_COMPONENT" = Host ]; then
                for field in sn message line summary; do
                    IFS= read -r -d '' "$field" || break
                done
                while IFS= read -r -d '' failure; do REPORT_FAIL_LIST+=("$failure"); done
            fi
        } < "$WORKDIR/progress"
    elif [ "$#" -eq 0 ]; then
        ASSET_STATUS=""
    fi
    if [ "$PENDING_COMPONENT" = Host ]; then
        log_and_report Host "$sn" "$PENDING_JSON" "$message" "$line"
        finish_batch "$summary"
        return 0
    fi
    recover_host "${stop_reason:-host_interrupted}"
    return 1
}

#################### main ####################
COLLECTOR_WORKER=0
RECOVER_HOST=0
init_node_identity
if [ "$DRY_RUN" -eq 1 ]; then
    collect_hardware "$@"
    finish_batch
else
    supervise_collection "$@"
fi
