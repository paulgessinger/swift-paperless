# Shortcuts

You can use Swift Paperless in the Shortcuts app in two ways: with the **Upload Document** action, and by opening [deep links](deeplinks.md).

## Upload a document

**Upload Document** sends a file to Paperless-ngx without opening the app. Log in to your server in the app first, then add the action to a shortcut.

| Field | |
|---|---|
| Document | The file to upload. Filled in with the result of the previous action. |
| Server | Which of your servers to upload to |
| Title | Optional. If you leave it empty, the server picks a title from the filename. |
| Document type, correspondent, tags | Optional |

If you delete a tag, correspondent or document type that a shortcut uses, the upload fails until you edit the shortcut and pick another one.

### Example: upload from the share sheet with fixed tags

1. Create a shortcut, and turn on **Show in Share Sheet** in its details.
2. Add **Upload Document**, and set **Document** to **Shortcut Input**.
3. Pick the server and the tags.

## Open something in the app

Add the **Open URLs** action with a [deep link](deeplinks.md). Some examples:

| Link | What it does |
|---|---|
| `x-paperless://v1/scan` | Start scanning |
| `x-paperless://v1/set_filter?tags=1,2` | Show documents with tag 1 or 2 |
| `x-paperless://v1/set_filter?search=invoice` | Search for "invoice" |
| `x-paperless://v1/document/123` | Open document 123 |

You can add these shortcuts to your Home Screen.

To get the link to a document, open it in the app and choose **Deep link** in the share menu. **With server** adds the server to the link, which is useful if you have more than one.
