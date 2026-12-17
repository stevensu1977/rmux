# Changelog

## [0.1.1] - 2026-12-18

### Added

- Native Ghostty copy on selection: drag to select text and release to copy it to the macOS clipboard.
- Double-click to select and copy a word; triple-click to select and copy a line.
- Hold Shift to select terminal text when tmux or another application captures the mouse.
- Native clipboard integration checks in the macOS build workflow.

### Fixed

- Terminal tabs now start above the main workspace. The area above the sidebar is reserved for the RMux logo and title.
- Tab placement follows the sidebar divider when it is resized.
- The active tab stays visible as the available tab width changes, with space reserved for toolbar actions in narrow windows.
- Command-C uses Ghostty's native clipboard action.

### Security

- Remote OSC 52 clipboard reads and writes are explicitly disabled. Local selection copying and Command-C / Command-V remain available.

[0.1.1]: https://github.com/stevensu1977/rmux/compare/v0.1.0...v0.1.1
