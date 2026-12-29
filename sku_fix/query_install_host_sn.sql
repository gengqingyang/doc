-- 只读 · ClickHouse-BD（Superset 23）· 按主机名核验装机版 Host 硬件 SN。
-- 登录抽样请使用同目录 query_latest_install_physical_sys_sn.sql，按业务 sys_sn 最新状态筛物理机。
-- 本查询保留历史 export_install.sql 的主机名口径，可能包含虚机，不依赖导出表或 CSV。
-- 示例为北京时间 [2026-12-21 17:34:00, 2026-12-28 17:34:00)。改 end_time 或回看天数即可。
-- 全窗口所有 Host 的非空镜像标签必须只有装机版。旧键 image_type 和新键 img 都参与冲突判定。
-- 先判定标签，再排除 sn 为 NULL、空串或纯空白的行。首末时间和统计仅涵盖有硬件 SN 的行。
-- 缺业务 SN 的行可入选，但空业务 SN 不参与去重统计。两种 SN 都不相互填补。
-- 同秒时以 rid 和其余显示字段的字典序稳定选整行，不能据此推断先后。该窗口未检出 report_id。
WITH
    toDateTime('2026-12-28 17:34:00', 'Asia/Shanghai') AS end_time,
    end_time - INTERVAL 7 DAY AS start_time,
    host_rows AS
    (
        SELECT
            trimBoth(ifNull(shostname, '')) AS host_key,
            replaceRegexpAll(ifNull(sn, ''), '^[[:space:]]+|[[:space:]]+$', '') AS host_sn,
            replaceRegexpAll(ifNull(sys_sn, ''), '^[[:space:]]+|[[:space:]]+$', '') AS business_sn,
            trimBoth(ifNull(manufacturer, '')) AS host_manufacturer,
            trimBoth(ifNull(model, '')) AS host_model,
            trimBoth(ifNull(specification, '')) AS host_specification,
            stime AS report_time,
            ifNull(ext_info, '') AS info,
            JSONExtractString(info, 'image_type') AS old_img,
            JSONExtractString(info, 'img') AS new_img,
            if(empty(new_img), old_img, new_img) AS image_type,
            trimBoth(JSONExtractString(info, 'ch_type')) AS new_chassis,
            if(empty(new_chassis), trimBoth(JSONExtractString(info, 'chassis_type')), new_chassis) AS chassis_type,
            trimBoth(JSONExtractString(info, 'virt')) AS host_virt,
            trimBoth(JSONExtractString(info, 'rid')) AS report_id
        FROM edge_ods.o_edge_server_base_info
        WHERE stime >= start_time AND stime < end_time
          AND hardware_type = 'Host' AND notEmpty(host_key)
    ),
    host_reports AS
    (
        SELECT
            host_key, host_sn, business_sn, report_time, old_img, new_img, report_id,
            notEmpty(host_sn) AS has_sn,
            tuple(host_sn, business_sn, host_manufacturer, host_model, host_specification,
                  image_type, chassis_type, host_virt, report_time, report_id) AS report_row
        FROM host_rows
    ),
    aggregated_hosts AS
    (
        SELECT
            host_key,
            argMaxIf(report_row, tuple(report_time, report_id, report_row), has_sn) AS latest_report,
            minIf(report_time, has_sn) AS first_report_time,
            maxIf(report_time, has_sn) AS last_report_time,
            uniqExactIf(host_sn, has_sn) AS host_sn_count,
            groupUniqArrayIf(10)(host_sn, has_sn) AS reported_host_sns,
            uniqExactIf(business_sn, has_sn AND notEmpty(business_sn)) AS business_sn_count,
            groupUniqArrayIf(10)(business_sn, has_sn AND notEmpty(business_sn)) AS reported_business_sns,
            countIf(has_sn) AS host_report_rows
        FROM host_reports
        GROUP BY host_key
        HAVING countIf(old_img = '装机版' OR new_img = '装机版') > 0
           AND countIf(old_img NOT IN ('', '装机版') OR new_img NOT IN ('', '装机版')) = 0
           AND countIf(has_sn) > 0
    )
SELECT
    host_key AS host_name,
    tupleElement(latest_report, 1) AS host_sn,
    tupleElement(latest_report, 2) AS business_sn,
    tupleElement(latest_report, 3) AS host_manufacturer,
    tupleElement(latest_report, 4) AS host_model,
    tupleElement(latest_report, 5) AS host_specification,
    tupleElement(latest_report, 6) AS image_type,
    tupleElement(latest_report, 7) AS chassis_type,
    tupleElement(latest_report, 8) AS host_virt,
    tupleElement(latest_report, 9) AS latest_report_time,
    tupleElement(latest_report, 10) AS latest_report_id,
    first_report_time,
    last_report_time,
    host_sn_count,
    reported_host_sns,
    business_sn_count,
    reported_business_sns,
    host_report_rows
FROM aggregated_hosts
ORDER BY last_report_time DESC, host_key
LIMIT 100000
