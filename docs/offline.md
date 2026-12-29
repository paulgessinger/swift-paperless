# Offline & Sync

Swift Paperless keeps a copy of your document list on your device, so you can keep browsing without a connection. You choose how much more it keeps.

Changes need a connection. If you edit, upload or delete something while offline, the app tells you that it wasn't saved. It doesn't retry later.

## What is kept

You can choose this separately for each server, in **Settings → Offline & Sync → Offline browsing**:

| | Recently browsed (default) | All document text | Entire library |
|---|---|---|---|
| Titles, tags and other details of every document | Yes | Yes | Yes |
| Text and notes | Documents you open | All | All |
| PDF files | Documents you open | Documents you open | All |
| Saved views | The ones you open | The ones you open | All |

"All document text" was added in version 1.12.

Files you only opened are kept until they take up 500 MB. After that, the ones you opened longest ago are removed first.

From version 1.12, you can also filter and search offline. Searching document contents needs "All document text" or "Entire library". Some filters only work with a connection.

## Keep a document or saved view offline

Use **Keep offline** on a document or saved view to download its files and keep them, whichever option you chose above. They are never removed to free up space.

The download starts right away, **also over cellular and in Low Data Mode**. The app warns you before it does this for a whole saved view.

You can find everything you've kept under **Kept offline** in the saved view selector.

## Background downloads and cellular data

- Files for "Entire library" only download over Wi-Fi, unless you turn on **Sync over cellular** for that server. Low Data Mode always pauses them.
- For downloads to continue while the app is closed, **Background App Refresh** has to be on for the app in the iOS Settings app. iOS decides when they run, so a large library can take a while.
- Downloads pause if your device is low on storage.

The **Offline & Sync** screen shows how far the sync has got and which parts failed.

## Free up space

**Offline & Sync** shows how much space the app uses. **Remove downloads** removes the files for one server or for all of them. Nothing is deleted on the server.

With "Entire library", or for anything you keep offline, the files download again with the next sync. To free up space for good, switch to an option that keeps less first.

## Keep nothing on the device

From version 1.13, you can turn on **Don't keep data on this device** under **Settings → Preferences → Data on this device**. It applies to all servers after you restart the app.

Document lists, details and text are then only held in memory, and files you open are removed when you leave the app. Your servers and settings stay on the device. The app can't show any documents without a connection in this mode.
