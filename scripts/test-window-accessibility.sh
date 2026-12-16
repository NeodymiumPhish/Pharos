#!/bin/bash
# Standalone test runner for PharosApplication / TabGroupAccessibilityWindow:
# verifies one persistent AXWindow per NSWindowTabGroup across tab creation,
# switching, geometry/action forwarding, tear-off, merge, and closing.
set -euo pipefail
cd "$(dirname "$0")/.."
swiftc -swift-version 5 -o /tmp/pharos-window-accessibility-tests \
  Pharos/Windows/MainWindow.swift \
  Pharos/App/PharosApplication.swift \
  PharosTests/WindowAccessibilityTests.swift \
  PharosTests/main.swift
/tmp/pharos-window-accessibility-tests
