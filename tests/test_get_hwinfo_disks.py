"""Run with python3 tests/test_get_hwinfo_disks.py. No hardware or network access."""

import json
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "get_hwinfo.sh"


def functions():
    # Extract only definitions and the output schema. Never source setup or main.
    src = SCRIPT.read_text(encoding="utf-8")
    defs = re.findall(r"^\w+\(\)[ \t]*\{(?:[^\n]*\}[ \t]*$|[^\n]*\n.*?^\}$)", src, re.M | re.S)
    keys = re.findall(r"^(?:EXTRA_KEYS|EXT_FIRST_KEYS)=\([^)]+\)", src, re.M)
    return "\n".join(keys + defs).replace("/sys/", "./sys/").replace("/proc/meminfo", "./meminfo")


SETUP = r'''
DRY_RUN=1
WORKDIR=$PWD
MACHINE_TYPE=physical
DISK_COUNT=0
REPORT_ID=test
COMPONENT_COUNT=0
REPORT_OK=0
REPORT_FAIL=0
CONNECT_RETRIES=0
CPU_MODEL=demo
CPU_SOCKETS=1
MEM_SLOTS_USED=1
NIC_CARDS=($'nic\t1\t\t\tvpd\t')
if (( BASH_VERSINFO[0] >= 4 )); then declare -A CNT; else Disk=1; Host=2; fi
: > sg_map.txt
: > trace
echo 'MemTotal: 8388608 kB' > meminfo
dmi() { :; }
ww=5000123456789011
other=5000123456789012
a=5000000000000001
b=5000000000000002
demo_sn=DEMO123456
devices="sdb sdc"
controllers=2
ww_b=$ww; ww_c=$ww
addr_b=$a; addr_c=$b
sn_b=$demo_sn; sn_c=$demo_sn
ircu_block_ids() {
    case "$1" in
        sdb) echo "$ww_b|$addr_b" ;;
        sdc) echo "$ww_c|$addr_c" ;;
        *) echo '|' ;;
    esac
}
sas3ircu() {
    local c
    if [ "$1" = LIST ]; then
        for ((c=0;c<controllers;c++)); do echo "$c TYPE Controller ID"; done
        return
    fi
    printf '%s\n' 'Device is a Hard disk' 'Enclosure # : 1' 'Slot # : 2' 'State : Ready' \
        'Size (in MB)/(in sectors) : 512000/1048576000' 'Manufacturer : Test' \
        'Model Number : Disk' "Serial No : $demo_sn" "GUID : $ww" 'Protocol : SAS' \
        'Drive Type : SAS_HDD' "SAS Address : $(if [ "$1" = 0 ]; then echo "$a"; else echo "$b"; fi)"
}
lspci() { [ "$1" != -m ] || echo 'LSI SAS-3 controller'; }
scsi_driver_of() { echo mpt3sas; }
is_raid_volume() { return 1; }
lsblk() {
    local d
    case "$*" in
        *NAME,TYPE*) for d in $devices; do echo "$d disk"; done ;;
        *NAME,SERIAL*) for d in $devices; do
            case "$d" in sdb) echo "$d $sn_b";; sdc) echo "$d $sn_c";; esac
        done ;;
        *SIZE*nvme*) echo 500000000000 ;;
        *SIZE*) echo 536870912000 ;;
    esac
}
smartctl() {
    echo "$*" >> trace
    [ "$1" = -a ] || return 1
    probe "$2"
}
probe() { printf 'Serial Number: %s\nSMART Health Status: OK\n' "$demo_sn"; }
curl() { exit 99; }
wget() { exit 99; }
'''

RUN = r'''
get_diskinfo
reset_x
host_summary_ext
emit Host Test host1 model NULL 2U
'''

SG = r'''
devices=sdb
controllers=1
a=""; ww=""; sn_b=DEMO1234
ircu_sg_block() { echo sdb; }
echo "/dev/sg8 $demo_sn" > sg_map.txt
probe() {
    if [ "$1" = /dev/sdb ]; then
        printf 'Serial Number: %s\nSMART Health Status: FAILED\n' "$demo_sn"
        return 8
    fi
    return 2
}
'''

NVME = r'''
devices="nvme5n1 nvme5c1n1"
lspci() { :; }
probe() {
    if [ "$1" = /dev/nvme5n1 ]; then echo 'SMART Health Status: FAILED'; return 8; fi
    printf 'Model Number: DEMO DRIVE\nSerial Number: NVMEDEMO0001\nSMART Health Status: OK\n'
    echo 'PCI Vendor/Subsystem ID: 0x144d'
    if [ -n "$fixture_total" ]; then echo "Total NVM Capacity: $fixture_total"; fi
    echo "Namespace 1 Size/Capacity: $fixture_ns_size"
}
fixture_ns_size='500 GB'
blk_bytes() { return 1; }
'''


class DiskTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.prelude = functions() + "\n" + SETUP

    def collect(self, setup):
        with tempfile.TemporaryDirectory() as tmp:
            result = subprocess.run(
                ["/bin/bash", "--noprofile", "--norc"], cwd=tmp,
                input=self.prelude + "\n" + setup + "\n" + RUN,
                env={"LC_ALL": "C", "PATH": "/usr/bin:/bin"},
                text=True, capture_output=True, timeout=20,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stderr, "")
            self.trace = (Path(tmp) / "trace").read_text().splitlines()
        rows = [json.loads(line) for line in result.stdout.splitlines()]
        for row in rows:
            row["ext_info"] = json.loads(row["ext_info"])
        self.assertEqual(rows[-1]["htype"], "Host")
        self.host = rows.pop()["ext_info"]
        self.assertEqual(self.host["catn"]["Disk"], len(rows))
        return rows

    def one_disk(self, setup, gb="537"):
        rows = self.collect(setup)
        self.assertEqual((self.host["ndisk"], self.host.get("disk_gb")), ("1", gb))
        self.assertEqual(rows[0]["ext_info"]["gb"], gb)
        return rows[0]

    def test_dual_hba(self):
        for cfg in ("", 'ww_c=""', 'ww_b=""; ww_c=""', 'ww_c=""; sn_c=""',
                    'ww_c=""; sn_c=DEMO1234', 'ww_b=""; sn_b=123456'):
            with self.subTest(cfg=cfg):
                disk = self.one_disk(cfg)
                self.assertEqual(disk["ext_info"]["sas_devs"], "sdb,sdc")
                self.assertEqual(disk["ext_info"]["ctrls"], "0,1")
                self.assertTrue(self.host["ok"])
                self.assertEqual(self.trace.count("-a /dev/sdb"), 1)
                self.assertEqual(self.trace.count("-a /dev/sdc"), 1)

    def test_inferred_wwid_does_not_hide_another_disk(self):
        rows = self.collect(r'''
ww_c=""; addr_b=5000000000000099; sn_b=""
probe() {
    if [ "$1" = /dev/sdb ]; then
        printf 'Serial Number: OTHER1234\nSMART Health Status: FAILED\n'; return 8
    fi
    printf 'Serial Number: %s\nSMART Health Status: OK\n' "$demo_sn"
}
''')
        self.assertEqual([(r["sn"], r["disk_health"]) for r in rows],
                         [("DEMO123456", "PASSED"), ("OTHER1234", "FAILED")])
        self.assertEqual(self.host["disk_gb"], "1074")
        self.assertIn("disk_ircu_id_conflict", self.host["err"])
        self.assertNotIn("sas_devs", rows[0]["ext_info"])

    def test_truncated_sn_preserves_smart_failure(self):
        disk = self.one_disk(r'''
ww_c=""; sn_c=DEMO1234
probe() {
    echo "Serial Number: $demo_sn"
    if [ "$1" = /dev/sdc ]; then echo 'SMART Health Status: FAILED'; return 8; fi
    echo 'SMART Health Status: OK'
}
''')
        self.assertEqual(disk["disk_health"], "FAILED")
        self.assertEqual(disk["ext_info"]["sm_rc"], "8")
        self.assertEqual(disk["ext_info"]["dev"], "sdc")
        self.assertEqual(self.trace.count("-a /dev/sdc"), 1)

    def test_unverified_truncation_is_not_merged(self):
        for response in ("return 124", "echo 'Serial Number: DEMO1234OTHER'; return 8"):
            with self.subTest(response=response):
                rows = self.collect(r'''
ww_c=""; sn_c=DEMO1234
probe() {
    if [ "$1" = /dev/sdc ]; then RESPONSE; fi
    printf 'Serial Number: %s\nSMART Health Status: OK\n' "$demo_sn"
}
'''.replace("RESPONSE", response))
                self.assertEqual(len(rows), 2)
                self.assertEqual(rows[0]["disk_health"], "PASSED")
                self.assertNotIn("sas_devs", rows[0]["ext_info"])
                self.assertIn("disk_ircu_id_conflict", self.host["err"])
                self.assertEqual(self.trace.count("-a /dev/sdc"), 1)

    def test_conflicting_wwid_is_not_overwritten_by_address(self):
        rows = self.collect('ww_c=""; ww_b=$other')
        self.assertEqual(len(rows), 2)
        self.assertEqual(rows[0]["ext_info"]["dev"], "sdc")
        self.assertNotIn("sas_devs", rows[0]["ext_info"])
        self.assertIn("disk_ircu_id_conflict", self.host["err"])

    def test_shared_sas_address_does_not_assign_a_wwid(self):
        rows = self.collect(r'''
list_ircu_disks() {
    [ "$3" -gt 0 ] || return 0
    echo "0|1|2|Ready|512000/1048576000|Test|Disk||$demo_sn|$ww|SAS|SAS_HDD|$a" >> ircu_records.txt
    echo "1|1|3|Ready|512000/1048576000|Test|Disk||$demo_sn|$other|SAS|SAS_HDD|$a" >> ircu_records.txt
}
ww_b=$other; ww_c=""; addr_c=$a
''')
        self.assertFalse(self.host["ok"])
        self.assertTrue(all("sas_devs" not in row["ext_info"] for row in rows))

    def test_sg_does_not_read_raid_alias(self):
        disk = self.one_disk(SG + r'''
is_raid_volume() { [ "$1" = sdb ]; }
probe() {
    echo "Serial Number: $demo_sn"
    if [ "$1" = /dev/sdb ]; then echo 'SMART Health Status: FAILED'; return 8; fi
    echo 'SMART Health Status: OK'
}
''')
        self.assertEqual(disk["disk_health"], "PASSED")
        self.assertEqual(disk["ext_info"]["dev"], "/dev/sg8")
        self.assertNotIn("-a /dev/sdb", self.trace)

    def test_sg_failure_retries_block(self):
        disk = self.one_disk(SG)
        self.assertEqual(disk["disk_health"], "FAILED")
        self.assertEqual(disk["ext_info"]["dev"], "sdb")
        self.assertEqual(disk["ext_info"]["sm_rc"], "8")
        self.assertEqual(self.trace.count("-a /dev/sdb"), 1)

    def test_sg_and_block_timeout_count_once(self):
        disk = self.one_disk(SG + "\nprobe() { return 124; }")
        self.assertEqual(disk["disk_health"], "UNKNOWN")
        self.assertEqual(self.host["err"], "disk_smartctl")

    def test_sas_no_controller_keeps_metadata_and_fault(self):
        disk = self.one_disk(r'''
lspci() { :; }
probe() {
    if [ "$1" = /dev/sdb ]; then echo 'SMART Health Status: FAILED'; return 8; fi
    printf 'Vendor: Test\nProduct: SAS DRIVE\nSerial Number: %s\nSMART Health Status: OK\n' "$demo_sn"
    echo 'User Capacity: 536,870,912,000 bytes [537 GB]'
}
''')
        self.assertEqual(disk["disk_health"], "FAILED")
        self.assertEqual(disk["sn"], "DEMO123456")
        self.assertEqual(disk["model"], "SAS DRIVE")
        self.assertEqual(disk["manuf"], "Test")

    def test_nvme_single_namespace_fallback(self):
        for size in ("500 GB", "500,000,000,000 [500 GB]"):
            with self.subTest(size=size):
                disk = self.one_disk(NVME + f"\nfixture_ns_size='{size}'", "500")
                self.assertEqual(disk["sn"], "NVMEDEMO0001")
                self.assertEqual(disk["model"], "DEMO DRIVE")
                self.assertEqual(disk["manuf"], "0x144d")
                self.assertEqual(disk["disk_health"], "FAILED")
                self.assertEqual(disk["ext_info"]["dev"], "nvme5n1")
                self.assertEqual(disk["ext_info"]["sm_rc"], "8")
                self.assertTrue(self.host["ok"])

    def test_nvme_multins_does_not_copy_namespace_size(self):
        rows = self.collect(NVME + '\ndevices="nvme5n1 nvme5n2"')
        self.assertNotIn("gb", rows[0]["ext_info"])
        self.assertIn("disk_nvme_total_missing", self.host["err"])

    def test_nvme_total_precedes_namespace(self):
        disk = self.one_disk(NVME + "\nfixture_total='1,200,000,000,000 [1.20 TB]'", "1200")
        self.assertEqual(disk["disk_health"], "FAILED")

    def test_nvme_single_path(self):
        disk = self.one_disk(NVME + "\ndevices=nvme5c1n1", "500")
        self.assertEqual(disk["disk_health"], "PASSED")
        self.assertEqual(disk["manuf"], "0x144d")

    def test_nvme_different_subsystems_do_not_share_metadata(self):
        rows = self.collect(NVME + '\ndevices="nvme5n1 nvme6n1"')
        self.assertEqual(len(rows), 2)
        self.assertEqual(rows[0]["sn"], "nvme5n1")
        self.assertNotIn("gb", rows[0]["ext_info"])
        self.assertEqual(rows[1]["ext_info"]["gb"], "500")

    def test_nvme_multins_can_use_whole_drive_capacity(self):
        disk = self.one_disk(NVME + '\ndevices="nvme5n1 nvme5n2"\nfixture_total="1.20 TB"', "1200")
        self.assertNotIn("err", self.host)

    def test_nvme_multins_sums_each_namespace_once(self):
        disk = self.one_disk(NVME + r'''
devices="nvme5n1 nvme5c1n1 nvme5n2 nvme5c1n2"
blk_bytes() { echo 500000000000; }
''', "1000")
        self.assertEqual(disk["ext_info"]["ns_devs"], "nvme5n1=500000000000,nvme5n2=500000000000")
        self.assertEqual(len([t for t in self.trace if t.startswith("-a ")]), 4)

    def test_nvme_uses_kernel_nsid(self):
        setup = NVME + r'''
for d in $devices; do
    mkdir -p "sys/block/$d"
    echo 3 > "sys/block/$d/nsid"
done
'''
        rows = self.collect(setup)
        self.assertNotIn("gb", rows[0]["ext_info"])
        self.one_disk(setup.replace("Namespace 1", "Namespace 3"), "500")

    def test_nvme_conflict_does_not_copy_vendor_or_size(self):
        rows = self.collect(NVME.replace("echo 'SMART Health Status: FAILED'",
                                        "echo 'Serial Number: OTHER'; echo 'SMART Health Status: FAILED'"))
        self.assertEqual(rows[0]["sn"], "OTHER")
        self.assertEqual(rows[0]["manuf"], "NULL")
        self.assertNotIn("gb", rows[0]["ext_info"])
        self.assertIn("disk_nvme_identity_conflict", self.host["err"])


if __name__ == "__main__":
    unittest.main()
