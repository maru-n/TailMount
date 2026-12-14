# TailMount — Software Specification v0.3

## 1. Overview

Tailscaleネットワーク上のSSH/SFTP対応デバイスを自動検出し、macOS Finderのサイドバーから直接アクセスできるようにする軽量なメニューバー常駐アプリケーション。

Finder標準のネットワークストレージ接続に近いUXを提供する。

クラウド同期ソフトではなく、リモートファイルシステムへのオンデマンドアクセスを目的とする。

## 2. Base Project

ゼロから実装せず、以下のOSSをフォークして開発する。

- Project: SSHadow
- Repository: [https://github.com/kosolabs/sshadow](https://github.com/kosolabs/sshadow)
- License: MIT
- Base version: v1.7.0以降
- Language: Swift / SwiftUI
- SSH backend: SwiftRussh / russh
- Minimum OS: macOS 15

v1.7.0ではTailscale SSH認証が追加されている。

既存の実装、テスト、ライセンスを可能な限り維持する。フォーク時点のcommit hashを記録すること。

既存のSSHadowと同時にインストールできるよう、Bundle ID、App Group、Keychain関連識別子、URL scheme等を適切に変更する。

## 3. Design Principles

- Simple
- Native macOS
- Automatic device discovery
- On-demand connection
- No full synchronization
- No additional server-side software
- Reuse existing implementations

独自ファイルブラウザは実装しない。

## 4. Device Discovery

Tailscale CLIを利用する。

`tailscale status --json`

macOS GUIアプリから実行する場合は `TAILSCALE_BE_CLI=1` を指定する。

CLIの探索先：

- /usr/local/bin/tailscale
- /opt/homebrew/bin/tailscale
- /Applications/Tailscale.app/Contents/MacOS/Tailscale
- ユーザー指定パス

### Discovery behavior

- 起動時および60秒間隔でデバイス一覧を取得する。
- 自分自身を除外する。
- Tailscaleの安定したデバイスIDを識別子として利用する。
- MagicDNS名、IPアドレス、オンライン状態を取得する。
- 原則TCPポート22への短時間の接続確認でSSH対応候補を判定する。
- 接続確認にはタイムアウトと並列数の上限を設ける。
- SSH認証は自動検出時には実施しない。
- SSHポートは個別に変更可能とする。
- 初回のSFTP接続時に実際の利用可否を確認する。
- SSH対応候補をFinderに自動登録する。
- 一度検出したデバイスは一時的にオフラインになっても登録を維持する。
- Tailnetから削除されたデバイスは、未転送データがないことを確認して登録解除する。
- Tailscale切断時やCLIエラー時に全デバイスを削除しない。
- JSON形式の変更や未知のフィールドに対して堅牢に実装する。

Tailscale API keyは不要とする。

## 5. Finder Integration

SSHadowのApple File Provider Framework実装を再利用する。

- NSFileProviderDomainを1つ登録し、Finderの「場所」にTailMountを表示する。
- TailMount直下に各デバイスをフォルダとして表示する（2026-12-14の追加要件）。
- デバイスフォルダの表示名はデバイス名とする。
- 各デバイスのSSH接続・設定・キャッシュは独立して管理する。
- デバイスIDと既存の接続プロファイルUUIDとの対応を永続化する。
- マウント開始位置はデフォルトでリモートユーザーのホームディレクトリとする。
- `/` 等の任意パスを開始位置に設定できる。
- SSH接続を切断してもFinderドメインを維持する。

ドメイン登録とSSHセッションの確立を分離すること。

Finderの非公開API、macFUSE、カーネル拡張は利用しない。

## 6. Protocol and Authentication

ファイル操作にはSFTPのみを使用する。

対応する認証方式：

- Tailscale SSH
- SSH private key
- SSH password

SSHadowの既存認証実装を優先して利用する。

Tailscale SSHの場合は既存のAuthMethod.noneを使用する。Tailscaleのアクセス制御や追加認証を回避しない。

認証方法とユーザー名は初回接続時に設定可能とし、その後は記憶する。

グローバルなデフォルトSSHユーザー名とデバイス別の上書き設定を持つ。

SSH configおよびSSH agentの再利用については調査し、容易に実現可能であれば追加する。MVPの必須要件とはしない。

認証情報は既存のKeychain機構で管理する。初回のホスト鍵はユーザーに確認し、変更されたホスト鍵は自動承認しない。

## 7. Connection Lifecycle

アプリの常駐とSSHの常時接続を区別する。

状態：

- Discovered
- Disconnected
- Connecting
- Connected
- Unavailable
- Authentication required

### Behavior

- アプリ起動時にはSSHセッションを確立しない。
- Finderから実際のファイル要求を受け取った時点でSSH接続する。
- 初回のみ必要に応じて認証設定を表示する。
- 同一デバイスへの接続は再利用する。
- 同時要求による重複接続を防ぐ。
- 転送中のセッションは維持する。
- 5分間アクセスがなければ自動切断する。
- アイドル切断後もFinderドメインは維持する。
- 次回アクセス時に再接続する。
- オフラインの場合は有限のタイムアウトでエラーを返す。
- 未使用デバイスに対する無限の再接続処理は禁止する。

macOSによるバックグラウンドのFile Provider要求は許容する。ただし、これによって全デバイスへの恒常的なSSH接続が発生しないようにする。

## 8. File Operations

SSHadowの既存実装を再利用し、Finderから以下の操作を可能にする。

- ディレクトリ閲覧
- ファイル閲覧
- ダウンロード
- アップロード
- ディレクトリ作成
- 名前変更
- 移動
- 削除

リモートユーザーのアクセス権限を尊重する。

## 9. Cache and Synchronization

SSHadowのキャッシュ・ファイルバージョン管理機構は維持する。

ただし、以下の変更を行う。

- 定期的なリモートディレクトリ走査をデフォルトで停止する。
- 定期的な全件同期を行わない。
- ディレクトリ一覧はアクセス時に更新する。
- ファイル内容は要求時のみ取得する。
- macOS標準のキャッシュを許容する。
- ユーザーのファイル操作に伴うアップロード処理は維持する。
- 未アップロードの変更は破棄しない。
- ファイル競合時の自動的なリモートファイル移動・上書きを禁止する。
- `.sshadow/trash` 等の管理用ファイルやディレクトリを自動生成しない。
- 競合時はエラーまたはユーザー確認により処理し、双方の内容を保持する。

ユーザーによる明示的なファイル操作以外でリモートファイルを変更しないこと。

## 10. Menu Bar UI

既存のSSHadow UIを簡素化する。

メニュー項目：

- Tailscale status
- Devices
- Refresh devices
- Disconnect all
- Settings
- Launch at login
- Quit

デバイスごとに接続状態と認証エラーを表示する。

通常は設定画面を開く必要がなく、Finderだけで操作できること。

## 11. Implementation Map

既存コードを調査し、以下を中心に改修する。

### New components

- TailscaleDiscovery.swift

  - Tailscale CLI実行
  - JSON解析
  - デバイス一覧管理

- TailscaleDeviceRegistry.swift

  - デバイスと接続プロファイルの対応管理
  - 自動登録・更新・除外

### Existing components to modify

- CoreKit/ConnectionConfigModel.swift

  - Tailscaleデバイスとの関連付け
  - 自動生成プロファイル
  - 認証設定

- CoreKit/DomainRegistry.swift

  - SSH未接続状態でのドメイン登録

- CoreKit/SessionSupervisor.swift

  - Lazy connection
  - Idle disconnection
  - Bounded reconnection

- CoreKit/Session.swift

  - アクセス時の更新
  - 自動同期の抑制
  - 安全な競合処理

- CoreKit/PollSchedule.swift

  - バックグラウンドポーリングの無効化

- ExtensionKit/

  - ファイル要求に応じた接続開始
  - 既存のFile Provider実装を極力維持

- SSHadow/

  - メニューバーUI
  - 自動検出された接続設定の管理

既存のXPC、SFTP、Keychain、ファイル転送機構は可能な限り再利用する。

## 12. Implementation Phases

### Phase 0 — Feasibility test

最初にSSHadowを変更せずにビルドし、実機で動作を確認する。

- 通常のSSH/SFTP接続
- Tailscale SSH接続
- Finderでの読み書き
- 接続を切断した状態でのドメイン維持
- App Sandbox内からのTailscale CLI実行
- File Provider要求を契機とした遅延接続

特に、SSH未接続のドメインからファイル要求を受信できるかを検証する。

実現困難な場合は原因と代替案を報告し、大規模な書き直しを勝手に開始しない。

### Phase 1 — Device discovery

Tailscaleデバイスの自動検出と接続プロファイルの自動生成を実装する。

### Phase 2 — On-demand access

Finderドメイン登録とSSH接続を分離し、オンデマンド接続とアイドル切断を実装する。

### Phase 3 — Simplification and safety

ポーリングの停止、競合処理の変更、不要なUIの削減、自動起動設定を実装する。

### Phase 4 — Testing

既存のユニットテストとE2Eテストを利用し、追加機能のテストを行う。

## 13. Acceptance Criteria

- [ ] メニューバーに常駐する。
- [ ] Macのログイン時に自動起動する。
- [ ] Tailscaleデバイスを自動検出する。
- [ ] SSH対応候補がFinderに自動表示される。
- [ ] 起動時に全デバイスへSSH接続しない。
- [ ] Finderからのアクセス時に接続する。
- [ ] 双方向にファイルをコピーできる。
- [ ] 新しいデバイスが自動追加される。
- [ ] 一時的なオフラインでデバイス一覧が消えない。
- [ ] アイドル時にSSH接続が切断される。
- [ ] 全件同期や定期的なディレクトリ走査が発生しない。
- [ ] 競合・切断時にデータが消失しない。
- [ ] サーバー側に専用ソフトを必要としない。

## 14. Non-Goals

- FTP / SMB / WebDAV対応
- 独自ファイルブラウザ
- クラウド同期
- VPN機能
- 独自認証機構
- macOS以外への対応
- 初期段階でのApp Store配布
- 不必要な既存コードの全面リファクタリング

## 15. References

SSHadow:\
[https://github.com/kosolabs/sshadow](https://github.com/kosolabs/sshadow)

Tailscale SSH implementation:\
[https://github.com/kosolabs/sshadow/pull/538](https://github.com/kosolabs/sshadow/pull/538)

Connection pause:\
[https://github.com/kosolabs/sshadow/pull/290](https://github.com/kosolabs/sshadow/pull/290)

Polling mechanism:\
[https://github.com/kosolabs/sshadow/pull/308](https://github.com/kosolabs/sshadow/pull/308)

Conflict handling:\
[https://github.com/kosolabs/sshadow/pull/501](https://github.com/kosolabs/sshadow/pull/501)

Tailscale CLI:\
[https://tailscale.com/docs/reference/tailscale-cli](https://tailscale.com/docs/reference/tailscale-cli)

Tailscale SSH:\
[https://tailscale.com/docs/features/tailscale-ssh](https://tailscale.com/docs/features/tailscale-ssh)
