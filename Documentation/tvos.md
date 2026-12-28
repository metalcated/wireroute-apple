# WireRoute for Apple TV

Open **WireRouteTV.xcodeproj** using the **WireRouteTV** scheme. The checked-in project uses tvOS 17 or later, Swift 6, the shared WireGuard engine and the same local Developer.xcconfig as the phone. To regenerate it use `xcodegen generate --spec WireRouteTV.yml` from the repository root. Local builds require Go, the existing Apple build prerequisites and the tvOS SDK.

Both targets use the existing product identity, network extension suffix and App Group. Select the same Apple team for both targets and use tvOS development profiles with Packet Tunnel and App Groups for a registered test device. The simulator can validate inputs and navigation. A physical Apple TV is required to verify Keychain sharing, the VPN permission prompt, routing and traffic.

## Add a profile

Use a dedicated client configuration with a unique key for the TV. Assign a different tunnel address from the phone. Choose **Add profile**, give it a name and enter a single-peer WireGuard configuration in the secure field. A single-line Base64 representation of the entire UTF-8 configuration avoids multiline keyboard issues. Base64 is reversible. Handle it as carefully as the private key. Do not paste it into a public conversion website.

The app stores configuration material in a device-only shared Keychain item and puts a random identifier and routing mode in VPN preferences. It supplies the same WireGuard peer, DNS and tunnel addresses to the packet tunnel. Split routes come from the imported profile. For full mode only the available address families get defaults and unsupported traffic is blocked. Disconnect to switch routing modes. A default-only import requires a new import with explicit split routes to switch. Multi-peer profiles and inconsistent address families are rejected.

## Validation

Run `bash Scripts/test-tv-profile.sh <scratch-directory>` to test parser and routing behavior locally with generated test keys. On a physical test device verify connect, disconnect, reopen, key access after reboot, traffic counters, loss of network, split/full and removal of a disposable profile. The TV target is in development and has no Store artwork or completed device acceptance yet.
