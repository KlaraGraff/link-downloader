---
paths:
  - "app/**/*ui*.py"
  - "app/gui.py"
  - "app/history*.py"
  - "app/*dialog*.py"
  - "app/sidebar.py"
  - "app/theme.py"
  - "app/widgets.py"
  - "app/task_*.py"
  - "apple/macos/**"
  - "ios/LinkDownloader/**"
  - "ios/ShareExtension/**"
---
# UI changes

1. After self-tests pass, take screenshots with fixed window size, data, language and light or dark mode, on a simulator or VM. Batch them.
2. Run the `ui-check` agent against the approved mockups, on only the 2–3 most changed screens per batch.
3. Fix, capture and check again, then send to review. Put the mockups, screenshots and difference table in the PR (no personal data in them).
4. Still screenshots cannot verify animation, gestures, scrolling or focus. Use frame sequences, UI tests or a real device.
