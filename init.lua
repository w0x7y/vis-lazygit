-- vis-lazygit: Lazygit inside vis, modeled on LazyVim's Snacks.lazygit.
-- On patched vis (win:text_pos from martanne/vis#1462) with vis-lazygit-pty built,
-- lazygit floats in a centered rounded window over your buffer and stays warm on toggle.
-- On stock vis, it runs inside tmux display-popup when in tmux or fullscreen via :!.

local source_dir = debug.getinfo(1, "S").source:sub(2):match("(.*/)") or "./"
local ui = vis.ui

local M = {}

M.cmd = "lazygit"
M.helper = source_dir .. "vis-lazygit-pty"
M.mode = "auto" -- "auto", "float", "tmux", "fullscreen"
M.width = 0.88
M.height = 0.84
M.border = "rounded" -- "rounded", "single", "none"
M.theme = true
M.edit_back = true
M.reload = true
M.keep_alive = true
M.hide_key = "<C-g>"
M.tmux_popup = true
M.styles = {} -- overrides: bg, fg, border, title, active_border, selected, unstaged, staged

local STYLE = ui.style_push and ui:style_push() or 60

local BORDERS = {
  rounded = { tl = "╭", tr = "╮", bl = "╰", br = "╯", h = "─", v = "│" },
  single = { tl = "┌", tr = "┐", bl = "└", br = "┘", h = "─", v = "│" },
}

-- Special and control keys bound in vis INSERT/READLINE/BASIC modes,
-- mapped to the raw terminal byte sequences lazygit expects.
local SPECIAL_KEYS = {
  ["<Escape>"] = "\27",
  ["<Enter>"] = "\r",
  ["<Tab>"] = "\t",
  ["<S-Tab>"] = "\27[Z",
  ["<Backspace>"] = "\127",
  ["<Delete>"] = "\27[3~",
  ["<Insert>"] = "\27[2~",
  ["<Up>"] = "\27[A",
  ["<Down>"] = "\27[B",
  ["<Right>"] = "\27[C",
  ["<Left>"] = "\27[D",
  ["<S-Up>"] = "\27[1;2A",
  ["<S-Down>"] = "\27[1;2B",
  ["<S-Right>"] = "\27[1;2C",
  ["<S-Left>"] = "\27[1;2D",
  ["<Home>"] = "\27[H",
  ["<End>"] = "\27[F",
  ["<PageUp>"] = "\27[5~",
  ["<PageDown>"] = "\27[6~",
  ["<S-PageUp>"] = "\27[5;2~",
  ["<S-PageDown>"] = "\27[6;2~",
  ["<F1>"] = "\27OP",
  ["<F2>"] = "\27OQ",
  ["<F3>"] = "\27OR",
  ["<F4>"] = "\27OS",
  ["<F5>"] = "\27[15~",
  ["<F6>"] = "\27[17~",
  ["<F7>"] = "\27[18~",
  ["<F8>"] = "\27[19~",
  ["<F9>"] = "\27[20~",
  ["<F10>"] = "\27[21~",
  ["<F11>"] = "\27[23~",
  ["<F12>"] = "\27[24~",
  ["<C- >"] = "\0",
  ["<C-\\>"] = "\28",
  ["<C-]>"] = "\29",
  ["<C-_>"] = "\31",
}
for b = 1, 26 do
  local ch = string.char(96 + b)
  SPECIAL_KEYS["<C-" .. ch .. ">"] = string.char(b)
end

-- Shell and string helpers ---------------------------------------------------

local function quote(s)
  return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function yaml_str(s)
  return '"' .. tostring(s):gsub("\\", "\\\\"):gsub('"', '\\"') .. '"'
end

local function escape_vis_cmd_path(path)
  return "'" .. tostring(path):gsub("'", "\\'") .. "'"
end

local function to_hex(bytes)
  return (bytes:gsub(".", function(c)
    return string.format("%02x", c:byte())
  end))
end

local function trim(s)
  return s and s:match("^%s*(.-)%s*$") or ""
end

local function is_hex(s)
  return type(s) == "string" and s:match("^#%x%x%x%x%x%x$") ~= nil
end

local function run_capture(cmd)
  local p = io.popen(cmd .. " 2>/dev/null </dev/null")
  if not p then
    return nil, false
  end
  local out = p:read("a") or ""
  local ok = p:close()
  return out, ok == true or ok == 0
end

local function is_executable(bin)
  local ok = os.execute("command -v " .. quote(bin) .. " >/dev/null 2>&1")
  return ok == true or ok == 0
end

local function has_helper()
  local ok = os.execute("test -x " .. quote(M.helper) .. " 2>/dev/null")
  return ok == true or ok == 0
end

local function file_exists(path)
  local f = io.open(path, "r")
  if f then
    f:close()
    return true
  end
  return false
end

local function define_style(win, spec)
  if ui.style_define then
    return ui:style_define(STYLE, spec)
  end
  return win:style_define(STYLE, spec)
end

local function put(win, x, y, text, spec)
  if text == "" then
    return
  end
  define_style(win, spec)
  win:text_pos(STYLE, x, y, text)
end

-- Display-cell length helper (UTF-8 characters; shortcut: counts each codepoint as 1 cell when clipping in Lua, vis handles wide chars on draw)
local function utf8_sub_cells(text, max_cells)
  if max_cells <= 0 then
    return "", 0
  end
  local n = utf8.len(text)
  if not n then
    local s = text:sub(1, max_cells)
    return s, #s
  end
  if n <= max_cells then
    return text, n
  end
  local off = utf8.offset(text, max_cells + 1)
  return text:sub(1, off - 1), max_cells
end

-- Temp directory owned by this vis session -----------------------------------

local tmp_dir

local function ensure_tmp_dir()
  if tmp_dir then
    return tmp_dir
  end
  local out, ok = run_capture('mktemp -d "${TMPDIR:-/tmp}/vis-lazygit.XXXXXX"')
  local dir = trim(out)
  if ok and dir ~= "" then
    tmp_dir = dir
    return tmp_dir
  end
  return nil
end

local function cleanup_tmp_dir()
  if tmp_dir then
    os.execute("rm -rf " .. quote(tmp_dir))
    tmp_dir = nil
  end
end

-- Theme extraction and Lazygit config override -------------------------------

local function theme_attr(key, attr)
  local spec = vis.lexers and vis.lexers[key]
  return type(spec) == "string" and spec:match(attr .. ":([^,]+)") or nil
end

local function pick_hex(override, key, attr, fallback)
  if is_hex(override) then
    return override
  end
  local v = theme_attr(key, attr)
  if is_hex(v) then
    return v
  end
  return fallback
end

local function darken_hex(hex, factor)
  if not is_hex(hex) then
    return hex
  end
  local r = math.floor(tonumber(hex:sub(2, 3), 16) * factor + 0.5)
  local g = math.floor(tonumber(hex:sub(4, 5), 16) * factor + 0.5)
  local b = math.floor(tonumber(hex:sub(6, 7), 16) * factor + 0.5)
  return string.format("#%02x%02x%02x", math.min(255, r), math.min(255, g), math.min(255, b))
end

local function palette()
  local s = M.styles
  local cursor_bg = theme_attr("STYLE_CURSOR_LINE", "back")
  local default_bg = is_hex(s.bg) and s.bg
    or (is_hex(cursor_bg) and darken_hex(cursor_bg, 0.72))
    or "#1d2026"
  return {
    bg = default_bg,
    fg = pick_hex(s.fg, "STYLE_DEFAULT", "fore", "#c3ccd9"),
    border = pick_hex(s.border, "STYLE_SEPARATOR", "fore", "#5e687d"),
    inactive_border = pick_hex(s.inactive_border, "STYLE_SEPARATOR", "fore", "#3c424f"),
    title = pick_hex(s.title, "STYLE_FUNCTION", "fore", "#7aa4e4"),
    active_border = pick_hex(s.active_border, "STYLE_FUNCTION", "fore", "#7aa4e4"),
    selected = pick_hex(s.selected, "STYLE_SELECTION", "back", "#3a404b"),
    unstaged = pick_hex(s.unstaged, "STYLE_ERROR", "fore", "#d98a9c"),
    staged = pick_hex(s.staged, "STYLE_ADDITION", "fore", "#9ad8ac"),
    yellow = pick_hex(nil, "STYLE_CLASS", "fore", "#e4d098"),
    violet = pick_hex(nil, "STYLE_KEYWORD", "fore", "#bb98d6"),
    cyan = pick_hex(nil, "STYLE_CONSTANT_BUILTIN", "fore", "#7cc4d0"),
    comment = pick_hex(nil, "STYLE_COMMENT", "fore", "#6b768c"),
    bright = pick_hex(nil, "STYLE_LINENUMBER_CURSOR", "fore", "#dce2eb"),
  }
end

local function ansi_palette_csv(p)
  -- 16 ANSI colors (0..7 normal, 8..15 bright) mapped from the active vis theme.
  return table.concat({
    p.bg, p.unstaged, p.staged, p.yellow, p.active_border, p.violet, p.cyan, p.fg,
    p.comment, p.unstaged, p.staged, p.yellow, p.active_border, p.violet, p.cyan, p.bright,
  }, ",")
end

local cached_lg_config_dir

local function lazygit_config_dir()
  if cached_lg_config_dir ~= nil then
    return cached_lg_config_dir ~= "" and cached_lg_config_dir or nil
  end
  local out, ok = run_capture(quote(M.cmd) .. " -cd")
  local dir = ok and trim(out:match("^[^\r\n]+")) or ""
  cached_lg_config_dir = dir
  return dir ~= "" and dir or nil
end

local function build_lg_config_env(override_path)
  local parts = {}
  local existing = os.getenv("LG_CONFIG_FILE")
  if existing and existing ~= "" then
    for entry in existing:gmatch("[^,]+") do
      local e = trim(entry)
      if e ~= "" and e ~= override_path then
        parts[#parts + 1] = e
      end
    end
  else
    local dir = lazygit_config_dir()
    if dir then
      local user_cfg = dir .. "/config.yml"
      if file_exists(user_cfg) then
        parts[#parts + 1] = user_cfg
      end
    end
  end
  parts[#parts + 1] = override_path
  return table.concat(parts, ",")
end

local function build_override_yaml(p, mode)
  local lines = {}
  if M.theme then
    local lg_border = M.border == "none" and "hidden" or M.border
    lines[#lines + 1] = "gui:"
    lines[#lines + 1] = "  border: " .. yaml_str(lg_border)
    lines[#lines + 1] = "  theme:"
    lines[#lines + 1] = "    activeBorderColor:"
    lines[#lines + 1] = "      - " .. yaml_str(p.active_border)
    lines[#lines + 1] = "      - bold"
    lines[#lines + 1] = "    inactiveBorderColor:"
    lines[#lines + 1] = "      - " .. yaml_str(p.inactive_border)
    lines[#lines + 1] = "    searchingActiveBorderColor:"
    lines[#lines + 1] = "      - " .. yaml_str(p.active_border)
    lines[#lines + 1] = "      - bold"
    lines[#lines + 1] = "    optionsTextColor:"
    lines[#lines + 1] = "      - " .. yaml_str(p.active_border)
    lines[#lines + 1] = "    selectedLineBgColor:"
    lines[#lines + 1] = "      - " .. yaml_str(p.selected)
    lines[#lines + 1] = "    defaultFgColor:"
    lines[#lines + 1] = "      - " .. yaml_str(p.fg)
    lines[#lines + 1] = "    unstagedChangesColor:"
    lines[#lines + 1] = "      - " .. yaml_str(p.unstaged)
    lines[#lines + 1] = "    cherryPickedCommitBgColor:"
    lines[#lines + 1] = "      - " .. yaml_str(p.selected)
    lines[#lines + 1] = "    cherryPickedCommitFgColor:"
    lines[#lines + 1] = "      - " .. yaml_str(p.staged)
  end

  if M.edit_back then
    local edit_cmd, edit_line_cmd, edit_dir_cmd
    if mode == "float" then
      edit_cmd = [[sh -c 'printf "1\t%s\n" "$1" > "$VIS_LAZYGIT_EDIT_FIFO"' _ {{filename}}]]
      edit_line_cmd = [[sh -c 'printf "%s\t%s\n" "$1" "$2" > "$VIS_LAZYGIT_EDIT_FIFO"' _ {{line}} {{filename}}]]
      edit_dir_cmd = [[sh -c 'printf "1\t%s\n" "$1" > "$VIS_LAZYGIT_EDIT_FIFO"' _ {{dir}}]]
    else
      edit_cmd = [[sh -c 'printf "1\t%s\n" "$1" > "$VIS_LAZYGIT_EDIT_FILE" && kill -TERM "$VIS_LAZYGIT_PID"' _ {{filename}}]]
      edit_line_cmd = [[sh -c 'printf "%s\t%s\n" "$1" "$2" > "$VIS_LAZYGIT_EDIT_FILE" && kill -TERM "$VIS_LAZYGIT_PID"' _ {{line}} {{filename}}]]
      edit_dir_cmd = [[sh -c 'printf "1\t%s\n" "$1" > "$VIS_LAZYGIT_EDIT_FILE" && kill -TERM "$VIS_LAZYGIT_PID"' _ {{dir}}]]
    end
    lines[#lines + 1] = "os:"
    lines[#lines + 1] = "  editInTerminal: false"
    lines[#lines + 1] = "  edit: " .. yaml_str(edit_cmd)
    lines[#lines + 1] = "  editAtLine: " .. yaml_str(edit_line_cmd)
    lines[#lines + 1] = "  openDirInEditor: " .. yaml_str(edit_dir_cmd)
  end

  return table.concat(lines, "\n") .. "\n"
end

local function write_override_config(p, mode)
  if not M.theme and not M.edit_back then
    return nil
  end
  local dir = ensure_tmp_dir()
  if not dir then
    return nil
  end
  local path = dir .. "/override-" .. mode .. ".yml"
  local f = io.open(path, "w")
  if not f then
    return nil
  end
  f:write(build_override_yaml(p, mode))
  f:close()
  return path
end

-- Git and buffer helpers -----------------------------------------------------

local function file_dir(win)
  local path = win and win.file and win.file.path
  if not path or path == "" then
    return "."
  end
  local dir = path:match("^(.*)/[^/]+$")
  return (dir and dir ~= "") and dir or "/"
end

local function git_root(dir)
  local out, ok = run_capture("git -C " .. quote(dir) .. " rev-parse --show-toplevel")
  local root = ok and trim(out) or ""
  return root ~= "" and root or dir
end

local function line_number_at(file, pos)
  if not file or not pos or pos <= 0 then
    return 1
  end
  local prefix = file:content(0, pos)
  local _, count = prefix:gsub("\n", "")
  return count + 1
end

local function stat_files(paths)
  if #paths == 0 then
    return {}
  end
  local quoted = {}
  for i, p in ipairs(paths) do
    quoted[i] = quote(p)
  end
  local arg_str = table.concat(quoted, " ")
  local out, ok = run_capture("stat -c '%y:%s:%i\t%n' -- " .. arg_str)
  if not ok or out == "" then
    out, ok = run_capture("stat -f '%Fm:%z:%i\t%N' -- " .. arg_str)
  end
  local stamps = {}
  if ok and out then
    for line in out:gmatch("[^\r\n]+") do
      local stamp, path = line:match("^([^\t]+)\t(.+)$")
      if stamp and path then
        stamps[path] = stamp
      end
    end
  end
  return stamps
end

local function snapshot_open_files()
  if not M.reload then
    return {}
  end
  local paths, seen = {}, {}
  for win in vis:windows() do
    local p = win.file and win.file.path
    if p and p ~= "" and not seen[p] then
      seen[p] = true
      paths[#paths + 1] = p
    end
  end
  return stat_files(paths)
end

local function reload_changed_buffers(before)
  if not M.reload or not before then
    return
  end
  local paths = {}
  for p in pairs(before) do
    paths[#paths + 1] = p
  end
  if #paths == 0 then
    return
  end
  local after = stat_files(paths)
  local warned = {}
  local active = vis.win
  for win in vis:windows() do
    local file = win.file
    local p = file and file.path
    if p and before[p] and after[p] and after[p] ~= before[p] then
      if file.modified then
        warned[#warned + 1] = p:match("[^/]+$") or p
      else
        local line, col = win.selection.line, win.selection.col
        if win == active then
          vis:command("e!")
        else
          pcall(function()
            win.file = p
          end)
        end
        if win.file and #win.file.lines > 0 then
          local target_line = math.min(line, #win.file.lines)
          pcall(function()
            win.selection:to(target_line, col)
          end)
        end
      end
    end
  end
  if #warned > 0 then
    vis:info("vis-lazygit: changed on disk (unsaved): " .. table.concat(warned, ", "))
  end
  -- Refresh vis-gitsigns if it exposes a refresh hook.
  for name, mod in pairs(package.loaded) do
    if type(mod) == "table" and name:sub(-12) == "vis-gitsigns" and type(mod.refresh) == "function" then
      pcall(mod.refresh)
    end
  end
end

local function resolve_path(path, cwd)
  if not path or path == "" then
    return nil
  end
  if path:sub(1, 1) == "/" or not cwd or cwd == "" or cwd == "." then
    return path
  end
  return cwd:gsub("/$", "") .. "/" .. path
end

local function open_file_at(path, line, cwd)
  local full = resolve_path(path, cwd)
  if not full then
    return
  end
  local win = vis.win
  if win and win.file and win.file.path == full then
    if line and line > 0 and #win.file.lines > 0 then
      win.selection:to(math.min(line, #win.file.lines), 1)
    end
    vis:redraw()
    return
  end
  local cmd = (win and win.file and win.file.modified) and "open" or "e"
  vis:command(cmd .. " " .. escape_vis_cmd_path(full))
  win = vis.win
  if win and line and line > 0 and #win.file.lines > 0 then
    win.selection:to(math.min(line, #win.file.lines), 1)
  end
  vis:redraw()
end

-- Float state (win:text_pos + vis-lazygit-pty) -------------------------------

local S = nil -- active or warm background float session
local proc_seq = 0

local function session_key(cwd, args)
  return (cwd or "") .. "\0" .. table.concat(args or {}, "\0")
end

local function float_geometry(win)
  local usable_h = math.max(1, win.height - 1) -- keep status bar visible
  local w = math.max(20, math.min(win.width, math.floor(win.width * M.width)))
  local h = math.max(8, math.min(usable_h, math.floor(usable_h * M.height)))
  local x = math.floor((win.width - w) / 2)
  local y = math.floor((usable_h - h) / 2)
  local has_border = BORDERS[M.border] ~= nil and w >= 12 and h >= 6
  local pad = has_border and 1 or 0
  return {
    x = x,
    y = y,
    w = w,
    h = h,
    has_border = has_border,
    ix = x + pad,
    iy = y + pad,
    iw = w - pad * 2,
    ih = h - pad * 2,
  }
end

local function send_helper(line)
  if S and S.stream then
    local ok = pcall(function()
      S.stream:write(line)
      S.stream:flush()
    end)
    if not ok then
      S.stream = nil
    end
  end
end

local function send_key_bytes(bytes)
  if bytes and bytes ~= "" then
    send_helper("K " .. to_hex(bytes) .. "\n")
  end
end

local unbind_float_keys
local on_ui_draw

local function hide_float()
  if not S or not S.visible then
    return
  end
  unbind_float_keys()
  S.visible = false
  if S.prev_mode then
    vis.mode = S.prev_mode
  else
    vis.mode = vis.modes.NORMAL
  end
  local snap = S.snapshot
  S.snapshot = nil
  reload_changed_buffers(snap)
  vis:redraw()
end

local function close_float(keep_mode)
  if not S then
    return
  end
  local was_visible = S.visible
  local prev_mode = S.prev_mode
  local snap = S.snapshot
  local fifo = S.fifo
  local stream = S.stream
  unbind_float_keys()
  S = nil
  if stream then
    pcall(function()
      stream:write("Q\n")
      stream:flush()
    end)
    pcall(function()
      stream:close()
    end)
  end
  if fifo then
    os.remove(fifo)
  end
  if was_visible and not keep_mode then
    vis.mode = prev_mode or vis.modes.NORMAL
  end
  if was_visible then
    reload_changed_buffers(snap)
    vis:redraw()
  end
end

local function bind_float_keys(win)
  if not S or S.keys_bound then
    return
  end
  S.key_win = win
  S.mapped_keys = {}
  -- Unmap global <C-x> two-key prefixes so <C-x> forwards immediately without waiting.
  vis:unmap(vis.modes.INSERT, "<C-x><C-e>")
  vis:unmap(vis.modes.INSERT, "<C-x><C-y>")
  S.unmapped_cx = true

  for lhs, seq in pairs(SPECIAL_KEYS) do
    local key_name = lhs
    local payload = seq
    win:map(vis.modes.INSERT, key_name, function()
      if not (S and S.visible) then
        return
      end
      if M.hide_key and key_name == M.hide_key then
        if M.keep_alive then
          hide_float()
        else
          close_float(false)
        end
        return
      end
      send_key_bytes(payload)
    end)
    S.mapped_keys[#S.mapped_keys + 1] = key_name
  end

  if M.hide_key and not SPECIAL_KEYS[M.hide_key] then
    win:map(vis.modes.INSERT, M.hide_key, function()
      if S and S.visible then
        if M.keep_alive then
          hide_float()
        else
          close_float(false)
        end
      end
    end)
    S.mapped_keys[#S.mapped_keys + 1] = M.hide_key
  end
  S.keys_bound = true
end

unbind_float_keys = function()
  if not S or not S.keys_bound then
    return
  end
  local win = S.key_win
  if win and S.mapped_keys then
    for _, lhs in ipairs(S.mapped_keys) do
      pcall(function()
        win:unmap(vis.modes.INSERT, lhs)
      end)
    end
  end
  if S.unmapped_cx then
    pcall(function()
      vis:map(vis.modes.INSERT, "<C-x><C-e>", "<vis-window-slide-up>")
      vis:map(vis.modes.INSERT, "<C-x><C-y>", "<vis-window-slide-down>")
    end)
    S.unmapped_cx = false
  end
  S.keys_bound = false
  S.key_win = nil
  S.mapped_keys = nil
end

local function show_existing_float(win)
  if not S then
    return
  end
  S.win = win
  S.prev_mode = vis.mode
  S.snapshot = snapshot_open_files()
  S.visible = true
  S.palette = palette()
  bind_float_keys(win)
  vis.events.subscribe(vis.events.UI_DRAW, on_ui_draw)
  vis.mode = vis.modes.INSERT
  local g = float_geometry(win)
  if g.iw ~= S.pty_w or g.ih ~= S.pty_h then
    S.pty_w, S.pty_h = g.iw, g.ih
    send_helper(string.format("R %d %d\n", g.iw, g.ih))
  else
    send_helper("D\n")
  end
  vis:redraw()
end

local function start_float(win, cwd, args)
  local key = session_key(cwd, args)
  if S and S.stream and S.key == key then
    if S.visible then
      if M.keep_alive then
        hide_float()
      else
        close_float(false)
      end
    else
      show_existing_float(win)
    end
    return true
  end

  if S then
    close_float(true)
  end

  local dir = ensure_tmp_dir()
  if not dir then
    vis:info("vis-lazygit: failed to create temp directory")
    return false
  end

  local p = palette()
  local cfg_path = write_override_config(p, "float")
  local g = float_geometry(win)
  proc_seq = proc_seq + 1
  local name = "vis-lazygit-" .. proc_seq
  local fifo = M.edit_back and (dir .. "/edit-" .. proc_seq .. ".fifo") or "-"

  local env_parts = {}
  if cfg_path then
    env_parts[#env_parts + 1] = "LG_CONFIG_FILE=" .. quote(build_lg_config_env(cfg_path))
  end

  local cmd_parts = {
    "cd " .. quote(cwd) .. " &&",
    table.concat(env_parts, " "),
    "exec",
    quote(M.helper),
    tostring(g.iw),
    tostring(g.ih),
    quote(p.fg),
    quote(p.bg),
    quote(ansi_palette_csv(p)),
    quote(fifo),
    "--",
    quote(M.cmd),
  }
  for _, a in ipairs(args or {}) do
    cmd_parts[#cmd_parts + 1] = quote(a)
  end

  local stream = vis:communicate(name, table.concat(cmd_parts, " "))
  if not stream then
    vis:info("vis-lazygit: failed to start pty helper")
    return false
  end

  S = {
    name = name,
    key = key,
    cwd = cwd,
    stream = stream,
    fifo = fifo ~= "-" and fifo or nil,
    win = win,
    prev_mode = vis.mode,
    visible = true,
    palette = p,
    pty_w = g.iw,
    pty_h = g.ih,
    rows = {},
    buf = "",
    snapshot = snapshot_open_files(),
  }

  bind_float_keys(win)
  vis.events.subscribe(vis.events.UI_DRAW, on_ui_draw)
  vis.mode = vis.modes.INSERT
  vis:redraw()
  return true
end

local function parse_row_runs(payload)
  local runs = {}
  local pos = 1
  local len = #payload
  while pos <= len do
    local sep = payload:find("\30", pos, true)
    local chunk = sep and payload:sub(pos, sep - 1) or payload:sub(pos)
    local split = chunk:find("\31", 1, true)
    if split then
      local head = chunk:sub(1, split - 1)
      local text = chunk:sub(split + 1)
      local col_s, style = head:match("^(%d+)|(.*)$")
      if col_s then
        runs[#runs + 1] = { tonumber(col_s), style, text }
      else
        runs[#runs + 1] = { nil, head, text }
      end
    end
    if not sep then
      break
    end
    pos = sep + 1
  end
  return runs
end

local function handle_helper_line(line)
  if not S then
    return
  end
  local tag = line:sub(1, 1)
  if tag == "L" then
    local row_s, rest = line:match("^L (%d+)\t(.*)$")
    if row_s then
      S.rows[tonumber(row_s)] = parse_row_runs(rest)
    end
  elseif tag == "F" then
    if S.visible then
      vis:redraw()
    end
  elseif tag == "E" then
    local line_s, path = line:match("^E (%d+)\t(.+)$")
    if path then
      local cwd = S.cwd
      if M.keep_alive then
        hide_float()
      else
        close_float(false)
      end
      open_file_at(path, tonumber(line_s) or 1, cwd)
    end
  end
end

local function draw_float(win)
  if not (S and S.visible and S.win == win and win.text_pos) then
    return
  end
  local g = float_geometry(win)
  if g.iw ~= S.pty_w or g.ih ~= S.pty_h then
    S.pty_w, S.pty_h = g.iw, g.ih
    send_helper(string.format("R %d %d\n", g.iw, g.ih))
  end

  local p = S.palette or palette()
  local bg_style = "fore:" .. p.fg .. ",back:" .. p.bg
  local border_style = "fore:" .. p.border .. ",back:" .. p.bg
  local title_style = "fore:" .. p.title .. ",back:" .. p.bg .. ",bold"
  local muted_style = "fore:" .. p.comment .. ",back:" .. p.bg

  if g.has_border then
    local b = BORDERS[M.border]
    local horiz = string.rep(b.h, g.w - 2)
    put(win, g.x, g.y, b.tl .. horiz .. b.tr, border_style)
    put(win, g.x, g.y + g.h - 1, b.bl .. horiz .. b.br, border_style)
    for r = 1, g.h - 2 do
      put(win, g.x, g.y + r, b.v, border_style)
      put(win, g.x + g.w - 1, g.y + r, b.v, border_style)
    end
    local label = S.cwd:match("[^/]+$") or S.cwd
    if g.w >= 16 then
      put(win, g.x + 2, g.y, " lazygit ", title_style)
      local room = g.w - 14
      if room > 2 and label ~= "" then
        local short = utf8_sub_cells(label, room)
        put(win, g.x + 11, g.y, short .. " ", muted_style)
      end
    end
    if M.keep_alive and M.hide_key and g.w >= 26 then
      local hint = " " .. M.hide_key .. " hide "
      put(win, g.x + g.w - 2 - #hint, g.y + g.h - 1, hint, muted_style)
    end
  end

  local blank = string.rep(" ", g.iw)
  for r = 0, g.ih - 1 do
    local y = g.iy + r
    local runs = S.rows[r]
    put(win, g.ix, y, blank, bg_style)
    if runs and #runs > 0 then
      for _, run in ipairs(runs) do
        local col = run[1] or 0
        local room = g.iw - col
        if room > 0 then
          local text = utf8_sub_cells(run[3], room)
          put(win, g.ix + col, y, text, run[2])
        end
      end
    end
  end
end

-- Stock vis launchers (tmux display-popup or fullscreen :!) ------------------

local function read_edit_handoff(path)
  local f = io.open(path, "r")
  if not f then
    return nil, nil
  end
  local line = f:read("l")
  f:close()
  os.remove(path)
  if not line then
    return nil, nil
  end
  local lno, file = line:match("^(%d+)\t(.+)$")
  return file, tonumber(lno) or 1
end

local function build_stock_command(cwd, args, cfg_path, edit_file)
  local parts = { "cd " .. quote(cwd) .. " &&" }
  if cfg_path then
    parts[#parts + 1] = "LG_CONFIG_FILE=" .. quote(build_lg_config_env(cfg_path))
  end
  if edit_file then
    parts[#parts + 1] = "VIS_LAZYGIT_EDIT_FILE=" .. quote(edit_file)
  end
  local lg = { quote(M.cmd) }
  for _, a in ipairs(args or {}) do
    lg[#lg + 1] = quote(a)
  end
  -- Record lazygit's exact PID so os.edit can terminate it cleanly without nested shells interfering.
  parts[#parts + 1] = "sh -c " .. quote("export VIS_LAZYGIT_PID=$$; exec " .. table.concat(lg, " "))
  return table.concat(parts, " ")
end

local function run_stock(mode, cwd, args)
  local dir = ensure_tmp_dir()
  local p = palette()
  local cfg_path = write_override_config(p, "stock")
  local edit_file = (M.edit_back and dir) and (dir .. "/edit-stock.txt") or nil
  if edit_file then
    os.remove(edit_file)
  end

  local snap = snapshot_open_files()
  local inner_cmd = build_stock_command(cwd, args, cfg_path, edit_file)

  if mode == "tmux" then
    local w_pct = math.max(30, math.min(100, math.floor(M.width * 100)))
    local h_pct = math.max(30, math.min(100, math.floor(M.height * 100)))
    local border_opt = M.border == "rounded" and "-b rounded " or ""
    local popup_cmd = string.format(
      "tmux display-popup -E %s-w %d%% -h %d%% -d %s %s",
      border_opt, w_pct, h_pct, quote(cwd), quote(inner_cmd)
    )
    os.execute(popup_cmd)
    vis:redraw()
  else
    -- Fullscreen interactive shell-out: vis suspends curses, runs lazygit, and restores curses.
    vis:command("!" .. inner_cmd)
  end

  reload_changed_buffers(snap)
  if edit_file then
    local target, line = read_edit_handoff(edit_file)
    if target then
      open_file_at(target, line, cwd)
    end
  end
  return true
end

-- Public API -----------------------------------------------------------------

local function resolve_mode(win)
  if M.mode == "float" then
    if not (win and win.text_pos) then
      vis:info("vis-lazygit: float mode needs vis patched with win:text_pos")
      return nil
    end
    if not has_helper() then
      vis:info("vis-lazygit: build vis-lazygit-pty with make first")
      return nil
    end
    return "float"
  elseif M.mode == "tmux" then
    local tmux = os.getenv("TMUX")
    if not tmux or tmux == "" then
      vis:info("vis-lazygit: not inside a tmux session")
      return nil
    end
    return "tmux"
  elseif M.mode == "fullscreen" then
    return "fullscreen"
  end

  -- Auto mode: prefer win:text_pos float, then tmux popup, then fullscreen :!.
  if win and win.text_pos and has_helper() then
    return "float"
  end
  local tmux = os.getenv("TMUX")
  if M.tmux_popup and tmux and tmux ~= "" then
    return "tmux"
  end
  return "fullscreen"
end

function M.open(opts)
  opts = opts or {}
  if not is_executable(M.cmd) then
    vis:info("vis-lazygit: '" .. M.cmd .. "' not found in PATH")
    return false
  end
  local win = vis.win
  local mode = resolve_mode(win)
  if not mode then
    return false
  end
  local cwd = opts.cwd or git_root(file_dir(win))
  if mode == "float" then
    return start_float(win, cwd, opts.args)
  end
  return run_stock(mode, cwd, opts.args)
end

function M.open_cwd()
  return M.open({ cwd = "." })
end

function M.log()
  return M.open({ args = { "log" } })
end

function M.log_file()
  local win = vis.win
  local path = win and win.file and win.file.path
  if not path or path == "" then
    vis:info("vis-lazygit: current buffer has no file on disk")
    return false
  end
  local args = { "-f", path }
  if vis.mode == vis.modes.VISUAL or vis.mode == vis.modes.VISUAL_LINE then
    local range = win.selection.range
    if range and range.start and range.finish then
      local s_line = line_number_at(win.file, range.start)
      local e_pos = range.finish > range.start and (range.finish - 1) or range.finish
      local e_line = line_number_at(win.file, e_pos)
      if e_line < s_line then
        s_line, e_line = e_line, s_line
      end
      args[#args + 1] = "--line-range"
      args[#args + 1] = s_line .. "," .. e_line
    end
    vis.mode = vis.modes.NORMAL
  end
  return M.open({ cwd = git_root(file_dir(win)), args = args })
end

function M.blame_line()
  local win = vis.win
  local path = win and win.file and win.file.path
  if not path or path == "" then
    vis:info("vis-lazygit: current buffer has no file on disk")
    return false
  end
  local line = win.selection.line or 1
  return M.open({ cwd = git_root(file_dir(win)), args = { "--blame", path .. ":" .. line } })
end

function M.hide()
  hide_float()
end

function M.close()
  close_float(false)
end

-- Internal helpers exposed for automated unit tests
M._test = {
  quote = quote,
  yaml_str = yaml_str,
  to_hex = to_hex,
  build_override_yaml = build_override_yaml,
  parse_row_runs = parse_row_runs,
  palette = palette,
  ansi_palette_csv = ansi_palette_csv,
  float_geometry = float_geometry,
  git_root = git_root,
  resolve_path = resolve_path,
  read_edit_handoff = read_edit_handoff,
}

-- Event subscriptions --------------------------------------------------------

-- Priority 1 so printable keys go straight to lazygit before vis-cmp or vis-autoclose see them.
vis.events.subscribe(vis.events.INPUT, function(key)
  if not (S and S.visible) then
    return nil
  end
  send_key_bytes(key)
  return true
end, 1)

vis.events.subscribe(vis.events.PROCESS_RESPONSE, function(name, kind, code, out)
  if not S or S.name ~= name then
    return
  end
  if kind == "STDOUT" and out then
    S.buf = S.buf .. out
    while true do
      local nl = S.buf:find("\n", 1, true)
      if not nl then
        break
      end
      local line = S.buf:sub(1, nl - 1)
      S.buf = S.buf:sub(nl + 1)
      handle_helper_line(line)
      if not S then
        return
      end
    end
  elseif kind == "EXIT" or kind == "SIGNAL" then
    S.stream = nil
    close_float(false)
    if kind == "EXIT" and code and code ~= 0 and code ~= 143 then
      vis:info("vis-lazygit: exited with status " .. tostring(code))
    end
  end
end)

on_ui_draw = function()
  if S and S.visible and vis.win == S.win then
    draw_float(S.win)
  end
end

-- Subscribed last (and re-subscribed on open) so the float draws over all other plugins.
vis.events.subscribe(vis.events.UI_DRAW, on_ui_draw)

vis.events.subscribe(vis.events.WIN_CLOSE, function(win)
  if not S then
    return
  end
  local remaining = 0
  for w in vis:windows() do
    if w ~= win then
      remaining = remaining + 1
    end
  end
  if remaining == 0 then
    -- Last editor window closing: kill helper immediately so nothing lingers.
    close_float(true)
  elseif S.win == win then
    if S.visible then
      hide_float()
    end
    S.win = nil
  end
end)

vis.events.subscribe(vis.events.QUIT, function()
  close_float(true)
  cleanup_tmp_dir()
end)

-- Commands and default keymaps -----------------------------------------------

vis:command_register("lazygit", function(argv)
  return M.open({ args = argv })
end, "Open lazygit at the git root")

vis:command_register("lazygit-cwd", function()
  return M.open_cwd()
end, "Open lazygit in the current working directory")

vis:command_register("lazygit-file", function()
  return M.log_file()
end, "Open lazygit file history (or visual line range)")

vis:command_register("lazygit-blame", function()
  return M.blame_line()
end, "Open lazygit at the current line's blame commit")

vis:command_register("lazygit-log", function()
  return M.log()
end, "Open lazygit commit log view")

vis:map(vis.modes.NORMAL, " gg", function() M.open() end, "Lazygit (git root)")
vis:map(vis.modes.NORMAL, " gG", function() M.open_cwd() end, "Lazygit (cwd)")
vis:map(vis.modes.NORMAL, " gf", function() M.log_file() end, "Lazygit (file history)")
vis:map(vis.modes.VISUAL, " gf", function() M.log_file() end, "Lazygit (selection history)")
vis:map(vis.modes.VISUAL_LINE, " gf", function() M.log_file() end, "Lazygit (selection history)")
vis:map(vis.modes.NORMAL, " gb", function() M.blame_line() end, "Lazygit (line blame)")
vis:map(vis.modes.NORMAL, " gl", function() M.log() end, "Lazygit (commit log)")

return M
