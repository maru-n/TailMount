# Upstream provenance

- Repository: https://github.com/kosolabs/sshadow
- Base tag: `v1.7.0`
- Base commit: `d9b1d119388746a4fc35aea2ed273ac63c9834f0`
- Imported: 2026-12-12 (Asia/Tokyo)
- License: MIT; original [LICENSE](LICENSE) retained unchanged.
- Original remote: `upstream`.
- TailMount public repository: https://github.com/maru-n/TailMount (`origin`).
- Original project, scheme, framework names, source directories, and tests are retained.

## Runtime identity

| Item | TailMount |
| --- | --- |
| App product | `TailMount.app` |
| Bundle ID | `app.tailmount.TailMount` |
| File Provider extension | `app.tailmount.TailMount.Extension` |
| App Group / Keychain access group | `group.app.tailmount.TailMount` |
| Keychain service | App Bundle ID, resolved by existing `Keychain` implementation |
| XPC File Provider service | `group.app.tailmount.TailMount.Extension` |
| Distributed notifications | `app.tailmount.TailMount.*` |
| URL schemes | None declared by the base project |

These are development identifiers. Configure the corresponding identifiers and
App Group for the signing team before installing the app. Side-by-side runtime
verification with SSHadow is still pending. Source names such as `SSHadow` remain to reduce structural churn. The application
and menu bar icons are new TailMount assets; see [icon design notes](docs/ICONS.md).
