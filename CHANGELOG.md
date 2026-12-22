# Changelog

All notable changes to BIShare are documented here. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [2.10.1] — 2026-12-23

### Changed
- **Screens before a permission prompt say "Continue".** The photo grid in
  Send and the photo card in Drive explain why BIShare reads the photo
  library and go on with "Continue" instead of "Allow access", as App Review
  guideline 5.1.1(iv) asks.

## [2.10.0] — 2026-12-20

### Added
- **Saved rooms.** Make a room for home, the office or a team and it stays
  until you delete it. Its devices connect to each other by themselves when
  they have BIShare open on the same Wi-Fi, with no code to type again and no
  device that has to be the host.
- **Adding a device is safe.** A new device joins with a code that works only
  while "Add devices" is open, both screens show the same number, and someone
  already in the room has to allow it. Messages and files in a saved room are
  end-to-end encrypted.
- **Rooms that delete themselves.** A saved room can have an end time, for a
  meeting or an event. It then disappears from every device in it; files
  already saved stay.
- **Progress in rooms.** Downloads show how far they are and can be stopped.
  In a saved room, a download that was cut off continues where it was.

### Changed
- **Android 10 to 13: transfers hold Wi-Fi at full speed.** The lock used
  before was one Android ignores while the screen is off.
- **Rooms keep the app awake while files move**, like other transfers do.
- **Files downloaded in a room keep their original date.**

### Fixed
- **Rooms disappeared when the app went quiet.** A local room now survives the
  phone or computer going to sleep and reconnects when the app is back; a
  cloud room no longer closes because the host lost its connection.
- **Mac: local rooms were never found directly on the Wi-Fi**, so they used a
  slower path and did not list files shared before joining.

## [2.9.5] — 2026-12-07

### Added
- **Drive backs up Live Photos whole.** On iPhone, a Live Photo's motion
  (with its sound) is backed up beside the photo and linked to it, so it
  comes back as one Live Photo. A photo already in the Drive gets the link
  once its motion is backed up.

### Changed
- **Drive keeps exact names, like Google Drive.** Uploading, making a folder,
  renaming and moving no longer add " (1)" when the name is taken; a copy
  into the same folder still does.
- **Saving to Photos keeps the original.** iPhone: from the Inbox and from
  Drive, a photo keeps its own file name in Photos, a Live Photo is saved as
  one, and PNG, GIF, WebP and BMP keep the file's date. Android: "Save to
  Photos" in Drive puts the file in the BIShare folder and adds it to the
  gallery there, with its name and date.
- **Folders keep their dates.** Uploading a folder to Drive stores its date;
  downloading it puts the date back.

### Fixed
- **Android: photos lost their location.** Drive photo backup now asks for
  access to photo locations, and photos picked through the system Photo
  Picker are sent and backed up from the original file, with location,
  original name and date.
- **The Drive photo gallery could start at an old date** instead of the
  newest photo.
- **File names** are cleaned only on Windows and Android, where some
  characters are not allowed; macOS, iOS and Linux keep them exactly.

## [2.9.4] — 2026-11-26

### Fixed
- **Mac: Drive no longer keeps loading after an update** when the local
  database already had the column the v7 migration adds.

### Changed
- **Updated components:** 38 packages to their latest patch and minor
  releases, among them flutter_webrtc 1.6.3 (rooms, Web Nearby),
  GoogleSignIn 10.1 (Drive sign-in on iOS and macOS), drift 2.35,
  flutter_zxing 3.1.1, tray_manager 0.8.3 and bonsoir 7.1.
- **Microsoft Store:** every tag submits the Windows build with its own
  release notes in 14 listings.

## [2.9.3] — 2026-11-17

### Added
- **Drive offers to back up your photos.** The first time a Drive is opened
  on a phone with backup off, one sheet offers it: encrypted on the phone,
  over Wi-Fi only, inside the free 5 GB. Saying no is final for the sheet;
  the line above the gallery keeps its "Turn on".
- **Backup says when room runs out, and before.** The line above the gallery
  now tells how many photos and videos are not backed up once the Drive is
  full, and already while there is room when what is left will not fit, with
  the way to more room. A notification says so too when backup stops while
  the app is closed (at most once a week).
- **Free trial on Drive plans, when the store offers one.** The plans page
  shows the trial on the plan that has it ("7 days free"), opens on that
  plan, and names the price that follows by the button. Nothing is shown
  until the App Store or Google Play offers this person a trial.

### Fixed
- **iPhone and iPad: buying a Drive plan could fail on iOS 27 and iPadOS
  27.** The purchase sheet is now opened in the app's window, as Apple asks
  (in_app_purchase_storekit 0.4.17).
- **Android: a plan with an offer in Google Play kept its price.** Play lists
  a plan once more for every offer; the plans page could have shown the
  offer's "Free" in place of the monthly price.
- **Windows, Mac and Linux: the window can be resized and maximized.** It was
  locked to 1000 × 680, and on Windows Maximize moved it to the top-left
  corner at that size (bishare-web issue #1). It now opens at 1000 × 680 and
  goes down to 900 × 600.

## [2.9.2] — 2026-11-15

### Added
- **Connect without Wi-Fi.** The Wi-Fi button on the Send tab: on one phone
  Hotspot starts a hotspot (Android 13+ by itself; elsewhere you turn it on
  and BIShare remembers its name and password) and shows a QR code; on the
  other, Wi-Fi scans it, joins that hotspot (Android 10+ with one system
  question; iPhone shows the name and password to join in Settings) and
  connects the two devices.

### Changed
- **The save folder is used exactly as chosen.** Received files go straight
  into the folder you pick, not into a BIShare subfolder of it; folders by
  type are made inside it. A folder chosen before keeps its BIShare
  subfolder, so files keep landing where they did.
- **Android: any folder of internal storage**, the storage root included,
  from BIShare's own folder browser (the system picker refuses the root), with
  New folder.

### Fixed
- A device listed from an earlier network no longer counts as connected when
  a QR code is scanned; only a device that answers does.

## [2.9.1] — 2026-11-14

### Added
- **Folders by type, your way.** Settings → Folders by type sorts received
  files into Images, Videos, Audio, Documents, Apps, Archives and Other (as
  before), or keeps them all together; on Android, Windows and Linux each type
  can go to a folder of your choice. Apps (APK, EXE, DMG…) now get their own
  folder, and Word, Excel and PowerPoint files go to Documents.
- **Choose the save folder on Android** (with All files access), as on
  computers.
- **Connect by QR code.** Devices → QR icon shows a code with this device's
  address. Scanning it with BIShare on another device on the same Wi-Fi
  connects the two at once, even on networks that hide devices from each
  other (office, hotel, some routers). The code carries the device's
  fingerprint, so only that device is accepted.

### Changed
- Files received in rooms, by link, from a browser and over the stream relay
  are sorted by type too, like direct transfers.
- The share extension's screens and permission prompts are in all 13
  languages.

### Fixed
- **Sharing from the Photos app keeps the original file.** Share → BIShare
  in Photos (the share extension) now asks iOS for the photo or video as it
  was taken (HEIC stays HEIC), keeps its own name and date, and sends a Live
  Photo as its photo and motion together, like choosing it inside BIShare.
- **The share extension is end-to-end encrypted.** It now sends with the same
  X25519 + AES-256-GCM scheme as the app, under one stable identity, so the
  receiver can pin it and accept it automatically.

## [2.9.0] — 2026-11-12

### Added
- **Live Photos travel whole.** The photo and its motion are sent together;
  saved on an iPhone or iPad they are a Live Photo again, and on Android and
  computers they show as one LIVE item that turns back into a Live Photo when
  sent on to an iPhone. Setting: Live Photos (iPhone, Mac).
- **When a name already exists:** keep both (default), replace, or ask in the
  accept prompt.
- **iPhone Duo:** two panes when open, tabs at the side when closed.
- Transfer cards show files done and data sent.

### Changed
- **Transfers survive a locked screen and a dropped Wi-Fi.** Android keeps
  going with a progress notification; iPhone keeps the screen on during a
  transfer. A cut-off file continues from where it stopped instead of
  starting over.
- **Faster with many files:** 100 photos from a mid-range Android phone to a
  Mac in 5.5 s instead of 14.6 s (three files at a time, no second read of
  every file before sending).
- Received files keep the sender's name; the date-and-sender prefix is now a
  setting (off).
- Received photos and videos on Android appear in the gallery where they
  were saved, once a transfer ends; one notification per transfer.

### Fixed
- Photos keep their GPS position when sent from Android.
- The Inbox no longer freezes with many received iPhone photos (HEIC).
- The receive prompt on the other device appears without a long wait after
  a fresh install.

## [2.8.0] — unreleased

### Changed
- **A new look across the app.** Send, Inbox, Drive, Rooms and Settings share
  one flat design: one-row headers, content tabs that swipe, a search behind a
  magnifier, and sheets as plain rows without cards. The shadcn_ui package is
  gone; the app is about 2 MB smaller.
- **Send in one place.** Photos, Videos, Audio, Documents, Apps and More are
  tabs of the Send screen, each with a count of what is chosen. On Android it
  asks once for access to all files.
- **Settings in a clearer order:** this device, Receiving, Sending, Drive,
  Devices and sync, Appearance, Privacy, About. Choices open a sheet; the
  accent sheet names its 12 colours; the PIN is six boxes; the footer shows the
  app's real version.
- **Android TV:** devices on the network, a browser QR to the TV's own address,
  the latest file large and a slideshow.

### Fixed
- Drive photos scroll smoothly (74 to 87 fps on a 90 Hz phone).
- Tabs on Send start at the screen's edge.
- No long dashes left in any language; iOS and macOS permission prompts are
  translated.

## [2.6.3] — 2026-10-17

### Added
- **Another way when no device is found.** While the Share screen is still
  looking for devices, it now offers "Send as a link" (opens Secure Link with
  the file you picked, ready for "Create link") and "Use a browser" (copies
  bishare.app/transfer for the other device; a browser on the same Wi-Fi then
  shows up in the list).

### Fixed
- **Secure Link and live-transfer messages speak your language.** Error
  messages (expired link, already downloaded, timeouts, server errors), the
  live "waiting for the receiver" screen and the nearby QR share options were
  English in every language.
- **No notification prompt before the welcome screens.** On a first launch
  Android and iOS asked for notifications over the splash screen, before
  BIShare had said what it is. The question now comes on the permissions page
  of the welcome screens, and that page shows a permission as allowed when it
  already is.
- **Welcome screens fit the device.** Android, Windows and Linux no longer see
  the Apple-only Nearby Mode slide or a "Local Network" permission that asked
  for nothing.
- **The top buttons on the Share screen have names.** Scan, QR Beam, Secure
  Link, Nearby and Refresh show a label on long-press or hover, and screen
  readers announce them instead of "button".
- **The app is called "BIShare" everywhere.** The name under the icon was
  "bishare" on Android, "Bishare" on iPhone and iPad, and "bishare" in the
  macOS menu bar and the Linux title bar.
- **The QR scanner speaks your language.** Its title, hints, the manual code
  button and the camera message were English in every language.
- **Readable status bar.** The clock and battery icons were white on the light
  theme; they now follow the theme, and stay light on the camera, photo and
  QR Beam screens.
- Portuguese (Brazil): "Câmera" and "ao vivo" instead of the European forms.

## [2.6.2] — 2026-10-14

### Changed
- **Shared links say what they are.** The Share button after a link upload
  now sends the file's name and size, how long the link lasts and a line on
  what BIShare is, before the link itself; it used to send the bare link.
  Copy still copies only the link. "Share BIShare" in Settings and in the
  invite sheet sends its message in the app's language and points at the
  download page.
- **The browser page for nearby devices names BIShare.** The page a browser
  on the same network opens to get or send files now ends with a line on
  what BIShare is and a link to get it.

### Removed
- **Two leftovers of the old account system.** Links of the form
  `bishare.app/share/…` and `bishare.app/request/…` no longer open the app
  (neither page nor API exists any more; they used to fail with an error),
  and the "file too large" message for a link no longer promises a "Pro"
  plan. It now says what works instead: sending nearby over Wi-Fi, which has
  no size limit.

## [2.6.1] — 2026-10-10

### Added
- **One question about a possible paid storage feature.** When it is turned
  on from the server, Home shows a single card asking whether you would use
  encrypted storage at a stated price, only if it were free, or not at all.
  It is asked once and can be closed. The answer is counted anonymously (a
  tally per answer and per platform, nothing that identifies a device), and
  sending files stays free. The card never appears when usage statistics are
  off in Settings, and never on the first launch.

### Changed
- **The rating request reaches people who use BIShare.** It used to count
  only Wi-Fi transfers, so anyone who mostly sent links, used rooms or
  Nearby was never asked; every kind of transfer counts now (Secure Link,
  live links, rooms, Nearby, browser peers, links opened in the app). The
  first request comes right after the first transfer that works instead of
  the third, and there can be three over time (after 8 transfers and 30 days, and after 20
  transfers and 90 days) instead of two. On iPhone, iPad, Mac and Android it
  is still the system's own dialog, which the system may decide not to show.
- **Windows asks too.** A Microsoft Store install shows a short banner at the
  same moments, with a button to the Store's rating page.
- **"Rate BIShare" in Settings opens the review form.** On iPhone, iPad and
  Mac it now opens the App Store's write-a-review sheet, and on Windows the
  Microsoft Store rating page, instead of the store listing or the website.

## [2.6.0] — 2026-10-07

### Fixed
- **Hindi, Traditional Chinese and Brazilian Portuguese now read as those
  languages.** In Hindi, 234 of the app's 514 strings were French and about 50
  were English; all of them are Hindi now. Traditional Chinese showed about
  half its text in Simplified characters with mainland wording (文件, 设置);
  it now uses Traditional characters and Taiwan terms (檔案, 設定).
  Brazilian Portuguese was largely European Portuguese (ficheiro, Partilhar,
  Definições); it now says arquivo, Compartilhar, Ajustes.
- **Settings is translated everywhere.** The Theme row with its Auto, Light
  and Dark options and the "This device · tap to rename" line were English
  in every language.
- **The tab bar no longer overflows in Spanish.** A label that needed two
  lines pushed the bar past its height; labels stay on one line and the Inbox
  tab has a shorter name in Spanish, French and Brazilian Portuguese.

### Changed
- **License: MIT → Apache License 2.0** (2026-10-07). Copies of earlier
  releases obtained under MIT keep those terms. Forks must keep the new
  `NOTICE` file, and the BIShare name, logo and app icon are not licensed for
  use by forks; see `TRADEMARKS.md`.

## [2.5.9] — 2026-10-03

### Fixed
- **Received files keep their original "Date modified".** Until now a file
  arrived stamped with the moment the transfer finished, so a document last
  edited in March showed today's date on the other device — a deal-breaker
  for anyone who sorts or syncs by date. The sender now includes the file's
  modification time with every transfer and the receiver writes it onto the
  saved file: over Wi-Fi (TCP and QUIC), offline Nearby on iPhone, iPad and
  Mac, a browser sending to the app, a web link opened in the app, and a
  cloud link. On Android the file picker hands the app a copy made at that
  instant, so the app now asks the original file for its date before sending.
  Transfers from an older version arrive as before. A browser on the
  receiving end cannot set a download's date — that is the browser, not
  BIShare; files inside a bundle ZIP do keep their dates.
- **Turning receiving off from the Mac menu bar no longer hangs.** Stopping
  the server waited on the QUIC listener to end, which only ends once the
  server is stopped; it is now stopped first.

## [2.5.7] — 2026-09-19

### Fixed
- **App Share now sends apps that can actually be installed.** Almost every app
  from Google Play is installed as a base APK plus config splits, and the base
  alone refuses to install (`INSTALL_FAILED_MISSING_SPLIT`). App Share sent only
  the base — on the test phone that meant 31 of 36 apps arrived unusable. A
  split app is now sent as one `.apks` file holding the base and every split,
  byte for byte. The receiver installs it with a split-APK installer such as
  SAI; the picker says so before you send. Apps installed as a single APK are
  sent as a plain `.apk`, as before. The size shown is now the size sent.

### Added
- **An anonymous "opened today" count.** Once per UTC day the app tells the
  server that an install was opened, and once per thirty days that it is still
  in use, so bishare.app/stats can show active installs. The request carries
  the platform and two true/false flags — no device ID, no fingerprint, nothing
  that lets two pings be joined. It follows the existing *Anonymous usage
  stats* switch in Settings, whose description now says so in all 13 languages.
- **A rating request, at most twice, and only after it has worked.** After the
  third successful transfer the app asks the App Store or Google Play to show
  its own rating dialog; much later (fifteen transfers and 120 days) it may ask
  once more, then never again. A batch of files counts as one transfer, and the
  request waits until the batch has finished. iPhone, iPad, Mac and Android
  only — Windows and Linux have no such dialog and are not touched. Builds that
  did not come from a store (the APK, the DMG) do nothing.

## [2.5.6] — 2026-09-18

### Security
- **Clipboard sync is now encrypted on your network.** Every clipboard datagram
  is sealed to one device with AES-256-GCM, under a key derived from the two
  devices' X25519 keys. Until now it crossed the network as plain text, so
  anything listening on the same Wi-Fi could read what you copied — and, for
  images, could redeem the one-shot pull token before the intended device did.
- **Synced text is only accepted from a device you can see.** The announced
  fingerprint has to belong to a peer discovery currently lists, and the
  datagram has to come from that peer's address. Before this, anything able to
  reach the clipboard port could set your clipboard under any name it chose —
  and a swapped account number or wallet address gets pasted, not read.
- **A clip marked secret is never synced.** Password managers flag what they
  put on the clipboard (`org.nspasteboard.ConcealedType` on macOS,
  `EXTRA_IS_SENSITIVE` on Android) and those clips now stay on the device. iOS
  offers no equivalent flag, so nothing changes there.

### Changed
- Devices advertise their public key over discovery, so sealing a clipboard
  copy costs no extra round trip.

### Breaking
- **Clipboard sync no longer works with 2.5.5 and earlier.** There is
  deliberately no plaintext fallback: one would let anything on the network ask
  for a downgrade by claiming to be an old build. Update both devices. Nothing
  errors in the meantime — older and newer builds simply ignore each other's
  clipboard messages. File transfer, Nearby, Rooms and QR Beam are unaffected.

---

## [2.4.5] — 2026-08-09

### Added
- **Open source** 🎉 — the BIShare client is now public under the MIT license.
- **QR Beam** — offline file transfer over an animated stream of QR codes, for
  when there's no Wi-Fi, hotspot, or Bluetooth at all (screen → camera). The wire
  format is byte-identical to the web implementation, so any device can beam to
  any other.
- Contributor tooling — a translation completeness checker
  (`dart run tool/check_translations.dart`), guides (`ARCHITECTURE.md`,
  `docs/TRANSLATIONS.md`), issue/PR templates, and CI.

### Notes
- The Rust protocol crate is vendored into `rust/bishare-protocol`, so the app
  builds from a single checkout with no external repo.

---

Earlier history predates the open-source release. From here on, changes will be
noted per release.
