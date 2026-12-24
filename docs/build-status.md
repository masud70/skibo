# Skibo 1.3.0 verification

On 24 December 2026 both phones received an in-place update from 1.2.0 to **1.3.0+5**. Open Skibo on each phone and review the updated terms before connections resume. Existing settings are retained. On new installs, the contact helper and the Drive mailbox switches default to on. Drive writes require Google authorization.

## Checks performed

| Check | Result |
| --- | --- |
| Static analysis | No issues in the Flutter app or the connection package. |
| Automated tests | 118 app tests and 98 connection tests passed. Coverage includes the 5 MB boundary, explicit approval, unsend, recording controls with a mock microphone, encrypted attachment backup and restore, corrupt frames, changing network rules and simulated Drive deletion with retries. |
| Android picker | Isolated profile apps passed synthetic photo and silent video URIs through the Android activity-result handler. Both decoded the video. The picker and Drive authorization now use distinct request codes. |
| Two phones on Wi-Fi | Both held offers for approval. A text message was marked seen in the meantime. A withdrawn offer was cancelled. After approval the Samsung verified a 17,039,360-byte general file from the Xiaomi. |
| Gallery | Sent and received photo and video hashes matched. The first photo comparison used a separately encoded JPEG on the receiving phone, so the final check compared the actual sender and receiver files. The test apps deleted all ten synthetic gallery entries. Both isolated apps were uninstalled. |
| Installation | Both installed APKs match the signed ARM64 build, version code 2005. Android still reports the original installation dates. The ARM32 build, version code 1005, was signed and verified locally. |

The phone tests used generated files and the activity-result handler. They did not browse private media, operate either camera or microphone, change network settings, or write to a live Drive account. Network transitions, the recording controls and Drive cleanup were tested in software. The hardware run preceded the final local preparation progress indicator and the additional sender permission status update. The final automated suite covers those changes.

## Local artifacts

Signed APKs and SHA-256 checksums are in `build/dist/1.3.0/`. Keep `build/symbols/1.3.0/` private. The release build succeeded with tooling warnings about the WebRTC plugin’s Kotlin Gradle integration and debug information in intermediate ELF libraries. This build was not published.

| Artifact | SHA-256 |
| --- | --- |
| skibo-arm64.apk | ac870eb479b7ad7080358c7e7263d899e50f0a3a697572fed3e76d1b6fdcbf21 |
| skibo-arm32.apk | 520e92d16ced5aba5f4660e75ed7a85a3eb4e6e6a10df48232341fe20979bf2d |

See [Chatting](../README.md#chatting), [Storage and backup](../README.md#storage-and-backup), and [Drive mailbox cleanup](google-drive.md#what-is-temporary).

---

## Previous verification for Skibo 1.2.0

Updated 24 December 2026. The signed **1.2.0+4** Android build adds [chat attachments](../README.md#chatting). Both phones need 1.2.0 for media. Text chat remains compatible with 1.1.0.

| Check | Observed result |
| --- | --- |
| Flutter analysis and app tests | Clean analysis, 107 tests passed. Synthetic chat and chat list renders passed in both themes. |
| Isolated phone tests | The Xiaomi and Samsung exchanged the Skibo icon, a silent video and text over shared Wi-Fi. Received media matched the originals byte for byte. Both Android players opened the video and advanced playback. Both test packages were removed. |
| Network changes | The Samsung returned to Wi-Fi before the cellular route could be confirmed. Wi-Fi to cellular transfers, deferred mail, contact forwarding and reconnects passed in simulation. |
| Installed release | Both phones upgraded in place from 1.1.0. The installed ARM64 APKs match the signed 1.2.0 artifact and both original install dates are unchanged. The ARM32 build was signed and checked locally. |

The encrypted message contains the description, caption and file key. The attachment travels in authenticated chunks on a direct connection. A mailbox receipt covers only the description. The second tick waits for the complete file. Accepted contacts can send one file up to 16 MB. Above 2 MB, the recipient taps to download. Backups retain descriptions and captions. A restored recipient can request another copy from a sender who still has the file.

The hardware test used synthetic files inside the test app. It did not select personal files, operate either camera, or test audio playback. Picker cancellation, draft handling and file limits were checked in automated tests.

---

## Previous verification for Skibo 1.1.0

Updated 23 December 2026. This is a local build of **1.1.0+3**. The app and the connection package have separate version numbers. No public release or production phone update was performed.

## What works

The app uses [skibo_link](../packages/skibo_link/README.md) for discovery, authenticated path checks, WebRTC data channels, calls and encrypted mail. It prefers nearby and direct IPv6 or IPv4 paths. **Help my contacts connect** allows a willing mutual contact’s phone to forward encrypted traffic. **Google Drive mailbox** allows a sender to store a page in their own Drive. Both settings start off and can be enabled independently. There is no dedicated Skibo relay server.

The public BitTorrent directory is an external dependency for automatic discovery and one form of deferred mail. It currently uses IPv4. Direct connections can use IPv6 without the directory if the phones already know usable addresses. If neither phone has a route to the other, a live call needs a reachable, willing mutual helper. If every message route fails, the local outbox waits.

## Physical devices and the public directory

Tests used isolated Android copies with package ID `app.skibo.linktest`, synthetic identities and separate storage. The installed `app.skibo.messenger` packages and chats were left alone. The hardware tests used compiled profile builds for the physical direct links and call. The emulator tests used debug builds. Later directory and signaling checks were verified in the automated suites.

| Test | Observed result |
| --- | --- |
| Xiaomi on Wi-Fi and Samsung on mobile data | Both showed a direct IPv6 route. Two-way messages returned seen receipts. Both ends of a short voice-only call reached active over IPv6 and hung up. No camera or recording was used. Audio quality was not measured. |
| Move the Samsung to shared Wi-Fi, then back to cellular | Both phones confirmed receipt and reading of messages in each state. The network returned to direct IPv6 without another invitation. The call ended before this test. |
| Xiaomi without a usable IPv6 route, Samsung on mobile data | Both showed a direct IPv4 link. The Xiaomi received a fresh Samsung message and the Samsung received a seen receipt. |
| Two Android emulators using directory mail | Both received messages and seen receipts without a live link. The owner publication time on each emulator stayed constant for ten minutes. An earlier cellular observation had one refresh after about three minutes. |
| The Xiaomi as an opted-in mutual helper | Both emulator contacts showed a live link through a contact. A message reached seen. Disabling forwarding removed the live route on both ends. |
| Real Google Drive mailbox | After adding the Samsung account to the test audience, Google authorized the isolated client. Both phones exchanged the mailbox link. With UDP disabled inside the Samsung test app only, Drive accepted a sealed message. The Xiaomi received it without signing into Drive. The Samsung received the seen receipt once normal networking resumed. |
| Cleanup | The Samsung mailbox was disabled. The app reported no pending folder cleanup. Both isolated phone packages were removed. Both installed apps still reported 1.0.1. Xiaomi Wi-Fi was on with mobile data off. Samsung Wi-Fi was off with mobile data on. |

The first debug build on the Xiaomi delivered mail but struggled to finish link setup. Compiled profile builds established the live paths above. A direct path observed in one place does not establish a success rate across carriers.

## Automated verification

| Check | Result |
| --- | --- |
| Flutter analysis in the root and in `packages/skibo_link` | Clean |
| App tests | 96 passed, including storage compatibility with 1.0.1 and the new terms gate |
| Connection package tests | 97 passed, including 21 simulated network pairs and three additional helper cases |
| Synthetic chat and welcome screenshot tests | 2 passed |
| Local website | Checked at 375 and 1360 CSS pixels, including expanded FAQs |
| Illustrated guide | Nine Letter pages rendered, with figures and internal page links |
| Android release builds | ARM64 and ARM32 APKs signed with the release certificate. Verify the builds against the fingerprints in [Drive setup](google-drive.md). |

The network matrix uses accelerated clocks, simulated routers and carriers, loopback sockets and simulated WebRTC endpoints. A run under CPU contention exposed a simulated socket cleanup error. The test client now closes pending requests and the matrix allows real cryptographic and socket work more CPU time per simulated second. The protocol deadline and route assertions are unchanged.

## Changes from the implementation draft

- Replaced the bundled peer-address list with DNS bootstrap through public service names. Concurrent lookups share discovery. A fully stale cache can recover without waiting for every old entry to expire.
- Verify signed directory values against the requested key. Ignore unsigned high sequence hints, mismatched signaling replies and obsolete work from an earlier network.
- Count independent address observations. A lone report cannot reclassify an established mapping while reports are sparse. A conditional reply without a value triggers a bounded check before a repair. Concurrent note updates preserve unread requests without restoring old lines.
- Stop advertising unusable IPv6 routes. Recheck silent links and refresh paths on network changes. Stop expired call setup and release late microphone or camera streams.
- Delay networking after an upgrade until the current terms are accepted. Forwarding requires explicit permission, accepted contacts, Wi-Fi and sufficient power. Blocking a contact or disabling the mailbox cancels pending writes for that route.
- Limit backup reads and writes. A platform failure can no longer be reported as backup success. Run module analysis and tests in the release workflow.

## Limits and publication

Both endpoints need the new protocol. A 1.1 phone cannot connect to 1.0.x. The two-cellular and separate-router combinations were exercised in simulation. The hardware tests did not cover two independent cellular subscriptions, a video call, a call during handover or a controlled long-term battery study. The directory, helpers and shared files are all best-effort routes.

Before sharing the repository, exclude the earlier local intermediate commit containing a peer cache, a generated address list and build outputs. A later deletion leaves those files in Git history. Use a reviewed, clean source snapshot for publication. Keep signing files, local symbols and synthetic test packages private. Google’s test audience and production publishing controls are separate from APK signing.

Read [How Skibo connects](skibo-connection-protocol.pdf), its [HTML source](skibo-connection-protocol.html) and the [Google Drive instructions](google-drive.md) for setup and troubleshooting.
