# Manual Test Checklist

Human verification for the paths automated tests cannot cover (real
`networksetup` mutations, sudo flows, system dialogs, real VPN). Run before a
release.

## 0. Setup

- [ ] The full Swift test suite passes in an isolated test environment.
- [ ] App builds and launches: Xcode ▶ or
      `xcodebuild -project VPNConnect.xcodeproj -scheme VPNConnect build`.

## 0a. Bundle-identifier rename (2.0.0) — one-time, run before installing 2.0.0

Installing 2.0.0 over 1.5.0 changes the app's identity, so this is the one
section that has to be done **before** the new build is launched (the old plist
is the input).

- [ ] Note what the old build had: `plutil -p
      ~/Library/Preferences/com.idraki.turtle.vpn.plist | grep -c .` (the
      renamed app reads `…/com.xvii.kurakura.vpn.plist` from now on).
- [ ] Quit 1.5.0, install 2.0.0, launch it → the launch log
      (`~/Library/Logs/TurtleDiver/launch.log`) starts with
      `Step 0: Migrating settings from older bundle ids...` and reports a
      non-zero number of settings keys (0 only on a clean install).
- [ ] **The window comes up and the app is usable while the next step is
      pending** — `Step 0b: Migrating credentials …` is logged, but the launch
      does not wait for it. (It used to: the credential copy blocked step 0, and
      one first launch sat there for 10h56m before any window existed.)
- [ ] **macOS asks once per credential whether TurtleDiver may read a Keychain
      item created by the old app identity.** Click *Always Allow*; never
      script this. A cancelled prompt leaves that credential uncopied — the VPN
      pane shows *NOT SET* and you can retype it. Retyping is safe: the copy
      re-checks each item just before writing and will not overwrite a value
      that appeared while the dialog was open.
- [ ] The VPN pane still shows the organization domain, username and profile
      it had before the rename, and the four switches are where you left them
      (settings copied).
- [ ] `plutil -p ~/Library/Preferences/com.xvii.kurakura.vpn.plist | grep -c .`
      is at least as large as the old count (nothing was dropped).
- [ ] Connect once without retyping anything → the connect succeeds, so all
      three credentials were copied to the new service.
- [ ] The old items still exist for outside tools:
      `security find-generic-password -s com.idraki.turtle.vpn >/dev/null &&
      echo kept` → `kept` (the user's own reconnect script reads them by name).
      Do **not** print a value (`-w`), only the status.
- [ ] Relaunch → `Step 0b done. credentials: 0` (the copy happens once) and no
      Keychain prompt appears again.
- [ ] Advanced → Storage → *Preferences* shows `com.xvii.kurakura.vpn`.
- [ ] **Reset All…** (after a confirmation) clears the credentials from *both*
      services: `security find-generic-password -s com.idraki.turtle.vpn` →
      `could not be found` — a reset is meant to be a reset.

## 0b. Menu bar popover (2.2.0)

- [ ] Launch → no main window appears; the app lives in the menu bar. A
      left-click opens the popover (380×480): icon header, the five-pane icon
      row (**Connection**, **Traffic**, **Routing**, **Devices**, **Logs**), a
      pane title with a *… Settings* link on its right, the pane, and a footer
      with **Settings** and **Quit**.
- [ ] Click each icon in the pane row → the pane swaps in place with a short
      crossfade (a plain fade under Reduce Motion); the popover never resizes
      and the footer stays put.
- [ ] Connection: status, host, the session timer when connected, the
      Connect/Disconnect button and the **Profile** picker; switching profile
      there is reflected in Settings.
- [ ] Traffic: Sent/Received totals, the **Proxy Engine** switch with both
      listening addresses once it runs, and the **System Proxy** switch disabled
      (reading *Off*) while the engine is off.
- [ ] Each pane's *… Settings* link opens Settings on the matching pane: *VPN
      Settings* → VPN, *Traffic Settings* → Traffic, *Routing Settings* →
      Routes, *Devices Settings* → Devices, *Logs Settings* → Logs.
- [ ] Right-click the status item → the context menu opens instead of the
      popover: the status row, the Remote Access row, Connect/Disconnect VPN,
      Enable/Disable Proxy Engine (with a disabled *Listening — HTTP … · SOCKS
      …* row while it runs), **Use as System Proxy** with a checkmark when on,
      the Profile and Policy Group submenus, **Test Latency Now**, **Open
      TurtleDiver**, **Settings…**, **Check Requirements…**, **Quit**.
- [ ] The status item is tinted green connected, orange while connecting or
      disconnecting, red on an error, and grey when disconnected with the engine
      off; its tooltip names the VPN, engine and Remote Access state.
- [ ] Switch panes, close and reopen the popover → the same pane is still
      selected; quit and relaunch → it opens on **Connection**.
- [ ] Recent Requests (Settings ▸ Traffic): search box, the
      All/Proxied/Direct/Rejected filter, the pause button freezes the table,
      **Clear** empties it, REJECT rows are tinted red.
- [ ] Policy health (Settings ▸ Traffic): every policy is listed with a
      coloured dot; **Test All** fills the latency pills and is disabled while
      the engine is off.
- [ ] Logs (popover or Settings): with debug output on, `[SEND]` lines are
      purple, `[HANDLER]` blue and stderr grey; a line containing *error* is red
      and *warning* amber — colour follows the line, not the stream.

## 0b2. Rule Sets (1.5.0)

- [ ] Settings → **Rule Sets**: add `Ads = <an https URL>` with *Only when I ask*;
      the row appears as `Not downloaded` and **nothing is fetched**.
- [ ] Press its ↻: a progress spinner, then a rule count pill and
      *Updated just now*; `~/Library/Application Support/TurtleDiver/RuleSets/`
      holds `<slug>-<hash>.rules` + `.json`, both mode `0600`
      (`ls -l@`).
- [ ] Point the row at a policy: ⋯ → *Use in rules* → `REJECT` (the submenu
      ticks the policy that is in force; *Not used* un-points it). The profile
      gains `RULE-SET,Ads,REJECT` just above `FINAL`, the row loses its
      `NOT USED` pill, and a host in the list is rejected (through the engine:
      `curl -x http://127.0.0.1:6152 http://x-txtagstore.test/` → *403
      Forbidden*, body `rejected by rule`) while a host above it in `[Rule]`
      still wins (add `DIRECT` for the same host at the top of `[Rule]` → the
      request goes out instead). Re-choosing a policy must **not move the
      rule**: precedence is positional.
- [ ] Delete the downloaded copy (⋯ → *Remove downloaded copy*) → the reference
      matches nothing and the row says `Not downloaded`; the engine keeps
      working, nothing falls back to `REJECT` globally.
- [ ] Retarget a downloaded set (⋯ → *Edit…*, change the URL) → the old body is
      deleted at once (the copy caches under a new name), the row says
      `Not downloaded` until you press ↻, and no stale rules match meanwhile.
- [ ] Break the URL (⋯ → *Edit…* → a host that does not exist, then ↻) → a red
      `ERROR` pill and **one sentence** (*Could not find that host*), never an
      `NSError` dump. A failed refresh of an unchanged URL keeps the copy it
      already had (`RuleSetStoreTests.testFailedRefreshKeepsTheLastGoodCopy`),
      and a URL that is not `https` is refused before any request is made.
- [ ] *Delete Rule Set* (⋯) warns how many `RULE-SET` rules it will take with it
      (0 → *The downloaded list is deleted too.*), then removes the declaration,
      the rule **and both cache files** (`ls -A` on the cache directory).
- [ ] *Refresh automatically* stays **off** across a relaunch (it is opt-in, and
      no set declares an interval until you give it one).

## 0c. Settings window (1.4.0)

- [ ] ⌘, opens Settings as a **sidebar-and-detail** window (860×620 content,
      min 800×560): searchable sidebar, pane title + description on the left of
      the detail, no push-navigation.
- [ ] The sidebar groups are TurtleDiver (Overview, Traffic, Routes, Profiles,
      Devices, History, Logs) / Connection (VPN) / Application (Appearance,
      Setup, Updates, Advanced); the footer shows the engine dot,
      `v2.2.0` and the active profile.
- [ ] The sidebar can hold its width: drag the divider as far left as it goes
      → it stops at the search field (the placeholder never clips to
      `Search setting:`) and the sidebar never disappears (see
      `docs/SETTINGS_LAYOUT.md`).
- [ ] Open a pane, close the window, reopen → it lands on the *same* pane
      (`plutil -p ~/Library/Preferences/com.xvii.kurakura.vpn.plist | grep
      settingsPane`).
- [ ] Type `log` / `stoken` / `listener` in the sidebar search → the list
      filters by title, subtitle and keywords; clearing restores every pane.
- [ ] Every pane opens at the top: the title is fully visible under the
      toolbar, never clipped by the scroll-edge blur (Advanced was the
      reproducer).
- [ ] **VPN** pane: credentials are pre-filled from the active profile, the
      reveal buttons work, `Administrator password (sudo)` is present, and the
      **Save/Revert** bar is pinned to the bottom of the pane (scroll the pane:
      the bar stays). Editing a field → *Unsaved changes* + enabled buttons;
      ⌘S saves; Revert restores the loaded values and re-disables the buttons.
- [ ] **Advanced** pane: engine status pill and both listeners, the log paths
      (`~/Library/Logs/TurtleDiver/{vpn,launch}.log`) and profiles folder with
      working Reveal/Open buttons, Keychain presence pills (IN KEYCHAIN / NOT
      SET — never a value), and **Reset…** clears settings + credentials after a
      confirmation while leaving the `.conf` files on disk.
- [ ] **History** pane: status pills stay on one line (e.g. `APP EXITED`,
      `DISCONNECTED`) and durations are right-aligned; expanding an attempt
      shows its log.
- [ ] **Profiles** pane: the summary pluralises correctly
      (`2 proxies · 1 group · 35 rules`).
- [ ] Machine values are never grouped or wrapped in `Optional(…)`: the HTTP
      listener reads `127.0.0.1:6152`, request hosts read `host:443`.
- [ ] The menu bar's deep links (Settings…, Check Requirements…, the Remote
      Access row, the update row, View ⌘1–⌘7) still land on the right pane.
- [ ] Switching panes does not move the window chrome: the sidebar's search
      field and the pane title stay at the same height on every pane, including
      **Policies** (its pane used to demand 676 pt of height in a 620 pt
      window, which tucked the search field under the titlebar and pushed the
      footer off the bottom edge — see `docs/SETTINGS_LAYOUT.md` §3). Check all
      nine: the search field must sit just under the titlebar and the pane
      title must be fully visible, on every pane.

## 0d. Setup pane (2.0.0)

The pane that answers "why won't it connect" when a command-line tool is
missing. Advisory by design: it reports, it installs nothing silently, and it
disables nothing.

- [ ] **Settings ▸ Setup** (⌘, → Application → Setup) shows **Required tools**:
      Homebrew, openconnect, stoken, vpn-slice, each with its resolved path, a
      version pill taken from that tool's own `--version` output, and one line
      saying what breaks without it. On a working machine the four read
      `/opt/homebrew/bin/{brew,openconnect,stoken,vpn-slice}` with `7.0.1`,
      `9.21`, `0.93`, `0.16.1` (see `screenshots/setup-pane.png`).
- [ ] The version pill is the *tool's* version, not the first number in the
      output: openconnect's second line is `Using GnuTLS 3.8.13`, and the pill
      must still read `9.21`.
- [ ] The footer under the rows names the search order: `$PATH` first, then
      `/opt/homebrew/bin`, `/usr/local/bin`, `/opt/local/bin` and
      `~/.local/bin`. A tool installed by MacPorts must be found, and its path
      must show `/opt/local/bin/…` — that is the bug this pane came with.
- [ ] **Install** card: the pill reads `ALL INSTALLED` when nothing is missing
      and **Install Missing** is disabled. With nothing missing, pressing it
      (were it enabled) must start no process — check with `pgrep -fl brew`.
- [ ] **By hand** shows the same `brew install openconnect stoken vpn-slice`
      line as `packaging/README_INSTALL.txt`, with a working copy button.
- [ ] **Check Again** re-resolves without a restart (no spinner left behind,
      no change to the paths when nothing has been installed).
- [ ] The menu bar's **Check Requirements…** item lands on this pane.
- [ ] **Missing-tool path (needs a machine with a tool removed — not run in
      2.0.0's verification):** with `stoken` renamed away, Connect must stop
      before it asks for a token, say `stoken is not installed — see Settings ▸
      Setup`, and record the attempt as `Failed - Missing Tool`, whose History
      pill reads **Missing tool** — not **Token error**. The install button then
      streams Homebrew's output into a **Homebrew output** card.
- [ ] Install output never reaches `~/Library/Logs/TurtleDiver/vpn.log`:
      `grep -i 'openconnect stoken vpn-slice' ~/Library/Logs/TurtleDiver/*.log`
      returns nothing.

## 0e. Updates pane — checking (2.1.0)

The pane that answers "is there a newer TurtleDiver". The first half of it
checks; the install half is § 0f.

- [ ] **Settings ▸ Updates** (⌘, → Application → Updates) shows **TurtleDiver**
      with the installed version, one line under it, and a status pill; then
      **When to check**, then **Newer release** only when there is one.
- [ ] On a build that is the newest release, the pill reads `UP TO DATE` and
      the line under **Installed** reads `TurtleDiver <this build's version> is
      the newest release`; there is no **Newer release** card.
- [ ] **Check Now** replaces the pill with `CHECKING` while it runs, and the
      window keeps painting: the check must not freeze the interface (the
      request waits on a socket, so it runs off the main actor).
- [ ] **Last checked** reads `Never checked` before the first check, then
      `Checked just now`, then coarse ages (`Checked 5 min ago`, `Checked 2 h
      ago`, `Checked 1 day ago`). A *failed* check must not move it: after a
      failure the row still reads what the last successful check said.
- [ ] Offline, the pill reads `NOT CHECKED` and the line under **Installed** is
      one short sentence of the app's own making (`No internet connection`),
      never a raw error and never an `Optional(...)`.
- [ ] **Check for updates at launch** is on in a fresh install, including one
      that predates the preference: `plutil -p ~/Library/Preferences/
      com.xvii.kurakura.vpn.plist | grep updatesCheckEnabled` may be absent and
      the toggle must still be on. Switching it off and relaunching stops the
      launch check: `grep 'Step 9 done' ~/Library/Logs/TurtleDiver/launch.log`
      then reads `enabled: false`, and the pill stays `NOT CHECKED` until
      **Check Now**.
- [ ] **Available state (needs a build older than the newest release — not run
      in 2.1.0's verification):** the pill reads `AVAILABLE`, the line names
      the version, **Newer release** names the tag and the disk image, and
      **Open Release Page** opens the release in the default browser. A release
      with no disk image this app would install says so instead —
      `Version X is available, but not as a download`.
- [ ] The pane offers nothing it cannot do: on a build that is up to date
      there is no **Download** and no **Install** button anywhere in it, and on
      one that is not, every button in the pane is one of the rows in § 0f.
- [ ] A newer release also appears three more places, and each opens this pane:
      a row under the connection card on Overview, the same banner in the
      popover's Connection pane, and an **Update Available — X…** item in the
      status item's menu. None is present while up to date.
- [ ] The check sends no credentials and no machine facts: it is one GET to
      `api.github.com/repos/idrakimuhamad/TurtleDiver/releases/latest`.

## 0f. Updates pane — installing (2.1.0)

What a click does: fetch the release's disk image, verify it, and either replace
this app with it or point the Finder at it. Every step below is a *newer*
release than the installed build, which means a scratch build or a bumped
`MARKETING_VERSION` — a build that *is* the newest release never shows an
**Install** row at all.

- [ ] On an offer, **Install** shows a caption naming what would be downloaded
      and a **Download and Install** button. Pressing it replaces that row's
      content with `DOWNLOADING`, and the window keeps painting: the download
      runs off the main actor.
- [ ] The download lands in `~/Library/Application Support/TurtleDiver/Updates/`
      (`ls -ld` shows `drwx------`) and, on this app's development machine, no
      disk image is left mounted afterwards (`mount | grep -c turtle` is `0` and
      the 0700 mount point is gone).
- [ ] A successful install replaces this app when the user can write **both**
      the directory it sits in and the bundle itself — a build tree, or a copy in
      `~/Applications` — and then reads `INSTALLED` with **Restart Now**, and the
      line `TurtleDiver X is installed. It takes effect when the app restarts.`
      `codesign -dv <that copy>` afterwards names the new version's build.
- [ ] A `.pkg` install is the other case and does not try: the bundle in
      `/Applications` is `root:wheel 0755`, so even though an administrator can
      write the *directory*, `replaceItemAt` refuses a bundle that is not itself
      writable. It does not elevate: the pill reads `INSTALLER READY`, the line
      names the `.dmg` in the Finder, and **Show in Finder** reveals the
      *verified* image. (Before the fix for this, the same install failed with
      `You don't have permission to save the file “TurtleDiver” in the folder
      “Applications”` — a failure where this line was the answer.)
- [ ] **Restart Now** quits the app and reopens it on the new build, and the
      quit is the ordinary one: `~/Library/Logs/TurtleDiver/lifecycle.log` gains
      a `will-terminate-began`/`will-terminate-ended` pair for the old pid, and
      the system proxy is restored on the way out (as in § 0b).
- [ ] While the VPN is connected the pane does not offer to install: the button
      reads **Disconnect and Update…**, and pressing it changes only the button,
      to **Disconnect and Install**. No download starts on the first press
      (nothing new under `~/Library/Application Support/TurtleDiver/Updates/`).
- [ ] Pressing **Disconnect and Install** with the tunnel up disconnects first
      and *then* downloads and installs; the tunnel does not come back up on the
      new build by itself.
- [ ] A release the app will not install is refused with one sentence and no
      download: a bad checksum reads `The downloaded file is not the file
      TurtleDiver X.sha256 describes`, and a different team's signature reads
      `... and this app only installs releases signed by KT7QU923S8`.
- [ ] A failed download or install leaves the check alone: **Installed** still
      names the running version, **Newer release** still names the offer, and
      the pill under it reads `NOT INSTALLED`.

## 1. Profile lifecycle

- [ ] First launch creates `Main.conf` under
      `~/Library/Application Support/TurtleDiver/Profiles/`.
- [ ] Settings → Profiles: create, duplicate, activate, delete (active profile
      refuses to delete), Open in External Editor opens the `.conf`.
- [ ] Hand-edit the active `.conf` in an editor → file watcher reloads it
      within ~0.5 s; Rules view reflects the change. Do it **twice**: the second
      atomic editor save must reload too (the watcher re-arms after the replace).
- [ ] Change a profile and save in the app → the previous version appears under
      `~/Library/Application Support/TurtleDiver/ProfileBackups/<name>/` with a
      UTC `YYYYMMDD-HHMMSS-mmm.conf` name. Saving without changes adds nothing.
- [ ] Externally edit the active profile → the pre-edit content is backed up.
      Delete a profile → its last content is retained in its backup folder;
      backups never appear in the Profiles list.
- [ ] Make 25 changes to one profile → at most 20 backups remain (oldest pruned).
- [ ] Restore an older backup of the active profile → the file bytes are the
      backup's, the in-memory Rules view refreshes, and the engine picks it up
      on the next connection (as with any save). Restore again → the replaced
      version is itself in the backup list, so the restore can be undone.
- [ ] Restore a backup of an inactive profile → its file is rewritten, the
      active profile stays active.
- [ ] Delete a profile that has backups → Settings → Profiles shows a
      **Deleted profiles** section listing it. **Restore** brings back the
      latest version (or pick an older one from its backup list); the profile
      reappears in the profile list, is not activated, and its bytes are the
      backup's. **Delete backups** asks first, then removes the folder; the
      entry disappears and restoring is no longer possible (irreversible).
- [ ] A deleted profile with no backups does **not** appear in the Deleted
      profiles section, and neither does a profile that still exists.

## 2. Engine + rules

- [ ] Overview → **Proxy Engine** ON (or Settings ▸ Traffic) → the engine
      card shows Running with ports; listeners respond:
      `curl -x http://127.0.0.1:6152 http://cp.cloudflare.com/generate_204 -I`
- [ ] SOCKS5: `curl -x socks5h://127.0.0.1:6153 https://www.apple.com -I`
- [ ] Add `DOMAIN-SUFFIX,example.com,REJECT` above FINAL → curl through the
      proxy to example.com fails immediately; the REJECT row appears in the
      request log with red policy.
- [ ] `no-resolve` on an IP-CIDR rule: request to a bare hostname skips the
      rule (visible via the matched-rule column).
- [ ] Connect the VPN with vpn-slice targets configured → traffic to those
      subnets is matched by the generated DIRECT rules, but the active profile
      file and the Rules editor do **not** list them (the overlay is runtime
      only). Disconnect → the overlay disappears from routing without a save.
- [ ] Pause freezes the request table; Clear empties it.
- [ ] CPU: with traffic flowing, `ps -p $(pgrep -x TurtleDiver) -o %cpu=`
      should sit near 0, and `netstat -an -p tcp | grep '\.6152 ' | grep
      -c FIN_WAIT_2` may be non-zero for a while without the app burning a
      core. An origin that answers `Connection: close` (example.com does)
      while the client keeps its proxy connection open is the shape that used
      to pin the relay queue at ~100% of one core; it must now be idle. If CPU
      does climb, `sample $(pgrep -x TurtleDiver) 3 1 -file /tmp/td.txt` and
      look for a thread named `com.turtlediver.engine.relay`.

## 2c. Half-closed relays (2.0.0)

- [ ] `curl -x http://127.0.0.1:6152 http://example.com/ -I` succeeds, and the
      app's CPU stays flat while the connection sits at EOF (see §2).
- [ ] A request whose origin closes must still deliver its body: the response
      above is a complete `301`/`200`, not an empty reply.
- [ ] Long-lived traffic in the other direction is unaffected: keep a CONNECT
      tunnel (`curl --proxytunnel -x http://127.0.0.1:6152 ...`) streaming
      while a half-closed plain-HTTP relay is parked; both stay alive.

## 2b. Request details (2.0.0)

Requires the engine ON and Settings ▸ Traffic → *Record request details* ON
(the default). Details are **memory only** — they are never written to
`vpn.log`.

- [ ] `curl -x http://127.0.0.1:6152 http://cp.cloudflare.com/generate_204 -I`
      → the row's subtitle shows the response status; **click the row** and the
      sheet opens with **Request** (`GET http://…/generate_204 HTTP/1.1` plus
      `user-agent: curl/…`) and **Response** (`HTTP/1.1 204 No Content`).
- [ ] **Copy All** puts the whole sheet on the clipboard; each section's own
      *Copy* copies just that section.
- [ ] Redaction: repeat with `-H 'Cookie: secret=abc123'` → the header reads
      `•••• (16 chars)`, and the value is nowhere:
      `grep -c abc123 ~/Library/Logs/TurtleDiver/vpn.log` → `0`.
- [ ] Settings ▸ Traffic → **Show sensitive header values** ON, repeat the
      curl → the cookie now reads `secret=abc123`. Turn it back off: only
      captures made while it was on ever held the value.
- [ ] **Record request details** OFF → new rows still appear (host, rule,
      policy, bytes) but their sheet says *No request head was captured.*
- [ ] Tunnel SNI: `curl -x http://127.0.0.1:6152 https://www.apple.com -I` →
      the **TLS handshake** section names `www.apple.com` with a version and
      `h2`; **Response** explains that it is encrypted. Nothing is decrypted.
- [ ] SOCKS5 SNI: `curl -x socks5h://127.0.0.1:6153 https://www.apple.com -I`
      → the row was `1.2.3.4:443`, and the sheet names the host anyway.
- [ ] A REJECT row opens too: the request line and headers are captured before
      the block, and **Error** reads `rejected`.
- [ ] Bounds: at most 32 header rows per section, values cut at 512 bytes
      (`…`), and once more than 200 newer requests have arrived the oldest rows
      no longer have a detail (the row itself stays).
- [ ] A hung upstream must not take the engine with it. With the VPN **down**
      (so a rule pointing at the corporate `PAC Fallback` group cannot connect),
      `curl -x http://127.0.0.1:6152 https://teams.microsoft.com/ -m 12` hangs on
      its own connect timeout — while a second,
      `curl -x http://127.0.0.1:6152 http://cp.cloudflare.com/generate_204`,
      still answers `204` in milliseconds.
- [ ] Every row opens the sheet wherever it is clicked (time, host, policy or
      size column) — the tooltip hint sits on the table's toolbar, not over the
      rows it would otherwise swallow the click for.

## 2d. Share with a device

Requires the engine ON, the **VPN connected**, macOS **Local Network** permission
(asked on first bind), and **Devices ▸ Share with a device** ON. The shared
listener is the HTTP one, on the Mac's LAN address and the port the running HTTP
listener uses (`6152` by default); SOCKS5 is never shared. Run the device-side
curls from the phone or another
machine — the Mac reaching its own LAN address over loopback is exempt.

- [ ] **Off by default and never without the tunnel.** On a fresh install the
      switch is off and `plutil -p ~/Library/Preferences/
      com.xvii.kurakura.vpn.plist | grep shareWithDevice` is absent (reads as
      off). Turn it ON with the tunnel **down** → no LAN listener appears
      (`lsof -nP -iTCP:6152` shows only `127.0.0.1:6152`); connect the VPN and
      the second listener appears on the LAN address.
- [ ] **Auth path (iOS).** On the phone: Wi-Fi ▸ (i) ▸ *Configure Proxy* ▸
      *Manual*, server the Mac's LAN address (for example `192.168.1.20`), port
      `6152`, Authentication on, username `turtle` and the current password.
      Browse to a site → it loads through the engine. Equivalent from another
      machine: `curl -x http://turtle:<password>@192.168.1.20:6152
      http://cp.cloudflare.com/generate_204 -i` → `204`. Open that row in the
      Traffic pane: the sheet's **General** section shows a **Client** row with the
      device's address (`192.168.1.50`), and `~/Library/Logs/TurtleDiver/vpn.log`
      does **not** contain that address (details stay in memory).
- [ ] **Allow path (Android, no auth fields).** On the phone: Wi-Fi ▸ the network
      ▸ *Edit* ▸ *Advanced options* ▸ *Proxy* ▸ *Manual*, hostname the Mac's LAN
      address, port `6152` (there is no username/password field). Open a page →
      it fails once; the Mac's **Devices** pane lists the refused address with an
      **Allow** button. Press **Allow** → the page loads on the next try, with no
      password typed anywhere.
- [ ] **407 for an unknown device.** From another machine, with neither an
      allowed address nor credentials: `curl -x http://192.168.1.20:6152
      http://cp.cloudflare.com/generate_204 -i` → `407 Proxy Authentication
      Required` and a `Proxy-Authenticate: Basic realm="TurtleDiver"` header.
      The refused address then shows in **Devices** with **Allow** (at most 20
      are remembered).
- [ ] **The credential is not forwarded.** With a plain-HTTP origin you control,
      send a request through the shared proxy carrying
      `Proxy-Authorization: Basic …` → the engine answers (the credential admits
      the device) and the origin's received request has **no**
      `Proxy-Authorization` header. The same request through the loopback
      listener (`127.0.0.1:6152`) stays unauthenticated and works with no
      credentials.
- [ ] **The device is routed like the Mac, not through a second tunnel.** With
      split tunneling on (only the sliced targets routed) and the tunnel up,
      reach a VPN-only host from the phone through the proxy → it answers (that
      host went over the VPN), while an ordinary site also loads (it left through
      the Mac's normal connection, exactly as the same site does from the Mac).
      The proxy does not block the ordinary site, and there is no kill switch.
- [ ] **An `SRC-IP` rule can block the device.** Add
      `SRC-IP,192.168.1.30/32,REJECT` above `FINAL` (the phone's address) and
      reload the profile → requests from that phone are rejected (the row is
      tinted, the matched-rule column names `SRC-IP`) while the Mac's own
      requests still succeed. Remove the rule to restore.
- [ ] **Plain HTTP is one request per connection.** Pipe two requests down one
      connection to the shared proxy —
      `printf 'GET http://a.example/ HTTP/1.1\r\nHost: a.example\r\n\r\nGET http://b.example/ HTTP/1.1\r\nHost: b.example\r\n\r\n' | nc 192.168.1.20 6152`
      → the first is served and the second is **dropped**, so its answer arrives
      only after the client reconnects. Neither origin saw a
      `Proxy-Authorization` header.
- [ ] **A disconnected tunnel stops sharing.** Disconnect the VPN → the LAN
      listener disappears (`lsof -nP -iTCP:6152` back to loopback only), the
      **Devices** pane shows sharing stopped, and the phone's proxy stops routing.
      Reconnect → it comes back. During an openconnect **reconnect** the listener
      may stay up for a moment rather than dropping the device mid-handshake.
- [ ] **A Wi-Fi change rebinds.** Join a different Wi-Fi network (a new LAN
      address) → within a moment **Devices** shows the new address and
      `lsof -nP -iTCP:6152` shows the listener on it. The phone, still pointed at
      the *old* address, stops routing until it is repointed.
- [ ] **Regenerate invalidates the old password.** With a device working on
      password A, press **Regenerate** in the share section → the phone with
      password A now gets `407` (and appears as a refused-but-known device),
      while the same device with password B works. Turning the switch off stops
      the listener entirely.
- [ ] **Reset All Settings turns sharing off.** With sharing on, some allowed
      addresses and a set password, run **Advanced ▸ Reset All Settings** →
      `shareWithDevice` is off (or absent), `shareAllowedClients` is gone
      (`plutil -p … | grep -c shareAllowedClients` → `0`), the **Advanced** pane
      shows the share password as NOT SET, and no LAN listener is bound.
- [ ] Allowed addresses persist across a relaunch
      (`plutil -p ~/Library/Preferences/com.xvii.kurakura.vpn.plist | grep -A2
      shareAllowedClients`).

## 3. Policies & groups

- [ ] Policies → Add Proxy (socks5 127.0.0.1 with a local fake, or any real
      server): saved without password text in the `.conf` (password only in
      Keychain).
- [ ] Create a `select` group with 2 members → the Traffic pane shows the
      override picker; switching persists across app restarts.
- [ ] Create a `url-test` group with the fake proxies → Test All measures and
      badges update; the lowest-latency member is used.
- [ ] `fallback` group: kill the first member's server → traffic moves to the
      second on the next test cycle.

## 4. System proxy (mutates real settings!)

- [ ] Pre-state: note current proxy settings per service
      (`networksetup -getwebproxy "Wi-Fi"` etc.).
- [ ] Overview (or the popover's Traffic pane) → Use as System Proxy ON →
      `scutil --proxy` shows HTTP/HTTPS/SOCKS 127.0.0.1 with the engine ports;
      bypass domains match the profile's skip-proxy.
- [ ] All enabled services configured (check Ethernet too if present);
      disabled services untouched.
- [ ] Browser honors the proxy (request rows appear for its traffic).
- [ ] Toggle OFF → previous settings restored exactly (compare with the
      pre-state captured above, including pre-existing third-party proxies).
- [ ] Crash repair: enable, then `killall -9 TurtleDiver` (or force-quit) →
      relaunch → previous settings restored automatically (stale snapshot
      repair), no proxy left pointing at the dead engine.

## 5. VPN tie-in

- [ ] Connect VPN with split tunneling (`10.0.0.0/8` + a corp hostname in
      slice URLs) while the engine runs → IP-CIDR/DOMAIN DIRECT rules appear
      at the top of the active profile; disconnect removes exactly them (user
      rules untouched).
- [ ] External profile edit while connected → overlay re-applied on top of
      the fresh rule list.

## 6. Menu bar

- [ ] Status item is tinted by connection state (green connected, orange busy,
      red error, grey idle with the engine off).
- [ ] Menu: Connect/Disconnect VPN (state-correct), Enable/Disable Proxy
      Engine, Profile submenu with checkmark on active, Policy Groups submenu
      per select group with checkmark, Test Latency Now, Open TurtleDiver (the
      popover), Settings…, Check Requirements…, Quit.
- [ ] Switching profile from the menu bar updates Rules/Policies views and the
      engine hot-swaps (request log keeps working).

## 7. Quit / teardown

- [ ] Quit with system proxy ON → proxy restored, listeners closed, VPN (if
      connected) disconnects cleanly per the existing flow.
- [ ] Quit with engine running (no system proxy) → listeners closed; next
      launch auto-starts the engine again (toggle persisted).
- [ ] After the quit, `~/Library/Logs/TurtleDiver/lifecycle.log` ends with a
      `launch` / `will-terminate-began` / `will-terminate-ended` triple for this
      run. Then `pkill -TERM TurtleDiver` (which skips the delegate method
      entirely) and check the next launch: the previous run has a `launch` line
      and no quit pair — that absence is the whole point of the file.
- [ ] Quit an instance that adopted **nothing** (no tunnel, no pid file) — the
      triple must still be there. This is the case that silently vanished once:
      with `NSSupportsSuddenTermination` / `NSSupportsAutomaticTermination` back
      to `true`, macOS can end the process instead of asking it. To confirm the
      guarantee is live, `log show --last 2m --predicate 'process ==
      "TurtleDiver"' | grep -i sudden` and look for `Exiting without sudden
      termination` rather than a `appDeath` with no willTerminate.

## 8. Regression — core VPN untouched

- [ ] Connect/disconnect without engine works exactly as before.
- [ ] Connection History, live log, theme, Keychain storage unchanged.
- [ ] **Backpressure regression (1.4.0):** with the engine on, download a large
      file through a slow consumer (e.g. `curl -x http://127.0.0.1:6152
      <big-file> -o /dev/null --limit-rate 200k`) and let it stall/resume a few
      times → the app must not crash (`com.turtlediver.engine.relay`
      exclusivity trap). Covered by
      `testRelayResumeProbeSurvivesBackpressureWithoutExclusivityTrap`.
- [ ] No `Proxy (PAC)` / `Use Proxy` UI remains (removed in 1.3.1): Settings →
      *Routing* → *Import PAC* is the only PAC entry point.
- [ ] A PAC left armed at `http://127.0.0.1:8765/proxy.pac` by an old build is
      turned off on launch (`networksetup -getautoproxyurl <svc>` → `Enabled: No`),
      while a real corporate PAC is left untouched.

## 9. Credential handling (1.5.0) — verified against a real connect

The launch path no longer puts a credential in an argument list. Everything
except the last step below is covered by `OpenConnectLaunchTests` (which runs
both plans against a fake `sudo`/`sed`/`openconnect` trio, so no real sudo,
`/etc/hosts` or network is touched); these steps confirm the real thing.

Verified 2026-09-15 against a real connect: openconnect's argv held only
options (`--force-dpd=10 --reconnect-timeout=604800
--user=<id> --pid-file …/run/openconnect.pid -s …/vpn-slice <host> …`) with no
credential-shaped token, the log recorded `Credential stdin: 43 bytes, 3 lines`
— a byte count, not the values — and an argv-free `Pipeline:` line, and
vpn-slice went on to resolve its host list.

The line count is one higher since the next tokencode was added (4 on the
`sudo -S` route, 3 on the agent's): the extra line is the answer to RSA's Next
Tokencode Mode prompt, and a login that never sees that prompt simply leaves it
unread.

- [ ] Connect the VPN from the app → the tunnel comes up exactly as before
      (the shell now `read`s the four credentials from stdin, and openconnect
      still gets `PIN\npassword\nnext-tokencode` on its own stdin, with the
      third line unread on any login the server asks nothing more of).
- [ ] If the log reaches `Enter the next card code to complete authentication.`
      / `Token Code:` → the connect completes without waiting for a person, and
      no "connecting" timeout follows. This is the case the third line exists
      for; it cannot be provoked on demand, so a connect that hits it is worth
      recording here with the date.
- [ ] `pgrep -x openconnect` → take the PID, then check the command line
      **without printing it**:
      `ps -p <pid> -o command= | tr ' ' '\n' | grep -cE '^(<admin>|<pin>|<password>)'`
      → `0`. (Never `pgrep -f`/`ps` with args on a machine with real
      credentials: the *pre-1.5.0* build printed them.)
- [ ] `ps -p <pid> -o command=` still shows `--force-dpd=10 … <host>`
      → the connection is genuinely openconnect with the usual options.
- [ ] `stat -f %Lp ~/Library/Application\ Support/TurtleDiver/run` → `700`, and
      `/tmp/turtlediver.pid` is gone once a new connection starts. (openconnect
      only writes `--pid-file` when it daemonises, and this app does not pass
      `--background` — so openconnect never creates the file. The app writes it
      itself: when it adopts a surviving tunnel, and now the moment a tunnel it
      started is established, so after a connect it should name the running
      process. A missing record is still never read as "no tunnel" — see the
      next item.)
- [ ] With a tunnel up, delete the record — `rm
      ~/Library/Application\ Support/TurtleDiver/run/openconnect.pid` — then press
      **Disconnect**. The tunnel still ends: the app resolves it through its own
      recorded elevation group and then the machine-wide scan, the row reads
      `Disconnected`, and `pgrep -x openconnect` finds nothing. **This is the case
      the previous build got wrong in the other direction** — it reported
      `Disconnected` while the root `openconnect` kept running.
- [ ] Disconnect → openconnect exits, and the app still adopts/kills a
      surviving tunnel (the PID tier only matches a same-user process, so a
      root openconnect is found by the `pgrep` tier as before).

## 9b. Elevation (2.0.0) — the part unit tests cannot reach

The connect no longer guesses how `sudo` will authenticate: it reads the two
world-readable PAM files and asks `sudo -n -v` whether the timestamp is already
warm, then picks one of three strategies (`docs/ELEVATION.md`). Everything below
except the dialog itself is covered by `ElevationPolicyTests`,
`OpenConnectLaunchTests` and `ElevationWiringTests`.

- [ ] `grep -n pam_tid /etc/pam.d/sudo_local` → `2:auth       sufficient     pam_tid.so`.
      (On a machine without it, the app uses the stored password and none of the
      dialog steps below apply.)
- [ ] `sudo -k` (or wait for sudo to forget), then connect from the app → the
      debug log starts with
      `Elevation: Touch ID for sudo is enabled (pam_tid) and sudo's timestamp is cold.`
      **before** any openconnect output, and macOS shows its own Touch ID /
      password dialog. Answer it → the connect proceeds. **This is the step that
      only a human can run**: the automated suite classifies and times out the
      dialog path, it never answers one.
- [ ] Repeat with the dialog left unanswered → after ~90 s: status
      `Failed - Elevation Blocked (Touch ID)`, the log explains what happened,
      and there is exactly one History entry for the attempt.
- [ ] On a machine **without** Touch ID for sudo, store a deliberately wrong
      administrator password and connect → status `Failed - Admin Password`
      (not a bare `Connection failed (status: 1)`), and the log says the stored
      password was not accepted. Do not test this by editing PAM.
- [ ] **When the tunnel counts as connected (2.1.2 fix).** Connect and watch the
      window while openconnect negotiates: the pill must read `Connecting…` — with
      the action button offering an orange **Cancel**, not a red **Disconnect** —
      until the log shows `Configured as <address>, with SSL connected and DTLS in
      progress`. Only then does the pill turn green and the button offer
      *Disconnect*. On this machine that is a gap of ~14 s, and the log proves it:
      the `Got CONNECT response` and `CSTP connected` lines must each be followed by
      **no** `detected successful connection signal`, and the first such line must
      be the `Configured as` one. The duration the history row records starts at
      that same moment, so it no longer counts the negotiation.
- [ ] **A connect that dies says so (2.1.2 fix).** Install the agent too —
      `./packaging/install-agent.sh`, **without** `sudo`: it signs first, as you,
      and asks for the administrator password itself when it installs. (Run under
      `sudo` it signs as root, finds no usable identity and blames your
      certificate.) This matters because the in-app updater ships only the app,
      and the liveness check inside the *agent* is what ends the leftover root
      process. Then connect with the network unable to reach the gateway
      (Wi-Fi off is the easy way): the attempt must end within a few seconds of
      openconnect exiting, the status must be `Failed - Tunnel Ended` with the
      tunnel's own last `STDERR` line in the debug log behind it, and there must
      be exactly one History row. It must **not** sit on `Connecting…` and then
      report `Failed - Connection timeout` after 90 s — which is what 2.1.1 did,
      leaving the agent and its `sudo` alive as root processes watching a tunnel
      that was already gone. Afterwards `pgrep -x sudo` and
      `pgrep -x openconnect` are both empty.
- [ ] **The wrapper path only** — with the agent installed there is no wrapper
      and this file is never written (measured across a whole connect on the
      agent path; the agent's own record there is the log's `supervising <pid>`
      line, and `ps -o pid=,comm= -p <pid>` names it). During a connect,
      `cat ~/Library/Application\ Support/TurtleDiver/run/elevation.pgid`
      → a plausible pgid, and `ps -o pid=,pgid=,comm= -g <pgid>` shows the
      wrapper (names only — never `ps` with args).
- [ ] Disconnect, then `ps -o comm= -g <pgid>` → nothing. No `sudo`, no
      `openconnect`, and `pgrep -x sudo` is empty. (A disconnect straight after a
      connect has a warm `sudo` timestamp, so it takes the silent path: no
      dialog.)
- [ ] **The elevated disconnect (2.0.0 fix).** Connect, wait for the tunnel to be
      up and the pill to read `Connected · <host> · <duration>`, then run
      `sudo -k` on purpose to cool the timestamp, then press **Disconnect** →
      macOS shows its own Touch ID / password dialog (the app cannot answer it;
      **a human must**). Answer it → the tunnel ends, the log ends with
      `openconnect ended with elevation, network restored`, the history row for
      the attempt reads `Disconnected`, and `ps -o pid= -g <pgid>` is empty.
      Without a `pam_tid` line the dialog is sudo's password prompt instead.
- [ ] Same, but **cancel** the dialog → the tunnel stays up, the button still
      says *Disconnect*, the log says `VPN NOT disconnected — openconnect is
      still running`, the history row reads `Failed - Still Connected`, and
      `run/openconnect.pid` still exists — so pressing Disconnect again retries
      instead of forgetting the process. **This is the case the previous build
      got wrong**: it reported `Disconnected` over a live tunnel.
- [ ] **Never** observed, and not something to test: the app cannot signal a
      root-owned orphan it has no record of — a non-root sender may not signal a
      root-owned process, and the app will not guess at a pid. A tunnel whose
      record is gone is left alone; kill it as root yourself if you want it gone.
      (A tunnel the app *does* have a record for is the case above.)
- [ ] Relaunch the app → `~/Library/Logs/TurtleDiver/launch.log` has
      `Step 0c: Sweeping stale elevation groups (background)...` and
      `Step 0c done.` followed by the decision. With no leftovers it is
      `nothingToDo`.
- [ ] System proxy *toggle* with `networksetup` made slow or a dialog left open
      → the app reports `Timed out changing the system proxy: …` within ~60 s and
      stays responsive. (Simulated in `BoundedNetworkSetupRunnerTests`; the real
      tool's dialog cannot be provoked on demand.)
