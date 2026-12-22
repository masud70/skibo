# Skibo

**Chats, voice calls and video calls, straight from your phone to your
contacts' phones, with no servers in between.**

Most messengers send everything through a company's computers. Skibo doesn't
have any. Your messages and calls go directly to the person you're talking to,
encrypted end to end. Your contacts, messages and call history are kept only on
your phone.

- **No servers.** Nobody, including the makers of Skibo, can store or read
  your messages.
- **No phone number, no email, no account.** You just pick a name.
- **Invite only.** People can reach you only if you've given them your invite.

Version 1.0.0 · Android 7.0 or newer

## Getting started

1. **Install Skibo.** It isn't in the Play Store yet. Open the Skibo app file
   (APK) on your phone. If Android asks, allow installing apps from that source.
2. **Accept the terms.** They're short, in plain words, and you can read them
   again any time under **You → Terms**.
3. **Type your name** and tap **Start**.
4. **Say yes when Android asks** to allow notifications and to let Skibo run
   in the background. Without these, you'll only get messages and calls while
   Skibo is open (see [Staying reachable](#staying-reachable)).

## Adding contacts

Skibo has no directory to search, so you swap invites with people you know.

- **Share your invite:** tap the QR code icon at the top of **Chats**. Let the
  other person scan the code with their phone's camera, or tap **Share invite
  link** and send it to them.
- **Use someone else's invite:** scan their code with your camera, or tap the
  **Add contact** button on **Chats** and paste their link.

When someone adds you with your invite, they show up as a request. You decide
whether to **Accept**. Replying to them accepts them too.

## Chatting

- Under each message you send, you can see how far it got:
  - **Waiting to send:** the other phone can't be reached yet. Skibo keeps
    trying.
  - **Sent:** it's on its way.
  - **Delivered:** it reached their phone.
- A **green dot** on a contact's picture means your phones are connected right
  now.
- **Long-press a chat**, or open the **⋮** menu inside it, to view, block or
  delete the contact.

## Calls

- **To call:** tap the phone or camera button at the top of a chat.
- **Incoming calls** ring with your phone's ringtone and follow your silent and
  vibrate settings. On a locked phone, Skibo's call screen shows over the lock
  screen. Press the power button to silence a call.
- **During a call:** mute, turn on the speaker, or, in a video call, turn your
  camera off or switch cameras.
- **Calls tab:** your call history. Tap a call to call back. Calls you missed
  also get a notification.

## Strands

Share a photo or a few words with all your contacts. A strand disappears from
every phone after 24 hours. A coloured ring around a contact's picture means
they have a strand you haven't seen yet. Open your own strand to see who has
seen it.

## You (your settings)

- **Profile photo:** tap your picture, choose a photo or take one, then move
  and zoom it inside the circle. Your contacts get the new photo the next time
  their phone connects to yours.
- **Name:** tap the pencil to change it. Renaming only changes the label.
  You're still the same person to your contacts, and nothing needs to be set
  up again.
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
- **Background:** keep Skibo reachable when it's closed.
- **Network:** how many Skibo phones yours can see right now.

## Staying reachable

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

1. **Open Skibo on both phones** and wait a few seconds. Phones on the same
   Wi-Fi find each other on their own. (Guest Wi-Fi networks sometimes keep
   devices apart.)
2. **Send a connection link.** In the chat, open the **⋮** menu, choose
   **Share connection link**, and send it to the other person privately, for
   example in another messaging app. They open it, or paste it under **Add
   contact** and tap **Reconnect**. A link works for 10 minutes and can't be
   used by anyone else.
3. **When one phone moves between Wi-Fi and mobile data,** let the phones
   connect once while they're on the same Wi-Fi. After that they usually find
   each other again on their own.
4. **Still nothing?** Turn Wi-Fi off and on again on both phones.

**Home devices (advanced).** A computer at home that's always on can help your
phones find each other when their addresses change. Run the home program on it
(`dart run tool/skibo_home.dart`, which needs the Dart SDK). Then add the
computer's address on each phone under **Network → ⋮ → Home devices**. It
never passes on your messages or calls.

## Privacy and safety

- **End-to-end encrypted.** Every message gets a new key. Calls are encrypted
  too.
- **Safety number.** To be sure you're talking to the right person, compare
  the safety number on their contact page with theirs, in person. Then turn on
  **Marked as verified**.
- **Blocking** stops everything from that person: messages, calls and
  strands. They aren't told, but they might guess, because their messages stay
  at "Waiting to send".
- **The people you talk to can see your phone's internet address,** as with
  any direct call. Your phone also helps other Skibo phones find each other.
- **There's no backup.** If you lose your phone or uninstall Skibo, your
  messages and contacts are gone for good.

## Good to know

- **Messages are delivered when both phones are reachable at the same time.**
  Until then, they wait on the sender's phone.
- **Some networks block direct connections** between phones. Calls can't
  connect over those, and messages wait until the phones meet on a network
  that allows it.
- **Group chats and an iPhone version aren't available yet.**
