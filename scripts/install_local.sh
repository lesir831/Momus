#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LABEL="net.lesir.momus"
APP_SRC="${APP_SRC:-$SCRIPT_DIR/../build/Momus.app}"
APP_DEST="${APP_DEST:-/Applications/Momus.app}"
BIN_DIR="${BIN_DIR:-$HOME/.local/bin}"
LAUNCH_AGENTS_DIR="${LAUNCH_AGENTS_DIR:-$HOME/Library/LaunchAgents}"
SKIP_LAUNCHCTL="${SKIP_LAUNCHCTL:-0}"
INSTALL_ALL_SKILLS="${INSTALL_ALL_SKILLS:-0}"
PLIST_DEST="$LAUNCH_AGENTS_DIR/$LABEL.plist"
DOMAIN="gui/$(id -u)"
JOB="$DOMAIN/$LABEL"
CLI="$APP_DEST/Contents/MacOS/momus"
DAEMON="$APP_DEST/Contents/MacOS/MomusDaemon"
unset MOMUS_SERVER

fail() { printf '安装未完成 · %s\n' "$*" >&2; exit 1; }

is_momus_bundle_exe() {
  local exe="$1" bundle_dir
  bundle_dir="$(dirname "$exe")/.."
  [[ -f "$bundle_dir/Info.plist" ]] &&
    [[ "$(plutil -extract CFBundleIdentifier raw -o - "$bundle_dir/Info.plist" 2>/dev/null)" == "$LABEL" ]]
}

[[ -x "$APP_SRC/Contents/MacOS/MomusDaemon" && -x "$APP_SRC/Contents/MacOS/MomusCapture" && -x "$APP_SRC/Contents/MacOS/momus" ]] ||
  fail "请先运行 scripts/build_bundle.sh 生成完整的 Momus.app 程序包。"
[[ "$(plutil -extract CFBundleIdentifier raw -o - "$APP_SRC/Contents/Info.plist")" == "$LABEL" ]] ||
  fail "源程序包 CFBundleIdentifier 与 $LABEL 不匹配。"
codesign --verify --deep --strict "$APP_SRC"

if [[ -e "$APP_DEST" || -L "$APP_DEST" ]]; then
  [[ ! -L "$APP_DEST" && "$(plutil -extract CFBundleIdentifier raw -o - "$APP_DEST/Contents/Info.plist" 2>/dev/null)" == "$LABEL" ]] ||
    fail "目标路径已存在其他应用或软链接，已保留：$APP_DEST"
fi

prev_link=""
if [[ -e "$BIN_DIR/momus" || -L "$BIN_DIR/momus" ]]; then
  if [[ -L "$BIN_DIR/momus" ]]; then
    link_target="$(readlink "$BIN_DIR/momus")"
    if [[ "$link_target" == "$CLI" ]] || is_momus_bundle_exe "$link_target"; then
      prev_link="$link_target"
    else
      fail "已保留现有命令 $BIN_DIR/momus（指向 $link_target）"
    fi
  else
    fail "已保留现有命令文件 $BIN_DIR/momus"
  fi
fi

if [[ -e "$PLIST_DEST" || -L "$PLIST_DEST" ]]; then
  [[ ! -L "$PLIST_DEST" && "$(plutil -extract Label raw -o - "$PLIST_DEST" 2>/dev/null)" == "$LABEL" ]] ||
    fail "已保留其他 LaunchAgent 配置 $PLIST_DEST"
fi

printf 'Momus  /  本地安装（%s）\n' "$LABEL"
mkdir -p "$(dirname "$APP_DEST")" "$BIN_DIR" "$LAUNCH_AGENTS_DIR"
stage="$(mktemp -d "$(dirname "$APP_DEST")/.momus-install.XXXXXXXX")"
loaded=0
changed=0
replaced=0
link_changed=0
started=0

bootstrap() {
  local status=0 pause
  for pause in 0 .25 .5 1; do
    if [[ "$pause" != "0" ]]; then sleep "$pause"; fi
    launchctl bootstrap "$DOMAIN" "$PLIST_DEST" && return 0
    status=$?
    [[ "$status" == 5 || "$status" == 37 ]] || return "$status"
  done
  return "$status"
}

finish() {
  local status=$?
  trap - EXIT
  if [[ "$status" != 0 && "$changed" == 1 ]]; then
    printf '安装异常，正在回滚至先前的状态…\n' >&2
    if [[ "$started" == 1 ]]; then launchctl bootout "$JOB" >/dev/null 2>&1 || true; fi
    if [[ "$replaced" == 1 && -d "$APP_DEST" ]]; then mv "$APP_DEST" "$stage/failed"; fi
    if [[ -d "$stage/previous" ]]; then mv "$stage/previous" "$APP_DEST"; fi
    if [[ -f "$stage/previous.plist" ]]; then
      cp -p "$stage/previous.plist" "$PLIST_DEST"
    elif [[ -f "$PLIST_DEST" ]]; then
      unlink "$PLIST_DEST"
    fi
    if [[ "$link_changed" == 1 ]]; then
      if [[ -n "$prev_link" ]]; then
        ln -sfn "$prev_link" "$BIN_DIR/momus"
      elif [[ -L "$BIN_DIR/momus" ]]; then
        unlink "$BIN_DIR/momus"
      fi
    fi
    if [[ "$loaded" == 1 ]]; then bootstrap || printf '请检查 LaunchAgent 服务 %s\n' "$LABEL" >&2; fi
  fi
  rm -rf "$stage"
  exit "$status"
}
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ ! "$APP_SRC" -ef "$APP_DEST" ]]; then
  ditto "$APP_SRC" "$stage/Momus.app"
  codesign --verify --deep --strict "$stage/Momus.app"
fi

if [[ -f "$PLIST_DEST" ]]; then cp -p "$PLIST_DEST" "$stage/previous.plist"; fi
cp "$APP_SRC/Contents/Resources/$LABEL.plist" "$stage/agent.plist"
plutil -remove ProgramArguments.0 "$stage/agent.plist"
plutil -insert ProgramArguments.0 -string "$DAEMON" "$stage/agent.plist"
plutil -lint "$stage/agent.plist" >/dev/null

if [[ "$SKIP_LAUNCHCTL" != 1 ]] && launchctl print "$JOB" >/dev/null 2>&1; then
  loaded=1
  launchctl bootout "$JOB" >/dev/null 2>&1 || true
fi

changed=1
if [[ -d "$stage/Momus.app" ]]; then
  if [[ -d "$APP_DEST" ]]; then mv "$APP_DEST" "$stage/previous"; fi
  mv "$stage/Momus.app" "$APP_DEST"
  replaced=1
fi

if [[ "$prev_link" != "$CLI" ]]; then
  ln -sfn "$CLI" "$BIN_DIR/momus"
  link_changed=1
fi
cp "$stage/agent.plist" "$PLIST_DEST"

printf '  ✓  应用      %s\n' "$APP_DEST"
printf '  ✓  命令      %s/momus\n' "$BIN_DIR"

if [[ "$SKIP_LAUNCHCTL" != 1 ]]; then
  bootstrap || fail "LaunchAgent 启动失败（$LABEL）。"
  started=1
  online=0
  for ((attempt=0; attempt<40; attempt++)); do
    if "$CLI" doctor --format json >/dev/null 2>&1; then
      online=1
      break
    fi
    sleep .2
  done
  [[ "$online" == 1 ]] || fail "后台服务已启动但未响应健康检查，请查看 /tmp/$LABEL.err.log。"
  printf '  ✓  服务      %s 已启动并验证在线\n' "$LABEL"
else
  printf '  ·  服务      已写入 LaunchAgent 配置（SKIP_LAUNCHCTL=1 跳过启动）\n'
fi

if [[ "$INSTALL_ALL_SKILLS" == 1 ]]; then
  if skill_json="$("$CLI" skill install --target all --format json 2>/dev/null)"; then
    skill_msg="$(plutil -extract message raw -o - - <<<"$skill_json" 2>/dev/null || printf '已安装全部 Skill')"
    printf '  ✓  Skill     %s\n' "$skill_msg"
  else
    echo '  !  Skill     部分目录未能自动安装，请运行 momus skill list 检查。' >&2
  fi
else
  if sync_json="$("$CLI" skill sync --format json 2>/dev/null)"; then
    sync_msg="$(plutil -extract message raw -o - - <<<"$sync_json" 2>/dev/null || printf '已同步现有 Skill')"
    printf '  ✓  Skill     %s（首次安装可运行 momus skill install --target all）\n' "$sync_msg"
  else
    echo '  !  Skill     原 Skill 已保留，请运行 momus skill list 检查。' >&2
  fi
fi

printf '\n验收面板默认地址：http://127.0.0.1:7890\n'
printf '运行 `momus doctor` 查看内存足迹、权限与 Skill 状态。\n'
case ":${PATH}:" in
  *":${BIN_DIR}:"*) ;;
  *) printf '提示：请将 %s 加入 PATH，或直接运行 %s/momus。\n' "$BIN_DIR" "$BIN_DIR" ;;
esac
