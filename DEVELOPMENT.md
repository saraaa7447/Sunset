# Sunset development notes

Build, architecture, and smoke-test notes for Sunset. The app signs in with a handle using either an app password or browser sign-in (OAuth) and loads live data through a bundled Python helper using `atproto`. The account's PDS is discovered from the handle or supplied in the optional Service field, so any ATProto provider works.

## Requirements

- macOS 14 or later
- Xcode Command Line Tools
- Python 3.12, 3.13, or 3.14 for the development venv

## Build and run

From the repository root:

```bash
./setup-python.sh
./build.sh
open build/Sunset.app
```

`setup-python.sh` creates `python/venv` and installs `atproto==0.0.75`. Set `SUNSET_PYTHON` to use another interpreter:

```bash
SUNSET_PYTHON=/usr/local/bin/python3.13 ./setup-python.sh
```

`build.sh` builds the native architecture in `debug` configuration by default. Pass `--release` (or `SUNSET_CONFIGURATION=release`) for an optimized build and `--zip` to package a distributable `.zip` archive. It uses `python/bundle-<arch>` when present and falls back to `python/bundle`. It signs ad hoc by default. For a stable signing identity, set `CODESIGN_IDENTITY` or write the identity name to `.codesign-identity`.

For architecture-specific portable builds, create a runtime and build the app with the same target architecture:

```bash
./bundle-python.sh --arch arm64
./bundle-python.sh --arch x86_64
./build.sh --arch all --release --zip
```

Explicit builds write `build/Sunset-arm64.app` and `build/Sunset-x86_64.app` (and matching `.zip` archives when `--zip` is passed). Both `bundle-python.sh` and `build.sh` also accept `SUNSET_ARCH=arm64|x86_64|all`. Cross builds fetch target wheels with pip, so those wheels must be available. `requirements.txt` pins the bundled Python package set.

## App icon

`make-icon.sh` draws a PNG or SVG source (defaulting to `Resources/SunsetLogo.svg`) into Apple's macOS icon grid, builds `Resources/AppIcon.icns`, and writes `Resources/AppLogo.png`.

```bash
./make-icon.sh
```

## Licensing

Sunset is intended to be distributed under AGPL-3.0. The full license text goes in `LICENSE`. Third-party attribution lives in `THIRD_PARTY_NOTICES.md`, with the full texts under `Resources/Licenses/`. `build.sh` copies the notices and `LICENSE` into the app when present.

## Continuous integration

GitHub Actions workflows live in `.github/workflows/`:

- `ci.yml` lints the shell scripts, `Resources/bridge.py`, and `Resources/Info.plist`, then builds, signs, verifies, and uploads `arm64` and `x86_64` `.zip` artifacts on pushes to `main` and pull requests.
- `release.yml` builds release `arm64` and `x86_64` archives with `SHA256SUMS.txt` and publishes them to a GitHub Release when a `v*` tag is pushed.

## Signing in

Leave the **App password** field empty to authorize through your provider's own page (ATProto OAuth with PKCE and DPoP), or fill it in to sign in with an app password from your provider. The sign-in button switches between **Continue in browser** and **Sign in** to show which method will be used. Browser sign-in never sees the account password. For app passwords, enable **Direct Message** access if DMs are needed.

The bridge resolves the handle's DID document and uses its advertised PDS as the SDK `base_url` for app-password sign-in. The optional Service field overrides detection (for example `https://bsky.social`); `*.bsky.social` handles skip discovery. `set_cookies` reads `pds_endpoint` back out of the session string on launch. With OAuth, `AsyncOAuthSession.pds_endpoint` (the token audience) drives every cloned XRPC client, so all requests keep targeting the original provider. Saved accounts record the PDS origin and sign-in method too.

OAuth uses `AsyncOAuthClient.loopback()` with the registered redirect `http://127.0.0.1/`. The loopback client registers `atproto transition:generic transition:chat.bsky`: the basic `atproto` scope alone does not grant repo writes or chat, so posting fails with an unauthorized error. If a provider rejects the transition scopes at the pushed-authorization request, the bridge retries `authorize()` with just `atproto`. `Resources/bridge.py` starts a `LoopbackCallbackServer`, calls `authorize()`, emits an `oauth_url` event that Swift opens in the default browser, waits up to five minutes for the redirect, and finishes with `callback()`. Tokens and the DPoP key are persisted in the macOS Keychain (service `Sunset OAuth Sessions`) via a small `KeychainJSONStore` that implements the SDK session-store interface; any legacy `oauth-sessions.json` file is migrated in and removed. `oauth-account.json` holds only the DID, handle, service, and a permissions version so `oauth_restore` can refresh and reattach the session on launch. Sessions saved before the scope change are treated as needing one re-authorization. `oauth_clear` revokes and removes everything on logout. Providers without OAuth support can still use the app-password path.

Chat proxying is provider-aware as well. On first DM use, `resolve_chat_service_did` checks the session DID document, the account DID document, and `did:web:<pds host>` / `did:web:chat.<pds host>` for a `#bsky_chat` service. When none advertises one, it falls back to `did:web:api.bsky.chat`. `chat_service`/`chat_did` login parameters can override discovery. The resolved DID is sent as `atproto-proxy` through the account's PDS via `client.with_proxy("bsky_chat", did)`. Proxying is best-effort with OAuth sessions: a provider that rejects DPoP-bound proxy headers will need a service-auth token instead.

For app-password accounts, the active session is stored in the macOS Keychain under `Sunset Session` with account `current`, and passwords live under `Sunset Saved Accounts` keyed by lowercase handle. Browser accounts keep their OAuth tokens/DPoP key in the macOS Keychain under `Sunset OAuth Sessions` and do not use the session Keychain. Remembered accounts are stored in `~/Library/Application Support/Sunset/saved-accounts.json` with `0600` permissions, including their sign-in method.

Older builds stored the session in `session.json`. Sunset migrates it to the Keychain on launch and removes the file after a successful migration. Logging out clears the active session (and revokes browser sessions). Saved accounts remain in the picker until removed.

## Architecture

### App and windows

- `AppDelegate` and `MainWindowController` manage the app lifecycle, menu bar, and independent main windows.
- `WindowCoordinator` owns auxiliary windows for composers, DMs, settings, drafts, scheduled Skeets, alt text, about, and the image viewer.
- `AppRootView` switches between sign-in and the main UI. `RootView` hosts the full sidebar and compact icon rail.
- `NavigationLoadGate` prevents stale navigation requests from replacing the current destination.

### State and data

- `AppStore` is the source of truth for live caches, read state, and optimistic updates.
- `LiveDataController` owns the bridge process, session restore, pagination, refresh loops, scheduled publishing, and mapping bridge responses into models.
- `TabCache` restores pages, cursors, and navigation state between panels. `SessionState` persists window and composer state.
- `ImageCache` shares decoded images across timelines, detail panes, and the viewer.

### Bridge

`PythonBridge` is a JSON-lines RPC client over a child process. `Resources/bridge.py` translates those calls to `atproto` for timelines, profiles, search, lists, notifications, threads, publishing, media upload, DMs, and session persistence.

Skeet identifiers use `status_id = at://uri|cid`. Link facets are serialized as byte offsets so shortened links keep their full target.

### Local data

- `SkeetArchiveStore` keeps the local SQLite archive at `~/Library/Application Support/Sunset/archive.sqlite`. It is a cache and saved-copy store, never an authorization signal.
- `DraftStore` and `ScheduledStore` keep local drafts and scheduled Skeets in the app support directory.
- `SavedAccountsStore` persists remembered account metadata and Keychain app passwords.
- `ContentFilters` owns local mute rules, display filters, saved searches, and read markers.
- `AccountNotesStore` stores private per-handle notes locally.
- `TranslationStore` keeps translation API keys in the Keychain.

### UI

- `ComposeView` and `ComposeMedia` handle Skeet composition, replies, quotes, mentions, media, drafts, and scheduling.
- `TimelineView`, `SkeetRowView`, and `SkeetDetailView` render feeds, actions, threads, and blocked or deleted saved content.
- `ProfileView`, `DetailPane`, and `ProfileConnectionsView` render profiles, followers, following, lists, and local relationship observations.
- `NotificationsView`, `DirectMessageView`, and `MessagesView` cover activity, DM composition, reactions, and history.
- `ImageViewerView` provides the edge-to-edge media viewer with zoom, playback, alt text, and sharing.
- `ShinigamiEyes` adds optional community labels and local moderation actions.
- `AboutWindowView`, `SettingsView`, and `SkeetShare` handle app information, preferences, and sharing.

## Bluesky mapping notes

- **Home** and **Following** both use `get_timeline()`. Bluesky does not expose an exact For You/Following split here.
- **Saved** uses server bookmarks when available and falls back to local storage when the service does not support them.
- **Profile tabs** map to `posts_no_replies`, `posts_with_replies`, `posts_with_media`, reskeets from the author feed, and `get_actor_likes` for your own profile.
- **Notifications** come from one Bluesky stream. **People I follow**, **Replies**, **Follows**, and **Post alerts** are local filters.
- **Replies** load in batches. The detail view walks the available ancestor chain above the selected reply.
- **Followers** and **Following** use the AppView graph APIs. **Unfollowers** use bounded local DID snapshots.
- **On lists** and **Blocked by** use Skylens' public index and are informational only. **Blocked by** also shows local observations from the archive.
- **Explore** uses official search where possible. Trending is best effort from an unspecced endpoint, and media search is a local filter because `atproto 0.0.75` has no server-side media search.
- Bluesky terminology stays native: **Skeet**, **Reskeet**, likes, follows, and bookmarks. Fixed ATProto identifiers keep their original names.

## Current limitations

- Skeets support up to 3,000 characters, four images, or one video. Photos and video cannot be mixed.
- Skeets do not support polls and cannot be edited after publishing. The composer hides both features.
- Bluesky has no per-media sensitive flag. Sensitivity comes from account and label metadata.
- Direct messages are text only. DMs require an app password with Direct Message access.
- Another account's Likes cannot be viewed. Bluesky only exposes the signed-in actor's likes.
- Local saves and folders are not synced across devices or accounts.
- Notification filters are local display filters, not separate server timelines.
- There are no official impression counts. Trending is unofficial and may disappear.
- **Follows you** and parent context are best effort when the service does not return them.
- Skylens data can be incomplete or unavailable and never controls moderation in Sunset.
- Mute rules, filters, saved searches, read markers, drafts, and scheduled Skeets are local to Sunset.
- The SQLite archive is per-Mac and can be cleared from **Settings → Archive**. Clearing it does not affect Bluesky.
- Blocking creates an ATProto record, but there is no unblock UI yet.
- Scheduled Skeets are checked once a minute while Sunset is running. A missed time publishes on the next launch.
- Background refresh, notifications, and scheduling require Sunset to be running. Closing the last window keeps the app in the Dock.
- Bundling Python may be unsuitable for Mac App Store distribution.

## Smoke test

Run these after `./setup-python.sh` and `./build.sh`.

### Sign-in and accounts

- Confirm sign-in appears when no session exists.
- Leave the app password empty, confirm the button reads **Continue in browser**, sign in on the provider page, and confirm the browser tab shows the completion message, the sign-in window closes, and Home loads.
- Type an app password and confirm the button changes to **Sign in**; clear it and confirm it changes back.
- Post a skeet with a browser session and confirm it succeeds (the basic OAuth scope alone cannot write to the repo).
- Relaunch and confirm the browser session restores without opening the browser again.
- Add another account from the account picker and confirm the sign-in window closes as soon as it succeeds.
- Open the sidebar account menu and confirm every saved account appears; switch to one and confirm the timeline reloads as that account.
- Sign in with a valid app password and confirm Home loads.
- Sign in with an app password without DM access and confirm DMs show a clear permission error.
- Enter a wrong password and confirm the error is friendly and no session is saved.
- Relaunch and confirm the session, window destination, composers, and media viewer restore.
- Remove the Keychain session, relaunch, and confirm saved accounts sign in with one click.
- Confirm `saved-accounts.json` is `0600` and contains no password or session string.
- Log out and confirm the account stays in the picker until removed.

### Navigation and layout

- Switch panels, resize the divider, and confirm compact mode is only the icon rail.
- Open Settings, Drafts & Scheduled, and an Alt Text editor as separate windows and close them with Command-W.
- Use **File → New Window** and confirm both windows navigate independently.
- Click sidebar items rapidly and confirm the last selection wins.
- Open and close a Skeet detail view and confirm it slides in from the right.

### Feeds, profiles, and threads

- Switch between **Home** and **Following** and confirm both load and paginate.
- Scroll to the bottom of each feed, profile tab, search result set, notification list, and reply list and confirm pagination.
- Open a reply from a feed and from detail. Confirm the available ancestor chain appears above it.
- Click a mentioned handle and a hashtag. Confirm they open the profile and Explore.
- Open your profile and confirm avatar, banner, name, handle, bio, website, and tabs load.
- Hover a banner and confirm the expand button appears. Expand to 3:1, collapse again, and confirm clicking elsewhere opens the image viewer.
- Confirm linked text shows the full URL on hover and opens the full target.
- Open Followers and Following and confirm rows open profiles and pagination works.
- Open **On lists** and **Blocked by** and confirm partial or unavailable results are labeled.
- Confirm **Follows you** appears when the relationship is returned.
- Open a blocked Skeet and confirm it shows the blocked label and any saved content.
- Open a deleted archived Skeet and confirm the deleted label and saved copy.

### Composing and media

- Open a composer and confirm the counter starts at `0/300` and there is no poll button.
- Attach four images and confirm alt text, removal, and image-only publishing work.
- Attach one video and confirm it cannot be combined with photos.
- Drag files in and paste an image. Confirm both attach correctly.
- Type `@` and confirm suggestions insert the handle at the cursor.
- Publish text, images, and video. Confirm the composer closes and the new Skeet appears without a full refresh.
- Reply and quote a Skeet and confirm the parent and quote cards render.
- Open the composer with no text and confirm the schedule control can stage a time while the main button stays disabled.

### Actions and saved Skeets

- Like, unlike, reskeet, undo reskeet, and bookmark a Skeet. Confirm counts and icons update.
- Save and unsave a Skeet and confirm the Saved panel updates.
- Create a saved folder and add a Skeet from its share menu.
- Follow and unfollow from a profile and confirm the button updates.
- Delete one of your own Skeets and confirm the confirmation and cache removal.
- Add, edit, and remove a private note and confirm the note icon and local file update.

### Direct messages

- Start a new message from the sidebar menu and send text.
- Open Messages and confirm conversation history loads and earlier messages page in.
- Add or remove an emoji reaction and delete one of your messages.
- Confirm DM composers offer no photo or video attachments.

### Drafts, settings, and local state

- Save a draft with text, media, and reply context. Reopen it and confirm everything restores.
- Schedule a Skeet and confirm the countdown and local publishing.
- Confirm Settings tabs are Archive, Timeline, Notifications, Moderation, Appearance, Extras, and About.
- Add a mute filter and confirm matching Skeets disappear from feeds, profiles, search, replies, and notifications.
- Toggle timeline filters and confirm they apply after live data arrives.
- Clear read markers and confirm they disappear.
- Refresh archive stats and confirm the card counts update.
- Archive your profile, clear snapshots, clear one author, clear all Skeets, and clear the entire archive.
- Export archived Skeets and confirm the CSV is `0600` with working `bsky.app` links.
- Confirm saved-account avatars appear on the sign-in screen.

### Media, sharing, and notifications

- Open a multi-image Skeet and confirm the counter and index badges track the visible image.
- Open the media viewer and confirm play/pause, scrubbing, mute, volume, arrow keys, and zoom.
- Download media and copy recognized text from a still image.
- Copy a Skeet link and confirm it uses `https://bsky.app/profile/{handle}/post/{rkey}`.
- Copy a Skeet as a screenshot and confirm author, text, media, badges, and Sunset mark appear.
- Translate a Skeet inline and hide the translation with **Show original**.
- Send a test notification and confirm macOS banners work.
- Switch notification filters and confirm each keeps its own list and pagination.
- Confirm the Dock badge clears when Notifications is viewed.
- Receive a DM and confirm the banner opens the correct conversation.
- Open About and confirm the version, creator credit, Website, and Donate links.
- Quit and reopen Sunset and confirm the main window frame restores. Move it offscreen and confirm it recenters.
