-- 只读 · ClickHouse-BD（Superset 23）· 最新装机版物理机业务 SN，供 get_hwinfo 抽样。
-- 每周三复用时只替换 end_time 为固定的北京时间截止点，所有分桶共用同一个时间。
-- 示例窗口为 [2026-12-21 17:34:00, 2026-12-28 17:34:00)，始终回看 7 天。
-- 先按去首尾空白的 sys_sn 取窗口内最新 Host 时间，保留该秒所有行，再判断资格。
-- 旧 image_type 和新 img 都在 ext_info 中。两者至少一项精确等于装机版，另一项须相同或空。
-- 每一行都须明确为 physical 且 virt 为 none。任一行未知或冲突即剔除，不回退到历史状态。
-- 同秒都合格时取整行元组的字典序最大值，rid 仅用于稳定排序，不推断该秒内先后。
-- 本窗口有 rid，未发现 report_id。缺少 rid 时其余输出字段仍能决定相同的展示结果。
-- 登录标识为 sys_sn。Host.sn 仅作硬件核验，缺失时 host_sn_missing = 1，仍保留业务 SN。
-- 只查非空硬件 SN 的旧用途见 query_install_host_sn.sql，其按主机名核验整个窗口。
-- 分桶可在 latest_times 的 GROUP BY 前加 AND modulo(cityHash64(node_id), 60) = 0，
-- 桶号遍历 0 到 59，核对全量计数、唯一数及摘要后再更新私有名单。
WITH
    toDateTime('2026-12-28 17:34:00', 'Asia/Shanghai') AS end_time,
    end_time - INTERVAL 7 DAY AS start_time,
    latest_times AS
    (
        SELECT replaceRegexpAll(ifNull(sys_sn, ''), '^[[:space:]]+|[[:space:]]+$', '') AS node_id, max(stime) AS last_time
        FROM edge_ods.o_edge_server_base_info
        WHERE stime >= start_time AND stime < end_time
          AND hardware_type = 'Host' AND notEmpty(node_id)
        GROUP BY node_id
    ),
    current_reports AS
    (
        SELECT
            replaceRegexpAll(ifNull(sys_sn, ''), '^[[:space:]]+|[[:space:]]+$', '') AS node_id,
            stime AS report_time,
            replaceRegexpAll(ifNull(sn, ''), '^[[:space:]]+|[[:space:]]+$', '') AS hardware_sn,
            trimBoth(ifNull(script_version, '')) AS collector_version,
            trimBoth(ifNull(sys_version, '')) AS system_version,
            ifNull(machine_type, '') AS machine,
            ifNull(ext_info, '') AS info,
            JSONExtractString(info, 'virt') AS virt_type,
            JSONExtractString(info, 'image_type') AS old_img,
            JSONExtractString(info, 'img') AS new_img,
            trimBoth(JSONExtractString(info, 'rid')) AS batch_id,
            if(empty(new_img), old_img, new_img) AS image_label,
            (old_img = '装机版' OR new_img = '装机版')
                AND old_img IN ('', '装机版') AND new_img IN ('', '装机版') AS is_install,
            multiIf(empty(new_img), 'image_type', empty(old_img), 'img', 'both') AS image_source,
            (is_install AND machine = 'physical' AND virt_type = 'none') AS eligible
        FROM edge_ods.o_edge_server_base_info
        WHERE stime >= start_time AND stime < end_time
          AND hardware_type = 'Host' AND notEmpty(node_id)
          AND (node_id, stime) GLOBAL IN (SELECT node_id, last_time FROM latest_times)
    ),
    physical_hosts AS
    (
        SELECT
            node_id,
            max(report_time) AS last_seen,
            max(tuple(batch_id, hardware_sn, collector_version, system_version,
                      image_label, machine, virt_type, image_source)) AS report
        FROM current_reports
        GROUP BY node_id
        HAVING min(eligible) = 1
    )
SELECT
    node_id AS sys_sn,
    toString(last_seen, 'Asia/Shanghai') AS latest_report_time,
    tupleElement(report, 5) AS image_type,
    tupleElement(report, 6) AS machine_type,
    tupleElement(report, 7) AS virt,
    tupleElement(report, 3) AS script_version,
    tupleElement(report, 4) AS sys_version,
    tupleElement(report, 2) AS host_sn,
    empty(tupleElement(report, 2)) AS host_sn_missing,
    tupleElement(report, 8) AS image_source
FROM physical_hosts
ORDER BY sys_sn
