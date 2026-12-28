#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
: "${1:?Provide a scratch directory}"
mkdir -p "$1"
for src in key x25519; do
    xcrun clang -c Sources/WireGuardKitC/"$src".c -o "$1/$src.o"
done
xcrun swiftc -swift-version 6 -I Sources/WireGuardKitC -D SWIFT_PACKAGE \
    Sources/WireGuardKit/{PrivateKey,TunnelConfiguration,PeerConfiguration,InterfaceConfiguration,DNSServer,Endpoint,IPAddressRange}.swift \
    Sources/WireRouteCore/{IPFamily,RoutePrefix,RoutingPlan,TunnelRoutingPolicy}.swift \
    Sources/Shared/Model/{String+ArrayConversion,TunnelConfiguration+WgQuickConfig,TVTransfer,TVTransferLink}.swift \
    Sources/TV/Shared/TVProfile.swift Tests/TVProfile/main.swift "$1/key.o" "$1/x25519.o" -o "$1/test-tv"
"$1/test-tv"
