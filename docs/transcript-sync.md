# Transcript sync between iPhone and Mac

The apps share saved transcript text through the private CloudKit database in
`iCloud.com.javierhbr.wisprm`. Settings, microphone recordings, model files, server
credentials, the current unsaved editor contents, and the keyboard's temporary
transcript are not synchronized.

## Use

1. Install provisioned builds on both devices and sign in to the same iCloud account.
2. Enable **Settings → Sync transcripts with iCloud** in each app. This also enables
   saved history and imports existing saved transcripts, keeping their IDs.
3. Open History on the other device. Sync runs when the app becomes active, when
   History opens, and after saved transcripts change. **Sync now** retries or fetches
   immediately. iPhone History also supports pull to refresh.

The small iCloud label shows **Syncing…**, **Synced**, or **Waiting to sync**. Settings
shows explanations for offline mode, a missing iCloud account, storage limits, or
signing problems. There is no continuous background sync or polling.

The latest 30 transcripts are kept across the synced devices, subject to the
existing history size limit. Saving works offline; pending uploads and deletions
survive a restart. **Clear history** while sync is enabled deletes saved history
across devices, including older records received after an offline device reconnects.
Clock differences between devices can affect the date-based retention and clear
cutoff; keep automatic date/time enabled.

Turning sync off keeps existing local and iCloud history. Turning local-history
saving off also stops sync and removes this device's local history and sync cache;
it does not delete iCloud history. To erase iCloud history, clear history with sync
enabled and wait for **Synced** before disabling it. Account changes pause sync and
keep the previous account binding and pending changes. Sign back into that account
to resume. To use another account, first turn local history off to remove its local
copies, then enable sync again. Old-account transcripts are never automatically
imported into the new account.

## Apple configuration

Both app identifiers must belong to the same Apple Developer team and have access
to the same CloudKit container. The bundle identifiers can differ. Register the
shared container and enable it for the iPhone application and the Mac application
(`com.wisprm.desktop` by default). The keyboard extension does not use CloudKit.

For iPhone, the main app entitlements request the container and CloudKit service.
Open `mobile/wisprM.xcodeproj`, keep the existing team and App Group settings, and
refresh the main app's provisioning profile after enabling iCloud/CloudKit.
Ad-hoc simulator builds deliberately disable the sync control; they do not prove
real iCloud access.

For Mac, ordinary `make build` remains ad-hoc signed and disables iCloud sync.
Supply a macOS provisioning profile for the app with the container authorized,
along with a matching signing identity:

```sh
cd desktop
WISPRM_SIGNING_IDENTITY='Apple Development: YOUR SIGNING IDENTITY' \
WISPRM_PROVISIONING_PROFILE='/absolute/path/wisprM.provisionprofile' \
PYTHON=/opt/homebrew/bin/python3.13 bash scripts/build.sh
```

The build checks the profile's platform, app identifier, expiry, CloudKit service,
container, and environment; embeds it; and signs the app and native worker with
the supplied identity. It enables the UI only for that provisioned build. The
default build does not request restricted iCloud entitlements.

Use the same CloudKit **Development** or **Production** environment for both
builds. Development iPhone builds cannot see a Production Mac database. Before
shipping Production builds, initialize and deploy the CloudKit schema, including
`Transcript.payload` (encrypted Bytes) and `HistoryReset.clearedThrough` (encrypted
Date). Transcript IDs are record names in the private `Transcripts` zone.

## Implementation and verification

`WisprCore.TranscriptSync` wraps `CKSyncEngine`; its durable journal is
`transcript-sync.json` beside each app's `history.json`. The journal stores the
account identity, engine state, record system fields, pending changes, and delete
tombstones. Files are excluded from OS backups, owner-readable only, and use iOS
file protection on iPhone. Text is written through CloudKit encrypted fields; no
transcript content is logged. Local history is the offline UI copy.

The shared tests cover migration without duplicate IDs, durable offline deletes,
remote-delete precedence, clear cutoffs, retention, consent defaults, unavailable
builds, corrupt-cache preservation, account isolation, and failed writes/deletions.
Signing tests use synthetic profiles and never access real credentials.

Verified locally: 117 desktop Swift checks (one optional Apple Intelligence test
skipped), 50 mobile-core Swift tests, 27 desktop Python tests, and 15 mobile Python
tests, with zero failures. The iPhone simulator application compiles. The default
Mac release bundle builds and passes worker startup and sealed-signature checks.
No local provisioning profile currently authorizes the shared iCloud container.

An end-to-end check requires two provisioned builds and a real iCloud account:
create one transcript on each device; sync both ways; disconnect one device; add
and clear history; reconnect and verify no cleared records return; then switch
iCloud accounts and verify sync pauses. These checks have not yet been performed.

Reference: [Apple's CKSyncEngine sample](https://github.com/apple/sample-cloudkit-sync-engine).
