# Third-party software

AppProxy project source is offered under GPL-3.0; see LICENSE. No warranty.

## Mihomo

Unmodified official executable, MetaCubeX/mihomo v1.19.33, darwin arm64.
GPL-3.0, bundled license in the .app. Source: https://github.com/MetaCubeX/mihomo/tree/v1.19.33
Release: https://github.com/MetaCubeX/mihomo/releases/tag/v1.19.33
Pinned archive and binary digests: scripts/fetch-core.py and CoreVerifier.swift.

The binary is invoked as a separate process; no proxy protocol implementation is copied into AppProxy.
The DMG provides AppProxy source/build materials and the official Mihomo source archive in its Source folder. The upstream source includes the pinned Go module inventory and available license notices; dependency versions are recorded in go.mod / go.sum. Preserve equivalent source access and applicable dependency licenses when redistributing. A dependency inventory is not a substitute for license notices.

## Yams 6.2.2 and LibYAML

Yams: https://github.com/jpsim/Yams/tree/6.2.2 — MIT, Vendor/Yams/LICENSE.
LibYAML: included by Yams — MIT, Resources/LibYAML-LICENSE.txt (https://github.com/yaml/libyaml/blob/0.2.5/License).
Vendored from the official jpsim/Yams tag archive. The only upstream manifest changes expose the existing CYaml target as a product, allowing a bounded event preflight before Yams creates a recursive object graph. Library source unchanged.
The complete vendor tree and licenses are provided locally.

## Apple frameworks

AppKit, SwiftUI, Foundation, Security, CryptoKit, Network and ServiceManagement are system frameworks, not redistributed. Tests use the system libcurl solely for a locally compiled test client.
