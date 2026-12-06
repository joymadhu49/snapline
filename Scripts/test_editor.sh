#!/bin/bash
# Editor checks that need no screen and no permissions: redaction carries
# nothing of what it covers, the canvas matches the exported file, the mouse
# does what it should, and a mouse move stays cheap. Images land in
# build/Tests/out for a look.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/Tests
swiftc -O -parse-as-library \
    Sources/Editor/EditorModel.swift \
    Sources/Editor/EditorRenderer.swift \
    Sources/Editor/EditorCanvas.swift \
    Tests/EditorChecks.swift \
    -o build/Tests/EditorCanvasTest
exec build/Tests/EditorCanvasTest
