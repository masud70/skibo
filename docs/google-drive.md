# Set up Google Drive for Skibo

Skibo asks for one Google account during setup and uses it for two things. The backup stores a copy of the account and its chats in Drive’s hidden app data folder. The mailbox holds encrypted messages until contacts can receive them. Google asks for both permissions on one screen. The backup’s permission is required, the mailbox’s can be refused. Only phones without Google Play services can go on without a Google account.

The backup in the hidden folder has no password. Anyone who can sign in to the Google account can restore it, and Google could technically open it. Backup files in other places are encrypted with a password.

## Register the Android clients

Use a Google account that can administer the project. You can keep passwords, access tokens, private keys and downloaded credentials private. Skibo uses the Android package name and the fingerprint of the certificate that signed the installed APK.

1. Create or choose a project in [Google Cloud Console](https://console.cloud.google.com/). In that project, enable the [Google Drive API](https://console.cloud.google.com/apis/library/drive.googleapis.com).
2. Open [Google Auth Platform](https://console.cloud.google.com/auth/overview) and choose **Get started** if prompted. Set the app name to **Skibo**. Enter a support address and developer contact email. Choose **External** for personal Google accounts.
3. Under **Audience**, a project in **Testing** works only for the accounts listed as **Test users**. Skibo can’t be set up without a Google account, so nobody else gets past the first screens. For tests, add each Google account you will use. Before others install Skibo, choose **Publish app**. [Google’s consent setup guide](https://developers.google.com/workspace/guides/configure-oauth-consent) covers the branding and audience settings.
4. In the same project, open [Data Access](https://console.cloud.google.com/auth/scopes) → **Add or remove scopes**. Keep `https://www.googleapis.com/auth/drive.file` checked for the mailbox. Add `https://www.googleapis.com/auth/drive.appdata` for the backup. Click **Update**, then **Save**. Verify that both appear in Data Access. These settings apply to the whole project. See [Drive scopes](https://developers.google.com/workspace/drive/api/guides/api-specific-auth).
5. Under **Clients → Create client**, choose **Android**. Register one client for each package and signing certificate below. Use distinct names such as *Skibo release* and *Skibo device tests*. Follow [Create an Android OAuth client](https://developers.google.com/workspace/guides/create-credentials) if the console layout differs.

| Installed build | Package | Signing certificate SHA-1 |
| --- | --- | --- |
| Signed release | `app.skibo.messenger` | `90:15:60:A9:68:9B:BD:3D:9D:46:8C:6D:67:89:A8:EC:10:E3:33:3F` |
| Isolated test build signed with this Mac’s debug key | `app.skibo.linktest` | `AB:13:00:BA:65:5E:AE:CD:96:AF:06:B8:A3:19:13:00:6A:60:51:E0` |

For a different machine, signing key or distribution service, verify the actual APK with `apksigner verify --print-certs <apk>`. Register its package and signing certificate. The fingerprint describes the signer and differs from the file’s download checksum. The app uses Google Play services on Android. There is no client secret to paste into this repository.

All clients of the project share its hidden folder and permissions. A test build signed in to the same Google account can see and delete the backups of the release, and revoking access in one app revokes it in both. Test with an account of its own, or give the test build another file name prefix in `lib/core/drive_backup.dart`.

## Verify a hidden backup

1. Install Skibo and tap **Continue with Google**. Choose a test account, allow both permissions and create an account. The first backup is made at once, on any network.
2. Open **You → Storage and backup** and check the last sync time. Drive stores one encrypted archive per Skibo identity in the account’s [app data folder](https://developers.google.com/workspace/drive/api/guides/appdata). The archive is hidden from My Drive and cannot be shared by link. The mailbox folder remains visible. Earlier visible backup files stay where they are.
3. Reinstall Skibo and choose the same Google account. Skibo shows whose backup it found and restores it after five seconds. It waits for a tap if there are several backups, if one is larger than 20 MB, or if Skibo 1.3.3 saved it with a password. **Restore from a backup file** on the next page is for earlier visible files.
4. **Create a new account instead** deletes the saved backups and their mailbox folders after confirmation.
5. In the menu beside the Google account, **Change Google account** moves the backup and the mailbox. The old account is cleaned up and its access revoked once the new backup is complete. **Delete Drive backup** permanently deletes the archive for this identity after confirmation and stops automatic backups. It leaves the mailbox and chats on the phone alone.

## Verify the mailbox on the phones

1. Open the registered build, then **You → Connections**. After setup, **Google Drive mailbox** is on without another question. If its permission was refused, turn the switch on and review it. Skibo creates a temporary file of random bytes, checks that a link reader can fetch it and attempts to remove it.
2. Open the chat on both phones. Wait for **Active now** after enabling the mailbox. Skibo exchanges file IDs and acknowledges them over a live link. A previous connection before enabling the mailbox is insufficient.
3. To test both directions, enable it on both phones. A recipient can read a contact’s shared file without signing in. Sending a reply or receipt through Drive requires a mailbox on the returning phone. A working direct link, helper or directory can also carry the reply.
4. Test with synthetic messages and a network where other paths are unavailable. A sent tick confirms that the page left the phone. A delivered tick requires confirmation from the recipient. A faster route may complete delivery before Drive is used.
5. Turning the mailbox off stops new uploads and requests removal of the app’s mailbox folder. If cleanup fails, follow the in-app prompt or remove the **Skibo mailbox** folder in Drive. Keep backup files separate.

## What is temporary

Skibo 1.3.0 keeps one small address file per accepted contact. While mail is waiting, it points to a separate, encrypted message page. This keeps older mailbox contents out of the address file’s revision history. Both phones need 1.3.0 to read these addresses.

A confirmation can come through any working path. On the sender’s next successful Drive update, Skibo removes the confirmed message from the page and deletes the previous page file. It retains unconfirmed items. When all messages have arrived, the address file is empty and reusable. A page containing only acknowledgements can stay until the next live link or for up to a day before cleanup is due. The sender retries when Drive becomes reachable again. If a phone never comes back online, a receipt never returns or an account loses authorization, immediate cleanup is impossible.

Only an encrypted notice for an attachment travels this way. The file body, preview and local path stay out of the mailbox. Attachments can be part of the backup instead. Turning the mailbox off clears the mailbox files and keeps the authorization for the backup.

## Privacy and availability

Each accepted contact gets a small file in the sender’s **Skibo mailbox** folder. The app grants **anyone with the link** read access. Anyone who gets that link can download the encrypted bytes. File sharing can expose account details such as the owner's name, along with file size and access times. Only the intended recipient has the keys needed to read the message. A shared file can be overwritten, deleted or made inaccessible. Keep invitations and file IDs private.

| Symptom | Check |
| --- | --- |
| Google doesn’t recognize this app | Confirm the selected project, Drive API, actual package and installed certificate fingerprint. Allow time for a newly registered client to propagate. |
| Access blocked, Skibo has not completed the Google verification process | In the same project as the installed client, go to [Audience](https://console.cloud.google.com/auth/audience) → **Test users → Add users**. Add the exact account selected on the phone, save and reopen the prompt. While [Testing](https://support.google.com/cloud/answer/15549945?hl=en), adding the Android client alone is insufficient. |
| Sign-in needed | Review the permission again on the phone. |
| Link sharing is blocked | Check whether the organization allows sharing by link. Use a permitted account or leave the mailbox off. |
| Google Play services missing | This Android account flow needs Google Play services. |
| Mail waits after setup | Confirm both contacts have accepted each other and connected after setup. Check that the file still exists and is reachable on the receiving network. |

Before a public launch, review the production consent configuration and Google’s current publishing requirements in the project. Registration alone does not publish a build.
