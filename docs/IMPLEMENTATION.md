# 実装状況 — 2026-12-14

## 解消した問題

Xcode 26.6（17F113）を導入し、macOS 26.5.2（25F84、arm64）でアプリとFinder拡張の署名付きビルド・インストール・起動を確認した。Tailscaleの自動登録とオンデマンド接続を通常の起動処理に接続した。

システム全体の`xcode-select`は変更せず、`DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer`を使用する。

未変更のSSHadow v1.7.0はmacOS 27 SDK用の`NSStatusItem.expandedInterfaceSession`でビルドに失敗した。TailMountではコンパイラ条件分岐と既存のフォールバックで対応した。Swift 6.3で型チェックできない`EventFilter`のPredicateも分割した。未変更upstreamのビルドが成功したとは扱わない。

## 実機検証

| 項目 | 結果 |
| --- | --- |
| App / ExtensionのApple Development署名付きビルド | 成功。`codesign --verify --deep --strict`も成功 |
| App Sandbox内のTailscale CLI | 成功。製品アプリ自身の60秒検出でも確認 |
| Finderへの自動登録 | 12台のSSH候補を実際に登録 |
| 登録だけでSSH認証しない | 候補12台について確認。背景の列挙・監視通知では接続しない |
| SSH未接続でのFinder要求受信 | 成功。XPCをSSHより先に準備して要求を受信 |
| Finder要求による接続 | ローカル検証サーバーで成功 |
| File Provider経由の読み書き | `hello.txt`の読み出しと`ondemand-upload.txt`のサーバー到着・内容一致を確認 |
| 切断後のドメイン保持 | 成功 |
| 5分のアイドル切断・次回再接続 | 実機で成功。20:32:40の最終要求から20:37:41に切断、20:38:01の次回アップロードで再接続 |
| 実際のTailscale SSH認証 | 未検証。TCP到達性と通常のSSH/SFTP成功とは区別する |

アイドル切断後もCloudStorageの検証フォルダが残り、`reconnect-after-idle.txt`の新規書き込みがサーバーへ届いたことを確認した。時刻はJST。

読み書きはこのMac内の検証専用サーバー（127.0.0.1:2248）と専用フォルダに限定した。実際のTailscale端末のホスト鍵を自動承認せず、リモートファイルを変更していない。

Finderに「有効にする」がなかったのは、検証用拡張がすでに有効だったため。Finderからの実際の要求をログで確認した。

最終ビルドでも読み書きを再確認し、検証用プロファイルとローカルsshdを片付けた。通常モードで起動し直した後は12台のドメインが準備済み、SSH接続数0、検出エラー0である。テストコマンドは無効。

## 署名とインストール

Personal TeamでAppとExtensionのApp Groupを設定した。チームIDはGit管理対象外の`Config.local.xcconfig`に保存し、共有プロジェクトには固定しない。

```xcconfig
TAILMOUNT_DEVELOPMENT_TEAM = YOUR_TEAM_ID
```

CoreKit / ExtensionKitの中にさらにCommon.frameworkを埋め込む構成では、アプリへコピーする際の処理が内側の署名を壊していた。重複した埋め込みを外し、App / ExtensionのFrameworksに共通ライブラリを配置した。

一時ビルドフォルダからの起動では`applicationExtensionNotFound`になった。`~/Applications/TailMount.app`へ配置して起動するとFile Providerに認識された。製品のApp Sandbox・App Groupのentitlementsを維持している。

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
xcodebuild build -project SSHadow.xcodeproj -scheme SSHadow \
  -configuration Debug -destination 'platform=macOS,arch=arm64' \
  -derivedDataPath /private/tmp/tailmount-signed-build
codesign --verify --deep --strict \
  /private/tmp/tailmount-signed-build/Build/Products/Debug/TailMount.app
```

アプリを終了してから、上記の生成物を`~/Applications/TailMount.app`へ配置して起動する。通常のentitlementsを外したユニットテスト用ビルドはFinder検証に使用しない。

現在のApp provisioning profileの期限は2026-12-21 17:25 JST、Extensionは同日17:26 JST。開発署名なので期限後は再ビルド・再インストールが必要。配布用のnotarizationは行っていない。

## 実装の要点

### 検出と登録

`CoreKit/Tailscale`はFoundation / Networkだけに依存する。CLIは標準の探索先またはユーザー指定パスを使い、`TAILSCALE_BE_CLI=1`で実行する。5秒の期限と4 MiBの出力制限を設け、TCP確認は最大8並列・各2秒に限定する。

`TailscaleCoordinator`が起動時と60秒間隔で検出する。安定したデバイスID→UUIDをApp GroupのJSONへatomicに保存し、SwiftDataの既存プロファイルを作成・更新する。新規候補は有効にするが、ホスト鍵は未承認、認証方式は`.none`のまま。既存の無効化設定、ユーザー名、ポート、パス、認証情報は保持する。

`DomainRegistry.prepareOnDemand`がFinderドメインを登録し、SSHなしでExtensionとXPCを準備する。オフライン・CLI障害・不完全な応答でドメインを削除しない。

### 接続の寿命

`SessionSupervisor`は要求時に最新の保存設定を読み、同時要求で1つの接続Taskを共有する。ファイル要求の処理中はアイドル切断しない。最後の要求完了から300秒後にSSHだけを閉じ、FinderドメインとXPCを残す。次の要求で再接続する。

背景のanchor・変更通知・監視通知でSSHを開始しない。背景のディレクトリ列挙も新規接続しない。接続失敗後は30秒の間隔を設け、未使用中の自動再試行は行わない。接続と通信には既存の有限timeoutを使う。

初回ホスト鍵の自動承認を廃止した。Finder要求で鍵確認が必要になれば接続設定を開き、fingerprintをユーザーが確認する。変更鍵にも同じ明示確認が必要。認証失敗時も設定画面へ誘導する。

### 同期とデータ保護

オンデマンドSessionは定期走査を開始せず、要求されたフォルダだけを更新する。バックグラウンドの全件同期と古いアップロードの自動清掃は行わない。

競合は`cannotSynchronize`を返し、リモートの元ファイルとFile Providerのローカル編集を保持する。`.sshadow/trash`へ自動移動しない。明示的なアップロードだけが同じ親フォルダに`.tailmount-upload-UUID`を一時作成する。成功時にrenameし、失敗・キャンセル時にその一時ファイルだけを清掃する。通信断で清掃できない場合は一時ファイルが残り得るが、後から無差別に削除しない。

非空のpackageディレクトリを安全に置換できない場合も競合エラーにする。名前変更・移動では既存の宛先を置換しない。Trash同期を無効化し、明示的な削除は既存の削除APIで行う。ドメインをユーザーが無効化する場合は`preserveDirtyUserData`で未転送データを保存する。

### UI

Tailscale状態、端末一覧、Refresh Devices、Disconnect All、Settingsをメニューに追加した。設定にはデフォルトSSHユーザー名、CLIパス、接続timeout、既存のログイン時起動設定を用意する。定期走査・無限再接続に関する設定項目は表示しない。

## テスト結果

- Xcode UnitTests: **747成功、1スキップ、失敗0**。parameterized test展開後は790 run成功。
- 新規テスト: 登録時のSSH未接続、同時要求の接続共有、アイドル切断と次回再接続、転送中の保持、未使用時に再試行しないこと、競合時の両方の内容の保持、一時アップロード清掃、自動登録時の未承認鍵・無効化設定保持。
- ホスト鍵確認のテストは新しい明示承認仕様に合わせた。多数の接続が並ぶテスト環境の一時的な切断には既存の有限リトライhelperを利用する。
- スキップは`PackageExtensionsTests.matchesSystemAllowlist`のみ。このmacOSに参照先の非公開システムファイルがないため、存在するOSでのみ実行する。
- 検出用Swift package: **27成功**（同じXcode環境で確認済み）。

結果ファイルは`/private/tmp/tailmount-ondemand-tests5.xcresult`。署名ビルドログは`/private/tmp/tailmount-ondemand-signed-verified.log`、実機ログは`/private/tmp/tailmount-finder.log`。いずれも一時ファイルで、リポジトリには含めない。

```sh
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
./ci_scripts/start_test_server.sh
xcodebuild test -project SSHadow.xcodeproj -scheme SSHadow -testPlan UnitTests \
  -destination 'platform=macOS,arch=arm64' CODE_SIGN_IDENTITY=- \
  CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=YES \
  CODE_SIGN_ENTITLEMENTS= CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO
./ci_scripts/stop_test_server.sh
swift test
```

ユニットテスト用のsshdは127.0.0.1 / ::1だけで待ち受け、検証鍵だけを受け付ける。upstream E2Eにはfileproviderd全体の再起動や設定変更があるため、今回の実機検証ではそれらを一括実行していない。

## 残る範囲

- 実際のTailscale SSHアカウントでの認証・SFTP検証。初回利用時に端末の正しいユーザー名・ホスト鍵確認が必要。
- Tailnetから消えた端末の自動解除。現在は削除候補として記録し、未転送データを保護するため登録を保持する。
- 再ログイン・長時間のスリープ復帰、転送途中のネットワーク遮断を含む長時間E2E。
- SSH config / SSH agentの再利用、配布用署名・notarization。
