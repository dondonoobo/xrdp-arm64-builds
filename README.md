# xrdp ARM64 builds

非公式の xrdp / xorgxrdp Linux ARM64 ビルドです。GitHub Actions で公式リリースソースをビルドし、Tailscale 経由で対象 VPS へデプロイします。

## 動作

- 毎時17分に両プロジェクトの最新安定版を確認
- 変更がある場合だけ ARM64 ネイティブビルドと `make check` を実行
- 手動実行も既定では更新時だけビルドし、`force_build=true` の場合は指定タグを強制再ビルド
- GitHub Release にバイナリと SHA-256 を公開
- Tailscale と SSH 経由で VPS に適用
- 成功した場合だけ `.xrdp-deployed-versions` を更新
- Xorg セッションが動作中でも RDP 接続がなければ、xrdp デーモンだけをライブ更新して既存セッションを維持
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

- Xorg セッションが動作中で RDP 接続が確立していない場合、既存の Xorg / xfce4-session / xrdp-sesman は停止せず、実行ファイルを原子的に置き換えて xrdp デーモンのみを再起動します。既存セッションはそのまま維持され、次回の再起動（またはセッション終了後のフルデプロイ）で xrdp-sesman とセッション内プロセスも新しい版になります。
- アクティブな RDP 接続（TCP 3389 の確立済み接続）がある場合は、ユーザー操作を中断しないためデプロイを中止し、次回の定期実行で再試行します。
- xrdp の再起動を伴うため、実際の RDP ログインも更新後に確認してください。
- `/etc/xrdp`、証明書、PAM 設定は上書きしません。
- バックアップは `/var/backups/xrdp-arm64-builds` に保存されます。認証情報を含むため GitHub にはアップロードしません。

## 複数 VPS へのデプロイ

`deploy` は matrix により `vps1` と `vps2` へ順番で適用されます。ビルドは1回だけで、同じ Release アーカイブを両方に配布します。

- 1台目: 既存の `VPS_HOST`、`VPS_USER`、`VPS_PORT`、`VPS_SSH_KEY`、`VPS_HOST_KEY`
- 2台目: `VPS2_HOST`、`VPS2_USER`、`VPS2_PORT`、`VPS2_SSH_KEY`、`VPS2_HOST_KEY`

2台目にも同じデプロイ用公開鍵を `~/.ssh/authorized_keys` に登録し、`VPS2_HOST_KEY` には2台目の `/etc/ssh/ssh_host_ed25519_key.pub` を設定してください。`VPS2_HOST` には2台目の Tailscale IPv4 アドレスを指定します。カスタム ACL では `tag:ci` から両方の VPS の TCP 22 を許可してください。

両方のデプロイが成功した場合だけ `.xrdp-deployed-versions` が更新されます。どちらかが失敗した場合は、次回の定期確認で両方が再試行されます。
