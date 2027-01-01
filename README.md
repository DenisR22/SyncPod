# SyncPod

A small Mac menu bar app that sends your Mac's sound to several HomePods at once, over AirPlay 2.

<img src="docs/window.png" width="300" alt="The SyncPod window">

This is a learning project: the code was written by Claude, Anthropic's AI, at my request, so I could understand how an app like this works. Everything is in Swift, from audio capture to the AirPlay protocol, with no external dependencies.

## What it does

- Finds the HomePods on your network and plays them together, on a shared clock.
- One volume for all speakers, or one volume per speaker.
- The Mac's volume keys and the + and - buttons on the HomePods work while streaming.
- You can add or remove a speaker without interrupting the others.
- In English or French, following your macOS language (English if yours is neither).

## Install

You need macOS 26 or later (for Liquid Glass) and Xcode 26 or later. There is no ready-made app to download yet.

```bash
git clone https://github.com/DenisR22/SyncPod.git
cd SyncPod
scripts/install.sh
open /Applications/SyncPod.app
```

A speaker icon appears in the menu bar: SyncPod has no main window and no Dock icon. macOS asks for access to the local network, then for permission to record the Mac's audio: both are required.

## Known limitations

- Only tested with two HomePod minis (version 27.3), on a single Mac.
- Sound plays with a 2-second delay: fine for music, not for videos or games.
- A slight crackle was heard once while changing the volume. The cause is still being investigated.
- Putting the Mac to sleep and unplugging a speaker while streaming have not been tested.
- Apple does not document AirPlay: an update could break streaming.

## How it's built

| Folder | Role |
|---|---|
| `Sources/Capture` | captures the Mac's sound (Core Audio) |
| `Sources/AirPlay` | the protocol: connection, pairing, encryption, clock, sending audio |
| `Sources/SyncPod` | the app |
| `scripts` | build and install the app |

## Trademarks

Independent project, not affiliated with Apple. HomePod, AirPlay and Mac are trademarks of Apple Inc.
