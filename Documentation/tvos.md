# WireRoute for Apple TV

Open **WireRouteTV.xcodeproj** using the **WireRouteTV** scheme. The checked-in project uses tvOS 17 or later, Swift 6, the shared WireGuard engine and the same local Developer.xcconfig as the phone. To regenerate it use `xcodegen generate --spec WireRouteTV.yml` from the repository root. Local builds require Go, the existing Apple build prerequisites and the tvOS SDK.

Both targets use the existing product identity, network extension suffix and App Group. Select the same Apple team for both targets and use tvOS development profiles with Packet Tunnel and App Groups for a registered test device. The simulator can validate inputs and navigation. A physical Apple TV is required to verify Keychain sharing, the VPN permission prompt, routing and traffic.

## Transfer from iPhone

1. Put both devices on the same local network. Disconnect the TV tunnel before adding a profile. In WireRoute on iPhone, open **Settings → Send to Apple TV**.
2. Choose **TV file** for a single-peer configuration already provisioned for this TV. The file can include a preshared key. Alternatively, choose **Saved profile** to copy settings from a single peer using standard DNS and no preshared key. Enter a separate TV address with a prefix for each configured IP family. Separate addresses with commas. The TV generates its own key.
3. Select **From iPhone** on the TV. Allow local network and camera access when prompted. Use **Scan TV code** inside WireRoute on the phone. Scan only your own TV screen. Approve the transfer on the phone.
4. Compare all six characters and review the endpoint, address and routing mode on the TV. Choose **Save profile** only if they match. The receipt confirms delivery for review. It does not confirm a saved profile or working VPN.
5. For **Saved profile**, add the displayed TV public key and assigned tunnel address as a separate peer on the router before connecting. The public key remains visible on the disconnected TV dashboard. WireRoute makes no router changes.

The QR expires after two minutes and can receive one profile. The unsaved review expires after three minutes. If the phone reports no receipt, check the TV first. Cancel an unverified review and generate a fresh code. If pairing fails, check local network access, guest Wi-Fi isolation and whether the VPN allows local traffic. Neither device needs an Internet relay.

## Manual entry

Use a dedicated client configuration with a unique key for the TV. Assign a different tunnel address from the phone. Choose **Add profile**, give it a name and enter a single-peer WireGuard configuration in the secure field. A single-line Base64 representation of the entire UTF-8 configuration avoids multiline keyboard issues. Base64 is reversible. Handle it as carefully as the private key. Do not paste it into a public conversion website.

The app stores configuration material in a device-only shared Keychain item and puts a random identifier and routing mode in VPN preferences. It supplies the same WireGuard peer, DNS and tunnel addresses to the packet tunnel. Split routes come from the imported profile. For full mode only the available address families get defaults and unsupported traffic is blocked. Disconnect to switch routing modes. A default-only import requires a new import with explicit split routes to switch. Multi-peer profiles and inconsistent address families are rejected.

## Validation

Run `bash Scripts/test-tv-profile.sh <scratch-directory>` for import, routing, separate identities, protected transfer, expiry and replay tests with generated keys. Run `<scratch-directory>/test-tv --local-transfer` on the Mac for local delivery, authenticated receipts, cancellation and retry. The TV simulator accepts transfers from the same Mac only and offers **Validate profile**. A real TV restricts connections to the local link.

On physical devices, verify the camera and local network prompts, cancellation, a fresh scan after expiry, code comparison, saving and reopening. Check VPN permission, connect, disconnect, key access after reboot, traffic counters, loss of network, split/full and removal of a disposable profile. Physical device acceptance is still in progress.

## TestFlight builds

Use the **WireGuardiOS** and **WireRouteTV** schemes to archive the two platforms separately. Both inherit the iOS version and build number from `Sources/WireGuardApp/Config/Version.xcconfig`. The tvOS app includes a layered icon and standard and wide Top Shelf images in `Sources/TV/App/Assets.xcassets`. Check the version, app identifier, embedded tunnel and signing on each archive. After upload, verify each platform separately in TestFlight.
