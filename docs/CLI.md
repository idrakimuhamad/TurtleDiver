# `turtlediver`

The command line, for a person at a terminal and for an agent that has one.

The app is the product. `turtlediver` is the same signed install with a
different front door. It has two kinds of command, and they do not fall back to
each other:

- **Standalone commands** read the app's files and drive the tunnel agent
directly. They work with the app closed. `status`, `connect`, `disconnect`,
`rules explain`, `profile list`, `profile validate`, and `version` are these.
- **App-mediated commands** ask the running app to act. They exist for the
operations the app owns: VPN connect, disconnect, and status, Remote Access
enable, disable, and status, and a sanitized diagnostics snapshot. `vpn`,
`remote`, `diagnostics run`, and `mcp` are these.

A `vpn status` never becomes `status`. A `vpn connect` never becomes a
standalone `connect`. That separation is the contract.

## What it does today

| Command | Kind | What it answers |
| --- | --- | --- |
| `status` | Standalone | Is a tunnel up, whose pid, and from which record. Works with the app closed. |
| `connect` | Standalone | Start one, and stay in the foreground while it lasts. |
| `disconnect` | Standalone | End one, idempotently. |
| `vpn connect` / `vpn disconnect` / `vpn status` | App-mediated | Ask the running app to change or report the VPN. |
| `remote enable` / `remote disable` / `remote status` | App-mediated | Ask the running app to change or report Remote Access. |
| `diagnostics run` | App-mediated | Ask the app for a sanitized snapshot of VPN status and Remote Access status. |
| `mcp` | App-mediated | Serve seven app operation tools plus `automation_pair` as an MCP server on standard input and output. |
| `rules explain <host>` | Standalone | Which rule matches, and which policy it resolves to. |
| `profile list` / `profile validate [name]` | Standalone | What profiles exist, and whether one parses and resolves. |
| `version` | Standalone | Version of the CLI, and the app's version when installed. |

Everything machine-readable takes `--json`, on one line, with a stable shape.
Progress and human notes go to stderr in that mode so `--json` output stays
parseable. `mcp` is the exception: standard input and output are the protocol
stream, so `--json` and the other output switches are usage errors. `--quiet`
suppresses human lines.

### Exit codes

Agents match on these, so they are part of the interface and do not change to
mean something else.

| Code | Meaning |
| --- | --- |
| 0 | Success. `disconnect` with nothing to do is still success (see below). |
| 1 | Failure. |
| 2 | Usage error. |
| 3 | Not configured — no host, no profile, or the agent is not installed. |
| 4 | Already connected (`connect`). |
| 5 | Reserved for a command that needs a tunnel and there is none. No command uses it today; `disconnect` deliberately does not. |
| 6 | Needs approval: a dialog would be needed and no password can replace it — no terminal and none supplied, or `--sudo-password stdin` on a machine whose `sudo` reaches a dialog before it would read the pipe. |
| 7 | A tool is missing (`openconnect`, `stoken`, `vpn-slice`, or `turtlediver-askpass` where the askpass route needs it). |
| 8 | The tunnel did not stop. |
| 9 | Timed out. |

App-mediated commands reuse these numbers where the meaning fits:

| Code | Outcomes |
| --- | --- |
| 0 | `status`, `accepted`, `unchanged` |
| 1 | `busy`, `failed`, `invalid` |
| 2 | Usage error, including `--json` or another output switch on `mcp` |
| 3 | `unavailable` |
| 6 | `denied`, `untrusted` |
| 9 | `timeout` |

Codes 4, 5, 7, and 8 are not used by app-mediated commands.

`disconnect` is idempotent by design: ending a tunnel that is not there exits 0
and reports `"changed": false`. A caller cannot know whether a tunnel existed
before it ran, and a non-zero code for "already done" would make every caller
write the same "or maybe it was never up" branch. `vpn disconnect` has the same
property through a different path: when the app reports the VPN is already
disconnected, the outcome is `unchanged` and the exit code is 0.

## Why the standalone commands stay standalone

`status`, `connect`, and `disconnect` must work with the app closed, and the
tunnel agent's life is tied to the starter's standard input. The app's managers
are not reachable from a second binary, so the app-mediated path sends an
operation name instead. The cost is that the standalone CLI builds its own
`openconnect` argv; `CLI/Kit/OpenConnectInvocation.swift` is the one place it is
built, and `Tests/TurtleDiverCLITests` pins it.

## App-mediated control

`turtlediver vpn …`, `remote …`, and `diagnostics run` send one operation to the
running app and print its answer. They are not drivers and never fall back to
one.

### Commands

| Command | Operation | Changes state |
| --- | --- | --- |
| `vpn connect` | `vpn_connect` | Yes |
| `vpn disconnect` | `vpn_disconnect` | Yes |
| `vpn status` | `vpn_status` | No |
| `remote enable` | `remote_enable` | Yes |
| `remote disable` | `remote_disable` | Yes |
| `remote status` | `remote_status` | No |
| `diagnostics run` | `diagnostics_run` | No |

Each command takes exactly one subcommand. It accepts no value options and no
extra positionals; `--json` and `--quiet` are the only output switches.

### Outcomes

| Outcome | Meaning | Exit |
| --- | --- | --- |
| `status` | A read-only answer is in `vpn`, `remote`, or `enabled`. | 0 |
| `accepted` | The app invoked the operation. No snapshot fields. | 0 |
| `unchanged` | The requested state was already present. No snapshot fields. | 0 |
| `denied` | The switch is off, the user chose Cancel, or the grant was revoked before work started. | 6 |
| `unavailable` | No running app or socket, the app is quitting or modal, the state cannot be acted on, or a refusal the CLI cannot classify. | 3 |
| `untrusted` | Local verification failed: the CLI could not verify itself or the app. A server-side refusal is not distinguishable and may appear as `unavailable`. | 6 |
| `timeout` | No reply inside the budget. | 9 |
| `busy` | Another request or operation owns the app, or the VPN is connecting or disconnecting. | 1 |
| `failed` | The app tried and did not reach the requested state. | 1 |
| `invalid` | The request was not a known operation. | 1 |

Only `status` carries snapshot fields. `vpn status` sets `vpn`; `remote status`
sets `remote` and `enabled`; `diagnostics run` sets all three. A field that does
not apply is `null`, not absent. A changing operation (`accepted`, `unchanged`,
`busy`, `failed`) leaves all three `null`.

`accepted` means invoked, not finished. The CLI sends one request and does not
retry or poll. A caller may make one optional status check after approval; that
check is a new request and prompts again. `timeout` is uncertain: the app may
have acted or never seen the request. Do not retry automatically.

`diagnostics run` is local and sanitized: VPN state, Remote Access state, and the
enabled flag from state the app already holds. It does not tail logs, run a
command, probe the network, or include a host, account, path, credential, or
caller text.

### JSON shape

`--json` prints one object. The fields are always present; one that does not
apply is `null`.

```console
$ turtlediver vpn status --json
{"enabled":null,"exitCode":0,"ok":true,"outcome":"status","remote":null,"vpn":"connected"}
```

A successful change has no snapshot fields:

```console
$ turtlediver vpn connect --json
{"enabled":null,"exitCode":0,"ok":true,"outcome":"accepted","remote":null,"vpn":null}
```

A failure adds `error` and `code`:

```console
$ turtlediver vpn status --json
{"code":"approval required","enabled":null,"error":"the app did not approve this request","exitCode":6,"ok":false,"outcome":"denied","remote":null,"vpn":null}
```

`error` is a fixed sentence from the CLI, never text from the app. `code` is the
exit-code meaning, such as `approval required` or `timed out`. `exitCode` repeats
the process status. Without `--json`, the same answer is
printed as one line per field: the operation and outcome first, then `vpn`,
`remote`, or `enabled` when there is one, then the failure sentence.

### Modes, consent, and trust

**Settings ▸ Application ▸ Automation** has three modes. **Disabled** is the
default and allows nothing. **Ask every time** is the existing one-shot flow.
**Trusted agent** is a time-limited pairing for one live MCP session.

In **Ask every time**, two independent, session-only switches control that flow:

- **Allow read-only requests**: `vpn status`, `remote status`, `diagnostics run`.
- **Allow connection controls**: `vpn connect`, `vpn disconnect`, `remote enable`,
  `remote disable`.

The control switch does not enable reads. Both start off, reset when the mode
changes, and reset when the app quits. Nothing is stored in preferences.

The app listens on `~/Library/Application Support/TurtleDiver/app-control.sock`
(mode `0600`) in every mode. In **Disabled**, every request is `denied`. In
**Trusted agent**, only a paired MCP session can act; CLI and unpaired requests
are `denied`.

In **Ask every time**, every app request, including a read, a no-op, and a known
MCP tool call, needs the existing one-shot confirmation. The alert defaults to
**Cancel** and closes after 30 seconds. An unanswered alert can return `denied`,
`timeout`, or `unavailable`; do not treat it as a guaranteed denial. `remote
enable` also shows the existing Remote Access warning; the app's own checks
still apply.

The app and the CLI must run as the same effective user and carry Apple-anchored
signatures from the same team. The app accepts only the CLI signed as
`turtlediver`; the CLI accepts only the app signed as `com.xvii.kurakura.vpn`.
A missing or invalid signature is a refusal; there is no pid or path fallback.
The CLI cannot identify a server-side refusal precisely: it may appear as
`unavailable`, while `untrusted` means local verification failed.

**Same-user launcher risk:** any process running as you can execute the signed
CLI and connect to the socket. The signature proves which program called, not who
launched it. In Ask every time, approve only requests you expected; choose
**Cancel** for anything else. In Trusted agent, pair only the session you
intended.

App-mediated commands never run `sudo` or read a password. For automation, use
`vpn` and `remote`, not standalone `connect` and `disconnect`: the app owns
elevation and credentials.

### Trusted agent mode

Trusted agent gives one running, signed `turtlediver mcp` process (the bare
command; stdio) one retained, mutually authenticated socket. The pairing belongs
to that process and its stdin. It is not a CLI permission, and it does not cover
Remote Access or diagnostics.

1. In **Settings ▸ Application ▸ Automation**, choose **Trusted agent**, then
   click **Open pairing for 2 minutes**.
2. In that MCP session, call the zero-argument `automation_pair` tool. It returns
   the public fingerprint UUID and the three possible scopes.
3. Compare the returned UUID exactly, character for character, with **Pending
   fingerprint** in the app. Never approve from a chat message, another tool, or
   a copied value.
4. Tick **I compared the exact UUID with the output from my intended session.**
   Choose **Read VPN status**, **Connect VPN**, and **Disconnect VPN**
   individually. No operation is selected by default. Choose how long to trust
   this session: **8 hours**, **24 hours**, **7 days**, **30 days** (default),
   **3 calendar months**, or **6 calendar months** (maximum).
5. Click **Approve this fingerprint…**, then confirm in the Mac alert. Approve
   before the 2-minute window closes. Only a call made while the window is open
   can be approved; a call outside it grants nothing.

The fingerprint is a public comparison value, not a bearer token. It is never
accepted as a tool argument. Your MCP host receives it and may record or forward
it. Compare the raw tool result, not an agent's retelling. If the host cannot
show that result or isolate the intended session, use Ask every time instead.

Only the selected VPN operations skip the per-request automation confirmation.
`vpn_status`, `vpn_connect`, and `vpn_disconnect` are the only pairable
operations. `remote_*`, `diagnostics_run`, and every CLI one-shot are not
covered; in Trusted agent they are refused. System and app prompts, Keychain
prompts, elevation, credentials, and first-time approvals are never bypassed.
`accepted` still means invoked, not complete.

The timer starts at approval and includes sleep. Days are 24-hour periods. For
months, TurtleDiver calculates the interval once from the local date and time.
If the target month lacks that day, it uses the last day of that month.
Activity never renews trust.
Automation shows the duration and estimated expiry. Changing the system clock
does not change the time remaining.

Pair again after expiry, an app or MCP restart, or socket loss. Trust also ends
on revocation, a mode change, or a change to monitored VPN settings. These are
the host, account ID, tunnel mode, slice URLs, askpass requirement, and stoken
paths and bookmarks. Choose **Revoke
trust** in Automation to end access immediately. Ending trust does not
disconnect an existing VPN. There is no auto-reconnect, no silent one-shot
fallback, and no automatic re-pair; reopen the window and call `automation_pair`
again.

The app admits one retained session. Another pairing or request while it is
active gets `busy`; a CLI or unpaired request in Trusted agent gets `denied` (or
`busy` if the retained session owns the server). Trust follows the live MCP
process and its stdin, not an agent name or chat. Every client sharing that
process can use the granted scopes. Use one dedicated MCP server/session for
trusted automation and do not share its stdin. A client restart is a new session
only if it also replaces the MCP process. A host that keeps the same process
alive across chats keeps its authority too.

## MCP server

`turtlediver mcp` serves seven operation tools plus `automation_pair` over local
stdio: one JSON-RPC 2.0 object per line, protocol `2025-06-18`. One process is
one session. It is a mode of the installed CLI, not a separate server or
install, and it binds no network port.

The client must complete `initialize`, then `notifications/initialized`, before
`tools/list` or `tools/call`; otherwise it gets `server not initialized`. Tools
take no arguments. The app applies the same signature, euid, mode, and scope
checks to every call.

Before the first `automation_pair`, the seven operation tools are one-shot
attended requests. They work only in **Ask every time**; in **Disabled** or
**Trusted agent** they are denied, so in Trusted agent call `automation_pair`
first.

| Tool | Kind | What it asks for |
| --- | --- | --- |
| `vpn_connect` | Control | Connect the VPN. |
| `vpn_disconnect` | Control | Disconnect the VPN. |
| `vpn_status` | Read | The VPN state. |
| `remote_enable` | Control | Enable Remote Access. |
| `remote_disable` | Control | Disable Remote Access. |
| `remote_status` | Read | The Remote Access state and the enabled flag. |
| `diagnostics_run` | Read | A sanitized VPN and Remote Access snapshot. |
| `automation_pair` | Pairing | Open the retained channel and return the public fingerprint. |

`automation_pair` takes no arguments. A pending result is a normal tool result
(`isError: false`) whose `structuredContent` has `ok`, `outcome` set to
`pending`, `fingerprint` (UUID string), and `availableScopes` (the three possible names).
It never accepts a fingerprint. The returned scopes are the possible set, not a
grant: the app may authorize only the subset the person checked. A refusal
returns `isError: true` with `outcome`. A second pairing call on a live channel
does not extend or replace its grant.

Once a pending pairing exists, only `vpn_status`, `vpn_connect`, and
`vpn_disconnect` use the retained channel. `remote_*` and `diagnostics_run`
return `unavailable`; they need a new attended session in Ask every time. On a
paired session they are closed failures: `content`, `structuredContent` with
`ok: false` and `outcome` set to `unavailable`, and `isError: true`. A denial
while approval is pending or an operation is outside scope does not revoke an
otherwise healthy connection. A lost connection requires explicit pairing
again. Neither case falls back to a one-shot request.

An operation result has `content`, `structuredContent` (`ok`, `outcome`, `vpn`,
`remote`, `enabled`; null where not applicable), and `isError` (false only for
`status`, `accepted`, `unchanged`). `structuredContent` has no CLI exit fields.
`accepted` means invoked, not finished. Do not poll automatically; one approved
status check is optional.

A malformed line, unknown method, or invalid params is a JSON-RPC error. An
unknown tool returns `content` and `isError: true`, with no `structuredContent`.
Notifications never call the app. A line over 1 MiB is rejected; the server ends
at standard input EOF.

For an isolated signing check, see the runner recipe in
[`Tests/AutomationSmoke/main.swift`](../Tests/AutomationSmoke/main.swift).
It uses temporary test identifiers and a synthetic status reply, not the live
app. It checks mutual signing and wrong-identifier rejection in both directions,
not Settings approval or the end-to-end pairing flow.

## Set up an agent

Install the matching PKG and keep TurtleDiver running. The PKG installs the
signed CLI at `/usr/local/bin/turtlediver`. The DMG alone does not.

In **Settings ▸ Application ▸ Automation**, expand **Connect a local MCP client**.
Choose a client and click **Copy snippet**. TurtleDiver only copies text. You
decide whether to run the command or merge the settings below. The client starts
the server over stdio. Do not add passwords, tokens, or fingerprints.

Use a dedicated private project directory and session. Project scope limits
where the client loads the server. It does not isolate chats or agents that
share one MCP process. They all share its approved operations.

### OpenCode V2

Run this in the dedicated project directory. Omit `--global` to keep the
[local server](https://opencode.ai/docs/mcp-servers#local) in this project.

```sh
opencode mcp add turtlediver -- /usr/local/bin/turtlediver mcp
```

Check registration with `opencode mcp list`. A connection does not grant access.

### Claude Code

Run this in the dedicated project directory. [Local scope](https://code.claude.com/docs/en/mcp#local-scope)
keeps the registration private to you in this project.

```sh
claude mcp add --scope local --transport stdio turtlediver -- /usr/local/bin/turtlediver mcp
```

### Codex

Merge this [stdio configuration](https://developers.openai.com/codex/mcp/#connect-codex-to-an-mcp-server)
into `.codex/config.toml` in a trusted project, not your home directory.
Update an existing `turtlediver` table rather than adding a duplicate.

```toml
[mcp_servers.turtlediver]
command = "/usr/local/bin/turtlediver"
args = ["mcp"]
```

### Check access with VPN status

Automation starts **Disabled**. If you cannot isolate the process or inspect raw
tool results, choose **Ask every time**. Enable **Allow read-only requests**,
call `vpn_status` once, and approve only the expected prompt. You can also check
this mode with `/usr/local/bin/turtlediver vpn status --json`.

For [Trusted agent](#trusted-agent-mode), open the two-minute pairing window.
Call `automation_pair` in the intended session. Compare the exact UUID in the
raw tool result with the pending fingerprint on your Mac. Cancel on a mismatch.
Start with **Read VPN status** only and the shortest duration. After approval,
call `vpn_status` once. No automation prompt should appear. Pair again after
expiry, revocation, socket loss, or an app or MCP process restart. To switch
back to Ask after a pairing attempt, start a fresh MCP process.

## `connect` is foreground, and that is the design

`connect` here is the standalone command. The app-mediated `vpn connect` is
different: it returns `accepted` and the app owns the work. The rest of this
section is about standalone `connect`.

`connect` blocks. Ctrl-C ends the tunnel. It does not background itself, and it
does not write a daemon.

This falls straight out of the agent: the tunnel's life is tied to the agent's
standard input, and the CLI is what holds that pipe. If `connect` forked and
returned, the pipe would close and the tunnel would end the instant the command
looked like it had worked. Backgrounding *is* the thing that would break it.

The consequence is real: a phone or another machine cannot drive this over ssh
and expect the tunnel to survive the session. That is a later decision, not an
accident — see "What this does not do".

The other half of that decision is what `disconnect` is for. It is **not** how a
foreground `connect` is ended: that is ended by stopping it — Ctrl-C, or `kill`
on the pid `status --json` reports. The pipe closes, the agent reads end of input
and tears the tunnel down itself, so no orphan `openconnect` is left running as
root and no password is needed. `disconnect` is for the tunnel whose driver is
already gone — the app was closed, the shell was lost, the pid file outlived the
process — and for a caller that wants to be sure nothing is up. It signals
`openconnect` by pid, and it is idempotent either way.

### Elevation

This section applies to standalone `connect` and `disconnect`. The app-mediated
commands never take this path; see Modes, consent, and trust above.

The agent runs `openconnect` as root, so `sudo` must have a warm timestamp by
the time the agent is launched. By default the CLI gets one the way it always
has, without ever storing an administrator password or requiring one:

* With a terminal, `connect` runs `sudo -v` first. `sudo` prompts on `/dev/tty`
  even though its standard input is `/dev/null`, so the person sees the prompt
  and Touch ID works. Every later `sudo` is a direct child of the CLI, so the
  timestamp belongs to the CLI's process and the `sudo -n` that follows finds
  it warm.
* Without a terminal (a script, a pipe, a daemon), `connect` runs `sudo -n -v`
  and, if that fails, exits 6. It never guesses a password and it never raises a
  dialog nothing can answer. The caller's remedy is to warm `sudo` itself.

That default is right for a person and wrong for an unattended caller. An
unattended caller has no terminal to prompt on, and it cannot warm `sudo` in a
shell of its own either: sudo keys its timestamp to the *parent process* when
there is no terminal (`docs/ELEVATION.md` §1a), so a warm timestamp in another
shell does not transfer. Such a caller is left with no way in — but it is
exactly the caller that may already hold the password.

`--sudo-password SOURCE` on `connect` and `disconnect` is that door, and the
only one:

| Source | What it is | Who it is for |
| --- | --- | --- |
| `keychain` | the administrator password the app already stores under its own service | an unattended script that should not handle the password at all — it never enters the script's context |
| `stdin` | one line on the CLI's **own** standard input | a script, or a person with the password in a variable |

With no `--sudo-password` nothing changes: not one of the rules below applies,
and the two behaviours above are what happens. A source that is *named* and does
not deliver is refused — `keychain` with no stored item and `stdin` with no line
exit 3 and 2 respectively — and never quietly replaced by the other door. A
caller that asked for `stdin` and got a Touch ID dialog hangs; a caller that
asked for the Keychain and got a prompt fails somewhere it cannot see.

A handed-over password has to reach this machine's `sudo`, and there is more than
one door it can use. The machine picks, not the CLI, and the two doors are the
two answers the app's own `ElevationPolicy` already reads out of the PAM stack.

Where `/etc/pam.d/sudo` does **not** reach `pam_tid`, `sudo -S` reads the pipe and
the source works as described above: one `sudo -S -v` child, the password written
to its standard input and let go.

Where Touch ID for `sudo` *is* enabled, `/etc/pam.d/sudo` includes `sudo_local`
and its `auth sufficient pam_tid.so` answers before the module that would read a
pipe — `sudo -S` raises its own dialog with the pipe still full. But `pam_tid`
also stands that dialog **down in askpass mode**: its own strings say so
(`askpass-enabled`, `sudo askpass mode, not showing UI`), and it was measured on
a Mac with the stock stack. Askpass is a door this tool can open by itself, so on
such a machine `--sudo-password keychain` goes through `sudo -A` and the helper
"Unattended connects" describes: `sudo` starts `turtlediver-askpass`, which reads
the item and prints it, and no dialog appears at all. `ElevationRoute.delivery`
is where that decision lives, and it is a decision about *delivery*, not about
which password the caller named.

Two combinations still cannot be delivered, and both are refused before anything
is started rather than left to fail in a way the caller cannot see:

* **`--sudo-password stdin` on a `pam_tid` machine — exit 6.** Askpass is the
  only door there, and askpass runs a *program*: there is no helper that prints a
  pipe, so this source cannot deliver, and it is not quietly replaced by the
  dialog it was chosen to avoid. The message names the source that does work:

  ```console
  $ read -rs pw; printf '%s\n' "$pw" | turtlediver connect --sudo-password stdin
  pam_tid answers sudo on this Mac, so a password piped to standard input is never
    read; nothing was started. --sudo-password keychain is the source that works
    here — sudo's askpass helper prints the stored password — or run the same
    command without the option and answer the prompt.
  $ echo $?
  6
  ```

* **`--sudo-password keychain` with the helper not installed — exit 7.**
  `missingTool`, naming the path that was looked for. This is the one thing the
  keychain source needs and the one thing installing this tool provides:

  ```console
  $ turtlediver connect --sudo-password keychain
  pam_tid answers sudo on this Mac, so a password can only arrive through sudo's
    askpass helper, which is not installed at /usr/local/bin/turtlediver-askpass;
    nothing was started. Install the command line tool that carries it (the .pkg
    installs both), or run the same command without the option and answer the
    prompt.
  $ echo $?
  7
  ```

Both answers come back in milliseconds, with nothing read and nothing run.
Neither is the option silently ignored, and neither door is quietly taken in
place of the one the caller named: either would leave the caller believing
something happened that did not.

The password is not remembered between commands. `disconnect` needs its own
`--sudo-password` if it needs one at all, and where this machine reads a pipe a
supplied one picks that pipe over the dialog the machine would otherwise prefer,
so a scripted session authenticates the same way at both ends.

`keychain` needs the app to have been given the password once — the stored item
lives in **Settings ▸ Advanced**. A Mac that answers `sudo` with Touch ID may
never have stored one, which is why a missing item is a named failure and not a
silent fallback to a prompt.

#### Unattended connects

This is the standalone path. Do not use it to give an agent connection control;
use `vpn connect` for that. The routes below exist for a person or a script that
must start a standalone tunnel with nobody at the machine.

A connect with nobody at the machine has to get past two doors, and only one of
them is the password:

1. **`sudo` has to be authenticated** before the agent is launched, because the
   launch is `sudo -n` and its timestamp belongs to this process. With no
   terminal and no readable pipe, nothing can do that.
2. **The two VPN credentials are read from the Keychain**, and the first read of
   each item may raise a consent dialog. See "The VPN credentials, from the
   Keychain" below for what makes those durable.

**Past the first door, with the password handed over: sudo's askpass helper.**
This is the route that needs no change to the machine at all — only the helper,
which is this same binary installed a second time under a second name:

```
/usr/local/bin/turtlediver          the CLI
/usr/local/bin/turtlediver-askpass  the same binary, as sudo -A runs it
```

`publish.sh` installs the CLI and a symlink beside it. At launch, the CLI sets
`SUDO_ASKPASS=/usr/local/bin/turtlediver-askpass` in that child's environment
and runs `sudo -A -v`. `sudo` starts the helper **as this user** and reads the
password from the helper's standard output. The helper itself is recognised by
the name it was invoked under — `argv[0]`, which the kernel keeps even when the
path is a link — and by nothing else: not an argument, not an environment
variable. Which program is handed the administrator password is not a choice a
caller gets to make, and no environment variable can redirect it.

The helper takes no arguments, ignores any it is given (`sudo` passes its prompt
as one), and does exactly one thing: print the stored administrator password on
standard output, followed by a newline, and nothing else. That output *is* the
password `sudo` reads, so a progress line or a JSON document there would become
part of the password. Its failures go to standard error with a nonzero status,
which `sudo` turns into its own sentence and a failed authentication.

Why the helper is this binary rather than a shell script or `/usr/bin/security`:

* The Keychain item's access control is granted per *program*. A dedicated
  helper makes that grant a named, revocable thing — **Keychain Access** ▸ the
  item ▸ **Access Control** — instead of "whatever ran a script".
* `/usr/bin/security` is a general-purpose dispenser: anything that can run as
  this user can call it and ask for the item. This program prints the
  administrator password for exactly one reason and does nothing else.

```sh
nohup turtlediver connect --sudo-password keychain </dev/null >~/turtlediver.log 2>&1 &
sleep 20; turtlediver status --json | jq -r .connected
```

```console
$ turtlediver connect --sudo-password keychain
sudo: authenticating through sudo's askpass helper (turtlediver-askpass), which
  prints the stored administrator password; pam_tid stands its own dialog down in
  askpass mode, so there is no Touch ID prompt and nothing to type. macOS may ask
  once, the first time that helper reads the item.
connected: openconnect pid 51043 — press Ctrl-C to end the tunnel
```

That first run with nobody watching works only if the Keychain consents have
already been answered — including the one for the administrator password, which
the *helper* raises, not the CLI, and which is why the note says it before the
wait. Run it once in a terminal and click **Always Allow** on each item; a
later run needs nobody. (On a development build there is no stable signature to
grant, so each rebuild asks again: install it, or accept the prompts.)

The exposure is stated rather than papered over: with that grant in place,
**any process running as this user that can exec the helper can obtain the
administrator password.** That is the same exposure as `--sudo-password
keychain` where a pipe is read, and smaller than the sudoers rule below, which
hands out passwordless root to any local process. The option stays opt-in: a
caller that never passes `--sudo-password` is not affected by any of this, and
the helper is never run on its own initiative.

**Past the first door without storing anything: exempt the agent command.** A
documented operator escape hatch, not the product answer — it is a
passwordless-root primitive, and the CLI neither installs it nor recommends it.
Write `/etc/sudoers.d/turtlediver` (with `sudo visudo -f`, which refuses to save
a broken file):

```
Defaults!/usr/local/libexec/turtlediver-agent !authenticate
```

That is the path the app installs the agent at, root-owned, so the rule names the
thing that actually runs rather than a shell. With it in place,
`sudo -n /usr/local/libexec/turtlediver-agent …` runs with no authentication at
all — no dialog, no timestamp, no password — and `connect` needs no
`--sudo-password`:

```sh
nohup turtlediver connect </dev/null >~/turtlediver.log 2>&1 &
```

The CLI asks one question before it decides anything,
`sudo -n -l /usr/local/libexec/turtlediver-agent`, which is a request for policy
and not an attempt to authenticate: `-n` turns "a password would be required"
into a failure instead of a prompt, so the question is safe to ask with nobody
watching. Exit 0 — with the command named in the answer, so a `sudo` that exits 0
for some other reason cannot be read as permission — means the launch will
authenticate nothing, and then:

* the refresh is skipped: there is nothing to warm, so no dialog is raised and no
  terminal is needed;
* a `--sudo-password` the caller offered is **not read**, and the CLI says so. A
  door nobody has to open should not raise a Keychain dialog on the way past;
* the refusal described above does not apply, because it is only true of a launch
  that has to authenticate.

Every other answer is treated as the ordinary case and `sudo` is refreshed as
usual. The conservative direction is deliberate: an unnecessary refresh costs a
prompt, and a skipped refresh costs a failed launch after the caller was told
nothing was needed.

```console
$ turtlediver connect --sudo-password keychain
sudo -n -l: the agent command needs no authentication on this machine, so sudo
  is not refreshed and no prompt or dialog can appear.
nothing to warm: the administrator password that was supplied was not read.
connected: openconnect pid 51043 — press Ctrl-C to end the tunnel
```

The cost is worth stating plainly: with that rule in place, **anything running as
this user can start a root tunnel without authenticating**. That is what
"unattended" means. Scope the rule to one user (`Defaults:someone!…`) or drop
the file to undo it.

**Past the first door, the worst trade: take Touch ID out of `sudo`
machine-wide.** Comment the line out of `/etc/pam.d/sudo_local`, the file macOS
provides for local edits, and keep `--sudo-password` as the connect's credential:

```sh
read -rs pw; printf '%s\n' "$pw" | turtlediver connect --sudo-password stdin
```

This is the strategy the app's own `ElevationPolicy` calls `.storedPassword`, and
the one `docs/ELEVATION.md` describes as the only way to elevate with nobody at
the keyboard. Its cost is the whole machine: Touch ID stops being used for `sudo`
at all, including the app's own connects, until the line comes back.

A sudoers rule for the *app* is not an option, and not an oversight: the app's
plan runs several different `sudo` commands from one generated script (`sudo -v`,
the `/etc/hosts` cleanup, the launch), so no single command can be named — only
`/bin/sh`, which would exempt everything. Unattended connects are a CLI property
because the CLI runs exactly one thing as root.

#### What happens to the password

One value in this tool may never be seen by anyone, so the rules are stated
rather than implied, and tested in `CLISudoPasswordTests`:

1. **Never in `argv`.** Any process of this user can read the argument list of
   any other, and `pgrep -f` and crash reports copy it elsewhere. The option
   takes a *source*, never a password.
2. **Never in the environment.** `ps -E` shows it, and every child inherits it.
3. **Into one short-lived child, never a long-lived one.** On a machine that
   reads a pipe, the refresh is `sudo -S -v` run as a *direct child of the CLI*,
   and the password is written to that child's pipe and let go. On a machine
   whose `pam_tid` answers first, the password never enters this process at all:
   `sudo -A` starts the helper, the helper reads the item and prints it, and the
   only thing the CLI contributes is the helper's **path** in `SUDO_ASKPASS`.
   The agent's own launch stays `sudo -n` either way, unchanged: the agent's
   standard input carries the tunnel's three credential lines, and an `-S` there
   would eat the PIN as its own password — the trap `OpenConnectLaunch`
   documents at length.
4. **Never printed.** Not in `--json`, not in a note, not in `details`, not in a
   Keychain-read announcement. The announcement says which door was used, and on
   the askpass route the CLI cannot print the password even by mistake, because
   it never holds it. The one place in the program that writes a password
   anywhere is `AskpassHelper.run`, whose standard output `sudo` reads *as* the
   password.

`--sudo-password stdin` is safe precisely because this CLI reads nothing else
from its own standard input (`isatty` is the only thing it ever asks of it):

```sh
read -rs pw; printf '%s\n' "$pw" | turtlediver connect --sudo-password stdin
```

For an unattended standalone `connect`, prefer `keychain`: the password stays
where macOS already guards it, behind the app's own item, and never passes
through a script's hands. An agent that needs connection control should use
`vpn connect` instead: the app owns the credentials and the elevation, and the
request carries neither.

## The VPN credentials, from the Keychain

This section applies to standalone `connect`. App-mediated `vpn connect` never
reads these items. The app does, under its own Keychain access, and the request
carries no credential.

The VPN account password and passcode *are* read from the Keychain, under the
app's own service, and the first read may prompt:

> `turtlediver` wants to use your confidential information stored in
> `com.xvii.kurakura.vpn` in your keychain.

This is macOS's own gate, and it is the correct place for it: the alternative is
a second copy of the password on disk. Clicking **Always Allow** makes it
once-per-binary.

There are two of these on a `connect` — the account password, and the passcode
half of the PIN — because the app keeps them in two items. One dialog per item
is macOS's rule, not this tool's.

A third item, the administrator password, is the one most routes never touch: not
a `connect` without `--sudo-password`, and not a machine that exempts the agent
command, where a password that was handed over is deliberately not read. On the
askpass route it is read — but not by this process, and the dialog belongs to the
*helper*. macOS names the program rather than the link it was invoked through, so
that dialog reads `turtlediver`, not `turtlediver-askpass`:

> `turtlediver` wants to use your confidential information stored in
> `com.xvii.kurakura.vpn` in your keychain.

**Always Allow** is the click to make either way. The grant is recorded against
the helper, and **Keychain Access** ▸ the item ▸ **Access Control** is where to
see it, or take it back.

The prompt returning on *every* run is usually the binary rather than the item. A
`swift build` product is ad-hoc signed, and its identifier is derived from the
`cdhash`, so the CLI is a different program to the Keychain after every rebuild
and no **Always Allow** can ever stick:

```console
$ codesign -dvv .build/debug/turtlediver 2>&1 | grep -E 'Identifier|Signature'
Identifier=turtlediver-<hash of this build>
Signature=adhoc
```

The binary `publish.sh` installs is signed with a stable identifier and the app's
team, so there one **Always Allow** covers every later run. That matters for a
standalone `connect` with nobody at the machine. For connection control, use
`vpn connect` instead.

## What it reads, and what it will not write

The standalone commands read, and do not write:

* `~/Library/Application Support/TurtleDiver/Profiles/*.conf` — profiles.
* `~/Library/Application Support/TurtleDiver/RuleSets/` — cached rule sets.
* `~/Library/Application Support/TurtleDiver/run/openconnect.pid` — the tunnel.
* `~/Library/Preferences/com.xvii.kurakura.vpn.plist` — host, account, whether
  tunnelling is on, and the slice URLs.

It deliberately does not use `ProfileManager`, even though it is public: that
initialiser *writes* a default profile to disk when the active name is missing,
and a read command that creates files is a bug waiting to be reported. The CLI
reads the directory itself.

Settings are not written. `turtlediver connect` uses the host and account the app
already has; it does not have its own configuration and does not edit the app's.
`vpn connect` does not edit it either: it asks the app to connect with the
settings the app already has. A second configuration format is the thing that
makes two front doors into two products.

## What this does not do

* **No background mode for standalone `connect`.** See above. `vpn connect` is
  asynchronous, but the app owns the work; it does not turn the CLI into a
  daemon.
* **No administrator password storage.** The CLI never stores one and never
  requires one. `--sudo-password` can *hand* it one for a single run, and the
  value is dropped after the one `sudo -S -v` that spends it. See Elevation.
* **No `--json` on the connect *stream*.** `--json` prints one line when the
  tunnel is up; the tunnel's own output goes to stderr. A stream of JSON events
  is a bigger interface than anyone has asked for yet.
* **No bound on a Keychain read.** `--timeout` covers the wait for the tunnel to
  come up, and nothing else. A credential read — or, on the askpass route, the
  helper's read of the administrator password — waits at a consent dialog until
  somebody answers it, and a caller with nobody at the machine should have the
  grants in place first (see Unattended connects) rather than find this out by
  watching a `connect` sit there.

## Installing it

`publish.sh` builds the `turtlediver` product (target `TurtleDiverCLI`) with the
agent, signs it with the same identity as the app, and stages it at
`/usr/local/bin/turtlediver` in the same installer package as
`/Applications/TurtleDiver.app` and `/usr/local/libexec/turtlediver-agent`.
`verify_pkg` refuses a package that does not carry the CLI — or carries one that
is not signed as `turtlediver`, or will not run — the same way it refuses one
that does not carry the agent: the command is part of what "installed" means.
The build step signs the CLI with the app's identity and fails if the team is not
`TEAM_ID`. The disk image does not carry it, the same as the agent.

The app and the CLI must be signed by the same team, each under its exact
identifier. `publish.sh` produces both from one package and verifies the team
and identifier. A mismatch prevents the request from reaching the app's managers.
The check is on the signature, not on a build number, so install the pair from
the matching `.pkg` to keep them in step. A raw `swift build` debug binary is
ad-hoc signed and has no team, so it cannot be used for app-mediated commands;
use the installed `/usr/local/bin/turtlediver`.

`/usr/local/bin` is the standard place for a package to put a command, and it is
on the default `PATH` of both `zsh` and `bash`. A CLI whose first instruction is
"add this directory to your `PATH`" is a CLI most people will not use.

This document describes the interface in the current source. It is not a release
announcement, and it does not promise that a shipped build contains it. The
matching `.pkg` is the unit: a CLI installed without that app is not this
feature.

## Checking it by hand

```sh
# Standalone: these work with the app closed.
turtlediver version
turtlediver status --json
turtlediver rules explain github.com
turtlediver profile validate

turtlediver connect          # Ctrl-C to end the tunnel

# App-mediated: the app must be running, and the matching Automation switch on.
turtlediver vpn status --json
turtlediver remote status --json
turtlediver diagnostics run --json
turtlediver vpn connect --json      # approved once; one status check is optional

# An unattended standalone connect: no terminal, no dialog, the password from
# the app's own item.
turtlediver connect --sudo-password keychain

# A script holding the password in a variable.
read -rs pw; printf '%s\n' "$pw" | turtlediver connect --sudo-password stdin
```

`rules explain` uses the cached rule sets; a set that has never been downloaded
is reported as unresolved rather than silently matching nothing. Downloading
rule sets is the app's job, and a CLI that reaches the network to answer a
question is a surprise.

It also answers from the **saved** profile. While the VPN tunnel is connected
the app overlays `DIRECT` rules for the vpn-slice targets in memory only (see
docs/PROFILES.md), and the CLI does not see that runtime overlay: a host the
app would route DIRECT through the split tunnel can be explained as going to a
proxy while the tunnel is up.
