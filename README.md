# TurtleDiver

[Download TurtleDiver from GitHub Releases](https://github.com/idrakimuhamad/TurtleDiver/releases) for macOS 14 or later.

TurtleDiver lets you connect to an OpenConnect VPN from the Mac menu bar. Choose which sites use the VPN with `vpn-slice`, or use [Remote Access](#remote-access) to reach those sites from your iPhone over Wi-Fi or cellular.

TurtleDiver uses `stoken` for one-time codes and includes an optional local proxy modeled on [Surge](https://nssurge.com). It's the macOS counterpart to [hellsturtle](https://github.com/idrakimuhamad/hellsturtle).

- [Installing](#installing)
- [Requirements](#requirements)
- [Getting started](#getting-started)
- [Features](#features)
- [Using TurtleDiver](#using-turtlediver)
- [How it is built](#how-it-is-built)
- [Security and privacy](#security-and-privacy)
- [Upgrading from an earlier version](#upgrading-from-an-earlier-version)
- [Troubleshooting](#troubleshooting)
- [Development](#development)

## Installing

Choose the **DMG** for the app, or the **PKG** for a managed installation or if you need the [command line](#the-command-line) and tunnel helper.

GitHub releases built with `./publish.sh --local` sign the app, CLI, tunnel helper, and DMG with an Apple Development certificate. The PKG container itself is unsigned by default. Neither the DMG nor the PKG is notarized, so macOS may block them on first launch.

### Check the download

Download the installer and the `.sha256` file from the same release. In Terminal, open the download folder and run this example with your installer's filename:

```bash
shasum -a 256 TurtleDiver-2.3.2.dmg
```

Compare the result with the line for that filename in the `.sha256` file. If the hashes differ, stop. A match checks the file against the release, not the publisher's identity.

### First launch

1. Open the DMG and drag **TurtleDiver** to **Applications**. If you chose the PKG, run the installer instead.
2. Open **TurtleDiver** from **Applications**. If it opens, click its menu bar icon and choose **Settings ▸ Setup**.
3. If macOS blocks an unnotarized copy, check **System Settings ▸ Privacy & Security**. Only choose **Open Anyway** if you trust the official download, the checksum matches, and macOS offers that option for TurtleDiver.

If the block remains, contact your administrator. Do not disable Gatekeeper or remove quarantine.

## Requirements

- **macOS 14 or later.**
- **Homebrew and three command-line tools**, which the app uses but does not bundle:

```bash
brew install openconnect
brew install stoken
brew install vpn-slice
```

The app looks on `$PATH`, then in `/opt/homebrew/bin`, `/usr/local/bin`, `/opt/local/bin`, `~/.local/bin`, `/usr/bin`, and `/bin`. **Setup** (⌘, then Application ▸ Setup) shows each tool's path and version and can install missing tools with `brew`. A missing tool does not disable the app. When **Connect** cannot start, it names the first missing tool. Homebrew is not installed for you.

![Settings ▸ Setup, with every tool installed](screenshots/setup-pane.png)

## Getting started

### Configure the connection

1. Open **TurtleDiver ▸ Settings** (⌘,) and choose **Connection ▸ VPN**.
2. Enter **VPN Host**: the VPN server's hostname.
3. Enter **VPN ID**: your username.
4. Enter **VPN Password**.
5. Enter **Passcode**: the PIN your token expects.
6. Enter **Administrator password (sudo)** only if Touch ID for `sudo` is not enabled. The app tries `sudo -n` and macOS's own dialog first.
7. List **Slice URLs**, one host or address per line. `vpn-slice` routes these through the tunnel.
8. Press **Save** (⌘S). Credentials go to the Keychain.

### Connect and disconnect

1. Choose **With tunneling** to route only the Slice URLs, or **Without tunneling** to route everything.
2. Press **Connect VPN**.
3. If macOS asks for Touch ID or an administrator password, keep the app in front.
4. Press **Disconnect** to end the session and restore the network.

## Features

| Area | What it does |
| --- | --- |
| VPN | Runs `openconnect`, `stoken`, and `vpn-slice`. **History** records attempts. A failed teardown reports `Failed - Still Connected`. |
| Proxy engine | HTTP on `127.0.0.1:6152` and SOCKS5 on `127.0.0.1:6153`. Rules: `DOMAIN`, `DOMAIN-SUFFIX`, `IP-CIDR`, `PROCESS-NAME`, `RULE-SET`, `FINAL`. Groups: `select`, `url-test`, `fallback`, `load-balance`. |
| Routing | Assign a policy per domain, suffix, or IP-CIDR. **Import PAC** converts a `FindProxyForURL` script. Remote rule sets download over HTTPS. |
| Traffic and logs | Request table, latency badges, request details, and live `openconnect` output. |
| System proxy | Applies HTTP, HTTPS, and SOCKS after a snapshot, and can restore it. |
| [Share with a device](#share-with-a-device) | One phone or tablet can use the Mac's LAN address as a Wi-Fi proxy. Off by default. SOCKS5 is not shared. |
| [Remote Access](#remote-access) | Advertises split-tunnel addresses through a second Tailscale node. Off by default. |
| Updates | Optional launch check, download after a click, and five verification checks. |
| Setup and CLI | Shows tools and installs missing ones. The `.pkg` adds `turtlediver` for shell use. |
| [Agent Integration](#agents-and-app-mediated-commands) | Local CLI and MCP agents request VPN and Remote Access operations through the running app. Off by default. |

## Using TurtleDiver

### The menu bar item

The menu bar item is the main control. A left-click opens a 380 × 480 popover with five panes and a footer. A right-click shows the same actions as a menu. The icon colour shows status: green connected, orange busy, red error, grey idle.

- **Connection**: status, timer, Connect, Disconnect, active profile.
- **Traffic**: totals, engine and system proxy switches, addresses.
- **Routing**: split routes and policy groups.
- **Devices**: Remote Access, **Share with a device**, exit node.
- **Logs**: live `openconnect` output, coloured by line (`[SEND]` purple, `[HANDLER]` blue, warnings amber, errors red).

A pane title links to its Settings pane. The footer has **Settings** (⌘,) and **Quit**. The popover reopens on the last pane.

### Settings

**Settings** (⌘,) is a sidebar-and-detail window that reopens on the last pane. The sidebar is searchable, and **Back** and **Forward** (⌘[ and ⌘]) retrace panes.

| Group | Panes |
| --- | --- |
| TurtleDiver | **Overview**, **Traffic**, **Routes**, **Profiles**, **Devices**, **History**, **Logs** |
| Connection | **VPN** (credentials, software token, split tunneling) |
| Application | **Appearance**, **Setup**, **Updates**, **Advanced** |

- **Overview**: connection, session traffic, engine, active profile, Remote Access, quick controls.
- **Traffic**: request table, counters, policy badges, request-detail switches.
- **Routes**: **Routing**, **Rules**, **Rule Sets**, **Policies**. Old links for those open here. An old **Dashboard** link opens **Traffic**.
- **VPN**: credentials and split tunneling. It is the only pane with **Save / Revert** (⌘S), so a half-typed password is not written on each keystroke.
- **Devices**: Remote Access, **Share with a device**, exit node.
- **Advanced**: engine status, addresses, logs, profiles folder, credential presence (not values), **Reset All Settings**. Profiles stay on disk.

### Routing

**Settings ▸ Routes ▸ Routing** assigns policies such as `DOMAIN-SUFFIX example.com → Proxy A` and `IP-CIDR 1.2.3.0/24 → DIRECT`. Rules match in order. The first match wins, and `FINAL` catches the rest. **Import PAC** previews the proxies, groups, rules, and diagnostics a `.pac` file would create before you apply them.

### Rule Sets

1. Open **Settings ▸ Routes ▸ Rule Sets**.
2. Add a declaration and reference it from a rule:

```ini
[Rule Set]
Ads = https://example.com/ads.conf, interval=86400

[Rule]
RULE-SET,Ads,REJECT
```

3. Press the fetch button.

The list is inserted at the reference position. A `DOMAIN` rule above it still wins. The policy comes from the reference, not the list. Rows show source URL, rule count, age, and skipped lines.

Treat a remote list as untrusted input:

- **HTTPS only.** `http://` and `file://` are refused, with no request.
- **Bounded.** 8 MB, UTF-8, 100,000 rules. `FINAL` and nested `RULE-SET` are skipped.
- **Parsed as text**, not executed.
- **Launch refresh is opt-in.** Only a set with an `interval` refreshes at launch. Other lists download only when you press fetch.
- **A failed refresh keeps the last good copy.** With no copy, the reference stays inert.
- The cache is in `~/Library/Application Support/TurtleDiver/RuleSets/`, mode `0600`, named after the URL hash.

### Request details

Click a row in **Traffic**.

- **General**: host, port, rule, policy, size, duration, relay address, capture note. A shared device appears as **Client**.
- **Request and response**: request line and headers. For `CONNECT`, the CONNECT line and headers. The response head is captured on plain HTTP. A tunnel's response stays encrypted.
- **TLS handshake**: SNI, version, ALPN from the cleartext ClientHello.

The capture does not decrypt TLS or inspect certificates. TLS 1.3 encrypts the certificate message.

Sensitive headers (`Authorization`, `Cookie`, `Set-Cookie`, `Proxy-Authorization`, `X-Api-Key`) become `•••• (N chars)` at capture time. **Show sensitive header values** opts out for new captures. **Record request details** turns capture off. Details cap at 32 headers, 512-byte values, and 200 rows, and stay in memory. A source-scan test checks that the capture path does not reference `vpn.log`.

### Updates

**Settings ▸ Updates** has two parts.

**Release check.** At launch, unless disabled, the app sends one unauthenticated GET to `https://api.github.com/repos/idrakimuhamad/TurtleDiver/releases/latest`. The request carries no account credentials or telemetry payload. GitHub still sees normal request metadata such as IP address and user agent. **Check Now** repeats it. The offer shows version, size, date, and release notes.

**Download.** Only after a click, and only from that repository. Five checks:

1. **Provenance**: HTTPS, expected names.
2. **Size**: not empty, under 256 MB, published byte count.
3. **Digest**: matches the published `.sha256` and GitHub's digest.
4. **Signature**: `codesign --verify --deep --strict` passes for this team.
5. **Identity**: `com.xvii.kurakura.vpn`, tagged version, newer.

If the checks pass, the app replaces itself where writable, or points Finder at the verified image. It does not ask for a password. Installing quits the app and ends the tunnel, so a connected app offers **Disconnect and Update…** first. Then press **Restart Now**. [`docs/UPDATES.md`](docs/UPDATES.md) has the full contract.

### The proxy engine

**Settings ▸ Traffic** controls the engine and system proxy. The engine listens on `127.0.0.1:6152` (HTTP) and `127.0.0.1:6153` (SOCKS5) and follows the active profile's rules. It runs with or without the VPN. With split tunneling, `vpn-slice` targets become `DIRECT` rules. With Share on, a second listener uses the LAN address on the HTTP port.

Reference: [`docs/PROXY_ENGINE.md`](docs/PROXY_ENGINE.md), [`docs/PROFILES.md`](docs/PROFILES.md), [`docs/SYSTEM_PROXY.md`](docs/SYSTEM_PROXY.md), [`docs/ELEVATION.md`](docs/ELEVATION.md), [`docs/CLI.md`](docs/CLI.md), [`docs/SETTINGS_LAYOUT.md`](docs/SETTINGS_LAYOUT.md).

### Share with a device

**Devices ▸ Share with a device** is off by default. It lets one phone or tablet use the tunnel the Mac holds. The listener runs only while the engine and VPN are up. It stops when the tunnel drops, though a reconnect can leave it up briefly.

On the Mac, turn it on and note the LAN address and password. On the phone:

- **iOS**: Settings ▸ Wi-Fi ▸ (i) ▸ **Configure Proxy** ▸ **Manual**, with the Mac's address, port `6152`, authentication on, username `turtle`, and the password.
- **Android**: Settings ▸ Wi-Fi ▸ the network ▸ **Edit** ▸ **Advanced options** ▸ **Proxy** ▸ **Manual**, with the Mac's address and port `6152`. Android has no proxy-auth fields, so open a page once and press **Allow** on the Mac.

The device is not fully routed. Traffic the rules send through the tunnel goes over the VPN, and everything else leaves the Mac's ordinary way. It is not a kill switch, and apps that ignore the proxy go directly.

Basic auth over plain HTTP sends the password in cleartext on the LAN. Share only on a trusted network, and regenerate the password or turn the switch off when done.

If Tailscale is installed (Homebrew `tailscale` or the app), two more options appear.

**Tailscale Setup URL.**

1. Install Tailscale and sign in with the same account.
2. Choose Settings ▸ Wi-Fi ▸ (i) ▸ **Configure Proxy** ▸ **Automatic**.
3. Paste the **Tailscale Setup URL** from the Devices pane.

The Mac asks Tailscale which account the device belongs to and admits only your account's devices. No password is needed.

- The URL is plain HTTP. iOS may reject it or upgrade the fetch to HTTPS, which this listener does not serve.
- Proxy settings apply per Wi-Fi network and do not cover cellular.
- If the phone cannot fetch the URL, traffic may go directly.
- Android has no PAC proxy support in its VPN.

**Exit node.** To route general internet traffic through the Mac, turn on **Use this Mac as an exit node while the VPN is connected**. This works over cellular too. For selected VPN sites, use [Remote Access](#remote-access) instead. TurtleDiver tries to withdraw the exit-node offer on disconnect or quit.

1. Approve the Mac at https://login.tailscale.com/admin/machines. **Devices** reads "Waiting for approval in admin console" until an admin enables *Use as exit node*, then "Advertising".
2. Add **Use Exit Node** and **Stop Using Exit Node** to iOS Shortcuts (Tailscale 1.36 or later, phone unlocked).
3. Select **Use Exit Node** on the phone. The Mac switch alone does not route it.

- **Your rules do not apply.**
- **The Mac must stay awake.**
- **A crash can leave the exit node on.** Stop it on the phone. The app retries the withdrawal next launch.
- **Traffic may bypass the VPN.** Tailscale supports one VPN at a time on an exit node, so traffic may leave through the Mac's ordinary connection.
- **The switch takes over a pre-existing exit node.** A VPN disconnect turns that offer off.
- **Tailscale may refuse the change.** Your account may lack permission, which can happen with a Homebrew `tailscaled`.

### Remote Access

**Remote Access** is off by default. It reaches split-tunnel targets from your phone on Wi-Fi and cellular without sending all traffic through the Mac. It runs a second userspace Tailscale node with its own `tailscaled`, socket, and state file, and advertises the Mac as a subnet router for the VPN routes.

Before you enable Remote Access, review who can use the routes under your tailnet policy, including tagged devices and other users. The proxy's same-owner check does not apply. Advertising an address routes every service on that IP.

TurtleDiver checks only the first and last addresses of an IPv4 subnet. A more specific route inside that range can bypass the VPN. If you need one host, list its address instead of the whole subnet.

1. Install Homebrew's `tailscaled` and `tailscale` from the same bin directory, not the Tailscale app's CLI. Only **1.106.4** and **1.106.3** are accepted. Other builds are refused. The app does not install or upgrade Tailscale. For another build, install a supported pair and use **Devices ▸ Sync Now**.
2. Turn on **split tunneling** and connect with your `vpn-slice` targets. Remote Access reads `/etc/hosts` for the addresses and DNS servers that were routed. A full tunnel has nothing to advertise.
3. Turn on **Remote Access**. Sign in with the account that administers the tailnet, and approve the new node.
4. Approve the routes for `turtlediver-remote` in the admin console (Machines ▸ the node ▸ Edit route settings). The app shows "waiting for approval" until then and reads approval from `AllowedIPs`.
5. In the tailnet's DNS settings, add the VPN's DNS servers as nameservers. Restrict them to the suggested domain with **Split DNS**. Use the exact host when in doubt.
6. On the iPhone, install Tailscale, sign in with the same account on the same tailnet, and turn on **VPN On Demand** or connect manually. Test a selected internal site on Wi-Fi, then on cellular.

Limits:

- **Wildcards cannot be advertised.** A tunnel route is an address, not a pattern.
- **Addresses change.** A new address without a tunnel route is skipped. Reconnect the VPN.
- **Keep the Mac awake and TurtleDiver open.** The router does not start at login.

The router guard stops the router when the app exits, including after a crash. Other devices may show old routes until Tailscale publishes the change. After an upgrade, if the app cannot confirm the old router stopped, it reports an error. Keep Remote Access off and contact support.

Switch Remote Access off to withdraw the routes and stop the router without deleting its identity. **Remove Router…** also signs out the node and deletes its folder. **Reset All Settings** switches the feature off and waits for the stop before deleting settings.

### The command line

The `.pkg` puts `turtlediver` in `/usr/local/bin`, on the `PATH` of `zsh` and `bash`. A DMG install does not. It answers from the app's settings files.

```bash
turtlediver status --json            # is a tunnel up, and whose pid
turtlediver rules explain github.com # which rule matches, which policy it resolves to
turtlediver profile list             # what profiles exist
turtlediver profile validate         # does the active one parse and resolve
turtlediver connect                  # start one; Ctrl-C ends it
turtlediver disconnect               # idempotent: nothing to do is still success
```

Every read command takes `--json`, which prints one JSON document on stdout with progress on stderr. Exit codes are part of the interface: `3` for "not configured" and `6` for "needs approval and there is no terminal". `disconnect` reports `"changed": false` with exit `0` when there was nothing to end.

`connect` stays in the foreground. It holds the tunnel helper's standard input open, and closing that pipe ends the tunnel. It does not store an administrator password. It uses `sudo`'s own prompt. With no terminal it exits `6` unless the agent is exempt from authentication. A scripted caller can hand it a password for one run with `--sudo-password keychain|stdin`, not as a command-line argument. Where `pam_tid` answers first, the password travels through `sudo -A` and `/usr/local/bin/turtlediver-askpass`, the same binary under a second name.

#### Agents and app-mediated commands

`turtlediver` has standalone commands that work with the app closed: read-only commands inspect app files, while `connect` and `disconnect` drive the tunnel helper. App-mediated commands (`vpn connect|disconnect|status`, `remote enable|disable|status`, `diagnostics run`, and `mcp`) ask the running app instead and never fall back to standalone commands; they never run `sudo` or read passwords. One-shot app-mediated commands return outcomes such as `accepted`, `denied`, or `timeout` (`accepted` means invoked, not finished; no retry or polling). `mcp` instead serves seven tools plus `automation_pair` over local stdio with no `--json` and no network port. See [`docs/CLI.md`](docs/CLI.md#set-up-an-agent) for client setup.

**Settings ▸ Application ▸ Automation** starts **Disabled**. **Ask every time** needs one-shot approval (default **Cancel**, 30-second timeout) and has two session-only switches, off by default, for read-only requests and connection controls. **Trusted agent** pairs one live `turtlediver mcp` session for selected VPN operations only (`Read VPN status`, `Connect VPN`, `Disconnect VPN`), excluding one-off CLI, Remote Access, and diagnostics. Open pairing for 2 minutes, match the exact `automation_pair` UUID against the pending fingerprint, then choose scopes and duration: 8 hours, 24 hours, 7 days, 30 days (default), 3 calendar months, or 6 calendar months (maximum). Trust never auto-renews and ends on expiry, revocation, mode change, app or MCP restart, stdin close, socket loss, or monitored VPN settings changes.

**Safety.** Same-user, same-team Apple-anchored signatures and a `0600` socket apply, but any process running as you can launch the signed CLI. Clients sharing one MCP process share its grants, so use a dedicated private session and prefer **Ask every time** if you cannot isolate it. No credentials or logs are shared; diagnostics are sanitized snapshots. System, Keychain, and elevation prompts are never bypassed.

## How it is built

`VPNManager` launches `openconnect` and manages the tunnel lifecycle. `EngineController` manages the proxy engine, the active profile, and the system-proxy intent. `Profile` and `ProfileManager` read `.conf` profiles under `~/Library/Application Support/TurtleDiver/Profiles`. `Engine` holds the listeners, relay, rule matching, and capture. `RuleSetStore` caches remote lists. `System` holds `SystemProxyManager`, the elevation policy, tool resolution, the `vpn-slice` overlay, and Remote Access. `SettingsManager` persists settings in UserDefaults and the Keychain. The CLI shares the engine through `CLI/Kit`.

## Security and privacy

- **Credentials are stored in the Keychain**, not in `UserDefaults`: the VPN password, passcode, and administrator password. A launch-time migration moves old plist values into the Keychain and removes the old keys.
- **Credentials are not passed as `openconnect` arguments.** The launcher reads them from standard input into shell variables, which reduces exposure through `ps`. The app cannot guarantee what macOS writes into a crash report, diagnostic log, or swap file.
- **Stored request headers are redacted.** `vpn.log` records credentials as their length. Request details are redacted at capture time and kept in memory.
- **Logs are owner-only.** Connection and launch logs are `~/Library/Logs/TurtleDiver/{vpn,launch}.log` at `0600`. The pid record is under `~/Library/Application Support/TurtleDiver/run/` at `0700`, not `/tmp`.
- **Release check.** If enabled, the app makes one unauthenticated request to GitHub at launch. The request carries no account credentials or telemetry payload, but GitHub sees normal request metadata.
- **Other network activity.** Update assets download after a click. Rule lists download when you press fetch, or at launch for sets with an `interval` you added. The Tailscale options run `tailscale` or `tailscaled` commands, which contact Tailscale's coordination service and your tailnet. The app does not install Tailscale. There is no account or analytics SDK.

### Asking for administrator rights

Connecting and changing the system proxy use `sudo`. The app does not change how `sudo` authenticates. If `/etc/pam.d/sudo_local` enables `pam_tid`, macOS shows its Touch ID dialog and the app waits up to 90 seconds. Otherwise it uses `sudo -n` where the timestamp is valid and falls back to the stored password.

Privileged work runs in its own process group, recorded in `…/TurtleDiver/run/elevation.pgid`. Teardown signals the group, and a launch sweep clears the previous run's group and no other. The app cannot end a root-owned process it did not start, but it can avoid creating one. An orphan from an older build has no record for the sweep, so removing it needs a root user or a reboot. [`docs/ELEVATION.md`](docs/ELEVATION.md) has more.

### Finding the tunnel again

At teardown the app looks in three places, in order: `run/openconnect.pid`, the process group recorded at elevation, and a machine-wide scan by process name. It does not scan by command line. The record is written when it adopts a surviving tunnel and when a tunnel it started is established. "No record" means "a tunnel this run cannot name", not "no tunnel". A disconnect that cannot end the tunnel reports `Failed - Still Connected` and keeps the record.

## Upgrading from an earlier version

**What's new in 2.3.2 (build 22).** The menu bar icon stays legible on light and dark menu bars in every connection state, and clicking outside the popover closes it.

**From 2.3.1 (build 21).** The menu bar icon no longer appears dimmed when the VPN is disconnected.

**From 2.3.0 (build 20).** Automation starts **Disabled**.

- **Agent Integration.** **Settings ▸ Application ▸ Automation** adds **Disabled**, **Ask every time**, and **Trusted agent** access; see [Agents and app-mediated commands](#agents-and-app-mediated-commands).
- **App-mediated CLI and MCP.** `vpn`, `remote`, `diagnostics run`, and the stdio `mcp` server ask the running app and never fall back to standalone commands; see [`docs/CLI.md`](docs/CLI.md).
- **Session-only pairing.** Trusted agent grants selected VPN operations to one MCP session for 8 hours to 6 calendar months, ends on expiry or restart, and shares its grants with every client on that process.

**From 2.2.0 (build 19).** The upgrade from 2.1.7 keeps your preferences, Keychain items, and profiles. Remote Access is off by default.

- **Settings is the only window.** The sidebar has a **TurtleDiver** group (**Overview**, **Traffic**, **Routes**, **Profiles**, **Devices**, **History**, **Logs**), **Connection ▸ VPN**, and the **Application** panes. The old **Dashboard** pane is now **Traffic**. **Policies**, **Rules**, **Routing**, and **Rule Sets** are under **Routes**.
- **The menu bar item opens a five-pane popover** (**Connection**, **Traffic**, **Routing**, **Devices**, **Logs**). **View** (⌘1 to ⌘7) opens a Settings pane.
- **Devices** brings together **Share with a device**, the exit-node switch, and **Remote Access**.

**From the PAC-based proxy mode (1.3.1 and later).** The old `Use Proxy` mode, Settings ▸ *Proxy (PAC)* with a bundled `python3 http.server` on port 8765, is gone. **Routes ▸ Routing ▸ Import PAC** turns `shExpMatch`, `dnsDomainIs`, and `isInNet` conditions into `DOMAIN-SUFFIX`, `DOMAIN`, and `IP-CIDR` rules. If an older build left macOS pointed at `http://127.0.0.1:8765/proxy.pac`, the app turns that PAC off on first launch. A corporate PAC is left alone and is disabled only while the engine holds the system proxy.

**From a build older than the rename (2.0.0 and later).** The bundle identifier is now `com.xvii.kurakura.vpn`, formerly `com.idraki.turtle.vpn`. It names the preferences domain and the Keychain service. Preferences are copied from the old `UserDefaults` domains (`com.idraki.turtle.vpn`, `com.turtlediver`) without overwriting existing keys. Credentials are copied from the old Keychain services when a current item is missing. The legacy items stay, because scripts that read them by name still work. macOS may ask whether the renamed app may read each legacy item.

Downloads and per-release changes are on the [releases page](https://github.com/idrakimuhamad/TurtleDiver/releases).

## Troubleshooting

### The connection will not start

1. Open **Settings ▸ Setup**. Each tool should show a version and a path. A missing tool gets **Install Missing** and its `brew install …` line.
2. Check **Connection ▸ VPN**. The pane needs **Save** (⌘S).
3. Open **Logs**, or **History**.

### The History row says "Failed - Elevation Blocked (Touch ID)"

macOS asked for Touch ID or your administrator password and nothing answered. Connect again with the app in front. [`docs/ELEVATION.md`](docs/ELEVATION.md) explains when the app uses `sudo -n`.

### The token will not generate

1. Run `stoken --version`, then `stoken --help` for the token file and PIN it expects.
2. Check that `stoken` resolves in **Settings ▸ Setup**.
3. Confirm the **Passcode** is the PIN the token expects.

### It connects but the traffic does not route

1. Check **Slice URLs**. Only those hosts and addresses go through the tunnel.
2. Test with the proxy engine off, to separate a tunnel problem from a rule problem.
3. Turn on Debug Output and read **Logs**, or open `~/Library/Logs/TurtleDiver/vpn.log`.

## Development

### Building from source

1. Clone this repository and open `VPNConnect.xcodeproj` in Xcode.
2. Select your development team in the project settings.
3. Build and run (⌘R).

Or from a terminal:

```bash
./build.sh                      # Release build of the app
./build.sh --install            # Build, copy to /Applications, and relaunch
./build.sh --debug --test       # Debug build and the SwiftPM test suite
./publish.sh --local            # DMG signed locally; .pkg left unsigned by default
./publish.sh                    # Optional Developer ID signing and Apple notarization
```

`./publish.sh --local` uses automatic Apple Development signing for the app, CLI, tunnel helper, and DMG. The `.pkg` container itself is unsigned by default unless you pass `--installer-identity`. Neither the DMG nor the PKG is notarized. It writes a `.sha256` file. The DMG carries the app only; the PKG carries the app, CLI, and tunnel helper.

The optional [Developer ID workflow](docs/DISTRIBUTION.md) uses `./publish.sh` without `--local`. It requires a Developer ID Application certificate, a Developer ID Installer certificate for the PKG, and a `notarytool` profile. The script submits the app and installers to Apple for notarization and staples the tickets.

Both modes write to `dist/` by default. Neither publishes to GitHub. Run `./publish.sh --help` for options.

### Tests

```bash
swift test          # the whole suite: core engine + app glue
```

The SwiftPM package compiles the Foundation-only engine sources plus a small app-glue target, so engine, rules, PAC conversion, profiles, and system-proxy logic are covered without Xcode.

### Code structure

`VPNConnect/` holds the app sources. `Engine/`, `Profile/`, `Rules/`, `System/`, and `Views/` hold the listeners, profile model, matchers, system integration, and panes. `docs/` has the longer form, plus [`docs/MANUAL_TEST_CHECKLIST.md`](docs/MANUAL_TEST_CHECKLIST.md) for checks that need a human and a real network.

### Ideas

[`IDEAS.md`](IDEAS.md) is the inbox for things that are not designed yet. A one-line ledger records where a graduated idea went.

## License

This project is provided as-is for educational and personal use.

## Support

For issues or questions, [open an issue](https://github.com/idrakimuhamad/TurtleDiver/issues), or start with **Troubleshooting** above and the **Logs** pane.
