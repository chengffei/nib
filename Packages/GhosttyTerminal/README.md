# GhosttyTerminal (Nib fork)

The terminal drawer in Nib. A trimmed fork of [oesoll/GhosttyTerminal](https://github.com/oesoll/GhosttyTerminal) v0.2.3 (MIT):
an `NSView` that hosts [libghostty](https://github.com/ghostty-org/ghostty), Ghostty's engine, drawing with Metal inside the app process.

Changes from upstream:

- `GhosttyTheme.extraConfig`: extra Ghostty config lines (Nib sets the font from its settings).
- Rendering also stops while the window is not visible (occluded or ordered out), not only when the view is detached.
- `onFocusChange`: reports when the terminal takes or gives up the keyboard.
- A drop of files or text also gives the terminal the keyboard.
- `GhosttyLinkOpener.openFile`: the host opens clicked local files first; a path cut by a line break is completed when one file matches.
- Files dropped or pasted into a terminal are remembered: ⌘-click on their escaped path (cut at the first backslash by the link finder) opens them.
- ⌘V: copied files paste as their escaped paths; with no text on the clipboard (an image) the host's `onPasteWithoutText` decides.
- `onPlainClick`: the host sees the text around a plain click first and may act on it, whether or not the program takes the mouse; a drag still selects or reaches the program.
- `hasStarted`: whether the program was launched yet (with `startWhenSized`, not before the view is first shown).
- Block cursor by default.
- A new surface starts in the host's theme: the app config is set to it before the surface is created, so the first frame never shows the fallback colours.
- Size changes in quick succession reach the PTY once they settle (0.12 s, or at the end of a live resize), so full-screen programs redraw once per drag.
- User-facing strings are English and looked up in the host app's Localizable.strings (upstream's were Korean).
- `GhosttySessionStage` and the tests are left out.

The engine is the prebuilt `GhosttyKit.xcframework` from upstream release v0.1.0 (Ghostty commit `ae0dc1b` plus upstream's patches).
Third-party licences in the engine are listed in [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md); GNU libintl (LGPL-2.1-or-later)
is linked statically and can be replaced and relinked.
