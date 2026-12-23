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
  <b>Chats, voice calls and video calls, straight from your phone to theirs.</b><br>
  No servers. No phone number. No account.
</p>

<p align="center">
  <a href="https://github.com/masud70/skibo/releases/latest/download/skibo-arm64.apk"><img alt="Download for Android" src="https://img.shields.io/badge/Download-Android%20APK-7FD4FF?style=for-the-badge&labelColor=0B1530"></a>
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

Most messengers send everything through a company's computers. Skibo doesn't
have any. Your messages and calls go directly to the person you're talking to,
encrypted end to end, and your chats are kept on your phone.

<table>
  <tr>
    <td width="33%" valign="top"><img src="site/assets/icons/server-off.svg" width="32" alt=""><br><b>No servers</b><br>Nobody, including the makers of Skibo, can store or read your messages.</td>
    <td width="33%" valign="top"><img src="site/assets/icons/no-number.svg" width="32" alt=""><br><b>No phone number</b><br>No number, no email, no account. You just pick a name.</td>
    <td width="33%" valign="top"><img src="site/assets/icons/invite.svg" width="32" alt=""><br><b>Invite only</b><br>People can reach you only if you've given them your invite.</td>
  </tr>
</table>

Android 7.0 or newer · About 16 MB · Free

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

<img src="site/assets/screens/welcome.png" width="220" align="right" alt="The first screen: pick a name">

1. **Install Skibo.** It isn't in the Play Store yet.
   [Download the APK](https://github.com/masud70/skibo/releases/latest/download/skibo-arm64.apk)
   on your phone and open it. If Android asks, allow installing apps from that
   source. (For an older 32-bit phone, take `skibo-arm32.apk` from the
   [releases page](https://github.com/masud70/skibo/releases).)
2. **Accept the terms.** They're short, in plain words, and you can read them
   again any time under **You → Terms**.
3. **Type your name** and tap **Start**. Moving from another phone? Tap
   **Restore a backup** instead (see [Storage and backup](#storage-and-backup)).
4. **Say yes when Android asks** to allow notifications and to let Skibo run
   in the background. Without these, you'll only get messages and calls while
   Skibo is open (see [Staying reachable](#staying-reachable)).

<br clear="right">

## Adding contacts

<img src="site/assets/icons/invite.svg" width="28" align="left" alt="">

Skibo has no directory to search, so you swap invites with people you know.

- **Share your invite:** tap the QR code icon at the top of **Chats**. Let the
  other person scan the code with their phone's camera, or tap **Share invite
  link** and send it to them.
- **Use someone else's invite:** scan their code with your camera, or tap the
  **Add contact** button on **Chats** and paste their link.

When someone adds you with your invite, they show up as a request. You decide
whether to **Accept**. Replying to them accepts them too.

## Chatting

<img src="site/assets/icons/chat.svg" width="28" align="left" alt="">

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
| **Messages only** | There's no way for a call right now, but messages get through. They take a little longer. |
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

<img src="site/assets/screens/backup.png" width="200" align="right" alt="Storage and backup: Google Drive and a memory card">

**Everything is stored on your phone.** Each message, contact and setting is
saved there, encrypted, the moment it's sent, received or changed. That's
where Skibo keeps your chats; there's nothing to turn on.

**A backup is a copy somewhere else,** for when you lose or change phones. It's
off until you turn it on, and once you have a contact, Skibo asks you once
whether you'd like one. Under **You → Storage and backup**:

1. **Set a backup password** and type it twice. You'll need it to restore, and
   nobody can reset it for you, so keep it somewhere safe.
2. **Add a place.** Choose **Google Drive**, **another app** that keeps files
   (OneDrive, Dropbox and so on) or a **memory card**. On Android's "save to"
   screen, Google Drive and other apps are under **☰** at the top left. As
   soon as a place is added, everything on your phone is backed up there.
   Add as many places as you like; each gets its own copy.
3. **Choose how often:** daily (the default), weekly, monthly, or only when you
   tap **Back up now**.
4. **Choose the network:** **Wi-Fi only** (the default) or **Wi-Fi or mobile
   data**. A memory card doesn't need either.

You can also **change the password** (every place gets a new backup sealed
with it), **remove a place**, or **turn off backup**, which forgets the places
and the password. Backup files already made stay where they are.

- A folder on the phone itself isn't offered: your chats are already there,
  so a copy beside them wouldn't help if the phone is lost.
- Each backup replaces the last one in its place, so it doesn't pile up.
- A backup is sealed with your password. Without it, nobody can open it: not
  Google, not the storage app, and not the makers of Skibo.
- **Google Drive not listed?** It has to be installed on the phone (on
  Xiaomi phones with a second space, in the space you use Skibo in). Skibo
  offers to open its Play Store page.

**Restoring on a new phone:** install Skibo, accept the terms, then tap
**Restore a backup** on the first screen. Choose the backup file and enter your
password. You're the same person to your contacts, with your chats, and
anything that hadn't been delivered is sent again. Your password carries
over; add a place again to keep backing up.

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
  in them. If **Lock-screen calls** appears here, turn it on so calls can ring
  over the lock screen.
- **Ringtone:** Skibo's own or your phone's. Tap play to hear each.
- **Message tone:** hear Skibo's, or tap **Choose another** to pick any sound
  from your phone.
- **Background:** keep Skibo reachable when it's closed.
- **Storage and backup:** what is saved on the phone, where backups go, how often, and over which network.
- **Connections:**
  - **Network:** which contacts are connected right now, and in what way. Tap
    one to open the chat.
  - **Help my contacts connect:** when two of your contacts can't connect
    directly, your phone passes their sealed messages and calls on. It can't
    read them. It does this only on Wi-Fi, for one call at a time, and not when
    the battery is low. On unless you turn it off.
  - **Google Drive mailbox:** lets a message wait in your own Google Drive when
    the other phone can't be reached (see
    [below](#if-two-phones-cant-connect)). Off until you turn it on.

<br clear="right">

## Staying reachable

<img src="site/assets/icons/battery.svg" width="28" align="left" alt="">

Because there's no server to wake your phone up, Skibo runs quietly in the
background. It doesn't show a notification while it does this.

- Android asks once whether Skibo may **always run in the background**. If you
  said no, Skibo can only receive while it's open, and **You → Background**
  shows "Needs permission". Turn the switch on to be asked again.
- **Xiaomi, Redmi and POCO phones (MIUI):** in the phone's Settings, also turn
  on **Autostart** for Skibo and set its battery saver to **No restrictions**.
- **During a call,** Android requires a notification, so you'll see one until
  the call ends.

## If two phones can't connect

You don't have to do anything: Skibo tries these ways by itself, the best one
first.

1. **Directly:** over the same Wi-Fi, or over the internet from anywhere, on
   Wi-Fi or mobile data. This works between most networks.
2. **Through a contact you both have,** whose phone is on Wi-Fi. Calls work
   this way too.
3. **Messages another way,** when neither works: the message waits, sealed, in
   the public phone book (see [How it works](#how-phones-find-each-other)), on
   a contact's phone, or in your Google Drive. Their phone picks it up there.
4. **Again later:** after 1, 2, 4 and 8 minutes, then every 10 minutes, and at
   once when a phone changes its network or you open the chat.

What you can do to help:

- **Open Skibo on both phones** and wait half a minute.
- **Use Wi-Fi on one of them.** Two phones that are both on mobile data are
  the hardest to connect, because many mobile networks block it.
- **Add a contact you both know.** The more contacts you share, the more often
  one of their phones can help.
- **Turn on the Google Drive mailbox** under **You → Connections**, so that
  messages also wait for someone whose phone is off for a day.
- **Send a connection link.** In the chat, open the **⋮** menu, choose
  **Share connection link**, and send it to the other person privately, for
  example in another messaging app. They open it, or paste it under **Add
  contact** and tap **Reconnect**. A link works for 10 minutes and can't be
  used by anyone else. You need this only on networks that block the phone
  book.

### How phones find each other

There's no Skibo server that knows where your phone is. Skibo uses a public
phone book instead: the one that millions of BitTorrent programs around the
world have kept together for years. Your phone leaves a small sealed note in it
that says where it is now. Only your contacts know where to look for the note,
and only they can open it. When your phone changes networks, it writes a new
note, and the connection is back within seconds.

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
    <td width="50%" valign="top"><img src="site/assets/icons/phone.svg" width="28" alt=""><br><b>Stored on your phone.</b> Contacts, chats and calls stay on your phone, encrypted, plus an encrypted backup only if you turn it on.</td>
  </tr>
  <tr>
    <td valign="top"><img src="site/assets/icons/eye.svg" width="28" alt=""><br><b>Your internet address.</b> As with any direct call, the people you talk to can see your phone's internet address. So can contacts who help, and the computers of the public phone book, but those never see your name or what's in a note.</td>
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

- **Your phones don't have to be online at the same moment.** A sent message
  waits for the other phone, sealed, for about two hours after yours goes
  offline. In your Google Drive, if you turn the mailbox on, it waits as long
  as it takes.
- **Some networks block direct connections** between phones, most often when
  both are on mobile data. Then a call needs a contact you both have, and
  messages take a few seconds longer.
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
flutter test                       # the tests
flutter build apk --release --split-per-abi \
  --target-platform android-arm,android-arm64 \
  --obfuscate --split-debug-info=build/symbols
```

Without a release key, the APK is signed with your debug key, which is fine for
trying it out. The screenshots in this README and on the website are drawn from
the app's own screens with made-up people:
`flutter test tool/screenshots/screens_test.dart`.

**Releasing** (maintainers): push a tag such as `v1.0.1`. The *Release*
workflow runs the tests, builds and signs the APKs, and publishes them on the
releases page. The *Website* workflow publishes `site/` to GitHub Pages
whenever it changes.

</details>
