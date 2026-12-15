#!/bin/zsh
# Unit tests for the radio metadata source client (Shared/RadioMetadata,
# docs/RadioMetadataSource.md): the wire format, the settings object, the
# timing rules, and the engine driven against an in-memory service with a
# controllable clock. The repo has no unit-test target (AerioTVUITests is
# UI-only), so these compile the shipping sources directly with swiftc and
# run on macOS.
set -e
cd "$(dirname "$0")"
SRC=../../Shared/RadioMetadata
OUT=$(mktemp -d)
xcrun swiftc -swift-version 6 -O -o "$OUT/radio_metadata_tests" \
    main.swift \
    ../../Networking/RedirectAuthPolicy.swift \
    "$SRC/RadioMetadataWire.swift" \
    "$SRC/RadioMetadataSettings.swift" \
    "$SRC/RadioMetadataTransport.swift" \
    "$SRC/RadioMetadataEngine.swift"
"$OUT/radio_metadata_tests"
