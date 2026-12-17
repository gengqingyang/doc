#!/bin/bash
# version:2026.12.17.1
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
#   8. 网卡 SN 优先取 PCI VPD；MAC 回退时用 id_src 区分永久和当前地址
#   9. 去掉 OS、Fan、IP 三种类型：OS 信息并入 Host 的 ext_info；IP 并入网卡的 ext_info(ipv4/ipv6/ipv6_isp，含 bond/VLAN/macvlan 上层设备)
#  10. firmware cap_gb pci_addr driver link_status poh life_left temperature 不再单独成列，
#      有值时放在 ext_info 最前面；上报字段为 旧 8 个 + disk_interface..asset_status + slot + host_ip..sys_version
#  11. 去掉 BIOS 类型：厂商/版本/发布日期/Revision 并入 Host 的 ext_info(bios_vendor bios_version bios_release_date bios_revision bios_firmware_revision)
#  12. slot 单独成列，表示物理位置：内存 DIMM 槽位、RAID/HBA 下硬盘的 Enclosure:Slot；
#      PCIe 设备(网卡/NVMe/光模块/AOC/DAC/RAID卡/GPU)填 PCIe 物理插槽号(lspci PhySlot)，取不到为空；
#      不再输出 phy_slot，原来 slot 里的逻辑名改放 ext_info：网卡 ifname、NVMe dev、光模块 nic
#  13. 去掉 RaidVolume(RAID 逻辑盘)、FC、IB 三种类型
#  14. Host 的 ext_info.image_type 优先按 /etc/xyapp/.migrate_flag 识别云主机迁移。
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

SCRIPT_VERSION="2026.12.17.2"
REPORT_URL="${HWINFO_REPORT_URL:-http://121.228.177.1/o_edge_server_base_info}"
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

if [ -f /etc/xyapp/hostname ]; then
    host_name=$(cat /etc/xyapp/hostname)
elif [ -f /etc/xyapp/.device_id ]; then
    #snode
    host_name=$(cat /etc/xyapp/.device_id)
elif [ -f /etc/xyapp/.efuse_sn ]; then
    #x86
    host_name=$(cat /etc/xyapp/.efuse_sn)
else
    host_name=$(hostname)
fi

# 超时保护，防止 smartctl/MegaCli/ipmitool 卡死
if command -v timeout >/dev/null 2>&1; then TO="timeout 60"; else TO=""; fi

#################### 依赖安装 ####################
install_deps() {
    local need=() p
    command -v smartctl  >/dev/null 2>&1 || need+=(smartmontools)
    command -v unzip     >/dev/null 2>&1 || need+=(unzip)
    command -v lshw      >/dev/null 2>&1 || need+=(lshw)
    command -v bc        >/dev/null 2>&1 || need+=(bc)
    command -v ethtool   >/dev/null 2>&1 || need+=(ethtool)
    command -v lspci     >/dev/null 2>&1 || need+=(pciutils)
    command -v dmidecode >/dev/null 2>&1 || need+=(dmidecode)
    # ipmitool 默认不装（部分老机器加载 ipmi 模块可能卡顿），需要 BMC 信息时用 INSTALL_IPMITOOL=1 运行
    [ "$INSTALL_IPMITOOL" = 1 ] && ! command -v ipmitool >/dev/null 2>&1 && need+=(ipmitool)
    [ ${#need[@]} -eq 0 ] && return 0
    if [ "$system" = debian ]; then
        [ "$(ps aux | grep -v grep | grep -c -E 'apt-get|dpkg')" -gt 0 ] && return 0
        for p in "${need[@]}"; do $TO apt-get install -y "$p" >/dev/null 2>&1; done
    else
        [ "$(ps aux | grep -v grep | grep -c -E 'yum|dnf')" -gt 0 ] && return 0
        for p in "${need[@]}"; do $TO yum install -y "$p" >/dev/null 2>&1; done
    fi
}
[ "$DRY_RUN" -eq 0 ] && install_deps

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

# 去掉会破坏日志(\x01分隔)和 JSON 的字符，并去首尾空格
clean() {
    local v="$*"
    v=${v//$'\x01'/}; v=${v//\\/}; v=${v//\"/}
    v=${v//$'\r'/}; v=${v//$'\n'/ }; v=${v//$'\t'/ }
    v="${v#"${v%%[![:space:]]*}"}"; v="${v%"${v##*[![:space:]]}"}"
    printf '%s' "$v"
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
nz() { if is_junk "$1"; then echo "$2"; else echo "$1"; fi; }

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
    echo "$v"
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
    local v; v=$(clean "$2")
    [ -z "$v" ] && return 0
    X_EXT="${X_EXT},\"$1\":\"$v\""
}

declare -A CNT
REPORT_OK=0
REPORT_FAIL=0
REPORT_FAIL_LIST=()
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

# 与回收端一致，先建立插槽与 VPD 的对应关系，再归并仅有插槽的端口。
nic_card_count() {
    printf '%s\n' "${NIC_CARDS[@]}" | awk -F '\t' '
        function field(v) {
            v=tolower(v); gsub(/[[:space:]]+/, " ", v); sub(/^ /,"",v); sub(/ $/,"",v)
            return (v ~ /^(0+|-|--|\/|null|unknown|n\/a|none|na|not specified|not available|default string|to be filled by o\.e\.m\.|system serial number|未知)$/) ? "" : v
        }
        {
            sn=serial[NR]=field($1); pos=slot[NR]=field($2); pn[NR]=field($3)
            if (sn=="" && pos=="") missing=1
            if (sn=="" || pos=="") next
            if ((pos in bySlot && bySlot[pos]!=sn) || (sn in bySN && bySN[sn]!=pos)) conflict=1
            bySlot[pos]=sn; bySN[sn]=pos
        }
        END {
            for (i=1;i<=NR;i++) {
                sn=serial[i]!="" ? serial[i] : bySlot[slot[i]]
                key=sn!="" ? "vpd:" sn : "slot:" slot[i]
                if (!(key in seen)) { seen[key]=1; count++ }
                if (pn[i]=="") continue
                if (key in part && part[key]!=pn[i]) conflict=1
                part[key]=pn[i]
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
        *",$prefix"_*) state=partial; [ "$count" != 0 ] || count="" ;;
    esac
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
            Nic) NIC_CARDS+=("$(clean "$VPD_SN")"$'\t'"$(clean "$X_SLOT")"$'\t'"$(clean "$VPD_PN")") ;;
            Optic|DAC|AOC) MODULE_COUNT=$((MODULE_COUNT + 1)) ;;
        esac
        COMPONENT_COUNT=$((COMPONENT_COUNT + 1))
        X_EXT+=",\"idx\":$COMPONENT_COUNT"
        return
    fi
    is_junk "$2" && collection_error host_sn
    if [ "$MACHINE_TYPE" = physical ]; then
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
    category_fields Host host 1
    category_fields CPU cpu "$CPU_SOCKETS"
    category_fields Memory memory "$MEM_SLOTS_USED"
    category_fields Disk disk "$DISK_COUNT"
    category_fields Nic nic "$cards"
    category_fields Module optic "$MODULE_COUNT"
    X_EXT+=",\"category_status\":{${states#,}},\"category_count\":{${counts#,}}"
    ext nic_count "${#NIC_CARDS[@]}"
    if [ -n "$COLLECTION_ERRORS" ]; then
        complete=false
        ext collection_errors "$COLLECTION_ERRORS"
    fi
    ext optic_port_status "$OPTIC_PORT_STATUS"
    X_EXT+=",\"collection_complete\":$complete,\"component_count\":$COMPONENT_COUNT"
    X_EXT+=",\"component_report_success\":$REPORT_OK,\"component_report_failed\":$REPORT_FAIL"
}
# 上报一条 JSON，按 curl 返回码 + HTTP 状态码(2xx) 判断成败；
# 失败时打印原因，并把原始 JSON 写入失败日志 ${logfile}.fail（方便补报）
# report_json <htype> <sn> <json>
report_json() {
    local htype=$1 sn=$2 json=$3 out rc code body reason
    out=$(curl -s -w $'\n%{http_code}' --connect-timeout 5 --max-time 10 --retry 2 \
        -H "Content-type: application/json" -X POST -d "$json" "$REPORT_URL" 2>/dev/null)
    rc=$?
    code=${out##*$'\n'}; body=${out%$'\n'*}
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
    body=$(printf '%s' "$body" | tr -d '\r\n' | cut -c1-200)
    [ -n "$body" ] && reason+=" resp=$body"
    REPORT_FAIL=$((REPORT_FAIL + 1))
    REPORT_FAIL_LIST+=("${htype} SN:${sn} -> ${reason}")
    echo "  !! 上报失败: ${htype} SN:${sn} -> ${reason}" >&2
    printf '%s\x01%s\x01%s\x01%s\n' "$(date +%F" "%T)" "$htype" "$reason" "$json" >> "${logfile}.fail"
    return 1
}

# emit <hardware_type> <manufacturer> <sn> <model> <son_type> <specification>
emit() {
    local htype mft sn mod stype spec status extinfo line json v i
    htype=$(clean "$1"); mft=$(clean "$2"); sn=$(clean "$3")
    mod=$(clean "$4"); stype=$(clean "$5"); spec=$(clean "$6")
    # asset_status = 资产生命周期状态（参数指定），与 nee_get_hwinfo.sh 一致；配件故障只体现在 disk_health
    status=$ASSET_STATUS
    # 已采集的零值合并为一项，缺失的计数不推断为零。
    [ -n "$X_ZERO" ] && ext zero "${X_ZERO#,}"
    local k fv pre=""
    for k in "${EXT_FIRST_KEYS[@]}"; do
        case $k in
            firmware) fv=$X_FW ;; cap_gb) fv=$X_CAP ;; pci_addr) fv=$X_PCI ;;
            driver) fv=$X_DRIVER ;; link_status) fv=$X_LINK ;; poh) fv=$X_POH ;;
            life_left) fv=$X_LIFE ;; temperature) fv=$X_TEMP ;; *) fv="" ;;
        esac
        fv=$(clean "$fv"); [ -n "$fv" ] && pre="${pre},\"$k\":\"$fv\""
    done
    batch_fields "$htype" "$sn"
    X_EXT="${pre}${X_EXT}"
    extinfo=""; [ -n "$X_EXT" ] && extinfo="{${X_EXT#,}}"
    # 9~13 号字段取不到时填 UNKNOWN（与 nee_get_hwinfo.sh 一致），其余新字段取不到时为空
    local f_iface f_form f_rpm f_mem f_health
    f_iface=$(clean "$X_IFACE");   f_iface=${f_iface:-UNKNOWN}
    f_form=$(clean "$X_FORM");     f_form=${f_form:-UNKNOWN}
    f_rpm=$(clean "$X_RPM");       f_rpm=${f_rpm:-UNKNOWN}
    f_mem=$(clean "$X_MEMFREQ");   f_mem=${f_mem:-UNKNOWN}
    f_health=$(clean "$X_HEALTH"); f_health=${f_health:-UNKNOWN}
    local -a extra=(
        "$f_iface" "$f_form" "$f_rpm" "$f_mem" "$f_health" "$status" "$(clean "$X_SLOT")"
        "$HOST_IP" "$MACHINE_TYPE" "$SCRIPT_VERSION" "$extinfo" "$SYS_SN" "$SYS_VERSION"
    )

    # 上报 JSON：旧 key 保持不变，新字段 key = 表字段名
    json="{\"host\":\"$HOST\",\"htype\":\"$htype\",\"manuf\":\"$mft\",\"sn\":\"$sn\",\"model\":\"$mod\",\"stype\":\"$stype\",\"spec\":\"$spec\""
    for i in "${!EXTRA_KEYS[@]}"; do
        v=${extra[$i]}; v=${v//\"/\\\"}
        json+=",\"${EXTRA_KEYS[$i]}\":\"$v\""
    done
    json+="}"

    if [ "$DRY_RUN" -eq 1 ]; then
        # 调试模式：标准输出只打印 JSON（每条一行，可直接 | jq），同时记录一行 TSV 供生成 Excel
        echo "$json"
        line="${htype}"$'\t'"${mft}"$'\t'"${sn}"$'\t'"${mod}"$'\t'"${stype}"$'\t'"${spec}"
        for v in "${extra[@]}"; do line+=$'\t'"$v"; done
        echo "$line" >> "$WORKDIR/xls_rows.tsv"
    else
        # 控制台输出
        line="${HOST}, Hardware_type:${htype}, Manufacturer:${mft}, SN:${sn}, Model:${mod}, Type:${stype}, Form:${spec}"
        for i in "${!EXTRA_KEYS[@]}"; do
            case "${EXTRA_KEYS[$i]}" in host_ip|machine_type|script_version|asset_status|sys_sn|sys_version) continue ;; esac
            [ -n "${extra[$i]}" ] && [ "${extra[$i]}" != UNKNOWN ] && line+=", ${EXTRA_KEYS[$i]}:${extra[$i]}"
        done
        line+=", AssetStatus:${status}"
        echo "$line"
        # 日志：\x01 分隔，字段顺序 = 表字段顺序
        line="${report_time}"$'\x01'"${HOST}"$'\x01'"${htype}"$'\x01'"${mft}"$'\x01'"${sn}"$'\x01'"${mod}"$'\x01'"${stype}"$'\x01'"${spec}"
        for v in "${extra[@]}"; do line+=$'\x01'"$v"; done
        echo "$line" >> "$logfile"
        report_json "$htype" "$sn" "$json"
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

init_host_common() {
    HOST=$(clean "$host_name")
    # 业务系统字段：设备 SN 和系统版本，按文件内容原样上报，文件不存在时为空
    SYS_SN=$(clean "$(cat /etc/xyapp/.efuse_sn 2>/dev/null)")
    SYS_VERSION=$(clean "$(cat /.sysver 2>/dev/null)")
    IMAGE_TYPE=$(detect_image_type)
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
    if echo "$SYS_MFT" | grep -Eqw "Alibaba|Baidu|Vmware|ctyun"; then
        MACHINE_TYPE=vm
    elif echo "$SYS_MFT $SYS_MOD" | grep -Eqi "VMware|QEMU|KVM|OpenStack|Xen|VirtualBox|Bochs|Alibaba Cloud|Tencent Cloud|Amazon EC2|Google Compute|Microsoft Corporation Virtual|ctyun|JDCloud|UCloud|Volcengine"; then
        MACHINE_TYPE=vm
    elif command -v systemd-detect-virt >/dev/null 2>&1 && systemd-detect-virt --vm -q 2>/dev/null; then
        MACHINE_TYPE=vm
    else
        MACHINE_TYPE=physical
    fi
    if [ "$MACHINE_TYPE" = vm ]; then
        # 云主机厂商：云厂商简称；型号：产品名（如 Alibaba Cloud ECS / OpenStack Nova / KVM Virtual Machine），
        # 取不到时用虚拟化类型。旧规则取主机名前两段（如 c-henan），不是型号，已修正
        VM_MFT=$(vendor_short "$SYS_MFT"); VM_MFT=${VM_MFT:-NULL}
        VM_MOD=$SYS_MOD
        if is_junk "$VM_MOD"; then
            VM_MOD=$(systemd-detect-virt --vm 2>/dev/null | tr 'a-z' 'A-Z')
            { [ -z "$VM_MOD" ] || [ "$VM_MOD" = NONE ]; } && VM_MOD=NULL
        fi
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

# 每块盘只执行一次 smartctl，后续 grep 都从缓存中取
smart_load() {
    SMART_ARGS=("$@"); SMART_RC=0
    SMART=$($TO smartctl -a "$@" 2>/dev/null) || SMART_RC=$?
}
sm() { printf '%s\n' "$SMART" | grep "$@"; }
smart_serial() { sm -iE '^[[:space:]]*Serial [Nn]umber[[:space:]]*:' | head -1 | cut -d: -f2- | trim; }

# 检测最终采用的读取结果，避免把探测空槽或中间重试当作缺盘。
# smartctl 位 0~2 为命令或读取失败，位 3~7 为健康和历史告警。
check_smart_read() {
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
    X_DISK_BYTES=$(sm -E '^(User Capacity|Total NVM Capacity|Namespace 1 Size/Capacity):' | awk -F: '
        {v=$2; sub(/^[[:space:]]+/,"",v); split(v,a,/ +/); gsub(/,/,"",a[1])
         if (a[1] ~ /^[0-9]+$/ && a[1]+0 > 0 && (a[2]=="bytes" || a[2] ~ /^\[/ || a[2]=="")) {print a[1]; exit}}')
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
    local normalized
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
    if [[ "$MOD" =~ [0-9][[:space:]]*[mMgGtT][iI]?[bB] ]]; then
        normalized=$(disk_model_without_specs "$MOD")
        if [ "$normalized" != "$MOD" ]; then
            ext model_raw "$MOD"
            MOD=$normalized
        fi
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
    check_smart_read
    if sm -E "Model Family" | grep -Eiq "Intel"; then
        MFT=Intel
    elif sm -i "Model" | grep -Eiq "TOSHIBA|MG04ACA600E"; then
        MFT=TOSHIBA
    else
        MFT=$(sm -E "Model Family" | tr -s " " | awk -F":" '{print $2}' | awk '{print $1}')
    fi
    is_junk "$MFT" && MFT=$(printf '%s\n' "$SMART" | kv Vendor | awk '{print $1}')
    MOD=$(smart_disk_model)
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
    disk_serial "$method" smartctl "$(smart_serial)" "$fallback" "$dev"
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
    disk_capacity smart "$SIZE" "${X_DISK_BYTES:-$(blk_bytes "$dev")}"
    disk_emit
}

get_diskinfo_sas() {
    line=$*
    if echo $line | grep -qi MB; then
        SIZE=$(echo $line | grep -Eo "[0-9]+/[0-9]+" | awk -F"/" '{print $1 "MB"}')
    elif echo $line | grep -qi GB; then
        SIZE=$(echo $line | grep -Eo "[0-9]+/[0-9]+" | awk -F"/" '{print $1 "GB"}')
    else
        SIZE=$(echo $line | grep -Eo "[0-9]+/[0-9]+" | awk -F"/" '{print $1}')
    fi
    MFT=$(echo $line | awk -F"," '{print $2}' | awk -F":" '{print $2}' | trim)
    MOD=$(echo $line | awk -F"," '{print $3}' | awk -F":" '{print $2}' | trim)
    if echo $MOD | grep -iq intel; then
        MOD=$(echo $MOD | awk '{print $2}' | trim)
    fi
    SN=$(echo $line | awk -F"," '{print $4}' | awk -F":" '{print $2}' | trim)
    # IRCU 的 Model Number 可能只有 16 字节，用同一序列号的 SMART 完整型号。
    local smart_sn smart_model
    smart_sn=$(smart_serial)
    # IRCU 按序列号关联设备，模糊匹配的结果不能直接覆盖控制器序列号。
    disk_serial ircu ircu "$SN" slot "$X_SLOT"
    if [ -n "$SN" ] && [ "$SN" = "$smart_sn" ]; then
        smart_model=$(smart_disk_model)
        is_junk "$smart_model" || MOD=$smart_model
    fi
    if echo $line | grep -qi SSD; then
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
    if [ -z "$SN" ] || [ "$SN" != "$smart_sn" ]; then X_DISK_BYTES=""; fi
    disk_capacity raid "$SIZE" "$X_DISK_BYTES"
    disk_emit
}

# Dell MegaRAID SAS 1078
get_diskinfo_mega() {
    smart_load -d megaraid,$1 $MR_DEV
    check_smart_read
    if sm -E "Model Family" | grep -Eiq "Intel"; then
        MFT=Intel
    elif sm -i "Model" | grep -Eiq "TOSHIBA"; then
        MFT=TOSHIBA
    else
        MFT=$(sm -E "Model Family" | awk -F":" '{print $2}' | trim)
    fi
    is_junk "$MFT" && MFT=$(printf '%s\n' "$SMART" | kv Vendor)
    MOD=$(smart_disk_model)
    MEDIA=$(sm -E "Rotation Rate" | awk -F":" '{print $2}')
    disk_serial megacli_1078 smartctl "$(smart_serial)" slot "$1"
    SIZE=$(sm -E "Capacity" | grep -Eio "[0-9.]* TB|[0-9]* GB")
    [ ! -n "$MFT" ] && MFT=NULL
    [ ! -n "$MOD" ] && MOD=NULL
    if echo $MFT | grep -iq SSD || echo $MEDIA | grep -iq Solid; then
        TYPE=SSD
    else
        TYPE=HDD
    fi
    smart_ext
    [ -z "$X_SLOT" ] && X_SLOT=$1
    disk_capacity smart "$SIZE" "$X_DISK_BYTES"
    disk_emit
}

# MegaCli -PDList 的一块盘
get_diskinfo_mega2() {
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
        ext sn_raw "$SN"
        SN=${BASH_REMATCH[1]}; MOD=${BASH_REMATCH[2]}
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
    disk_serial megacli "$source" "$SN" slot "${X_SLOT:-NULL}"
    SIZE=$(printf '%s\n' "$line" | awk -F, '{sub(/^Raw Size:[[:space:]]*/,"",$2); sub(/[[:space:]]*\[.*/,"",$2); print $2}')
    [ ! -n "$MFT" ] && MFT=NULL
    [ ! -n "$MOD" ] && MOD=NULL
    disk_capacity raid "$SIZE" "$X_DISK_BYTES"
    echo $line | awk -F"," '{print $4}' | grep -iq solid && TYPE=SSD || TYPE=HDD
    [[ "$MOD" == *SSD* ]] && TYPE=SSD
    disk_emit
}

get_diskinfo_nvme() {
    local dev=$1 p
    smart_load /dev/$dev
    check_smart_read
    # 厂商/型号/容量/SN 取法与 nee_get_hwinfo.sh 一致：型号取完整 Model Number，厂商按型号识别
    MOD=$(smart_disk_model)
    [ -z "$MOD" ] && MOD=$(printf '%s\n' "$SMART" | kv Model)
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
        MFT=$(sm -iE '^[[:space:]]*(Model Family|Vendor)[[:space:]]*:' | awk -F: '{print $2}' | awk 'NF {print $1; exit}')
        is_junk "$MFT" && MFT=$(sm -iE '^[[:space:]]*PCI Vendor(/Subsystem)? ID:' | awk '{print $NF; exit}')
    fi
    SIZE=$(sm -E "Total NVM Capacity|Namespace 1 Size/Capacity|User Capacity|Capacity" | head -1 | grep -Eo "[0-9]+\.?[0-9]* TB|[0-9]+\.?[0-9]* GB")
    disk_serial nvme smartctl "$(smart_serial)" device "$dev"
    [ ! -n "$MFT" ] && MFT=NULL
    [ ! -n "$MOD" ] && MOD=$dev
    TYPE=SSD
    smart_ext
    X_IFACE=NVMe; X_RPM=0
    p=$(readlink -f /sys/block/$dev/device/device 2>/dev/null); p=${p##*/}
    echo "$p" | grep -Eq '^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-9]$' && X_PCI=$p
    # slot = 物理插槽（PCIe PhySlot）；盘符放 ext_info.dev
    X_SLOT=$(pci_physlot "$X_PCI")
    ext dev "$dev"
    disk_capacity smart "$SIZE" "${X_DISK_BYTES:-$(blk_bytes "$dev")}"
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
    local rc=0 listing=""
    local host_map_error=0
    local -a MR_HOSTS
    if [ ! -x $MEGACLI ]; then
        if command -v MegaCli64 >/dev/null 2>&1; then MEGACLI=$(command -v MegaCli64)
        elif [ "$DRY_RUN" -eq 0 ]; then
            wget -q http://thunder:xunlei@apt.sandai.net/basic_setup/dkj/MegeCli_inst.sh -O /tmp/MegeCli_inst.sh && sh /tmp/MegeCli_inst.sh >/dev/null 2>&1
        fi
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

    if [ -x $MEGACLI ] && [ "$host_map_error" -eq 0 ] && echo "$pci" | grep -i "MegaRAID SAS 1078" | grep -q Dell; then
        listing=$($TO $MEGACLI -LdPdInfo -aALL -NoLog 2>/dev/null) || rc=$?
        for slot in $(echo "$listing" | awk '/Slot Number/ {print $3}'); do
            reset_x; get_diskinfo_mega $slot; cnt=$((cnt + 1))
        done
    elif [ -x $MEGACLI ]; then
        $TO $MEGACLI -PDList -aALL -NoLog 2>/dev/null | awk '
            function out() { if(!has) return;
                print ad "|" F["Enclosure Device ID"] "|" F["Slot Number"] "|" F["Device Id"] "|" F["PD Type"] "|" F["Raw Size"] "|" F["Inquiry Data"] "|" F["Media Type"] "|" F["Firmware state"] "|" F["Media Error Count"] "|" F["Predictive Failure Count"] "|" F["Device Firmware Level"];
                has=0; split("",F) }
            /^[ \t]*Adapter #/ { out(); ad=$0; sub(/^[ \t]*Adapter #[ \t]*/,"",ad); sub(/:.*/,"",ad); gsub(/[ \t]/,"",ad); next }
            /^[ \t]*Enclosure Device ID/ { out(); has=1 }
            { i=index($0,":"); if(!i || !has) next; k=substr($0,1,i-1); v=substr($0,i+1);
              gsub(/^[ \t]+|[ \t]+$/,"",k); gsub(/^[ \t]+|[ \t]+$/,"",v); gsub(/\|/," ",v); if(!(k in F)) F[k]=v }
            END { out() }' > $WORKDIR/mega_pd.txt
        rc=$(( PIPESTATUS[0] | PIPESTATUS[1] ))
        while IFS='|' read -r -u 3 ad enc slot did pdtype raw inq media fwstate merr pfail fwlvl; do
            if [ -z "$did$inq" ]; then
                case "$fwstate" in *Missing*|*Empty*) ;; *) collection_error disk_megacli_record ;; esac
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
            SMART=""; SMART_ARGS=()
            if [ -n "$dev" ] && [[ "$did" =~ ^[0-9]+$ ]]; then
                smart_load -d "megaraid,$did" "$dev"
                check_smart_read
            elif [ -z "$inq" ]; then
                collection_error disk_megacli_record
            fi
            smart_ext
            [ -z "$X_IFACE" ] && X_IFACE=$pdtype
            [ -z "$X_FW" ] && X_FW=$fwlvl
            case "$fwstate" in *Failed*|*Offline*|*Missing*|*bad*|*Bad*) X_HEALTH=FAILED ;; esac
            [ "${pfail:-0}" -gt 0 ] 2>/dev/null && X_HEALTH=FAILED
            X_SLOT="${enc}:${slot}"
            ext raid_adapter "$ad"; ext device_id "$did"; ext fw_state "$fwstate"
            disk_counter media_error_count me "$merr"
            disk_counter predictive_failure pf "$pfail"
            get_diskinfo_mega2 "$line" "$inq"
            cnt=$((cnt + 1))
        done 3< $WORKDIR/mega_pd.txt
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
    elif [ "$rc" -ne 0 ]; then
        collection_error disk_megacli_partial
    fi
    [ $cnt -gt 0 ] && HANDLED_DRIVERS="$HANDLED_DRIVERS megaraid_sas"
}

# 按 SN 找系统盘符
match_blk_by_sn() {
    [ -z "$1" ] && return 0
    lsblk -dn -o NAME,SERIAL 2>/dev/null | awk -v s="$1" 'NF>=2 && length($2)>=6 && ($2==s || index($2,s) || index(s,$2)) {print $1; exit}'
}

# 按 SN 找 /dev/sgN（RAID 成员盘不暴露盘符时使用），结果缓存
sg_by_sn() {
    [ -z "$1" ] && return 0
    local g s
    if [ ! -f $WORKDIR/sg_map.txt ]; then
        : > $WORKDIR/sg_map.txt
        for g in /dev/sg*; do
            [ -e "$g" ] || continue
            s=$($TO smartctl -i $g 2>/dev/null | grep -iE '^Serial' | awk '{print $NF}')
            [ -z "$s" ] && s=$($TO smartctl -i -d sat $g 2>/dev/null | grep -iE '^Serial' | awk '{print $NF}')
            [ -n "$s" ] && echo "$s $g" >> $WORKDIR/sg_map.txt
        done
    fi
    awk -v s="$1" 'length($1)>=6 && ($1==s || index($1,s) || index(s,$1)) {print $2; exit}' $WORKDIR/sg_map.txt
}

# LSI SAS2/SAS3 HBA(IT/IR) 下的物理盘
collect_ircu() {
    local tool=$1 url=$2 c enc slot state size mft mod fw sn guid proto dtype line d
    local expected=$3 controller_count=0 disk_count
    if ! command -v $tool >/dev/null 2>&1 && [ "$DRY_RUN" -eq 0 ]; then
        wget -q "$url" -O /usr/bin/$tool && chmod 755 /usr/bin/$tool
    fi
    command -v $tool >/dev/null 2>&1 || { collection_error disk_ircu_missing; return 0; }
    local ctrls listing
    listing=$($TO $tool LIST 2>/dev/null) || collection_error disk_ircu_list
    ctrls=$(echo "$listing" | awk '$1 ~ /^[0-9]+$/ && NF>3 && !seen[$1]++ {print $1}')
    if [ -z "$ctrls" ]; then
        collection_error disk_ircu_list
        ctrls=0
    fi
    for c in $ctrls; do
        controller_count=$((controller_count + 1))
        disk_count=0
        $TO $tool $c DISPLAY 2>/dev/null | awk '
            function out() { if(hd) print F["Enclosure #"] "|" F["Slot #"] "|" F["State"] "|" F["Size (in MB)/(in sectors)"] "|" F["Manufacturer"] "|" F["Model Number"] "|" F["Firmware Revision"] "|" F["Serial No"] "|" F["GUID"] "|" F["Protocol"] "|" F["Drive Type"]; hd=0; split("",F) }
            /^[ \t]*Device is a/ { out(); hd = ($0 ~ /Hard disk/); next }
            /information/ { out(); next }
            hd { i=index($0,":"); if(!i) next; k=substr($0,1,i-1); v=substr($0,i+1);
                 gsub(/^[ \t]+|[ \t]+$/,"",k); gsub(/^[ \t]+|[ \t]+$/,"",v); gsub(/\|/," ",v); F[k]=v }
            END { out() }' > $WORKDIR/ircu_$c.txt
        (( PIPESTATUS[0] == 0 && PIPESTATUS[1] == 0 )) || collection_error disk_ircu_display
        while IFS='|' read -r -u 3 enc slot state size mft mod fw sn guid proto dtype; do
            if [ -z "$sn$mod$guid" ]; then
                collection_error disk_ircu_record
                continue
            fi
            reset_x; SMART=""; SMART_ARGS=()
            line="Size (in MB)/(in sectors) : $size,Manufacturer : $mft,Model Number : $mod,Serial No : $sn,Drive Type : $dtype"
            d=$(match_blk_by_sn "$sn")
            if [ -n "$d" ]; then
                smart_load /dev/$d; ext dev "$d"
            else
                # IR 卷的成员盘没有盘符，通过 /dev/sgN 读 SMART
                d=$(sg_by_sn "$sn")
                if [ -n "$d" ]; then
                    smart_load $d; sm -qE '^Serial' || smart_load -d sat $d
                    ext dev "$d"
                fi
            fi
            [ -n "$d" ] && check_smart_read
            if [ -n "$d" ]; then
                if ! is_junk "$sn" && [ "$sn" = "$(smart_serial)" ]; then
                    if [[ "$d" = /dev/sg[0-9]* ]]; then
                        # 同一 SCSI 设备可同时由 sg 和 sd 访问。
                        local block_path
                        for block_path in "/sys/class/scsi_generic/${d##*/}/device/block/"*; do
                            [ -e "$block_path" ] && handled_disks="$handled_disks ${block_path##*/}"
                        done
                    elif [[ "$d" != /dev/* ]]; then
                        handled_disks="$handled_disks $d"
                    fi
                else
                    SMART=""; SMART_ARGS=()
                    collection_error disk_ircu_sn_mismatch
                fi
            fi
            smart_ext
            [ -z "$X_IFACE" ] && X_IFACE=$proto
            [ -z "$X_FW" ] && X_FW=$fw
            case "$state" in *FLD*|*Failed*|*MIS*|*Missing*) X_HEALTH=FAILED ;; esac
            X_SLOT="${enc}:${slot}"
            ext controller "$c"; ext state "$state"; ext guid "$guid"
            get_diskinfo_sas "$line"
            disk_count=$((disk_count + 1))
        done 3< $WORKDIR/ircu_$c.txt
        [ "$disk_count" -eq 0 ] && collection_error disk_ircu_empty
    done
    [ "$controller_count" -lt "$expected" ] && collection_error disk_ircu_coverage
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
    local dev drv
    for dev in $(grep -Ev '^(nvme|mmcblk)' $WORKDIR/disks.txt); do
        case " $handled_disks " in *" $dev "*) continue ;; esac
        drv=$(scsi_driver_of $dev)
        if [ -n "$drv" ] && echo " $HANDLED_DRIVERS " | grep -q " $drv "; then continue; fi
        is_raid_volume $dev && continue
        reset_x
        get_diskinfo_smartctl $dev
    done
}

get_diskinfo() {
    local dev pci mega sas2 sas3 smart_array handled_disks=""
    # 获取系统能识别到的磁盘（排除光驱/loop/zram/软RAID/eMMC 的 boot、rpmb 分区等）
    lsblk -dn -o NAME,TYPE 2>/dev/null | awk '$2=="disk"{print $1}' \
        | grep -Ev '^(sr|fd|loop|zram|ram|nbd|rbd|drbd|dm-|md)|boot[0-9]+$|rpmb$' | sort -u > $WORKDIR/disks.txt
    (( PIPESTATUS[0] == 0 && PIPESTATUS[1] == 0 && PIPESTATUS[2] <= 1 && PIPESTATUS[3] == 0 )) || collection_error disk_lsblk
    for dev in $(grep '^nvme' $WORKDIR/disks.txt); do reset_x; get_diskinfo_nvme $dev; done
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
    [ "$sas2" -gt 0 ] && collect_ircu sas2ircu http://thunder:xunlei@apt.sandai.net/initos/down/sas/sas2ircu "$sas2"
    [ "$sas3" -gt 0 ] && collect_ircu sas3ircu http://thunder:xunlei@apt.sandai.net/initos/down/sas/sas3ircu "$sas3"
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
get_cpuinfo() {
    reset_x
    local lc v cpu_sockets cpu_threads="" spec=""
    lc=$(lscpu 2>/dev/null)
    # 厂商：Vendor ID（GenuineIntel / AuthenticAMD）转成厂商名，原值记 ext_info.vendor_id
    MFT=$(vendor_short "$(echo "$lc" | kv "Vendor ID")"); MFT=${MFT:-NULL}
    ext vendor_id "$(echo "$lc" | kv "Vendor ID")"
    MOD=$(echo "$lc" | kv "Model name")
    [ -z "$MOD" ] && MOD=$(grep -i "model name" /proc/cpuinfo | head -1 | cut -d: -f2- | trim)
    cpu_sockets=$(echo "$lc" | kv "Socket(s)")
    if ! [[ $cpu_sockets =~ ^[1-9][0-9]*$ ]]; then
        cpu_sockets=$(dmi_blocks 4 "Status" | grep -ci '^Populated')
        [ "$cpu_sockets" -gt 0 ] 2>/dev/null || cpu_sockets=""
    fi
    CPU_TOTAL=$(echo "$lc" | kv "CPU(s)")
    [ "$CPU_TOTAL" -gt 0 ] 2>/dev/null || CPU_TOTAL=$(grep -c '^processor' /proc/cpuinfo)
    if [ -n "$cpu_sockets" ] && [[ $CPU_TOTAL =~ ^[1-9][0-9]*$ ]]; then
        cpu_threads=$((CPU_TOTAL / cpu_sockets))
    fi
    SN=NULL
    # CPU 按整机汇总。只有单路可用一条 SN 标识，多路按 DMI 插槽记录。
    local cpu_status cpu_slot cpu_sn cpu_n=0 serials="" source=unavailable
    if [ "$MACHINE_TYPE" = physical ]; then
        while IFS='|' read -r cpu_status cpu_slot cpu_sn; do
            [[ "$cpu_status" = Populated* ]] || continue
            cpu_n=$((cpu_n + 1))
            is_junk "$cpu_sn" && continue
            serials+="${serials:+,}${cpu_slot:-$cpu_n}=$cpu_sn"
            SN=$cpu_sn
        done < <(dmi_blocks 4 "Status" "Socket Designation" "Serial Number")
        if [ "$cpu_sockets" = 1 ] && [ "$cpu_n" = 1 ] && [ -n "$serials" ]; then
            source=dmi_serial
        else
            SN=NULL
            if [ -n "$serials" ]; then
                ext socket_serials "$serials"
                source=per_socket
            fi
        fi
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
    # 规格：每路核数（旧规则为每路线程数，开超线程时比实际核数大一倍）；取不到核数时沿用每路线程数
    if [ "$v" -gt 0 ] 2>/dev/null; then
        spec="${v}C"
    elif [ "$cpu_threads" -gt 0 ] 2>/dev/null; then
        spec="${cpu_threads}C"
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
        if is_junk "$SN"; then
            SN=""; source=unavailable
        else
            source=dmi_serial
        fi
        ext sn_src "$source"
        # 普通内存 id_src 继承 sn_src，汇总记录显式标记 aggregate。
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

#################### 网卡 ####################
list_nics() {
    { ls /sys/class/net/ | grep -E "eth|ens|em|enp|eno|p[0-9]+p[0-9]+" | grep -Ev ":|\.|veth"
      for n in /sys/class/net/*; do [ -e $n/device ] && echo ${n##*/}; done
    } | grep -Ev '^(lo|veth|docker|virbr|br-|tun|tap|bond|team|vnet|cali|flannel|cni|kube|dummy|macvlan|ppp|wg)' \
      | grep -Ev ':|\.' | sort -u
}

# 读网卡 PCI VPD（网卡标签上的 SN/PN），设置 VPD_SN VPD_PN VPD_EC VPD_MN VPD_NAME；多口网卡各端口共用同一份 VPD
nic_vpd() {
    VPD_SN=""; VPD_PN=""; VPD_EC=""; VPD_MN=""; VPD_NAME=""
    [ -n "$1" ] || return 0
    local k v
    while IFS='|' read -r k v; do
        case "$k" in SN) VPD_SN=$v ;; PN) VPD_PN=$v ;; EC) VPD_EC=$v ;; MN) VPD_MN=$v ;; NAME) VPD_NAME=$v ;; esac
    done < <($TO lspci -vv -s "$1" 2>/dev/null | awk '
        /Vital Product Data/ { f=1; next }
        f && (/Capabilities:/ || /Kernel driver/ || /^[ \t]*End[ \t]*$/) { exit }
        # PCI VPD 的产品名可能包含连续 0xff 填充，不能直接写入 UTF-8 JSON。
        f && /Product Name:/ { v=$0; sub(/.*Product Name:[ \t]*/,"",v); gsub(/[^ -~]+/," ",v); gsub(/ +/," ",v); gsub(/^ +| +$/,"",v); print "NAME|" v; next }
        f && match($0, /\[(SN|PN|EC|MN)\]/) { k=substr($0,RSTART+1,2); v=$0; sub(/^[^:]*:[ \t]*/,"",v); gsub(/[ \t]+$/,"",v); print k "|" v }')
    # 占位值：空、N/A、全 0、全 X、全 F 等同一字符重复
    if is_junk "$VPD_SN" || echo "$VPD_SN" | grep -Eqi '^(.)\1+$|^not ?(available|applicable)$'; then VPD_SN=""; fi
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

nic_common() {
    local nic=$1 hw=$2 et info bus pci master cur_mac perm_mac mac_source vendor sv path
    local pci_addr_re='^[[:xdigit:]]{4}:[[:xdigit:]]{2}:[[:xdigit:]]{2}\.[0-7]$'
    cur_mac=$(cat "/sys/class/net/$nic/address" 2>/dev/null)
    perm_mac=$(ethtool -P "$nic" 2>/dev/null | kv "Permanent address")
    valid_nic_mac "$perm_mac" || perm_mac=""
    valid_nic_mac "$cur_mac" || cur_mac=""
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

    info=$(ethtool -i $nic 2>/dev/null)
    X_DRIVER=$(echo "$info" | kv "driver")
    X_FW=$(echo "$info" | kv "firmware-version")
    # 部分驱动版本(如 ixgbe 5.9.x)会带上 Option ROM 版本："0x800003e2, 255.65535.255"，
    # firmware 只保留前半段，保证不同驱动版本下取值一致。
    X_FW=${X_FW%%, *}
    bus=$(echo "$info" | kv "bus-info")
    if ! [[ $bus =~ $pci_addr_re ]]; then
        path=$(readlink -f "/sys/class/net/$nic/device" 2>/dev/null)
        # virtio 网口的 device 指向 PCI 设备下面的 virtioN。
        [[ ${path##*/} =~ ^virtio[0-9]+$ ]] && path=${path%/*}
        bus=${path##*/}
        [[ $bus =~ $pci_addr_re ]] || bus=""
    fi
    X_PCI=$bus
    X_LINK=$(cat "/sys/class/net/$nic/operstate" 2>/dev/null)
    ext ifname "$nic"
    pci=""
    if [ -n "$bus" ]; then
        pci=$(lspci -vmm -D -s "$bus" 2>/dev/null)
        X_SLOT=$(echo "$pci" | kv "PhySlot")
    fi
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
    # 网卡 SN：VPD 优先，取不到用 MAC
    nic_vpd "$bus"
    if is_junk "$NIC_MODEL"; then NIC_MODEL=$(nz "$VPD_NAME" ""); fi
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
        NIC_SN=$eth_mac
        if [ -n "$eth_mac" ]; then ext sn_src mac; else ext sn_src unavailable; fi
        ext id_src "$mac_source"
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
    ports=$(list_nics) || collection_error nic_enumeration
    if [ -z "$ports" ] && [ "$MACHINE_TYPE" = physical ]; then
        collection_error nic_inventory
        return
    fi
    $TO lshw -class network > "$lshwfile" 2>/dev/null
    for nic in $ports; do
        reset_x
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
        emit Nic "${NIC_VENDOR:-NULL}" "${NIC_SN:-NULL}" "${NIC_MODEL:-NULL}" "$stype" "$spec"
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
            if command -v $tool >/dev/null 2>&1; then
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
    [ "$TO" != "timeout 60" ] || TO="timeout 10"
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
    $TO ipmitool fru print 2>/dev/null | awk '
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
    local nic=$1 message=$2 status=$3 ports
    if echo "$message" | grep -Eqi 'no module (present|plugged|inserted|detected)|module (is )?(not present|not plugged|not inserted|absent)'; then
        optic_port_status "$nic" no_module
    elif echo "$message" | grep -Eqi 'not supported|unsupported'; then
        ports=$($TO ethtool "$nic" 2>/dev/null | kv "Supported ports")
        if [[ $ports =~ ^\[[[:space:]]*(TP|MII)([[:space:]]+(TP|MII))?[[:space:]]*\]$ ]]; then
            optic_port_status "$nic" not_applicable
        else
            optic_port_status "$nic" unsupported
            collection_error optic_unsupported
        fi
    elif [ "$status" -eq 124 ]; then
        optic_port_status "$nic" timeout
        collection_error optic_timeout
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
    [ "$TO" != "timeout 60" ] || TO="timeout 5"
    MODULE_COUNT=0
    for nic in $ports; do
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
#     ext_info 明细 —— 紧跟在主表后，把 ext_info 的 JSON 按 key 拆成列，行与主表一一对应（首列为 sn 便于对照；firmware/cap_gb 等也在其中）
write_xls() {
    local rows=$WORKDIR/xls_rows.tsv dir file
    [ -s "$rows" ] || return 0
    dir=${HWINFO_XLS_DIR:-$PWD}
    [ -d "$dir" ] && [ -w "$dir" ] || dir=/tmp
    file="$dir/hwinfo_$(printf '%s' "$HOST" | tr -c 'A-Za-z0-9._-' '_')_${TIME}.xls"
    awk -F'\t' -v host="$HOST" -v host_sn="$HOST_SN" -v host_ip="$HOST_IP" -v mtype="$MACHINE_TYPE" \
        -v sys_sn="$SYS_SN" -v sys_ver="$SYS_VERSION" -v astatus="$ASSET_STATUS" \
        -v sver="$SCRIPT_VERSION" -v rtime="$report_time" -v ekeys="${EXTRA_KEYS[*]}" '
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
              "asset_status=资产状态,slot=槽位,firmware=固件,cap_gb=容量(GB),pci_addr=PCI地址,driver=驱动," \
              "link_status=链路状态,poh=通电时长(h),life_left=剩余寿命(%),temperature=温度(℃)," \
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
        # 拆 ext_info：{"k":"v",...}（值已在 clean() 中去掉了双引号）
        s=$EXTF
        while (match(s, /"[^"]*":"[^"]*"/)) {
            kvp=substr(s, RSTART+1, RLENGTH-2); s=substr(s, RSTART+RLENGTH)
            k=substr(kvp, 1, index(kvp, "\":\"")-1); v=substr(kvp, index(kvp, "\":\"")+3)
            if (!((t,k) in EK)) { EK[t,k]=1; ek[t, ++nek[t]]=k }
            E[t,r,k]=v
        }
    }
    END {
        # 概览区
        n=split("主机名,主机SN,主机IP,机器类型,业务SN,系统版本,资产状态,脚本版本,采集时间", H, ",")
        split(host "\t" host_sn "\t" host_ip "\t" mtype "\t" sys_sn "\t" sys_ver "\t" astatus "\t" sver "\t" rtime, R, "\t")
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

#################### main ####################
reset_x
init_host_common
if [ "$#" -eq 0 ] && [ "$IMAGE_TYPE" != "装机版" ]; then
    ASSET_STATUS=""
fi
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
summary=""
for k in "${!CNT[@]}"; do summary+="$k=${CNT[$k]} "; done
if [ "$DRY_RUN" -eq 1 ]; then
    # 调试模式：标准输出只保留 JSON，汇总信息和 Excel 路径打到 stderr
    echo "done: machine_type=$MACHINE_TYPE sys_sn=$SYS_SN sys_version=$SYS_VERSION asset_status=$ASSET_STATUS $summary" >&2
    if [ "$HWINFO_JSON_ONLY" != 1 ]; then write_xls; fi
else
    echo "done: rid=$REPORT_ID machine_type=$MACHINE_TYPE sys_sn=$SYS_SN sys_version=$SYS_VERSION asset_status=$ASSET_STATUS $summary"
    echo "report: url=$REPORT_URL total=$((REPORT_OK + REPORT_FAIL)) ok=$REPORT_OK fail=$REPORT_FAIL"
    if [ "$REPORT_FAIL" -gt 0 ]; then
        echo "上报失败明细（原始 JSON 见 ${logfile}.fail）:"
        for f in "${REPORT_FAIL_LIST[@]}"; do echo "  $f"; done
    fi
    if [ -n "$COLLECTION_ERRORS" ]; then
        echo "采集不完整: $COLLECTION_ERRORS" >&2
    fi
    if [ "$REPORT_FAIL" -gt 0 ] || [ -n "$COLLECTION_ERRORS" ]; then
        exit 1
    fi
fi
#end
