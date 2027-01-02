# Music Manager

Connect a paired, unlocked device over USB or Wi-Fi. In **Toolbox → Music Manager**, choose **Add Songs** or drop files into the window. A dropped directory contributes its immediate MP3 and M4A files. Click a song to view its title, artist and album.

Keep the original files. **Syncing later with iTunes, Finder, or Apple Devices can remove songs added by iDescriptor.** Use a test phone for initial validation. Avoid running another sync at the same time. A phone with Sync Library enabled may decline computer imports. The tool leaves that setting alone.

## Manage songs

The list opens with **On device** songs first, followed by **Subscription** and **Cloud**. Click **Title**, **Description** (album), **Duration** or **Type** to sort. Click again to reverse the order. Search matches the title, artist and album.

Right-click a song to open its menu. The actions apply to that row and leave the preview selection alone. They stay disabled while the file is checked and for unavailable, protected or subscription tracks.

- **Export…** copies the original audio into a folder you choose. The activity balloon shows progress and lets you cancel. The filename uses the artist and title when available. A numeric suffix keeps existing files intact. Export can also work when the library is read-only.
- **Delete…** asks for confirmation before removing a computer-synced song from the device and its playlists. Save a copy first. The action requires a matching sync identity and an unambiguous track. Unsupported playlist memberships, including smart playlists, disable deletion. The phone applies the removal through a signed Music sync. iDescriptor checks the updated library before reporting success. If it cannot confirm the result, refresh before trying again.

## Finish an interrupted import

The phone can save a song's details before receiving the audio. Music Manager refreshes after an import error. If it finds one eligible song with no audio, the list marks it **Unfinished** and the button changes to **Finish Import…**. Select the original file. The app checks the title, artist, album and duration. Those details alone cannot distinguish different recordings with identical tags and duration.

Recovery reuses the existing song ID and Music revision. It sends audio only when the device requests that song, then checks the transferred file's type and size and verifies the library entry. Once verified, **Add Songs…** returns. Multiple incomplete entries, ambiguous identities or files still in the sync staging area can keep the library read-only.

## Back up music

Choose **Back Up Music…** and pick a private folder. The activity balloon shows progress and lets you cancel. This also works for a readable library with songs when sync is disabled. Keep the phone connected and avoid syncing while the backup runs.

Each completed backup has its own folder. It contains the Music database and any write-ahead log, available iTunes preferences and catalogs, artwork, and exportable local audio, using the original device paths. `manifest.json` lists file sizes and song counts. Cloud-only, subscription and protected audio are excluded. The database can still contain details about those songs. The files are unencrypted.

Cancellation or a failed transfer discards the incomplete folder. If the catalog changes during the copy, wait for the library to settle and try again. Music Manager has no automatic restore. You can reimport supported audio files with **Add Songs**.

## Scope and safeguards

- This first version accepts MP3 and unprotected AAC or Apple Lossless in M4A, mono or stereo, up to 256 MiB per song. It streams the original audio file from an open local file through a reusable buffer. When possible, the phone also receives a JPEG cover derived from embedded JPEG or PNG artwork.
- The reader copies MediaLibrary.sqlitedb and its optional WAL to a private temporary directory. SQLite only opens the copies. Each file is limited to 256 MiB on the phone.
- The first song uses **Add Songs** like any other import. On an empty, unsynced database with no library IDs, iDescriptor sends new IDs and the song together in one session at Media revision 1. This path is experimental. It creates no hidden playlist or iTunes preferences and never requests a reset. Later imports reuse the phone's IDs. A populated library missing its database IDs stays read-only.
- For the AirTraffic handshake, iDescriptor can read the host ID from either `iTunesPrefs` or `iTunesPrefs.plist`. It uses a fixed iDescriptor host ID when neither copy is usable or they disagree. Deletion requires two valid, matching copies.
- If the saved iTunes catalog (`iTunesCDB`) belongs to a different library, Music Manager shows an inline warning and allows additions even when that catalog contains tracks. Deletion stays disabled. An unreadable catalog or an unsupported VoiceMemo anchor in a matching catalog can still block changes.
- Each song has its own AirTraffic session. The importer checks the phone's permission and revision, stages a signed metadata delta and only transfers audio for the requested new track. It checks the file's type and size and re-reads the library after completion. Importing the same file again creates another song entry.
- iOS 15 can request artwork for an existing movie during a music sync. The importer answers that the artwork is unavailable only when the movie's sync ID is known and the request is for artwork alone. Movie files stay on the device.
- Cancel stops the queue at a safe boundary. Songs already verified stay on the phone. If a connection breaks after staging, the last song can be incomplete. Refresh and inspect the device before retrying. The tool refuses to clear pending sync files or replace an existing database identity.

## Test on a device

iOS 12–27 is a compatibility target. A readable database alone cannot establish write compatibility. The available captures exercised schemas 1950040, 2400060 and 2410000. Live ATC sessions still need testing on each device.

From the project root, build the CLI in the fork and inspect a saved directory without connecting to a phone.

```sh
cargo build --manifest-path lib/idevice-rs/Cargo.toml -p idevice-tools --bin idevice_music --no-default-features --features openssl
music=lib/idevice-rs/target/debug/idevice_music
"$music" --snapshot /path/to/itunes-before info
"$music" --snapshot /path/to/itunes-after list
```

For each device visible to usbmuxd, set `UDID` to its identifier. The following commands only read device state. Record the reported iOS version, schema, Media anchor, local song count and any sync warnings.

```sh
"$music" --udid "$UDID" info
"$music" --udid "$UDID" list
```

On a test device, add one known song and check playback, title, artist, duration and artwork in Music. On a previously unsynced, empty library, check that `info` reports Media anchor 1 after the first song and 2 after adding a different song.

```sh
"$music" --udid "$UDID" import /path/to/song.mp3
"$music" --udid "$UDID" list
```

If `info` reports an unfinished song, use `import --resume KEY /path/to/original.m4a` with the key printed by `info` and the original audio file. The key is tied to the device library, song and revision.

Repeat the same import and check that another song entry is added. Test an AAC M4A and an ALAC M4A, cancel a multi-file import, then reconnect and verify that old songs and subscription entries remain. Record read, write, playback and cancellation results separately for each OS version.

For export, compare the exported file with the original and repeat to check filename collisions. On a disposable test song, cancel a deletion first, then confirm it. Check that only that song disappears from Music and its playlists after reconnecting.

## Implementation

The optional `atc` feature in the idevice fork implements AirTraffic framing, signing and session handling. The `music` feature provides the library reader and transfer logic used by both the app and CLI. The code adapts parts of [rustunes v0.4.0](https://github.com/fbiba/rustunes/tree/v0.4.0) under the MIT license
