# Google Drive mailbox: set-up at Google (once)

When a contact can't be reached, Skibo can leave the sealed message in the
sender's own Google Drive, and the contact's phone picks it up there.

Google lets an app write to someone's Drive only if it knows the app. So the
app's maker registers Skibo at Google **once**. It takes about ten minutes and
costs nothing. People who use Skibo don't do any of this: they turn on
**You → Google Drive mailbox** and tap **Allow**.

Until it's done, everything else in Skibo works. The switch only says "Google
doesn't know this app yet".

## What you need

A Google account, and these two values. They're how Google recognizes Skibo:

| | |
| --- | --- |
| Package name | `app.skibo.messenger` |
| SHA-1 of the release key | `90:15:60:A9:68:9B:BD:3D:9D:46:8C:6D:67:89:A8:EC:10:E3:33:3F` |

The SHA-1 isn't a secret. Anyone can read it from the published app.

## Steps

1. **Make a project.** Open <https://console.cloud.google.com> and sign in.
   At the top, open the project list, choose **New project**, name it `Skibo`
   and create it. Make sure it's the selected project from here on.
2. **Turn on Google Drive for it.** Go to **APIs & Services → Library**, search
   for **Google Drive API**, open it and choose **Enable**.
3. **Say what the app is.** Open **Google Auth Platform** in the menu and
   choose **Get started**:
   - App name: `Skibo`. Support email: yours. People see both when Skibo asks
     them for permission.
   - Audience: **External**.
   - Contact email: yours. Only Google uses it.
4. **Say what it may do.** Under **Data Access**, choose **Add or remove
   scopes**, tick the one that ends in `/auth/drive.file`, then **Update** and
   **Save**. Don't add others: this one covers only the files Skibo makes
   itself, so Google doesn't have to check the app first.
5. **Register the Android app.** Under **Clients**, choose **Create client**,
   type **Android**, and enter the package name and the SHA-1 from above.
   There's nothing to copy back: the code needs no ID and no key.
6. **Publish it.** Under **Audience**, choose **Publish app**, so that the
   status is **In production**. Skip this and only up to 100 people that you
   list by hand can use it, and they have to allow it again every week.

Google can take a few minutes, sometimes a few hours, to know about it
everywhere.

## Check that it works

On a phone with a Skibo release build, turn on **You → Google Drive mailbox**,
choose an account and tap **Allow**. Skibo writes a small file, reads it back
the way a contact would, and removes it again. "The mailbox is ready" means
all of that worked.

| Skibo says | What to do |
| --- | --- |
| Google doesn't know this app yet | Check the package name and SHA-1 (step 5) and that the Drive API is on (step 2). Then wait a little. |
| This Google account can't share files by link | A school or company has forbidden it. Use another account. |
| This needs Google Play services | The phone has none, so the mailbox can't work on it. |

## If you build Skibo with another key

Google knows an app by its key. A build signed with your debug key needs its
own Android client in step 5, with that key's SHA-1:

```sh
keytool -list -v -keystore ~/.android/debug.keystore -alias androiddebugkey -storepass android
```

## What is in the Drive, and who can read it

- One folder, **Skibo mailbox**, with one small file for each contact that
  mail was left for.
- Whoever has a file's link can download it, but only that contact's phone can
  open what's in it. The link goes to that contact alone, over the encrypted
  connection between the two phones.
- The contact needs no Google account to read it.
- Skibo can't see anything else in the Drive.
- Turning the mailbox off removes the folder and gives the permission back.

## Limits

Google allows each project 1,000,000 units of work a minute. Leaving a message
takes 50 (a contact's first one 100), and picking it up takes none. That's
about 20,000 messages a minute for all Skibo users together. Only
messages that don't get through any other way within about two minutes go here,
so it's rarely used. If the limit is ever reached, Google says "later", nothing
is charged, and Skibo tries again.
