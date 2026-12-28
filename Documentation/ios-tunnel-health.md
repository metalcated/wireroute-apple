# Tunnel Health on iPhone

Open **Profiles → the profile → Tunnel Health**. The screen shows live diagnostics for that profile, including when Automatic Profiles owns the connection. Recovery defaults to on for one peer with a configured endpoint. Turn it off here to keep passive monitoring while leaving ordinary WireGuard roaming and system connection rules intact.

## Test on a phone

Before installing the branch, use the current build on the same phone and profile to record a reference handoff if available. A development build shares the app identifier with the installed release. Keep a secure backup of the profile before replacing a release build. Do not delete the app or its VPN configuration for this test.

1. In Xcode open the branch’s **WireGuard.xcodeproj**, select **WireGuardiOS** and the iPhone, then run. Choose a profile whose rules allow both networks for the first test.
2. Connect on Wi-Fi. Open **Tunnel Health**. Wait for a sample. Tap **Check peer** and look for **New handshake confirmed**. Open a known service behind the tunnel to verify application traffic separately. A handshake alone cannot confirm routing, website access or DNS.
3. Turn **Automatic recovery** off. Keep a transfer or repeated requests going to that service. Disable Wi-Fi, wait for cellular, then restore Wi-Fi. Check the network label, time to first incoming traffic, service availability and recovery attempts. Keep the app open for one round and background it for another.
4. Repeat with recovery on, using the same destination. Repeat in split and full mode with an address routed through both modes. A normal transition can show zero recovery attempts. Compare three runs per direction under similar conditions.
5. Test a quiet tunnel, a manual disconnect and a trusted Wi-Fi network separately. Quiet traffic should not trigger a repair. A manual disconnect must stay disconnected unless an existing on-demand rule activates. When testing automatic ownership without a manual override, a trusted-network disconnect should remain in effect. If a rule changes profiles, open the newly active profile. Each session has its own history.
6. Open **Tunnel Health → Diagnostics history** after the switch or after disconnecting. Pull down to refresh an open history. Choose the session by the time of its last event. **Share session report** opens the iOS share sheet. Record the direction, route mode and when the service became usable separately. Avoid sending keys, configuration exports or unredacted logs.

| Run | Mode | Recovery | Direction | First incoming sample | Service usable after | Attempts | DNS and transfer outcome |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Reference build | | Existing behavior | | N/A | | N/A | |
| Phase 1 | | Off | | | | | |
| Phase 1 | | On | | | | | |

The first reply value measures elapsed time from the observed path change to the first sample with new inbound bytes or a new handshake. It includes idle time and sampling delay. The extension samples approximately every five seconds. For comparable numbers, generate traffic during the switch. Use a separate stopwatch for actual service recovery. Compare upload, download and request latency against the same authorized destination when measuring performance.

## Check the health screen lifecycle

1. With the profile disconnected, open **Tunnel Health**. Expect **Profile inactive** and a disabled **Check peer** button.
2. Connect the same profile, confirm **Active** on its detail page and reopen **Tunnel Health**. The first refresh should request a sample immediately. A missing response should show **No recent sample**. If the profile stays connected, **Profile inactive** is a failure.
3. Generate traffic and check that **Last sample** advances. The byte counts cover one sampling interval and can return to zero while the tunnel remains connected.
4. Go to the Home Screen and return to WireRoute. Reopen the page from the profile as well. Both paths should resume updates without reconnecting. Disconnect and verify that the page clears the previous session's data.

## What runs in the extension

- One snapshot of peer counters feeds both Activity and health monitoring. A path transition captures fresh starting counters. The extension continues to monitor when the UI is closed and when Activity storage is unavailable.
- The monitor requires repeated outbound activity above 64 bytes per interval for at least 15 seconds with no incoming progress. Idle peers and old handshake times alone do not qualify. A manual check or an automatic check requests a normal WireGuard handshake and waits about 15 seconds. Only a newer handshake confirms the check. Incoming traffic can cancel automatic repair even without a fresh handshake.
- A failed automatic check can request a socket rebind. A second failed check after a cooldown can also refresh the original endpoint from the profile. Primary repairs are separated by at least 60 seconds and capped at two per continuous outage on a path. The extension stops escalating on resumed traffic. If you explicitly enable [automatic failover](#backup-endpoint), continuing demand after both primary repairs fail can trigger one attempt on the alternate address for the same peer. The saved profile, DNS policy, routes and blocked families stay intact.
- The recovery switch is stored in shared app group preferences. Disabling it stops new automatic repair actions. It does not cancel a handshake already sent. Manual checks can cause normal WireGuard retries. Profiles with multiple peers or no configured endpoint cannot request handshake checks or recovery. The monitor sends no periodic ICMP or DNS connectivity probes. The separate [diagnostic tools](#packet-size-and-performance) run on request.
- The live view shows up to 12 events. A change between network types or a loss of connectivity starts a new observation window. Route notifications on the same transport preserve first-reply timing, peer checks and recovery limits. A changed route still invalidates a pending endpoint lookup.
- On iOS, a repeat can skip a socket refresh only for a single peer with a configured endpoint, a satisfied and equal system path, the same re-resolved endpoint, a receiving or quiet tunnel and a successful bind observed within five seconds of the previous application. Skips do not extend the window. Failed updates, offline transitions, backend restarts and recovery invalidate the cached route. Address and DNS64 changes still take effect immediately. WireGuard retry scheduling is unchanged.
- Each saved event belongs to an Activity session. The database keeps at most 512 events per profile within the selected Activity retention period. Clearing completed Activity history also clears those sessions’ events. A busy or unavailable store, a forced termination, or the cap can leave a partial report. The extension continues monitoring without storage.
- Handshake attempts and responses come from recognized events in the pinned WireGuard backend. Sampled handshake timestamps confirm completions. Rapid changes between samples can hide intermediate completions. The app distinguishes manual checks, automatic checks and recovery actions. A backend restart after network loss is separate from automatic recovery. Reports use UTC with milliseconds and list the selected session’s retained events in chronological order. The picker and timeline use local time, newest first.

## Build 20 device checks

The build 19 phone trace contained 13 cellular path notifications during about 37 seconds. The first Wi-Fi-to-cellular transition had 183 ms without a route and a handshake response 6.391 seconds after the initial network loss. The regression test replays the network types and timing with synthetic peer counters. The trace does not contain enough information to decide which routes were identical.

On iPhone 14 Dev, three Wi-Fi connections across two development installs of build 20 recorded incoming traffic, separate sessions and zero recovery attempts. Manual peer checks completed on the first and third connections. Reopening the app retained the first session’s 22 events. The final install preserved both earlier sessions. In the final connection four route updates were applied and one duplicate was skipped. These checks used the app’s connection and health APIs through the debugger. They do not measure cellular handoff time, energy usage or application throughput.

The local Swift suite passed 126 tests with one optional RouterOS TLS integration test skipped. The five Go rebind trials passed. The signed simulator test covered inactive health and empty history. A separate simulator fixture covered active samples, foreground resume, saved records and opening the share sheet. No report was sent. Repeat the physical handoff procedure above before drawing conclusions about retry timing.

## Phase 1 local baseline and regression results

The reference was commit `45ef974` on `feature/automatic-profiles`, iOS 1.0.21 build 16. Both builds used Xcode 27.3 and Swift 6.4.4 on Apple silicon. This initial comparison excluded device throughput, battery impact, DNS and carrier transitions.

| Local verification | Reference | Phase 1 |
| --- | --- | --- |
| Swift package tests | 104 passed, 1 skipped | 119 passed, 1 skipped |
| iOS device and simulator builds | Passed | Passed, including development signing on device build |
| Repeated WireGuard handshake and delivery across rebind | — | Five successful in-memory peer trials |
| iPhone 17e simulator | Profile screen captured | Opened Tunnel Health, checked inactive state, toggled recovery, reopened and restored it, opened Activity |
| macOS arm64 Debug | — | Passed |

The optional RouterOS test requires its matching local TLS fixture. The simulator uses mock profiles. In a follow-up test, iOS 1.0.22 build 17 displayed **Profile inactive** for an active profile when its UIKit-hosted view reported a background SwiftUI scene phase. Build 18 passed the connected, disconnected and foreground-resume simulator checks. An iPhone 14 on 5G displayed a live full-tunnel handshake and incoming traffic in build 18. A single sample does not measure handoff speed or recovery.

The pinned Go device package was benchmarked twice with five one-second trials per metric. It runs identical upstream code both times, outside the iOS extension. These medians show variability in the local environment and cannot establish a phone performance improvement or regression.

| Mac loopback benchmark | Before edits | After edits |
| --- | ---: | ---: |
| Ping and return | 50.786 µs | 54.721 µs |
| Throughput test time per packet | 9.870 µs | 10.177 µs |
| Runtime configuration read | 0.877 µs | 0.923 µs |

An optimized Swift comparison used a fixed synthetic peer and 10,000 iterations per run, alternating the unchanged parser and Activity accumulator with that same path plus health evaluation. Across five measured runs after warmup, median processing time was 6.574 µs and 6.926 µs per sample respectively. This excludes IPC, database writes, networking, UI and preferences.

Run the local checks from the project root with an appropriate build scratch directory.

```sh
swift test --scratch-path "$SCRATCH/swift"
cd Sources/WireGuardKitGo
go test -mod=readonly -run '^TestHealthHandshake$' -count=5
go test -mod=readonly golang.zx2c4.com/wireguard/device -run '^TestTwoDevicePing$' \
  -bench '^Benchmark(Latency|Throughput|UAPIGet)$' -benchtime=1s -count=5
```

## Packet size and performance

Open **Tunnel Health → Packet size & MTU**. An active profile supplies the live tunnel index, path version, configured tunnel MTU and observed interface MTUs where available. The overhead estimate is the outer IP, UDP and WireGuard data headers before any padding. It cannot establish the MTU of the path. A separate network change, tunnel replacement or disconnect invalidates the results.

Enter a unicast IP address you are authorized to test inside a peer’s AllowedIPs. No address is preselected. The app uses a tunnel-bound datagram socket and disables fragmentation. It checks small packets, the current MTU and one byte above the MTU when in range. Replies must match the request. A local size limit above the active MTU only establishes a local constraint. No reply is inconclusive. The test changes no settings.

For a reproducible baseline, connect the same physical device, profile, routing mode and Wi-Fi to the same private test host. Confirm the tunnel address on both sides. Use a single TCP stream, collect 21 small request/response times and alternately transfer 8 MiB in each direction five times. Record all five transfers, including the first, and report each direction’s median. Verify the app byte total and both router peer counters independently. Repeat after the update. Exclude incomplete harness runs. Measure phone-originated packet sizes separately from incoming packets. Keep local network measurements separate from internet or cellular results.


### iPhone 14 Wi-Fi measurements

The physical phone used the local test procedure above. The matching RouterOS peer counters increased by at least 40 MiB in each direction in every complete run. The router tunnel MTU remained 1420 and the Wi-Fi interface reported 1500.

| Build | Phone tunnel MTU | Download median (Mbps) | Upload median (Mbps) | TCP RTT median (ms) | TCP RTT p95 (ms) |
| --- | ---: | ---: | ---: | ---: | ---: |
| 20 before changes | 1280 | 214.52 | 181.04 | 8.48 | 10.11 |
| 21 with measurements | 1280 | 221.90 | 186.54 | 6.72 | 9.07 |
| 23 during trial | 1420 | 139.54 | 159.75 | 8.01 | 12.20 |
| 23 after restore | 1280 | 135.23 | 151.63 | 8.34 | 10.42 |

Compare the two build 23 rows together. The earlier runs took place under different conditions, and individual transfers varied widely. The paired run establishes that 1420 worked on this path. It gives insufficient evidence to increase the default MTU. Cellular performance, battery use and comparison with another client remain open.

On build 23, three 1420-byte probes succeeded. Manual restore returned the interface to 1280. A second trial with the app paused in the debugger verified that the extension restored 1280 without confirmation. All ten follow-up probes succeeded. Build 25 repeated the baseline packet checks and exercised backup configuration and clearing. The alternate-address transport test used local WireGuard peers. A live failover with a real second endpoint and an active-trial cellular handoff still need device validation.

### Temporary MTU trials

The profile remains authoritative. For one peer with an automatic MTU and a known, healthy physical route, the extension may propose a trial using the smaller of the measured interface MTU and a standard 1500-byte frame, less 80 bytes of outer headers. First run the ordinary size check against a permitted address. If that host answers at the current MTU, the separate trial button is enabled. It briefly reapplies the existing settings with the candidate MTU. The app verifies three full-size replies and confirms the same transaction and network path. An ICMP success is evidence only for that host. It does not predict throughput.

The extension restores the profile after 15 seconds without confirmation, a path change, a stall, or a manual restore. Applying settings can itself cause a path callback. During verification only, an unchanged set of physical interfaces, interface addresses, gateways, MTU, address families and cost flags is treated as the same path. Normal endpoint refresh still runs. During rollback, the extension checks the actual interface MTU, retries twice on failure and keeps the restore option available. Reconnecting always starts from the saved profile. No trial is persisted.

**Test latency** sends ten 64-byte probes to the entered destination. No reply within 800 ms is counted separately from local errors. The report shows successful round-trip mean and mean absolute change between successive replies. Share results includes only the measurement names and values.


### Backup endpoint

**Tunnel Health → Backup endpoint** accepts one additional unicast IP address and UDP port for the active peer. Disconnecting or replacing the profile clears the choice. Use a second address for the same peer, never a different server key. The backup is scoped to the live extension session. It does not change the profile, routing, DNS, keychain, or saved on-demand settings.

**Try backup now** sends a handshake. The extension only accepts a newer handshake for the same public key with the requested runtime endpoint. If unconfirmed within 15 seconds, it reapplies the original resolved endpoint. Automatic failover is opt-in and waits for continuing demand after the existing two recovery attempts have both failed. The first path change or an explicit clear returns to the primary. A failed attempt stays disarmed until manually retried or replaced. There is no periodic probing of a healthy backup or permanent failover across connections. Reconnect if restoring the primary fails. A live MTU trial must be restored before testing another endpoint.


### DNS response and macOS

On macOS open **Activity → Packet size & MTU**. The app reads the current interface MTU and supports the same size, latency and standard DNS checks as iOS. It leaves the system MTU policy in place. Active MTU trials and backup endpoints are specific to iOS.

The DNS check requires both the running extension and the profile to use standard DNS. It sends a nonrecursive root SOA query via the tunnel to the first configured unicast resolver covered by AllowedIPs. Matching transaction, question and DNS response flags are required. A nonzero RCODE is a reply with an error. For instance, SERVFAIL (2) can occur when the requested data is unavailable without recursion. This test does not establish whether a particular website resolves or whether encrypted DNS works.
