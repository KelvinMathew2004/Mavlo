# Cloud storage evaluation

Use Finder folders, WebDAV, or the direct folder adapters in **Settings → Library**.

## What works with the current library

| Source | Library path | Offline availability |
| --- | --- | --- |
| iCloud Drive | Add the iCloud Drive movie folder under **Settings → Library → Add Folder**. | Use **Keep Downloaded** in Finder. The file then follows Mavlo’s local-file path. [Apple](https://support.apple.com/en-gb/guide/mac-help/mchl1a02d711/27/mac/27) |
| Google Drive for desktop | Add the mirrored My Drive media folder, or select a streamed folder exposed in Finder. | Mirrored files are local. Mark streamed files available offline before relying on them. [Google](https://support.google.com/drive/answer/2375012) |
| OneDrive | Add the OneDrive movie folder from Finder. | Use **Always Keep on This Device** for the movie and any subtitle files. [Microsoft](https://support.microsoft.com/en-us/onedrive/fix-onedrive-files-on-demand-issues-on-macos-12-1-or-later) |
| Dropbox | Add the Dropbox movie folder from Finder. | Use **Make available offline** for the folder or individual files. [Dropbox](https://help.dropbox.com/sync/access-files-offline) |
| Nextcloud, ownCloud, Koofr, pCloud | Candidate sources for the existing WebDAV connection. Use the provider’s endpoint for a folder that contains movie files directly. Discovery is one level deep. | Use Mavlo’s **Download for Offline** for files from a WebDAV source. Live provider compatibility still needs validation. [Nextcloud](https://docs.nextcloud.com/server/stable/developer_manual/client_apis/WebDAV/basic.html) [ownCloud](https://owncloud.dev/apis/http/webdav/) [Koofr](https://koofr.eu/help/koofr_with_webdav/how-do-i-connect-a-service-to-koofr-through-webdav/) [pCloud](https://help.pcloud.com/article/connect-to-pcloud-using-webdav-and-rsync) |

The direct WebDAV path expects Basic authentication or an unauthenticated share. Use an HTTPS endpoint and the provider’s app password or supported credentials. A provider with a browser-only sign-in needs a separate adapter.

In Finder-backed folders, pin the video and any sidecar subtitles together. Verify the provider has finished downloading them before disconnecting. Provider-managed copies use the provider’s storage settings and are outside Mavlo’s download limit.

## Direct folder adapters

In **Settings → Library**, add Google Drive, Dropbox, or OneDrive with a folder reference and a provider-issued access token. These are download-first sources. Use **Download for Offline** in the title menu, then play the downloaded file. Only direct children of the chosen folder are shown.

| Provider | Folder reference | Read permissions |
| --- | --- | --- |
| Google Drive | Drive folder ID or `root` | `https://www.googleapis.com/auth/drive.readonly`. [Google Drive scopes](https://developers.google.com/workspace/drive/api/guides/api-specific-auth) |
| Dropbox | Folder path such as `/Movies` or `/` | `account_info.read`, `files.metadata.read`, and `files.content.read`. [Dropbox OAuth guide](https://developers.dropbox.com/oauth-guide) |
| OneDrive | Drive item ID or `root` in the signed-in account’s drive | Delegated `Files.Read`. [Microsoft Graph folder listing](https://learn.microsoft.com/en-us/graph/api/driveitem-list-children) |

Mavlo stores access tokens in Keychain. Replace expired tokens by editing the source. The original account must match before listing or downloading. To use a different account, create a separate source. Library backups carry folder references and the account fingerprint, so restored sources need credentials again. OneDrive obtains a fresh, preauthenticated HTTPS download URL at transfer time. Downloads resume when the provider returns a compatible byte range and validator. A changed download URL or absent validator can require restarting the file. [Google Drive downloads](https://developers.google.com/workspace/drive/api/guides/manage-downloads) [Microsoft Graph downloads](https://learn.microsoft.com/en-us/graph/api/driveitem-get-content)

The caption download action looks for matching SRT, ASS, SSA and VTT files alongside the video. Provider-managed Finder downloads continue to work with local playback.

## Verification

Run `bash Tests/run-server-compatibility.sh` after building libmpv. The cloud cases scan a locally materialized directory through the production library scanner, then use the production WebDAV client against a loopback server to test authenticated listing, rejected credentials, account isolation, persistent catalogue entries, matching sidecar subtitles, a byte range, and pause/relaunch/resume with a rotated app password. The production download engine verifies the resulting original bytes. The media bytes are synthetic fixtures. No commercial provider accounts, Finder placeholder hydration, or video decoding were exercised.

The direct adapter fixtures check pagination, stable media IDs, account mismatch rejection, matching sidecars, and the provider-specific original download request. Browser sign-in, automatic token renewal, and live accounts remain release checks.
