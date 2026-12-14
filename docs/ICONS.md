# TailMount icons

The previous app and menu icons were inherited from SSHadow. These replacements were created for TailMount on 2026-12-14.

- App: `TailMount.icon/Assets/TailMount.png`, generated with the built-in image generation tool, composed and masked by Xcode Icon Composer.
- Menu: `SSHadow/Assets.xcassets/tailmount.drive.imageset/tailmount.drive.svg`, a native vector template. macOS controls light/dark tint; inactive nodes use reduced alpha.
- Finder sidebar: `Extension/Assets.xcassets/TailMountSidebar.symbolset`, a custom SF Symbol bundled with the File Provider extension and selected by `CFBundleIcons.CFBundlePrimaryIcon.CFBundleSymbolName`. Its Regular S/M/L variants use filled outlines; the four highlighted nodes are larger so the motif survives monochrome rendering.
- Motif: a compact drive with nine nodes. The middle row and bottom-center node are highlighted, as requested. The artwork is an independent TailMount icon, inspired by the Tailscale dot motif.

![Compiled app icon](assets/tailmount-app-icon.png)

![Compiled menu asset, light and dark](assets/tailmount-menu-preview.png)

![Compiled Finder symbol at 16, 24 and 36 points, light and dark](assets/tailmount-sidebar-preview.png)

The sidebar symbol was checked in the signed build as an `NSSymbolImageRep`, then in Finder on macOS 26.5.2. Finder retained the previous icon after replacing the app; relaunching Finder refreshed it without removing or recreating the File Provider domain. The app and extension build numbers were advanced together to 2.

## Final image prompt

Create a refined macOS icon showing a pearl-white/silver external SSD with a navy front lip and turquoise status LED. Center a 3×3 node grid on the drive: highlight the middle-left, middle-center, middle-right and bottom-center in turquoise; keep the other five nodes blue-grey. Use a midnight-teal gradient edge to edge, smooth silhouette, restrained dimensional shading, no text, no border, no pre-rounded outer corners; macOS applies the mask.

The source was generated with the built-in tool, then visually checked in Xcode's compiled icon. The menu artwork was independently drawn for 18-point legibility and checked using the compiled asset on light and dark backgrounds.
