# vis-lazygit

Lazygit integration for [vis](https://github.com/martanne/vis), modeled on LazyVim's `Snacks.lazygit`. It syncs your active vis theme into lazygit, detects the git root of the current file, opens files back in your running vis instance when you press `e` and reloads unmodified open buffers that changed on disk.

On patched vis with `win:text_pos` from [martanne/vis#1462](https://github.com/martanne/vis/pull/1462) and the bundled C helper built, lazygit floats in a centered rounded window over your buffer and stays warm when hidden:

![vis-lazygit floating over vis with the win:text_pos patch](screenshots/with-patch.png)

On stock vis, lazygit runs in a `tmux display-popup` when inside tmux or fullscreen via `:!`, with the same theme sync, edit-back handoff and buffer reload:

![vis-lazygit running fullscreen on stock vis without the patch](screenshots/without-patch.png)

**Install.** Needs `vis` built with Lua 5.3 or later, `git` and `lazygit` in `PATH`. For the in-editor floating window on patched vis, you also need a C compiler and `libvterm` headers.

Clone into your vis plugins folder and build the optional float helper if you run patched vis:

```sh
git clone https://github.com/w0x7y/vis-lazygit ~/.config/vis/plugins/vis-lazygit
make -C ~/.config/vis/plugins/vis-lazygit
```

Skip `make` on stock vis. Then add one line to `visrc.lua` after `require("vis")`:

```lua
require("plugins/vis-lazygit")
```

With [vis-plug](https://github.com/erf/vis-plug):

```lua
{ "w0x7y/vis-lazygit" },
```

After `:plug-install`, build the float helper once on patched vis:

```sh
make -C "${VIS_PLUG_HOME:-${XDG_CACHE_HOME:-$HOME/.cache}/vis-plug}/plugins/vis-lazygit"
```

**Keymaps and commands.** Default mappings use `<Space>g` as the leader prefix:

- `<Space>gg` or `:lazygit` opens lazygit at the git root of the current file.
- `<Space>gG` or `:lazygit-cwd` opens lazygit in the current working directory.
- `<Space>gf` or `:lazygit-file` opens the current file's commit history, or the selected lines' history with `--line-range` in visual mode.
- `<Space>gb` or `:lazygit-blame` jumps to the commit that changed the cursor line.
- `<Space>gl` or `:lazygit-log` opens the commit log view.
- `<C-g>` while the float is open hides lazygit without quitting it so `<Space>gg` reopens the warm session right away.
- `e` inside lazygit opens the selected file and line in the running vis instance instead of nesting another editor.

**Configuration.** Every option is optional and has defaults tuned for `vis-lazygit`:

```lua
local lg = require("plugins/vis-lazygit")
lg.mode = "auto"      -- "auto", "float", "tmux" or "fullscreen"
lg.width = 0.88       -- float or tmux popup width fraction
lg.height = 0.84      -- float or tmux popup height fraction
lg.border = "rounded" -- "rounded", "single" or "none"
lg.theme = true       -- generate a theme override from vis.lexers
lg.edit_back = true   -- wire os.edit and os.editAtLine back to vis
lg.reload = true      -- reload unmodified open buffers changed on disk
lg.keep_alive = true  -- keep the float process warm when hidden or editing
lg.hide_key = "<C-g>" -- key to hide the float without quitting lazygit
lg.tmux_popup = true  -- use tmux display-popup on stock vis inside tmux
lg.styles = {}        -- override bg, fg, border, title, active_border, selected, unstaged, staged
```

**Process cleanup.** `vis-lazygit-pty` spawns lazygit in its own PTY process group and uses `PR_SET_PDEATHSIG` on Linux plus stdin EOF detection. Quitting vis or hard-killing it terminates both the helper and lazygit right away and removes the temporary config directory.

**Layout.**

```text
init.lua          vis plugin: float renderer, stock launchers, theme sync and buffer reload
pty.c             small openpty + libvterm helper streamed through vis:communicate
Makefile          builds vis-lazygit-pty and runs the test suite
test/test.sh      helper, Lua and live vis PTY tests
screenshots/      screenshots for patched and stock vis
```

**Limits.** `vis` does not expose mouse events to Lua, so the `win:text_pos` float is keyboard only. `win:text_pos` clips at each window boundary, so the float renders inside the focused window rather than across split separators. On stock vis outside tmux, lazygit takes over the full terminal and restarts on each launch.

Run `make test` to execute the unit, helper and live `vis` PTY test suite.

License: [MIT](./LICENSE)
