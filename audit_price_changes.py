#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
销控价格与状态变动自动审计脚本 (audit_price_changes.py)

严格遵循规范第七条，在更新前后采集全量单位快照并生成 5 类变动明细：
  1. 新增开价在售单位（全新上线且带公开标价）
  2. 状态转为公开定价在售 / 招标转公开定价
  3. 现有公开定价在售单位价格变动（加价 / 降价）
  4. 待售 / 暂停销售转为在售招标推售（参考提示）
  5. 新增成交转已售汇总（按项目统计）
"""

import argparse
import json
import os
from collections import defaultdict
from datetime import datetime
import openpyxl

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
DEFAULT_EXCEL = os.path.join(BASE_DIR, "香港一手新盘销控汇总.xlsx")
DEFAULT_SNAPSHOT = "/tmp/hk_prod_pre_update_snapshot.json"
DEFAULT_LOG = os.path.join(BASE_DIR, "update_price_diff.log")

INVALID_PRICE_TOKENS = {"", "-", "暂无", "None", "N/A", "招标单位"}


def _norm_str(val):
    if val is None:
        return ""
    return str(val).strip()


def _norm_num(val):
    """将数值或数字字符串标准化为整数/小数数值，便于精准比较与展示。"""
    s = _norm_str(val).replace(",", "").replace("$", "")
    if s in INVALID_PRICE_TOKENS:
        return None
    try:
        num = float(s)
        if num <= 0:
            return None
        return int(round(num)) if abs(num - round(num)) < 1e-6 else num
    except ValueError:
        return None


def _fmt_hkd(val):
    num = _norm_num(val)
    if num is None:
        return _norm_str(val) or "-"
    return f"${num:,}"


def _is_public_priced(unit):
    return (
        unit["status"] in ("在售", "已定价未售")
        and unit["tender"] != "是"
        and (_norm_num(unit["price"]) is not None or _norm_num(unit["psf"]) is not None)
    )


def _is_tender_on_sale(unit):
    return unit["status"] in ("在售", "已定价未售") and (
        unit["tender"] == "是" or unit["price"] == "招标单位"
    )


def load_units_from_excel(excel_path):
    """读取全局汇总表（支持标准 20 列，并兼容历史残留的 14 列错位行）。"""
    if not os.path.exists(excel_path):
        raise FileNotFoundError(f"未找到销控汇总表: {excel_path}")

    wb = openpyxl.load_workbook(excel_path, read_only=True, data_only=True)
    ws = wb.active
    rows = ws.iter_rows(values_only=True)

    headers = None
    for row in rows:
        if row and "项目名称" in [_norm_str(x) for x in row]:
            headers = [_norm_str(x) for x in row]
            break

    if not headers:
        wb.close()
        raise RuntimeError(f"无法在汇总表中定位表头行: {excel_path}")

    idx_proj = headers.index("项目名称")
    idx_bld = headers.index("楼栋名称")
    idx_fl = headers.index("楼层")
    idx_rm = headers.index("房号")
    idx_status = headers.index("销控状态")
    idx_price = headers.index("单位总价 (港币)")
    idx_psf = headers.index("实用呎价 (港币/呎)")
    idx_tender = headers.index("是否招标")

    units = {}
    for row in rows:
        if not row or not any(row):
            continue

        # 兼容历史 14 列错位行: (区域, 项目名称, 商圈, 开发商, 楼栋, 楼层, 房号, 户型, 面积, 状态, 成交日, 总价, 呎价, 是否招标)
        if len(row) >= 14 and _norm_str(row[13]) in ("是", "否") and (len(row) < 15 or row[14] is None):
            proj = _norm_str(row[1])
            bld = _norm_str(row[4])
            fl = _norm_str(row[5])
            rm = _norm_str(row[6])
            status = _norm_str(row[9])
            price = _norm_str(row[11])
            psf = _norm_str(row[12])
            tender = _norm_str(row[13])
        else:
            if len(row) <= idx_psf:
                continue
            proj = _norm_str(row[idx_proj])
            bld = _norm_str(row[idx_bld])
            fl = _norm_str(row[idx_fl])
            rm = _norm_str(row[idx_rm])
            status = _norm_str(row[idx_status])
            price = _norm_str(row[idx_price])
            psf = _norm_str(row[idx_psf])
            tender = _norm_str(row[idx_tender]) if len(row) > idx_tender else ""

        if not proj:
            continue

        key = f"{proj}|||{bld}|||{fl}|||{rm}"
        units[key] = {
            "project": proj,
            "building": bld,
            "floor": fl,
            "room": rm,
            "status": status,
            "price": price,
            "psf": psf,
            "tender": tender,
        }

    wb.close()
    return units


def cmd_snapshot(excel_path, snapshot_path):
    if not os.path.exists(excel_path):
        print(f"⚠️ 未找到基准汇总表 {excel_path}，跳过更新前快照保存。")
        return 0
    units = load_units_from_excel(excel_path)
    os.makedirs(os.path.dirname(os.path.abspath(snapshot_path)), exist_ok=True)
    payload = {
        "captured_at": datetime.now().strftime("%Y-%m-%d %H:%M:%S"),
        "excel_path": excel_path,
        "unit_count": len(units),
        "units": units,
    }
    with open(snapshot_path, "w", encoding="utf-8") as f:
        json.dump(payload, f, ensure_ascii=False)
    print(f"📸 已保存更新前单位快照: {len(units)} 套 -> {snapshot_path}")
    return 0


def _group_by_project(items, getter=lambda x: x):
    grouped = defaultdict(list)
    for item in items:
        u = getter(item)
        grouped[u["project"]].append(item)
    return grouped


def compute_diff(prev_units, curr_units):
    new_on_sale = []
    converted_to_public_priced = []
    price_changed = []
    converted_to_tender_on_sale = []
    new_sold = []

    for key, curr in curr_units.items():
        prev = prev_units.get(key)
        curr_priced = _is_public_priced(curr)
        curr_tender = _is_tender_on_sale(curr)

        if prev is None:
            if curr_priced:
                new_on_sale.append(curr)
            elif curr_tender:
                converted_to_tender_on_sale.append({"prev": None, "curr": curr})
            if curr["status"] == "已售":
                new_sold.append(curr)
            continue

        if curr["status"] == "已售" and prev["status"] != "已售":
            new_sold.append(curr)

        prev_priced = _is_public_priced(prev)
        prev_tender = _is_tender_on_sale(prev)

        if not prev_priced and curr_priced:
            converted_to_public_priced.append({"prev": prev, "curr": curr})
        elif prev_priced and curr_priced:
            p_total, c_total = _norm_num(prev["price"]), _norm_num(curr["price"])
            p_psf, c_psf = _norm_num(prev["psf"]), _norm_num(curr["psf"])
            if p_total != c_total or p_psf != c_psf:
                price_changed.append({"prev": prev, "curr": curr})
        elif not prev_priced and not prev_tender and curr_tender:
            converted_to_tender_on_sale.append({"prev": prev, "curr": curr})

    return {
        "new_on_sale": new_on_sale,
        "converted_to_public_priced": converted_to_public_priced,
        "price_changed": price_changed,
        "converted_to_tender_on_sale": converted_to_tender_on_sale,
        "new_sold": new_sold,
    }


def format_diff_report(diff, prev_count, curr_count):
    lines = []
    now_str = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    lines.append("=" * 68)
    lines.append(f"📊 销控价格与状态变动审计报告 ({now_str})")
    lines.append(f"   对比单位总数: {prev_count} 套 -> {curr_count} 套")
    lines.append(
        f"   新增开价在售: {len(diff['new_on_sale'])} 套 | "
        f"转公开定价在售: {len(diff['converted_to_public_priced'])} 套 | "
        f"在售价变动: {len(diff['price_changed'])} 套 | "
        f"转在售招标: {len(diff['converted_to_tender_on_sale'])} 套 | "
        f"新增成交: {len(diff['new_sold'])} 套"
    )
    lines.append("=" * 68)

    if diff["new_on_sale"]:
        lines.append("\n[1] 新增开价在售单位:")
        for proj, items in sorted(_group_by_project(diff["new_on_sale"]).items()):
            lines.append(f"  【{proj}】({len(items)} 套)")
            for u in items:
                lines.append(
                    f"    - {u['building']} {u['floor']}楼 {u['room']}室 | "
                    f"{u['status']} | 总价 {_fmt_hkd(u['price'])} | 呎价 {_fmt_hkd(u['psf'])}/呎"
                )

    if diff["converted_to_public_priced"]:
        lines.append("\n[2] 状态转换为公开定价在售（含招标转公开标价）:")
        for proj, items in sorted(_group_by_project(diff["converted_to_public_priced"], lambda x: x["curr"]).items()):
            lines.append(f"  【{proj}】({len(items)} 套)")
            for item in items:
                p, c = item["prev"], item["curr"]
                p_desc = "在售(招标)" if _is_tender_on_sale(p) else p["status"]
                if _norm_num(p["price"]) is not None:
                    p_desc += f"({_fmt_hkd(p['price'])})"
                lines.append(
                    f"    - {c['building']} {c['floor']}楼 {c['room']}室 | "
                    f"{p_desc} -> {c['status']} | 总价 {_fmt_hkd(c['price'])} | 呎价 {_fmt_hkd(c['psf'])}/呎"
                )

    if diff["price_changed"]:
        lines.append("\n[3] 现有在售单位价格变动（加价 / 降价）:")
        for proj, items in sorted(_group_by_project(diff["price_changed"], lambda x: x["curr"]).items()):
            lines.append(f"  【{proj}】({len(items)} 套)")
            for item in items:
                p, c = item["prev"], item["curr"]
                p_num, c_num = _norm_num(p["price"]), _norm_num(c["price"])
                if p_num is not None and c_num is not None:
                    direction = "⬆️加价" if c_num > p_num else ("⬇️降价" if c_num < p_num else "🔄调价")
                else:
                    direction = "🔄调价"
                lines.append(
                    f"    - {c['building']} {c['floor']}楼 {c['room']}室 ({direction}) | "
                    f"总价 {_fmt_hkd(p['price'])} -> {_fmt_hkd(c['price'])} | "
                    f"呎价 {_fmt_hkd(p['psf'])} -> {_fmt_hkd(c['psf'])}/呎"
                )

    if diff["converted_to_tender_on_sale"]:
        lines.append("\n[4] 待售/暂停销售转为在售招标推售（参考提示）:")
        for proj, items in sorted(_group_by_project(diff["converted_to_tender_on_sale"], lambda x: x["curr"]).items()):
            lines.append(f"  【{proj}】({len(items)} 套)")
            for item in items:
                p, c = item["prev"], item["curr"]
                p_label = p["status"] if p else "新增"
                lines.append(
                    f"    - {c['building']} {c['floor']}楼 {c['room']}室 | {p_label} -> {c['status']}(招标单位)"
                )

    if diff["new_sold"]:
        lines.append("\n[5] 新增成交转已售概览:")
        by_proj = _group_by_project(diff["new_sold"])
        summary_parts = [f"{proj}({len(items)}套)" for proj, items in sorted(by_proj.items(), key=lambda kv: -len(kv[1]))]
        lines.append("  " + "、".join(summary_parts))

    if not any(diff.values()):
        lines.append("\nℹ️ 本次更新未检测到新增开价、状态转开价、价格调整或新增成交变动。")

    lines.append("=" * 68)
    return "\n".join(lines)


def cmd_diff(excel_path, snapshot_path, log_path):
    if not os.path.exists(snapshot_path):
        print(f"⚠️ 未找到更新前快照 {snapshot_path}，跳过价格变动对比。")
        return 0
    if not os.path.exists(excel_path):
        print(f"⚠️ 未找到最新汇总表 {excel_path}，跳过价格变动对比。")
        return 0

    with open(snapshot_path, "r", encoding="utf-8") as f:
        prev_payload = json.load(f)
    prev_units = prev_payload.get("units", {})
    curr_units = load_units_from_excel(excel_path)

    diff = compute_diff(prev_units, curr_units)
    report = format_diff_report(diff, len(prev_units), len(curr_units))
    print(report)

    if log_path:
        with open(log_path, "a", encoding="utf-8") as f:
            f.write(report + "\n\n")
        print(f"📝 变动审计报告已记录至: {log_path}")
    return 0


def main():
    parser = argparse.ArgumentParser(description="香港一手新盘销控价格与状态变动审计工具")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_snap = sub.add_parser("snapshot", help="保存更新前全量单位快照")
    p_snap.add_argument("--excel", default=DEFAULT_EXCEL)
    p_snap.add_argument("--snapshot", default=DEFAULT_SNAPSHOT)

    p_diff = sub.add_parser("diff", help="对比更新前后快照并输出变动报告")
    p_diff.add_argument("--excel", default=DEFAULT_EXCEL)
    p_diff.add_argument("--snapshot", default=DEFAULT_SNAPSHOT)
    p_diff.add_argument("--log", default=DEFAULT_LOG)

    args = parser.parse_args()
    if args.cmd == "snapshot":
        return cmd_snapshot(args.excel, args.snapshot)
    return cmd_diff(args.excel, args.snapshot, args.log)


if __name__ == "__main__":
    raise SystemExit(main())
