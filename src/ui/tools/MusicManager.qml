// SPDX-FileCopyrightText: 2026 Uncore <https://github.com/uncor3>
// SPDX-License-Identifier: AGPL-3.0-or-later

pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Controls
import QtQuick.Controls.impl
import QtQuick.Dialogs
import QtQuick.Layouts
import "../base"
import ".." as App

ToolWindow {
    id: root
    title: qsTr("Music Manager - iDescriptor")
    width: 860
    height: 620
    minimumWidth: 680
    minimumHeight: 480

    property var backend: null
    property double connectionId
    property string initializationId: ""
    property var songs: []
    readonly property bool loading: stateView.viewState === StateView.State.Loading
    property bool ready: false
    property bool unverifiedPreferences: false
    property bool catalogMismatch: false
    property string resumeKey: ""
    readonly property var unfinishedSong: resumeKey.length
        ? Array.prototype.find.call(songs, song => song.key === resumeKey) : null
    property string readOnlyReason: ""
    property string backupJob: ""
    readonly property bool backingUp: backupJob.length > 0
    property bool importing: false
    property bool deleting: false
    readonly property bool syncing: importing || deleting
    readonly property bool busy: loading || syncing || backingUp
    property var exportJobs: ({})
    property string sortColumn: "type"
    property bool ascending: true
    property bool stopping: false
    property var selectedSong: null
    property string status: ""
    property string error: ""
    property real fraction: 0
    property var pendingPaths: []
    readonly property bool canImport: ready && !busy
    readonly property bool importOnly: unverifiedPreferences || catalogMismatch
    readonly property bool canDelete: ready && !importOnly && !resumeKey.length && !busy
    readonly property bool canBackUp: !busy && (ready || songs.length > 0)
    readonly property var visibleSongs: {
        const query = search.text.trim().toLowerCase()
        const column = sortColumn
        const order = ascending ? 1 : -1
        const result = Array.prototype.filter.call(songs, song =>
            !query || [song.title, song.artist, song.album].join(" ").toLowerCase().includes(query))
        return result.sort((a, b) => {
            let diff
            if (column === "type")
                diff = root.typeOrder(a) - root.typeOrder(b)
            else if (column === "duration")
                diff = a.duration - b.duration
            else
                diff = a[column].toLowerCase().localeCompare(b[column].toLowerCase())
            return diff * order || a.title.toLowerCase().localeCompare(b.title.toLowerCase())
        })
    }

    function typeOrder(song) {
        if (song.key === resumeKey)
            return -1
        return song.subscription ? 1 : song.path.length ? 0 : 2
    }

    function sortBy(column) {
        ascending = column === sortColumn ? !ascending : true
        sortColumn = column
        list.positionViewAtBeginning()
    }

    Component.onCompleted: {
        root.initialize()
    }

    function initialize() {
        stateView.viewState = StateView.State.Loading
        root.error = ""
        // A previous window for the same phone may still be opening ATC.
        root.initializationId = QmlUtils.generate_uuid()
        serviceFactory.create_music_manager(root.udid, root.device.connectionId, root.initializationId)
    }

    Connections {
        target: serviceFactory

        function onMusicManagerCreated(manager, requestId, message) {
            if (requestId !== root.initializationId)
                return
            root.initializationId = ""
            if (!manager) {
                root.error = qsTr("Could not open Music Manager. %1").arg(message)
                stateView.viewState = StateView.State.Error
                return
            }
            root.backend = manager
            root.backend.refresh()
        }
    }

    onSyncingChanged: App.ClosingHandler.musicSyncChanged(root)

    onClosing: function(close) {
        if (!App.ClosingHandler.handler("music", close, root))
            root.initializationId = ""
    }

    function refresh(keepError) {
        if (!root.backend || busy)
            return
        songMenu.close()
        songMenu.song = null
        stateView.viewState = StateView.State.Loading
        if (!keepError)
            error = ""
        selectedSong = null
        root.backend.refresh()
    }

    function chooseFiles(urls) {
        if (!canImport || confirmation.visible || deleteDialog.visible || exportDialog.visible || backupDialog.visible)
            return
        const paths = []
        for (let i = 0; i < urls.length; i++) {
            const path = QmlUtils.url_to_path(urls[i])
            if (path.length && paths.indexOf(path) < 0)
                paths.push(path)
        }
        if (paths.length > 0) {
            if (resumeKey.length && paths.length !== 1) {
                error = qsTr("Select only the original file for the unfinished song.")
                return
            }
            pendingPaths = paths
            confirmation.open()
        }
    }

    function startImport() {
        if (!canImport || !pendingPaths.length)
            return
        error = ""
        status = qsTr("Checking songs…")
        fraction = 0
        stopping = false
        importing = root.backend.start(pendingPaths, unverifiedPreferences, catalogMismatch, resumeKey)
        if (!importing)
            error = qsTr("A music import is already running on this device.")
        pendingPaths = []
    }

    function duration(seconds) {
        const total = Math.floor(seconds)
        return Math.floor(total / 60) + ":" + String(total % 60).padStart(2, "0")
    }

    Connections {
        target: root.backend

        function onFileChecked(key, available) {
            if (songMenu.song && songMenu.song.key === key)
                songMenu.available = available
        }

        function onDeleteFinished(cancelled, message) {
            root.deleting = false
            root.status = message.length ? "" : cancelled ? qsTr("Deletion cancelled.") : qsTr("Song deleted.")
            if (message.length) {
                root.ready = false
                root.error = qsTr("Could not confirm deletion. Refresh the library. %1").arg(message)
            }
            deleteDialog.song = null
        }

        function onLibraryLoaded(tracks, unverifiedPrefs, mismatchedCatalog, pendingKey, message) {
            songMenu.close()
            songMenu.song = null
            if (root.selectedSong) {
                const pid = root.selectedSong.pid
                root.selectedSong = Array.prototype.find.call(tracks, song => song.pid === pid) || null
            }
            root.ready = !message.length
            root.unverifiedPreferences = unverifiedPrefs
            root.catalogMismatch = mismatchedCatalog
            root.resumeKey = pendingKey
            root.songs = tracks
            root.readOnlyReason = message.length && tracks.length
                ? qsTr("Read-only library. %1").arg(message) : ""
            if (!tracks.length && message.length) {
                root.error = message
                stateView.viewState = StateView.State.Error
            } else {
                stateView.viewState = StateView.State.Content
            }
        }

        function onImportProgress(name, index, total, percent) {
            root.status = qsTr("%1 of %2  ·  %3").arg(index).arg(total).arg(name)
            root.fraction = (index - 1 + percent / 100) / total
        }

        function onImportFinished(added, cancelled, message) {
            root.importing = false
            root.stopping = false
            root.status = message.length ? "" : (cancelled
                ? qsTr("Stopped. %1 added.").arg(added)
                : root.resumeKey.length ? qsTr("Finished importing the song.")
                : qsTr("%1 added.").arg(added))
            // The phone can accept the metadata before a transfer fails.
            // Refresh the actual revision and keep the failure visible.
            root.error = message
            root.ready = false
            if (cancelled || message.length > 0)
                Qt.callLater(root.refresh, true)
        }
    }

    // The context target is independent of the left-click preview. Keep a
    // snapshot for each dialog so a recycled delegate cannot redirect it.
    Menu {
        id: songMenu
        property var song: null
        property bool available: false
        readonly property bool actionable: !!song && available && !root.busy
            && !Object.values(root.exportJobs).includes(song.path)

        MenuItem {
            text: qsTr("Export…")
            icon.source: "qrc:/resources/icons/ph_export.svg"
            enabled: songMenu.actionable && songMenu.song.canExport
            opacity: enabled ? 1 : 0.5
            onTriggered: {
                exportDialog.song = songMenu.song
                exportDialog.open()
            }
        }
        MenuItem {
            text: qsTr("Delete…")
            icon.source: "qrc:/resources/icons/material-symbols_delete.svg"
            enabled: songMenu.actionable && root.canDelete && songMenu.song.canDelete
            opacity: enabled ? 1 : 0.5
            onTriggered: {
                deleteDialog.song = songMenu.song
                deleteDialog.open()
            }
        }
    }

    FolderDialog {
        id: exportDialog
        property var song: null
        title: qsTr("Choose Export Folder")
        onRejected: song = null
        onAccepted: {
            const target = song
            song = null
            const folder = QmlUtils.url_to_path(selectedFolder)
            if (!target || !target.canExport || !folder.length || root.busy)
                return
            const job = QmlUtils.generate_uuid()
            const jobs = Object.assign({}, root.exportJobs)
            jobs[job] = target.path
            root.exportJobs = jobs
            const name = [target.artist, target.title].filter(part => part.length > 0).join(" - ")
            const extension = target.path.slice(target.path.lastIndexOf("."))
            App.StatusWindow.addProcess(job, qsTr("Exporting %1 from Music").arg(target.title || qsTr("Untitled")),
                                        "Export", 1, folder)
            ioManager.start_export(root.udid, root.device.connectionId, job, [target.path], folder, false,
                                   name.length ? name + extension : "")
        }
    }

    FolderDialog {
        id: backupDialog
        title: qsTr("Choose Music Backup Folder")
        onAccepted: {
            const folder = QmlUtils.url_to_path(selectedFolder)
            if (!root.canBackUp || !folder.length)
                return
            root.error = ""
            root.status = qsTr("Backing up music…")
            root.backupJob = QmlUtils.generate_uuid()
            App.StatusWindow.addProcess(root.backupJob, qsTr("Backing up music"), "Export", 1, folder)
            ioManager.start_music_backup(root.udid, root.device.connectionId, root.backupJob, folder)
        }
    }

    Connections {
        target: ioManager
        function onExportItemFinished(job, fileName, destinationPath, success, bytesTransferred, message) {
            if (root.backupJob === job) {
                root.status = success ? qsTr("Music backup saved in %1").arg(destinationPath) : ""
                root.error = success ? "" : message
                return
            }
            if (root.exportJobs[job] && !success && message.length)
                root.error = message
        }
        function onExportJobFinished(job, cancelled, successfulItems, failedItems, totalBytes) {
            if (root.backupJob === job) {
                root.backupJob = ""
                if (cancelled) {
                    root.error = ""
                    root.status = qsTr("Music backup cancelled.")
                } else if (failedItems > 0 && !root.error.length) {
                    root.error = qsTr("Music backup failed.")
                }
                return
            }
            if (!root.exportJobs[job])
                return
            const jobs = Object.assign({}, root.exportJobs)
            delete jobs[job]
            root.exportJobs = jobs
        }
    }

    AnimatedDialog {
        id: deleteDialog
        property var song: null
        title: qsTr("Delete Song?")
        anchors.centerIn: parent
        width: 440
        modal: true
        focus: true
        closePolicy: Popup.CloseOnEscape
        contentItem: Label {
            text: deleteDialog.song ? qsTr("Delete “%1” from this device and its playlists? This cannot be undone.")
                .arg([deleteDialog.song.title || qsTr("Untitled"), deleteDialog.song.artist].filter(Boolean).join(" — ")) : ""
            textFormat: Text.PlainText
            wrapMode: Text.Wrap
        }
        footer: DialogButtonBox {
            Button {
                text: qsTr("Cancel")
                DialogButtonBox.buttonRole: DialogButtonBox.RejectRole
            }
            Button {
                text: qsTr("Delete")
                palette.buttonText: App.Theme.dangerText
                DialogButtonBox.buttonRole: DialogButtonBox.AcceptRole
            }
        }
        onRejected: song = null
        onAccepted: {
            if (!song || !song.canDelete || !root.canDelete)
                return
            root.error = ""
            root.deleting = root.backend.delete_song(song.key)
            root.status = root.deleting ? qsTr("Deleting song…") : qsTr("Another music sync is running.")
        }
    }

    FileDialog {
        id: picker
        title: root.resumeKey.length ? qsTr("Choose Original Audio File") : qsTr("Choose Songs")
        fileMode: root.resumeKey.length ? FileDialog.OpenFile : FileDialog.OpenFiles
        nameFilters: [qsTr("Music (*.mp3 *.m4a *.MP3 *.M4A)")]
        onAccepted: root.chooseFiles(selectedFiles)
    }

    AnimatedDialog {
        id: confirmation
        modal: true
        anchors.centerIn: parent
        width: 450
        title: root.unfinishedSong ? qsTr("Finish Import") : qsTr("Add Songs to Music")
        standardButtons: Dialog.Ok | Dialog.Cancel
        onAccepted: root.startImport()
        onRejected: root.pendingPaths = []
        contentItem: ColumnLayout {
            spacing: 12
            Label {
                Layout.fillWidth: true
                wrapMode: Text.WordWrap
                textFormat: Text.PlainText
                text: root.unfinishedSong
                    ? qsTr("Use the selected file to finish importing “%1” on this device?").arg(root.unfinishedSong.title)
                    : qsTr("Add the selected music to this device? Songs already on the device will be added again.")
            }
            Label {
                Layout.fillWidth: true
                color: App.Theme.textMuted
                text: qsTr("Keep the device unlocked and connected during import.")
                wrapMode: Text.WordWrap
            }
        }
    }

    component SelectableMessage: ScrollView {
        property alias text: message.text
        property alias color: message.color

        Layout.fillWidth: true
        Layout.minimumWidth: 0
        Layout.preferredHeight: Math.min(message.implicitHeight, 4 * metrics.lineSpacing) + topPadding + bottomPadding
        contentWidth: availableWidth
        clip: true
        background: null
        ScrollBar.horizontal.policy: ScrollBar.AlwaysOff

        FontMetrics {
            id: metrics
            font: message.font
        }

        TextArea {
            id: message
            readOnly: true
            selectByMouse: true
            textFormat: TextEdit.PlainText
            wrapMode: TextEdit.Wrap
            padding: 0
            leftPadding: 0
            background: null

            ContextMenu.menu: Menu {
                MenuItem {
                    text: qsTr("Copy")
                    enabled: message.selectedText.length > 0
                    onTriggered: message.copy()
                }
                MenuItem {
                    text: qsTr("Copy All")
                    onTriggered: QmlUtils.copy_to_clipboard(message.text)
                }
            }
        }
    }

    component SortHeader: ToolButton {
        id: header
        required property string column
        readonly property bool active: root.sortColumn === column
        height: 34
        padding: 0
        Accessible.name: text
        Accessible.description: active ? (root.ascending ? qsTr("Ascending") : qsTr("Descending")) : qsTr("Sort")
        onClicked: root.sortBy(column)
        contentItem: Row {
            spacing: 3
            Label {
                anchors.verticalCenter: parent.verticalCenter
                width: Math.min(implicitWidth, header.width - 18)
                elide: Text.ElideRight
                text: header.text
                font.weight: Font.DemiBold
                color: header.active ? App.Theme.accent : App.Theme.textMuted
            }
            IconImage {
                anchors.verticalCenter: parent.verticalCenter
                visible: header.active
                color: App.Theme.accent
                source: root.ascending ? "qrc:/resources/icons/material-symbols_keyboard-arrow-up.svg"
                                       : "qrc:/resources/icons/material-symbols_keyboard-arrow-down.svg"
                sourceSize: Qt.size(16, 16)
            }
        }
        background: Rectangle {
            radius: 6
            color: header.hovered ? App.Theme.hover : "transparent"
        }
    }

    StateView {
        id: stateView
        anchors.fill: parent
        autoSwitchContent: false
        viewState: StateView.State.Loading
        errorText: root.error
        onRetryRequested: {
            if (root.backend)
                root.refresh()
            else
                root.initialize()
        }

        contentItem: ColumnLayout {
            anchors.fill: parent
            anchors.margins: 22
            spacing: 14

            RowLayout {
                Layout.fillWidth: true
                spacing: 10
                ColumnLayout {
                    Layout.fillWidth: true
                    spacing: 3
                    Label {
                        Layout.fillWidth: true
                        text: qsTr("Music")
                        font.pixelSize: 25
                        font.weight: Font.DemiBold
                        color: App.Theme.text
                    }
                    Label {
                        text: root.songs.length === 1 ? qsTr("1 song") : qsTr("%1 songs").arg(root.songs.length)
                        color: App.Theme.textMuted
                    }
                }
                BusyIndicator {
                    running: root.deleting || root.backingUp
                    visible: running
                    implicitWidth: 24
                    implicitHeight: 24
                }
                IconToolButton {
                    icon.source: "qrc:/resources/icons/ic_outline-refresh.svg"
                    toolTipText: qsTr("Refresh")
                    Accessible.name: qsTr("Refresh")
                    enabled: !root.busy
                    onClicked: root.refresh()
                }
                Button {
                    text: qsTr("Back Up Music…")
                    enabled: root.canBackUp
                    onClicked: backupDialog.open()
                    ToolTip.visible: hovered
                    ToolTip.text: qsTr("Save the Music database, sync files, artwork and eligible local songs in a new folder.")
                }
                Button {
                    text: root.resumeKey.length ? qsTr("Finish Import…") : qsTr("Add Songs…")
                    highlighted: true
                    enabled: root.canImport
                    onClicked: picker.open()
                }
            }

            SelectableMessage {
                visible: root.importOnly || root.readOnlyReason.length > 0
                text: root.readOnlyReason || (root.catalogMismatch
                    ? qsTr("The saved iTunes catalog has a different library ID. You can add songs, but deletion is disabled. Back up before importing. A later sync with iTunes, Finder or Apple Devices may remove songs.")
                    : qsTr("The iTunes sync settings are missing or could not be verified. You can add songs, but deletion is disabled. Keep the originals. A later computer sync may remove imported songs."))
                color: root.importOnly ? App.Theme.text : App.Theme.dangerText
                padding: 10
                background: Rectangle {
                    radius: 7
                    color: root.importOnly ? App.Theme.systemOrange : App.Theme.dangerText
                    opacity: 0.12
                }
            }

            SelectableMessage {
                visible: !!root.unfinishedSong
                text: root.unfinishedSong
                    ? qsTr("“%1” is missing its audio. Choose Finish Import and select the original file before adding other songs.").arg(root.unfinishedSong.title)
                    : ""
                color: App.Theme.text
            }

            TextField {
                id: search
                Layout.fillWidth: true
                placeholderText: qsTr("Search titles, artists, and albums")
            }

            Rectangle {
                id: table
                Layout.fillWidth: true
                Layout.fillHeight: true
                radius: 12
                color: App.Theme.groupedBackground
                border.color: App.Theme.softBgBorder

                readonly property int typeWidth: 118
                readonly property int durationWidth: 94
                readonly property int descriptionWidth: Math.floor(list.width * 0.28)
                readonly property int gap: 12
                readonly property int titleWidth: list.width - 30 - 3 * gap - descriptionWidth - durationWidth - typeWidth

                Row {
                    id: headers
                    anchors.top: parent.top
                    anchors.topMargin: 5
                    anchors.left: parent.left
                    anchors.leftMargin: 16
                    spacing: table.gap
                    SortHeader { text: qsTr("Title"); column: "title"; width: table.titleWidth }
                    SortHeader { text: qsTr("Description"); column: "album"; width: table.descriptionWidth }
                    SortHeader { text: qsTr("Duration"); column: "duration"; width: table.durationWidth }
                    SortHeader { text: qsTr("Type"); column: "type"; width: table.typeWidth }
                }

                Rectangle {
                    anchors.top: headers.bottom
                    anchors.left: parent.left
                    anchors.right: parent.right
                    height: 1
                    color: App.Theme.separator
                }

                ListView {
                    id: list
                    anchors.fill: parent
                    anchors.margins: 6
                    anchors.topMargin: headers.height + 10
                    clip: true
                    model: root.visibleSongs
                    currentIndex: -1
                    ScrollBar.vertical: ScrollBar {}
                    delegate: ItemDelegate {
                        id: songRow
                        required property var modelData
                        required property int index
                        width: list.width - 10
                        height: 56
                        horizontalPadding: 10
                        onClicked: {
                            if (root.busy)
                                return
                            root.selectedSong = modelData
                        }
                        MouseArea {
                            anchors.fill: parent
                            acceptedButtons: Qt.RightButton
                            onClicked: function(mouse) {
                                const song = songRow.modelData
                                songMenu.available = false
                                songMenu.song = song
                                songMenu.popup(songRow, Qt.point(mouse.x, mouse.y))
                                if (!root.busy && song.canExport)
                                    root.backend.check_file(song.key, song.path, song.size)
                            }
                        }
                        background: Rectangle {
                            radius: 7
                            color: root.selectedSong && root.selectedSong.path && root.selectedSong.path === songRow.modelData.path
                                ? App.Theme.selectionSoft : songRow.hovered ? App.Theme.hover : "transparent"
                        }
                        contentItem: RowLayout {
                            spacing: table.gap
                            ColumnLayout {
                                Layout.preferredWidth: table.titleWidth
                                Layout.minimumWidth: 0
                                spacing: 2
                                Label {
                                    Layout.fillWidth: true
                                    text: songRow.modelData.title || qsTr("Untitled")
                                    textFormat: Text.PlainText
                                    font.weight: Font.DemiBold
                                    elide: Text.ElideRight
                                }
                                Label {
                                    Layout.fillWidth: true
                                    text: songRow.modelData.artist || qsTr("Unknown artist")
                                    textFormat: Text.PlainText
                                    color: App.Theme.textMuted
                                    elide: Text.ElideRight
                                }
                            }
                            Label {
                                Layout.preferredWidth: table.descriptionWidth
                                text: songRow.modelData.album || qsTr("Unknown album")
                                textFormat: Text.PlainText
                                elide: Text.ElideRight
                            }
                            Label {
                                Layout.preferredWidth: table.durationWidth
                                text: root.duration(songRow.modelData.duration)
                            }
                            Label {
                                Layout.preferredWidth: table.typeWidth
                                color: App.Theme.textMuted
                                elide: Text.ElideRight
                                text: songRow.modelData.key === root.resumeKey ? qsTr("Unfinished")
                                    : songRow.modelData.subscription ? qsTr("Subscription")
                                    : songRow.modelData.path.length ? qsTr("On device") : qsTr("Cloud")
                            }
                        }
                    }
                }
                Label {
                    anchors.centerIn: parent
                    visible: !list.count
                    text: !root.ready ? qsTr("Refresh to read the library")
                        : root.songs.length ? qsTr("No matching songs") : qsTr("Drop MP3 or M4A files here to add music")
                    color: App.Theme.textMuted
                }
            }

            // TODO Add artwork previews alongside the selected song details.
            RowLayout {
                Layout.fillWidth: true
                visible: root.selectedSong !== null && !root.importing
                spacing: 10
                Label {
                    Layout.fillWidth: true
                    text: root.selectedSong ? [root.selectedSong.title, root.selectedSong.artist,
                        root.selectedSong.album].filter(value => value.length).join("  ·  ") : ""
                    textFormat: Text.PlainText
                    elide: Text.ElideRight
                }
            }

            RowLayout {
                Layout.fillWidth: true
                ColumnLayout {
                    Layout.fillWidth: true
                    SelectableMessage {
                        text: root.error || (root.stopping ? qsTr("Stopping after this sync…") : root.status)
                            || (root.ready && !root.importOnly && !root.resumeKey.length
                                ? qsTr("Drop MP3 or M4A files here. Keep the originals. A later computer sync may remove imported songs.")
                                : "")
                        color: root.error ? App.Theme.dangerText : App.Theme.textMuted
                    }
                    ProgressBar {
                        Layout.fillWidth: true
                        visible: root.importing
                        value: root.fraction
                    }
                }
                Button {
                    visible: root.importing
                    enabled: !root.stopping
                    text: qsTr("Cancel")
                    onClicked: {
                        root.stopping = true
                        root.backend.cancel()
                    }
                }
            }
        }
    }

    DropArea {
        id: drop
        anchors.fill: parent
        enabled: root.canImport
        onDropped: function(event) {
            if (event.hasUrls) {
                root.chooseFiles(event.urls)
                event.acceptProposedAction()
            }
        }
        Rectangle {
            anchors.fill: parent
            anchors.margins: 10
            radius: 15
            visible: drop.containsDrag
            color: App.Theme.selectionSoft
            border.color: App.Theme.accent
            border.width: 2
        }
    }
}
