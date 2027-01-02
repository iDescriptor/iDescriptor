// SPDX-FileCopyrightText: 2025-2026 Uncore <https://github.com/uncor3>
// SPDX-License-Identifier: AGPL-3.0-or-later

pragma Singleton

import QtQuick
import QtQuick.Controls
import QtQuick.Layouts
import "./base"

Item {
    id: root

    property var pendingWindow: null
    property var pendingExitWindow: null
    property string pendingScope: ""
    property string activeCategory: ""
    property var approvedCategories: []
    property bool retryCloseAfterDialog: false
    property bool waitingForWorker: false
    property bool flashCancelFailed: false
    property var syncingMusicWindows: []

    // A disconnected phone may already be absent from DeviceContext while
    // its last sync is still finishing.
    function musicSyncChanged(win) {
        const active = root.syncingMusicWindows.filter(w => w && w !== win)
        if (win.syncing)
            active.push(win)
        root.syncingMusicWindows = active
        if (!win.syncing)
            Qt.callLater(root.checkMusicStopped)
    }

    function musicWindowsFor(scope, win) {
        return root.syncingMusicWindows.filter(w => w && (scope === "*" || w === win))
    }

    function scopeIncludes(scope, category) {
        return scope === "*" || scope === category
    }

    function categoryWasApproved(category) {
        return root.approvedCategories.indexOf(category) !== -1
    }

    function nextActiveCategory(scope, targetWindow) {
        if (root.scopeIncludes(scope, "backup")
                && !root.categoryWasApproved("backup")
                && backupManager.has_active_tasks())
            return "backup"

        if ((scope === "music" && targetWindow.backingUp)
                || (root.scopeIncludes(scope, "io_manager") && ioManager.has_active_tasks()))
            return "io_manager"

        if (root.scopeIncludes(scope, "flash") && FlashManager.busy)
            return "flash"

        if (root.scopeIncludes(scope, "music")
                && root.musicWindowsFor(scope, targetWindow).length)
            return "music"

        return ""
    }

    function resetPendingClose() {
        root.pendingWindow = null
        root.pendingExitWindow = null
        root.pendingScope = ""
        root.activeCategory = ""
        root.approvedCategories = []
        root.retryCloseAfterDialog = false
        root.waitingForWorker = false
        root.flashCancelFailed = false
    }

    function handler(scope, closeEvent, targetWindow) {
        // A second close request can arrive while another window owns the prompt.
        if (closingDialog.visible || (root.pendingWindow && root.pendingWindow !== targetWindow)) {
            if (scope === "*" && root.pendingScope !== "*")
                root.pendingExitWindow = targetWindow
            closeEvent.accepted = false
            return true
        }

        const continuingClose = root.pendingWindow === targetWindow
            && root.pendingScope === scope
        if (!continuingClose)
            root.approvedCategories = []

        const category = root.nextActiveCategory(scope, targetWindow)
        if (category === "") {
            if (root.pendingWindow === targetWindow) {
                const exitWindow = root.pendingExitWindow
                root.resetPendingClose()
                if (exitWindow) {
                    // Retry through the app close handler to check remaining operations.
                    Qt.callLater(function () { exitWindow.close() })
                }
            }
            return false
        }

        // Returning from onClosing does not reject a close request. The event must be vetoed.
        closeEvent.accepted = false

        root.pendingWindow = targetWindow
        root.pendingScope = scope
        root.activeCategory = category
        root.retryCloseAfterDialog = false
        root.flashCancelFailed = false
        root.waitingForWorker = category === "flash" && !!FlashManager.state.cancellationRequested
        closingDialog.parent = targetWindow.contentItem
        closingDialog.open()
        if (scope === "music" && !DeviceContext.getDevice(targetWindow.udid))
            root.cancelCurrentCategory()
        return true
    }

    function keepWorking() {
        root.retryCloseAfterDialog = false
        closingDialog.close()
    }

    function cancelCurrentCategory() {
        if (root.waitingForWorker)
            return
        if (root.activeCategory === "music") {
            root.waitingForWorker = true
            for (const win of root.musicWindowsFor(root.pendingScope, root.pendingWindow))
                win.backend.cancel()
            root.checkMusicStopped()
            return
        }
        if (root.activeCategory === "flash") {
            if (!FlashManager.busy) {
                root.retryCloseAfterDialog = true
                closingDialog.close()
                return
            }
            root.waitingForWorker = true
            if (!FlashManager.cancel_flash()) {
                root.waitingForWorker = false
                root.flashCancelFailed = true
            }
            // A cancellation request is not completion. Do not approve this
            // category or retry closing until the worker actually finishes.
            return
        }
        if (root.activeCategory === "io_manager") {
            root.waitingForWorker = true
            if (root.pendingScope === "music")
                ioManager.cancel_job(root.pendingWindow.backupJob)
            else
                ioManager.cancel_all_jobs()
            root.checkTransfersStopped()
            return
        }
        if (root.activeCategory === "backup")
            backupManager.cancel_all_operations()

        const approved = root.approvedCategories.slice()
        approved.push(root.activeCategory)
        root.approvedCategories = approved
        root.retryCloseAfterDialog = true
        closingDialog.close()
    }

    function checkTransfersStopped() {
        if (root.activeCategory !== "io_manager" || !root.waitingForWorker)
            return
        if (root.pendingScope === "music" ? root.pendingWindow.backingUp : ioManager.has_active_tasks())
            return
        root.waitingForWorker = false
        root.retryCloseAfterDialog = true
        closingDialog.close()
    }

    Connections {
        target: ioManager
        function onExportJobFinished() {
            Qt.callLater(root.checkTransfersStopped)
        }
        function onImportJobFinished() {
            Qt.callLater(root.checkTransfersStopped)
        }
    }

    function checkMusicStopped() {
        if (root.activeCategory !== "music" || !root.waitingForWorker)
            return
        if (root.musicWindowsFor(root.pendingScope, root.pendingWindow).length)
            return
        root.waitingForWorker = false
        root.retryCloseAfterDialog = true
        closingDialog.close()
    }

    Connections {
        target: FlashManager

        function onFlashFinished(success, cancelled, error) {
            if (root.activeCategory !== "flash" || !root.waitingForWorker)
                return
            root.waitingForWorker = false
            root.retryCloseAfterDialog = true
            closingDialog.close()
        }
    }

    AnimatedDialog {
        id: closingDialog
        modal: true
        focus: true
        anchors.centerIn: parent
        width: Math.min(460, parent ? parent.width - 48 : 460)
        standardButtons: Dialog.NoButton
        closePolicy: root.waitingForWorker ? Popup.NoAutoClose : Popup.CloseOnEscape

        onClosed: {
            if (!root.retryCloseAfterDialog) {
                root.resetPendingClose()
                return
            }

            root.retryCloseAfterDialog = false
            const targetWindow = root.pendingWindow
            Qt.callLater(function () {
                if (targetWindow)
                    targetWindow.close()
            })
        }

        contentItem: ColumnLayout {
            spacing: 16

            Label {
                Layout.fillWidth: true
                text: root.activeCategory === "music"
                    ? (root.waitingForWorker ? qsTr("Stopping Music Sync") : qsTr("Music Sync Is Running"))
                    : root.activeCategory === "flash"
                    ? (root.waitingForWorker ? qsTr("Stopping Firmware Restore") : qsTr("Firmware Restore Is Running"))
                    : root.activeCategory === "backup"
                    ? qsTr("Backup Operations Are Running")
                    : root.pendingScope === "music" ? qsTr("Music Backup Is Running")
                    : qsTr("File Transfers Are Running")
                color: Theme.text
                font.pixelSize: 20
                font.weight: Font.DemiBold
                horizontalAlignment: Text.AlignHCenter
            }

            Label {
                Layout.fillWidth: true
                text: {
                    if (root.activeCategory === "music") {
                        if (root.waitingForWorker)
                            return qsTr("Keep the device connected. This window will close when the current music sync finishes.")
                        return root.pendingScope === "*"
                            ? qsTr("Stop pending music operations and quit after the current syncs finish?")
                            : qsTr("Stop pending music operations and close this window after the current sync finishes?")
                    }
                    if (root.activeCategory === "flash") {
                        if (root.waitingForWorker)
                            return qsTr("Cancellation requested. Keep the device connected while the restore reaches a stopping point. This window will close when the restore has stopped.")
                        if (root.flashCancelFailed)
                            return qsTr("The cancellation request could not be sent. Keep this window open and try again.")
                        if (!FlashManager.state.canCancel)
                            return qsTr("The firmware restore cannot be cancelled at this stage. Keep the device connected and wait for it to finish.")
                        return root.pendingScope === "*"
                            ? qsTr("A firmware restore is in progress. Cancel it and quit after the restore has stopped?")
                            : qsTr("A firmware restore is in progress. Cancel it and close this window after the restore has stopped?")
                    }
                    if (root.activeCategory === "backup") {
                        return root.pendingScope === "*"
                            ? qsTr("A backup or restore is still in progress. Quitting now will cancel it. Do you want to cancel the active backup tasks and quit?")
                            : qsTr("A backup or restore is still in progress. Closing this window will cancel it. Do you want to cancel the active backup tasks and close?")
                    }

                    if (root.waitingForWorker)
                        return qsTr("Waiting for file transfers to stop…")
                    if (root.pendingScope === "music")
                        return qsTr("Cancel this music backup and close the window? The incomplete backup will be removed.")
                    return root.pendingScope === "*"
                        ? qsTr("One or more file transfers are still in progress. Quitting now will cancel them. Do you want to cancel the active transfers and quit?")
                        : qsTr("One or more file transfers are still in progress. Closing this window will cancel them. Do you want to cancel the active transfers and close?")
                }
                color: Theme.textMuted
                wrapMode: Text.WordWrap
                horizontalAlignment: Text.AlignHCenter
            }

            Rectangle {
                Layout.fillWidth: true
                Layout.preferredHeight: 1
                color: Theme.separator
            }

            RowLayout {
                Layout.fillWidth: true
                spacing: 10

                Item { Layout.fillWidth: true }

                Button {
                    text: qsTr("Keep Working")
                    enabled: !root.waitingForWorker
                    onClicked: root.keepWorking()
                }

                Button {
                    enabled: !root.waitingForWorker
                        && (root.activeCategory !== "flash" || !FlashManager.busy || !!FlashManager.state.canCancel)
                    text: root.waitingForWorker ? qsTr("Cancelling…")
                        : root.activeCategory === "flash"
                        ? (root.pendingScope === "*" ? qsTr("Cancel Restore and Quit") : qsTr("Cancel Restore and Close"))
                        : root.pendingScope === "*"
                        ? qsTr("Cancel Tasks and Quit")
                        : qsTr("Cancel Tasks and Close")
                    palette.buttonText: Theme.dangerText
                    onClicked: root.cancelCurrentCategory()
                }
            }
        }
    }
}
