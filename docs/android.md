# Android

Two things are needed to capture an Android device or emulator:

1. **Reach the proxy.** Either the device's HTTP proxy setting, or the tunnel app, which
   carries every app's TCP traffic regardless of whether the app honours that setting.
2. **Trust the certificate.** Without it, HTTPS is carried but cannot be decrypted — every
   TLS handshake fails instead.

ProxyMaxx automates both from **ProxyMaxx → Install on Android…**.

## The emulator guide

**ProxyMaxx → Open Android Emulator Guide** (or the Android button in the window's toolbar)
opens a window that picks a connected device, shows the proxy address it will use, and runs the
installer.

**Step 2, "How to get root access"**, offers three routes in a segmented control:

| Mode | What it does |
|---|---|
| **Automatic** | `adb root` on a Google APIs image; on a Google Play AVD it offers the bundled Magisk route instead. |
| **adb root** | Only the `adb root` path. Nothing is patched; an unrootable AVD is reported rather than modified. |
| **Manual** | Touches nothing. Shows the exact command to run yourself. |

**Revert all changes** is a separate button beside **Install certificate & proxy**, not a mode:
it clears the proxy, removes the tunnel app, and returns a Magisk AVD to a stock boot.

The proxy address is `10.0.2.2:<HTTP port>` for an emulator — that is how an AVD reaches its
host — and this Mac's LAN address for a real device. The SOCKS5 port is passed to the tunnel
app as well, since that is how the tunnel actually carries traffic.

### Google Play AVDs

Play Store images ship a production-signed `adbd`, so `adb root` does not exist there. The
bundled **Magisk** route patched a temporary copy of the AVD's ramdisk instead. It is opt-in,
it is announced before it runs, and it is undone by Revert.

The guide runs the installer as the logged-in user, not as an administrator: root is obtained
on the device, so this Mac is never asked for a password. The Magisk toggle is the consent, and
the installer's own consent question is answered from it, which is why its adb calls read from
`/dev/null` and only the two that pipe a heredoc to the device keep the caller's input.

- Only that one AVD is stopped and cold-started, with `-ramdisk <patched>`.
- Only Android's **ADB Shell UID (2000)** is granted root, by a one-shot boot service. No
  Magisk screen or Superuser prompt appears, and other apps are not authorized.
- The previous Shell policy is kept in a root-only Magisk record until Revert verifies that it
  has been put back.
- The installed SDK image and the AVD configuration are never modified, and Quick Boot is
  disabled for the rooted session.
- Root may affect Play Integrity, CTS and Google apps. Do not sign in with personal accounts in
  a rooted emulator.

An emulator built from a **Google APIs** image needs none of this. If you can choose, choose
that one.

### After an emulator reboot

The system store the installer writes to is a tmpfs over `/system/etc/security/cacerts`,
bind-mounted into each app's mount namespace, so a reboot clears the certificate while the
device — and the tunnel, which reconnects on its own — keep working. Interception then fails
every TLS handshake with `Trust anchor for certification path not found`, which apps report as
no internet at all rather than as a certificate problem.

Two guards cover that:

- The guide reads the selected device's system store on every refresh and, when the CA is gone,
  repairs it on the spot: `adb root` (which changes nothing) followed by the certificate step
  alone, so the proxy, the tunnel and the app being debugged are left as they are. When
  `adb root` is unavailable — a Play AVD — the Magisk route would have to cold-boot the
  emulator, so the guide shows a **Reinstall certificate & proxy** banner instead of doing that
  on its own.
- The tunnel app checks the system store before connecting. If the CA is missing it refuses to
  connect and says why, so a reboot cannot leave the device offline. Repair it from the guide,
  then connect again.

The user-store copy survives a reboot, but an app that ships its own network-security-config
only accepts the system store, so it is not a substitute.

## Physical devices

**ProxyMaxx → Open Android Device Guide** covers the manual steps: set the Wi-Fi proxy to this
Mac's LAN address and port, then install the exported CA. The installer puts the certificate in
the **system** trust store, so an app that ships its own network-security configuration trusts
it. An app that pins a specific certificate still refuses the intercepted leaf, and that kind of
pinning cannot be worked around by installing a CA.

The certificate install is a real change to a real device, and the user-store copy persists
across reboots until Revert removes it, so real devices are only processed when **Also set up
attached physical devices** is ticked.

## The tunnel app

`Android/ProxyMaxxVpn` is a userspace TCP/IP-over-tun app that hands each intercepted TCP
connection to ProxyMaxx's SOCKS5 listener and leaves UDP alone except for port 443, which it
withholds so QUIC falls back to TCP and stays visible. It defaults to host `10.0.2.2`, SOCKS5
`8989`, HTTP `9090`.

Build it into the app bundle with:

```sh
Scripts/build-android-vpn.sh
```

That writes `Resources/android/proxymaxx-vpn.apk`, which the installer picks up and the
guide installs and launches with the proxy details attached. Without it, the certificate and
proxy steps still work and you install the tunnel yourself.

## Running it from the command line

For scripted or headless use, drive the installer through `proxymaxx-cli`. It runs the same
bundled script with the same arguments as the guide, so a device prepared here looks identical
to one prepared in the window:

```sh
# One command, from a clean state: starts the engine if none runs, then sets up the device.
proxymaxx-cli android install --serial emulator-5554

# A Google Play AVD needs Magisk consent on the command line; the GUI toggle is not read.
proxymaxx-cli android install --serial emulator-5554 --magisk

# Reboot clears the system CA; reinstall just the certificate.
proxymaxx-cli android install --serial emulator-5554 --magisk --certificate-only

# Check state without changing anything.
proxymaxx-cli android status --serial emulator-5554

# Undo: clear the proxy, remove the certificate and tunnel, restore a Magisk AVD.
proxymaxx-cli android revert --serial emulator-5554
```

Run it from the app bundle (`/Applications/ProxyMaxx.app/Contents/Resources/proxymaxx-cli`) or
bare `proxymaxx-cli` once it is on `PATH` (`proxymaxx-cli export`). `--mode manual` prints the
exact installer command and touches nothing, and `android devices` lists what `install` can
target. `prepare` is an alias for `install`. The installer log streams to stderr with a
`[proxymaxx-cli]` prefix, each step transition is printed to stdout as one NDJSON object
(`{"step":"Installing the certificate","state":"running"}`), and the full log is written to
`~/Library/Application Support/ProxyMaxx/android/run.log`.

## Using UI automation tools with the tunnel up

UI automation drives the app over `adb forward` to a server running on the device — Maestro
runs `maestro-app/driver`, installed on first use and reached on `localhost` from the helper.
The tunnel does not interfere: connections to loopback are exempt, so they complete as the
driver made them. If Maestro fails anyway with `DeviceServerDiedException` on the first
`deviceInfo` call ([issue #22](https://github.com/AgiMaulana/ProxyMaxx/issues/22)), check, in
order:

1. **The tunnel app is current.** Fixes for the loopback exemption ship in the tunnel APK, so
   rebuild and reinstall it with the installer rather than keeping an older copy on the device.
2. **The driver installed at all.** `adb -s <serial> shell pm list packages | grep maestro`
   should list `dev.mobile.maestro`; if it does not, the helper died before installing it, which
   is the failure itself and not an effect of the proxy.
3. **The channel is alive.** `adb -s <serial> forward --list` shows the forwarded port; a
   missing forward means the helper never started its server.

Maestro's own traffic to the app under test still goes through the tunnel like any other app's.

## Where things live

| Path | What |
|---|---|
| `Resources/android/*.sh` | The installers; see `Resources/android/README.md` |
| `Resources/android/Magisk/v30.7/` | Unmodified Magisk plus our glue, and `SOURCE.md` |
| `~/Library/Application Support/ProxyMaxx/android/` | Logs and the Magisk ramdisk cache |
| `Android/ProxyMaxxVpn/` | The tunnel app |
| `Scripts/build-android-vpn.sh` | Builds the tunnel into `Resources/android/` |

## Limits

- The Magisk route is only for Android Studio AVDs. It has been exercised on the Google APIs
  path and on a Google Play AVD (API 36, arm64-v8a), where the consent hand-off above is what
  makes it run.
- Selecting a device is per-device: proxy, certificate and tunnel are applied per serial.
- Reverting clears the proxy, deletes the certificate from the trust stores and removes the
  tunnel app. The user-store copy is a real file under `/data`, so it survives a reboot; Revert
  deletes it rather than waiting for one. The system-store copy is a tmpfs and a reboot clears
  it on its own. On the Magisk route Revert also performs that stock restart for you.
