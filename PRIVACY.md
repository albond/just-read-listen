# Privacy policy

Effective date: December 7, 2026

Product: Just Read & Listen (iPhone, iPad, Mac, Apple TV and Apple Watch)

Maintainer: albond

Contact: [albond.dev@proton.me](mailto:albond.dev@proton.me)

## In short

Just Read & Listen has no account, no advertising, no analytics and no tracking. The maintainer runs no
server for the app and receives none of your books, notes, reading history or settings.

## Your books and reading data

Books you add, your reading places, bookmarks, highlights, notes, statuses, statistics and settings are
stored on your device. Statistics are counted on the device and never leave it except through the sync
you choose below.

## Sync you choose

If you turn on sync, your library and reading data are copied to storage you pick, and only there:

- **iCloud** — iCloud Drive, the app's private CloudKit database and the iCloud key-value store of your
  own Apple Account. Apple handles this data under its own privacy policy; the maintainer cannot read it.
- **SMB or WebDAV** — a file server or service whose address and credentials you enter. Passwords are
  kept in your Keychain.

With "This device only", nothing is synced.

## Voices

- **Apple voices** run on your device.
- **Cloud voice services** (for example ElevenLabs, OpenAI, Google Cloud, Amazon Polly or Azure AI
  Speech) are used only if you add your own key for them. While a book is read aloud with such a voice,
  the text being read is sent directly from your device to that service to turn it into speech. That
  service's own terms and privacy policy apply. Keys are kept in your Keychain and may sync through
  iCloud Keychain.
- **Your own server** (Open TTS Contract) receives the text being read, at the address you enter.
- **On-device models** are downloaded from Hugging Face when you choose one; after that they run on
  your device. The download is an ordinary web request to Hugging Face.

Speech made by a cloud service or your own server is kept on your device, up to the size you choose in Settings → Voices (or not at all), so the same text is not requested twice.

## Covers

Covers for books without one are drawn on your device. Where the system offers it, Image Playground
creates a cover on your device under Apple's terms.

## Apple Watch, Handoff and widgets

The watch app talks to the app on your iPhone through Apple's watch connection. Handoff passes the book
and place you are reading between your own devices through Apple's services. Widgets and complications
show data from the app on the same device.

## App lock

Face ID, Touch ID or your passcode are checked by the system; the app only learns whether the check
succeeded.

## Crash reports

If you share analytics with Apple, Apple may provide anonymous crash reports to the developer through App
Store Connect. The app itself sends no reports.

## Children

The app collects no personal data from anyone, including children.

## Changes

Changes to this policy are published in this file in the project's repository, with a new effective date.

## Contact

Questions about privacy: [albond.dev@proton.me](mailto:albond.dev@proton.me).
