// SPDX-FileCopyrightText: 2026 Uncore <https://github.com/uncor3>
// SPDX-License-Identifier: AGPL-3.0-or-later

use crate::{RUNTIME, qt_threading::QtThreading, qvariantmap_insert};
use anyhow::{Context, Result};
use idevice::{
    IdeviceError,
    music::{ImportMode, Library, MusicClient, MusicError},
};
use macros::QtThreading;
use qmetaobject::prelude::*;
use qttypes::{QStringList, QVariantList, QVariantMap};
use std::{
    path::PathBuf,
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
};
use tokio::sync::Mutex;

#[allow(non_snake_case)]
#[derive(QObject, QtThreading, Default)]
pub struct MusicManager {
    base: qt_base_class!(trait QObject),
    music: Option<Arc<Mutex<MusicClient>>>,
    active: Option<Arc<AtomicBool>>,
    refresh: qt_method!(fn(&self)),
    check_file: qt_method!(fn(&self, key: QString, path: QString, size: i64)),
    delete_song: qt_method!(fn(&mut self, key: QString) -> bool),
    start: qt_method!(
        fn(
            &mut self,
            paths: QStringList,
            unverified_preferences: bool,
            catalog_mismatch: bool,
            resume_key: QString,
        ) -> bool
    ),
    cancel: qt_method!(fn(&self)),
    libraryLoaded: qt_signal!(tracks: QVariantList, unverified_preferences: bool, catalog_mismatch: bool, resume_key: QString, error: QString),
    fileChecked: qt_signal!(key: QString, available: bool),
    deleteFinished: qt_signal!(cancelled: bool, error: QString),
    importProgress: qt_signal!(name: QString, index: i32, total: i32, percent: i32),
    importFinished: qt_signal!(added: i32, cancelled: bool, error: QString),
}

fn rows(lib: Library) -> QVariantList {
    let mut list = QVariantList::default();
    for song in lib.tracks {
        let mut row = QVariantMap::default();
        qvariantmap_insert!(row, "key", QString::from(song.key));
        qvariantmap_insert!(row, "pid", QString::from(song.pid.to_string()));
        qvariantmap_insert!(row, "size", song.size as i64);
        qvariantmap_insert!(row, "canExport", song.can_export);
        qvariantmap_insert!(row, "canDelete", song.can_delete);
        qvariantmap_insert!(row, "title", QString::from(song.title));
        qvariantmap_insert!(row, "artist", QString::from(song.artist));
        qvariantmap_insert!(row, "album", QString::from(song.album));
        qvariantmap_insert!(row, "duration", song.duration_ms as f64 / 1000.);
        qvariantmap_insert!(row, "path", QString::from(song.path.unwrap_or_default()));
        qvariantmap_insert!(row, "subscription", song.subscription);
        list.push(QVariant::from(&row));
    }
    list
}

fn added_before_error(error: &anyhow::Error) -> i32 {
    match error.downcast_ref::<IdeviceError>() {
        Some(IdeviceError::Music(MusicError::Import { added, .. })) => *added as i32,
        _ => 0,
    }
}

impl MusicManager {
    pub fn new(music: MusicClient) -> Self {
        Self {
            music: Some(Arc::new(Mutex::new(music))),
            ..Default::default()
        }
    }

    fn begin_sync(&mut self) -> Option<Arc<AtomicBool>> {
        if self.active.is_some() {
            return None;
        }
        let flag = Arc::new(AtomicBool::new(false));
        self.active = Some(flag.clone());
        Some(flag)
    }

    fn check_file(&self, key: QString, path: QString, size: i64) {
        let Some(music) = self.music.clone() else {
            self.fileChecked(key, false);
            return;
        };
        let (key, path) = (key.to_string(), path.to_string());
        let qt = self.qt_thread();
        RUNTIME.spawn(async move {
            let result: Result<()> = async {
                music
                    .lock()
                    .await
                    .song_file(&path, size.try_into()?)
                    .await?;
                Ok(())
            }
            .await;
            if let Err(err) = &result {
                log::debug!("Song file unavailable: {err:#}");
            }
            qt.queue(move |m| m.fileChecked(key.into(), result.is_ok()));
        });
    }

    fn delete_song(&mut self, key: QString) -> bool {
        if key.is_empty() {
            return false;
        }
        let Some(music) = self.music.clone() else {
            return false;
        };
        let Some(cancel) = self.begin_sync() else {
            return false;
        };
        let key = key.to_string();
        let qt = self.qt_thread();
        let task = RUNTIME.spawn(async move {
            music
                .lock()
                .await
                .delete_track(&key, &cancel)
                .await
                .map_err(anyhow::Error::from)
        });
        RUNTIME.spawn(async move {
            let result = task.await.context("Music worker stopped").and_then(|r| r);
            qt.queue(move |m| {
                m.active = None;
                match result {
                    Ok(after) => {
                        m.deleteFinished(after.is_none(), QString::default());
                        if let Some(lib) = after {
                            m.libraryLoaded(
                                rows(lib),
                                false,
                                false,
                                QString::default(),
                                QString::default(),
                            );
                        }
                    }
                    Err(err) => {
                        log::warn!("Could not confirm song deletion: {err:#}");
                        m.deleteFinished(false, format!("{err:#}").into());
                    }
                }
            });
        });
        true
    }

    fn refresh(&self) {
        let Some(music) = self.music.clone() else {
            self.libraryLoaded(
                QVariantList::default(),
                false,
                false,
                QString::default(),
                "Device disconnected".into(),
            );
            return;
        };
        let qt = self.qt_thread();
        RUNTIME.spawn(async move {
            let result = async {
                let mut music = music.lock().await;
                let lib = music.read_library().await?;
                // Keep the library browsable even when an import cannot start.
                let readiness = music.check_import(&lib).await;
                Ok::<_, IdeviceError>((lib, readiness))
            }
            .await;
            qt.queue(move |m| match result {
                Ok((lib, readiness)) => m.publish_library(lib, readiness),
                Err(err) => {
                    log::warn!("Music library read failed: {err:#}");
                    m.libraryLoaded(
                        QVariantList::default(),
                        false,
                        false,
                        QString::default(),
                        format!("{err:#}").into(),
                    )
                }
            });
        });
    }

    fn publish_library(&self, lib: Library, readiness: Result<ImportMode, IdeviceError>) {
        let mode = readiness.as_ref().ok();
        let resume_key = QString::from(
            mode.and_then(|m| m.resume_key.as_deref())
                .unwrap_or_default(),
        );
        let message = readiness
            .as_ref()
            .err()
            .map(|e| format!("{e:#}"))
            .unwrap_or_default();
        self.libraryLoaded(
            rows(lib),
            mode.is_some_and(|m| m.unverified_preferences),
            mode.is_some_and(|m| m.catalog_mismatch),
            resume_key,
            message.into(),
        );
    }

    fn start(
        &mut self,
        paths: QStringList,
        unverified_preferences: bool,
        catalog_mismatch: bool,
        resume_key: QString,
    ) -> bool {
        let Some(music) = self.music.clone() else {
            return false;
        };
        let Some(cancel) = self.begin_sync() else {
            return false;
        };
        let key = resume_key.to_string();
        let mode = ImportMode {
            unverified_preferences,
            catalog_mismatch,
            resume_key: (!key.is_empty()).then_some(key),
        };
        let paths = paths
            .into_iter()
            .map(|s| PathBuf::from(s.to_string()))
            .collect();
        let qt = self.qt_thread();
        let progress = qt.clone();
        let task = RUNTIME.spawn(async move {
            let mut music = music.lock().await;
            let report = music
                .import_tracks(paths, mode, &cancel, |p| {
                    let name = p
                        .path
                        .file_name()
                        .unwrap_or_default()
                        .to_string_lossy()
                        .into_owned();
                    let (index, total, percent) =
                        (p.index as i32, p.total as i32, i32::from(p.percent));
                    progress.queue(move |m| m.importProgress(name.into(), index, total, percent));
                })
                .await?;
            let readiness = match report.library.as_ref() {
                Some(lib) => Some(music.check_import(lib).await),
                None => None,
            };
            Ok::<_, anyhow::Error>((report, readiness))
        });
        // Always release the close handler, including after an unexpected worker failure.
        RUNTIME.spawn(async move {
            let result = task.await.context("Music worker stopped").and_then(|r| r);
            qt.queue(move |m| {
                m.active = None;
                match result {
                    Ok((r, readiness)) => {
                        m.importFinished(r.added as i32, r.cancelled, QString::default());
                        if let (Some(lib), Some(readiness)) = (r.library, readiness) {
                            m.publish_library(lib, readiness);
                        }
                    }
                    Err(err) => {
                        log::warn!("Music import stopped: {err:#}");
                        m.importFinished(
                            added_before_error(&err),
                            false,
                            format!("{err:#}").into(),
                        );
                    }
                }
            });
        });
        true
    }

    fn cancel(&self) {
        if let Some(flag) = &self.active {
            flag.store(true, Ordering::Release);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use idevice::{
        Idevice, IdeviceService,
        afc::{
            AfcClient,
            errors::AfcError,
            opcode::AfcOpcode,
            packet::{AfcPacket, AfcPacketHeader},
        },
        atc::AtcClient,
    };

    #[test]
    fn import_errors_preserve_completed_song_counts_through_context() {
        for added in [0, 3] {
            let error = anyhow::Error::from(IdeviceError::Music(MusicError::Import {
                path: "failed.mp3".into(),
                added,
                source: Box::new(IdeviceError::Timeout),
            }))
            .context("Import worker");
            assert_eq!(added_before_error(&error), added as i32);
        }
    }

    #[test]
    fn other_errors_report_no_completed_songs() {
        assert_eq!(added_before_error(&IdeviceError::DeviceNotFound.into()), 0);
        assert_eq!(
            added_before_error(&anyhow::anyhow!("Music worker stopped")),
            0
        );
    }

    #[tokio::test]
    async fn consecutive_file_checks_reuse_the_factory_client() {
        let (client, peer) = tokio::io::duplex(2048);
        let mut phone = Idevice::new(Box::new(peer), "phone");
        let (atc, _peer) = tokio::io::duplex(2048);
        let atc = AtcClient::from_stream(Idevice::new(Box::new(atc), "test"))
            .await
            .unwrap();
        let afc = AfcClient::new(Idevice::new(Box::new(client), "test"));
        let manager = MusicManager::new(MusicClient::new(afc, atc));
        let music = manager.music.as_ref().unwrap();
        let operations = async {
            for _ in 0..2 {
                let file = music
                    .lock()
                    .await
                    .song_file("iTunes_Control/Music/F01/ABCD.mp3", 3)
                    .await;
                assert!(matches!(
                    file,
                    Err(IdeviceError::Afc(AfcError::ObjectNotFound))
                ));
            }
        };
        let replies = async {
            for id in 0..2 {
                let packet = AfcPacket::read(&mut phone).await.unwrap();
                assert_eq!(packet.header.packet_num, id);
                assert_eq!(packet.header.operation, AfcOpcode::GetFileInfo);
                let reply = AfcPacket {
                    header: AfcPacketHeader {
                        operation: AfcOpcode::Status,
                        header_payload_len: AfcPacketHeader::LEN + 8,
                        entire_len: AfcPacketHeader::LEN + 8,
                        ..packet.header
                    },
                    header_payload: (AfcError::ObjectNotFound as u64).to_le_bytes().to_vec(),
                    payload: Vec::new(),
                };
                phone.send_raw(&reply.serialize()).await.unwrap();
            }
        };
        tokio::join!(operations, replies);
    }

    #[test]
    fn cancelling_one_device_keeps_other_syncs_running() {
        let mut first = MusicManager::default();
        let mut second = MusicManager::default();
        let first_sync = first.begin_sync().unwrap();
        let second_sync = second.begin_sync().unwrap();
        first.cancel();
        assert!(first_sync.load(Ordering::Acquire));
        assert!(!second_sync.load(Ordering::Acquire));
        assert!(first.begin_sync().is_none());
        second.cancel();
        assert!(second_sync.load(Ordering::Acquire));
    }
}
