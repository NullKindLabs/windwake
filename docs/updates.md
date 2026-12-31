# Updates

Windwake finds a new version by itself, shows it in one quiet line, and puts it in place when you say so.

## What you see

- **Settings → General → Updates** has the version, *Check now*, what is new, and a switch for looking by itself.
- When there is a new version, the drawer of the strip and the menu show one line. *Later* hides it in the drawer until the next version.
- "Check for updates" and "update Windwake" work spoken or typed, without a model. Only the whole sentence counts, so "update my notes" stays a normal request.

*Update* downloads and checks the new version while you go on. It then waits until no task, background task, coding agent, watched window, lesson or download is active, and nobody has spoken, typed or clicked for 3 seconds. Windwake restarts in the background and says once that it is updated. If you quit Windwake while the update waits, it goes in place then, and Windwake stays closed.

If anything goes wrong, the version you have stays as it is. The line says what happened, and offers *Try again* and the release page.

## When it looks, and what it sends

Five minutes after the start, then every six hours, and a minute after the Mac wakes if it was due. It waits while Windwake is busy. In between nothing runs.

A look is one request to `github.com/NullKindLabs/windwake/releases/latest/download/appcast.xml`, which GitHub passes on to its own file host. It sends the program name "Windwake", the language "en" and GitHub's mark for the list it already has, so an unchanged list is not sent again. It does not send your version, your macOS or a cookie. As with every request, GitHub sees your IP address.

## How it is kept safe

- [Sparkle 2](https://sparkle-project.org) downloads the update, checks it, and swaps the app. It is loaded only when you start an update, so it costs nothing before that.
- `appcast.xml` and the zip each carry an Ed25519 signature. The app has the public key and checks the list before it shows anything from it. Sparkle checks the list again, and the zip before it unpacks it.
- Only the address of the official releases is accepted, whatever the list says, and only the version you were shown is installed.
- The new app is signed with the same certificate as the old one, so macOS keeps the permissions you gave.

A build without the public key does not look for updates. It has a button to the release page instead.

## How a release is signed

| Name on GitHub | Kind | Content |
| --- | --- | --- |
| `WINDWAKE_UPDATE_PUBLIC_KEY` | variable | Ed25519 public key, 32 bytes in base64 |
| `WINDWAKE_UPDATE_PRIVATE_KEY` | secret | Ed25519 private key (the seed), 32 bytes in base64 |

1. The `macos` job builds the app with the public key inside and adds `Windwake-VERSION-arm64.zip` to the DMG. It never sees the private key.
2. The `publish` job, which runs only for a tag, signs the zip and writes `appcast.xml` with `scripts/update-feed.mjs`. It then checks both again with the public key.
3. The release gets the DMG, `SHA256SUMS.txt` (still about the DMG alone), the zip and the list.

With neither key, the release is made as before, without a list. With only one, with two that do not match, or with a key but no signing certificate, the release stops.

Prereleases are not offered, because GitHub's "latest" leaves them out.

## When a key is lost or stolen

**Lost private key.** Installed copies accept nothing signed by another key. Make a new pair, set both values, and release. Everybody has to download that version by hand once. Say so in its notes. Updates work again from there.

**Stolen private key.** Do the same at once. The key alone reaches nobody: a forged list would also have to be in the releases of this repository, so check who can write to it.

**New signing certificate.** Updates still install, but macOS asks for Accessibility and the other permissions again.

## Checks

- `OpenfallChecks UpdateTests`: versions, the list and its signature, when to look, when to restart, the phrases.
- `scripts/check-packaging-offline.sh`: signing order, the archive, and every wrong pair of keys, with made-up ones.
- `scripts/check-privacy.sh`: addresses, headers, cookies, and that only the publish job reads the private key.
- `scripts/check-update.py` (on a Mac, with a debug build): the whole way from an old version to a new one with a made-up app, server and keys. It also tries changed and wrongly signed files, a disk image, a locked folder and no network.
