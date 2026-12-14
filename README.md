# TurtleDiver

TurtleDiver is a macOS menu bar app that connects to an `openconnect` VPN —
taking the one-time code from `stoken` and splitting routes with `vpn-slice` —
and routes traffic through a local, rule-based proxy engine in the style of
[Surge](https://nssurge.com). It is the macOS counterpart to
[hellsturtle](https://github.com/idrakimuhamad/hellsturtle).

Everything lives on the machine: credentials in the Keychain, profiles and rule
caches in Application Support, logs under `~/Library/Logs`. There is no account,
no telemetry, and no cloud sync.

- [Features](#features)
- [Requirements](#requirements)
- [Installing](#installing)
- [Getting started](#getting-started)
- [Using TurtleDiver](#using-turtlediver)
- [How it is built](#how-it-is-built)
- [Security and privacy](#security-and-privacy)
- [Upgrading from an earlier version](#upgrading-from-an-earlier-version)
- [Troubleshooting](#troubleshooting)
- [Development](#development)

## Features

**VPN connection.** Credentials, token and split-tunnel targets are configured
once in Settings; **Connect VPN** then generates the one-time code, launches
`openconnect` and, if the tunnel is on, applies `vpn-slice`. The session's
duration is shown in the window, and every attempt is recorded in **History**
with its own log. A connection that fails says what failed — a tunnel that
could not be ended reports `Failed - Still Connected` rather than claiming
success.

**Proxy engine.** A local HTTP listener on `127.0.0.1:6152` and a SOCKS5
listener on `127.0.0.1:6153`, driven by Surge-compatible profiles: rule
matching (`DOMAIN`, `DOMAIN-SUFFIX`, `IP-CIDR`, `PROCESS-NAME`, `RULE-SET`,
`FINAL`, …) and policy groups (`select`, `url-test`, `fallback`,
`load-balance`). The engine is independent of the VPN — it runs with or without
a tunnel — and outbound connections go through a bounded pool, so one
unreachable upstream costs a slot and its own timeout rather than the engine.

**Share with a device.** Off by default. While it is on and the VPN tunnel is
up, a second HTTP listener opens on this Mac's LAN address so **one** phone or
tablet can point its Wi-Fi proxy at it and reach the internet through the Mac —
no profile, certificate or app installed on the phone. The device's traffic
follows the Mac's routing like the Mac's own: hosts the rules send through the
tunnel go over the VPN, everything else leaves the ordinary way. The listener
stops when the tunnel disconnects, SOCKS5 is never shared, and each device is
admitted by address or HTTP Basic auth. See
[Share with a device](#share-with-a-device).

**Rules and routing.** The **Routing** pane is the everyday screen: assign a
policy per domain, domain-suffix or IP-CIDR, in a list you can quick-add, edit
inline and reorder. An **Import PAC** wizard converts an existing
`FindProxyForURL` script into rules and proxy policies.

**Remote rule sets.** Subscribe to a rule list over HTTPS and reference it from
a rule (`RULE-SET,Ads,REJECT`): the list is downloaded once, cached at mode
`0600`, spliced in *at the reference's position*, and shown with its source URL,
rule count, age and skipped-line count.

**Traffic and logs.** The **Traffic** pane holds the request table (host, rule,
policy, traffic, duration), latency badges per policy with **Test All** and the
traffic counters; **Logs** holds the live openconnect output, colour-coded by
line. Select-group policies can be overridden from the table, and clicking a row
opens the full **request details**.

**System proxy.** One click applies HTTP/HTTPS/SOCKS to every network service,
with a snapshot taken first so the previous configuration can be restored. The
*intent* is remembered, so the proxy is re-applied on the next launch instead of
being silently lost, and a crash that leaves macOS pointed at a dead engine is
repaired on the next start.

**Updates.** TurtleDiver asks GitHub once at launch whether a newer release
exists — opt-out, plus **Check Now** — and offers it in Settings ▸ Updates, in
the menu bar and on **Overview**. Nothing downloads until you click, and
nothing is installed unless five gates pass. See
[Updates](#updates) and [`docs/UPDATES.md`](docs/UPDATES.md).

**Setup.** The tools the app drives are resolved on `$PATH` first and listed
with the path and version each one reports; missing ones can be installed with
one click (`brew install`, run as you, no password).

**Command line.** The installer package also drops a `turtlediver` command in
`/usr/local/bin`, so the same engine answers from a shell — see
[The command line](#the-command-line). It reads the settings and profiles the
app already has and never writes them. It never *stores* your administrator
password: by default it authenticates through `sudo`'s own prompt, and a
scripted caller with no terminal can hand it one with
`--sudo-password keychain|stdin` for the single run that needs it. On a Mac
where Touch ID answers `sudo`, the `keychain` source is delivered through
`sudo`'s askpass helper — `/usr/local/bin/turtlediver-askpass`, the same binary
under a second name, installed with the package — so a connect runs with nobody
at the machine without relaxing `sudo` at all. A caller that would rather store
no password can instead exempt `/usr/local/libexec/turtlediver-agent` from
authentication in `sudoers`; both routes are under **Unattended connects** in
[`docs/CLI.md`](docs/CLI.md).

## Requirements

- **macOS 14 or later.**
- **Homebrew and three command-line tools**, which the app drives rather than
  bundles:

```bash
brew install openconnect
brew install stoken
brew install vpn-slice
```

They are looked up on `$PATH` first and then in `/opt/homebrew/bin`,
`/usr/local/bin`, `/opt/local/bin`, `~/.local/bin`, `/usr/bin` and `/bin` — the
prefixes Homebrew and MacPorts use, whether or not the app inherited them. The
**Setup** pane (⌘, → Application → Setup, or the menu bar's *Check
Requirements…*) shows each tool with the path it resolved and the version it
reports, and installs the missing ones with one click. It is advisory: nothing
is disabled when a tool is absent, and a **Connect** that cannot start says
which tool is missing and points at that pane. Homebrew itself is never
installed for you.

Bundling the tools into the app is not viable: they and their 19 Homebrew
dependencies come to 212 MB, and they are LGPL-2.1 / GPL-3.0, so redistributing
our own copies would add relinking and source-offer obligations on top of the
re-signing work.

![Settings ▸ Setup, with every tool installed](screenshots/setup-pane.png)

## Installing

Download `TurtleDiver-<version>.dmg` from the
[releases page](https://github.com/idrakimuhamad/TurtleDiver/releases), open it,
and drag **TurtleDiver** onto the **Applications** shortcut. A `.pkg` is also
built for managed installs, and is the only installer that carries the two
companions: `turtlediver` in `/usr/local/bin` and the tunnel helper in
`/usr/local/libexec` (see [`docs/CLI.md`](docs/CLI.md)).

**Release builds are signed but not notarized**, so a downloaded copy is
quarantined by macOS and the first launch refuses to open it. Either right-click
the app ▸ **Open**, or if macOS offers no override that way allow it in **System
Settings ▸ Privacy & Security**; the blunt alternative is:

```bash
xattr -dr com.apple.quarantine /Applications/TurtleDiver.app
```

A copy built on your own Mac — or installed from `./build.sh --install` — has no
quarantine attribute and launches directly. See
[`docs/DISTRIBUTION.md`](docs/DISTRIBUTION.md) for what it would take to make
downloads open without that prompt (a Developer ID certificate and
notarization).

## Getting started

### Configure the connection

1. Launch the app and open **TurtleDiver ▸ Settings** (⌘,).
2. Fill in **Connection ▸ VPN**:
   - **VPN Host** — the VPN server's hostname
   - **VPN ID** — your username
   - **VPN Password**
   - **Passcode** — the PIN your token expects
   - **Administrator password (sudo)** — only needed where Touch ID for `sudo`
     is not enabled; the app prefers `sudo -n` and macOS's own dialog when it can
   - **Slice URLs** — the hosts and addresses `vpn-slice` should route through
     the tunnel, one per line
3. The VPN pane is the only pane with an explicit **Save / Revert** bar (⌘S);
   everything else applies as you change it. Credentials go to the Keychain.

### Connect and disconnect

Choose whether to tunnel (**With tunneling** uses `vpn-slice` to route only the
configured targets; **Without tunneling** routes everything), then press
**Connect VPN**. macOS may ask for Touch ID or your administrator password, and
the app waits for that dialog — see
[Asking for administrator rights](#asking-for-administrator-rights). **Disconnect**
ends the session and restores the network.

## Using TurtleDiver

### The menu bar item

There is no main window: the status item is the front door. A left-click opens a
popover, 380 × 480, with five panes and a footer; a right-click shows the same
actions as a menu. The icon is tinted by status — green connected, orange busy,
red error, grey when idle with the engine off.

The panes are switched from the icon row under the header:

- **Connection** — status, session timer, Connect/Disconnect, and the active
  profile.
- **Traffic** — sent and received totals, the **Proxy Engine** and **System
  Proxy** switches, and the listening addresses.
- **Routing** — the profile's split routes and the policy groups it can select
  from.
- **Devices** — Remote Access, **Share with a device** and the exit-node switch.
- **Logs** — the live openconnect log, colour-coded by line (`[SEND]` purple,
  `[HANDLER]` blue, warnings amber, errors red) rather than by stream, because
  openconnect writes ordinary progress to stderr.

Each pane's title carries a link to the Settings pane that edits it — *VPN
Settings*, *Traffic Settings*, *Routing Settings*, *Devices Settings*, *Logs
Settings* — and the footer holds **Settings** (⌘,) and **Quit**. The popover
keeps the pane you were last in for as long as the app runs; a launch opens on
**Connection**.

The right-click menu carries the status and the Remote Access state,
Connect/Disconnect VPN, Enable/Disable Proxy Engine with the listening ports,
**Use as System Proxy**, the profile and select-group submenus, **Test Latency
Now**, **Open TurtleDiver**, **Settings…**, **Check Requirements…**, and the
update offer when there is one. **View** (⌘1–⌘7) opens a Settings pane directly:
Overview, Traffic, Routes, Profiles, Devices, History, Logs.

### Settings

**TurtleDiver ▸ Settings** (⌘,) is a sidebar-and-detail window, like the rest of
macOS: pick a pane on the left, the pane itself never pushes another screen, and
the window reopens on the pane you were last in. The sidebar is searchable —
typing `log`, `stoken` or `listener` filters it by title, subtitle and keywords —
and the toolbar's **Back** and **Forward** (⌘[ and ⌘]) retrace the panes you have
visited.

| Group | Panes |
| --- | --- |
| TurtleDiver | **Overview**, **Traffic**, **Routes**, **Profiles**, **Devices**, **History**, **Logs** |
| Connection | **VPN** (credentials, software token, split tunneling) |
| Application | **Appearance**, **Setup**, **Updates**, **Advanced** |

- **Overview** is the default pane and the whole app at a glance: the connection
  card and its Connect button, this session's traffic, the engine and its ports,
  the active profile with its split routes, the Remote Access state, and **Quick
  controls** for Tunneling, Proxy Engine, Use as System Proxy and Debug Output.
- **Traffic** holds the request table, the traffic counters, the policy-health
  badges and the request-detail switches.
- **Routes** is one entry for four tools — **Routing**, **Rules**, **Rule Sets**
  and **Policies** — with a segmented control between them that remembers the
  one you used last. A link written against an old pane name lands on the same
  tool instead of opening a second copy, and an old **Dashboard** link lands on
  **Traffic**.
- **VPN** is the only pane with an explicit **Save / Revert** (⌘S) bar, pinned
  to the bottom. Everything else applies immediately, but credentials go to the
  Keychain, and writing a half-typed password on every keystroke would be noisy
  and would lose the previous value.
- **Devices** is the phone: Remote Access, **Share with a device** (off by
  default) and the exit-node switch, each with its own status — see
  [Share with a device](#share-with-a-device) and
  [Remote Access](#remote-access).
- **Advanced** reports the engine's status and listening addresses, the log
  files, the profiles folder, whether each credential is in the Keychain
  (presence only, never the value), and hosts the destructive **Reset All
  Settings** — profiles on disk are left alone.

Settings uses the same visual language as the popover: 10 pt cards,
hairline-separated rows, one shared right edge for controls, monospaced paths
and ports, and a status pill per row.

### Routing

**Settings ▸ Routes ▸ Routing** is the daily-driver screen: `DOMAIN-SUFFIX
example.com → Proxy A`, `IP-CIDR 1.2.3.0/24 → DIRECT`, and so on. Rules are
matched in order, first match wins, with the active profile's `FINAL` as
catch-all. The toolbar's *Import PAC* pastes or loads a `.pac` file, previews the
proxies, groups, rules and diagnostics it would create, and applies them to the
active profile.

### Rule Sets

**Settings ▸ Routes ▸ Rule Sets** subscribes to a remote rule list — the
Surge-style `RULE-SET` feature, without the feed-reader baggage:

```ini
[Rule Set]
Ads = https://example.com/ads.conf, interval=86400

[Rule]
RULE-SET,Ads,REJECT
```

The pane adds, edits and removes those declarations, and owns the only button in
the app that fetches a rule list. A downloaded list is spliced into the rule
list *at the position of the reference*, so a `DOMAIN` rule written above
`RULE-SET,Ads,…` still wins, and the policy comes from the reference, never from
the list. Each row shows its source URL, rule count, age, and how many lines
were skipped as unparseable.

A remote list decides where traffic goes, so it is treated as untrusted input:

- **HTTPS only** — an `http://` or `file://` URL is refused and no request
  leaves the machine.
- **Bounded** — an 8 MB cap, UTF-8 only, at most 100 000 rules; `FINAL` and
  nested `RULE-SET` lines are skipped, not honoured.
- **Never executed** — the body is parsed as text, exactly like a local profile.
- **Refresh is opt-in** — only sets that declare an `interval` are fetched on
  their own, and only at launch. Every other download is your idea.
- **A failed refresh keeps the last good copy**, and a reference with no cached
  list stays **inert** rather than silently falling back to its policy.
- Cache files live in `~/Library/Application Support/TurtleDiver/RuleSets/` at
  mode `0600`, named after the URL hash, so changing the URL invalidates them.

### Request details

Click any row in the **Traffic** pane's request table (Settings ▸ **Traffic**)
to open a sheet with what was sent and what came back:

- **General** — the row itself: host, port, rule, policy, size, duration, the
  address the relay actually connected to, and any capture note. A request that
  came in from a shared device also names that client's address (the **Client**
  row).
- **Request** — the request line and the request headers. For `http://` this is
  the whole head; for `CONNECT` it is the CONNECT line plus its own headers.
- **Response** — status line and response headers, captured on the plain-HTTP
  leg. A tunnel's response stays encrypted, and the sheet says so rather than
  showing an empty box.
- **TLS handshake** — the server name (SNI), version and ALPN protocol read from
  the client's ClientHello. The ClientHello is cleartext by design, so this is
  where a `CONNECT 1.2.3.4:443` (or a SOCKS5 row, which only ever had an
  address) learns the hostname it was really for.

Nothing is decrypted and no certificate is inspected: TLS 1.3 encrypts the
certificate message, so there is no chain to show. Each section has a **Copy**
button, and **Copy All** puts the whole sheet on the clipboard.

Sensitive header values — `Authorization`, `Cookie`, `Set-Cookie`,
`Proxy-Authorization`, `X-Api-Key`, and anything whose name looks like a token,
secret or password — are replaced with `•••• (N chars)` **at capture time**, so
the value is never held in memory at all. Settings ▸ Traffic ▸ **Show sensitive
header values** opts out of that redaction for new captures (useful
when a session cookie is what you are debugging). Capture itself can be turned
off with **Record request details**.

Details are bounded — at most 32 headers per message, values truncated at 512
bytes, and only the newest 200 rows keep a detail — and they live in memory
only. They never reach `vpn.log`, which a source-scan test enforces.

### Updates

**Settings ▸ Updates** answers two questions, and they are deliberately separate.

*Is there a newer release?* — asked once at launch (opt-out, in this pane) and
on **Check Now**. It is one unauthenticated GET to
`https://api.github.com/repos/idrakimuhamad/TurtleDiver/releases/latest`, and it
sends nothing about you or this machine. The offer shows the version, size,
release date and a link to the release notes.

*Get it* — only after a click, and only ever from that repository. What it
fetches has to pass five gates before it is allowed near an application folder:

1. **Provenance** — both assets came over `https`, and are named exactly as the
   version being installed names them.
2. **Size** — the file is not the empty file a failed request leaves behind, is
   inside the 256 MB limit, and is the byte count the release published.
3. **Digest** — its SHA-256 equals the digest in the published `.sha256` asset
   **and** GitHub's own digest for the same asset.
4. **Signature** — `codesign --verify --deep --strict` passes and the team
   identifier is the one this project is signed with.
5. **Identity** — the bundle identifier is `com.xvii.kurakura.vpn`, the version
   inside the image is the version the tag claimed, and it is newer than what is
   running.

It replaces itself where the bundle is writable and points the Finder at the
verified image where it is not. It never asks for a password: a self-updater
that elevates to replace itself can be talked into replacing anything.

Installing means quitting, and quitting ends the tunnel, so a connected app
refuses to install until you disconnect: the button becomes **Disconnect and
Update…**, and the second click is the one that acts. The app is not restarted
for you — the update is applied and you press **Restart Now**.

[`docs/UPDATES.md`](docs/UPDATES.md) is the long version: the feed contract,
every gate, where the files go, and the bounded `/bin/sh` waiter that reopens
the app afterwards.

### The proxy engine

**Settings ▸ Traffic** holds the engine and system-proxy switches. When enabled,
the app listens on `127.0.0.1:6152` (HTTP) and `127.0.0.1:6153` (SOCKS5) and
routes every
request through the active profile's rules. The engine is independent of the
VPN: it can run with or without a tunnel, and when split tunneling is active,
`vpn-slice` targets are added as `DIRECT` rules so corporate traffic always
flows through the tunnel. With **Share with a device** on and the tunnel up, a
second HTTP listener is bound on this Mac's LAN address, on the port the HTTP
listener uses — see [Share with a device](#share-with-a-device) below.

- [`docs/PROXY_ENGINE.md`](docs/PROXY_ENGINE.md) — listeners, routing, request log
- [`docs/PROFILES.md`](docs/PROFILES.md) — profile syntax (`[General]`,
  `[Proxy]`, `[Proxy Group]`, `[Rule]`)
- [`docs/SYSTEM_PROXY.md`](docs/SYSTEM_PROXY.md) — system proxy lifecycle and the
  VPN tie-in
- [`docs/ELEVATION.md`](docs/ELEVATION.md) — how the app asks for privilege, and
  every deadline it waits on
- [`docs/CLI.md`](docs/CLI.md) — the `turtlediver` command: commands, exit
  codes, and why `connect` stays in the foreground
- [`docs/SETTINGS_LAYOUT.md`](docs/SETTINGS_LAYOUT.md) — the sidebar width and
  the titlebar height contract

### Share with a device

**Devices ▸ Share with a device** (off by default) lets a phone or tablet use
the tunnel the Mac already holds. It only binds while the engine is running
and the VPN is connected, and it stops when the tunnel disconnects (an
openconnect reconnect can leave it up for a moment).

On the Mac, turn the switch on and note the LAN address shown underneath (and a
password, if you want the auth path). Then, on the phone:

- **iOS** — Settings ▸ Wi-Fi ▸ (i) next to the network ▸ **Configure Proxy** ▸
  **Manual**: *Server* the Mac's LAN address (for example `192.168.1.20`),
  *Port* `6152`, **Authentication** on, username `turtle` and the password from
  the Mac.
- **Android** — Settings ▸ Wi-Fi ▸ the network ▸ **Edit** ▸ *Advanced options* ▸
  **Proxy** ▸ **Manual**: *Hostname* the Mac's LAN address, *Port* `6152`.
  Android has no proxy-auth fields, so open a page once; the Mac lists the
  device as refused with an **Allow** button, and allowing it lets it through.

Three things to know before you share:

- **The device is routed like this Mac.** A host the rules send through the
  tunnel reaches the internet over the VPN; everything else — `DIRECT` rules,
  and under split tunneling whatever `vpn-slice` does not route — leaves through
  the Mac's normal connection. It is not a kill switch.
- **Only proxy-aware traffic is routed.** A manual proxy covers what honours it
  — Safari, Chrome, most apps — but games and some apps ignore it and go out
  directly. Nothing here makes the device *fully* routed; that would need the
  packet layer this app deliberately does not have.
- **The password is Basic auth over plain HTTP**, so it travels in clear on the
  LAN. Share only on a network you trust, and regenerate the password — or turn
  the switch off — when you are done. macOS may ask for **Local Network**
  permission the first time.

If Tailscale is installed on the Mac — the Homebrew `tailscale` command, or the
Tailscale app — two more options appear. Nothing changes without it.

**Tailscale** is a row under the switch, with its own **Tailscale Setup URL**
and the status "Ready on your tailnet" when sharing is ready. The Setup URL is
for **iPhone and iPad on Wi-Fi**: install Tailscale and sign in with the same
account, then choose Settings ▸ Wi-Fi ▸ (i) next to the network ▸ **Configure
Proxy** ▸ **Automatic** and paste the **Tailscale Setup URL**. The phone then
reaches the Mac from any Wi-Fi network, not only the Mac's own, and the Mac's
rules still apply to its proxy-aware traffic. No password is needed — the Mac
asks Tailscale who owns the connecting device and admits only your own
account's devices — and there is no one-device limit.

- **Not Android.** Android's VPN does not support a PAC proxy, so the Tailscale
  Setup URL does not work there; use the LAN instructions above.
- **iOS may refuse the plain-http URL.** Apple deprecated cleartext PAC URLs in
  iOS 15 and may upgrade the fetch to HTTPS, which this listener does not
  serve. Check that the Setup URL works on the phone before relying on it.
- iOS keeps proxy settings per Wi-Fi network, so set the URL on each network.
- It does not apply to cellular traffic, and a phone that cannot fetch the
  Setup URL may connect directly instead of going through the Mac.
- Dropping the tunnel and switching sharing off both stop it.

**Use this Mac as an exit node while the VPN is connected** (off by default) is
the cellular path. While it is on and the VPN is connected, TurtleDiver offers
the Mac as a Tailscale exit node and turns the offer off when the VPN
disconnects or the app quits. The first time, approve the Mac in the Tailscale
admin console: the **Devices** pane reads "Waiting for approval in admin
console" and links to https://login.tailscale.com/admin/machines until an admin
enables *Use as exit node*; the status then reads "Advertising". On the phone,
add the Tailscale actions **Use Exit Node** and **Stop Using Exit Node** to the
iOS Shortcuts app (Tailscale 1.36 or later; the phone must be unlocked to run
them).

All of the phone's traffic can then travel through the Mac, cellular and apps
that ignore proxy settings included. What differs from the proxy share:

- **Your rules do not apply.** Nothing from the phone is matched against the
  routing rules.
- **The Mac must stay awake.**
- **A crash or refused change can leave it on.** If TurtleDiver crashes, is
  force-quit, or cannot withdraw the offer, stop using the exit node on the
  phone. TurtleDiver retries the withdrawal when it next opens.
- **Tailscale supports only one VPN at a time on an exit node.** Tailscale's own
  documentation warns that an exit node combined with another VPN is
  unreliable, so traffic may leave through the Mac's ordinary internet
  connection even while the VPN is up. To check, open an address from the phone
  that is only reachable through the VPN; the phone's public IP matches the
  VPN's only when the VPN carries all of its traffic.
- If TurtleDiver reports that Tailscale refused the change, Tailscale is not
  allowing your account to change its settings, which can happen with a
  Homebrew-installed `tailscaled`; see Tailscale's documentation.
- **The switch takes over an exit node that was already on.** If this Mac was
  an exit node before you turned the switch on, the VPN disconnecting now turns
  it off too.

### Remote Access

**Remote Access** (off by default) is the opt-in way to reach your
split-tunnel targets from your own phone, on Wi-Fi and on cellular, without
sending all of the phone's traffic through the Mac. It runs a second,
userspace Tailscale node — its own `tailscaled`, its own socket and its own
state file — beside the Tailscale app, which keeps running untouched for VNC
and the rest of the tailnet. The second node advertises this Mac as a subnet
router for the addresses the VPN actually routes.

Setup:

1. Use Homebrew's `tailscaled` and `tailscale` from the same bin directory —
   never the Tailscale app's own CLI, which talks to the GUI daemon used for
   VNC and the rest of the tailnet. Support is an exact allowlist: **1.106.4**
   or **1.106.3**. Any other build, including a development build with a
   version suffix, is refused before anything starts. You install and upgrade
   Tailscale yourself; this app never downloads, installs or upgrades it. If
   the pane reports an unsupported build, check `tailscaled --version` in
   Terminal, install a matching Homebrew `tailscaled`/`tailscale` pair from one
   supported release by hand, then return to **Devices ▸ Sync Now**.
2. Turn on **split tunneling** and connect the VPN with your `vpn-slice`
   targets. Remote Access reads `/etc/hosts` to learn which addresses and DNS
   servers vpn-slice routed; a full tunnel has nothing to advertise.
3. Turn on **Remote Access**. The first time, sign in with the Tailscale
   account that owns the tailnet and approve the new node.
4. Approve the advertised routes for `turtlediver-remote` in the Tailscale
   admin console (Machines ▸ the node ▸ Edit route settings). The app shows
   "waiting for approval" until then; approval is read from the node's own
   `AllowedIPs`, not assumed.

Split DNS: the pane suggests the parent domain of each domain target (never a
public suffix or a bare label; when in doubt it suggests the exact host). Add
that domain under the node's **Split DNS** in the admin console and point it at
the VPN's DNS servers, so the phone resolves internal names while everything
else keeps the phone's own DNS.

iOS: install Tailscale, sign in with the same account, and turn on **VPN On
Demand** (or connect the VPN manually) so the phone joins the tailnet on
cellular as well as Wi-Fi. With the routes approved, the phone reaches the
VPN-only addresses through this Mac.

Security, in one paragraph: the same-owner check used by "Share with a device"
**does not apply** here — a subnet route is not a proxy and cannot ask who is
connecting. The tailnet's policy decides who may use these routes, so review
tagged devices and devices owned by other users before enabling this; the app
warns when it sees any. Only the addresses listed are routed, and only when the
Mac's kernel sends them through the VPN tunnel interface — and that is checked
at a route's two ends, not across it: the app confirms that a subnet's first
and last address reach the tunnel, and advertises the whole subnet even if an
address in between is routed somewhere else. A more-specific route that does
not point at the tunnel — a narrower route another tool installed, for instance
— wins over the advertised subnet, so traffic to that address can bypass the
VPN. Another service on the same IP address also goes through the Mac, so an
address shared with a public site is not private.

Limits:

- **Wildcards cannot be advertised.** List concrete sites; a tunnel route is an
  address, not a pattern.
- **Shared IPs are shared.** Advertising an address routes every service on it.
- **A subnet route is verified at its edges.** The first and last address of an
  IPv4 subnet must reach the tunnel interface; the addresses inside it are not
  checked one by one, and a more-specific route outside the tunnel takes
  precedence over the advertised subnet. When the path matters for a single
  service, list that host's address rather than a wide subnet.
- **Addresses change.** A domain that resolves to a new address without a
  tunnel route is skipped, with advice to reconnect the VPN to pick it up; the
  new address is added once the VPN routes it.
- **Keep the Mac awake and TurtleDiver open.** TurtleDiver advertises routes
  after it verifies the VPN. The dedicated router does not start at login on
  its own.

The dedicated router's guard stops the local router when TurtleDiver exits,
including after a crash. Other devices may still show the previous routes
until Tailscale publishes the change. A new router process starts with an
empty route list and reuses the same node identity.

On the first launch after upgrading, TurtleDiver retires its old login agent.
If it cannot confirm that the old router stopped, it reports an error instead
of starting a second router. Do not rely on crash protection for an old agent
that has not completed this migration.

Switch Remote Access off to withdraw the routes and stop the dedicated router
without deleting its identity. **Remove Router…** also signs out the dedicated
node and deletes its own folder. **Reset all settings** switches the feature off
and waits for the stop before it deletes settings.

### The command line

Installing from the `.pkg` puts `turtlediver` in `/usr/local/bin`, on the
`PATH` of both `zsh` and `bash` (a drag-install from the `.dmg` does not). It is
the same engine with a different front door: it answers from the app's own
settings files, so it works with the app closed.

```bash
turtlediver status --json            # is a tunnel up, and whose pid
turtlediver rules explain github.com # which rule matches, which policy it resolves to
turtlediver profile list             # what profiles exist
turtlediver profile validate         # does the active one parse and resolve
turtlediver connect                  # start one; Ctrl-C ends it
turtlediver disconnect               # idempotent: nothing to do is still success
```

Every read command takes `--json`, which prints exactly one JSON document on
stdout with progress on stderr. Exit codes are part of the interface — `3` for
"not configured", `6` for "needs approval and there is no terminal" — and
`disconnect` reports `"changed": false` with exit `0` when there was nothing to
end.

`connect` is deliberately **foreground**: it holds the tunnel helper's standard
input open, and closing that pipe is what ends the tunnel. Backgrounding it
would end the tunnel the moment the command looked like it had worked. It never
stores your administrator password; it uses `sudo`'s own prompt on the terminal
it is running in, and with no terminal it exits `6` rather than raising a dialog
nothing can answer — unless the agent command is exempt from authentication, in
which case the refresh is skipped and no password is read at all. It can also be
*handed* one for a single run with `--sudo-password keychain|stdin`, never on
the command line: on a machine whose PAM stack reads a pipe the password travels
that way, and on one where `pam_tid` answers `sudo` first it travels through
`sudo -A` and `/usr/local/bin/turtlediver-askpass` — the same binary under a
second name, installed by the package — instead of raising the dialog a caller
with nobody at the keyboard cannot answer. [`docs/CLI.md`](docs/CLI.md) is the
full contract, including the routes that let a connect run unattended.

## How it is built

- **AppDelegate** — application lifecycle, the status-bar menu and its popover
- **MainView** — the status-item popover and its five panes
- **VPNManager** — VPN connection logic; launches `openconnect` and owns the
  tunnel's lifecycle
- **EngineController** — the proxy engine's lifecycle, the active profile and
  the system-proxy intent
- **Profile / ProfileManager** — Surge-compatible `.conf` profiles under
  `~/Library/Application Support/TurtleDiver/Profiles`
- **Engine** — HTTP and SOCKS5 listeners, the relay, rule matching, and the
  observe-only capture behind the request-detail sheet (`RequestDetail`,
  `TLSClientHello`, `RelayStreamObserver`)
- **Rules** — rule matching, PAC conversion, DNS/IP helpers
- **RuleSetStore** — remote `[Rule Set]` download and cache (HTTPS only, 8 MB
  cap, keeps the last good copy, `0600` files)
- **System** — `SystemProxyManager` (snapshot/apply/restore), the elevation
  policy, tool resolution, the `vpn-slice` DIRECT-rule overlay, and
  `RemoteAccessController` / `RemoteRouter` with its one-shot guard
- **SettingsManager** — configuration persistence (UserDefaults + Keychain)

A second, smaller front door shares that engine:

```
CLI/
├── main.swift                      # one-line entry point
└── Kit/                            # the testable logic behind the command
    ├── TurtleDiverCLI.swift        # command dispatch, usage, exit codes
    ├── CLIArguments.swift          # argv parsing and `--version` metadata
    ├── CLIExitCode.swift           # the exit codes agents match on
    ├── Output.swift                # one JSON document, or human lines
    ├── AppSettings.swift           # reads the app's defaults and Keychain
    ├── ProfileDirectory.swift      # reads profiles without creating one
    ├── ProfileCommands.swift       # profile list / validate
    ├── RulesExplanation.swift      # rules explain, via the app's matcher
    ├── OpenConnectInvocation.swift # builds the openconnect argv
    ├── TokenGenerator.swift        # runs stoken for the one-time code
    ├── TunnelStatus.swift          # is a tunnel up, and whose pid
    └── TunnelCommands.swift        # connect (foreground), disconnect
```

## Security and privacy

- **Credentials live in the Keychain**, never in `UserDefaults`: the VPN
  password, the passcode and the administrator password. A launch-time hygiene
  pass migrates anything an older build left in the plist into the Keychain (the
  Keychain value always wins) and then deletes the dead keys, so no plaintext
  password sits in `~/Library/Preferences/com.xvii.kurakura.vpn.plist`.
- **Credentials never reach a command line.** The script that launches
  `openconnect` is a constant: it `read`s the credentials from its standard
  input into unexported shell variables, so no credential material is ever part
  of an argument list — nothing for `ps` or a crash report to pick up.
- **Secrets are redacted before they are written.** `vpn.log` records
  credentials as their length, and request headers are redacted at capture time
  (see [Request details](#request-details)).
- **Request details stay in memory.** They are bounded, never written to disk,
  and a source-scan test keeps the capture path from referencing the log at all.
- **App output no longer lives in a predictable world-writable path.** The
  connection and launch logs are `~/Library/Logs/TurtleDiver/{vpn,launch}.log`,
  owner-only (`0600`); the tunnel's pid record lives in
  `~/Library/Application Support/TurtleDiver/run/` (`0700`), not `/tmp`.
- **Nothing is fetched or sent quietly.** The one outbound request the app makes
  on its own is the unauthenticated release check; rule lists are downloaded
  only when you ask, over HTTPS only. There is no telemetry.

### Asking for administrator rights

Connecting and changing the system proxy need `sudo`. The app never changes how
`sudo` authenticates: if `/etc/pam.d/sudo_local` enables `pam_tid` on your Mac,
macOS shows its own Touch ID dialog and the app waits for it (up to 90 seconds,
and the log says so before it waits). Otherwise it uses `sudo -n` where the
timestamp is already valid, and falls back to the stored administrator password
only when nothing else can work.

The privileged work runs in its own process group, recorded in
`…/TurtleDiver/run/elevation.pgid`, so teardown signals the whole group instead
of leaving a process behind, and a launch-time sweep clears up a previous run's
leftovers — that run's recorded group, and nothing else. The app cannot end a
root-owned process it did not start; what it can do is not create them. An
orphan left by a build older than this mechanism has no record for the sweep to
read, so removing one of those needs a root user or a reboot.
[`docs/ELEVATION.md`](docs/ELEVATION.md) is the full account.

### Finding the tunnel again

A tunnel is *resolved*, never merely remembered. At teardown the app asks, in
order: the pid record in `run/openconnect.pid`; the process group it recorded
when it elevated; and last a machine-wide scan by process **name** (never by
command line). It writes that record when it adopts a surviving tunnel and the
moment a tunnel it started is established, and "no record" is treated as "a
tunnel this run cannot name" — not as "no tunnel". A disconnect that cannot end
the tunnel says `Failed - Still Connected` and keeps the record, so a retry can
find the process.

## Upgrading from an earlier version

**What's new in 2.2.0 (build 19).** The upgrade from 2.1.7 uses your existing
preferences, Keychain items, and profiles. Remote Access is off by default.

- **Settings is the only window.** The sidebar opens with a **TurtleDiver**
  group — **Overview**, **Traffic**, **Routes**, **Profiles**, **Devices**,
  **History**, **Logs** — beside **Connection ▸ VPN** and the **Application**
  panes. The old **Dashboard**, **Policies**, **Rules**, **Routing** and
  **Rule Sets** panes are now **Traffic** and **Routes**; a pane name stored by
  2.1.7 is read and mapped, so the window still reopens where it can and an old
  link lands on the right tool.
- **The menu bar item no longer opens a compact window that expanded into a
  dashboard.** It opens a five-pane popover — **Connection**, **Traffic**,
  **Routing**, **Devices**, **Logs** — each pane linking to the Settings pane
  that edits it, and **View** (⌘1–⌘7) goes straight there.
- **Devices** brings together **Share with a device**, the exit-node switch,
  and the new **Remote Access** setup assistant. With a supported Homebrew
  Tailscale installation, you can reach selected VPN destinations from your
  phone over Wi-Fi or cellular.

Those features are documented above, under
[Share with a device](#share-with-a-device) and [Remote Access](#remote-access).

**From the PAC-based proxy mode (1.3.1 and later).** The old `Use Proxy` mode —
Settings ▸ *Proxy (PAC)*, a bundled `python3 http.server` on port 8765 — was
replaced by the engine. To carry an existing PAC over, use **Routes ▸ Routing ▸
Import PAC**: it converts `shExpMatch` / `dnsDomainIs` / `isInNet` conditions
into `DOMAIN-SUFFIX` / `DOMAIN` / `IP-CIDR` rules and turns the proxy list into
`[Proxy]` entries behind a `fallback` group. If an older build left macOS
pointed at the retired PAC server (`http://127.0.0.1:8765/proxy.pac`), the app
turns that PAC off on first launch; a corporate PAC is left alone, and is only
temporarily disabled while the engine owns the system proxy.

**From a build older than the rename (2.0.0 and later).** The bundle identifier
is now `com.xvii.kurakura.vpn` (it was `com.idraki.turtle.vpn`), and it names
both the preferences domain and the Keychain service, so the first launch brings
the old data across before anything reads the settings:

- **Preferences** are copied from the old `UserDefaults` domains
  (`com.idraki.turtle.vpn`, `com.turtlediver`) with
  `persistentDomain(forName:)`. A key that already exists under the new
  identifier is never overwritten, and the global domain is never copied in.
- **Credentials** are copied from the old Keychain services the first time a
  current-service item is missing. The legacy items are left in place, because
  scripts that read them by name still work. Those items were created by the
  *old* app identity, so macOS asks once per credential whether the renamed app
  may read them: click **Always Allow**, and the prompts stop.

What changed in each release, and the downloads themselves, are on the
[releases page](https://github.com/idrakimuhamad/TurtleDiver/releases).

## Troubleshooting

### The connection will not start

1. Open **Settings ▸ Setup** (⌘, → Application → Setup, or the menu bar's
   *Check Requirements…*): every tool should show a green version pill and a
   path. Anything missing gets an amber badge and an **Install Missing** button,
   and the same `brew install …` line is shown for copying.
2. Check the credentials in **Connection ▸ VPN**, and remember the VPN pane has
   an explicit **Save** (⌘S).
3. Open **Logs**, or **History** for the attempt's own log.

### The History row says "Failed - Elevation Blocked (Touch ID)"

macOS asked for Touch ID or your administrator password and nothing answered it.
Connect again with the app in front so the dialog is visible.
[`docs/ELEVATION.md`](docs/ELEVATION.md) explains when the app uses `sudo -n`
instead, and when it falls back to the stored password.

### The token will not generate

1. Verify your RSA token is configured — `stoken --version`, then `stoken
   --help` for the token file and PIN it expects.
2. Check that `stoken` resolves in **Settings ▸ Setup**.
3. Confirm the **Passcode** in the VPN pane is the PIN your token expects.

### It connects but the traffic does not route

1. Check the **Slice URLs** configuration: only those hosts and addresses go
   through the tunnel.
2. Test the same request with the proxy engine off, to tell a tunnel problem
   from a rule or policy problem.
3. Switch on Debug Output and read the **Logs** pane, or open
   `~/Library/Logs/TurtleDiver/vpn.log`.

## Development

### Building from source

1. Clone this repository and open `VPNConnect.xcodeproj` in Xcode.
2. Select your development team in the project settings.
3. Build and run (⌘R).

Or from a terminal:

```bash
./build.sh                      # Release build of the app
./build.sh --install            # …and copy it to /Applications, then relaunch
./build.sh --debug --test       # Debug build + the SwiftPM test suite
./publish.sh --local            # .dmg + .pkg signed for this machine
./publish.sh                    # signed with Developer ID, notarized, stapled
```

`publish.sh` refuses to build a release artifact without a Developer ID
certificate and a notary profile, because the failure mode of guessing is an
installer that Gatekeeper silently rejects. `./publish.sh --help` lists the
options, and output lands in `dist/` (git-ignored).

### Tests

```bash
swift test          # the whole suite: core engine + app glue
```

The SwiftPM package compiles the Foundation-only engine sources plus a small
app-glue target, so the engine, rule matching, PAC conversion, profile handling
and system-proxy logic are covered without needing Xcode.

### Code structure

```
VPNConnect/
├── AppDelegate.swift               # Application delegate, status-bar menu
├── MainView.swift                  # Status-item popover and its five panes
├── EngineController.swift          # Engine + system-proxy lifecycle
├── VPNManager.swift                # VPN connection logic
├── SettingsManager.swift           # Settings management
├── SettingsView.swift              # Settings window shell (sidebar + detail)
├── SettingsWindowController.swift  # Settings window (size, deep links)
├── Engine/                         # HTTP + SOCKS5 listeners, proxy engine
├── Profile/                        # Profile model, parser, policy store
├── Rules/                          # Rule matching, PAC conversion, DNS/IP utils
├── System/                         # System proxy, elevation policy, updates,
│                                   #   vpn-slice rules, tool resolution
├── Views/                          # Overview, Traffic, Routes and Devices
│                                   #   panes, Settings panes, design system
├── Assets.xcassets                 # App icons and assets
└── Info.plist                      # App configuration
```

`docs/` holds the longer form of everything in this file, plus
[`docs/MANUAL_TEST_CHECKLIST.md`](docs/MANUAL_TEST_CHECKLIST.md) for the checks
that need a human and a real network.

### Ideas

[`IDEAS.md`](IDEAS.md) is the inbox for things that are not designed yet: one
line or ten, measured or guessed, including the ones that turn out to be bad.
When an idea graduates it moves into `docs/`, and a one-line ledger in the
inbox records where it went, so the same ground is not covered twice.

## License

This project is provided as-is for educational and personal use.

## Support

For issues or questions, [open an
issue](https://github.com/idrakimuhamad/TurtleDiver/issues), or start with
**Troubleshooting** above and the **Logs** pane of the status-item popover.
