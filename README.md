# phonetpm

Your phone as a YubiKey. P-256 keys live in the phone's secure hardware
(StrongBox/TEE on Android, the Secure Enclave on iPhone), bound to your
fingerprint or face. A small host daemon reaches the phone over
[iroh](https://iroh.computer) (p2p QUIC, works off-LAN via relays) and exposes
the keys as:

- an **ssh-agent** (`ecdsa-sha2-nistp256`), and
- an **age plugin** (`age-plugin-phone`, `piv-p256` stanzas — the same format
  as `age-plugin-yubikey` / `age-plugin-se` — and post-quantum
  `mlkem768p256tag` stanzas of age's native `age1tagpq` recipients).

Every signature and every decryption asks for confirmation on the phone.

```
ssh / git ──ssh-agent──┐                                  ┌▶ Android app ──▶ Keystore (StrongBox), BiometricPrompt
                       ├─ phonetpm daemon ──iroh/QUIC─────┤
age ──age-plugin-phone─┘   (control.sock)                 └▶ iPhone app  ──▶ Secure Enclave, Face ID / Touch ID
```

Both apps ([Android](#android), [iPhone](#iphone), untested) share the Rust
core in `crates/mobile`, so the host does not care which phone it talks to.

## Layout

| path | what |
|---|---|
| `crates/proto` | wire protocol (postcard frames over one QUIC bi-stream per request) |
| `crates/host` | `phonetpm` (daemon, pair, keys, identity) and `age-plugin-phone` |
| `crates/mobile` | Rust core of the apps: iroh endpoint + UniFFI surface (`libphonetpm_mobile.so` on Android, `.a` on iOS) |
| `crates/uniffi-bindgen` | the UniFFI binding generator used by the build scripts |
| `android/` | Kotlin/Compose app: Keystore, BiometricPrompt, foreground service, UnifiedPush wake-up, pairing UI |
| `scripts/build-android-lib.sh` | cargo-ndk build + Kotlin binding generation |
| `ios/` | SwiftUI app: Secure Enclave, Face ID, ntfy wake-up, pairing UI; XcodeGen spec |
| `scripts/build-ios-lib.sh` | iOS static library, XCFramework + Swift binding generation |

## Host

### Build

The host binaries are a flake package for x86_64/aarch64 Linux and aarch64 Darwin:

```sh
nix build github:lassulus/phonetpm         # result/bin/{phonetpm,age-plugin-phone}
nix run github:lassulus/phonetpm -- pair <endpoint id>
```

Or from a checkout, inside `nix develop`:

```sh
cargo build -p phonetpm --release           # target/release/{phonetpm,age-plugin-phone}
```

### Use

1. Install the app on your phone ([Android](#android), [iPhone](#iphone)),
   start it (on Android, start the service) and create keys (SSH and/or age).
2. In the app's Hosts tab, tap "Pair new host". This opens pairing for two
   minutes; outside that window pairing requests are refused without any UI.
3. On the host: `phonetpm pair <endpoint id shown in the app>`. The phone shows
   the host's id: approve only if it matches the `this host:` line, then confirm
   with your fingerprint, face or screen lock. The phone shows the host as
   `user@hostname`; pick another name with `phonetpm pair --name <name> <id>`,
   or rename it later in the Hosts tab. Renaming only changes what the phone
   displays in prompts and new history entries.
4. `phonetpm daemon &` then export the `SSH_AUTH_SOCK` printed by `phonetpm pair`.
   Sockets live in a private per-user directory: `$XDG_RUNTIME_DIR/phonetpm` on
   Linux (or `/tmp/phonetpm-$UID` without it), the per-user temp dir on macOS.
   The daemon and clients refuse the directory unless it is a real directory
   owned by you with mode 0700.
5. `phonetpm keys` prints the SSH public key line and the age recipients.
   `phonetpm identity <label>` prints an age identity file.

```sh
ssh-add -L                                   # lists the phone key
ssh host                                     # confirm on the phone
age -r age1phone1... -o secret.age file      # encrypt (no phone needed)
age -d -i phone.txt secret.age               # confirm on the phone
```

A key of type "age post-quantum" (Android only) is a hybrid of ML-KEM-768 and
a StrongBox P-256 key; decrypting needs both. Its `age1tagpq1...` recipient is
native to age >= 1.3, so encrypting needs no plugin, and it mixes with other
post-quantum recipients (`age1pq1...`) but, like those, not with classic ones.
Use it for new files that must stay confidential against future quantum
computers; existing `age1phone1...` files keep working with their key.

`age-plugin-phone` must be on `PATH`; it talks to the daemon via
`control.sock` next to the agent socket (override with `PHONETPM_SOCK`). The
control socket only forwards key listing and age decryption; signing goes
through the ssh-agent socket.

Every prompt names the key, the host (its name and the first 8 characters of
its id) and, where available, a description from the host. For SSH signatures
the daemon derives it from what is signed ("SSH login as alice", "git
commit/tag signing"). For `age`, set `PHONETPM_DESCRIPTION`:

```sh
PHONETPM_DESCRIPTION="deploy secrets for coaxmetal" age -d -i phone.txt secret.age
```

Descriptions and names are stripped of control and bidi characters and capped
(names 64, descriptions 200 characters) on both the host and the phone. The
app's History tab keeps the last 100 requests with host, key, description and
outcome. If you deny an unlock, the plugin makes no further requests for that
`age` run.

Sign and unlock requests carry the description, so the host and the app need
to be updated together.

### Waking the phone

A phone app does not have to listen all the time. When it registers a push
endpoint, it hands the URL to the host during pairing (and on every later
connection), and the host stores it as `push_endpoint` in
`~/.config/phonetpm/config.toml` (on macOS
`~/Library/Application Support/phonetpm/config.toml`). How the phone gets
that URL is platform-specific: see [Android](#let-the-phone-sleep-unifiedpush)
and [iPhone](#wake-up-via-ntfy).

When a request comes in and there is no live connection, the daemon POSTs
`wake` to that URL and keeps trying to connect. The push
says at most whether there is something to approve, and the push server only
learns that this host wants to talk to the phone. A phone whose push endpoint is a plain ntfy topic marks it with
`#tap` (never sent to the server). The daemon then sends a notification that
opens the app when tapped.

A request ends after 110 s in all, as sshd gives a login 120 s by default. If
the connection dies before the answer, for example because the app was closed,
the daemon sends the same request again until then, without another push. The
phone treats it as the one it already shows. If an approval was lost that way,
it has to be given again. Interrupting `ssh` or `age` takes the request back.

The daemon keeps the phone's SSH public keys in `keys.toml` next to
`config.toml`, so `ssh` learns of them without the phone, and only a login that
uses one of them wakes it. The list is updated whenever the phone is connected.
After creating a key, `phonetpm keys` fetches it at once.

Pairing changed the wire format (`Paired` now carries the push endpoint), so
the host and the app need to be updated together. The host only stores and
POSTs to `https` push URLs and does not follow redirects.

### systemd socket activation

Instead of starting the daemon by hand, let systemd own the sockets and start
`phonetpm daemon` on the first connection. A socket-activated daemon exits
after 10 minutes without a request; the next connection starts it again.

`~/.config/systemd/user/phonetpm.socket`:

```ini
[Unit]
Description=phonetpm ssh-agent and control sockets

[Socket]
ListenStream=%t/phonetpm/agent.sock
ListenStream=%t/phonetpm/control.sock
SocketMode=0600
DirectoryMode=0700

[Install]
WantedBy=sockets.target
```

`~/.config/systemd/user/phonetpm.service`:

```ini
[Unit]
Description=phonetpm daemon
Requires=phonetpm.socket

[Service]
ExecStart=/path/to/phonetpm daemon
```

```sh
systemctl --user daemon-reload
systemctl --user enable --now phonetpm.socket
```

The daemon tells the sockets apart by their file names (`agent.sock`,
`control.sock`). For other paths, name them with `FileDescriptorName=agent`
and `FileDescriptorName=control`. That setting applies to every socket in a
unit, so it needs two socket units (e.g. `phonetpm-agent.socket` and
`phonetpm-control.socket`, both with `Service=phonetpm.service`, listed in the
service's `Sockets=`).

## Android

Keys live in the Keystore (StrongBox where available, otherwise the TEE).
Every signature and every age decryption asks for your fingerprint or screen
lock through BiometricPrompt. Without a push distributor the app keeps a
foreground service running so hosts can connect at any time.

### Build

Development runs inside `nix develop` on x86_64-linux (Rust with Android
targets, cargo-ndk, JDK 17, Gradle, Android SDK/NDK). The native library and
the Kotlin bindings are generated, not checked in, so run
`scripts/build-android-lib.sh` before any Gradle build.

```sh
nix develop
scripts/build-android-lib.sh                # native lib + bindings into android/
gradle -p android assembleDebug             # android/app/build/outputs/apk/debug/app-debug.apk
```

Gradle verifies every dependency against `android/gradle/verification-metadata.xml`.
After changing dependencies, refresh it with
`gradle -p android --write-verification-metadata sha256 assembleDebug assembleRelease`
and review the diff.

### Releases

Release APKs are built unsigned by CI, then signed in a separate job that runs
no repository code. Every release file has a build provenance attestation:

```sh
gh attestation verify phonetpm-v0.4.0.apk -R lassulus/phonetpm
```

Signing runs in the `release` environment, which only accepts `v*` tags, and a
tag ruleset lets only repository admins create, move or delete `v*` tags. The
`ANDROID_*` signing secrets are repository secrets, so anyone with write
access could reference them from a workflow on another branch; keep write
access limited to people you would trust with the signing key.

### Let the phone sleep (UnifiedPush)

With a [UnifiedPush](https://unifiedpush.org) distributor installed, the app
only runs while hosts need it:

1. Install [ntfy](https://f-droid.org/packages/io.heckel.ntfy/) from F-Droid
   (any UnifiedPush distributor works; ntfy.sh or your own ntfy server).
2. Open phonetpm; it registers with the distributor (pick ntfy if asked).
   The Home tab then says "Asleep, woken by hosts via UnifiedPush".
3. Pair (or, for an existing pairing, let the daemon connect once while the
   app is open), so the host learns the push endpoint.

The distributor wakes the app on the host's push, and the app starts the iroh
endpoint for the request and stops again after a minute without requests. If
the distributor is uninstalled, the app falls back to listening permanently.

## iPhone

> **Untested.** The iPhone app was written on Linux and has not been run yet.

Keys are in the Secure Enclave. Every signature and every age decryption
takes an Approve tap, then Face ID or Touch ID. Differences from Android:

- There is no passcode fallback, and enrolling another face or finger makes
  existing keys unusable.
- There are no post-quantum age keys. Requests for one are refused.
- Tap and hold a key to rename it or to copy its public key. Hosts see a new name
  the next time they connect.
- The Requests tab lists the requests that are waiting, then the history. Going
  back from a request leaves it waiting.
- iOS suspends apps in the background, so there is no always-on mode: the
  node runs while the app is open and for about 25 s after. Hosts wake it
  through [ntfy](#wake-up-via-ntfy).

### Build

On a Mac with Xcode:

```sh
nix develop                        # Rust with the iOS targets, xcodegen
scripts/build-ios-lib.sh           # ios/PhonetpmCore.xcframework + ios/Generated/
cd ios && xcodegen                 # ios/phonetpm.xcodeproj
open phonetpm.xcodeproj
```

Without nix, install the targets with `rustup target add aarch64-apple-ios
aarch64-apple-ios-sim x86_64-apple-ios` and xcodegen with Homebrew.

App ids are unique across all Apple teams, so first set
`PRODUCT_BUNDLE_IDENTIFIER` in `ios/project.yml` to your own and rerun
`xcodegen`. Then pick your team under Signing & Capabilities (a free Apple ID
works) and run it on a device; the simulator has no Secure Enclave. Free
builds expire after 7 days: reinstall from Xcode (over Wi-Fi works) when that
happens; reinstalling keeps keys and paired hosts. A paid developer account
makes builds last a year.

CI (`.github/workflows/ios.yml`) builds the app unsigned when it or the Rust
core changes. It runs `scripts/build-ios-lib.sh --nix`, which takes the
libraries and bindings from the flake's crane packages (release, arm64
simulator only) instead of cargo; these use Xcode from outside the store, so
they need `sandbox = relaxed` (or off) in `nix.conf`.

### TestFlight

`.github/workflows/testflight.yml` builds, signs and uploads the app for your
own App Store Connect team. It only runs when started by hand on the branch
`ios`, which has to be the repository's default branch: GitHub does not offer
the workflow otherwise. It needs:

- an app record in App Store Connect for your app id, and an internal testing
  group;
- the repository variable `IOS_BUNDLE_ID`: that app id;
- an environment `testflight` with
  - the variables `APPLE_TEAM_ID`, `ASC_KEY_ID` and `ASC_ISSUER_ID`;
  - the secret `ASC_KEY`: the contents of the `.p8` file of a team API key
    with the Developer role;
  - the secrets `DIST_KEY`, `DIST_CERT` and `APP_STORE_PROFILE`, made as below.

Create the environment first: GitHub makes a missing one without any protection
when a workflow asks for it. Whoever has these secrets can put another app in
place of this one, so let the environment require your approval and allow only
`ios`, turn off its administrator bypass, and keep the secrets nowhere else.

Make the signing key in bash or zsh, with the GitHub CLI signed in and `REPO`
set to your `OWNER/REPO`. The key goes straight to GitHub and is never in a
file:

```sh
key=$(openssl genrsa 2048)
printf '%s\n' "$key" | gh secret set DIST_KEY --env testflight --repo "$REPO" &&
  printf '%s\n' "$key" |
  openssl req -new -key /dev/stdin -subj "/CN=phonetpm" -out dist.certSigningRequest
unset key
```

On developer.apple.com, create an *Apple Distribution* certificate with
`dist.certSigningRequest`, then an *App Store Connect* profile for your app id
and that certificate. Save them as `distribution.cer` and
`phonetpm.mobileprovision`:

```sh
openssl base64 -in distribution.cer | gh secret set DIST_CERT --env testflight --repo "$REPO"
openssl base64 -in phonetpm.mobileprovision |
  gh secret set APP_STORE_PROFILE --env testflight --repo "$REPO"
```

GitHub does not show secrets again, so there is no other copy of the key. The
certificate and the profile last a year. To renew them, start over with a new
key.

The logs of a public repository are public. The workflow keeps the legal name in
the certificate and the profile out of them, but they show the app, team, key
and issuer ids.

A build stops opening 90 days after its upload. Installing a newer one over it
keeps keys and paired hosts, but deleting the app loses them.

### Wake-up via ntfy

iOS has no UnifiedPush. Instead, the ntfy iOS app receives the host's push,
and tapping its notification opens `phonetpm://wake`, which starts the node.

1. Install the ntfy app (1.6.0 or later: earlier versions do not open a
   notification's click URL) and, in phonetpm's Home tab, check the server
   (default `https://ntfy.sh`) and copy the random topic.
2. In the ntfy app, subscribe to that topic on that server.
3. Pair as usual; the host stores `<server>/<topic>#tap` as its `push_endpoint`.

With a self-hosted ntfy server, set `upstream-base-url: "https://ntfy.sh"` in
its `server.yml`: iOS only delivers pushes through Apple, which ntfy.sh relays
for self-hosted servers. ntfy.sh then sees only a message id and a hash of
the topic URL, and the ntfy app fetches the message from your server, which
the phone must be able to reach. The server's `base-url` must match the
server set in the ntfy app exactly, or the app shows only "New message".

For a topic that needs a login, the host has to send credentials. ntfy takes
them as an `auth` query parameter: the whole `Authorization` header value,
base64url-encoded without padding. With a write-only access token:

```sh
printf 'Bearer tk_...' | base64 | tr '+/' '-_' | tr -d '='
```

Enter the server in phonetpm as `https://ntfy.example.org?auth=<that value>`.
Every paired host stores it in its `config.toml`, so use a token that can
only publish to this topic, and add your own login in the ntfy app to
subscribe.

Anyone who knows the topic can send notifications to it, but they cannot get
anything approved: the phone only answers paired hosts, over iroh.

## Security model

Both apps:

- P-256 private keys never leave the phone's secure hardware. Prompts require
  an explicit confirmation, so passive face unlock cannot approve.
- Transport identity is the iroh endpoint key (Ed25519, TLS 1.3). The phone
  keeps an allow-list of paired host endpoint ids; unknown peers get `Denied`
  without any UI, except `Pair` inside the pairing window. Approving a pairing
  requires your fingerprint, face or screen lock. Removing a host denies its
  pending requests immediately.
- The phone drops connections from unpaired peers right after the TLS
  handshake (except while the pairing window is open), so they cannot hold
  resources a paired host needs. It also limits load: 32 concurrent
  handshakes, 4 connections per host, 4 streams per connection, 8 concurrent
  requests, 10 s to send a request, and connections close after 15 s idle.
- The phone checks that the host's ephemeral key is a valid P-256 point before
  the agreement.
- Notifications only say that there is a phonetpm request; the details are on
  the approval screen.
- Relays only see ciphertext; connections upgrade to direct paths when possible.
- The host never logs request or response payloads, writes `config.toml` and
  `keys.toml` with mode 0600, and zeroizes ECDH secrets and file keys after use.

Android:

- SSH keys are per-operation biometric-bound
  (`setUserAuthenticationParameters(0, BIOMETRIC_STRONG)` with a
  `BiometricPrompt.CryptoObject`); the app checks that the authenticated
  `Signature` is the one created for the request being approved.
- age keys use a 10 s post-auth window because `BiometricPrompt.CryptoObject`
  only accepts a `KeyAgreement` from Android 16 on (not in androidx.biometric
  or the compile SDK used here). The app still prompts for every request; the
  window is only a Keystore-level property.
- The ML-KEM-768 half of a post-quantum age key is a seed stored encrypted
  with an AES-256-GCM Keystore key (StrongBox when available) that has the
  same biometric window as the P-256 half, so one fingerprint covers both.
  The phone decrypts the seed for one unwrap, does both decapsulations and
  returns only the file key; the app wipes its copies of the seed afterwards.
  Its P-256 half refuses plain `Ecdh` requests.
- App data, including the iroh identity and the paired hosts, is excluded from
  cloud backup and device transfer.

iPhone:

- Every operation authenticates a fresh `LAContext` that is used only for that
  attempt, so one Face ID check never covers a second request. If it fails or is
  cancelled, the request stays on screen and the host is told nothing; only the
  Deny button denies.
- The iroh identity, paired hosts and key metadata are in the Keychain, for
  this device only, and the request history is excluded from backups. The
  Requests tab is hidden in the app switcher. A reinstall after deleting
  the app wipes what the old one left in the Keychain, so it starts fresh and
  has to be paired again.

## Smoke test without a phone

`crates/mobile/examples/fake_phone.rs` runs the real iroh node with software
keys and auto-approves everything, including pairing (no pairing window):

```sh
cargo run -p phonetpm-mobile --example fake_phone   # prints endpoint id
phonetpm pair <id> && phonetpm daemon
```
