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

if [[ $EUID -ne 0 ]]; then
  echo "Run this script with sudo." >&2
  exit 1
fi

cd /tmp
sha256sum -c "$(basename "$CHECKSUM")"

# ユーザーの作業中セッションを強制終了しない。翌日の自動更新で再試行する。
if pgrep -x Xorg >/dev/null; then
  echo "An active Xorg session exists. Deployment aborted without changing the service." >&2
  exit 1
fi

rm -rf -- "$STAGE"
install -d -m 755 "$STAGE" "$BACKUP"
tar -xJf "$ARCHIVE" -C "$STAGE"
chown -R root:root "$STAGE"
test -x "$STAGE/usr/sbin/xrdp"
test -f "$STAGE/usr/lib/xorg/modules/libxorgxrdp.so"
LD_LIBRARY_PATH="$STAGE/usr/lib/xrdp" \
  "$STAGE/usr/sbin/xrdp" --version | grep -F "xrdp $XRDP_VERSION"

# 設定・証明書・サービス定義を root 専用バックアップへ保存
cp -a /etc/xrdp "$BACKUP/etc-xrdp"
if [[ -f /etc/default/xrdp ]]; then
  cp -a /etc/default/xrdp "$BACKUP/default-xrdp"
fi
for unit in xrdp.service xrdp-sesman.service; do
  if [[ -f "/etc/systemd/system/$unit" ]]; then
    cp -a "/etc/systemd/system/$unit" "$BACKUP/$unit"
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

DEPLOYING=0
restore_previous() {
  if [[ "$DEPLOYING" -eq 0 ]]; then
    return
  fi
  trap - ERR
  echo "Deployment failed. Restoring the previous xrdp installation." >&2
  stop_xrdp_services || true
  while IFS= read -r path; do
    rm -f -- "/$path"
  done < "$BACKUP/new-files.txt"
  tar -xf "$BACKUP/replaced-files.tar" -C /
  cp -a "$BACKUP/etc-xrdp/." /etc/xrdp/
  if [[ -f "$BACKUP/default-xrdp" ]]; then
    cp -a "$BACKUP/default-xrdp" /etc/default/xrdp
  fi
  for unit in xrdp.service xrdp-sesman.service; do
    if [[ -f "$BACKUP/$unit" ]]; then
      cp -a "$BACKUP/$unit" "/etc/systemd/system/$unit"
    fi
  done
  systemctl daemon-reload
  systemctl start xrdp.service
}
trap restore_previous ERR

DEPLOYING=1
stop_xrdp_services
cp -a "$STAGE"/. /
systemctl daemon-reload
systemctl start xrdp.service

# サービスとモジュールの健全性を検査
systemctl is-active --quiet xrdp.service
systemctl is-active --quiet xrdp-sesman.service
xrdp --version | grep -F "xrdp $XRDP_VERSION"
ss -ltn | grep -q ':3389 '
! ldd /usr/lib/xorg/modules/libxorgxrdp.so | grep -q 'not found'
/usr/share/xrdp/xrdp-chkpriv > "$BACKUP/xrdp-chkpriv.log"

DEPLOYING=0
trap - ERR
rm -rf -- "$STAGE"
rm -f -- "$ARCHIVE" "$CHECKSUM"

# 最新バックアップと、その1つ前だけを保持
ls -1dt "$BACKUP_ROOT"/* | tail -n +3 | while IFS= read -r old_backup; do
  rm -rf -- "$old_backup"
done

echo "XRDP_DEPLOY=PASS xrdp=$XRDP_VERSION xorgxrdp=$XORGXRDP_VERSION"
