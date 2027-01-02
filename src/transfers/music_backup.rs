// SPDX-FileCopyrightText: 2026 Uncore <https://github.com/uncor3>
// SPDX-License-Identifier: AGPL-3.0-or-later

//! A backup is one IOManager job. Only publish the folder after verifying
//! every transfer and checking that the source catalog stayed unchanged.

use crate::io_manager::{
    RemoteExportFile, TransferItemResult, build_directory_export_manifest, export_remote_file,
};
use crate::utils::TempDirGuard;
use anyhow::{Context, Result, ensure};
use idevice::{
    IdeviceError,
    afc::{AfcClient, FileInfo, errors::AfcError},
    music,
};
use std::{
    collections::{BTreeMap, HashSet},
    path::Path,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};
use tokio::fs;

const DB: &str = "iTunes_Control/iTunes/MediaLibrary.sqlitedb";
const WAL: &str = "iTunes_Control/iTunes/MediaLibrary.sqlitedb-wal";
const CATALOG: [&str; 6] = [
    DB,
    WAL,
    "iTunes_Control/iTunes/iTunesPrefs",
    "iTunes_Control/iTunes/iTunesPrefs.plist",
    "iTunes_Control/iTunes/iTunesCDB",
    "iTunes_Control/iTunes/iTunesDB",
];

fn check_cancel(cancel: &AtomicBool) -> Result<()> {
    ensure!(!cancel.load(Ordering::Relaxed), "Music backup cancelled");
    Ok(())
}

async fn optional_info(afc: &mut AfcClient, path: &str) -> Result<Option<FileInfo>> {
    match afc.get_file_info(path).await {
        Ok(info) => Ok(Some(info)),
        Err(IdeviceError::Afc(AfcError::ObjectNotFound)) => Ok(None),
        Err(err) => Err(err).with_context(|| format!("Reading {path}")),
    }
}

async fn catalog_files(afc: &mut AfcClient) -> Result<BTreeMap<&'static str, FileInfo>> {
    let mut files = BTreeMap::new();
    for path in CATALOG {
        if let Some(info) = optional_info(afc, path).await? {
            ensure!(info.st_ifmt == "S_IFREG", "Expected regular file at {path}");
            files.insert(path, info);
        }
    }
    ensure!(files.contains_key(DB), "Missing Music database");
    Ok(files)
}

fn same_catalog(before: &BTreeMap<&str, FileInfo>, after: &BTreeMap<&str, FileInfo>) -> bool {
    before.len() == after.len()
        && before.iter().all(|(path, original)| {
            after.get(path).is_some_and(|current| {
                original.size == current.size
                    && original.modified == current.modified
                    && original.creation == current.creation
            })
        })
}

async fn stage(parent: &Path) -> Result<TempDirGuard> {
    let path = parent.join(format!(".music-{}.partial", uuid::Uuid::new_v4()));
    let mut builder = fs::DirBuilder::new();
    #[cfg(unix)]
    builder.mode(0o700);
    builder
        .create(&path)
        .await
        .context("Creating private music backup folder")?;
    Ok(TempDirGuard::new(path))
}

async fn publish(
    folder: TempDirGuard,
    sizes: &BTreeMap<String, u64>,
    song_count: usize,
    copied_songs: usize,
    cancel: &AtomicBool,
) -> Result<TransferItemResult> {
    let manifest = serde_json::json!({
        "version": 1, "librarySongs": song_count, "copiedSongs": copied_songs,
        "fileSizes": sizes,
    });
    fs::write(
        folder.path().join("manifest.json"),
        serde_json::to_vec_pretty(&manifest)?,
    )
    .await?;
    let name = format!(
        "Music Backup {} - {}",
        chrono::Local::now().format("%Y-%m-%d %H-%M-%S"),
        uuid::Uuid::new_v4().simple()
    );
    let final_path = folder.path().with_file_name(name);
    check_cancel(cancel)?;
    fs::rename(folder.path(), &final_path)
        .await
        .context("Finishing music backup")?;
    folder.keep();
    Ok(TransferItemResult {
        success: true,
        bytes_transferred: sizes.values().sum::<u64>() as i64,
        destination_path: final_path.to_string_lossy().into_owned(),
        error_message: None,
    })
}

pub(crate) async fn export(
    afc: &mut AfcClient,
    parent: &Path,
    cancel: &Arc<AtomicBool>,
    progress: impl Fn(&str, i64, i64),
) -> Result<TransferItemResult> {
    check_cancel(cancel)?;
    for path in ["iTunes_Control", "iTunes_Control/iTunes"] {
        ensure!(
            afc.get_file_info(path).await?.st_ifmt == "S_IFDIR",
            "Invalid directory at {path}"
        );
    }
    let before = catalog_files(afc).await?;
    let folder = stage(parent).await?;
    let catalog_dir = folder.path().join("iTunes_Control/iTunes");
    fs::create_dir_all(&catalog_dir).await?;
    check_cancel(cancel)?;
    let (db, wal) = tokio::time::timeout(
        std::time::Duration::from_secs(120),
        music::read_snapshot_files(afc),
    )
    .await
    .context("Timed out copying Music database")??;
    check_cancel(cancel)?;
    let mut sizes = BTreeMap::new();
    for (path, bytes) in [(DB, Some(db)), (WAL, wal)] {
        ensure!(
            bytes.as_ref().map(Vec::len) == before.get(path).map(|info| info.size),
            "The Music library changed during backup. Try again after syncing finishes"
        );
        if let Some(bytes) = bytes {
            sizes.insert(path.to_owned(), bytes.len() as u64);
            fs::write(folder.path().join(path), bytes).await?;
        }
    }
    let lib = tokio::task::spawn_blocking(move || music::read_snapshot(&catalog_dir)).await??;
    let mut files = Vec::new();
    for (&path, info) in &before {
        if path != DB && path != WAL {
            files.push(RemoteExportFile {
                remote_path: path.into(),
                relative_path: path.into(),
                info: info.clone(),
            });
        }
    }
    for root in ["iTunes_Control/Artwork", "iTunes_Control/iTunes/Artwork"] {
        check_cancel(cancel)?;
        let Some(info) = optional_info(afc, root).await? else {
            continue;
        };
        ensure!(info.st_ifmt == "S_IFDIR", "Unexpected artwork path {root}");
        let artwork = build_directory_export_manifest(afc, root, cancel, false)
            .await
            .map_err(anyhow::Error::msg)?;
        for mut file in artwork.files {
            file.relative_path = Path::new(root).join(file.relative_path);
            files.push(file);
        }
    }
    // Only copy eligible local originals. Multiple rows can refer to the same file.
    let mut audio = HashSet::new();
    let mut copied_songs = 0;
    for song in lib.tracks.iter().filter(|t| t.can_export) {
        check_cancel(cancel)?;
        let path = song.path.as_deref().context("Missing audio path")?;
        copied_songs += 1;
        if audio.insert(path) {
            let file = music::song_file(afc, path, song.size)
                .await
                .with_context(|| format!("Checking {path}"))?;
            files.push(RemoteExportFile {
                remote_path: path.to_owned(),
                relative_path: path.into(),
                info: file.info,
            });
        }
    }
    let mut transferred = sizes.values().sum::<u64>() as i64;
    let total = transferred + files.iter().map(|file| file.info.size as i64).sum::<i64>();
    progress(DB, transferred, total);
    for file in files {
        check_cancel(cancel)?;
        let path = folder.path().join(&file.relative_path);
        fs::create_dir_all(path.parent().context("Missing backup parent")?).await?;
        let writer = fs::OpenOptions::new()
            .create_new(true)
            .write(true)
            .open(&path)
            .await?;
        let n = export_remote_file(
            afc,
            &file.remote_path,
            &path,
            &file.info,
            cancel,
            Some(writer),
            |done| progress(&file.remote_path, transferred + done, total),
        )
        .await
        .map_err(anyhow::Error::msg)?;
        check_cancel(cancel)?;
        ensure!(
            n as u64 == file.info.size as u64,
            "Incomplete backup of {}",
            file.remote_path
        );
        sizes.insert(file.remote_path, n as u64);
        transferred += n;
    }
    ensure!(
        same_catalog(&before, &catalog_files(afc).await?),
        "The Music library changed during backup. Try again after syncing finishes"
    );
    publish(folder, &sizes, lib.tracks.len(), copied_songs, cancel).await
}

#[cfg(test)]
mod tests {
    // SPDX-FileCopyrightText: 2026 Uncore <https://github.com/uncor3>
    // SPDX-License-Identifier: AGPL-3.0-or-later

    use super::*;
    use idevice::{
        Idevice,
        afc::{
            opcode::{AfcFopenMode, AfcOpcode::*},
            packet::{AfcPacket, AfcPacketHeader},
        },
    };
    use std::cell::Cell;

    const AUDIO: &str = "iTunes_Control/Music/F00/SONG.mp3";
    const COVER: &str = "iTunes_Control/Artwork/cover.jpg";
    const PREFS: &str = "iTunes_Control/iTunes/iTunesPrefs";

    fn library(dir: &Path) -> Result<BTreeMap<&'static str, Vec<u8>>> {
        let conn = rusqlite::Connection::open(dir.join("music.db"))?;
        conn.execute_batch(
            "PRAGMA journal_mode=WAL;
             PRAGMA wal_autocheckpoint=0;
             CREATE TABLE db_info(db_pid,primary_container_pid);
             INSERT INTO db_info VALUES(11,12);
             CREATE TABLE _MLDatabaseProperties(key,value);
             CREATE TABLE container(distinguished_kind,is_hidden,sync_id);
             CREATE TABLE item(item_pid,media_type,item_artist_pid,album_pid,album_artist_pid,base_location_id);
             CREATE TABLE item_extra(item_pid,title,location,total_time_ms,file_size);
             CREATE TABLE item_store(item_pid,sync_id,is_protected,is_subscription);
             CREATE TABLE album(album_pid,album);
             CREATE TABLE album_artist(album_artist_pid,album_artist);
             CREATE TABLE item_artist(item_artist_pid,item_artist);
             CREATE TABLE base_location(base_location_id,path);
             INSERT INTO base_location VALUES(1,'iTunes_Control/Music/F00');
             INSERT INTO item VALUES(1,8,0,0,0,1),(2,8,0,0,0,1),(3,8,0,0,0,1);
             INSERT INTO item_store VALUES(1,1,0,0),(2,2,0,1),(3,3,1,0);
             INSERT INTO item_extra VALUES(1,'Song','SONG.mp3',100,5),
                 (2,'Subscription','SUB.mp3',100,5),(3,'Protected','LOCK.mp3',100,5);",
        )?;
        Ok(BTreeMap::from([
            (DB, std::fs::read(dir.join("music.db"))?),
            (WAL, std::fs::read(dir.join("music.db-wal"))?),
            (PREFS, b"prefs".to_vec()),
            (COVER, b"image".to_vec()),
            (AUDIO, b"audio".to_vec()),
        ]))
    }

    // Only allow reads of the files supplied by the fixture. A request for a
    // protected track or a device write is a test failure.
    async fn serve(mut peer: Idevice, files: &BTreeMap<&str, Vec<u8>>, change_catalog: bool) {
        let mut remaining = &[][..];
        let mut modified = 1;
        while let Ok(packet) = AfcPacket::read(&mut peer).await {
            let args = &packet.header_payload;
            let path = |offset| {
                std::str::from_utf8(&args[offset..])
                    .unwrap()
                    .trim_start_matches('/')
            };
            let mut data = Vec::new();
            let (operation, header) = match packet.header.operation {
                GetFileInfo => {
                    let name = path(0);
                    let kind = if files.contains_key(name) {
                        "S_IFREG"
                    } else if files
                        .keys()
                        .any(|file| file.starts_with(&format!("{name}/")))
                    {
                        "S_IFDIR"
                    } else {
                        assert!(!name.ends_with(".mp3"), "unexpected audio lookup {name}");
                        ""
                    };
                    if kind.is_empty() {
                        (Status, 8u64.to_le_bytes().to_vec())
                    } else {
                        let size = files.get(name).map_or(0, Vec::len);
                        data = format!("st_size\0{size}\0st_blocks\x001\0st_birthtime\x001\0st_mtime\0{modified}\0st_nlink\x001\0st_ifmt\0{kind}\0").into_bytes();
                        (Data, vec![])
                    }
                }
                ReadDir => {
                    assert_eq!(path(0), "iTunes_Control/Artwork");
                    data = b".\0..\0cover.jpg\0".to_vec();
                    (Data, vec![])
                }
                FileOpen => {
                    assert_eq!(args[..8], (AfcFopenMode::RdOnly as u64).to_le_bytes());
                    remaining = &files[path(8)];
                    if change_catalog && path(8) == AUDIO {
                        modified += 1;
                    }
                    (FileOpenRes, 1u64.to_le_bytes().to_vec())
                }
                Read => {
                    let n = u64::from_le_bytes(args[8..16].try_into().unwrap()) as usize;
                    let (chunk, rest) = remaining.split_at(n.min(remaining.len()));
                    data.extend_from_slice(chunk);
                    remaining = rest;
                    (Data, vec![])
                }
                FileClose => (Status, vec![0; 8]),
                op => panic!("Unexpected AFC operation {op:?}"),
            };
            let response = AfcPacket {
                header: AfcPacketHeader {
                    operation,
                    header_payload_len: AfcPacketHeader::LEN + header.len() as u64,
                    entire_len: AfcPacketHeader::LEN + (header.len() + data.len()) as u64,
                    ..packet.header
                },
                header_payload: header,
                payload: data,
            };
            peer.send_raw(&response.serialize()).await.unwrap();
        }
    }

    #[tokio::test]
    async fn only_publish_complete_music_backups() -> Result<()> {
        let temp = stage(&std::env::temp_dir()).await?;
        let files = library(temp.path())?;
        let output = temp.path().join("output");
        fs::create_dir(&output).await?;
        for (stop, changed) in [(true, false), (false, true), (false, false)] {
            let (client, peer) = tokio::io::duplex(4096);
            let phone = serve(Idevice::new(Box::new(peer), "phone"), &files, changed);
            let cancel = Arc::new(AtomicBool::new(false));
            let progress = Cell::new((0, 0));
            let host = async {
                let mut afc = AfcClient::new(Idevice::new(Box::new(client), "test"));
                export(&mut afc, &output, &cancel, |name, done, total| {
                    assert!(done >= progress.get().0 && done <= total);
                    progress.set((done, total));
                    if stop && name == AUDIO {
                        cancel.store(true, Ordering::Relaxed);
                    }
                })
                .await
            };
            let (result, ()) = tokio::join!(host, phone);
            if stop || changed {
                let message = result
                    .err()
                    .context("incomplete backup published")?
                    .to_string();
                assert!(
                    message.contains(if stop { "cancelled" } else { "changed" }),
                    "{message}"
                );
                assert!(fs::read_dir(&output).await?.next_entry().await?.is_none());
                continue;
            }
            let result = result?;
            let bytes = result.bytes_transferred;
            assert_eq!(progress.get(), (bytes, bytes));
            let folder = Path::new(&result.destination_path);
            let manifest: serde_json::Value =
                serde_json::from_slice(&fs::read(folder.join("manifest.json")).await?)?;
            assert_eq!(manifest["librarySongs"], 3);
            assert_eq!(manifest["copiedSongs"], 1);
            assert_eq!(
                manifest["fileSizes"].as_object().unwrap().len(),
                files.len()
            );
            for (name, contents) in &files {
                assert_eq!(manifest["fileSizes"][*name], contents.len());
                assert_eq!(&fs::read(folder.join(name)).await?, contents);
            }
        }
        Ok(())
    }
}
