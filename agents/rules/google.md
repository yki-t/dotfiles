# Google services

Use the rclone remote `google-drive` for all access to Google services.
Do not start a new OAuth flow. Do not use `gcloud` or MCP for this access without user instructions.

## Credentials

- Config: `~/.config/rclone/rclone.conf`, remote `google-drive` (type `drive`, scope `drive`)
- Do not print the output of `rclone config show` or `rclone config dump`. It contains the client secret and the refresh token.

## Reach

| API | State |
|---|---|
| Drive, Docs, Sheets | Usable |
| Slides, Forms | Not enabled in the GCP project |
| Gmail, Calendar, Apps Script | Scope not granted |

If the work needs an API that is not usable, stop and tell the user.

## Access

- Files: use rclone commands (`lsjson`, `cat`, `copy`, `backend query`).
  - Shared drives: `rclone backend drives google-drive:`, then `--drive-team-drive <ID>`
  - Shared with me: `--drive-shared-with-me`
  - Google native formats are exported as docx/xlsx/pptx. Change with `--drive-export-formats`.
- REST API: the access token expires after 1 hour. Run an rclone command to refresh it, then read it.

  ```bash
  rclone about google-drive: >/dev/null
  AT=$(rclone config dump | jq -r '."google-drive".token | fromjson | .access_token')
  curl -H "Authorization: Bearer $AT" "https://sheets.googleapis.com/v4/spreadsheets/<ID>"
  ```
