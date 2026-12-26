<p align="center">
  <img src="site/assets/icon.svg" width="96" height="96" alt="">
</p>

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="site/assets/logo-wordmark.svg">
    <img src="site/assets/logo-wordmark-navy.svg" width="180" alt="Skibo">
  </picture>
</p>

<p align="center">
  <b>Private messages, voice calls and video calls for Android.</b><br>
  No phone number. No central server. Invite only.
</p>

<p align="center">
  <a href="https://masud70.github.io/skibo/#download"><img alt="Download for Android" src="https://img.shields.io/badge/Download-Android%20APK-7FD4FF?style=for-the-badge&labelColor=0B1530"></a>
  <a href="https://masud70.github.io/skibo/"><img alt="Website" src="https://img.shields.io/badge/Website-skibo-FF5F40?style=for-the-badge&labelColor=0B1530"></a>
  <a href="https://github.com/masud70/skibo/releases"><img alt="Latest version" src="https://img.shields.io/github/v/release/masud70/skibo?style=for-the-badge&label=Version&labelColor=0B1530&color=192A50"></a>
</p>

<p align="center">
  <img src="site/assets/screens/chats.png" width="200" alt="The Chats tab">
  &nbsp;
  <img src="site/assets/screens/chat.png" width="200" alt="A conversation">
  &nbsp;
  <img src="site/assets/screens/call.jpg" width="200" alt="A voice call">
  &nbsp;
  <img src="site/assets/screens/backup.png" width="200" alt="Backup settings">
</p>

Skibo tries a direct connection between phones first. A mutual contact with forwarding
enabled can help carry encrypted traffic. When a live link is unavailable,
Skibo can leave sealed messages for later delivery. Your history stays on
your phone and in a backup in your own Google Drive.

**This guide describes Skibo 1.3.7.** Both contacts need a compatible build.

<table>
  <tr>
    <td width="33%" valign="top"><img src="site/assets/icons/server-off.svg" width="32" alt=""><br><b>End-to-end encrypted</b><br>Skibo has no central messaging server. Only the communicating phones have the keys to read their conversation.</td>
    <td width="33%" valign="top"><img src="site/assets/icons/no-number.svg" width="32" alt=""><br><b>No phone number</b><br>You just pick a name. Your Google account is only for your own backup and mailbox.</td>
    <td width="33%" valign="top"><img src="site/assets/icons/invite.svg" width="32" alt=""><br><b>Invite only</b><br>People can reach you only if you've given them your invite.</td>
  </tr>
</table>

Android 7.0 or newer · Free

## Contents

- [Getting started](#getting-started)
- [Adding contacts](#adding-contacts)
- [Chatting](#chatting) · [Calls](#calls) · [Strands](#strands)
- [Storage and backup](#storage-and-backup)
- [Your settings](#you-your-settings)
- [Staying reachable](#staying-reachable)
- [If two phones can't connect](#if-two-phones-cant-connect)
- [Privacy and safety](#privacy-and-safety)
- [Good to know](#good-to-know)

## Getting started

<img src="site/assets/screens/welcome.png" width="220" align="right" alt="Setup: connect your Google account">

1. **Install Skibo.** It isn't in the Play Store yet.
   [Download the APK](https://masud70.github.io/skibo/#download)
   on your phone and open it. If Android asks, allow installing apps from that
   source. (For an older 32-bit phone, take the 32-bit APK from the
   same page.)
2. **Accept the terms.** They're short, in plain words, and you can read them
   again any time under **You → Terms**.
3. **Allow what Android asks for:** running in the background, notifications
   and calls over the lock screen. Skibo can't be used without the first (see
   [Staying reachable](#staying-reachable)). Without the other two, you'll miss
   messages and calls while it is closed.
4. **Connect your Google account.** Skibo keeps your backup there. If an
   account is already saved in it, Skibo shows whose it is and brings it back
   with all its chats (see [Storage and backup](#storage-and-backup)).
5. **New here?** Type your name and tap **Start**.

<br clear="right">

## Adding contacts

<img src="site/assets/icons/invite.svg" width="28" align="left" alt="">

There is no public list of names. One person shares an invite to start a new contact. After that Skibo tries to reconnect automatically, even after a move between networks.

- **Share your invite:** tap the QR code icon at the top of **Chats**. Let the
  other person scan the code, or tap **Share invite link** and send it to them.
- **Use someone else's invite:** tap the **Add contact** button on **Chats**,
  then **Scan a QR code**, or paste their link there. Scanning with your
  phone's own camera app works too.

When someone adds you with your invite, they show up as a request. You decide
whether to **Accept**. Replying to them accepts them too.

**Give someone an alias.** Long-press them in **Chats** and tap **Set alias**,
or open their contact page and tap **Alias**. Skibo then uses the alias
everywhere on your phone, also for calls and notifications. In **Chats** and in
the chat itself, the name they chose is shown after it. The alias is never sent
to anyone. It's saved on your phone and in your own backup.

## Chatting

<img src="site/assets/icons/chat.svg" width="28" align="left" alt="">

**Moving around.** Tap a tab at the bottom, or swipe left or right to the one
beside it. Back takes you to **Chats** first, and from there out of Skibo.

**Search.** The search bar on **Chats** finds people by alias or by name. To
find a message, open the chat, tap **⋮** and then **Search**. Skibo goes to the
newest match, and the arrows take you to older and newer ones. It looks through
messages and captions. Capitals and accents don't matter.

Tap **＋** in the message field to select a photo, take a picture, or attach
a video, audio recording or file. Photos and videos come from your gallery.
Audio comes from a list of what is on your phone, newest first. Skibo asks
before it makes that list; if you say no, you choose from your files instead.
Tap the microphone to record a voice note.
**Stop and review** puts it in the composer. Tap the preview to play it, **×**
to discard it, or **Send** to share it with an optional caption.

Use **1.3.0 or newer** on both phones. Skibo streams large files without an app size
cap. You need enough free space for the transfer and the saved copy.
Sharing as a photo removes camera metadata and resizes the image to at most
2048 pixels on its longer side. **Choose a file** sends the original bytes,
including any embedded metadata.

Set **You → Receive attachments** independently for Wi-Fi and cellular.
The default on both networks is **Ask every time**. Each network can also
allow all sizes, only files under 5 MB, or only files of 5 MB and above.
Skibo asks for any size outside the chosen range. The threshold is 5,000,000
bytes. Only accepted contacts are eligible for automatic downloads.

An attachment notice can travel as encrypted mail. Its contents include
the type, size, caption and key, and the display name for general files.
File bytes travel directly between the two phones. When asked, tap
**Allow** in the chat to approve that file across reconnects. The sender
can **Unsend** before delivery, leaving the original source untouched.
Other messages, attachments and calls can continue. The second tick
confirms receipt of the complete file.

**Deleting a message or attachment.** Within 10 minutes of sending, long-press
the bubble and tap **Delete**. Both choices use the original send time.

- **Delete for me** removes your copy. The other person keeps theirs. A
  pending transfer can still finish. Choose **Unsend** to cancel an unfinished
  file transfer, even after the 10 minutes have passed.
- **Delete for everyone** is available to the sender. Skibo queues an
  encrypted request and retries when the recipient is reachable, even days
  later. Both phones need a version that understands these requests.
  Deletion on another phone is never guaranteed.

Skibo tries to remove the file it saved at the original location. It leaves
the file you picked to send and any moved, renamed, forwarded or independently
saved copies alone. A reply remains in chat with its deleted quote removed.

Under each message you send, you can see how far it got:

| Status | Looks like | Meaning |
| --- | --- | --- |
| **Waiting to send** | a clock | It's still on your phone. Skibo keeps trying. |
| **Sent** | one grey tick | It left your phone. If theirs can't be reached just now, it waits for them, sealed. |
| **Delivered** | two grey ticks | It's on their phone. |
| **Seen** | two blue ticks | They opened the chat and saw it. |

People you haven't accepted yet don't see "Seen".

At the top of a chat, you can see how your phones are connected:

| At the top | Meaning |
| --- | --- |
| **Active now** · Same Wi-Fi, Direct, or Through *a contact* | Your phones are connected. Messages arrive at once, and you can call. A **green dot** on their picture means the same. |
| **Connecting…** | Skibo is looking for a way. It takes a few seconds, 30 at most. |
| **Messages only** | Skibo can try leaving sealed messages. Delivery depends on the recipient picking them up. Calls need a live link. |
| **Offline** | Their phone can't be reached. Skibo tries again by itself and says when. |

- **Long-press a chat**, or open the **⋮** menu inside it, to view, block or
  delete the contact.

## Calls

<img src="site/assets/icons/call.svg" width="28" align="left" alt="">

- **To call:** tap the phone or camera button at the top of a chat. The
  buttons are off while your phones aren't connected, because a call needs a
  connection. A line under them says when Skibo tries again, and **Try now**
  doesn't wait for that.
- **Incoming calls** ring with Skibo's own ringtone (or your phone's, if you
  choose so under **You → Ringtone**) and follow your silent and vibrate
  settings. On a locked phone, Skibo's call screen shows over the lock screen.
  Press the power button to silence a call.
- **During a call:** mute, turn on the speaker, or, in a video call, turn your
  camera off or switch cameras.
- **Calls tab:** your call history. Tap a call to call back. Calls you missed
  also get a notification.

## Strands

<img src="site/assets/screens/strands.png" width="200" align="right" alt="Strands from contacts">

Share a photo or a few words with all your contacts. A strand disappears from
every phone after 24 hours.

A coloured ring around a contact's picture means they have a strand you
haven't seen yet. Open your own strand to see who has seen it.

<br clear="right">

## Storage and backup

<img src="site/assets/screens/backup.png" width="200" align="right" alt="Storage and backup: saved on this phone and in Google Drive">

Messages, contacts, settings, file references, files you send and partial
transfers are encrypted in Skibo’s private storage. Completed photos, videos
and audio appear in the **Skibo** folders under **Pictures**, **Movies** and
**Music** on the phone’s primary storage. Any other file you receive is saved
under its own name in **Download/Skibo**. Tap it in the chat to open it.
Gallery, music and file apps can access all of these. They can remain after
deleting a chat or uninstalling Skibo. Check your gallery app’s cloud sync
settings if you want these files to stay local.

Chat bubbles check the saved media location, name and size. If a file has
moved, been renamed, been trashed or been deleted, the bubble indicates
that it is unavailable.

**Your backup is in your own Google Drive.** Skibo saves it right after setup
and keeps it up to date, in a hidden part of Drive that only Skibo uses. It
needs no password: whoever can sign in to your Google account can restore it,
so keep that account safe. Google could technically open it too.

Backups always include your contacts, chat history, captions and local file
locations. If an original gallery entry is still available on restore, Skibo
can reuse it. To restore attachments on a new phone, include them in the
backup before moving.

Under **You → Storage and backup** you can:

1. **Sync now**, for example before you change phones.
2. **Choose how often.** Skibo targets **3 AM on the phone’s local clock**
   daily (the default), weekly or monthly. If the phone was offline, Skibo
   checks again as soon as an allowed connection returns. Android may delay
   background work. Choose manual to sync only when you tap **Sync now**.
3. **Choose the network:** **Wi-Fi only** (the default) or **Wi-Fi or mobile
   data**. A memory card doesn't need either.
4. **Back up attachments** as well. The choices are
   **Off** (default), **Wi-Fi only**, and **Wi-Fi and cellular**. The schedule
   still follows the overall network setting. A Wi-Fi-only media archive
   waits for Wi-Fi before replacing a cloud copy. A local card works offline.
5. **Add other copies** in **Another app** or on a **Memory card**, through
   Android’s file picker. These files are sealed with a backup password. You
   type it twice, and nobody can reset it for you, so keep it somewhere safe.

**Changing your Google account:** open the menu beside it and choose **Change
Google account**. The backup and the mailbox always use the same account, so
both move. Once the new backup is complete, Skibo deletes its files in the old
account. To erase the backup without a new one, choose **Delete Drive backup**.

**Updating from 1.3.3 or older?** Skibo goes on with the Google account it has
for the backup, or else the mailbox. The next sync saves the backup without a
password. A visible backup file in Drive stays connected under **Other
copies** until you remove it, and you can delete that file yourself in Drive.

- A folder on the phone itself isn't offered: your chats are already there,
  so a copy beside them wouldn't help if the phone is lost.
- Each sync reads and verifies the connected files that are due, merges chat
  history, then updates those files. An encrypted deletion record keeps
  deliberately removed messages and files from returning. Each phone applies
  its own deletions when it next syncs. A recipient’s backup can change only
  after their phone has processed the request.
- Missing messages with no deletion record come back automatically. Files
  removed from Gallery outside Skibo also come back if a connected backup
  has the bytes. A locations-only backup cannot recreate a missing file.
  Turning attachment backup off leaves only locations and captions in the
  next backup.
- Files that are disconnected, provider version history, and independent
  copies stay outside sync. A backup that cannot be read or authenticated
  is skipped so you can check the file and its permissions.
- Copies outside Skibo’s hidden Drive storage are sealed with your backup
  password. Without it, nobody can open them: not the storage app, and not
  the makers of Skibo.
- The Drive backup needs Google Play services. A phone without them can use
  Skibo with backup files only. See [Google Drive setup](docs/google-drive.md).

**Restoring after a reinstall or on a new phone:** install Skibo and choose
the same Google account. Skibo shows whose backup it found and goes on by
itself. Your identity and chats carry over as they were at the last sync, and
undelivered text messages are sent again. Use your account on one phone at a
time. To start fresh, choose **Create a new account instead**: after you
confirm, Skibo deletes the saved backup first.

To use a backup file instead, tap **Restore from a backup file** on the page
where you type your name, and enter its password. Then go to **Storage and
backup**, add a file and choose **Connect existing backup file** to give this
phone ongoing access.

<br clear="right">

## You (your settings)

<img src="site/assets/screens/you.png" width="200" align="right" alt="The You tab">

- **Profile photo:** tap your picture, choose a photo or take one, then move
  and zoom it inside the circle. Your contacts get the new photo the next time
  their phone connects to yours.
- **Name:** tap the pencil to change it. Renaming only changes the label.
  You're still the same person to your contacts.
- **Privacy:**
  - **Messages and Calls:** choose who can reach you, **Everyone** or **My
    contacts**. With "My contacts", messages from anyone else wait quietly
    under **Message requests**, and their calls don't ring.
  - **Blocked:** see the people you've blocked and unblock them.
  - **Reset invite link:** every invite you've handed out stops working. Your
    contacts stay.
- **Appearance:** **Midnight** (dark navy, the default) or **Clear sky**
  (light).
- **Notifications:** check they're on, and choose whether message text shows
  in them. If **Lock-screen calls** appears here, Android doesn't allow it yet.
  Tap **Allow**, so that calls ring over the lock screen.
- **Ringtone:** Skibo's own or your phone's. Tap play to hear each.
- **Message tone:** hear Skibo's, or tap **Choose another** to pick any sound
  from your phone.
- **Storage and backup:** what is saved on the phone, where backups go, how often, and over which network.
- **Connections:**
  - **Network:** which contacts are connected right now, and in what way. Tap
    one to open the chat.
  - **Help my contacts connect** starts on. When enabled, your phone
    may introduce two accepted contacts, hold sealed messages and forward
    encrypted traffic between them. It can help on Wi-Fi with at least 30%
    battery or while charging. It forwards one call at a time.
  - **Google Drive mailbox** starts on and uses the same Google account as your
    backup. Connect with each contact once after setup to exchange
    mailbox addresses. The sender removes temporary encrypted message pages
    after delivery is confirmed. Attachments always wait for a direct path.
    See [mailbox setup and privacy](docs/google-drive.md).

<br clear="right">

## Staying reachable

<img src="site/assets/icons/battery.svg" width="28" align="left" alt="">

Because there's no server to wake your phone up, Skibo runs quietly in the
background. It doesn't show a notification while it does this.

- During setup, Android asks whether Skibo may **always run in the background**.
  Skibo needs a yes: without it, messages and calls can't arrive once Skibo is
  closed, so setup doesn't go on.
- **If it's turned off later,** a notification tells you, and Skibo asks for it
  before you can go on. Your chats stay as they are. If the phone's battery
  setting for Skibo is **Restricted**, change it to **Unrestricted** (**No
  restrictions** on Xiaomi phones).
- **Xiaomi, Redmi and POCO phones (MIUI):** in the phone's Settings, also turn
  on **Autostart** for Skibo and set its battery saver to **No restrictions**.
- **During a call,** Android requires a notification, so you'll see one until
  the call ends.

## If two phones can't connect

Skibo starts by looking nearby and trying saved addresses. It tries direct
IPv6 and IPv4 where available. When a direct connection fails, a mutual
contact who has enabled forwarding may be able to help with a live link.
The app can also leave sealed messages in a public directory, with a helper
or in the sender’s Drive mailbox.

An attempt usually lasts about 30 seconds. Foreground retries wait 1, 2, 4,
then 8 minutes and finally 10 minutes between attempts. Background retries
can wait 15 minutes. A network change may trigger an earlier attempt.

- Open the chat on both phones and tap **Try now**. If possible, try a
  different network on one of the phones.
- Check that a mutual contact has **Help my contacts connect** on under **You →
  Connections**. Both phones need a working path to that contact for a call.
- If discovery is blocked or the saved addresses are stale, open the chat’s
  **⋮ → Share connection link**. Send it privately. The other person can
  open it or paste it under **Add contact** and tap **Reconnect**. The link
  is for that contact and lasts 10 minutes. It supplies address hints and
  cannot override a firewall. A new invite is usually unnecessary.

### How phones find each other

Skibo uses local Wi-Fi discovery and the public BitTorrent distributed hash
table (DHT). Each phone publishes a signed, encrypted contact note. People
with the necessary invite or contact details can find the note and learn
the phone’s addresses. Directory nodes see network addresses, lookups,
encrypted bytes and timing. The app uses public bootstrap hostnames when
its own address cache is empty or stale. It does not serve the DHT for
strangers. Directory access currently needs IPv4 connectivity. An already
known direct IPv6 path can work independently.

The whole method, with figures, is described in
[docs/skibo-connection-protocol.pdf](docs/skibo-connection-protocol.pdf).

<details>
<summary><b>Home devices (advanced)</b></summary>

A computer at home that's always on can help your phones find each other on
networks that block the phone book. Run the home program on it
(`dart run tool/skibo_home.dart`, which needs the Dart SDK). Then add the
computer's address on each phone under **Network → ⋮ → Home devices**. It
never passes on your messages or calls.

</details>

## Privacy and safety

<table>
  <tr>
    <td width="50%" valign="top"><img src="site/assets/icons/lock.svg" width="28" alt=""><br><b>End-to-end encrypted.</b> Every message gets a new key. Calls are encrypted too.</td>
    <td width="50%" valign="top"><img src="site/assets/icons/phone.svg" width="28" alt=""><br><b>Stored on your phone.</b> History and contacts are encrypted on your phone. Delivery may leave temporary encrypted copies elsewhere. Your backup is in your own Google Drive.</td>
  </tr>
  <tr>
    <td valign="top"><img src="site/assets/icons/eye.svg" width="28" alt=""><br><b>Your internet address.</b> As with any direct call, the people you talk to can see your phone's internet address. So can contacts who help, and the computers of the public phone book, which can also observe timing and traffic volume.</td>
    <td valign="top"><img src="site/assets/icons/alert.svg" width="28" alt=""><br><b>Not for emergencies.</b> Skibo can't call emergency services.</td>
  </tr>
</table>

- **Safety number.** To be sure you're talking to the right person, compare
  the safety number on their contact page with theirs, in person. Then turn on
  **Marked as verified**.
- **Blocking** stops everything from that person: messages, calls and
  strands. They aren't told, but they might guess, because their messages stay
  at "Waiting to send".
- **Without a backup,** losing your phone or uninstalling Skibo loses your
  messages and contacts for good.

## Good to know

- **Delivery can be delayed.** A directory entry can expire, a helper can go
  offline and a Drive file can be removed. Check for two ticks to know
  that the other phone confirmed delivery.
- **Some networks block every live path.** A call requires a direct path or
  an available mutual helper. When all message paths fail, the outbox waits.
- **Both phones need the same version.** Phones with Skibo 1.1 don't connect to
  phones with 1.0, so update both.
- **Group chats and an iPhone version aren't available yet.**
- **Every release** is built from this source code by GitHub Actions and
  signed with the same key, so updates install over the top. The
  [releases page](https://github.com/masud70/skibo/releases) lists each APK's
  SHA-256 checksum.

<details>
<summary><b>Building from source</b></summary>

You need Flutter (3.50 or newer) and the Android SDK.

```sh
flutter pub get
flutter analyze
flutter test
(cd packages/skibo_link && flutter pub get && flutter analyze && flutter test)
flutter build apk --release --split-per-abi \
  --target-platform android-arm,android-arm64 \
  --obfuscate --split-debug-info=build/symbols
```

Without a release key, the APK is signed with your debug key, which is fine for
trying it out. The screenshots in this README and on the website are drawn from
the app's own screens with made-up people:
`flutter test tool/screenshots/screens_test.dart`.

**Releasing** (maintainers): push a tag such as `v1.1.0`. The *Release*
workflow runs the tests, builds and signs the APKs, and publishes them on the
releases page. The *Website* workflow publishes `site/` to GitHub Pages
whenever it changes.

</details>
