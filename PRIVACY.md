# WireRoute Privacy Policy

Effective date: August 29, 2026

This policy describes the data practices of the WireRoute applications for iOS, macOS and tvOS.

## Summary

WireRoute does not require an account and does not operate a developer-controlled VPN, analytics, advertising, telemetry, or crash-reporting service. The project does not collect or sell personal data, track users, or use third-party advertising or analytics SDKs. The iOS map and optional, user-initiated endpoint-location feature make the limited external requests described below.

WireRoute does not collect, sell, use for secondary purposes, or disclose VPN-derived user data to any third party for any purpose.

Under Apple's App Store privacy definition, data processed only on the device is not collected. The WireRoute project does not receive data from the app for storage or later access. The default iOS map provider receives ordinary requests needed to render the viewed map area. If you explicitly choose to locate a public VPN endpoint, the lookup provider receives the network request needed to return that approximate location. Apple's map service receives rendering requests only while you select the Detailed map layer.

## Data Stored on Your Device

WireRoute stores information needed to provide the features you choose:

- Tunnel profiles, routing preferences, on-demand rules, endpoints, DNS servers, public keys, and sensitive tunnel configuration material
- Sensitive tunnel configuration material in Apple Keychain and system-managed VPN preferences
- Local diagnostic logs in the shared app container
- Local per-profile connection activity, including session times, byte counts, transfer rates, and last-handshake times
- Wi-Fi network names used for optional on-demand rules
- On macOS, optional RouterOS connection details, credentials, trusted certificate pins, peer defaults, and recoverable client configuration material

RouterOS passwords, trusted certificate data, and recoverable client configuration material are stored in Apple Keychain. Non-secret RouterOS peer defaults are stored in local application preferences.

Diagnostic logs can contain network interface names, endpoint hostnames or addresses, public keys, handshake status, and error details. Logs stay on the device unless you explicitly export or share them.

Activity history is written by the packet-tunnel extension to a local SQLite database in the shared app container. It does not contain tunnel keys, endpoints, routes, DNS settings, or packet contents. WireRoute does not upload activity history. You can choose a 1-day, 7-day, or 30-day retention period and clear completed history for an individual profile from its Activity screen.

On iOS, WireRoute saves the automatic recovery preference locally per profile. Tunnel Health shows up to 12 recent events in the live view. It also saves up to 512 diagnostic events per profile in the Activity database. These include timestamps, network types, offline and first-response intervals, endpoint address families, handshake and recovery events, socket updates, and reasons for stopping or restarting. Activity retention and clearing completed history apply to these events.

On iOS a backup endpoint is opt-in for one connection. WireRoute holds the address and port in the extension while it is connected. Trying the backup sends a WireGuard handshake to that address for the existing peer. Only the switch outcome appears in Tunnel Health events.

The optional iOS and macOS packet size and latency tests and the iOS MTU trial send small sets of ICMP echo requests through the selected tunnel to the IP address you enter. A separate share button exports only diagnostic measurements without addresses. WireRoute keeps the destination and results in memory while that view is open. It does not add them to Activity or shared session reports.

The optional **Check DNS response** action sends one nonrecursive root SOA query through the active tunnel to the first routed standard DNS server in the profile. It does not include browsing history or a user-supplied name. This action is unavailable when encrypted DNS is enabled. The server address and response are excluded from shared measurements and activity history.

**Diagnostics history → Share session report** opens the iOS share sheet for the selected session. The report includes the app version, build number, event times and diagnostic details. It omits profile names and identifiers, Wi-Fi names, keys, addresses, routes, DNS settings and packet contents. WireRoute does not automatically send the report.

On Apple TV, the app stores the imported profile in a device-only shared Keychain item. The VPN configuration keeps the profile name, identifier and selected routing mode. The dashboard requests transfer counters and the latest handshake from the tunnel while open.

## Camera and Wi-Fi Information

On iOS, camera access is used when you choose to scan a WireGuard configuration or an Apple TV pairing code. WireRoute processes the code on your phone.

## Optional Apple TV transfer

**From iPhone** opens a temporary listener on the TV. Its single-use QR code contains a pairing secret, public keys and, when available, a private network address and temporary port. Otherwise the TV advertises a random session name using Bonjour. Keep the code private. It expires after two minutes.

After confirmation, the iPhone sends one encrypted profile directly over the local network. **Saved profile** sends network settings and the separately assigned TV address. The phone keeps its private key and the TV generates a new one. **TV file** sends the selected TV configuration, including its client private key and any preshared key. The TV returns a receipt for comparison. The unsaved review expires after three minutes. Only **Save profile** stores it on the TV. Activity history and automatic connection rules stay on the iPhone.

If you configure Wi-Fi-specific on-demand behavior, WireRoute may read the currently connected Wi-Fi network name so you can create the requested rule. That information is processed and stored locally.

## Network Connections

WireRoute makes network connections only to provide user-requested functionality:

- VPN traffic is sent to the WireGuard endpoint configured in the selected profile.
- DNS requests may be sent to DNS servers configured in that profile.
- On iOS, Check peer and automatic recovery can request a WireGuard handshake from the configured peer. Recovery can also look up the configured endpoint hostname again. These checks use no external test service.
- On macOS, the optional RouterOS Peer Manager connects over HTTPS to the RouterOS address you enter. It reads the selected router's WireGuard configuration and performs only peer changes that you separately review and confirm.
- On iOS, the default Nordic map layer loads vector tiles, glyphs, and symbols from OpenFreeMap to render the map area you view. Those HTTPS requests expose ordinary connection metadata, such as your IP address, and the requested map tile coordinates to OpenFreeMap. The map data is derived from OpenMapTiles and OpenStreetMap. Selecting the Detailed layer uses Apple MapKit instead and may make map-rendering requests under Apple's terms.
- On iOS, if you tap **Locate endpoint** and confirm the disclosure, WireRoute sends the selected profile's resolved public endpoint IP address to ipwho.is over HTTPS. The response can include an approximate city, state or region, country, latitude, and longitude. Private and reserved addresses are rejected before lookup. Results remain in memory for the current app session and are not added to activity history. IP geolocation is inherently approximate and must not be treated as a physical address.

Those systems are selected and controlled by you or your network administrator. Their operators and network providers may process traffic according to their own policies. The WireRoute project cannot access those systems or traffic.

## Exports and Support Requests

WireRoute exports data only when you request it and choose a destination. Tunnel configuration exports can contain private keys and other sensitive network information. Protect exported files and delete them when they are no longer needed.

If you choose to contact the project through GitHub, the information you submit is handled by GitHub under its own privacy terms. Support requests are voluntary and should never contain private keys, passwords, complete configurations, or other secrets.

## Your Choices and Data Removal

- Delete tunnel profiles in WireRoute when you no longer need them. Deleting a profile also removes its local activity history.
- Clear completed connection history from a profile's Activity screen and choose how long new history is retained.
- Delete exported configuration and log files from the destination where you saved them.
- On macOS, saved RouterOS credentials and certificate pins can be removed with Keychain Access. Search for WireRoute entries and review each item before deleting it.
- Uninstalling the app removes its ordinary app container according to Apple platform behavior. Keychain items can persist independently and may need to be removed separately.

WireRoute has no remote user account or developer-controlled data store, so there is no remote account data to request or delete.

## Changes

Material policy changes will be published in this repository with an updated effective date. App Store privacy answers should be reviewed whenever application data flows or integrated dependencies change.

## Contact

For privacy questions, use the contact methods in [SUPPORT.md](SUPPORT.md). Do not include secrets or sensitive configuration details in a public issue.

## Open-Source Notice

WireRoute is free and open-source software provided under the [MIT License](COPYING). See [LEGAL.md](LEGAL.md) for attribution and trademark information.
