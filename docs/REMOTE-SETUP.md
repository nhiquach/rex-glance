# Remote Server Setup (SSH, Tailscale & Rex Remote Control)

Rex Glance runs natively on your Mac while inspecting code, diffs, and screenshots living on remote Linux or macOS machines.

---

## How Remote Inspection Works

When you press **`Cmd+G`** in a Rex pane attached to a remote server:

1. **Fast local summon:** The Rex Lua plugin on your Mac invokes `~/.local/bin/glance` directly over the local Unix socket (`~/Library/Caches/RexGlance/hud.sock`) with the remote `--server`, `--session`, and `--block`.
2. **Pane context:** Rex Glance queries the remote Rex block for terminal output and working directory (`rex capture` / `rex block call`).
3. **Multiplexed SSH transport (primary):** `SSHControlMasterAdapter` fetches files and `git diff` over a persistent SSH `ControlMaster` socket stored at `~/Library/Caches/RexGlance/ssh-%C`, keeping repeat inspections around ~100–150 ms.
4. **Rex transport (fallback):** If direct SSH isn't reachable for a host alias, `RexTransportAdapter` automatically falls back to `rex -S <host> cp` and `rex block call`.
5. **Steering injection:** Submitting notes (`Cmd+Return`) sends formatted feedback directly back into the originating remote Rex pane via `rex send` (or copies to your clipboard if `--clipboard` is used).

---

## 1. SSH & Tailscale Configuration (Recommended)

Rex Glance resolves the `--server` host label using your normal Mac `~/.ssh/config` and Tailscale MagicDNS hostnames.

Ensure passwordless SSH works from your Mac to the remote host name used by Rex:

```bash
ssh my-devbox true
```

Add clean `Host` entries in `~/.ssh/config` if your Rex server label differs from the IP or Tailscale name:

```sshconfig
Host my-devbox
  HostName my-devbox.tail12345.ts.net
  User ubuntu
  IdentityFile ~/.ssh/id_ed25519
  ServerAliveInterval 30
  ServerAliveCountMax 3
```

> **Tip:** Rex Glance manages its own `ControlMaster` sockets under `~/Library/Caches/RexGlance/ssh-%C`, so you don't need global `ControlMaster` settings in `~/.ssh/config` — though using SSH key authentication (or `ssh-agent` / Tailscale SSH) is essential so background fetches never hang waiting for a passphrase prompt.

---

## 2. Using Rex Remote Control (`rex -S`)

When connecting to a remote Rex server from the Rex macOS app (via `rex hosts` / `rex -S <host>`):

- You only need `Rex Glance.app`, `glance`, and `~/.config/rex/glance.lua` installed **on your Mac**.
- Pressing **`Cmd+G`** or **`Shift+Cmd+G`** inside a remote tab automatically passes the remote server name (`ctx.server`) to Rex Glance on your Mac.

### Optional: Invoking from a Standalone Remote Rex Server

If you also run Rex actions directly on the remote machine (`rex -S my-devbox do glance_open` or keybindings configured on a standalone remote Rex server):

1. Copy `rex-plugin/glance.lua` to `~/.config/rex/glance.lua` on the remote host.
2. Add the plugin to the remote `~/.config/rex/init.lua` with `server` set to the SSH/Rex hostname resolvable from your Mac:
   ```lua
   local glance = require("glance")
   glance.setup({
     server = "my-devbox",
     key = "cmd+g",
     diff_key = "shift+cmd+g",
   })
   ```
3. Reload with `rex config reload`. When `glance` isn't installed on the remote Linux host, the plugin automatically routes `glance://open?...` back to your Mac Rex client via `rex open`.

### Optional: Opening Explicit Remote Paths from an SSH Shell

You can also open any remote file directly from a shell inside Rex:

```bash
# From your Mac targeting a remote host
glance open src/main.rs:42:8 --server my-devbox

# From a remote shell routed back to your Mac via `rex open`
rex open "glance://open?server=my-devbox&path=/path/to/repo/src/main.rs&line=42&col=8"
```

---

## Remote-Initiated Reviews (`glance-remote` + Socket Forwarding)

Start Rex Glance on your Mac, then run the tunnel helper there from this repository:

```bash
./scripts/glance-tunnel.sh my-devbox --install-remote
```

The helper prefers Rex 1.0.1's `rex forward new -R` when available. Use `--mode ssh` to force OpenSSH reverse socket forwarding. The SSH server must allow reverse Unix socket forwarding. In SSH mode, the helper probes and removes any stale remote socket left behind by an earlier session before re-binding (if you manage your own `ssh -R` tunnels, enable `StreamLocalBindUnlink yes` in the remote `sshd_config`). Keep the helper running while the remote agent uses it. Installation uses SSH to put the Python 3.8+ CLI in `~/.local/bin` on the remote host. Add that directory to the remote `PATH` if needed.

In the remote shell, set `GLANCE_SERVER` to a host alias your Mac can use to fetch the remote files, then run these commands from the repo:

```bash
export GLANCE_SERVER=my-devbox
glance-remote ping
glance-remote open src/app.ts:42:8
glance-remote review src/app.ts --question "Ready to merge?" --wait --json
glance-remote inbox
```

The blocking review prints the decision and notes as JSON when the reviewer responds or the review expires. Check the JSON `decision` field even when the command exits successfully. Add `--timeout SECONDS` to set the review deadline. If you forward a custom `--remote-socket`, use the `GLANCE_SOCKET` export printed by the helper.

---

## 3. Troubleshooting

| Symptom | Check & Fix |
| --- | --- |
| **HUD opens slowly (>1s) on remote files** | Test `ssh -o BatchMode=yes my-devbox true` on your Mac. If it prompts for a password or fails, fix your SSH key / Tailscale SSH so Rex Glance uses the fast `SSHControlMasterAdapter` instead of falling back to `rex cp`. |
| **Remote file not found / wrong directory** | Ensure the remote host's shell is inside the repo directory or pass `--pwd /remote/repo` explicitly. Check `glance status` on your Mac to inspect recent target diagnostics. |
| **Stale SSH ControlMaster socket** | Remove cached control sockets on your Mac: `rm -f ~/Library/Caches/RexGlance/ssh-*` |
| **HUD doesn't appear from `rex open`** | Verify `Rex Glance.app` is registered for `glance://` URLs: `open "glance://open?mode=auto"` or re-run `./scripts/package-app.sh` / `install.sh`. |
| **Large image or binary rejected** | Adjust the max binary asset size limit in the **Rex Glance** menu-bar Preferences. |
| **Daemon health check** | Run `glance ping` (expects `< 5 ms`) and `glance status` on your Mac. |
