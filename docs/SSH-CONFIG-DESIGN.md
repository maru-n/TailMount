# Existing SSH configuration: design proposal

Status: design only, 2026-12-14. This is separate from the shipped Finder and icon fixes. It does not enable new authentication paths or approve remote host keys.

## Recommendation

Offer **Use existing SSH configuration** as the primary connection mode, with explicit per-device manual settings retained. Reference the user's files rather than copying a snapshot of all keys into the app. Keep Tailscale discovery, SSH configuration resolution, host identity verification and file operations separate.

For full compatibility, prefer an **OpenSSH transport backend**. Retain the current SwiftRussh backend for explicitly configured connections. First run a small signed-app feasibility probe for filesystem access, agent access and SFTP over a child process; do not promise full compatibility before that passes.

A limited resolver over SwiftRussh is a smaller interim option, but it must declare unsupported features and stop with a useful error. It must not quietly ignore ProxyCommand, ProxyJump, certificates or agent-only identities and fall back to unauthenticated access.

## Why this matters

A discovered Tailnet name and an SSH `Host` alias are different identities. `ssh short-name` can select a different user, port and key from `ssh existing-alias`. Matching only the device display name is insufficient. Several aliases can also point to the same public hostname with different ports, including forwarded connections to different machines. Never merge those profiles based on hostname alone.

The current implementation defaults new devices to the Mac username and the `.none` authentication method. Its SwiftRussh API exposes none, password and private-key authentication, but not ssh-agent or OpenSSH configuration evaluation. `Session` currently holds concrete `SSHClient` and `SFTPClient` values, so a transport abstraction is needed for a second backend.

## Options

| Approach | Benefit | Cost / boundary |
| --- | --- | --- |
| Select a key manually | Smallest change; current backend already supports it | Duplicates user/port/key choices and misses config rules and agents |
| Import config once | Easy initial setup | Copied settings drift when config or keys change; not recommended as the default |
| Resolve config, use SwiftRussh | Preserves the existing SFTP implementation | Agent bridge work and a clearly bounded compatibility subset are necessary |
| OpenSSH transport + structured SFTP | Best fit for existing aliases, includes, agents, certificates and jump hosts | Child-process lifecycle, sandbox access, authentication UI and SFTP stream integration need implementation |
| Tailscale SSH only | Avoids local key management for servers already configured for it | Requires server-side Tailscale SSH setup and policy; cannot replace ordinary SSH for every device |

Using an agent is an authentication mechanism within either backend, not an alternative to reading config. It can sign without giving the private key to TailMount, but no identities may currently be loaded, and GUI-process agent access must be verified separately.

## Proposed structure

```mermaid
flowchart LR
    D[Tailscale discovery] --> B[Device and SSH alias binding]
    C[SSH config reference] --> R[Connection resolver]
    B --> R
    O[Per-device overrides] --> R
    R --> T[Transport selection]
    T --> S[OpenSSH backend]
    T --> N[SwiftRussh backend]
    S --> F[Structured SFTP interface]
    N --> F
    F --> P[Existing Session and File Provider]
```

- `DeviceBinding`: stable Tailnet device ID, profile UUID and an explicit SSH alias. Display name remains independent.
- `ConnectionResolver`: returns an immutable resolved connection with endpoint, user, identities, host-key identity and backend requirements. Exposes the source of each setting to the UI.
- `HostKeyPolicy`: consumes known_hosts semantics, including hashed names, alternate ports, HostKeyAlias, certificate authorities and revocation. Existing matching trust is reused; an unknown key requires confirmation; a changed or revoked key stops the connection.
- `RemoteFileSystem` / `SFTPTransport`: typed list/stat/read/write/rename/remove operations plus progress, cancellation and close. File Provider IDs, conflict handling and lazy connection policy stay above this boundary.
- Credentials remain backend-owned. Config stores references and bookmarks, not plaintext private-key copies or passwords. No secrets cross into the Finder extension.

Explicit TailMount overrides take precedence; otherwise use the selected SSH configuration and then defaults. For configuration semantics, preserve OpenSSH's first-value rules and the cumulative behavior of IdentityFile instead of applying a generic last-value-wins parser.

Keep alias, effective endpoint and host-key identity distinct. If a selected alias resolves outside the discovered Tailnet device, surface that discrepancy and require an explicit binding choice. Do not silently replace HostName with a Tailnet IP, change ports, trust a similarly named host, or broaden automatic discovery to all SSH hosts.

## OpenSSH integration

OpenSSH `ssh -G` evaluates Host/Match and prints effective configuration. It is useful for diagnostics and previews, but it is **not guaranteed side-effect-free**: `Match exec` can run local commands. Do not invoke it for every device during discovery or every 60 seconds. Evaluate selected configurations during explicit setup or a requested connection, and bound runtime/output.

Run the SFTP subsystem over a persistent child-process stream (`ssh -s … sftp`) and retain structured binary SFTP operations. Do not parse human-readable `ls` or interactive `sftp` output. The existing Rust SFTP layer is a candidate for stream adaptation, but the current Swift wrapper binds it to a Russh session and cannot consume an arbitrary OpenSSH pipe as-is.

For the file-access process:

- Use a fixed executable and argument array, without constructing a shell command.
- Disable inherited forwarding, X11, local commands and interactive remote commands; SFTP is the requested subsystem.
- Keep the process independent of the user's ControlMaster sockets (`ControlPath=none`, no persistent shared master), so TailMount can close its own connection after 300 seconds without affecting terminal sessions.
- Preserve intended ProxyJump / ProxyCommand behavior only in this explicitly selected SSH mode. Avoid executing such settings during discovery.
- Use noninteractive failure for background requests, with an explicit UI-assisted authentication flow when needed. Never silently accept keys, loosen StrictHostKeyChecking, or loop on an unreadable key/passphrase prompt.
- Cancel pending work and terminate only the app-owned process group. Report config, identity, authentication, network and SFTP failures separately.

## macOS permissions

The app is sandboxed. Reading ~/.ssh requires a user-selected folder or file and a saved security-scoped bookmark. Files referenced by Include or IdentityFile outside that grant need their own access. Prefer read-only grants for existing configuration and keys; do not modify ~/.ssh merely to make TailMount work.

Starting `/usr/bin/ssh` does not remove sandbox restrictions. A Process child inherits the parent's sandbox, and the correct transfer of dynamic file access must be proven in the signed app. Verify agent socket access from the actual GUI process. If the required capabilities cannot be supported cleanly, assess a separately scoped XPC helper and distribution implications before broadening entitlements. Do not disable sandboxing as a shortcut.

The app may keep separately approved new host keys in its own known_hosts store, alongside read-only system/user stores. Revocation or conflicting trust must not be bypassed by the supplemental store.

## Delivery sequence

1. Signed-app feasibility probe: user-selected config directory, external Include, encrypted key, agent socket and `ssh -s sftp` stream; no changes to real remote files.
2. Add alias binding and read-only resolved-settings preview. Clearly show which user, endpoint and identity will be used and which settings need additional access.
3. Introduce the typed transport boundary and OpenSSH backend. Reuse existing File Provider, conflict and lifecycle logic.
4. Exercise each backend with local test servers: read/write, interruption, concurrent requests, idle close and reconnection. Add unknown/changed/revoked key cases, wrong user, encrypted key, agent-only auth, jump hosts and external includes.
5. Enable the new mode by explicit selection. Existing manually configured profiles keep their current backend. Do not silently switch transports after a failed connection.

## References

- [OpenSSH ssh_config](https://man.openbsd.org/ssh_config): matching, precedence, IdentityFile, Include, Match exec and host-key settings.
- [OpenSSH ssh](https://man.openbsd.org/ssh): effective configuration and subsystem invocation.
- [Apple: accessing files from App Sandbox](https://developer.apple.com/documentation/security/accessing-files-from-the-macos-app-sandbox): security-scoped file access.
- [Apple: Process](https://developer.apple.com/documentation/foundation/process): child-process sandbox inheritance.
- [Russh authentication API](https://docs.rs/russh/latest/russh/client/struct.Handle.html): agent-backed signing exists in Russh; exposing it in the pinned Swift wrapper remains separate work.
