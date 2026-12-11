#!/bin/bash
# version:2026.12.08
# 2023.12.18 更新支持云主机硬件采集。
# 2024.2.22  解决在debian系统运行时出现的语法错误。
# 2024.6.20  兼容x86系统，主机名使用hostname或sn.
# 2026.11.23 资产管理改造：
#   1. 新增采集类型：Board(主板) BMC PSU(电源) GPU(GPU/加速卡)，云主机补充CPU
#   2. 硬盘补充：接口/尺寸/转速/健康度/固件/通电时长/剩余寿命/温度/槽位；支持 eMMC、HP Smart Array、
#      RAID 卡之外的板载盘、MegaCli 不支持的新 MegaRAID 卡(smartctl --scan 兜底)
#   3. 内存补充：频率/槽位/Rank；网卡补充：驱动/固件/PCI地址/链路状态/当前速率/IP
#   4. 日志字段顺序与表 o_edge_server_base_info_v2 字段顺序一致；保留旧的 8 个字段位置，修正网卡等字段的取值，
#      新字段依次追加在后面；HTTP 上报保留旧 key，新字段 key 与表字段英文名一致
#   5. 新增端口模块(按 ethtool -m 分为 Optic光模块 / AOC线 / DAC线，含 DDM 收发光功率/温度/告警)，整机功耗写入 Host 的 ext_info
#   6. 修复：raid 卡判断 -N 写错、smartctl 漏 -d、网卡最大速率按字符串排序、100Mb 判断用错变量、
#      IPv6 运营商判断永远不命中、lscpu 新版本缩进导致 Socket 取不到、内存 dmidecode 新版本多个 Size 行导致漏采 等
#   7. 与 nee_get_hwinfo.sh(2026.3.5) 统一：asset_status 为资产生命周期状态（由参数指定），日志文件 hwinfo_v2.log，
#      上报地址、硬盘健康度判定规则、9~13 号字段取不到时填 UNKNOWN、mem_freq 格式、NVMe 厂商/型号/容量取法
#   8. 网卡 SN 优先取 PCI VPD 里的网卡标签 SN，取不到时用 MAC；MAC 统一放 ext_info(mac)，ext_info.sn_source 标明来源(vpd/mac)
#   9. 去掉 OS、Fan、IP 三种类型：OS 信息并入 Host 的 ext_info；IP 并入网卡的 ext_info(ipv4/ipv6/ipv6_isp，含 bond/VLAN/macvlan 上层设备)
#  10. firmware capacity_gb pci_addr driver link_status power_on_hours life_left temperature 不再单独成列，
#      有值时放在 ext_info 最前面(key 名不变)；上报字段为 旧 8 个 + disk_interface..asset_status + slot + host_ip..sys_version
#  11. 去掉 BIOS 类型：厂商/版本/发布日期/Revision 并入 Host 的 ext_info(bios_vendor bios_version bios_release_date bios_revision bios_firmware_revision)
#  12. slot 单独成列，表示物理位置：内存 DIMM 槽位、RAID/HBA 下硬盘的 Enclosure:Slot、电源位置；
#      PCIe 设备(网卡/NVMe/光模块/AOC/DAC/RAID卡/GPU)填 PCIe 物理插槽号(lspci PhySlot)，取不到为空；
#      不再输出 phy_slot，原来 slot 里的逻辑名改放 ext_info：网卡 ifname、NVMe dev、光模块 nic
#  13. 去掉 RaidVolume(RAID 逻辑盘)、FC、IB 三种类型
#  14. Host 的 ext_info.image_type 优先按 /etc/xyapp/.migrate_flag 识别云主机迁移。
#      无迁移标识时按 .systype 判断（fastinstall 为装机版，其他为通用镜像）。
#      缺少 .systype 时，加密系统盘为通用镜像，未加密为装机版。
#  15. 上报结果校验：curl 返回码为 0 且 HTTP 状态码为 2xx 才算成功；失败的逐条打印原因，原始 JSON 写入 <日志>.fail，
#      结束时打印 total/ok/fail 汇总和失败明细，有失败时退出码为 1
# 2026.12.08 Host 的 ext_info 精简，只上报：chassis_type chassis_sn asset_tag uuid sku image_type os kernel arch
#      machine_id boot_time uptime_days cpu_sockets cpu_cores cpu_threads mem_installed_gb mem_total_gb mem_slots
#      mem_slots_used disk_total_gb capacity_gb disk_count nic_count psu_count dac_count
#      （去掉 sys_manufacturer sys_product product_version family bios_* cpu_model gpu_count optic_count aoc_count
#        power_watts os_id os_version_id boot_mode virt；第 5、11 条中并入 Host 的功耗/BIOS 信息不再上报）
#      Optic/AOC/DAC 的子类型：Identifier 为 SFP 时按速率细分为 SFP / SFP+(≥8G) / SFP28(≥20G) / SFP56(≥45G)
#      LSI HBA(sas2ircu/sas3ircu) 下的盘先按 GUID(WWN) 匹配盘符/sg 设备，再按 SN；修复 Sun 定制 HGST 等 OEM 盘
#      序列号对不上导致读不到 SMART（转速/尺寸/通电时长/温度为空）
#      LSI HBA 下盘已无响应时判 FAILED，ext_info.fault=no_response：HBA 里型号/SN/容量全空；或 HBA 有信息(缓存)
#      但系统里该盘容量为 0/无块设备且 SMART 读不出
#      MegaRAID(MegaCli) 下的盘容量按 Raw Size 的扇区数换算成十进制（原来直接用 Raw Size，单位实为 GiB/TiB，
#      480GB 报成 447GB、8TB 报成 7.27TB），与 smartctl/sas2ircu 路径口径一致
#      MegaCli 兜底解析：SATA 盘 Inquiry 为 "SN 型号 固件"，原来把型号当厂商、固件当型号（如 WD 8T 报成 model=V1GAW9EQ），
#      能读到 SMART 时以 SMART 型号为准；guess_vendor 补充 WUS/WUH/WD→WDC、ST+数字→SEAGATE、HUH/HUC→HGST
#      内存：电压为 Unknown 等无效值时不上报；Asset Tag 为 "<槽位>_AssetTag" 占位时不上报，
#      其中附带的 SPD 生产日期 "(date:19/04)" 提取为 ext_info.mfg_date（年/周）
#      内存 SN 统一为 0x + 大写十六进制（BIOS 有的带 0x 有的不带）；取不到时的序号、非十六进制 SN 保持原样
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

SCRIPT_VERSION="2026.12.08"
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
  ./get_hwinfo.sh     # 新机房部署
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
    exec 9>/tmp/.get_hwinfo.lock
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
    # ipmitool 默认不装（部分老机器加载 ipmi 模块可能卡顿），需要 BMC/风扇/功耗信息时用 INSTALL_IPMITOOL=1 运行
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
mkdir -p $LOG_DIR
logfile=$LOG_DIR/hwinfo_v2.log$(date "+%Y%m%d")
WORKDIR=$(mktemp -d /tmp/hwInfo_XXXXXX)
trap 'rm -rf "$WORKDIR"' EXIT

# 删除90天以前的日志文件，清理旧版本遗留的临时文件
find $LOG_DIR/ -name 'hwinfo*.log*' -mtime +90 -exec rm -f {} \; 2>/dev/null
rm -f /tmp/memory_details_*.txt /tmp/fdisk_txt /tmp/disk.log /tmp/lshw_short.log /tmp/ipinfo.log /tmp/ipv6info.log 2>/dev/null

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
    v=$(echo "$1" | tr 'A-Z' 'a-z' | tr -d ' ._-')
    case "$v" in
        ""|none|null|unknown|notspecified|notavailable|notprovided|tobefilledbyoem|defaultstring|\
        systemserialnumber|0|00000000|0000000000000000|0123456789|123456789|sernum*|serialnum*|\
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

# 容量字符串转 GB（十进制，近似）："1.92TB" "960 GB" "572325MB" "894.3G"
to_gb() {
    echo "$*" | awk '{ s=toupper($0); gsub(/[ ,]/,"",s);
        if (match(s,/[0-9.]+/)) { n=substr(s,RSTART,RLENGTH)+0; u=substr(s,RSTART+RLENGTH,1);
            if(u=="T") n*=1000; else if(u=="P") n*=1000000; else if(u=="M") n/=1000; else if(u=="K") n/=1000000;
            if(n>=10) printf "%d\n", n+0.5; else if(n>0) printf "%.1f\n", n } }'
}
bytes_to_gb() { [ -n "$1" ] && awk -v b="$1" 'BEGIN{ if(b>0) printf "%d", b/1000000000+0.5 }'; }
# MegaCli Raw Size "447.130 GB [0x37e436b0 Sectors]" → 十进制容量 "480 GB"（与 smartctl 一样保留 3 位有效数字）；
# 取不到扇区数时原样返回
mega_raw_size() {
    local hex; hex=$(echo "$1" | grep -Eo '\[0x[0-9a-fA-F]+ Sectors\]' | grep -Eo '0x[0-9a-fA-F]+')
    [ -z "$hex" ] && { echo "$1"; return 0; }
    awk -v s="$((hex))" 'BEGIN{ b=s*512; if(b>=1e12){v=b/1e12; u="TB"} else {v=b/1e9; u="GB"}
        f=(v<10)?"%.2f %s":(v<100)?"%.1f %s":"%.0f %s"; printf f, v, u }'
}
# RAID 工具输出的是二进制单位（"557.861 GB" 实为 GiB，"457000 MB" 实为 MiB），换算成十进制 GB
bin_to_gb() {
    echo "$*" | awk '{ s=toupper($0); gsub(/[ ,]/,"",s);
        if (match(s,/[0-9.]+/)) { n=substr(s,RSTART,RLENGTH)+0; u=substr(s,RSTART+RLENGTH,1);
            if(u=="T") n*=1099.511627776; else if(u=="G") n*=1.073741824; else if(u=="M") n*=0.001048576;
            if(n>0) printf "%d\n", n+0.5 } }'
}

# dmidecode -s 取值，取不到时读 /sys/class/dmi/id 兜底（ARM/无 dmidecode 场景）
dmi() {
    local v=""
    command -v dmidecode >/dev/null 2>&1 && v=$(dmidecode -s "$1" 2>/dev/null | grep -v "^#" | head -1 | trim)
    [ -z "$v" ] && [ -n "$2" ] && [ -r /sys/class/dmi/id/$2 ] && v=$(head -1 /sys/class/dmi/id/$2 2>/dev/null | trim)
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
}

# PCI 物理槽位号
pci_physlot() { [ -n "$1" ] && lspci -vmm -D -s "$1" 2>/dev/null | kv "PhySlot"; }

#################### 上报 ####################
# 新增字段（顺序与表字段顺序一致，追加在旧 8 个字段之后）
EXTRA_KEYS=(disk_interface disk_form_factor disk_rpm mem_freq disk_health asset_status slot
            host_ip machine_type script_version ext_info sys_sn sys_version)
# 以下字段只对部分类型有意义，不单独成列，有值时放进 ext_info 最前面（key 名不变）
EXT_FIRST_KEYS=(firmware capacity_gb pci_addr driver link_status power_on_hours life_left temperature)

# 各采集函数在调用 emit 前设置以下扩展变量，emit 之后自动清空
reset_x() {
    X_IFACE=""; X_FORM=""; X_RPM=""; X_MEMFREQ=""; X_HEALTH=""; X_STATUS=""
    X_SLOT=""; X_FW=""; X_CAP=""; X_PCI=""; X_DRIVER=""; X_LINK=""
    X_POH=""; X_LIFE=""; X_TEMP=""; X_EXT=""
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
    # 固件/容量/PCI地址/驱动/链路状态/通电时长/剩余寿命/温度 → ext_info 最前面，空值不写
    local k fv pre=""
    for k in "${EXT_FIRST_KEYS[@]}"; do
        case $k in
            firmware) fv=$X_FW ;; capacity_gb) fv=$X_CAP ;; pci_addr) fv=$X_PCI ;;
            driver) fv=$X_DRIVER ;; link_status) fv=$X_LINK ;; power_on_hours) fv=$X_POH ;;
            life_left) fv=$X_LIFE ;; temperature) fv=$X_TEMP ;; *) fv="" ;;
        esac
        fv=$(clean "$fv"); [ -n "$fv" ] && pre="${pre},\"$k\":\"$fv\""
    done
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
    HOST_SN=$(dmi system-serial-number product_serial | trim)
    if is_junk "$HOST_SN"; then
        if [ -r /proc/device-tree/serial-number ]; then
            HOST_SN=$(tr -d '\0' < /proc/device-tree/serial-number)
        elif [ -f /etc/xyapp/.efuse_sn ]; then
            HOST_SN=$(cat /etc/xyapp/.efuse_sn)
        fi
    fi
    HOST_SN=$(clean "$HOST_SN")
    HOST_IP=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
    [ -z "$HOST_IP" ] && HOST_IP=$(hostname -I 2>/dev/null | awk '{print $1}')

    SYS_MFT=$(dmi system-manufacturer sys_vendor)
    SYS_MOD=$(dmi system-product-name product_name)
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
SMART=""; SMART_ARGS=()
DISK_DEDUP=0
DISK_COUNT=0
DISK_CAPS=""
HANDLED_DRIVERS=""
declare -A DISK_SN_SEEN
MEGACLI=/opt/MegaRAID/MegaCli/MegaCli64

# 每块盘只执行一次 smartctl，后续 grep 都从缓存中取
smart_load() { SMART_ARGS=("$@"); SMART=$($TO smartctl -a "$@" 2>/dev/null); }
sm() { printf '%s\n' "$SMART" | grep "$@"; }
# SATA 属性表取值：smart_attr <ID> <列号: 4=当前值 10=原始值>
smart_attr() { printf '%s\n' "$SMART" | awk -v id="$1" -v c="$2" '$1==id && NF>=10 {print $c; exit}'; }

# 硬盘健康度判定（移植自 nee_get_hwinfo.sh 的 check_disk_health，阈值保持一致）
# 输入：$SMART（smartctl -a 输出）  输出：PASSED | FAILED | UNKNOWN
disk_health_check() {
    local out="$SMART" v
    [ -z "$out" ] && { echo UNKNOWN; return 0; }
    if ! echo "$out" | grep -Eiq "Solid State|SSD|NVMe"; then
        # HDD：CRC 错误 >100、离线不可纠正 >0、ATA 错误计数 >10 判故障
        v=$(echo "$out" | grep -i "UDMA_CRC_Error_Count" | awk '{print $NF}')
        [ -n "$v" ] && [ "$v" -gt 100 ] 2>/dev/null && { echo FAILED; return 0; }
        v=$(echo "$out" | grep -i "Offline_Uncorrectable" | awk '{print $NF}')
        [ -n "$v" ] && [ "$v" -gt 0 ] 2>/dev/null && { echo FAILED; return 0; }
        v=$(echo "$out" | grep -i "ATA Error Count:" | awk -F":" '{print $2}' | awk '{print $1}')
        [ -n "$v" ] && [ "$v" -gt 10 ] 2>/dev/null && { echo FAILED; return 0; }
    else
        # SSD：NVMe 已用寿命 >10% 判故障；Wear_Leveling_Count / Media_Wearout_Indicator 当前值 <90 判故障
        # 【待确认】10% 阈值沿用 nee_get_hwinfo.sh，正常使用的 NVMe 也容易超过，是否调整见方案文档第 7 节
        v=$(echo "$out" | grep -i "Percentage Used" | head -1 | awk -F":" '{print $2}' | sed 's/[%[:space:]]*//g')
        if [ -n "$v" ] && [ "$v" -gt 0 ] 2>/dev/null; then
            [ "$v" -gt 10 ] && echo FAILED || echo PASSED
            return 0
        fi
        v=$(echo "$out" | grep -i "Wear_Leveling_Count" | awk '{print $4}')
        if [ -n "$v" ] && [ "$v" -ge 0 ] 2>/dev/null; then
            [ "$v" -ge 90 ] && echo PASSED || echo FAILED
            return 0
        fi
        v=$(echo "$out" | grep -i "Media_Wearout_Indicator" | awk '{print $4}')
        if [ -n "$v" ] && [ "$v" -ge 0 ] 2>/dev/null; then
            [ "$v" -ge 90 ] && echo PASSED || echo FAILED
            return 0
        fi
    fi
    # 通用：重映射扇区 >0、待映射扇区 >0 判故障
    v=$(echo "$out" | grep -i "Reallocated_Sector_Ct" | awk '{print $NF}')
    [ -n "$v" ] && [ "$v" -gt 0 ] 2>/dev/null && { echo FAILED; return 0; }
    v=$(echo "$out" | grep -i "Current_Pending_Sector" | awk '{print $NF}')
    [ -n "$v" ] && [ "$v" -gt 0 ] 2>/dev/null && { echo FAILED; return 0; }
    # SMART 总体自检结果（优先级最低）
    v=$(echo "$out" | grep -i "SMART overall-health" | awk -F":" '{print $2}' | sed 's/^[[:space:]]*//g' | awk '{print $1}')
    if [ -n "$v" ]; then
        echo "$v" | grep -Eiq "PASSED|OK" && echo PASSED || echo FAILED
        return 0
    fi
    # SAS 盘没有 overall-health 行，补充读取 "SMART Health Status"（nee 版本此时为 UNKNOWN）
    v=$(echo "$out" | grep -i "^SMART Health Status:" | cut -d: -f2- | trim)
    if [ -n "$v" ]; then
        [ "$v" = OK ] && echo PASSED || echo FAILED
        return 0
    fi
    echo UNKNOWN
}

# 从 SMART 信息中补充扩展字段
smart_ext() {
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
    # 健康度：PASSED / FAILED / UNKNOWN，判定规则与 nee_get_hwinfo.sh 的 check_disk_health 一致
    v=$(disk_health_check)
    [ "$v" != UNKNOWN ] && X_HEALTH=$v
    v=$(sm -E '^(Firmware Version|Revision):' | head -1 | cut -d: -f2- | trim); [ -n "$v" ] && X_FW=$v
    v=$(sm -E '^(User Capacity|Total NVM Capacity|Namespace 1 Size/Capacity):' | head -1 | cut -d: -f2- | awk '{print $1}' | tr -d ',.')
    [ -n "$v" ] && X_CAP=$(bytes_to_gb "$v")
    # 通电时长(小时)
    v=$(sm -E '^Power On Hours:' | cut -d: -f2 | tr -d ', ')
    [ -z "$v" ] && v=$(smart_attr 9 10 | grep -Eo '^[0-9]+')
    [ -z "$v" ] && v=$(sm -E 'number of hours powered up' | awk -F= '{print int($2)}')
    [ -z "$v" ] && v=$(sm -E 'Accumulated power on time' | grep -Eo '[0-9]+:[0-9]+' | cut -d: -f1)
    X_POH=$v
    # 温度
    v=$(sm -E '^Temperature:' | grep -Eo '[0-9]+' | head -1)
    [ -z "$v" ] && v=$(smart_attr 194 10 | grep -Eo '^[0-9]+')
    [ -z "$v" ] && v=$(smart_attr 190 10 | grep -Eo '^[0-9]+')
    [ -z "$v" ] && v=$(sm -E '^Current Drive Temperature:' | grep -Eo '[0-9]+' | head -1)
    X_TEMP=$v
    # SSD 剩余寿命(%)
    v=$(sm -E '^Percentage Used:|Percentage used endurance indicator:' | grep -Eo '[0-9]+%' | tr -d '%' | head -1)
    if [ -n "$v" ]; then
        X_LIFE=$((100 - v)); [ "$X_LIFE" -lt 0 ] && X_LIFE=0
    elif [ "$X_RPM" = 0 ]; then
        for id in 231 233 202 177 169; do
            v=$(smart_attr $id 4 | sed 's/^0*//')
            if [ -n "$v" ]; then [ "$v" -gt 100 ] 2>/dev/null && v=100; X_LIFE=$v; break; fi
        done
        # OEM 固件（如 HPE 的 Intel SSD）没有寿命属性时，从 Device Statistics 取 "Percentage Used Endurance Indicator"
        if [ -z "$X_LIFE" ] && [ ${#SMART_ARGS[@]} -gt 0 ]; then
            v=$($TO smartctl -l devstat "${SMART_ARGS[@]}" 2>/dev/null | awk '/Percentage Used Endurance Indicator/ {print $4; exit}')
            [ "$v" -ge 0 ] 2>/dev/null && { X_LIFE=$((100 - v)); [ "$X_LIFE" -lt 0 ] && X_LIFE=0; }
        fi
    fi
    # 错误计数
    ext reallocated_sectors "$(smart_attr 5 10)"
    ext pending_sectors "$(smart_attr 197 10)"
    ext uncorrectable "$(smart_attr 198 10)"
    ext crc_errors "$(smart_attr 199 10)"
    ext media_errors "$(sm -E '^Media and Data Integrity Errors:' | cut -d: -f2 | tr -d ', ')"
    ext critical_warning "$(sm -E '^Critical Warning:' | awk '{print $NF}')"
    ext grown_defects "$(sm -E 'Elements in grown defect list' | cut -d: -f2 | trim)"
    ext wwn "$(sm -E '^(LU WWN Device Id|Logical Unit id):' | head -1 | cut -d: -f2- | trim)"
}

blk_tran()  { lsblk -dn -o TRAN /dev/$1 2>/dev/null | trim | tr 'a-z' 'A-Z'; }
blk_cap()   { bytes_to_gb "$(lsblk -dbn -o SIZE /dev/$1 2>/dev/null | trim)"; }
# sdX 所在 SCSI host 的驱动名（megaraid_sas/mpt3sas/hpsa/ahci...）
scsi_driver_of() {
    local h; h=$(readlink -f /sys/block/$1/device 2>/dev/null | grep -Eo 'host[0-9]+' | head -1)
    [ -n "$h" ] && cat /sys/class/scsi_host/$h/proc_name 2>/dev/null
}
# 是否为 RAID 卡虚拟出来的逻辑盘
is_raid_volume() {
    local vm
    vm="$(cat /sys/block/$1/device/vendor /sys/block/$1/device/model 2>/dev/null | tr '\n' ' ')"
    echo "$vm" | grep -Eqi 'LSI|AVAGO|BROADCOM|MegaRAID|PERC|LOGICAL VOLUME|Virtual Disk|MR9[0-9]{3}|RAID|ServeRAID|Adaptec|ASR[0-9]|Smart Array|9[0-9]{3}-[0-9]+i'
}
guess_vendor() {
    case "$(echo "$1" | tr 'a-z' 'A-Z')" in
        *SAMSUNG*|MZ*) echo SAMSUNG ;;
        *INTEL*|SSDPE*|SSDSC*) echo Intel ;;
        *SOLIDIGM*|SSDPF*) echo Solidigm ;;
        *MICRON*|MTFD*|CT[0-9]*) echo Micron ;;
        *KIOXIA*|*TOSHIBA*|KXG*|KCD*|KCM*) echo KIOXIA ;;
        *WDC*|*WESTERN*|WUS*|WUH*|WD[0-9A-Z]*) echo WDC ;;
        *SEAGATE*|ST[0-9]*) echo SEAGATE ;;
        *HGST*|HUS*|HUH*|HUC*) echo HGST ;;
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

# 统一的硬盘上报出口（使用全局变量 MFT SN MOD TYPE SIZE）
disk_emit() {
    local key=${SN:-_}
    if [ "$DISK_DEDUP" = 1 ] && [ -n "${DISK_SN_SEEN[$key]}" ]; then reset_x; return 0; fi
    DISK_SN_SEEN[$key]=1
    # 厂商兜底（所有采集路径统一）：先按型号推断，再识别 HPE OEM 盘
    # （型号 VK/MK/EK/MB/MM/EG... + 6 位数字，或固件带 HP，如 MK000480GWJPN / 4IYVHPG5）
    if [ -z "$MFT" ] || [ "$MFT" = NULL ]; then
        MFT=$(guess_vendor "$MOD")
        if [ "$MFT" = NULL ]; then
            { echo "$MOD" | grep -Eq '^(VK|MK|EK|VO|MO|EO|VR|MB|MM|EG|EH|EF)[0-9]{6}' || echo "$X_FW" | grep -q 'HP'; } && MFT=HPE
        fi
    fi
    [ -z "$X_CAP" ] && X_CAP=$(to_gb "$SIZE")
    [ -z "$X_RPM" ] && [ "$TYPE" = SSD ] && X_RPM=0
    DISK_COUNT=$((DISK_COUNT + 1)); DISK_CAPS="$DISK_CAPS $X_CAP"
    emit Disk "$MFT" "$SN" "$MOD" "$TYPE" "$SIZE"
}

# 用法: get_diskinfo_smartctl <盘名/标识> [smartctl 参数...]，不传参数时默认 /dev/<盘名>
get_diskinfo_smartctl() {
    local dev=$1; shift
    if [ $# -gt 0 ]; then smart_load "$@"; else smart_load /dev/$dev; fi
    if sm -E "Model Family" | grep -Eiq "Intel"; then
        MFT=Intel
    elif sm -i "Model" | grep -Eiq "TOSHIBA|MG04ACA600E"; then
        MFT=TOSHIBA
    else
        MFT=$(sm -E "Model Family" | tr -s " " | awk -F":" '{print $2}' | awk '{print $1}')
    fi
    [ ! -n "$MFT" ] && MFT=$(sm -E "Vendor" | awk -F":" '{print $2}' | awk '{print $1}')
    MOD=$(sm -E "Device Model" | tr -s " " | awk -F":" '{print $2}')
    [ ! -n "$MOD" ] && MOD=$(sm -E "Product" | tr -s " " | awk -F":" '{print $2}')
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
    SN=$(sm -E "Serial" | awk '{print $3}')
    [ ! -n "$MFT" ] && MFT=NULL
    [ ! -n "$MOD" ] && MOD=NULL
    [ ! -n "$SIZE" ] && SIZE=NULL
    tran_disk_unit $SIZE
    [ ! -n "$SN" ] && SN=$dev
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
    [ -z "$X_CAP" ] && X_CAP=$(blk_cap $dev)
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
    [ ! -n "$SIZE" ] && SIZE=NULL
    tran_disk_unit $SIZE
    MFT=$(echo $line | awk -F"," '{print $2}' | awk -F":" '{print $2}' | trim)
    MOD=$(echo $line | awk -F"," '{print $3}' | awk -F":" '{print $2}' | trim)
    if echo $MOD | grep -iq intel; then
        MOD=$(echo $MOD | awk '{print $2}' | trim)
    fi
    SN=$(echo $line | awk -F"," '{print $4}' | awk -F":" '{print $2}' | trim)
    # IRCU 的 Model Number 可能只有 16 字节，用同一序列号的 SMART 完整型号。
    local smart_sn smart_model
    smart_sn=$(printf '%s\n' "$SMART" | kv "Serial Number")
    if [ -n "$SN" ] && [ "$SN" = "$smart_sn" ]; then
        smart_model=$(printf '%s\n' "$SMART" | kv "Device Model")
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
        # HPE OEM 盘：型号 VK/MK/EK/MB/MM/EG... + 6 位数字，固件带 HP（如 VK000480GWJPE / HPG2）
        if [ -z "$fam" ] || [ "$fam" = NULL ]; then
            echo "$MOD" | grep -Eq '^(VK|MK|EK|VO|MO|EO|VR|MB|MM|EG|EH|EF)[0-9]{6}' && fam=HPE
            echo "$X_FW" | grep -q 'HP' && fam=HPE
        fi
        [ -n "$fam" ] && [ "$fam" != NULL ] && MFT=$fam
    fi
    [ -z "$MFT" ] && MFT=NULL
    disk_emit
}

# Dell MegaRAID SAS 1078
get_diskinfo_mega() {
    smart_load -d megaraid,$1 $MR_DEV
    if sm -E "Model Family" | grep -Eiq "Intel"; then
        MFT=Intel
    elif sm -i "Model" | grep -Eiq "TOSHIBA"; then
        MFT=TOSHIBA
    else
        MFT=$(sm -E "Model Family" | awk -F":" '{print $2}' | trim)
    fi
    [ ! -n "$MFT" ] && MFT=$(sm -E "Vendor" | tr -s " " | awk -F":" '{print $2}' | trim)
    MOD=$(sm -E "Device Model" | tr -s " " | awk -F":" '{print $2}')
    [ ! -n "$MOD" ] && MOD=$(sm -E "Product" | tr -s " " | awk -F":" '{print $2}')
    MEDIA=$(sm -E "Rotation Rate" | awk -F":" '{print $2}')
    SN=$(sm -E "Serial" | awk '{print $3}')
    SIZE=$(sm -E "Capacity" | grep -Eio "[0-9.]* TB|[0-9]* GB")
    [ ! -n "$MFT" ] && MFT=NULL
    [ ! -n "$MOD" ] && MOD=NULL
    [ ! -n "$SIZE" ] && SIZE=NULL
    tran_disk_unit $SIZE
    [ ! -n "$SN" ] && SN=$1
    if echo $MFT | grep -iq SSD || echo $MEDIA | grep -iq Solid; then
        TYPE=SSD
    else
        TYPE=HDD
    fi
    smart_ext
    [ -z "$X_SLOT" ] && X_SLOT=$1
    disk_emit
}

# MegaCli -PDList 的一块盘
get_diskinfo_mega2() {
    line=$*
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
    elif echo $line | grep -Eqi "ST9100|ST6000"; then
        MFT=SEAGATE
        MOD=$(echo $line | awk -F"," '{print $3}' | awk '{print $3}' | grep -Eo "(ST9100|ST6000)[0-9A-Z-]*")
        SN=$(echo $line | awk -F"," '{print $3}' | awk '{print $3}' | awk -F"ST" '{print $1}')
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
        MFT=$(echo $line | awk -F"," '{print $3}' | awk '{print $4}')
        MOD=$(echo $line | awk -F"," '{print $3}' | awk '{print $5}')
        SN=$(echo $line | awk -F"," '{print $3}' | awk '{print $3}')
        # SATA 盘的 Inquiry 是 "SN 型号 固件"（如 AN109PSN WUS721208BLE604 V1GAW9EQ），没有厂商字段，
        # 上面按 "SN 厂商 型号" 取会把型号当厂商、固件当型号；能读到 SMART 时以 SMART 的型号为准
        local smod; smod=$(sm -E '^(Device Model|Product):' | head -1 | cut -d: -f2- | trim)
        if [ -n "$smod" ] && ! is_junk "$smod"; then
            MOD=$smod
            MFT=$(guess_vendor "$smod")
            if [ "$MFT" = NULL ]; then
                MFT=$(sm -E '^(Model Family|Vendor):' | head -1 | cut -d: -f2- | awk '{print $1}')
                [ -z "$MFT" ] && MFT=NULL
            fi
        fi
    fi
    SIZE=$(echo $line | awk -F"," '{print $2}' | awk '{print $3" "$4}')
    [ ! -n "$MFT" ] && MFT=NULL
    [ ! -n "$MOD" ] && MOD=NULL
    [ ! -n "$SIZE" ] && SIZE=NULL
    tran_disk_unit $SIZE
    [ ! -n "$SN" ] && SN=NULL
    echo $line | awk -F"," '{print $4}' | grep -iq solid && TYPE=SSD || TYPE=HDD
    [[ "$MOD" == *SSD* ]] && TYPE=SSD
    disk_emit
}

get_diskinfo_nvme() {
    local dev=$1 p
    smart_load /dev/$dev
    # 厂商/型号/容量/SN 取法与 nee_get_hwinfo.sh 一致：型号取完整 Model Number，厂商按型号识别
    MOD=$(sm -iE "Model Number|Device Model|Product" | head -1 | awk -F":" '{print $2}' | trim)
    [ -z "$MOD" ] && MOD=$(sm -i "Model" | head -1 | sed -e 's/.*Model[^:]*:[[:space:]]*//g' | trim)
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
        MFT=$(sm -iE "Model Family|Vendor" | head -1 | awk -F":" '{print $2}' | awk '{print $1}')
    fi
    SIZE=$(sm -E "Total NVM Capacity|Namespace 1 Size/Capacity|User Capacity|Capacity" | head -1 | grep -Eo "[0-9]+\.?[0-9]* TB|[0-9]+\.?[0-9]* GB")
    [ -z "$SIZE" ] && SIZE=$(lsblk -dn -o SIZE /dev/$dev 2>/dev/null | trim | sed -e 's/G/ G/' -e 's/T/ T/')
    SN=$(sm -i "Serial Number" | head -1 | awk -F":" '{print $2}' | trim)
    [ -z "$SN" ] && SN=$(sm -i "Serial" | awk '{print $3}')
    [ ! -n "$MFT" ] && MFT=NULL
    [ ! -n "$MOD" ] && MOD=$dev
    [ ! -n "$SIZE" ] && SIZE=NULL
    tran_disk_unit $SIZE
    [ ! -n "$SN" ] && SN=$dev
    TYPE=SSD
    smart_ext
    X_IFACE=NVMe; X_RPM=0
    p=$(readlink -f /sys/block/$dev/device/device 2>/dev/null); p=${p##*/}
    echo "$p" | grep -Eq '^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-9]$' && X_PCI=$p
    # slot = 物理插槽（PCIe PhySlot）；盘符放 ext_info.dev
    X_SLOT=$(pci_physlot "$X_PCI")
    ext dev "$dev"
    [ -z "$X_CAP" ] && X_CAP=$(blk_cap $dev)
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
    SN=$(cat $d/serial 2>/dev/null); [ -z "$SN" ] && SN=$dev
    SIZE=$(lsblk -dn -o SIZE /dev/$dev 2>/dev/null | trim | sed -e 's/G/ G/' -e 's/T/ T/')
    [ -z "$SIZE" ] && SIZE=NULL
    tran_disk_unit $SIZE
    v=$(cat $d/type 2>/dev/null)
    [ "$v" = SD ] && TYPE=SD || TYPE=eMMC
    X_IFACE=${v:-MMC}; X_RPM=0; X_SLOT=$dev; X_CAP=$(blk_cap $dev)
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
    SIZE=$(lsblk -dn -o SIZE /dev/$dev 2>/dev/null | trim | sed -e 's/G/ G/' -e 's/T/ T/')
    if echo $SIZE | grep -q "G"; then
        SIZE=$(echo $SIZE | sed 's/G//' | awk '{printf "%gGB", $1}')
    elif echo $SIZE | grep -q "T"; then
        SIZE=$(echo $SIZE | sed 's/T//' | awk '{printf "%gGB", $1*1000}')
    fi
    [ ! -n "$SIZE" ] && SIZE=NULL
    SN=$dev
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
    X_SLOT=$dev; X_CAP=$(blk_cap $dev)
    ext serial "$(lsblk -dn -o SERIAL /dev/$dev 2>/dev/null | trim)"
    ext rotational "$(cat /sys/block/$dev/queue/rotational 2>/dev/null)"
    DISK_COUNT=$((DISK_COUNT + 1)); DISK_CAPS="$DISK_CAPS $X_CAP"
    emit Disk "$MFT" "$SN" "$MOD" "$TYPE" "$SIZE"
}

tran_disk_unit() {
    SIZE=$*
    if echo $SIZE | egrep -qi "M|m"; then
        num=$(echo $SIZE | awk -F "M|m" '{print $1}' | sed 's/[[:space:]]*//g')
        if [ $(echo "$num > 999.99" | bc) -eq 1 -a $(echo "$num < 1000000" | bc) -eq 1 ]; then
            num=$(echo "${num}*1.024*1.024/1000" | bc)
            SIZE=${num}GB
        elif [ $(echo "$num > 999999.99" | bc) -eq 1 ]; then
            num=$(echo "scale=2; ${num}*1.024*1.024/1000/1000" | bc)
            SIZE=${num}TB
        else
            num=$(echo "${num}/1" | bc)
            SIZE=${num}MB
        fi
    elif echo $SIZE | egrep -qi "G|g"; then
        num=$(echo $SIZE | awk -F "G|g" '{print $1}' | sed 's/[[:space:]]*//g')
        if [ $(echo "$num > 999.99" | bc) -eq 1 ]; then
            num=$(echo "scale=2;${num}*1.024*1.024*1.024/1000" | bc)
            SIZE=${num}TB
        else
            num=$(echo "${num}/1" | bc)
            SIZE=${num}GB
        fi
    elif echo $SIZE | egrep -qi "T|t"; then
        num=$(echo $SIZE | awk -F "T|t" '{print $1}' | sed 's/[[:space:]]*//g')
        if echo $num | grep -q "\."; then
            num=$(echo "scale=2;${num}/1" | bc)
            SIZE=${num}TB
        fi
    fi
}

# MegaRAID 卡下的物理盘
collect_megaraid() {
    local cnt=0 h ad enc slot did pdtype raw inq media fwstate merr pfail fwlvl temp line dev t d
    if [ ! -x $MEGACLI ]; then
        if command -v MegaCli64 >/dev/null 2>&1; then MEGACLI=$(command -v MegaCli64)
        elif [ "$DRY_RUN" -eq 0 ]; then
            wget -q http://thunder:xunlei@apt.sandai.net/basic_setup/dkj/MegeCli_inst.sh -O /tmp/MegeCli_inst.sh && sh /tmp/MegeCli_inst.sh >/dev/null 2>&1
        fi
    fi
    # megaraid_sas 驱动对应的 SCSI host，用于 smartctl -d megaraid,N /dev/bus/<host>
    MR_HOSTS=( $(for h in /sys/class/scsi_host/host*; do [ "$(cat $h/proc_name 2>/dev/null)" = megaraid_sas ] && echo ${h##*host}; done | sort -n) )
    MR_DEV=/dev/sda
    [ -n "${MR_HOSTS[0]}" ] && MR_DEV=/dev/bus/${MR_HOSTS[0]}

    if [ -x $MEGACLI ] && lspci -m | grep -i "MegaRAID SAS 1078" | grep -q Dell; then
        for slot in $($TO $MEGACLI -LdPdInfo -aALL -NoLog | grep -E "Slot Number" | awk '{print $3}'); do
            reset_x; get_diskinfo_mega $slot; cnt=$((cnt + 1))
        done
    elif [ -x $MEGACLI ]; then
        $TO $MEGACLI -PDList -aALL -NoLog 2>/dev/null | awk '
            function out() { if(!has) return;
                print ad "|" F["Enclosure Device ID"] "|" F["Slot Number"] "|" F["Device Id"] "|" F["PD Type"] "|" F["Raw Size"] "|" F["Inquiry Data"] "|" F["Media Type"] "|" F["Firmware state"] "|" F["Media Error Count"] "|" F["Predictive Failure Count"] "|" F["Device Firmware Level"] "|" F["Drive Temperature"];
                has=0; split("",F) }
            /^Adapter #/ { out(); ad=$0; sub(/^Adapter #/,"",ad); gsub(/[ \t]/,"",ad); next }
            /^Enclosure Device ID/ { out(); has=1 }
            { i=index($0,":"); if(!i || !has) next; k=substr($0,1,i-1); v=substr($0,i+1);
              gsub(/^[ \t]+|[ \t]+$/,"",k); gsub(/^[ \t]+|[ \t]+$/,"",v); gsub(/\|/," ",v); if(!(k in F)) F[k]=v }
            END { out() }' > $WORKDIR/mega_pd.txt
        while IFS='|' read -r -u 3 ad enc slot did pdtype raw inq media fwstate merr pfail fwlvl temp; do
            [ -z "$did$inq" ] && continue
            reset_x
            # MegaCli 的 Raw Size 单位实际是 GiB/TiB（如 480GB 盘显示 447.130 GB、8TB 盘显示 7.277 TB），
            # 按后面的扇区数换算成十进制容量，与 smartctl/sas2ircu 路径口径一致
            raw=$(mega_raw_size "$raw")
            # 拼成与旧版本相同格式的行，沿用原有的厂商/型号/SN 解析逻辑
            line=$(echo "PD Type: $pdtype,Raw Size: $raw,Inquiry Data: $inq,Media Type: $media" | tr -s " ")
            dev=$MR_DEV; [ -n "${MR_HOSTS[$ad]}" ] && dev=/dev/bus/${MR_HOSTS[$ad]}
            SMART=""; SMART_ARGS=(); [ -n "$did" ] && smart_load -d megaraid,$did $dev
            smart_ext
            [ -z "$X_IFACE" ] && X_IFACE=$pdtype
            [ -z "$X_FW" ] && X_FW=$fwlvl
            [ -z "$X_TEMP" ] && X_TEMP=$(echo "$temp" | grep -Eo '^[0-9]+')
            case "$fwstate" in *Failed*|*Offline*|*Missing*|*bad*|*Bad*) X_HEALTH=FAILED ;; esac
            [ "${pfail:-0}" -gt 0 ] 2>/dev/null && X_HEALTH=FAILED
            [ -z "$X_HEALTH" ] && [ -n "$fwstate" ] && X_HEALTH=PASSED
            X_SLOT="${enc}:${slot}"
            ext raid_adapter "$ad"; ext device_id "$did"; ext fw_state "$fwstate"
            ext media_error_count "$merr"; ext predictive_failure "$pfail"
            get_diskinfo_mega2 "$line"
            cnt=$((cnt + 1))
        done 3< $WORKDIR/mega_pd.txt
    fi
    # MegaCli 不可用或不支持新卡（如 9460/9560、PERC H755）时，用 smartctl --scan 兜底
    if [ $cnt -eq 0 ]; then
        $TO smartctl --scan-open > $WORKDIR/smart_scan.txt 2>/dev/null
        while read -r -u 3 d _ t _; do
            case "$t" in *megaraid,*) ;; *) continue ;; esac
            reset_x; X_SLOT=${t#*+}
            get_diskinfo_smartctl "${t#*+}" "$d" -d "$t"
            cnt=$((cnt + 1))
        done 3< $WORKDIR/smart_scan.txt
    fi
    [ $cnt -gt 0 ] && HANDLED_DRIVERS="$HANDLED_DRIVERS megaraid_sas"
}

# WWN 归一化：小写，去掉 naa./0x 前缀和空格；全 0 或过短视为无效
norm_wwn() {
    local w; w=$(echo "$1" | tr 'A-Z' 'a-z' | sed -E 's/^(naa\.|0x)//; s/[[:space:]]//g')
    [ ${#w} -ge 12 ] && [ -n "${w//0/}" ] && echo "$w"
}
# 按 WWN（RAID/HBA 工具给的 GUID/WWN）找设备：优先盘符 sdX，没有盘符时找 /dev/sgN
# 部分 OEM 盘（如 Sun 定制的 HGST）smartctl 的序列号带前缀和附加段，按 SN 对不上，WWN 则与工具一致
dev_by_wwn() {
    local w f d; w=$(norm_wwn "$1"); [ -z "$w" ] && return 0
    for f in /sys/block/sd*/device/wwid; do
        [ -r "$f" ] || continue
        d=${f#/sys/block/}; d=${d%%/*}
        [ "$(norm_wwn "$(cat "$f" 2>/dev/null)")" = "$w" ] && { echo "$d"; return 0; }
    done
    d=$(lsblk -dn -o NAME,WWN 2>/dev/null | while read -r n x; do [ "$(norm_wwn "$x")" = "$w" ] && { echo "$n"; break; }; done)
    [ -n "$d" ] && { echo "$d"; return 0; }
    for f in /sys/class/scsi_generic/sg*/device/wwid; do
        [ -r "$f" ] || continue
        d=${f#/sys/class/scsi_generic/}; d=${d%%/*}
        [ "$(norm_wwn "$(cat "$f" 2>/dev/null)")" = "$w" ] && { echo "/dev/$d"; return 0; }
    done
}

# 盘在系统里的容量（扇区数）：参数为 sdX 或 /dev/sgN；没有块设备时为空
dev_blk_size() {
    local d=${1#/dev/} b
    case $d in
        sg*) b=$(ls /sys/class/scsi_generic/$d/device/block 2>/dev/null | head -1)
             [ -n "$b" ] && cat /sys/class/scsi_generic/$d/device/block/$b/size 2>/dev/null ;;
        *)   cat /sys/block/$d/size 2>/dev/null || cat /sys/block/$d/device/block/$d/size 2>/dev/null ;;
    esac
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
            # 序列号取整行（OEM 盘可能是 "001653PPD68V        VLKPD68V"，只取最后一段会对不上）
            s=$($TO smartctl -i $g 2>/dev/null | grep -iE '^Serial' | head -1 | cut -d: -f2- | trim | tr -s ' ')
            [ -z "$s" ] && s=$($TO smartctl -i -d sat $g 2>/dev/null | grep -iE '^Serial' | head -1 | cut -d: -f2- | trim | tr -s ' ')
            [ -n "$s" ] && printf '%s\t%s\n' "$g" "$s" >> $WORKDIR/sg_map.txt
        done
    fi
    awk -F'\t' -v s="$1" 'length($2)>=6 && ($2==s || index($2,s) || index(s,$2)) {print $1; exit}' $WORKDIR/sg_map.txt
}

# LSI SAS2/SAS3 HBA(IT/IR) 下的物理盘
collect_ircu() {
    local tool=$1 url=$2 cnt=0 c enc slot state size mft mod fw sn guid proto dtype line d
    if ! command -v $tool >/dev/null 2>&1 && [ "$DRY_RUN" -eq 0 ]; then
        wget -q "$url" -O /usr/bin/$tool && chmod 755 /usr/bin/$tool
    fi
    command -v $tool >/dev/null 2>&1 || return 0
    local ctrls; ctrls=$($TO $tool LIST 2>/dev/null | awk '$1 ~ /^[0-9]+$/ && NF>3 {print $1}')
    [ -z "$ctrls" ] && ctrls=0
    for c in $ctrls; do
        $TO $tool $c DISPLAY 2>/dev/null | awk '
            function out() { if(hd) print F["Enclosure #"] "|" F["Slot #"] "|" F["State"] "|" F["Size (in MB)/(in sectors)"] "|" F["Manufacturer"] "|" F["Model Number"] "|" F["Firmware Revision"] "|" F["Serial No"] "|" F["GUID"] "|" F["Protocol"] "|" F["Drive Type"]; hd=0; split("",F) }
            /^Device is a/ { out(); hd = ($0 ~ /Hard disk/); next }
            /information/ { out(); next }
            hd { i=index($0,":"); if(!i) next; k=substr($0,1,i-1); v=substr($0,i+1);
                 gsub(/^[ \t]+|[ \t]+$/,"",k); gsub(/^[ \t]+|[ \t]+$/,"",v); gsub(/\|/," ",v); F[k]=v }
            END { out() }' > $WORKDIR/ircu_$c.txt
        while IFS='|' read -r -u 3 enc slot state size mft mod fw sn guid proto dtype; do
            reset_x; SMART=""; SMART_ARGS=()
            line="Size (in MB)/(in sectors) : $size,Manufacturer : $mft,Model Number : $mod,Serial No : $sn,Drive Type : $dtype"
            # 先按 GUID(WWN) 找，再按 SN 找
            d=$(dev_by_wwn "$guid")
            [ -z "$d" ] && d=$(match_blk_by_sn "$sn")
            if [ -n "$d" ] && [ "${d#/dev/}" = "$d" ]; then
                smart_load /dev/$d; ext dev "$d"
            elif [ -n "$d" ]; then
                smart_load $d; sm -qE '^Serial' || smart_load -d sat $d
                ext dev "$d"
            else
                # IR 卷的成员盘没有盘符，通过 /dev/sgN 读 SMART
                d=$(sg_by_sn "$sn")
                if [ -n "$d" ]; then
                    smart_load $d; sm -qE '^Serial' || smart_load -d sat $d
                    ext dev "$d"
                fi
            fi
            smart_ext
            [ -z "$X_IFACE" ] && X_IFACE=$proto
            [ -z "$X_FW" ] && X_FW=$fw
            # 槽位上有盘但型号/SN/容量全读不到：盘已无响应（如内核报 I/O 错误后端口被移除），HBA 仍显示 AVL，判故障
            if [ -z "$mft$mod$sn" ] && [ -z "$(num "$size")" ]; then
                X_HEALTH=FAILED; ext fault no_response
            # HBA 里信息正常（为缓存值），但系统里该盘容量为 0/无块设备且 SMART 读不出：盘已无响应，判故障
            elif [ -n "$d" ] && ! sm -qiE '^Serial' && ! [ "$(dev_blk_size "$d")" -gt 0 ] 2>/dev/null; then
                X_HEALTH=FAILED; ext fault no_response
            fi
            case "$state" in *FLD*|*Failed*|*MIS*|*Missing*) X_HEALTH=FAILED ;; esac
            [ -z "$X_HEALTH" ] && echo "$state" | grep -Eq 'OPT|RDY|AVL|SBY|Optimal|Ready|Available|Standby' && X_HEALTH=PASSED
            X_SLOT="${enc}:${slot}"
            ext controller "$c"; ext state "$state"; ext guid "$guid"
            get_diskinfo_sas "$line"
            cnt=$((cnt + 1))
        done 3< $WORKDIR/ircu_$c.txt
    done
    [ $cnt -gt 0 ] && HANDLED_DRIVERS="$HANDLED_DRIVERS mpt2sas mpt3sas"
}

# HP Smart Array (hpsa)
collect_cciss() {
    local base="" d i miss=0 cnt=0
    for d in $(cat $WORKDIR/disks.txt); do
        [ "$(scsi_driver_of $d)" = hpsa ] && { base=/dev/$d; break; }
    done
    [ -z "$base" ] && return 0
    for i in $(seq 0 63); do
        smart_load -d cciss,$i $base
        if ! sm -qiE '^Serial'; then miss=$((miss + 1)); [ $miss -ge 8 ] && break; continue; fi
        miss=0; reset_x; X_SLOT=cciss,$i
        get_diskinfo_smartctl "cciss,$i" -d cciss,$i $base
        cnt=$((cnt + 1))
    done
    [ $cnt -gt 0 ] && HANDLED_DRIVERS="$HANDLED_DRIVERS hpsa"
}

# RAID 卡之外的盘（板载 SATA 系统盘、HBA 直通盘、无 RAID 卡机器上的盘）
collect_remaining_disks() {
    local dev drv
    DISK_DEDUP=1
    for dev in $(grep -Ev '^(nvme|mmcblk)' $WORKDIR/disks.txt); do
        drv=$(scsi_driver_of $dev)
        if [ -n "$drv" ] && echo " $HANDLED_DRIVERS " | grep -q " $drv "; then continue; fi
        is_raid_volume $dev && continue
        reset_x
        get_diskinfo_smartctl $dev
    done
    DISK_DEDUP=0
}

get_diskinfo() {
    local dev pci
    # 获取系统能识别到的磁盘（排除光驱/loop/zram/软RAID/eMMC 的 boot、rpmb 分区等）
    lsblk -dn -o NAME,TYPE 2>/dev/null | awk '$2=="disk"{print $1}' \
        | grep -Ev '^(sr|fd|loop|zram|ram|nbd|rbd|drbd|dm-|md)|boot[0-9]+$|rpmb$' | sort -u > $WORKDIR/disks.txt
    for dev in $(grep '^nvme' $WORKDIR/disks.txt); do reset_x; get_diskinfo_nvme $dev; done
    for dev in $(grep '^mmcblk' $WORKDIR/disks.txt); do reset_x; get_diskinfo_emmc $dev; done

    pci=$(lspci -m 2>/dev/null)
    if echo "$pci" | grep -iE "sas|raid|sata" | grep -qi MegaRAID; then
        collect_megaraid
    elif echo "$pci" | grep -i lsi | grep -qEi "SAS-2"; then
        collect_ircu sas2ircu http://thunder:xunlei@apt.sandai.net/initos/down/sas/sas2ircu
    elif echo "$pci" | grep -i lsi | grep -qEi "SAS-3"; then
        collect_ircu sas3ircu http://thunder:xunlei@apt.sandai.net/initos/down/sas/sas3ircu
    elif [ "$MACHINE_TYPE" = vm ] || echo "$pci" | grep -iE "sas|raid|sata|scsi" | grep -qEi "QEMU|Virtual|Virtio"; then
        for dev in $(grep -Ev '^(nvme|mmcblk)' $WORKDIR/disks.txt); do reset_x; get_diskinfo_vm $dev; done
        return 0
    elif echo "$pci" | grep -qi "Smart Array"; then
        collect_cciss
    fi
    collect_remaining_disks
}

#################### 主机 ####################
#获取物理主机信息（放在最后执行，附带整机汇总信息）
get_hostinfo() {
    reset_x
    MFT=$(vendor_short "$SYS_MFT"); MFT=${MFT:-NULL}
    # 型号、SN 按命令原样输出，不做空格替换
    MOD=$SYS_MOD
    [ -z "$MOD" ] && [ -r /proc/device-tree/model ] && MOD=$(tr -d '\0' < /proc/device-tree/model | trim)
    SN=$(dmi system-serial-number product_serial | trim)
    [ -z "$SN" ] && SN=$HOST_SN
    # U 数对照表的 key 是下划线格式（如 RH2288_V3），仅查表时转换
    SIZE=${SERVER[$(echo "$MOD" | sed 's/[[:space:]]\+/_/g')]}
    if [ -z "$SIZE" ]; then
        # SMBIOS 2.7+ 机箱信息带高度，如 "2 U"
        SIZE=$(command -v dmidecode >/dev/null 2>&1 && dmidecode -t 3 2>/dev/null | kv "Height" | grep -Eo '^[0-9]+')
        [ -n "$SIZE" ] && SIZE=${SIZE}U
    fi
    [ -z "$SIZE" ] && SIZE=NULL
    TYPE=NULL
    host_summary_ext
    emit Host "$MFT" "$SN" "$MOD" "$TYPE" "$SIZE"
}
get_vm_hostinfo() {
    reset_x
    MFT=$VM_MFT; MOD=$VM_MOD
    SN=$(dmidecode -s system-serial-number 2>/dev/null | grep -v "^#" | head -1 | trim)
    is_junk "$SN" && SN=$HOST_SN
    cpu=$(lscpu | grep -i "^CPU(s):" | awk '{print $2}')
    # 内存取实际可用内存（旧规则取 dmidecode 的 Maximum Capacity，是虚拟主板最大支持容量，不是实际内存）
    mem=$(awk '/^MemTotal/{printf "%d", $2/1024/1024+0.5}' /proc/meminfo)
    TYPE=NULL
    SIZE=${cpu}C${mem}G
    host_summary_ext
    emit Host "$MFT" "$SN" "$MOD" "$TYPE" "$SIZE"
}
# 整机信息/汇总写入 ext_info（只上报以下字段，capacity_gb 由 X_CAP 经 EXT_FIRST_KEYS 自动写在最前）
host_summary_ext() {
    local v
    X_CAP=$(echo "$DISK_CAPS" | awk '{s=0; for(i=1;i<=NF;i++) s+=$i; if(s>0) printf "%d", s+0.5}')
    v=$(dmi chassis-type chassis_type); is_junk "$v" || ext chassis_type "$v"
    v=$(dmi chassis-serial-number chassis_serial); is_junk "$v" || ext chassis_sn "$v"
    v=$(dmi chassis-asset-tag chassis_asset_tag); is_junk "$v" || ext asset_tag "$v"
    v=$(dmi system-uuid product_uuid); is_junk "$v" || ext uuid "$v"
    v=$(dmi system-sku-number product_sku); is_junk "$v" || ext sku "$v"
    ext image_type "$IMAGE_TYPE"
    ext os "$OS_NAME"
    ext kernel "$(uname -r)"
    ext arch "$(uname -m)"
    ext machine_id "$OS_MACHINE_ID"
    ext boot_time "$OS_BOOT_TIME"
    ext uptime_days "$(awk '{printf "%d", $1/86400}' /proc/uptime)"
    ext cpu_sockets "$CPU_SOCKETS"
    ext cpu_cores "$CPU_CORES"
    ext cpu_threads "$CPU_TOTAL"
    ext mem_installed_gb "$MEM_INSTALLED_GB"
    ext mem_total_gb "$(awk '/^MemTotal/{printf "%d", $2/1024/1024+0.5}' /proc/meminfo)"
    ext mem_slots "$MEM_SLOTS"
    ext mem_slots_used "$MEM_SLOTS_USED"
    ext disk_total_gb "$X_CAP"
    ext disk_count "$DISK_COUNT"
    ext nic_count "${CNT[Nic]}"
    ext psu_count "${CNT[PSU]}"
    ext dac_count "${CNT[DAC]}"
}

#################### CPU ####################
get_cpuinfo() {
    reset_x
    local lc v
    lc=$(lscpu 2>/dev/null)
    # 厂商：Vendor ID（GenuineIntel / AuthenticAMD）转成厂商名，原值记 ext_info.vendor_id
    MFT=$(vendor_short "$(echo "$lc" | kv "Vendor ID")"); MFT=${MFT:-NULL}
    ext vendor_id "$(echo "$lc" | kv "Vendor ID")"
    MOD=$(echo "$lc" | kv "Model name")
    [ -z "$MOD" ] && MOD=$(grep -i "model name" /proc/cpuinfo | head -1 | cut -d: -f2- | trim)
    cpu_sockets=$(echo "$lc" | kv "Socket(s)")
    if ! [ "$cpu_sockets" -gt 0 ] 2>/dev/null; then
        cpu_sockets=$(dmi_blocks 4 "Status" | grep -c "Populated")
        [ "$cpu_sockets" -gt 0 ] 2>/dev/null || cpu_sockets=1
    fi
    CPU_TOTAL=$(echo "$lc" | kv "CPU(s)")
    [ "$CPU_TOTAL" -gt 0 ] 2>/dev/null || CPU_TOTAL=$(grep -c '^processor' /proc/cpuinfo)
    cpu_threads=$((CPU_TOTAL / cpu_sockets))
    SN=NULL
    v=$(echo "$lc" | kv "Core(s) per socket"); [ "$v" -gt 0 ] 2>/dev/null || v=$(echo "$lc" | kv "Core(s) per cluster")
    [ "$v" -gt 0 ] 2>/dev/null && CPU_CORES=$((v * cpu_sockets))
    CPU_SOCKETS=$cpu_sockets
    X_FW=$(grep -m1 '^microcode' /proc/cpuinfo 2>/dev/null | awk -F: '{print $2}' | trim)
    ext cores_per_socket "$v"
    ext threads_per_core "$(echo "$lc" | kv "Thread(s) per core")"
    ext total_cores "$CPU_CORES"
    ext total_threads "$CPU_TOTAL"
    ext architecture "$(echo "$lc" | kv "Architecture")"
    ext max_mhz "$(echo "$lc" | kv "CPU max MHz" | awk '{printf "%d", $1}')"
    ext base_speed "$(dmi_blocks 4 "Current Speed" | grep -Eo '^[0-9]+ MHz' | head -1)"
    ext l3_cache "$(echo "$lc" | kv "L3 cache")"
    ext numa_nodes "$(echo "$lc" | kv "NUMA node(s)")"
    ext virtualization "$(echo "$lc" | kv "Virtualization")"
    ext stepping "$(echo "$lc" | kv "Stepping")"
    # 规格：每路核数（旧规则为每路线程数，开超线程时比实际核数大一倍）；取不到核数时沿用每路线程数
    if [ "$v" -gt 0 ] 2>/dev/null; then
        emit CPU "$MFT" "$SN" "$MOD" "${cpu_sockets}P" "${v}C"
    else
        emit CPU "$MFT" "$SN" "$MOD" "${cpu_sockets}P" "${cpu_threads}C"
    fi
}

#################### 内存 ####################
get_memoryinfo() {
    local n=1 size loc bank type tdetail speed cms ccs mft sn pn rank ff volt asset v
    MEM_SLOTS=0; MEM_SLOTS_USED=0; MEM_INSTALLED_GB=0
    dmi_blocks 17 "Size" "Locator" "Bank Locator" "Type" "Type Detail" "Speed" "Configured Memory Speed" \
        "Configured Clock Speed" "Manufacturer" "Serial Number" "Part Number" "Rank" "Form Factor" \
        "Configured Voltage" "Asset Tag" > $WORKDIR/mem.txt
    while IFS='|' read -r -u 3 size loc bank type tdetail speed cms ccs mft sn pn rank ff volt asset; do
        MEM_SLOTS=$((MEM_SLOTS + 1))
        case "$size" in [0-9]*) ;; *) continue ;; esac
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
        MOD=$(echo "$pn" | trim)
        is_junk "$SN" && SN=$n
        # SPD 序列号是 4 字节十六进制，BIOS 有的带 0x 有的不带（0x10AB27BF / 92D8161C），统一为 0x + 大写；
        # 取不到时用的序号、非十六进制的序列号保持原样
        v=${SN#0[xX]}
        if [ "$SN" != "$n" ] && [[ "$v" =~ ^[0-9A-Fa-f]{8,16}$ ]]; then
            SN="0x$(echo "$v" | tr 'a-f' 'A-F')"
        fi
        # 格式与 nee_get_hwinfo.sh 一致：去空格保留单位（2133MT/s、2133MHz），纯数字补 MHz
        X_MEMFREQ=$(echo "$speed" | tr -d "[:space:]"); is_junk "$X_MEMFREQ" && X_MEMFREQ=""
        [[ "$X_MEMFREQ" =~ ^[0-9]+$ ]] && X_MEMFREQ="${X_MEMFREQ}MHz"
        X_SLOT=$loc
        X_CAP=${SIZE%GB}
        MEM_SLOTS_USED=$((MEM_SLOTS_USED + 1))
        [ "${X_CAP%%.*}" -ge 0 ] 2>/dev/null && MEM_INSTALLED_GB=$((MEM_INSTALLED_GB + ${X_CAP%%.*}))
        ext bank_locator "$bank"
        ext type_detail "$tdetail"
        ext configured_speed "$(num "${cms:-$ccs}")"
        ext rank "$rank"
        ext form_factor "$ff"
        is_junk "$volt" || ext voltage "$volt"
        # Asset Tag：部分 BIOS 填 "<槽位>_AssetTag" 占位，有的还附带 SPD 生产日期 "(date:19/04)"（年/周）
        v=$(echo "$asset" | grep -Eo 'date: *[0-9]{2}/[0-9]{2}' | grep -Eo '[0-9]{2}/[0-9]{2}')
        [ -n "$v" ] && ext mfg_date "$v"
        v=$(echo "$asset" | sed -E 's/\(?date: *[0-9]{2}\/[0-9]{2}\)?//' | trim | sed -E 's/^[^ ]*[Aa][Ss][Ss][Ee][Tt]_?[Tt][Aa][Gg][0-9]*$//')
        is_junk "$v" || ext asset_tag "$v"
        emit Memory "$MFT" "$SN" "$MOD" "$TYPE" "$SIZE"
        n=$((n + 1))
    done 3< $WORKDIR/mem.txt
    # 取不到内存条信息（ARM 板载内存/无 dmidecode）时，按总内存上报一条
    if [ "$MEM_SLOTS_USED" -eq 0 ]; then
        reset_x
        SIZE=$(awk '/^MemTotal/{printf "%d", $2/1024/1024+0.5}' /proc/meminfo)
        X_CAP=$SIZE; X_SLOT=onboard
        ext source meminfo
        emit Memory NULL 1 NULL NULL "${SIZE}GB"
    fi
}

#################### 网卡 ####################
list_nics() {
    { ls /sys/class/net/ | grep -E "eth|ens|em|enp|eno|p[0-9]+p[0-9]+" | grep -Ev ":|\.|veth"
      for n in /sys/class/net/*; do [ -e $n/device ] && echo ${n##*/}; done
    } | grep -Ev '^(lo|veth|docker|virbr|br-|tun|tap|bond|team|vnet|cali|flannel|cni|kube|dummy|macvlan|ppp|wg)' \
      | grep -Ev ':|\.' | sort -u
}

# 板载网卡(onboard/LOM)与独立插卡(PCIe add-in)的 PCI 地址集合，开机第一次用到时解析一次
declare -A ONBOARD_PCI SLOT_PCI
NIC_LOC_INIT=0
nic_loc_init() {
    [ "$NIC_LOC_INIT" = 1 ] && return 0
    NIC_LOC_INIT=1
    command -v dmidecode >/dev/null 2>&1 || return 0
    local a
    # SMBIOS Type 41(板载设备扩展信息)：带 Bus Address 的即板载网卡/显卡等
    while read -r a; do [ -n "$a" ] && ONBOARD_PCI[$a]=1; done < <(
        dmidecode -t 41 2>/dev/null | sed -n 's/^[[:space:]]*Bus Address:[[:space:]]*//p')
    # SMBIOS Type 9(系统扩展槽)：In Use 的槽位及其 Bus Address，命中者为独立插卡
    while read -r a; do [ -n "$a" ] && SLOT_PCI[$a]=1; done < <(
        dmidecode -t 9 2>/dev/null | awk '
            /^Handle |System Slot Information/ { usage="" }
            /Current Usage:/ { u=$0; sub(/.*Current Usage:[[:space:]]*/,"",u); usage=u }
            /Bus Address:/ { b=$0; sub(/.*Bus Address:[[:space:]]*/,"",b);
                             if (b!="" && usage ~ /In Use/) print b }')
}

# 判定网卡是板载还是独立插卡，输出 onboard | pcie | virtual | unknown
# 依据优先级：云主机→virtual；Type 41 板载设备 > Type 9 扩展槽 > sysfs 固件 label/index > PhySlot > 网口命名
nic_location() {
    local bus=$1 nic=$2 physlot=$3
    [ "$MACHINE_TYPE" = vm ] && { echo virtual; return; }
    nic_loc_init
    if [ -n "$bus" ]; then
        [ -n "${ONBOARD_PCI[$bus]}" ] && { echo onboard; return; }
        [ -n "${SLOT_PCI[$bus]}" ]    && { echo pcie; return; }
        # 板载设备才由固件提供 label/index(SMBIOS Type 41 / ACPI _DSM)
        { [ -r /sys/bus/pci/devices/$bus/label ] || [ -r /sys/bus/pci/devices/$bus/index ]; } \
            && { echo onboard; return; }
    fi
    [ -n "$physlot" ] && { echo pcie; return; }
    # 兜底：biosdevname/systemd 可预测命名。eno/em=板载；ens/pXpY=插卡；enp 按总线命名无法区分，留 unknown
    case "$nic" in
        eno*|em[0-9]*)       echo onboard; return ;;
        ens*|p[0-9]*p[0-9]*) echo pcie;    return ;;
    esac
    echo unknown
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
        f && /Product Name:/ { v=$0; sub(/.*Product Name:[ \t]*/,"",v); gsub(/[ \t]+$/,"",v); print "NAME|" v; next }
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
    local nic=$1 hw=$2 et info bus pci master cur_mac vendor sv path
    local pci_addr_re='^[[:xdigit:]]{4}:[[:xdigit:]]{2}:[[:xdigit:]]{2}\.[0-7]$'
    cur_mac=$(cat "/sys/class/net/$nic/address" 2>/dev/null)
    eth_mac=$(ethtool -P "$nic" 2>/dev/null | kv "Permanent address")
    valid_nic_mac "$eth_mac" || eth_mac=$cur_mac
    valid_nic_mac "$eth_mac" || eth_mac=""
    et=$(ethtool "$nic" 2>/dev/null)
    # 端口类型：ethtool "Supported ports: [ TP MII ]" → TP/MII（旧规则去掉所有空格保留括号，多个类型会粘成 [TPMII]）
    eth_port=$(echo "$et" | kv "Supported ports" | tr -d '[]' | awk '{$1=$1; gsub(/ /,"/"); print}')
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
    # firmware 只保留前半段，保证不同驱动版本下取值一致；有效的 OROM 版本放 ext_info
    case "$X_FW" in
        *", "*) local orom=${X_FW#*, }; X_FW=${X_FW%%, *}
                [ "$orom" != 255.65535.255 ] && ext option_rom "$orom" ;;
    esac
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
        ext numa_node "$(cat "/sys/bus/pci/devices/$bus/numa_node" 2>/dev/null)"
    fi
    # 板载网卡 / 独立插卡：onboard | pcie | virtual | unknown
    ext location "$(nic_location "$bus" "$nic" "$X_SLOT")"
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
    ext current_speed "$(echo "$et" | kv "Speed" | grep -v Unknown)"
    ext duplex "$(echo "$et" | kv "Duplex" | grep -v Unknown)"
    ext port "$(echo "$et" | kv "Port")"
    ext mtu "$(cat /sys/class/net/$nic/mtu 2>/dev/null)"
    # 优先记录出厂 MAC，驱动未提供时使用当前有效地址。
    ext mac "$eth_mac"
    valid_nic_mac "$cur_mac" && [ "$cur_mac" != "$eth_mac" ] && ext current_mac "$cur_mac"
    master=$(readlink /sys/class/net/$nic/master 2>/dev/null); ext master "${master##*/}"
    nic_ips "$nic"
    # 网卡 SN：VPD 优先，取不到用 MAC
    nic_vpd "$bus"
    if [ -n "$VPD_SN" ]; then
        NIC_SN=$VPD_SN; ext sn_source vpd
    else
        NIC_SN=$eth_mac; [ -n "$eth_mac" ] && ext sn_source mac
    fi
    ext vpd_pn "$VPD_PN"
    ext vpd_ec "$VPD_EC"
    ext vpd_mn "$VPD_MN"
    ext vpd_product_name "$VPD_NAME"
}

get_nicinfo() {
    local lshwfile="$WORKDIR/lshw_network.log" nic hw stype spec
    $TO lshw -class network > "$lshwfile" 2>/dev/null
    for nic in $(list_nics); do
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

#################### 主板 / BIOS / BMC / 电源 / 操作系统 ####################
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

get_psuinfo() {
    local loc name mft sn pn rev cap status ptype hot plugged
    dmi_blocks 39 "Location" "Name" "Manufacturer" "Serial Number" "Model Part Number" "Revision" \
        "Max Power Capacity" "Status" "Type" "Hot Replaceable" "Plugged" > $WORKDIR/psu.txt
    while IFS='|' read -r -u 3 loc name mft sn pn rev cap status ptype hot plugged; do
        echo "$status" | grep -qi "Not Present" && continue
        is_junk "$sn" && is_junk "$pn" && continue
        reset_x
        X_SLOT=$(nz "$loc" "$name")
        X_FW=$(nz "$rev" "")
        case "$status" in *OK*) X_HEALTH=PASSED ;; *Critical*|*critical*|*Fail*) X_HEALTH=FAILED ;; esac
        cap=$(echo "$cap" | grep -Eo '^[0-9]+'); [ -n "$cap" ] && cap="${cap}W" || cap=NULL
        ext name "$name"; ext status "$status"; ext type "$ptype"; ext plugged "$plugged"
        [ "$hot" = Yes ] && hot=HotSwap || hot=NULL
        emit PSU "$(nz "$mft" NULL)" "$(nz "$sn" NULL)" "$(nz "$pn" NULL)" "$hot" "$cap"
    done 3< $WORKDIR/psu.txt
    [ -n "${CNT[PSU]}" ] && return 0
    has_ipmi || return 0

    # dmidecode 没有电源信息时（如华为服务器），先从 BMC 的 FRU 里取电源的厂商/型号/SN
    local desc pmft pname psn ppn ppart
    $TO ipmitool fru print 2>/dev/null | awk '
        function out() { if(d ~ /(^|[^A-Za-z])(PS|PSU|Power)/) {
                m = F["Product Manufacturer"]; if(m=="") m=F["Board Mfg"];
                n = F["Product Name"];         if(n=="") n=F["Board Product"];
                s = F["Product Serial"];       if(s=="") s=F["Board Serial"];
                p = F["Product Part Number"];  if(p=="") p=F["Board Part Number"];
                print d "|" m "|" n "|" s "|" p }
            d=""; split("",F) }
        /^FRU Device Description/ { out(); d=substr($0,index($0,":")+1); gsub(/^[ \t]+|[ \t]+$/,"",d); next }
        { i=index($0,":"); if(!i) next; k=substr($0,1,i-1); v=substr($0,i+1); gsub(/^[ \t]+|[ \t]+$/,"",k); gsub(/^[ \t]+|[ \t]+$/,"",v); gsub(/\|/," ",v); F[k]=v }
        END { out() }' > $WORKDIR/psu_fru.txt

    # BMC 传感器里每块电源的状态和实时功率（如华为 PS1 Status / Power1），按编号排序后与 FRU 电源按顺序对应；
    # FRU 电源数量和传感器编号数量不一致时不对应，避免张冠李戴
    local i k v n=0 fru_n=0 idx
    local -a ps_order
    declare -A ps_st ps_pw
    $TO ipmitool sdr elist 2>/dev/null | awk -F'|' '
        { n=$1; gsub(/^[ \t]+|[ \t]+$/,"",n); st=$3; gsub(/[ \t]/,"",st); r=$5; gsub(/^[ \t]+|[ \t]+$/,"",r)
          u=toupper(n)
          if (!match(u, /^(POWER SUPPLY|PSU|PS|PWR|POWER)[ _]?[0-9]+/)) next
          id=substr(u,RSTART,RLENGTH); gsub(/[^0-9]/,"",id); id+=0
          if (r ~ /Watts/) { if (!(id in W)) { W[id]=1; print id "|w|" (r+0) } }
          else if (u ~ /STATUS/ && u !~ /FAN/ && st != "ns") print id "|s|" st }' > $WORKDIR/psu_sdr_idx.txt
    while IFS='|' read -r i k v; do
        [ "$k" = s ] && ps_st[$i]=$v
        [ "$k" = w ] && ps_pw[$i]=$v
    done < $WORKDIR/psu_sdr_idx.txt
    ps_order=( $(cut -d'|' -f1 $WORKDIR/psu_sdr_idx.txt | sort -n -u) )
    while IFS='|' read -r -u 3 desc pmft pname psn ppn; do
        is_junk "$psn" && is_junk "$pname" && continue
        fru_n=$((fru_n + 1))
    done 3< $WORKDIR/psu_fru.txt
    [ "$fru_n" -ne "${#ps_order[@]}" ] && ps_order=()
    while IFS='|' read -r -u 3 desc pmft pname psn ppn; do
        is_junk "$psn" && is_junk "$pname" && continue
        reset_x
        X_SLOT=$desc
        ext source fru; ext name "$pname"
        idx=${ps_order[$n]}; n=$((n + 1))
        if [ -n "$idx" ]; then
            case "${ps_st[$idx]}" in ok) X_HEALTH=PASSED ;; "") ;; *) X_HEALTH=FAILED ;; esac
            ext sensor_no "$idx"; ext sensor_status "${ps_st[$idx]}"; ext power_w "${ps_pw[$idx]}"
        fi
        ppart=$(echo "$pname" | grep -Eo '[0-9]+ ?W' | head -1 | tr -d ' ')
        case "$(echo "$pmft" | tr 'a-z' 'A-Z')" in HUAWE|HUAWEI*) pmft=Huawei ;; esac
        emit PSU "$(nz "$pmft" NULL)" "$(nz "$psn" NULL)" "$(nz "${ppn:-$pname}" NULL)" NULL "$(nz "$ppart" NULL)"
    done 3< $WORKDIR/psu_fru.txt
    [ -n "${CNT[PSU]}" ] && return 0

    # FRU 也没有时，用电源传感器兜底（只有在位/状态，没有 SN）
    local sname sid sstatus sent sread
    $TO ipmitool sdr type "Power Supply" 2>/dev/null > $WORKDIR/psu_sdr.txt
    while IFS='|' read -r -u 3 sname sid sstatus sent sread; do
        sname=$(echo "$sname" | trim); sstatus=$(echo "$sstatus" | trim); sread=$(echo "$sread" | trim)
        [ "$sstatus" = ns ] && continue
        echo "$sread" | grep -qi "absent" && continue
        reset_x
        X_SLOT=$sname
        case "$sstatus" in ok) X_HEALTH=PASSED ;; *) X_HEALTH=FAILED ;; esac
        ext source sdr; ext reading "$sread"
        emit PSU NULL "$sname" NULL "$sstatus" NULL
    done 3< $WORKDIR/psu_sdr.txt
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

# 操作系统信息：不单独上报，供 Host 的 ext_info 使用（OS_NAME OS_ID OS_VERSION_ID OS_MACHINE_ID OS_BOOT_TIME OS_BOOT_MODE OS_VIRT）
get_osinfo() {
    local btime
    osr() { [ -r /etc/os-release ] && awk -v k="$1" 'index($0,k"=")==1 { v=substr($0,length(k)+2); gsub(/^"|"$/,"",v); print v; exit }' /etc/os-release; }
    OS_ID=$(osr ID); OS_NAME=$(osr PRETTY_NAME); OS_VERSION_ID=$(osr VERSION_ID)
    [ -z "$OS_NAME" ] && [ -r /etc/redhat-release ] && OS_NAME=$(cat /etc/redhat-release)
    [ -z "$OS_NAME" ] && [ -r /etc/debian_version ] && OS_NAME="Debian $(cat /etc/debian_version)"
    [ -z "$OS_ID" ] && OS_ID=$system
    OS_MACHINE_ID=$(cat /etc/machine-id 2>/dev/null || cat /var/lib/dbus/machine-id 2>/dev/null)
    btime=$(awk '/^btime/{print $2}' /proc/stat)
    OS_BOOT_TIME=$(date -d @$btime '+%F %T' 2>/dev/null)
    OS_BOOT_MODE=$([ -d /sys/firmware/efi ] && echo UEFI || echo Legacy)
    OS_VIRT=""
    command -v systemd-detect-virt >/dev/null 2>&1 && OS_VIRT=$(systemd-detect-virt 2>/dev/null)
    return 0
}

#################### BMC / 端口模块 ####################
has_ipmi() {
    command -v ipmitool >/dev/null 2>&1 || return 1
    [ -e /dev/ipmi0 ] || [ -e /dev/ipmi/0 ] || [ -e /dev/ipmidev/0 ]
}

# 端口模块分类：读到的是可插拔光模块、AOC(有源光缆) 还是 DAC(铜缆)，输出 "类型|cable_type"
# 判定依据（ethtool -m 原文）：
#   DAC：Passive Cu cmplnce / Passive Cable / Base-CR / Twin Axial；QSFP 的 Transmitter technology 为 Copper cable；
#        或有源线缆(Active Cu cmplnce / Active Cable)且 Connector 为 Copper pigtail（有源铜缆）
#   AOC：合规码里有 AOC / Active Optical；有源线缆且接口不是铜；或 Connector 为 No separable connector / Optical pigtail（光纤一体）
#   Optic：其余（LC/MPO 等可插拔光模块）
port_module_kind() {
    local m=$1 conn tech
    conn=$(echo "$m" | kv "Connector")
    tech=$(echo "$m" | kv "Transmitter technology")
    if echo "$m" | grep -Eqi 'Passive Cu cmplnce|Passive Cable|Base-CR|Twin Axial|Twinax'; then
        echo "DAC|passive"
    elif echo "$m" | grep -Eqi 'AOC|Active Optical'; then
        echo "AOC|active"
    elif echo "$tech" | grep -qi copper; then
        echo "$tech" | grep -qi active && echo "DAC|active" || echo "DAC|passive"
    elif echo "$m" | grep -Eqi 'Active Cu cmplnce|Active Cable'; then
        echo "$conn" | grep -qi copper && echo "DAC|active" || echo "AOC|active"
    elif echo "$conn" | grep -Eqi 'Copper'; then
        echo "DAC|passive"
    elif echo "$conn" | grep -Eqi 'No separable connector|Optical pigtail'; then
        echo "AOC|active"
    else
        echo "Optic|"
    fi
}

# 端口模块：光模块(Optic) / AOC线 / DAC线（读网卡口上模块的 EEPROM：ethtool -m），电口没有模块会自动跳过
get_opticinfo() {
    command -v ethtool >/dev/null 2>&1 || return 0
    local nic m id ttype br alarms v kind ctype
    for nic in $(list_nics); do
        m=$($TO ethtool -m $nic 2>/dev/null)
        echo "$m" | grep -q "Identifier" || continue
        reset_x
        id=$(echo "$m" | kv "Identifier" | grep -Eo '\([^)]*\)' | head -1 | tr -d '()')
        ttype=$(echo "$m" | kv "Transceiver type" | awk -F': ' '{print $NF}')
        br=$(echo "$m" | kv "BR, Nominal")
        # SFF-8472 的 Identifier 0x03 同时表示 SFP/SFP+/SFP28，ethtool 一律显示 (SFP)，按速率细分
        if [ "$id" = SFP ]; then
            v=$(num "$br"); v=${v%%.*}
            if [ "${v:-0}" -ge 45000 ] 2>/dev/null || echo "$ttype" | grep -Eqi '50G'; then id=SFP56
            elif [ "${v:-0}" -ge 20000 ] 2>/dev/null || echo "$ttype" | grep -Eqi '25G'; then id=SFP28
            elif [ "${v:-0}" -ge 8000 ] 2>/dev/null || echo "$ttype" | grep -Eqi '10G|8G|16G'; then id=SFP+
            fi
        fi
        MFT=$(echo "$m" | kv "Vendor name")
        SN=$(echo "$m" | kv "Vendor SN")
        MOD=$(echo "$m" | kv "Vendor PN")
        X_FW=$(echo "$m" | kv "Vendor rev")
        X_LINK=$(cat /sys/class/net/$nic/operstate 2>/dev/null)
        v=$(ethtool -i $nic 2>/dev/null | kv "bus-info")
        echo "$v" | grep -Eq '^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-9]$' && X_PCI=$v
        # slot = 所在网卡的物理插槽（PCIe PhySlot）；所在网口见 ext_info.nic
        X_SLOT=$(pci_physlot "$X_PCI")
        X_TEMP=$(echo "$m" | kv "Module temperature" | grep -Eo '^-?[0-9]+')
        # DDM 无效判断：很多 DAC/AOC 线缆不支持 DDM，读出来全是 0xFFFF（电压 6.5535V、偏置 131.07mA），此时不判告警
        local ddm=1
        if echo "$m" | kv "Module voltage" | grep -q '^6\.553' || echo "$m" | grep -v threshold | grep -Eq 'bias current[^:]*:[[:space:]]*131\.07'; then
            ddm=0; X_TEMP=""
        fi
        # DDM 告警：出现 alarm On 视为异常（如收光过低、温度过高）
        alarms=$(echo "$m" | grep -Ei '(alarm|warning)[[:space:]]*:[[:space:]]*On' | awk -F: '{print $1}' | trim | paste -sd';' -)
        if [ $ddm -eq 0 ]; then
            ext ddm unsupported
        elif echo "$alarms" | grep -qi alarm; then
            X_HEALTH=FAILED
        elif [ -n "$X_TEMP" ] || echo "$m" | grep -qi 'alarm'; then
            X_HEALTH=PASSED
        fi
        ext nic "$nic"
        ext connector "$(echo "$m" | kv "Connector" | grep -Eo '\([^)]*\)' | head -1 | tr -d '()')"
        ext wavelength "$(echo "$m" | kv "Laser wavelength")"
        ext length "$(echo "$m" | grep -E '^[[:space:]]*Length \(' | grep -Ev ':[[:space:]]*0(km|m)?[[:space:]]*$' | sed 's/[[:space:]]*:[[:space:]]*/=/' | trim | paste -sd';' -)"
        ext br_nominal "$br"
        ext vendor_oui "$(echo "$m" | kv "Vendor OUI")"
        ext date_code "$(echo "$m" | kv "Date code")"
        if [ $ddm -eq 1 ]; then
            ext voltage "$(echo "$m" | kv "Module voltage")"
            # 发光/收光功率(dBm)、偏置电流(mA)，QSFP 多通道用逗号分隔；排除告警阈值行
            ext tx_power_dbm "$(echo "$m" | grep -v threshold | grep -E 'Laser output power|Transmit avg optical power' | grep -Eo '(-?inf|[-0-9.]+) dBm' | awk '{print $1}' | paste -sd, -)"
            ext rx_power_dbm "$(echo "$m" | grep -v threshold | grep -E 'Receiver signal average optical power|Rcvr signal avg optical power' | grep -Eo '(-?inf|[-0-9.]+) dBm' | awk '{print $1}' | paste -sd, -)"
            ext bias_ma "$(echo "$m" | grep -v threshold | grep -E 'Laser bias current|Laser tx bias current' | grep -Eo '[0-9.]+ mA' | awk '{print $1}' | paste -sd, -)"
            ext alarms "$alarms"
        fi
        IFS='|' read -r kind ctype <<< "$(port_module_kind "$m")"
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
#     ext_info 明细 —— 紧跟在主表后，把 ext_info 的 JSON 按 key 拆成列，行与主表一一对应（首列为 sn 便于对照；firmware/capacity_gb 等也在其中）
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
              "asset_status=资产状态,slot=槽位,firmware=固件,capacity_gb=容量(GB),pci_addr=PCI地址,driver=驱动," \
              "link_status=链路状态,power_on_hours=通电时长(h),life_left=剩余寿命(%),temperature=温度(℃)," \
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
    write_xls
else
    echo "done: machine_type=$MACHINE_TYPE sys_sn=$SYS_SN sys_version=$SYS_VERSION asset_status=$ASSET_STATUS $summary"
    echo "report: url=$REPORT_URL total=$((REPORT_OK + REPORT_FAIL)) ok=$REPORT_OK fail=$REPORT_FAIL"
    if [ "$REPORT_FAIL" -gt 0 ]; then
        echo "上报失败明细（原始 JSON 见 ${logfile}.fail）:"
        for f in "${REPORT_FAIL_LIST[@]}"; do echo "  $f"; done
    fi
fi
#end
