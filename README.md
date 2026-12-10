# xrdp ARM64 builds

非公式の xrdp / xorgxrdp Linux ARM64 ビルドです。GitHub Actions で公式リリースソースをビルドし、Tailscale 経由で対象 VPS                           へデプロイします。

## 動作

- 毎日 03:17（日本時間）に両プロジェクトの最新安定版を確認
- 変更がある場合だけ ARM64 ネイティブビルドと `make check` を実行
- GitHub Release にバイナリと SHA-256 を公開
- Tailscale と SSH 経由で VPS に適用
- 成功した場合だけ `.xrdp-deployed-versions` を更新
- 設定・証明書・状態ファイルはアーカイブに含めない
- 直前のバックアップを1つ残す

## 必要な GitHub Secrets

- `VPS_HOST`: VPS の Tailscale IPv4 アドレス
- `VPS_USER`: `ubuntu`
- `VPS_PORT`: `22`
- `VPS_SSH_KEY`: デプロイ用 OpenSSH 秘密鍵
- `VPS_HOST_KEY`: VPS の `/etc/ssh/ssh_host_ed25519_key.pub` の内容
- `TS_OAUTH_CLIENT_ID`: Tailscale OAuth Client ID
- `TS_OAUTH_SECRET`: Tailscale OAuth Client secret

Tailscale OAuth クライアントには `auth_keys` の Write 権限と `tag:ci` が必要です。

## ファイル

- `.github/workflows/build-xrdp-arm64.yml`: ビルド・Release・デプロイ
- `scripts/deploy-xrdp-arm64.sh`: VPS 側の検証、バックアップ、適用、復旧
- `.xrdp-deployed-versions`: 最後に成功したバージョン

## 注意

- Xorg セッションが動作中の場合、デプロイはユーザー作業を守るため中断します。ログアウト後に再試行してください。
- xrdp の再起動を伴うため、実際の RDP ログインも更新後に確認してください。
- `/etc/xrdp`、証明書、PAM 設定は上書きしません。
- バックアップは `/var/backups/xrdp-arm64-builds` に保存されます。認証情報を含むため GitHub にはアップロードしません。
