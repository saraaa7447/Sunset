<img width="3000" height="1024" alt="Sunsetbanner" src="https://github.com/user-attachments/assets/176e4152-a779-4b1a-9188-3bd78076fd05" />

# Sunset

Sunset is a native macOS client for ATProto, built with SwiftUI and AppKit. It signs in either with an app password or through your provider's browser sign-in (OAuth), then talks to the account's PDS through the official `atproto` Python SDK, so timelines, profiles, notifications, messages, lists, and moderation actions use live data. Any ATProto provider can be used, with the service discovered from the handle or entered at sign-in.

The goal is a Mac-first Bluesky client - multi-window architecture, native menus and keyboard shortcuts, drag and drop, Keychain storage, system notifications, and most importantly... no Chromium/Electron RAM-heavy web applications!

The design and philosophy of this app is mainly inspired by the 2019 Twitter for Mac Catalyst app that has been abandoned since 2023.

[Download here](https://github.com/saraaa7447/Sunset/releases)

<img width="1812" height="1453" alt="image" src="https://github.com/user-attachments/assets/a8b73088-d1ca-4c31-8267-45e7d03590b5" />


## What Sunset can do

### The basics

- All basics needed for a good experience with more to come! That includes a home timeline with a Discover and For you feeds which save scrolling position and cache posts offline. As well as the option to add more feeds using saved searches. 
- Local read markers and a **Last read** divider.
- Timeline filters for replies, Reskeets, media-only Skeets, and verified accounts.
- 300-character composer with up to four images or one video, alt text, drag and drop, clipboard image paste, and live attachment previews.

### Composing and conversations

- Compose new skeets, reply or quote in a pop out window, without blocking the main one. This lets you make doble check stuff before making a post in the same window, without having to open a brand new one and find the exact post you were just on.
- Offline-stored drafts and a custom scheduled skeets feature which the web or mobile apps currently does not support. 

### Profiles and the social graph

- Profile tabs for **Skeets**, **Reskeets**, **Replies**, and **Media**, plus **Likes** on your own profile.
- All basic account features and **more** including  join date, past handles, PDS history, lists you've been added on, who has blocked you, and own-account Unfollowers views
- Private local notes per account, so you never forget who is who :)
- List creation and management, including user lists and moderation lists, with member editing and list timelines.

### Notifications and messages

- Automatic refresh, unread Dock badges, and native macOS banners for new activity and messages.
- Bluesky DMs with conversation history, emoji reactions, message deletion, older-message paging, and new-message composers.

### Saved Skeets and moderation

- Ability for bookmarking skeets locally, as well as server-side.
- Local saved folders.
- Mute filters, muted and blocked account lists, and server moderation lists.
- Local account archive for observed skeets and accounts, with CSV export and clear controls.

## Extra Sunset features

### Shinigami Eyes

Sunset can display optional Shinigami Eyes community labels on Bluesky account names, coloring names red or green using the public Shinigami Eyes filter data. Labels are resolved from lowercase Bluesky handles and Bluesky profile links only.

You can mark an account as anti-trans or trans-friendly, clear a mark, and keep local overrides. Marking queues an encrypted vote for the Shinigami Eyes service. Turning the feature off removes name coloring and the marking menus entirely.

### Translation

Skeets and profile bios can be translated inline without leaving the app. Sunset supports 20 target languages and three providers:

- **Quick** uses Google's public translation endpoint and needs no setup.
- **Google Cloud** uses the official Google Cloud Translation API.
- **Azure Translator** uses the official Azure AI Translator API.

Translations are cached locally so the same Skeet does not need to be translated again. Cloud API keys are stored in the macOS Keychain, and the translation settings live under the Extras tab in Settings.

### Skylens public index

Sunset uses Skylens for two public profile-connection views:

- **On lists** shows public user and moderation lists that mention an account.
- **Blocked by** shows public block relationships from Skylens' reverse index.

These views are informational. Skylens can be incomplete or temporarily unavailable, so Sunset shows partial-result notices instead of treating the index as authoritative. Skylens data never changes who Sunset blocks, mutes, follows, or allows to sign in.

Local **Blocked by** observations recorded from authoritative account details appear separately on your own profile as **Recorded on this Mac**.

### Image and media tools

- Edge-to-edge media viewer for photos, GIFs, and videos that pops up in a new window. Supports text selection directly from images and subject copying using macOS Live Text (all the cool native features, amirite). As well as mouse and trackpad friendly zooming gestures.
- Inline muted autoplay for GIFs and videos.
- **Copy Skeet as Screenshot**, producing a shareable image with author, text, media, quoted Skeet, verified badges, and the Sunset mark.
- Link copying with a configurable domain (default `bsky.app`), since ATProto records are portable across providers.

### Benefits of a native macOS integration

- Multiple independent windows for the main app, composers, DMs, settings, drafts and scheduled Skeets, alt text, the image viewer, sign-in, and About.
- Native menu bar commands, keyboard shortcuts, window restoration, and synchronized navigation across main windows.
- Drag image, GIF, and video files from Finder straight into the composer.
- Clipboard image paste, text selection, force-click profile peeks, and context menus throughout the app.
- macOS notification banners and Dock badges that route back to the relevant notification or conversation.
- A bundled Python runtime so a built app does not depend on a system Python install.
- Composer drafts, scheduled Skeets, filters, saved searches, notes, and read markers stored locally so they survive relaunches.
- A local SQLite archive of observed Skeets and accounts for faster revisits, deleted-Skeet recovery, and CSV export.
- Per-tab page, cursor, and navigation caches so switching panels feels instant.
- Shared decoded-image cache across timelines, profiles, the media viewer, and screenshots.
- A consistent interface that feels nicer and smoother to use than a web app.



<img width="800" height="450" alt="a client too good" src="https://github.com/user-attachments/assets/03211841-c6a7-492a-bc57-3c9dc2dc6128" />

## Account and credential storage

Sunset supports two sign-in methods from the same window. Leave the app password empty for browser sign-in, or enter one to sign in with that app password:

- **Browser (OAuth)** — recommended. Sunset opens your provider's own sign-in page in the browser and receives a callback on a local loopback port. Your account password is never entered in Sunset, and no app password is needed. Sunset asks for posting and messaging permissions as well as basic account access; providers that don't offer those scopes can still use app passwords. Access tokens and the DPoP key are stored in the macOS Keychain (service `Sunset OAuth Sessions`); only the account DID, handle, service, and permissions version are kept in `oauth-account.json` so the session can be restored on launch. Any legacy `oauth-sessions.json` file is migrated into the Keychain and removed.
- **App password** — fill in the optional **App password** field with a password from your provider, which can be revoked independently in that provider's settings. The button changes from **Continue in browser** to **Sign in** as soon as the field has text. The password is stored in the macOS Keychain under the service `Sunset Saved Accounts`, keyed by the lowercase handle, and the active session string is stored under `Sunset Session`, account `current`. The session string also carries the PDS origin so later launches reconnect to the same provider.

Keychain items use `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, so they are readable only while this Mac is unlocked and are not copied to other devices. Remembered account metadata is stored locally at `~/Library/Application Support/Sunset/saved-accounts.json` with `0600` permissions. It contains the handle, display name, DID, avatar URL, home PDS, sign-in method, and last-used date, but no password or token. Translation API keys are also stored in the macOS Keychain.

Saved accounts can sign in again with one click from the sign-in window. Browser accounts are restored silently when possible; if their tokens are gone, Sunset opens the browser again. **Log out** clears the active session and revokes browser sessions; saved accounts remain until you remove them with the trash button, which also removes their app-password Keychain item.

For direct messages with an app password, create one with **Direct Message** access enabled. An app password without DM access can still use the rest of the client but cannot send or read DMs.

### Other ATProto providers

By default Sunset detects your PDS from your handle's DID document, so most handles need no extra setup. If detection fails or your provider needs an explicit server, enter it in the optional **Service** field on the sign-in window (for example, `https://bsky.social`).

The signed-in PDS is saved with the account and in the active session (session string or OAuth token audience), so relaunching and one-click sign-in both reconnect to the same provider. Direct messages use a chat service advertised by the account or provider when one exists, and fall back to Bluesky's hosted chat service otherwise; some providers may not support DMs at all. Shinigami Eyes labels remain tied to Bluesky handles.

## Local data and privacy

The archive, saved folders, drafts, scheduled Skeets, translation cache, account notes, read markers, filters, and saved searches are local to this Mac. They are not Bluesky authorization or security signals, and they are not synced to Bluesky unless the feature explicitly performs a Bluesky action.

The archive can be cleared from the Archite tab in Settings.

## Requirements and build

- macOS 14 or later.
- Xcode Command Line Tools (`xcrun swiftc`).
- Python 3.12, 3.13, or 3.14 for `setup-python.sh`.

From the repository root:

```bash
./setup-python.sh
./build.sh
open build/Sunset.app
```

`setup-python.sh` creates `python/venv` and installs `atproto==0.0.75`. Override the interpreter with `SUNSET_PYTHON=/path/to/python3 ./setup-python.sh`.

For implementation details, build notes, the full architecture, current limitations, and the manual test checklist, see [DEVELOPMENT.md](DEVELOPMENT.md).

## Limits
- Skeets cannot be edited after publishing.
- Skylens and Explore trends are best-effort public data and may be incomplete or unavailable.
- Scheduled Skeets are sent while Sunset is running, or on the next launch if their time passed while the app was closed.
