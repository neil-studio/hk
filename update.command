#!/bin/bash
# ==========================================
# 香港一手新盘销控中心 - 一键同步与风控熔断工具 (macOS .command 脚本)
# 升级特性：全链路报错即停 + 失败项目一键局部重试 + 数量骤减熔断 + 地图联动同步
# ==========================================

cd "$(dirname "$0")"

clear
echo "=================================================="
echo "   香港一手新盘销控中心 - 一键安全同步工具 (风控版)"
echo "=================================================="
echo ""

# 记录更新前的项目总数，供推送前熔断对比
PREV_COUNT=$(python3 -c "
import json, os
if os.path.exists('data.json'):
    try:
        with open('data.json', 'r', encoding='utf-8') as f:
            print(len(json.load(f).get('projects', [])))
    except:
        print(0)
else:
    print(0)
")
echo "📌 当前线上基准项目数: ${PREV_COUNT} 个"
echo ""

# 辅助函数：报错暂停确认
confirm_on_error() {
    local step_name="$1"
    echo ""
    echo "❌ 错误: [${step_name}] 执行出现异常！"
    read -p "⚠️ 是否仍要忽略此报错并强行继续下一步？(输入 y 继续 / 直接回车立即中止): " choice
    if [[ "$choice" != "y" && "$choice" != "Y" ]]; then
        echo "🛑 已按安全策略中止流程，未改动线上数据。"
        read -p "按回车键退出..."
        exit 1
    fi
}

# ==========================================
# [0/6] 自动创建更新前备份 Tag 并保存单位快照
# ==========================================
TAG_BASE="backup-before-update-$(date +'%Y%m%d')"
TAG_NAME="${TAG_BASE}"
TAG_SEQ=2
while git rev-parse -q --verify "refs/tags/${TAG_NAME}" >/dev/null 2>&1 || \
      git ls-remote --exit-code --tags origin "refs/tags/${TAG_NAME}" >/dev/null 2>&1; do
    TAG_NAME="${TAG_BASE}-${TAG_SEQ}"
    TAG_SEQ=$((TAG_SEQ + 1))
done

echo "[0/6] 正在自动创建并推送更新前备份 Tag: ${TAG_NAME}..."
git tag -a "${TAG_NAME}" -m "自动备份(更新前): $(date +'%Y-%m-%d %H:%M:%S')" && git push origin "${TAG_NAME}"
if [ $? -ne 0 ]; then
    confirm_on_error "0/6 自动创建/推送备份 Tag (${TAG_NAME})"
else
    echo "✅ 备份 Tag 已安全推送至远端: ${TAG_NAME}"
fi

echo "📸 正在保存更新前全量单位状态快照..."
python3 audit_price_changes.py snapshot
if [ $? -ne 0 ]; then
    confirm_on_error "0/6 更新前单位快照保存"
fi
echo ""

# ==========================================
# [1/6] 更新楼盘基础信息数据库
# ==========================================
echo "[1/6] 正在更新楼盘基础信息数据库 (开发商/校网/GPS/关键日期等)..."
python3 scrape_hkp_project_details.py
if [ $? -ne 0 ]; then
    confirm_on_error "1/6 楼盘基础信息抓取"
fi

# ==========================================
# [2/6] 全量抓取新盘销控数据 (HKP 主数据源)
# ==========================================
echo ""
echo "[2/6] 正在执行全量抓取新盘销控数据（HKP 主数据源）..."
python3 scrape_hkp_sales_control.py
if [ $? -ne 0 ]; then
    echo ""
    echo "❌ 错误: HKP 主抓取脚本运行崩溃，已安全中止。"
    read -p "按回车键退出..."
    exit 1
fi

# 第二道安全门：检查 failed_projects.json 是否有部分项目因 IP 抖动/超时抓取失败
while true; do
    FAILED_INFO=$(python3 -c "
import json, os
f = 'failed_projects.json'
if os.path.exists(f):
    try:
        with open(f, 'r', encoding='utf-8') as fp:
            items = json.load(fp)
        if items:
            names = [str(x.get('name', x)) if isinstance(x, dict) else str(x) for x in items]
            print(f'{len(items)}|' + ', '.join(names))
        else:
            print('0|')
    except Exception as e:
        print(f'-1|{e}')
else:
    print('0|')
")
    FAILED_COUNT="${FAILED_INFO%%|*}"
    FAILED_NAMES="${FAILED_INFO#*|}"

    if [ "$FAILED_COUNT" -gt 0 ] 2>/dev/null; then
        echo ""
        echo "=================================================="
        echo "⚠️  安全门拦截: HKP 有 ${FAILED_COUNT} 个项目抓取失败！"
        echo "📋 失败清单: ${FAILED_NAMES}"
        echo "=================================================="
        echo "请选择操作:"
        echo "  [r] 一键仅重试以上 ${FAILED_COUNT} 个失败项目 (推荐)"
        echo "  [y] 人工确认忽略以上失败项，继续往下执行"
        echo "  [n] 立即中止退出 (默认)"
        read -p "请输入选项 [r/y/N]: " retry_choice
        if [[ "$retry_choice" == "r" || "$retry_choice" == "R" ]]; then
            echo ""
            echo "🔄 正在启动局部重试模式 (--retry)..."
            python3 scrape_hkp_sales_control.py --retry
            if [ $? -ne 0 ]; then
                confirm_on_error "HKP 失败项目局部重试"
            fi
            continue
        elif [[ "$retry_choice" == "y" || "$retry_choice" == "Y" ]]; then
            echo "👍 已人工确认放行，继续下一步..."
            break
        else
            echo "🛑 已安全中止流程，保护线上数据不被污染。"
            read -p "按回车键退出..."
            exit 1
        fi
    elif [ "$FAILED_COUNT" == "-1" ]; then
        confirm_on_error "读取 failed_projects.json 失败 (${FAILED_NAMES})"
        break
    else
        echo "✅ HKP 抓取 100% 全量成功，无任何失败项目！"
        break
    fi
done

# ==========================================
# [3/6] 补充抓取美联独有新盘
# ==========================================
echo ""
echo "[3/6] 正在补充抓取美联独有新盘（美联数据源）..."
python3 scrape_midland_supplement.py
if [ $? -ne 0 ]; then
    confirm_on_error "3/6 美联补充抓取"
fi

# ==========================================
# [4/6] 生成正式版网页数据库 (data.json / files)
# ==========================================
echo ""
echo "[4/6] 正在生成正式版网页数据库 (build_web.py)..."
python3 build_web.py
if [ $? -ne 0 ]; then
    echo ""
    echo "❌ 错误: 正式版网页打包失败，已安全中止推送。"
    read -p "按回车键退出..."
    exit 1
fi

# ==========================================
# [5/6] 提取地图导出方案最近成交与在售汇总
# ==========================================
echo ""
echo "[5/6] 正在同步地图导出方案成交与销控汇总 (map/build_export_data.py)..."
python3 map/build_export_data.py
if [ $? -ne 0 ]; then
    echo ""
    echo "❌ 错误: 地图导出数据提取失败，已安全中止推送。"
    read -p "按回车键退出..."
    exit 1
fi

# ==========================================
# [审计] 自动生成在售价格与状态变动报告 (规范第七条)
# ==========================================
echo ""
echo "[审计] 正在对比新旧销控数据，生成价格与状态变动明细..."
python3 audit_price_changes.py diff
if [ $? -ne 0 ]; then
    confirm_on_error "价格与状态变动审计"
fi

# ==========================================
# [6/6] 数量骤减熔断检查 & 全量推送 GitHub
# ==========================================
NEW_COUNT=$(python3 -c "
import json, os
if os.path.exists('data.json'):
    try:
        with open('data.json', 'r', encoding='utf-8') as f:
            print(len(json.load(f).get('projects', [])))
    except:
        print(0)
else:
    print(0)
")
echo ""
echo "📊 打包后最新项目总数: ${NEW_COUNT} 个 (更新前基准: ${PREV_COUNT} 个)"

if [ "$PREV_COUNT" -gt 0 ] 2>/dev/null; then
    DROP=$((PREV_COUNT - NEW_COUNT))
    if [ "$DROP" -gt 3 ]; then
        echo ""
        echo "🚨 熔断警报: 本次项目数量较上次骤减了 ${DROP} 个！"
        echo "   可能存在大面积误判售罄或网络异常，已强制拦截推送！"
        read -p "⚠️ 确认这是真实变化并强行推送上线吗？(输入 y 确认 / 回车中止): " drop_choice
        if [[ "$drop_choice" != "y" && "$drop_choice" != "Y" ]]; then
            echo "🛑 已熔断中止推送，线上数据完好无损！"
            read -p "按回车键退出..."
            exit 1
        fi
    fi
fi

CURRENT_BRANCH=$(git branch --show-current)
echo ""
echo "[6/6] 正在全量暂存并推送至 GitHub 分支 (${CURRENT_BRANCH})..."
PUSHED=0
if [ -n "$(git status --porcelain)" ]; then
    git add .
    git commit -m "自动同步新盘与地图数据(全量): $(date +'%Y-%m-%d %H:%M:%S')"
    git push origin "${CURRENT_BRANCH}"
    if [ $? -eq 0 ]; then
        echo "👍 数据已全量同步至 GitHub (${CURRENT_BRANCH})。"
        PUSHED=1
    else
        echo "❌ 错误: git push 推送失败，请检查网络或 Git 权限。"
        read -p "按回车键退出..."
        exit 1
    fi
else
    echo "ℹ️ 提示: 本地数据无任何变动，无需上传。"
fi

# ==========================================
# [校验] 推送后线上 GitHub Pages 实时 HTTP 校验
# ==========================================
echo ""
if [ "$PUSHED" -eq 1 ]; then
    echo "[校验] 正在等待 GitHub Pages 部署并校验线上数据版本..."
    python3 - <<'PYEOF'
import json, subprocess, sys, time

BASE = "https://neil-studio.github.io/hk"
with open("data.json", "r", encoding="utf-8") as f:
    local_data = json.load(f)
target_hash = local_data.get("version_hash") or local_data.get("global_stats", {}).get("version_hash", "")
if not target_hash:
    print("⚠️ 未能从本地 data.json 读取 version_hash，跳过版本号比对。")
    sys.exit(0)

def fetch(path):
    url = f"{BASE}/{path}?v={int(time.time()*1000)}"
    proc = subprocess.run(
        ["curl", "-sS", "-L", "-w", "\n%{http_code}", "-H", "Cache-Control: no-cache", "--max-time", "25", url],
        capture_output=True, check=False
    )
    if proc.returncode != 0:
        raise RuntimeError(proc.stderr.decode("utf-8", "ignore").strip())
    raw = proc.stdout
    idx = raw.rfind(b"\n")
    return int(raw[idx+1:].decode()), raw[:idx]

ok = False
for attempt in range(1, 19):
    try:
        st, body = fetch("data.json")
        if st == 200:
            d = json.loads(body.decode("utf-8"))
            vh = d.get("version_hash") or d.get("global_stats", {}).get("version_hash")
            print(f"  第 {attempt}/18 次检查: HTTP {st} | 线上 version_hash={vh} (目标: {target_hash})")
            if vh == target_hash:
                ok = True
                break
        else:
            print(f"  第 {attempt}/18 次检查: HTTP {st}")
    except Exception as e:
        print(f"  第 {attempt}/18 次检查异常: {e}")
    time.sleep(10)

if not ok:
    print("❌ 警告: 等待 3 分钟后线上 data.json 仍未更新到目标版本，请稍后手动检查 GitHub Pages 部署状态！")
    sys.exit(1)

checks = ["index.html", "sales.html", "analytics.html", "featured.html", "map/index.html", "analytics_data.json", "map/hk_project_coords.json"]
all_ok = True
for path in checks:
    try:
        st, body = fetch(path)
        if st != 200:
            print(f"  ❌ [{st}] {path}")
            all_ok = False
            continue
        extra = ""
        if path == "analytics_data.json":
            avh = json.loads(body.decode("utf-8")).get("version_hash")
            if avh != target_hash:
                print(f"  ❌ [{st}] {path} version_hash 不一致: {avh} != {target_hash}")
                all_ok = False
                continue
            extra = f" | version_hash={avh}"
        elif path == "map/hk_project_coords.json":
            m = json.loads(body.decode("utf-8"))
            cnt = len(m) if isinstance(m, list) else len(m.get("projects", []))
            extra = f" | projects={cnt}"
        print(f"  ✅ [{st}] {path}{extra}")
    except Exception as e:
        print(f"  ❌ {path} 校验异常: {e}")
        all_ok = False

sys.exit(0 if all_ok else 1)
PYEOF
    VERIFY_RC=$?
else
    VERIFY_RC=0
    echo "[校验] 本次无新增推送，跳过线上部署轮询。"
fi

# 最终完成
echo ""
if [ "$VERIFY_RC" -eq 0 ]; then
    echo "=================================================="
    echo "🎉 恭喜！全站与地图一键安全同步与线上校验已全部通过！"
    echo "正式版发布地址: https://neil-studio.github.io/hk/"
    echo "全景地图子系统: https://neil-studio.github.io/hk/map/"
    echo "=================================================="
else
    echo "=================================================="
    echo "⚠️ 注意：代码已推送，但线上校验未全部通过，请检查上方红叉项！"
    echo "正式版发布地址: https://neil-studio.github.io/hk/"
    echo "全景地图子系统: https://neil-studio.github.io/hk/map/"
    echo "=================================================="
fi
echo ""
read -p "按回车键关闭此窗口..."
