#!/usr/bin/env bash
# tb-install.sh — TinyBuddy 构建 → 签名 → 安装 → 启动
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="TinyBuddy"
SCHEME="$APP_NAME"
BUNDLE_ID="com.ryukeili.TinyBuddy"
WIDGET_BUNDLE_ID="com.ryukeili.TinyBuddy.TinyBuddyWidgetExtension"
APP_GROUP="group.com.ryukeili.TinyBuddy"
APP_GROUP_PREFERENCES_PLIST="${APP_GROUP_PREFERENCES_PLIST:-$HOME/Library/Group Containers/$APP_GROUP/Library/Preferences/$APP_GROUP.plist}"
DEVELOPMENT_TEAM="JYL9G28DP3"
XCODEPROJ="$ROOT/TinyBuddy.xcodeproj"
DERIVED_DATA="${DERIVED_DATA:-$ROOT/.build/xcode}"
BUILD_APP="$DERIVED_DATA/Build/Products/Debug/$APP_NAME.app"
INSTALL_APP="${INSTALL_APP:-/Applications/$APP_NAME.app}"
LOG_DIR="$ROOT/.build/logs"
SW_VERS_BIN="${SW_VERS_BIN:-/usr/bin/sw_vers}"
XCODEBUILD_BIN="${XCODEBUILD_BIN:-/usr/bin/xcodebuild}"
PLUGINKIT_BIN="${PLUGINKIT_BIN:-/usr/bin/pluginkit}"
SECURITY_BIN="${SECURITY_BIN:-/usr/bin/security}"
PLIST_BUDDY_BIN="${PLIST_BUDDY_BIN:-/usr/libexec/PlistBuddy}"
LAUNCHCTL_BIN="${LAUNCHCTL_BIN:-/bin/launchctl}"
VMMAP_BIN="${VMMAP_BIN:-/usr/bin/vmmap}"
CODESIGN_BIN="${CODESIGN_BIN:-/usr/bin/codesign}"
PLUTIL_BIN="${PLUTIL_BIN:-/usr/bin/plutil}"
RESIDENCY_ASSERT_TIMEOUT="${RESIDENCY_ASSERT_TIMEOUT:-30}"
PROFILE_TEMP_DIR=""
USE_PROFILED_SIGNING=0
WIDGET_REGISTRATION_PRESERVED=0
INSTALL_APP_CREATED=0
INSTALL_COMMITTED=0

info()  { printf '\033[36m[tb]\033[0m %s\n' "$*"; }
ok()    { printf '\033[32m[tb]\033[0m %s\n' "$*"; }
fail()  { printf '\033[31m[tb] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }
cleanup() {
  local exit_status=$?
  local rollback_candidate=""
  local rollback_failed=0
  trap - EXIT

  if [ "$INSTALL_COMMITTED" -eq 1 ]; then
    if [ -n "${BACKUP_DIR:-}" ] && [ -e "$BACKUP_DIR" ]; then
      rm -rf "$BACKUP_DIR" 2>/dev/null \
        || printf '[tb] WARNING: 安装已提交，旧版本备份仍保留在 %s\n' "$BACKUP_DIR" >&2
    fi
  elif [ -n "${BACKUP_DIR:-}" ] && [ -d "$BACKUP_DIR/$APP_NAME.app" ]; then
    rollback_candidate="$BACKUP_DIR/failed-$APP_NAME.app"
    if [ -e "$INSTALL_APP" ] || [ -L "$INSTALL_APP" ]; then
      if ! mv "$INSTALL_APP" "$rollback_candidate"; then
        rollback_failed=1
        printf '[tb] ERROR: 无法移走未提交的安装；旧版本仍保留在 %s\n' \
          "$BACKUP_DIR/$APP_NAME.app" >&2
      fi
    fi

    if [ "$rollback_failed" -eq 0 ]; then
      if mv "$BACKUP_DIR/$APP_NAME.app" "$INSTALL_APP"; then
        rm -rf "$BACKUP_DIR" 2>/dev/null \
          || printf '[tb] WARNING: 已恢复旧版本，回滚目录仍保留在 %s\n' "$BACKUP_DIR" >&2
      else
        printf '[tb] ERROR: 无法恢复旧版本；备份仍保留在 %s\n' \
          "$BACKUP_DIR/$APP_NAME.app" >&2
      fi
    fi
  else
    if [ "$INSTALL_APP_CREATED" -eq 1 ] && { [ -e "$INSTALL_APP" ] || [ -L "$INSTALL_APP" ]; }; then
      rm -rf "$INSTALL_APP" 2>/dev/null \
        || printf '[tb] WARNING: 未提交的新安装仍保留在 %s\n' "$INSTALL_APP" >&2
    fi
    [ -n "${BACKUP_DIR:-}" ] && rm -rf "$BACKUP_DIR" 2>/dev/null || true
  fi

  [ -n "$PROFILE_TEMP_DIR" ] && rm -rf "$PROFILE_TEMP_DIR" 2>/dev/null || true
  exit "$exit_status"
}
trap cleanup EXIT

MACOS_VERSION="$("$SW_VERS_BIN" -productVersion)"
MACOS_MAJOR="${MACOS_VERSION%%.*}"
case "$MACOS_MAJOR" in
  ''|*[!0-9]*) fail "无法识别 macOS 版本: $MACOS_VERSION" ;;
esac

if [ "$MACOS_MAJOR" -ge 15 ]; then
  USE_PROFILED_SIGNING=1
  XCODEBUILD_SIGNING_ARGS=(-allowProvisioningUpdates)
else
  XCODEBUILD_SIGNING_ARGS=(CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO)
  # ── 查找签名身份 ────────────────────────────────────────────
  SIGN_IDENTITY="${SIGN_IDENTITY:-}"
  if [ -z "$SIGN_IDENTITY" ]; then
    SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
      | awk '/Apple Development/{print $2; exit}' || true)"
  fi
  [ -n "$SIGN_IDENTITY" ] || fail "未找到 Apple Development 签名身份"
fi

# 自动查找 entitlements
ENTITLEMENTS_APP=""
ENTITLEMENTS_WIDGET=""
while IFS= read -r f; do
  case "$(basename "$f")" in
    *Widget*|*widget*) ENTITLEMENTS_WIDGET="$f" ;;
    *) ENTITLEMENTS_APP="$f" ;;
  esac
done < <(find "$ROOT" -name "*.entitlements" -not -path "*/.git/*" 2>/dev/null)

# ── 0. 工程与源文件同步 ───────────────────────────────────
# project.yml 的 sources 以路径引用，新增源文件后 Xcode 目标的文件
# 列表不会自动更新，需重新生成 TinyBuddy.xcodeproj 才有新文件（否则
# 编译报 "cannot find 'X' in scope"）。仅在工程过期（project.yml 或任一
# 源文件比 pbxproj 新）且本机装有 xcodegen 时重新生成，避免无关 churn。
XCODEGEN_BIN="$(command -v xcodegen 2>/dev/null || true)"
PBXPROJ="$XCODEPROJ/project.pbxproj"
STALE_INPUT="$(find "$ROOT/project.yml" "$ROOT/Sources" "$ROOT/Widget" "$ROOT/Tests" \
  -type f \( -name "*.swift" -o -name "*.yml" \) -newer "$PBXPROJ" -print 2>/dev/null | head -1)"
if [ -n "$XCODEGEN_BIN" ] && [ -n "$STALE_INPUT" ]; then
  info "工程过期（$STALE_INPUT 更新于 ${PBXPROJ}），重新生成 Xcode 工程 ..."
  ( cd "$ROOT" && "$XCODEGEN_BIN" generate ) || fail "xcodegen generate 失败：请安装 xcodegen 或手动运行它"
fi

# PlugInKit 报告物理路径；Build/Products 所在目录可能带着 /var 与
# /private/var 一类的别名，因此比较的两侧都用同一规则规范化：把最深的存在
# 祖先用 pwd -P 解析出来，再原样拼回剩余部分（整条路径都存在时即全部解析）。
#
# 解析祖先必须用 `cd -P --`：bash 的 `cd` 默认是逻辑路径语义，会先纯文本折叠
# `..` 再跟随符号链接，于是 `/var/../Users/...`（/var 是指向 /private/var 的
# 符号链接）会被错误地折叠成 `/Users/...`，使一条物理上并不存在的陈旧注册
# 记录冒充本次构建产物而被排除。`-P` 强制物理语义（跟随符号链接后再应用
# `..`），`--` 防止以短横线开头的路径被当成 cd 选项。
#
# 安全方向：宁可漏排除，不可误排除。只有能证明两侧物理等价时才允许排除该
# 记录；解析失败、无法访问、不存在且剩余分量里仍含 `..`/`.`、断链等情况一律
# 回退为原样字符串，从而不等于构建产物 → 不排除 → 判定继续 fail closed。
canonical_filesystem_path() {
  local path="${1:-}"
  local parent
  local leaf
  local suffix=""
  local resolved

  [ -n "$path" ] || return 0
  while [ ! -e "$path" ] && [ ! -L "$path" ]; do
    parent="$(dirname "$path")"
    if [ "$parent" = "$path" ]; then
      break
    fi
    leaf="$(basename "$path")"
    suffix="/$leaf$suffix"
    path="$parent"
  done
  if [ -d "$path" ]; then
    # 尽力而为：无法解析时保留原路径，比较仍然要求规范化后的全路径相等。
    # -P 保证物理解析；解析失败时 resolved 为空，path 原样保留。
    resolved="$(cd -P -- "$path" 2>/dev/null && pwd -P)" || resolved=""
  elif [ -e "$path" ] || [ -L "$path" ]; then
    # cd 不能进入文件，但其父目录仍带有 /var -> /private/var 一类别名。
    parent="$(cd -P -- "$(dirname "$path")" 2>/dev/null && pwd -P)" || parent=""
    if [ -n "$parent" ]; then
      resolved="$parent/$(basename "$path")"
    fi
  fi
  if [ -n "$resolved" ]; then
    path="$resolved"
  fi
  if [ "$path" = "/" ]; then
    printf '%s\n' "/${suffix#/}"
  else
    printf '%s\n' "${path%/}$suffix"
  fi
}

# 运行中进程实际执行的可执行文件：来自内核 proc_pidpath 的回答（vmmap 打印为
# `Path:`），而不是源自 argv[0]、可被伪造的 `ps -o comm`。必须恰好一条 Path，
# 缺失或多条含混一律拒绝；只接受存在的绝对路径。
process_executable_path() {
  local pid="$1"
  local executable=""

  case "$pid" in
    ''|*[!0-9]*) return 1 ;;
  esac
  executable="$("$VMMAP_BIN" -w "$pid" 2>/dev/null \
    | awk -F': *' '/^Path:/ { count += 1; value = $2 }
        END { if (count == 1) print value; else exit 1 }')" || return 1
  case "$executable" in
    /*) ;;
    *) return 1 ;;
  esac
  [ -e "$executable" ] || return 1
  printf '%s\n' "$executable"
}

# 安装唯一性判定使用的注册表视图：Xcode 构建时的 RegisterWithLaunchServices
# 会把本次构建产物（DerivedData 里的 appex）自己也注册进来，那条记录只是构建
# 副产物，不代表安装状态，必须从判定中排除；其余记录（含重复项与原始顺序）
# 原样保留。排除只认物理规范化后的全路径相等，绝不用 basename、后缀或
# DerivedData 子串匹配。提示写 stderr：本函数的 stdout 在所有调用点都被
# $(...) 捕获，写 stdout 会被吞掉并被当成注册路径计数。
registered_widget_paths() {
  local build_appex=""
  local registered_path
  local canonical_registered_path

  if [ -n "${BUILD_APP:-}" ]; then
    build_appex="$(canonical_filesystem_path "$BUILD_APP/Contents/PlugIns/TinyBuddyWidgetExtension.appex")" || return $?
  fi

  "$PLUGINKIT_BIN" -m -A -D -v -i "$WIDGET_BUNDLE_ID" \
    | awk -F '\t' 'NF >= 2 { path = $NF; sub(/^[[:space:]]+/, "", path); sub(/[[:space:]]+$/, "", path); if (path ~ /\.appex$/) print path }' \
    | while IFS= read -r registered_path; do
        if [ -z "$registered_path" ]; then
          continue
        fi
        if [ -n "$build_appex" ]; then
          canonical_registered_path="$(canonical_filesystem_path "$registered_path")" \
            || return $?
          if [ "$canonical_registered_path" = "$build_appex" ]; then
            printf '[tb] 忽略本次构建产物的 WidgetKit 注册记录（Xcode 构建副产物，不是安装状态）: %s\n' \
              "$registered_path" >&2
            continue
          fi
        fi
        printf '%s\n' "$registered_path"
      done
}

verify_widget_registration_preflight() {
  local expected_path="$INSTALL_APP/Contents/PlugIns/TinyBuddyWidgetExtension.appex"
  local paths
  local count

  paths="$(registered_widget_paths)" || return $?
  count="$(printf '%s\n' "$paths" | awk 'NF { count += 1 } END { print count + 0 }')"
  if [ -d "$INSTALL_APP" ] \
    && [ "$count" -eq 1 ] \
    && [ "$paths" = "$expected_path" ]
  then
    WIDGET_REGISTRATION_PRESERVED=1
    return 0
  fi
  if { [ ! -e "$INSTALL_APP" ] && [ ! -L "$INSTALL_APP" ]; } && [ "$count" -eq 0 ]; then
    return 0
  fi

  fail "现有 WidgetKit 注册状态不唯一或路径不匹配；请先修复 PlugInKit 注册后再安装"
}

verify_provisioned_app_group() {
  local bundle="$1"
  local bundle_id="$2"
  local profile="$bundle/Contents/embedded.provisionprofile"
  local decoded="$PROFILE_TEMP_DIR/profile.plist"
  local app_identifier
  local groups

  [ -f "$profile" ] || fail "缺少 provisioning profile: $(basename "$bundle")"
  "$SECURITY_BIN" cms -D -i "$profile" >"$decoded" \
    || fail "无法解码 provisioning profile: $(basename "$bundle")"
  app_identifier="$("$PLIST_BUDDY_BIN" -c 'Print :Entitlements:com.apple.application-identifier' "$decoded" 2>/dev/null || true)"
  groups="$("$PLIST_BUDDY_BIN" -c 'Print :Entitlements:com.apple.security.application-groups' "$decoded" 2>/dev/null || true)"
  [ "$app_identifier" = "$DEVELOPMENT_TEAM.$bundle_id" ] \
    || fail "provisioning profile 的应用标识不匹配: $(basename "$bundle")"
  printf '%s\n' "$groups" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g' | grep -Fqx "$APP_GROUP" \
    || fail "provisioning profile 未授权预期 App Group: $(basename "$bundle")"
}

verify_built_widget_extension() {
  local widget=""
  local candidate
  local bundle_count=0
  local bundle_id
  local extension_point

  for candidate in "$BUILD_APP"/Contents/PlugIns/*.appex; do
    [ -d "$candidate" ] || continue
    bundle_count=$((bundle_count + 1))
    widget="$candidate"
  done
  [ "$bundle_count" -eq 1 ] || fail "构建产物必须包含且只包含一个 Widget 扩展"

  [ -f "$widget/Contents/Info.plist" ] || fail "Widget 扩展缺少 Info.plist"
  bundle_id="$("$PLIST_BUDDY_BIN" -c 'Print :CFBundleIdentifier' "$widget/Contents/Info.plist" 2>/dev/null)" \
    || fail "无法读取 Widget 扩展 bundle identifier"
  [ "$bundle_id" = "$WIDGET_BUNDLE_ID" ] || fail "构建产物中的 Widget bundle identifier 不匹配"
  extension_point="$("$PLIST_BUDDY_BIN" -c 'Print :NSExtension:NSExtensionPointIdentifier' "$widget/Contents/Info.plist" 2>/dev/null)" \
    || fail "无法读取 Widget 扩展类型"
  [ "$extension_point" = "com.apple.widgetkit-extension" ] \
    || fail "构建产物不是预期的 WidgetKit 扩展"
}

# 失败的重复注册必须在构建、安装或替换之前明确暴露。判定针对的是已有安装
# 记录：本次构建产物被 Xcode 自动注册的那条副产物记录不算安装状态，已由
# registered_widget_paths 排除。
verify_widget_registration_preflight

# ── 1. 构建 ───────────────────────────────────────────────────
info "构建 $APP_NAME ..."
mkdir -p "$LOG_DIR"
LOG="$LOG_DIR/build-$(date +%Y%m%d-%H%M%S).log"

"$XCODEBUILD_BIN" -project "$XCODEPROJ" -scheme "$SCHEME" \
  -configuration Debug -derivedDataPath "$DERIVED_DATA" \
  -destination "platform=macOS" \
  "${XCODEBUILD_SIGNING_ARGS[@]}" \
  build 2>&1 | tee "$LOG" | tail -3

[ -d "$BUILD_APP" ] || fail "构建产物未找到: $BUILD_APP"
verify_built_widget_extension
ok "构建完成: $BUILD_APP"

# ── 2. 签名 ───────────────────────────────────────────────────
info "验证签名 ..."

if [ "$USE_PROFILED_SIGNING" -eq 1 ]; then
  PROFILE_TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/${APP_NAME}-profiles.XXXXXX")"
  verify_provisioned_app_group "$BUILD_APP" "$BUNDLE_ID"
  for widget in "$BUILD_APP"/Contents/PlugIns/*.appex; do
    [ -d "$widget" ] || continue
    verify_provisioned_app_group "$widget" "$WIDGET_BUNDLE_ID"
  done
else
  # 移除测试 bundle
  rm -rf "$BUILD_APP/Contents/PlugIns/${APP_NAME}Tests.xctest" 2>/dev/null || true

  # 签名 Widget Extension
  for widget in "$BUILD_APP"/Contents/PlugIns/*.appex; do
    [ -d "$widget" ] || continue
    wname="$(basename "$widget")"
    if [ -f "$ENTITLEMENTS_WIDGET" ]; then
      codesign --force --sign "$SIGN_IDENTITY" --timestamp=none \
        --entitlements "$ENTITLEMENTS_WIDGET" "$widget"
    else
      codesign --force --sign "$SIGN_IDENTITY" --timestamp=none \
        --generate-entitlement-der "$widget"
    fi
    ok "签名 widget: $wname"
  done

  # 签名主应用
  if [ -f "$ENTITLEMENTS_APP" ]; then
    codesign --force --sign "$SIGN_IDENTITY" --timestamp=none \
      --entitlements "$ENTITLEMENTS_APP" "$BUILD_APP"
  else
    codesign --force --sign "$SIGN_IDENTITY" --timestamp=none \
      --generate-entitlement-der "$BUILD_APP"
  fi
fi
codesign --verify --deep --strict --verbose=2 "$BUILD_APP" 2>&1 | tail -1
ok "签名验证通过"

# ── 3. 安装 ───────────────────────────────────────────────────
info "安装到 $INSTALL_APP ..."

# 关闭正在运行的旧实例
OLD_PIDS="$(pgrep -x "$APP_NAME" 2>/dev/null || true)"
if [ -n "$OLD_PIDS" ]; then
  kill $OLD_PIDS 2>/dev/null || true
  for _ in $(seq 1 20); do pgrep -x "$APP_NAME" >/dev/null 2>&1 || break; sleep 0.25; done
  REMAINING="$(pgrep -x "$APP_NAME" 2>/dev/null || true)"
  [ -z "$REMAINING" ] || { kill -KILL $REMAINING 2>/dev/null || true; sleep 0.5; }
fi

mkdir -p "$(dirname "$INSTALL_APP")"
if [ -d "$INSTALL_APP" ]; then
  BACKUP_DIR="$(mktemp -d "$(dirname "$INSTALL_APP")/.${APP_NAME}-backup.XXXXXX")"
  mv "$INSTALL_APP" "$BACKUP_DIR/$APP_NAME.app"
fi

INSTALL_APP_CREATED=1
ditto "$BUILD_APP" "$INSTALL_APP"

# 注册 Widget Extension
if [ "$WIDGET_REGISTRATION_PRESERVED" -eq 0 ]; then
  "$PLUGINKIT_BIN" -a "$INSTALL_APP/Contents/PlugIns/"*.appex
fi
/System/Library/Frameworks/CoreServices.framework/Versions/Current/Frameworks/LaunchServices.framework/Versions/Current/Support/lsregister \
  -f -R -trusted "$INSTALL_APP"
registered_after_install="$(registered_widget_paths)"
registered_count="$(printf '%s\n' "$registered_after_install" | awk 'NF { count += 1 } END { print count + 0 }')"
[ "$registered_count" -eq 1 ] \
  && [ "$registered_after_install" = "$INSTALL_APP/Contents/PlugIns/TinyBuddyWidgetExtension.appex" ] \
  || fail "安装后 WidgetKit 注册未唯一指向当前 App"
ok "已安装: $INSTALL_APP"

# ── 4. 启动 ───────────────────────────────────────────────────
info "启动 ..."
open -n "$INSTALL_APP"
for _ in $(seq 1 20); do pgrep -x "$APP_NAME" >/dev/null 2>&1 && break; sleep 0.25; done
pgrep -x "$APP_NAME" >/dev/null 2>&1 || fail "启动失败"

# ── 4b. 安装后 resident agent 断言 ──────────────────────
RESIDENT_PLIST="$INSTALL_APP/Contents/Library/LaunchAgents/com.ryukeili.TinyBuddy.resident.plist"
[ -f "$RESIDENT_PLIST" ] || fail "embedded resident agent plist 缺失: $RESIDENT_PLIST"
if ! resident_plist_lint="$("$PLUTIL_BIN" -lint "$RESIDENT_PLIST" 2>&1)"; then
  fail "embedded resident agent plist 无效: $resident_plist_lint"
fi
if ! resident_codesign_output="$("$CODESIGN_BIN" --verify --deep --strict "$INSTALL_APP" 2>&1)"; then
  fail "安装包签名验证失败: $resident_codesign_output"
fi
# 缺 `program` 字段时唯一允许的同等证据：内嵌 plist 的 Label + BundleProgram
# 必须指向本 App（签名已在上面验证）。任一不符就不允许用 PID 路径兜底。
resident_label="$("$PLIST_BUDDY_BIN" -c 'Print :Label' "$RESIDENT_PLIST" 2>/dev/null || true)"
resident_bundle_program="$("$PLIST_BUDDY_BIN" -c 'Print :BundleProgram' "$RESIDENT_PLIST" 2>/dev/null || true)"
resident_plist_matches_install=0
if [ "$resident_label" = "com.ryukeili.TinyBuddy.resident" ] \
  && [ "$resident_bundle_program" = "Contents/MacOS/$APP_NAME" ]; then
  resident_plist_matches_install=1
fi

info "等待 resident agent 就绪 ..."
resident_wait_iterations=$((RESIDENCY_ASSERT_TIMEOUT * 2))
resident_verified=0
resident_attempt=0
while [ "$resident_attempt" -lt "$resident_wait_iterations" ]; do
  resident_description="$("$LAUNCHCTL_BIN" print "gui/$(id -u)/com.ryukeili.TinyBuddy.resident" 2>&1)" || resident_description=""
  resident_state="$(printf '%s\n' "$resident_description" | sed -n -E 's/^[[:space:]]*state = (.*)$/\1/p' | head -n 1)"
  resident_pid="$(printf '%s\n' "$resident_description" | sed -n -E 's/^[[:space:]]*pid = (.*)$/\1/p' | head -n 1)"
  resident_program="$(printf '%s\n' "$resident_description" | sed -n -E 's/^[[:space:]]*program = (.*)$/\1/p' | head -n 1)"
  case "$resident_pid" in
    ''|*[!0-9]*) resident_pid="" ;;
  esac
  # 有 program 字段时它说了算，错误的 program 绝不回退到 PID。只有字段缺失、
  # 且 plist 已证明指向本 App 时，才读取该 job PID 的内核级实际路径。
  resident_executable="$resident_program"
  if [ -z "$resident_program" ] && [ "$resident_plist_matches_install" -eq 1 ]; then
    resident_executable="$(process_executable_path "$resident_pid" || true)"
  fi
  if [ "$resident_state" = "running" ] && [ -n "$resident_pid" ] && [ -n "$resident_executable" ] && \
     [ "$(canonical_filesystem_path "$resident_executable")" = "$(canonical_filesystem_path "$INSTALL_APP/Contents/MacOS/$APP_NAME")" ]; then
    resident_verified=1
    resident_program="$resident_executable"
    break
  fi
  resident_attempt=$((resident_attempt + 1))
  sleep 0.5
done
# 应用只在「启动时登录」意图开启时才注册常驻 agent，因此意图关闭是文档化的
# 前置条件，不是安装失败：显式关闭时给出警告而不是回滚一个本来可用的安装。
# 读不到意图（配置尚未写出 / 存储不可用）不算关闭，仍然 fail closed。
residency_intent_state() {
  local value
  if [ ! -f "$APP_GROUP_PREFERENCES_PLIST" ]; then
    printf 'unavailable\n'
    return 0
  fi
  value="$("$PLIST_BUDDY_BIN" -c 'Print :tinybuddy.appConfig.payload.v1:launchAtLoginEnabled' \
    "$APP_GROUP_PREFERENCES_PLIST" 2>/dev/null || true)"
  case "$value" in
    true|1) printf 'enabled\n' ;;
    false|0) printf 'disabled\n' ;;
    *) printf 'unavailable\n' ;;
  esac
}
if [ "$resident_verified" -eq 1 ]; then
  ok "resident agent 运行中: pid=$resident_pid program=$resident_program"
else
  case "$(residency_intent_state)" in
    disabled)
      printf '[tb] WARNING: 启动时登录未启用（launchAtLoginEnabled=0），跳过 resident agent 运行断言；在 App 内启用后再验证\n' >&2
      ;;
    enabled)
      fail "resident agent 未就绪: state=${resident_state:-absent} pid=${resident_pid:-absent} program=${resident_program:-absent}"
      ;;
    *)
      fail "无法确认「启动时登录」意图（launchAtLoginEnabled 不可读），无法断言 resident agent: state=${resident_state:-absent} pid=${resident_pid:-absent} program=${resident_program:-absent}"
      ;;
  esac
fi

INSTALL_COMMITTED=1
ok "$APP_NAME 运行中"
