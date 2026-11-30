#!/bin/bash
# MiProxy 应用自更新：卸载 → 重装（fnOS 平台限制：本地 FPK 无法就地升级）
#
# 为什么需要独立脚本：
#   fnOS 应用中心「install/task」只要 appname 存在就返回 10236「应用已安装」，
#   本地 FPK 覆盖安装无效（用户实测 install.log: "Application [miproxy] is installed."）。
#   唯一可行路径是「卸载 → 全新安装」，数据目录 /vol*/@appdata/miproxy 在卸载后保留，
#   install_callback 会沿用既有订阅/端口/密钥配置（v2.8.6 已验证）。
#
# 为什么必须 nohup 独立进程：
#   uninstall_init 会执行 `main stop` 停掉管理服务 —— 执行卸载的 admin_server
#   会被自己的操作杀掉。本脚本由 admin_server 以 nohup + setsid 拉起，
#   脱离其进程树，独立跑完整个卸载→安装流程，全程把进度写到 appupdate.json。
#
# 用法：bash app_upgrade.sh <task_id> <tag> <fpk_path> <cli_path>
# 进度写入：${TRIM_PKGVAR}/appupdate.json（admin_server 新进程启动后接管收尾）

set +e

TASK_ID="$1"
TAG="$2"
FPK_PATH="$3"
CLI="${4:-appcenter-cli}"
APPNAME="miproxy"
VAR_DIR="${TRIM_PKGVAR:-/vol1/@appdata/miproxy}"
STATE_FILE="${VAR_DIR}/appupdate.json"
LOG_DIR="${VAR_DIR}/appupdate"
LOG_FILE="${LOG_DIR}/reinstall.log"
WORK_DIR="${LOG_DIR}"

mkdir -p "${LOG_DIR}" 2>/dev/null

log() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') $1" >> "${LOG_FILE}" 2>/dev/null
}

# 原子写状态文件（Python 保证 JSON 合法 + 中文不转义）
write_state() {
    local state="$1" phase="$2" percent="$3" message="$4" error="$5"
    python3 - "$STATE_FILE" "$state" "$phase" "$percent" "$message" "$error" "$TASK_ID" "$TAG" <<'PY'
import json, os, sys, time
path, state, phase, percent, message, error, task_id, tag = sys.argv[1:9]
data = {}
try:
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)
except (OSError, ValueError):
    pass
data.update({
    "state": state, "phase": phase, "percent": int(percent),
    "message": message, "error": error,
    "finished_at": int(time.time()) if state in ("done", "error") else 0,
    "result": {"task_id": task_id, "tag": tag.lstrip("v"), "cli": "app_upgrade.sh"},
})
log = data.get("log") or []
log.append(time.strftime("%H:%M:%S") + " " + message)
data["log"] = log[-40:]
tmp = path + ".tmp"
try:
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(data, fh, ensure_ascii=False, indent=2)
    os.replace(tmp, path)
except OSError:
    pass
PY
}

# 从 TRIM_PKGVAR 推导卷 ID：/vol1/@appdata/miproxy → 1
VOLUME_ID=""
if [[ "${VAR_DIR}" =~ /vol([0-9]+)/ ]]; then
    VOLUME_ID="${BASH_REMATCH[1]}"
fi
log "开始自动重装：task=${TASK_ID} tag=${TAG} fpk=${FPK_PATH} cli=${CLI} volume_id=${VOLUME_ID:-默认}"

# 前置校验：fpk 必须存在且非空
if [ ! -s "${FPK_PATH}" ]; then
    log "错误：安装包不存在或为空 ${FPK_PATH}"
    write_state error "失败" 0 "安装包丢失，无法重装" "安装包不存在：${FPK_PATH}"
    exit 1
fi

# ---------- 步骤 1：卸载 ----------
write_state running "卸载" 82 "正在卸载旧版应用（数据目录会保留）" ""
log "执行卸载：${CLI} app uninstall ${APPNAME} --yes"
"${CLI}" app uninstall "${APPNAME}" --yes >> "${LOG_FILE}" 2>&1
uninstall_rc=$?
log "卸载返回码：${uninstall_rc}"
if [ ${uninstall_rc} -ne 0 ]; then
    # 老式 CLI 可能没有 app 子命令，退回顶层写法
    log "带 app 子命令卸载失败，尝试顶层写法：${CLI} uninstall ${APPNAME} --yes"
    "${CLI}" uninstall "${APPNAME}" --yes >> "${LOG_FILE}" 2>&1
    uninstall_rc=$?
    log "顶层卸载返回码：${uninstall_rc}"
fi
if [ ${uninstall_rc} -ne 0 ]; then
    msg="卸载失败（返回码 ${uninstall_rc}），旧版本未受影响。详见 ${LOG_FILE}"
    log "${msg}"
    write_state error "失败" 0 "${msg}" "${msg}"
    exit 1
fi

# ---------- 步骤 2：安装新 FPK ----------
write_state running "安装" 90 "正在安装新版（数据目录保留，配置将自动还原）" ""
install_ok=0
for attempt in 1 2 3; do
    if [ -n "${VOLUME_ID}" ]; then
        cmd_args=(app install-fpk --remote-path "${FPK_PATH}" --volume-id "${VOLUME_ID}" --yes)
    else
        cmd_args=(app install-fpk --remote-path "${FPK_PATH}" --yes)
    fi
    log "第 ${attempt} 次安装：${CLI} ${cmd_args[*]}"
    "${CLI}" "${cmd_args[@]}" >> "${LOG_FILE}" 2>&1
    rc=$?
    log "安装返回码：${rc}"
    if [ ${rc} -eq 0 ]; then
        install_ok=1
        break
    fi
    # 老式 CLI 退回顶层写法
    if [ -n "${VOLUME_ID}" ]; then
        cmd_args=(install-fpk --remote-path "${FPK_PATH}" --volume-id "${VOLUME_ID}" --yes)
    else
        cmd_args=(install-fpk --remote-path "${FPK_PATH}" --yes)
    fi
    log "第 ${attempt} 次安装（顶层写法）：${CLI} ${cmd_args[*]}"
    "${CLI}" "${cmd_args[@]}" >> "${LOG_FILE}" 2>&1
    rc=$?
    log "顶层安装返回码：${rc}"
    if [ ${rc} -eq 0 ]; then
        install_ok=1
        break
    fi
    sleep 3
done

if [ ${install_ok} -ne 1 ]; then
    msg="安装失败：应用已卸载但新版未装上，请到 fnOS 应用中心手动安装 ${FPK_PATH}（数据目录已保留）。详见 ${LOG_FILE}"
    log "${msg}"
    write_state error "失败" 0 "${msg}" "${msg}"
    exit 1
fi

# ---------- 步骤 3：等新进程接管 ----------
# 安装会触发 fnOS 启动应用（新 admin_server），它启动时会用 manifest 版本核对并收尾。
# 这里不直接标 done —— 由新进程的 _adopt_appupdate_on_boot 校验版本后写最终状态。
log "安装命令返回成功，等待新管理服务接管并校验版本"
write_state running "重启" 98 "新版已安装，正在等待服务重启与版本确认" ""

# 兜底：若 120 秒内新进程没接管（没写 done/error），这里标失败避免永远 running
sleep 120
python3 - "$STATE_FILE" "$TASK_ID" "$TAG" "${LOG_FILE}" <<'PY'
import json, os, sys, time
path, task_id, tag, log_path = sys.argv[1:5]
try:
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)
except (OSError, ValueError):
    data = {}
if data.get("state") == "running" and str(data.get("result", {}).get("task_id")) == task_id:
    data["state"] = "error"
    data["phase"] = "失败"
    data["percent"] = 0
    data["message"] = "安装命令成功但服务未按时恢复，请检查应用状态"
    data["error"] = "120 秒内新管理服务未接管。应用可能已装新版但启动失败，详见 %s" % log_path
    data["finished_at"] = int(time.time())
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(data, fh, ensure_ascii=False, indent=2)
    os.replace(tmp, path)
PY
log "兜底检查完成"
