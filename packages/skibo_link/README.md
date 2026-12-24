# skibo_link

This Flutter package connects compatible Skibo contacts. It manages discovery, WebRTC data channels, voice and video calls, encrypted mail and reconnection. The application owns identities, trust decisions, conversation encryption, storage and the UI. Both endpoints need compatible protocol versions.

## Use it

Implement [LinkHost](lib/src/host.dart) with the local identity, contacts, durable private documents, address updates and signed introductions. Wire handlers before starting. Skibo’s integration is in [Node](../../lib/core/node.dart) and [AppState](../../lib/app_state.dart).

```dart
import 'package:skibo_link/skibo_link.dart';

Future<SkiboLink> startMessenger(
  LinkHost host,
  LinkNetwork network,
  Future<bool> Function(String, String, Map<String, dynamic>) receive,
) async {
  final link = SkiboLink(host);
  link.onMessage = receive;
  await link.setNetwork(network);
  await link.start();
  await link.startLinks();
  return link;
}
```

Start networking only after the user accepts the applicable terms. The first start opens UDP and discovery. The second starts WebRTC and the contact scheduler. Use one instance per identity and create a fresh instance after shutdown.

| Operation | Behavior |
| --- | --- |
| `status(id)` | Returns the phase, live path when available, helper ID if known and planned retry. Subscribe to the link’s notifications. |
| `connect(id)`, `retry(id)` | Request a live link. `connect` waits for a result. An explicit retry bypasses the normal pause. |
| `sendMessage(id, messageId, body)` | Queue a message using a stable ID. Seal sensitive content before handing it to the module. Persist before returning success in the receiver and handle duplicates. Track `onSent` and `onDelivered` separately. The app handles seen receipts. |
| `sendData(id, body)` | Send transient information such as typing status over a live channel. |
| `call(id, video: false)` | Try to call. Handle `CallProblem`, observe `currentCall` and route user actions to `calls`. Only offer call buttons when `canCall` is true. |
| `openChat`, `setForeground`, `setNetwork`, `setPower` | Supply lifecycle and connectivity information. Call `setNetwork(..., changed: true)` after a network change. |
| `contactsChanged(id)`, `forget(id)`, `bellChanged()` | Update the host first. Notify the module about acceptance, blocking, deletion or secret rotation. |
| `stop()` and `dispose()` | Await shutdown before closing storage. Dispose the notifier when finished. |

## Routes and boundaries

- Skibo uses one UDP socket for authenticated path checks, signaling, directory work and packets carried by the local WebRTC adapter. Its preferred port is 47801. LAN multicast uses 47777. WebRTC can also choose independent direct candidates.
- The public BitTorrent DHT uses IPv4. Missing or stale cache entries trigger DNS bootstrap using documented [libtorrent bootstrap hosts](https://www.libtorrent.org/reference-Settings.html#dht-bootstrap-nodes). The module verifies [BEP 44](https://www.bittorrent.org/beps/bep_0044.html) mutable items and uses [BEP 43](https://www.bittorrent.org/beps/bep_0043.html) client mode. It can publish encrypted records without serving other users.
- `helpContacts` defaults to false in the library. Skibo enables it by default after terms acceptance. Enabling it allows a helper to introduce accepted contacts and forward encrypted packets or hold encrypted pages under suitable Wi-Fi and power conditions. A helper can see that two contacts communicate.
- `useDrive(adapter, on: true)` enables the user’s own mailbox after authorization. A recipient with a read adapter can fetch an accepted contact’s shared file without signing in. Exchange file IDs over a live connection first. See [Drive setup](../../docs/google-drive.md).
- A directory write does not prove delivery. No route is guaranteed. Without a live path calls are unavailable. Without a reachable mailbox, directory or helper, messages stay queued.

## Verify

Run `flutter pub get`, `flutter analyze` and `flutter test` in this package, then run the app suite at the repository root. Package tests use simulated networks, fake WebRTC and local HTTP servers. Port zero disables real directory bootstrap unless a test injects a resolver.

See the [illustrated protocol](../../docs/skibo-connection-protocol.pdf) and [verification log](../../docs/build-status.md).
