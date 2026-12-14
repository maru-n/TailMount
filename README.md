# TailMount

Tailscale上のSSH/SFTPデバイスをFinderからオンデマンドで利用するmacOSアプリ。仕様は[SPEC.md](SPEC.md)。

2026-12-14: Xcode 26.6で署名付きアプリとFinder拡張のビルド・起動を確認。Tailscale端末の自動登録とオンデマンド接続を有効にした。Finderの場所を1つの「TailMount」にまとめ、その配下に12台を表示する。統合後も検証用SSHサーバーへのFinder経由の読み書きを確認した。

SSHadow v1.7.0をベースに、既存のSwiftUI・File Provider・SwiftRussh・Keychain・転送処理とテストを引き継いでいる。フォーク元とcommitは[UPSTREAM.md](UPSTREAM.md)、実装状況と実機検証の手順は[docs/IMPLEMENTATION.md](docs/IMPLEMENTATION.md)を参照。

## 現在の実装

- 起動時と60秒ごとのTailscale検出。最大8並列・各2秒のTCP確認だけを行い、検出時にはSSH認証しない。
- 安定したデバイスIDとプロファイルUUIDを保存し、1つのTailMount配下へ候補をフォルダとして自動登録する。オフラインやCLIエラーで登録を削除しない。
- Finderの閲覧・ファイル要求でSSH接続。同時要求は1接続を共有し、転送中は維持、5分間の未使用で切断する。Finderの場所は残る。
- 初回ホスト鍵を明示確認。SSHユーザー名・認証方式は端末別に設定でき、既存のKeychainを使う。
- 定期走査を停止し、要求されたフォルダだけを更新する。競合ファイルを自動移動せず、未転送のローカル編集を保持する。
- `.sshadow/trash`・`.sshadow/uploads`は作成しない。明示的なアップロードでは同じ親フォルダに一時ファイルを作り、完了・失敗時に片付ける。
- メニューにTailscale状態・端末一覧・再検出・全切断・設定を用意。設定にデフォルトSSHユーザー名・CLIパス・ログイン時起動を用意する。

実機でのTailscale SSH認証、未転送データ確認後のTailnet削除端末の自動解除、SSH config / agent再利用は未検証または未実装。削除端末はデータ保護のため登録を保持する。詳細は[実装状況](docs/IMPLEMENTATION.md)を参照。

## このMacで使う

`~/Applications/TailMount.app`を起動し、Finderの「場所」→「TailMount」→端末名、またはメニューの端末名から開く。初回アクセス時は端末のホスト鍵を確認し、必要に応じてユーザー名と認証方式を設定する。Tailscale SSHを使わない端末ではPrivate KeyまたはPasswordを選ぶ。

現在はPersonal Teamの開発署名。provisioning profileの期限は2026-12-21 17:25 JSTで、期限後はXcodeで再ビルド・再インストールが必要になる。

SSH設定の再利用は設計検討段階。[既存SSH設定の再利用案](docs/SSH-CONFIG-DESIGN.md)に選択肢と導入順序を記録している。

## 検出処理のテスト・動作確認

macOS 15以上、Swift 6.0以上のCommand Line Toolsで実行できる。外部Swift packageへの依存、署名、SSH認証情報は不要。

```sh
swift test
swift run tailmount-discover
swift run tailmount-discover --probe
swift run tailmount-discover --cli /Applications/Tailscale.app/Contents/MacOS/Tailscale
```

`tailmount-discover`は件数と状態だけを表示する。`--probe`を指定した場合のみTCP確認を行う。Finder登録・プロファイル保存・リモートファイル操作は行わない。

## アプリのビルド

完全なXcodeと、自分のApple Development teamによるApp Group / File Providerの署名設定が必要。Xcode projectとschemeの名前は、upstreamとの差分を抑えるため`SSHadow`を維持している。生成されるアプリは`TailMount.app`。

```sh
open SSHadow.xcodeproj
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  xcodebuild build -project SSHadow.xcodeproj -scheme SSHadow -configuration Debug \
  -destination 'platform=macOS' DEVELOPMENT_TEAM=YOUR_TEAM_ID
```

`Config.local.xcconfig`に`TAILMOUNT_DEVELOPMENT_TEAM = YOUR_TEAM_ID`を保存すると、プロジェクト全体に適用される。このファイルはGit管理対象外。Finder検証では生成されたアプリを`~/Applications/TailMount.app`へコピーして起動する。一時ビルドフォルダからの起動ではFile Providerが拡張を認識しなかった。

元の開発チームIDは取り除いた。App Store配布・自動リリースの設定は移行対象外で、upstreamのworkflowと公開用スクリプトには未調整部分がある。

`just`の各recipeも上記のXcodeを使用する。別のXcodeを使う場合は`DEVELOPER_DIR`を指定する。システム全体の`xcode-select`設定を変える必要はない。

## License

MIT。[LICENSE](LICENSE)のupstreamの著作権表示を維持する。[SSHadowのREADME](docs/UPSTREAM-README.md)も保存している。
