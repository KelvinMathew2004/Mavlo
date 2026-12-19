# Cloud storage evaluation

Use downloaded Finder folders for cloud media today. If Mavlo needs to manage those downloads itself, authenticated WebDAV is the first adapter to prototype. The current offline catalogue and Download for Offline command are wired to Plex, Jellyfin, and Emby.

## What works with the current library

| Source | Library path | Offline availability |
| --- | --- | --- |
| iCloud Drive | Add the iCloud Drive movie folder under **Settings → Library → Add Folder**. | Use **Keep Downloaded** in Finder. The file then follows Mavlo’s local-file path. [Apple](https://support.apple.com/en-gb/guide/mac-help/mchl1a02d711/27/mac/27) |
| Google Drive for desktop | Add the mirrored My Drive media folder, or select a streamed folder exposed in Finder. | Mirrored files are local. Mark streamed files available offline before relying on them. [Google](https://support.google.com/drive/answer/2375012) |
| OneDrive | Add the OneDrive movie folder from Finder. | Use **Always Keep on This Device** for the movie and any subtitle files. [Microsoft](https://support.microsoft.com/en-us/onedrive/fix-onedrive-files-on-demand-issues-on-macos-12-1-or-later) |
| Dropbox | Add the Dropbox movie folder from Finder. | Use **Make available offline** for the folder or individual files. [Dropbox](https://help.dropbox.com/sync/access-files-offline) |
| Nextcloud, ownCloud, Koofr, pCloud | Candidate sources for the existing WebDAV connection. Use the provider’s endpoint for a folder that contains movie files directly. Discovery is one level deep. | Use a provider-managed local copy if available. Direct WebDAV sources currently lack Mavlo-managed downloads and offline catalogue persistence. [Nextcloud](https://docs.nextcloud.com/server/stable/developer_manual/client_apis/WebDAV/basic.html) [ownCloud](https://owncloud.dev/apis/http/webdav/) [Koofr](https://koofr.eu/help/koofr_with_webdav/how-do-i-connect-a-service-to-koofr-through-webdav/) [pCloud](https://help.pcloud.com/article/connect-to-pcloud-using-webdav-and-rsync) |

The direct WebDAV path expects Basic authentication or an unauthenticated share. Use an HTTPS endpoint and the provider’s app password or supported credentials. A provider with a browser-only sign-in needs a separate adapter.

In Finder-backed folders, pin the video and any sidecar subtitles together. Verify the provider has finished downloading them before disconnecting. Provider-managed copies use the provider’s storage settings and are outside Mavlo’s download limit.

## Fit for Mavlo-managed downloads

1. **WebDAV has the smallest integration gap.** The production client already performs authenticated discovery. The existing downloader accepted the fixture’s authenticated media request and produced the original bytes with a determinate progress estimate. The route also supported HTTP byte ranges. To ship this, a WebDAV adapter still needs persistent source and item identities, a fresh authenticated request for each retry, credential-free catalogue entries, and sidecar matching. Keep authentication scoped to the configured server and validate provider redirects before forwarding credentials. Check size discovery, range responses, validators, and changed files on each live service.
2. **Google Drive and OneDrive fit the transfer layer through separate adapters.** Google Drive can return binary media by file ID, but folder-wide enumeration and content access require suitable OAuth permissions. Microsoft Graph supplies a short-lived download URL and applies range requests to that URL. Both would need a durable provider item ID, account-scoped authorization and catalogue data, and fresh download URLs or requests at resume time. [Google Drive downloads](https://developers.google.com/workspace/drive/api/guides/manage-downloads) [Google Drive scopes](https://developers.google.com/workspace/drive/api/guides/api-specific-auth) [Microsoft Graph downloads](https://learn.microsoft.com/en-us/graph/api/driveitem-get-content?view=graph-rest-1.0)
3. **Object storage is viable if requested.** S3 can deliver original bytes via a fresh presigned GetObject URL. It would also need a bucket and prefix catalogue adapter. The app should retain a stable object reference so it can request a replacement URL after expiry. [Amazon S3](https://docs.aws.amazon.com/AmazonS3/latest/userguide/using-presigned-url.html)

Defer direct Dropbox and iCloud Drive connectors while Finder already serves the basic library workflow. A new adapter needs a concrete advantage, such as selective Mavlo-managed downloads or browsing without a desktop sync client.

## Verification

Run `bash Tests/run-server-compatibility.sh` after building libmpv. The cloud cases scan a locally materialized directory through the production library scanner, then use the production WebDAV client against a loopback server to test authenticated listing, rejected credentials, and unavailable offline catalogue and download routes. A separate transfer probe checks an authenticated byte range, progress, and the downloaded bytes using the existing download engine. The media bytes are synthetic fixtures. No commercial provider accounts, Finder placeholder hydration, or video decoding were exercised.
