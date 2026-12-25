#!/usr/bin/env bash
set -Eeuo pipefail
export LC_ALL=C

XRDP_VERSION="${1:-}"
XORGXRDP_VERSION="${2:-}"
VERSION_RE='^[0-9]+\.[0-9]+\.[0-9]+(\.[0-9]+)?$'
[[ "$XRDP_VERSION" =~ $VERSION_RE ]]
[[ "$XORGXRDP_VERSION" =~ $VERSION_RE ]]

RELEASE_TAG="xrdp-${XRDP_VERSION}-xorgxrdp-${XORGXRDP_VERSION}"
ARCHIVE="/tmp/${RELEASE_TAG}-aarch64.tar.xz"
CHECKSUM="${ARCHIVE}.sha256"
STAGE="/var/tmp/${RELEASE_TAG}.staging"
BACKUP_ROOT=/var/backups/xrdp-arm64-builds
BACKUP="${BACKUP_ROOT}/$(date +%Y%m%d-%H%M%S)"
UNIT_DIR=/etc/systemd/system
SESMAN_UNIT="$UNIT_DIR/xrdp-sesman.service"

LIVE_MODE=0
DEPLOYING=0
SESMAN_UNIT_MODIFIED=0
PRE_XRDP_PID=""
PRE_SESMAN_PID=""
PRE_XORG_PIDS=""
PRE_SESEXEC_PIDS=""

if [[ $EUID -ne 0 ]]; then
  echo "Run this script with sudo." >&2
  exit 1
fi

cd /tmp
sha256sum -c "$(basename "$CHECKSUM")"

rm -rf -- "$STAGE"
install -d -m 755 "$STAGE" "$BACKUP"
tar -xJf "$ARCHIVE" -C "$STAGE"
chown -R root:root "$STAGE"
test -x "$STAGE/usr/sbin/xrdp"
test -x "$STAGE/usr/sbin/xrdp-sesman"
test -f "$STAGE/usr/lib/xorg/modules/libxorgxrdp.so"
LD_LIBRARY_PATH="$STAGE/usr/lib/xrdp" \
  "$STAGE/usr/sbin/xrdp" --version | grep -F "xrdp $XRDP_VERSION"

has_active_rdp_connection() {
  ss -Htn state established '( sport = :3389 )' 2>/dev/null | grep -q . ||
    ss -H6tn state established '( sport = :3389 )' 2>/dev/null | grep -q .
}

# Xorgセッションが動作中でも、RDP接続がなければ xrdp デーモンだけを
# ライブ更新して既存セッションと xrdp-sesman を維持する。
if pgrep -x Xorg >/dev/null; then
  if has_active_rdp_connection; then
    echo "An active RDP connection exists. Deployment aborted without changing the service." >&2
    exit 1
  fi
  LIVE_MODE=1
fi

if [[ "$LIVE_MODE" -eq 1 ]]; then
  if [[ ! -f "$SESMAN_UNIT" ]]; then
    echo "Missing $SESMAN_UNIT for live deployment." >&2
    exit 1
  fi
  systemctl is-active --quiet xrdp.service
  systemctl is-active --quiet xrdp-sesman.service
  PRE_XRDP_PID=$(systemctl show -p MainPID --value xrdp.service)
  PRE_SESMAN_PID=$(systemctl show -p MainPID --value xrdp-sesman.service)
  [[ "$PRE_XRDP_PID" =~ ^[1-9][0-9]*$ ]]
  [[ "$PRE_SESMAN_PID" =~ ^[1-9][0-9]*$ ]]
  PRE_XORG_PIDS=$(pgrep -x Xorg | sort -n | tr '\n' ' ')
  PRE_SESEXEC_PIDS=$(pgrep -x xrdp-sesexec | sort -n | tr '\n' ' ' || true)
fi

# 設定・証明書・サービス定義を root 専用バックアップへ保存
cp -a /etc/xrdp "$BACKUP/etc-xrdp"
if [[ -f /etc/default/xrdp ]]; then
  cp -a /etc/default/xrdp "$BACKUP/default-xrdp"
fi
for unit in xrdp.service xrdp-sesman.service; do
  if [[ -f "$UNIT_DIR/$unit" ]]; then
    cp -a "$UNIT_DIR/$unit" "$BACKUP/$unit"
  fi
done
cp "$ARCHIVE" "$BACKUP/source.tar.xz"

# 上書き対象を記録し、現行ファイルを復旧用に保存
(
  cd "$STAGE"
  find . \( -type f -o -type l \) -printf '%P\n' | sort > "$BACKUP/manifest.txt"
)
tar --ignore-failed-read -cf "$BACKUP/replaced-files.tar" -C / -T "$BACKUP/manifest.txt"
tar -tf "$BACKUP/replaced-files.tar" | sort > "$BACKUP/existing-files.txt"
comm -23 "$BACKUP/manifest.txt" "$BACKUP/existing-files.txt" > "$BACKUP/new-files.txt"

# 実行中プロセスのマッピングを壊さないよう、同一ディレクトリ内の一時ファイルと
# rename(2) で既存ファイルを原子的に置き換える。
atomic_replace() {
  local src="$1" dest="$2" dir base tmp
  dir=$(dirname -- "$dest")
  base=$(basename -- "$dest")
  tmp="$dir/.${base}.xrdp-deploy.$$"
  rm -f -- "$tmp"
  if [[ -L "$src" ]]; then
    ln -s -- "$(readlink -- "$src")" "$tmp"
  else
    cp -a -- "$src" "$tmp"
  fi
  mv -fT -- "$tmp" "$dest"
}

install_stage_atomic() {
  local rel src dest mode
  while IFS= read -r -d '' rel; do
    rel="${rel#./}"
    src="$STAGE/$rel"
    dest="/$rel"
    if [[ -d "$src" && ! -L "$src" && ! -d "$dest" ]]; then
      mode=$(stat -c '%a' -- "$src")
      install -d -m "$mode" -- "$dest"
    fi
  done < <(cd "$STAGE" && find . -mindepth 1 -type d -print0)
  while IFS= read -r -d '' rel; do
    rel="${rel#./}"
    src="$STAGE/$rel"
    dest="/$rel"
    mkdir -p -- "$(dirname -- "$dest")"
    atomic_replace "$src" "$dest"
  done < <(cd "$STAGE" && find . -mindepth 1 \( -type f -o -type l \) -print0)
}

# xrdp.service を再起動しても xrdp-sesman が道連れにならないよう、
# 一時的に xrdp-sesman 側の BindsTo / StopWhenUnneeded を外す。
suspend_sesman_dependencies() {
  local tmp="$UNIT_DIR/.xrdp-sesman.service.xrdp-deploy.$$"
  local binds
  rm -f -- "$tmp"
  sed -e '/^[[:space:]]*BindsTo=/d' \
      -e 's/^[[:space:]]*StopWhenUnneeded=.*/StopWhenUnneeded=false/' \
      "$BACKUP/xrdp-sesman.service" > "$tmp"
  chmod --reference="$BACKUP/xrdp-sesman.service" -- "$tmp"
  chown --reference="$BACKUP/xrdp-sesman.service" -- "$tmp"
  mv -fT -- "$tmp" "$SESMAN_UNIT"
  SESMAN_UNIT_MODIFIED=1
  systemctl daemon-reload
  binds=$(systemctl show -p BindsTo --value xrdp-sesman.service)
  if [[ -n "$binds" ]]; then
    echo "Failed to suspend xrdp-sesman dependencies: BindsTo=$binds" >&2
    return 1
  fi
}

restore_sesman_unit() {
  if [[ "$SESMAN_UNIT_MODIFIED" -eq 1 ]]; then
    atomic_replace "$BACKUP/xrdp-sesman.service" "$SESMAN_UNIT"
    SESMAN_UNIT_MODIFIED=0
    systemctl daemon-reload
  fi
}

stop_xrdp_services() {
  systemctl stop xrdp.service xrdp-sesman.service || true
  local attempt
  for attempt in {1..20}; do
    if ! pgrep -x xrdp >/dev/null && ! pgrep -x xrdp-sesman >/dev/null; then
      return 0
    fi
    sleep 0.5
  done
  systemctl kill --kill-who=all xrdp.service xrdp-sesman.service || true
  sleep 1
  if pgrep -x xrdp >/dev/null || pgrep -x xrdp-sesman >/dev/null; then
    echo "Failed to stop xrdp processes" >&2
    return 1
  fi
}

stop_xrdp_daemon_only() {
  systemctl stop xrdp.service
  local attempt
  for attempt in {1..20}; do
    if ! pgrep -x xrdp >/dev/null; then
      return 0
    fi
    sleep 0.5
  done
  systemctl kill --kill-who=main xrdp.service || true
  sleep 0.5
  if pgrep -x xrdp >/dev/null; then
    echo "Failed to stop the xrdp daemon" >&2
    return 1
  fi
}

restore_files_atomically() {
  local restore_dir="$BACKUP/restore" path src
  rm -rf -- "$restore_dir"
  install -d -m 700 "$restore_dir"
  tar -xf "$BACKUP/replaced-files.tar" -C "$restore_dir"
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    src="$restore_dir/$path"
    if [[ -e "$src" || -L "$src" ]]; then
      mkdir -p -- "$(dirname -- "/$path")"
      atomic_replace "$src" "/$path"
    fi
  done < "$BACKUP/existing-files.txt"
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    rm -f -- "/$path"
  done < "$BACKUP/new-files.txt"
}

verify_live_state() {
  local pid
  systemctl is-active --quiet xrdp.service
  systemctl is-active --quiet xrdp-sesman.service
  pid=$(systemctl show -p MainPID --value xrdp.service)
  [[ "$pid" =~ ^[1-9][0-9]*$ ]]
  [[ "$pid" != "$PRE_XRDP_PID" ]]
  [[ "/proc/$pid/exe" -ef /usr/sbin/xrdp ]]
  [[ "$(systemctl show -p MainPID --value xrdp-sesman.service)" == "$PRE_SESMAN_PID" ]]
  kill -0 "$PRE_SESMAN_PID"
  for pid in $PRE_XORG_PIDS $PRE_SESEXEC_PIDS; do
    kill -0 "$pid"
  done
  ss -ltn | grep -q ':3389 '
}

rollback_on_error() {
  local rc=$?
  local path unit pid
  trap - ERR
  set +e
  if [[ "$DEPLOYING" -eq 0 ]]; then
    exit "$rc"
  fi
  echo "Deployment failed. Restoring the previous xrdp installation." >&2
  if [[ "$LIVE_MODE" -eq 1 ]]; then
    if [[ -n "$(systemctl show -p BindsTo --value xrdp-sesman.service)" ]]; then
      if ! suspend_sesman_dependencies; then
        echo "Could not suspend xrdp-sesman dependencies during rollback." >&2
        exit "$rc"
      fi
    fi
    systemctl stop xrdp.service
    restore_files_atomically
    systemctl daemon-reload
    systemctl start xrdp.service
    restore_sesman_unit
    systemctl is-active --quiet xrdp.service
    systemctl is-active --quiet xrdp-sesman.service
    [[ "$(systemctl show -p MainPID --value xrdp-sesman.service)" == "$PRE_SESMAN_PID" ]]
    for pid in $PRE_XORG_PIDS $PRE_SESEXEC_PIDS; do
      kill -0 "$pid"
    done
  else
    stop_xrdp_services
    while IFS= read -r path; do
      [[ -n "$path" ]] || continue
      rm -f -- "/$path"
    done < "$BACKUP/new-files.txt"
    tar -xf "$BACKUP/replaced-files.tar" -C /
    cp -a "$BACKUP/etc-xrdp/." /etc/xrdp/
    if [[ -f "$BACKUP/default-xrdp" ]]; then
      cp -a "$BACKUP/default-xrdp" /etc/default/xrdp
    fi
    for unit in xrdp.service xrdp-sesman.service; do
      if [[ -f "$BACKUP/$unit" ]]; then
        cp -a "$BACKUP/$unit" "$UNIT_DIR/$unit"
      fi
    done
    systemctl daemon-reload
    systemctl start xrdp.service
  fi
  exit "$rc"
}
trap rollback_on_error ERR

DEPLOYING=1
if [[ "$LIVE_MODE" -eq 1 ]]; then
  suspend_sesman_dependencies
  stop_xrdp_daemon_only
  install_stage_atomic
  systemctl daemon-reload
  systemctl start xrdp.service
  verify_live_state
  restore_sesman_unit
  verify_live_state
else
  stop_xrdp_services
  install_stage_atomic
  systemctl daemon-reload
  systemctl start xrdp.service
fi

# サービスとモジュールの健全性を検査
systemctl is-active --quiet xrdp.service
systemctl is-active --quiet xrdp-sesman.service
xrdp --version | grep -F "xrdp $XRDP_VERSION"
ss -ltn | grep -q ':3389 '
! ldd /usr/lib/xorg/modules/libxorgxrdp.so | grep -q 'not found'
/usr/share/xrdp/xrdp-chkpriv > "$BACKUP/xrdp-chkpriv.log"

if [[ "$LIVE_MODE" -eq 1 ]]; then
  verify_live_state
else
  xrdp-sesman --version | grep -F "xrdp-sesman $XRDP_VERSION"
fi

DEPLOYING=0
trap - ERR
rm -rf -- "$STAGE"
rm -f -- "$ARCHIVE" "$CHECKSUM"

# 最新バックアップと、その1つ前だけを保持
ls -1dt "$BACKUP_ROOT"/* | tail -n +3 | while IFS= read -r old_backup; do
  rm -rf -- "$old_backup"
done

if [[ "$LIVE_MODE" -eq 1 ]]; then
  echo "XRDP_DEPLOY=PASS xrdp=$XRDP_VERSION xorgxrdp=$XORGXRDP_VERSION mode=live-session-preserved"
else
  echo "XRDP_DEPLOY=PASS xrdp=$XRDP_VERSION xorgxrdp=$XORGXRDP_VERSION mode=full-restart"
fi
