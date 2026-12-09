# GhosttyTerminal (Nib fork)

The terminal drawer in Nib. A trimmed fork of [oesoll/GhosttyTerminal](https://github.com/oesoll/GhosttyTerminal) v0.2.3 (MIT):
an `NSView` that hosts [libghostty](https://github.com/ghostty-org/ghostty), Ghostty's engine, drawing with Metal inside the app process.

Changes from upstream:

- `GhosttyTheme.extraConfig`: extra Ghostty config lines (Nib sets the font from its settings).
- Rendering also stops while the window is not visible (occluded or ordered out), not only when the view is detached.
- `onFocusChange`: reports when the terminal takes or gives up the keyboard.
- A drop of files or text also gives the terminal the keyboard.
- `GhosttyLinkOpener.openFile`: the host opens clicked local files first; a path cut by a line break is completed when one file matches.
- ⌘V: copied files paste as their escaped paths; with no text on the clipboard (an image) the host's `onPasteWithoutText` decides.
- Block cursor by default.
- User-facing strings are English and looked up in the host app's Localizable.strings (upstream's were Korean).
- `GhosttySessionStage` and the tests are left out.

The engine is the prebuilt `GhosttyKit.xcframework` from upstream release v0.1.0 (Ghostty commit `ae0dc1b` plus upstream's patches).
Third-party licences in the engine are listed in [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md); GNU libintl (LGPL-2.1-or-later)
is linked statically and can be replaced and relinked.
