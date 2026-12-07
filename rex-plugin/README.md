# Rex Glance for Rex 1.0.1

Build and register the macOS app from the repository root.

```sh
./scripts/package-app.sh --install-cli
open "dist/Rex Glance.app"
mkdir -p ~/.config/rex
cp rex-plugin/glance.lua ~/.config/rex/glance.lua
```

Add this to `~/.config/rex/init.lua`.

```lua
local glance = require("glance")
glance.setup({
  key = "cmd+g",
  diff_key = "shift+cmd+g",
  inbox_key = "ctrl+cmd+g",
})
```

Run `rex config reload` to load the bindings. Press **Cmd+G** in a terminal pane to inspect files detected in its output, or
**Shift+Cmd+G** to start in diff mode. Both bindings invoke **Rex Glance: Inspect
Focused Pane**, which is also available in Rex's command palette.
On the Mac running Glance, press **Ctrl+Cmd+G** or choose **Rex Glance: Open
Review Inbox** to open the next waiting agent.

Rex actions running on the Mac try the local socket through
`~/.local/bin/glance`, including when the focused pane is on a remote host.
When the CLI or socket is unavailable, `rex open` sends the URL to the Rex
client. Command-line actions route through the client that owns the pane.
With one session on the server, `rex do glance_open` uses its focused pane.
With multiple sessions, pass `-s SESSION` or `-b BLOCK`.

Set `glance_bin` or `rex_bin` in `setup` if your binaries are elsewhere. Set
`key = false`, `diff_key = false`, or `inbox_key = false` to omit an individual binding. If you load the
plugin on a standalone remote Rex server, set `server = "my-host"` to the address
or host label resolvable by Rex Glance on your Mac, and copy the Lua module and
configuration to that server.

From an SSH shell, you can also send an explicit location to your Mac through
Rex.

```sh
rex open "$(glance url 'src/main.rs:42:8' --server my-host)"
```
