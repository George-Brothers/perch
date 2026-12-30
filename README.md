<img src="Perch/Assets.xcassets/AppIcon.appiconset/icon-1024.png" width="96" height="96" alt="Perch icon">

# Perch

A light menu bar manager for macOS. Perch hides the menu bar icons you don't need and brings them back with one click, without slowing your Mac down.

> Early development, for macOS 26 (Tahoe). See [docs/FEATURES.md](docs/FEATURES.md) for what's built.

<img src="docs/screenshots/arrange.png" width="720" alt="Arrange: one strip, hidden icons dimmed left of the line, the menu bar to the right">

## What it does

- **Click empty menu bar space for Perch's bar.** Every icon that's hidden or doesn't fit drops down in a small dark bar under the menu bar, easy to see over any window. Click one and its menu opens right there, like any menu, with Perch's bar still showing. Nothing moves in the menu bar (if an app's menu can't be copied, Perch shows its icons for a moment instead). Perch adds nothing to your bar unless you want it to: a thin line or an icon are options in Settings.
- **Put every icon where you want it.** Arrange shows your menu bar as one strip: hidden icons dimmed left of a line, the menu bar's icons to its right, in order. Drag an icon anywhere, or drag the line, and Perch moves the real icons. Order is priority: when the bar is full, icons on the left wait in Hidden until there's room. Arrange opens under the menu bar, or over it if you prefer (Settings).
- **Fits your screen.** On a laptop, icons that would land behind the notch go to Perch's bar instead, in your order. When a Live Activity shows up or grows, Perch makes room right away by moving the leftmost icon to Perch's bar. macOS places Live Activities itself, so Arrange shows them pinned at the left end.
- **Exact pictures (optional).** Perch's bar shows app icons, or with Screen Recording (in Settings), the icons exactly as they look.
- **Spotlight.** Every menu bar icon (except Live Activities) shows up in Spotlight. Type its name and press Return to open its menu, even when it's hidden.
- **Shortcuts.** Show Hidden Icons, Arrange Menu Bar and Open Menu Bar Icon actions.
- **Tighter spacing.** A slider fits more icons in the same bar.
- **Launch at login.**

Perch uses about 25 MB of memory and no CPU while idle. It reacts to events and never polls. It needs Accessibility to see and open icons; Screen Recording only for exact pictures.

## Using it

- **Click** empty menu bar space (or Perch's line or icon): Perch's bar.
- **Right-click** empty menu bar space: Arrange. Drag icons, or the line, to reorder and hide them. Its gear opens Settings; right-click it for Settings and Quit.
- **Spotlight**: "Arrange Menu Bar" opens Arrange too.
- **⌘Space**, then an icon's name: open that icon's menu.

On first launch, a short setup walks you through Accessibility and a few choices. Everything else is in the Guide (Settings → Guide), where you can jump to any topic.

<img src="docs/screenshots/perch-bar.png" width="720" alt="Perch's bar: hidden icons in a small dark bar under the menu bar, on a light and a dark page">

<img src="docs/screenshots/arrange-over.png" width="720" alt="Arrange over the menu bar">

<img src="docs/screenshots/setup.png" width="360" alt="Setup's welcome step"> <img src="docs/screenshots/guide.png" width="430" alt="The Guide's About Perch topic">

## Build

Requires macOS 26 and Xcode 26. There's no download yet: build it from source.

```sh
./scripts/make-signing-cert.sh  # optional, once: keeps Accessibility across rebuilds
./scripts/build.sh              # builds build/Perch.app
./scripts/build.sh --install    # also copies it to /Applications and opens it
```

To run the tests, which never touch your menu bar: `xcodebuild test -project Perch.xcodeproj -scheme Perch`.

Or open `Perch.xcodeproj` and press Run. Without the signing certificate, builds are ad-hoc signed and macOS asks for Accessibility again after each rebuild.

If macOS won't open a copy of Perch built on another Mac, open System Settings → Privacy & Security and click Open Anyway.

## How it works

macOS has no API for hiding another app's menu bar icon. Perch adds a divider item and, when hiding, stretches it thousands of points wide. Everything to its left is pushed off the screen. Shrinking the divider brings them back.

Perch moves icons the way macOS does, with a ⌘-drag, but it addresses the drag to the icon's own window. Nothing under your pointer gets clicked, and the pointer doesn't move. If you click while an icon is moving, your click waits a few hundredths of a second and then goes through. A move usually takes under a second, most of it macOS sliding the other icons over, and works for every app's icons. macOS saves the new order itself, and nothing restarts. If an icon doesn't land, Perch tries again, and tells you in Arrange if it still can't.

Accessibility tells Perch where each icon is. A hidden icon sits off screen. When you point at it in Perch's bar, Perch reads its menu without opening it, then shows the same items as its own menu when you press; picking one presses the real item. A few apps only make their menu when clicked, so Perch clicks those off screen first. A panel is moved under Perch's bar. If a menu can't be copied or moved (OneDrive's), the icon comes into the menu bar until you close its menu.

## License

MIT. See [LICENSE](LICENSE).
