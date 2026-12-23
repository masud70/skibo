# Skibo's new connection protocol: where things stand

*23 December 2026, about 08:15. Nothing is committed, pushed or released yet.
Your two phones still have Skibo 1.0.1, untouched.*

## In short

- The protocol from [skibo-connection-protocol.pdf](skibo-connection-protocol.pdf)
  is built as its own module, and Skibo uses it.
- All automatic tests pass. Two emulators send messages to each other and show
  all four kinds of ticks.
- Right now I'm fixing a problem the emulators showed: a phone sometimes writes
  its note in the phone book again when nothing has changed.
- I'm waiting for you for three things (see [Waiting for you](#waiting-for-you)).
- About 3 hours of work are left. About 1 hour of it needs your phones or your
  Google set-up. Earlier I said 1 to 1.5 hours. That was too low: the emulators
  found a new problem, and I underestimated the website and PDF texts.

## What is done

### 1. The module: `packages/skibo_link`

Any part of the app can call it:

| To | Call |
| --- | --- |
| connect to a contact | `connect(contact)` |
| send a message, now or as soon as there is a way | `sendMessage(...)` |
| send data while connected, such as "typing" | `sendData(...)` |
| call | `call(contact, video: ...)` |
| know how things stand | `status(contact)`: Active now (and which way), Connecting…, Messages only, Offline, Connects when you chat |

How it reaches a contact, the best way first:

1. Same Wi-Fi, or the addresses where the contact was last.
2. The contact's new address, from the public phone book: BitTorrent's, used
   read-only, with one sealed note per phone.
3. Directly over IPv6 or IPv4. This includes strict mobile networks, but never
   more than 128 ports are tried.
4. Through a contact you both have. Only on Wi-Fi, one call at a time, and not
   under 30% battery unless the phone is charging.
5. Messages only: through the phone book, a contact's phone, or your own
   Google Drive.
6. Again after 1, 2, 4 and 8 minutes, then every 10 minutes.

All of it uses one UDP port (47801).

### 2. In the app

- **Ticks:** a clock means waiting, one grey tick sent, two grey ticks
  delivered, two blue ticks seen. People you haven't accepted yet don't get
  "seen".
- **Top of a chat:** "Active now · Same Wi-Fi" (or "Direct, IPv6", "Direct,
  IPv4", "Through *name*"), "Connecting…", "Messages only · Next try in 2 min",
  "Offline".
- **Call buttons are off** when a call isn't possible. A line says "Calls need
  a connection. Next try in N min.", with a **Try now** button.
- **Network screen:** only your contacts, the best connected first, "Active
  now" in green. A tap opens the chat.
- **You → Connections:** "Help my contacts connect" (on by default) and
  "Google Drive mailbox" (off by default).
- The old connection code is gone. Phones with 1.0.x can't connect to the new
  version, which you said is fine. Data from 1.0.1 is kept: I checked on an
  emulator that the account and chats are still there after updating from
  1.0.1.

### 3. Made for many users

- There's no server, so nothing central slows down when more people join.
- Each phone only uses its own note and its contacts' notes, 728 bytes each.
  When phones can't connect, it also leaves small sealed message pages.
- Skibo phones only ask the phone book. They never store anything for
  strangers.
- Only a few contacts are tried at the same time. With many contacts, the rest
  show "Connects when you chat", and opening the chat connects within a moment.
- The phone looks at its note every 5, 15 or 60 seconds. It looks less often
  on mobile data and in the background.
- Phones help only their own contacts.

### 4. Problems found and fixed today

| Problem | Now |
| --- | --- |
| A search in the phone book stopped too early, so two phones often didn't find the same members | Two phones find 7 of the same 8 members (before: 4). The first copy of a note arrives after 0.5 s (before: 1.3 s). |
| A ring could get lost when the phone wrote its own note at the same moment | Fixed, with a test |
| After two rings in a row, the check for the first one put its old line back over the new one | Fixed, with a test that fails on the old code |
| A deleted contact could come back through an old "hello" | Only using the invite again brings them back |
| A rare crash when a late answer arrived | Fixed |
| On weak mobile data, with slow answers, nothing was found | Message and link after 9 to 20 s, even with 1 to 2 s per answer (on a pretend network) |
| Adding a contact with an invite took 19 to 23 s | 7 to 8 s on the real phone book. 12 s between the two emulators (before: 20 to 25 s). |

### 5. Texts

- **New:** [google-drive.md](google-drive.md), the Google set-up in 6 steps.
- **Terms:** new parts about the phone book, helping contacts and the Drive
  mailbox. It's a new version of the terms, so every user is asked to accept
  them again.
- **README:** the ticks, the line at the top of a chat, the call buttons, the
  new settings, a new "If two phones can't connect", "How phones find each
  other", privacy, and "Good to know".

### 6. Test results

| What | Result |
| --- | --- |
| Module tests | 85 of 85 pass (07:59) |
| App tests | 94 of 94 pass (07:55) |
| Code check | no issues |
| Two emulators, Noah → Emma | "Waiting" at once, sent after 2 to 4 s, on Emma's phone after 6 to 8 s, delivered after 18 to 20 s |
| Emma → Noah (her reply) | sent after 2 s, arrived after 6 to 8 s, seen after 13 to 14 s |
| Call buttons on both emulators | off while "Messages only": they can't be pressed |
| Earlier, on your two phones (a test version, before the module) | direct link 8 of 8 times over IPv6, 8 of 8 over IPv4 |

Some changes came after the last full test run: extra log lines, the terms and
the README. The tests still have to run again.

## Where I'm stuck or waiting

### Waiting for you

1. **Installing on your phones** (the Xiaomi and the Samsung). I asked at
   07:25. Your chats stay. An updated phone only connects to phones with the
   new version. The Xiaomi will ask you to approve the install.
2. **The Google set-up** for the Drive mailbox: about 10 minutes, with the
   steps in [google-drive.md](google-drive.md). Until then, the switch says
   "Google doesn't know this app yet". Everything else works.
3. **Later:** the version number and your go-ahead to commit, push and
   release. The README already says "1.1", but the app still says 1.0.1.

### Can't be checked without your phones

Two emulators on one Mac can't connect directly to each other, so they only
ever show "Messages only". These are not tested with the new version yet:

- a direct link and a call,
- help through a contact's phone,
- mobile data, and switching between Wi-Fi and mobile data,
- battery and data use, and phones that sleep for hours.

### Being fixed right now

Sometimes a phone writes its note again when nothing has changed. Each write
costs a few kilobytes. With many users and many hours that adds up, so I'm
fixing it before the test on your phones:

1. **About 1 in 100 phone-book members gives a wrong address** for the phone.
   On the real phone book that was 8 of 865 answers. One such answer made the
   phone think for 12 seconds that its network had changed, which cost two
   needless writes. Fix: go by what most members say.
2. **"They forgot it":** one emulator wrote its note 4 times in about 75
   seconds. Each time, a member that keeps the note said it had nothing. Some
   phone-book programs may simply not repeat the note's number when asked
   "anything newer?". Fix: ask that member once more before writing, and write
   again only when fewer than 4 members still keep the note.
3. A contact who rang could put back old lines that the owner had already read
   and removed. Fix: each phone checks only its own line.

### Not settled yet

**The built-in list of phone-book members**, where a new phone starts, has to
be replaced before anything is published. Today's list includes home
computers, and their addresses must not go into a public repository. The new
list will hold only computers in data centres. The first search found 69, but
only 10 had been there for more than an hour. I'll run a second search after
08:16. If fewer than 40 have lasted, I'll search longer.

## What is left

| # | Task | Who | Time |
| --- | --- | --- | --- |
| 1 | Finish the three fixes above, with tests. Run all tests. Watch the emulators for 10 minutes. | me | 45 min |
| 2 | The new list of phone-book members, and its test | me | 20 min |
| 3 | Website text, the protocol PDF (new rhythm, "seen", the Drive mailbox is built now), a README for the module, module tests in the release workflow, `.gitignore`. One README sentence: the Drive mailbox works only after the two phones have been connected once. | me | 50 min |
| 4 | Install and test on your phones: Wi-Fi, mobile data, switching, calls, how fast they reconnect, data use | me, after your yes | 40 min |
| 5 | Test the Drive mailbox for real | after your Google set-up | 15 min |
| 6 | Remove the temporary log lines, and a last code review | me | 15 min |
| 7 | Version number, commit, push, release | when you say so | 10 min |

## Good to know

- When both phones are on mobile data and the network gives them no IPv6, a
  direct link is often impossible. Then a call needs a contact you both have,
  on Wi-Fi. Otherwise it's messages only.
- The Drive mailbox works between two phones that have been connected at least
  once since it was turned on. That's when they swap the link to their file.
- When phones can't connect directly, "Delivered" appears about 10 seconds
  after the message arrives. The answer is picked up at the next look, every
  12 seconds while chatting.
- Two emulators are running on the Mac for the tests. I'll stop them when I'm
  done.

## Where to find things

- The module: [packages/skibo_link](../packages/skibo_link)
- How the protocol works: [skibo-connection-protocol.pdf](skibo-connection-protocol.pdf)
- The Google set-up: [google-drive.md](google-drive.md)
