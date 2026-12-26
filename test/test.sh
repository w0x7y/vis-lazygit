#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

python3 - "$ROOT" <<'PY'
import fcntl
import os
import pty
import re
import select
import shutil
import signal
import stat
import struct
import subprocess
import sys
import tempfile
import termios
import time

ROOT = sys.argv[1]
HELPER = os.path.join(ROOT, "vis-lazygit-pty")
assert os.path.isfile(HELPER) and os.access(HELPER, os.X_OK), "vis-lazygit-pty not built"

def pid_alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True

def wait_dead(pid, timeout=1.5):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if not pid_alive(pid):
            return True
        time.sleep(0.03)
    return not pid_alive(pid)

def kill_group(proc):
    if proc is None:
        return
    try:
        if proc.poll() is None:
            os.killpg(proc.pid, signal.SIGTERM)
            try:
                proc.wait(timeout=0.5)
            except subprocess.TimeoutExpired:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.wait(timeout=1.0)
    except ProcessLookupError:
        pass

def set_winsize(fd, rows, cols):
    fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))

ANSI_RE = re.compile(rb"\x1b\[[0-9;?]*[A-Za-z]|\x1b\([A-Za-z0-9]|\x1b[=>]")

def strip_ansi(b):
    return ANSI_RE.sub(b"", b)

def read_until(fd, predicate, timeout=4.0, buf=b""):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if predicate(strip_ansi(buf)):
            return buf, True
        rem = max(0.01, min(0.1, deadline - time.time()))
        r, _, _ = select.select([fd], [], [], rem)
        if fd in r:
            try:
                chunk = os.read(fd, 8192)
                if not chunk:
                    break
                buf += chunk
            except OSError:
                break
    return buf, predicate(strip_ansi(buf))

# ---------------------------------------------------------------------------
# 1. C helper (vis-lazygit-pty) unit + lifecycle tests
# ---------------------------------------------------------------------------
print("[1/6] Testing vis-lazygit-pty (UTF-8, wide chars, 24-bit RGB, keys, resize, FIFO, cleanup)...")
with tempfile.TemporaryDirectory(prefix="vis-lg-pty-test-") as td:
    fifo = os.path.join(td, "edit.fifo")
    child_pid_file = os.path.join(td, "child.pid")
    key_log = os.path.join(td, "keys.bin")
    size_log = os.path.join(td, "size.txt")
    fake_tui = os.path.join(td, "fake_tui.py")
    with open(fake_tui, "w") as f:
        f.write(f"""#!/usr/bin/env python3
import fcntl, os, select, signal, struct, sys, termios, tty

with open({child_pid_file!r}, "w") as pf:
    pf.write(str(os.getpid()))

def record_size():
    rows, cols, _, _ = struct.unpack("HHHH", fcntl.ioctl(sys.stdout.fileno(), termios.TIOCGWINSZ, b"\\x00" * 8))
    with open({size_log!r}, "w") as sf:
        sf.write(f"{{cols}}x{{rows}}")

signal.signal(signal.SIGWINCH, lambda *_: record_size())
record_size()

old = termios.tcgetattr(0)
tty.setraw(0)
try:
    # Draw wide CJK chars + 24-bit RGB + 16-color ANSI + bold
    sys.stdout.write("\\x1b[2J\\x1b[H")
    sys.stdout.write("\\x1b[38;2;122;164;228;1m漢字\\x1b[0mOK\\r\\n")
    sys.stdout.write("\\x1b[32mGREEN16\\x1b[0m")
    sys.stdout.flush()

    received = bytearray()
    while True:
        r, _, _ = select.select([0], [], [], 0.1)
        if 0 in r:
            ch = os.read(0, 64)
            if not ch:
                break
            received.extend(ch)
            with open({key_log!r}, "wb") as kf:
                kf.write(received)
            if b"e" in ch:
                ef = os.environ.get("VIS_LAZYGIT_EDIT_FIFO")
                if ef:
                    with open(ef, "w") as fp:
                        fp.write("42\\tsrc/main.lua\\n")
            if b"q" in ch:
                break
finally:
    termios.tcsetattr(0, termios.TCSADRAIN, old)
""")
    os.chmod(fake_tui, 0o755)

    # 16-color palette where ANSI color 2 (green) is #9ad8ac
    palette = ",".join([
        "#1d2026", "#d98a9c", "#9ad8ac", "#e4d098", "#7aa4e4", "#bb98d6", "#7cc4d0", "#c3ccd9",
        "#6b768c", "#d98a9c", "#9ad8ac", "#e4d098", "#7aa4e4", "#bb98d6", "#7cc4d0", "#dce2eb",
    ])
    proc = subprocess.Popen(
        [HELPER, "40", "10", "#c3ccd9", "#1d2026", palette, fifo, "--", fake_tui],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        start_new_session=True,
    )
    try:
        out, ok = read_until(proc.stdout.fileno(), lambda b: b"GREEN16" in b and b"\nF\n" in b, timeout=4.0)
        assert ok, f"helper never emitted initial frame: {out!r}"
        text = out.decode("utf-8", errors="replace")
        # Wide chars 漢字 occupy cols 0..3, so "OK" must start at col 4!
        assert "0|fore:#7aa4e4,back:#1d2026,bold\x1f漢字\x1e4|fore:#c3ccd9,back:#1d2026\x1fOK" in text, \
            f"wide char column alignment failed:\n{text}"
        # ANSI color 2 mapped to theme green #9ad8ac
        assert "0|fore:#9ad8ac,back:#1d2026\x1fGREEN16" in text, f"ANSI palette mapping failed:\n{text}"

        # Test key forwarding (Escape + Up arrow + 'e')
        proc.stdin.write(b"K 1b\nK 1b5b41\nK 65\n")
        proc.stdin.flush()
        out2, ok2 = read_until(proc.stdout.fileno(), lambda b: b"E 42\tsrc/main.lua\n" in b, timeout=3.0)
        assert ok2, f"FIFO edit-back event missing: {out2!r}"
        with open(key_log, "rb") as kf:
            got_keys = kf.read()
        assert b"\x1b\x1b[Ae" == got_keys, f"unexpected key bytes: {got_keys!r}"

        # Test dynamic resize
        proc.stdin.write(b"R 52 16\n")
        proc.stdin.flush()
        out3, ok3 = read_until(proc.stdout.fileno(), lambda b: b"L 15\t" in b and b"\nF\n" in b, timeout=3.0)
        assert ok3, f"resize did not emit 16 rows: {out3!r}"
        time.sleep(0.1)
        with open(size_log) as sf:
            assert sf.read() == "52x16", "child PTY did not receive TIOCSWINSZ resize"

        # Test stdin EOF clean shutdown (kills child + unlinks FIFO)
        with open(child_pid_file) as pf:
            child_pid = int(pf.read().strip())
        assert pid_alive(child_pid)
        proc.stdin.close()
        proc.wait(timeout=2.0)
        assert wait_dead(child_pid), f"child {child_pid} leaked after stdin EOF!"
        assert not os.path.exists(fifo), "edit FIFO was not unlinked on exit!"
    finally:
        kill_group(proc)

print("  OK")

# ---------------------------------------------------------------------------
# 2. Pure Lua helper unit tests (via real vis started and quit cleanly)
# ---------------------------------------------------------------------------
print("[2/6] Testing Lua helpers (YAML, theme, git root, handoff, geometry)...")
with tempfile.TemporaryDirectory(prefix="vis-lg-lua-test-") as td:
    repo = os.path.join(td, "repo")
    sub = os.path.join(repo, "sub")
    os.makedirs(sub)
    subprocess.run(["git", "init", "-q", repo], check=True)
    result_file = os.path.join(td, "unit_ok.txt")
    vis_cfg_dir = os.path.join(td, "vis")
    os.makedirs(vis_cfg_dir)
    visrc = os.path.join(vis_cfg_dir, "visrc.lua")
    with open(visrc, "w") as f:
        f.write(f"""
package.path = {ROOT!r} .. "/?.lua;" .. package.path
require("vis")
local lg = require("init")
local t = lg._test

vis.events.subscribe(vis.events.START, function()
  local ok, err = pcall(function()
    assert(t.quote("a'b c") == [['a'\\''b c']], "quote failed: " .. t.quote("a'b c"))
    assert(t.yaml_str([[a"b\\c]]) == [["a\\"b\\\\c"]], "yaml_str failed: " .. t.yaml_str([[a"b\\c]]))
    assert(t.to_hex("AB\\27") == "41421b", "to_hex failed")

    local p = t.palette()
    local yf = t.build_override_yaml(p, "float")
    assert(yf:find("VIS_LAZYGIT_EDIT_FIFO", 1, true), "float yaml missing FIFO")
    assert(yf:find("activeBorderColor:", 1, true), "yaml missing theme")

    local ys = t.build_override_yaml(p, "stock")
    assert(ys:find("VIS_LAZYGIT_EDIT_FILE", 1, true), "stock yaml missing edit file")
    assert(ys:find("VIS_LAZYGIT_PID", 1, true), "stock yaml missing PID kill")

    local runs = t.parse_row_runs("0|fore:#ffffff,back:#000000\\x1f漢字\\x1e4|fore:#9ad8ac,back:#000000\\x1fOK")
    assert(#runs == 2 and runs[1][1] == 0 and runs[1][3] == "漢字" and runs[2][1] == 4 and runs[2][3] == "OK")

    local gr = t.git_root({sub!r})
    assert(gr == {repo!r}, "git_root expected " .. {repo!r} .. " got " .. tostring(gr))

    assert(t.resolve_path("sub/a.lua", {repo!r}) == {repo!r} .. "/sub/a.lua")
    assert(t.resolve_path("/abs/x.lua", {repo!r}) == "/abs/x.lua")

    local hf = {td!r} .. "/handoff.txt"
    local f = assert(io.open(hf, "w"))
    f:write("17\\tsrc/foo bar.lua\\n")
    f:close()
    local rf, rl = t.read_edit_handoff(hf)
    assert(rf == "src/foo bar.lua" and rl == 17, "handoff parse failed")
    assert(io.open(hf, "r") == nil, "handoff file not removed")

    local g = t.float_geometry({{ width = 100, height = 30 }})
    assert(g.w == 88 and g.h == 24 and g.iw == 86 and g.ih == 22, "geometry mismatch")
  end)

  local out = assert(io.open({result_file!r}, "w"))
  out:write(ok and "PASS\\n" or ("FAIL: " .. tostring(err) .. "\\n"))
  out:close()
  vis:exit(ok and 0 or 1)
end)
""")
    m_fd, s_fd = pty.openpty()
    set_winsize(m_fd, 30, 100)
    env = os.environ.copy()
    env["XDG_CONFIG_HOME"] = td
    env["VIS_PATH"] = vis_cfg_dir
    env["TERM"] = "xterm-256color"
    proc = subprocess.Popen(
        ["vis", os.path.join(repo, "dummy.txt")],
        stdin=s_fd, stdout=s_fd, stderr=s_fd,
        env=env, start_new_session=True,
    )
    os.close(s_fd)
    try:
        buf, _ = read_until(m_fd, lambda _: proc.poll() is not None or os.path.exists(result_file), timeout=4.0)
        if proc.poll() is None:
            os.write(m_fd, b":q!\r")
        proc.wait(timeout=2.0)
    finally:
        kill_group(proc)
        os.close(m_fd)
    if not os.path.exists(result_file):
        raise AssertionError(f"unit_ok.txt missing; rc={proc.returncode} pty={buf[-600:]!r}")
    assert proc.returncode == 0, f"vis unit test exited with {proc.returncode}"
    with open(result_file) as f:
        res = f.read().strip()
    assert res == "PASS", res
print("  OK")

# ---------------------------------------------------------------------------
# Helper to run live vis end-to-end PTY integration tests cleanly
# ---------------------------------------------------------------------------
def run_vis_pty(visrc_body, repo, target_file, fake_lg_script, steps_fn):
    with tempfile.TemporaryDirectory(prefix="vis-lg-e2e-") as td:
        bin_dir = os.path.join(td, "bin")
        os.makedirs(bin_dir)
        fake_lg = os.path.join(bin_dir, "lazygit")
        with open(fake_lg, "w") as f:
            f.write(fake_lg_script)
        os.chmod(fake_lg, 0o755)

        vis_cfg_dir = os.path.join(td, "vis")
        os.makedirs(vis_cfg_dir)
        visrc = os.path.join(vis_cfg_dir, "visrc.lua")
        with open(visrc, "w") as f:
            f.write(visrc_body)

        m_fd, s_fd = pty.openpty()
        set_winsize(m_fd, 30, 100)
        env = os.environ.copy()
        env["TMPDIR"] = td
        env["XDG_CONFIG_HOME"] = td
        env["VIS_PATH"] = vis_cfg_dir
        env["PATH"] = bin_dir + ":" + env.get("PATH", "")
        env["TERM"] = "xterm-256color"
        env.pop("TMUX", None)
        env.pop("LG_CONFIG_FILE", None)

        proc = subprocess.Popen(
            ["vis", target_file],
            cwd=repo,
            stdin=s_fd, stdout=s_fd, stderr=s_fd,
            env=env, start_new_session=True,
        )
        os.close(s_fd)
        try:
            steps_fn(td, m_fd, proc)
        finally:
            kill_group(proc)
            os.close(m_fd)

# ---------------------------------------------------------------------------
# 3. Live vis E2E test: patched vis (win:text_pos float + warm toggle + edit-back + reload + zero leak)
# ---------------------------------------------------------------------------
print("[3/6] Testing live vis with win:text_pos float (open, keys, edit-back, warm toggle, reload, cleanup)...")
with tempfile.TemporaryDirectory(prefix="vis-lg-repo-float-") as repo:
    subprocess.run(["git", "init", "-q", repo], check=True)
    a_file = os.path.join(repo, "a.lua")
    b_file = os.path.join(repo, "b.lua")
    with open(a_file, "w") as f:
        f.write("line1_original\nline2_original\n")
    with open(b_file, "w") as f:
        f.write("b1\nb2\nb3_target\nb4\n")

    pid_log = os.path.join(repo, ".lg_pids")
    cfg_log = os.path.join(repo, ".lg_cfg")
    state_log = os.path.join(repo, ".vis_state")

    fake_lg_script = f"""#!/usr/bin/env python3
import os, select, sys, termios, tty

if len(sys.argv) > 1 and sys.argv[1] == "-cd":
    print({repo!r})
    sys.exit(0)

with open({pid_log!r}, "a") as pf:
    pf.write(str(os.getpid()) + "\\n")
with open({cfg_log!r}, "w") as cf:
    cf.write(os.environ.get("LG_CONFIG_FILE", ""))

old = termios.tcgetattr(0)
tty.setraw(0)
try:
    sys.stdout.write("\\x1b[2J\\x1b[H\\x1b[38;2;122;164;228mFAKE-LAZYGIT-UI\\x1b[0m\\r\\n")
    sys.stdout.flush()
    while True:
        r, _, _ = select.select([0], [], [], 0.1)
        if 0 in r:
            ch = os.read(0, 32)
            if not ch:
                break
            if b"j" in ch:
                sys.stdout.write("\\x1b[2;1HMOVED-DOWN\\r\\n")
                sys.stdout.flush()
            if b"e" in ch:
                # Modify a.lua on disk to test buffer reload AND request opening b.lua:3
                with open({a_file!r}, "w") as af:
                    af.write("line1_reloaded\\nline2_reloaded\\n")
                fifo = os.environ.get("VIS_LAZYGIT_EDIT_FIFO")
                if fifo:
                    with open(fifo, "w") as fp:
                        fp.write("3\\tb.lua\\n")
            if b"q" in ch:
                break
finally:
    termios.tcsetattr(0, termios.TCSADRAIN, old)
"""

    visrc_body = f"""
package.path = {ROOT!r} .. "/?.lua;" .. package.path
require("vis")
local lg = require("init")
lg.mode = "float"

vis:command_register("dump-state", function()
  local win = vis.win
  local f = assert(io.open({state_log!r}, "w"))
  f:write(string.format("%s|%d|%s|%s\\n",
    win.file.path or "", win.selection.line, tostring(win.file.modified),
    win.file.lines[1] or ""))
  f:close()
  return true
end)
"""

    def test_float_steps(td, m_fd, proc):
        buf, ok = read_until(m_fd, lambda b: b"line1_original" in b, timeout=4.0)
        assert ok, f"vis did not render a.lua: {buf!r}"

        # Open float with <Space>gg
        os.write(m_fd, b" gg")
        buf, ok = read_until(m_fd, lambda b: b"FAKE-LAZYGIT-UI" in b and "╭".encode() in b, timeout=4.0)
        assert ok, f"float did not render lazygit UI: {buf[-1000:]!r}"

        # Forward 'j' into lazygit
        os.write(m_fd, b"j")
        buf, ok = read_until(m_fd, lambda b: b"MOVED-DOWN" in b, timeout=3.0)
        assert ok, "key 'j' did not reach floating lazygit"

        # Trigger edit-back ('e'): hides float, reloads a.lua, opens b.lua at line 3
        os.write(m_fd, b"e")
        buf, ok = read_until(m_fd, lambda b: b"b3_target" in b, timeout=4.0)
        assert ok, f"edit-back did not open b.lua: {buf[-1000:]!r}"

        # Check vis state via :dump-state
        os.write(m_fd, b":dump-state\r")
        deadline = time.time() + 2.0
        while time.time() < deadline and not os.path.exists(state_log):
            time.sleep(0.05)
        with open(state_log) as f:
            st = f.read().strip()
        assert st.endswith("/b.lua|3|false|b1"), f"unexpected vis state after edit-back: {st!r}"

        # Re-open warm float with <Space>gg: must reuse the SAME lazygit process!
        os.write(m_fd, b" gg")
        buf, ok = read_until(m_fd, lambda b: b"MOVED-DOWN" in b, timeout=3.0, buf=b"")
        assert ok, "warm toggle did not restore existing lazygit screen"
        with open(pid_log) as pf:
            pids = [int(x) for x in pf.read().split() if x.strip()]
        assert len(pids) == 1, f"expected 1 warm lazygit PID, got {pids}"
        lg_pid = pids[0]

        # Hide with <C-g>, then quit vis directly to verify ZERO leaked helper/child on :q!
        os.write(m_fd, b"\x07")
        time.sleep(0.2)
        os.write(m_fd, b":q!\r")
        read_until(m_fd, lambda _: proc.poll() is not None, timeout=4.0)
        proc.wait(timeout=1.0)
        assert proc.returncode == 0, f"vis exit code {proc.returncode}"
        assert wait_dead(lg_pid, timeout=2.0), f"lazygit PID {lg_pid} leaked after vis quit!"

        # Check LG_CONFIG_FILE was set and contained our generated override YAML path
        with open(cfg_log) as cf:
            cfg = cf.read().strip()
        assert "override-float.yml" in cfg, f"unexpected LG_CONFIG_FILE: {cfg!r}"
        # Verify temp dir was cleaned up on vis QUIT
        override_path = cfg.split(",")[-1]
        assert not os.path.exists(os.path.dirname(override_path)), "temp dir leaked after QUIT!"

    run_vis_pty(visrc_body, repo, a_file, fake_lg_script, test_float_steps)
print("  OK")

# ---------------------------------------------------------------------------
# 4. Live vis E2E test: stock vis fullscreen mode (args, reload, edit-back, zero leak)
# ---------------------------------------------------------------------------
print("[4/6] Testing live vis stock fullscreen mode (root, -f, --line-range, --blame, reload, edit-back)...")
with tempfile.TemporaryDirectory(prefix="vis-lg-repo-stock-") as repo:
    subprocess.run(["git", "init", "-q", repo], check=True)
    a_file = os.path.join(repo, "a.lua")
    b_file = os.path.join(repo, "b.lua")
    with open(a_file, "w") as f:
        f.write("old1\nold2\nold3\nold4\n")
    with open(b_file, "w") as f:
        f.write("x1\nx2\nx3_stock\n")

    invocations_log = os.path.join(repo, ".lg_calls")
    state_log = os.path.join(repo, ".vis_state")

    fake_lg_script = f"""#!/usr/bin/env python3
import os, sys

if len(sys.argv) > 1 and sys.argv[1] == "-cd":
    print({repo!r})
    sys.exit(0)

args = sys.argv[1:]
with open({invocations_log!r}, "a") as lf:
    lf.write(os.getcwd() + " || " + " ".join(args) + " || " + os.environ.get("LG_CONFIG_FILE", "") + "\\n")

if not args:
    # First call (<Space>gg): modify a.lua on disk to verify reload
    with open({a_file!r}, "w") as af:
        af.write("new1\\nnew2\\nnew3\\nnew4\\n")
elif args[0] == "log":
    # On <Space>gl: simulate pressing 'e' via VIS_LAZYGIT_EDIT_FILE
    ef = os.environ.get("VIS_LAZYGIT_EDIT_FILE")
    if ef:
        with open(ef, "w") as fp:
            fp.write("3\\tb.lua\\n")
"""

    visrc_body = f"""
package.path = {ROOT!r} .. "/?.lua;" .. package.path
require("vis")
local lg = require("init")
lg.mode = "fullscreen"

vis:command_register("dump-state", function()
  local win = vis.win
  local f = assert(io.open({state_log!r}, "w"))
  f:write(string.format("%s|%d|%s\\n",
    win.file.path or "", win.selection.line, win.file.lines[1] or ""))
  f:close()
  return true
end)
"""

    def test_stock_steps(td, m_fd, proc):
        buf, ok = read_until(m_fd, lambda b: b"old1" in b, timeout=4.0)
        assert ok, "vis did not render a.lua"

        # <Space>gg -> reloads a.lua from disk ("new1")
        os.write(m_fd, b" gg")
        buf, ok = read_until(m_fd, lambda b: b"new1" in b, timeout=4.0)
        assert ok, f"stock mode did not reload modified a.lua: {buf[-800:]!r}"

        # Visual select lines 2..3 and press <Space>gf -> --line-range 2,3
        os.write(m_fd, b"2GVj gf")
        time.sleep(0.3)

        # Blame current line (<Space>gb)
        os.write(m_fd, b"3G gb")
        time.sleep(0.3)

        # Log (<Space>gl) -> triggers stock edit-back to b.lua:3
        os.write(m_fd, b" gl")
        buf, ok = read_until(m_fd, lambda b: b"x3_stock" in b, timeout=4.0)
        assert ok, f"stock edit-back did not open b.lua: {buf[-800:]!r}"

        os.write(m_fd, b":dump-state\r")
        deadline = time.time() + 2.0
        while time.time() < deadline and not os.path.exists(state_log):
            time.sleep(0.05)
        with open(state_log) as f:
            st = f.read().strip()
        assert st.endswith("/b.lua|3|x1"), f"unexpected stock edit-back state: {st!r}"

        os.write(m_fd, b":q!\r")
        proc.wait(timeout=4.0)
        assert proc.returncode == 0

        with open(invocations_log) as lf:
            calls = [line.strip() for line in lf if line.strip()]
        assert len(calls) == 4, f"expected 4 lazygit calls, got {calls}"
        assert f"{repo} ||  || " in calls[0] and "override-stock.yml" in calls[0], f"bad gg call: {calls[0]}"
        assert f"-f {a_file} --line-range 2,3" in calls[1], f"bad visual gf call: {calls[1]}"
        assert f"--blame {a_file}:3" in calls[2], f"bad gb call: {calls[2]}"
        assert "|| log ||" in calls[3], f"bad gl call: {calls[3]}"

    run_vis_pty(visrc_body, repo, a_file, fake_lg_script, test_stock_steps)
print("  OK")

# ---------------------------------------------------------------------------
# 5. Crash safety test: SIGKILL on vis must still terminate helper + lazygit via PR_SET_PDEATHSIG
# ---------------------------------------------------------------------------
print("[5/6] Testing parent-death cleanup (SIGKILL vis leaves zero helper/lazygit processes)...")
with tempfile.TemporaryDirectory(prefix="vis-lg-repo-crash-") as repo:
    subprocess.run(["git", "init", "-q", repo], check=True)
    a_file = os.path.join(repo, "a.lua")
    with open(a_file, "w") as f:
        f.write("crash_test_buf\n")
    pid_log = os.path.join(repo, ".lg_crash_pid")
    fake_lg_script = f"""#!/usr/bin/env python3
import os, sys, time
if len(sys.argv) > 1 and sys.argv[1] == "-cd":
    print({repo!r})
    sys.exit(0)
with open({pid_log!r}, "w") as pf:
    pf.write(str(os.getpid()) + " " + str(os.getppid()))
sys.stdout.write("\\x1b[2J\\x1b[HREADY-CRASH-TEST")
sys.stdout.flush()
time.sleep(30)
"""
    visrc_body = f"""
package.path = {ROOT!r} .. "/?.lua;" .. package.path
require("vis")
local lg = require("init")
lg.mode = "float"
"""
    def test_crash_steps(td, m_fd, proc):
        buf, ok = read_until(m_fd, lambda b: b"crash_test_buf" in b, timeout=4.0)
        assert ok
        os.write(m_fd, b" gg")
        buf, ok = read_until(m_fd, lambda b: b"READY-CRASH-TEST" in b, timeout=4.0)
        assert ok
        with open(pid_log) as pf:
            lg_pid, helper_pid = [int(x) for x in pf.read().split()]
        assert pid_alive(lg_pid) and pid_alive(helper_pid)
        # Hard-kill ONLY vis itself (not the process group) to prove PR_SET_PDEATHSIG works!
        os.kill(proc.pid, signal.SIGKILL)
        proc.wait(timeout=2.0)
        assert wait_dead(helper_pid, timeout=2.0), f"helper {helper_pid} survived vis SIGKILL!"
        assert wait_dead(lg_pid, timeout=2.0), f"lazygit {lg_pid} survived vis SIGKILL!"

    run_vis_pty(visrc_body, repo, a_file, fake_lg_script, test_crash_steps)
print("  OK")

# ---------------------------------------------------------------------------
# 6. Real lazygit integration test (when lazygit is installed in PATH)
# ---------------------------------------------------------------------------
if shutil.which("lazygit"):
    print("[6/6] Testing real lazygit in float and fullscreen modes...")
    with tempfile.TemporaryDirectory(prefix="vis-lg-real-") as td:
        repo = os.path.join(td, "repo")
        os.makedirs(repo)
        subprocess.run(["git", "init", "-q", "-b", "main", repo], check=True)
        subprocess.run(["git", "-C", repo, "config", "user.name", "Test User"], check=True)
        subprocess.run(["git", "-C", repo, "config", "user.email", "test@example.com"], check=True)
        af, bf = os.path.join(repo, "alpha.lua"), os.path.join(repo, "beta.lua")
        with open(af, "w") as f: f.write("alpha_1\nalpha_2\n")
        with open(bf, "w") as f: f.write("beta_1\nbeta_2\n")
        subprocess.run(["git", "-C", repo, "add", "."], check=True)
        subprocess.run(["git", "-C", repo, "commit", "-q", "-m", "Initial commit"], check=True)
        with open(bf, "w") as f: f.write("beta_1\nbeta_changed\n")

        vis_cfg = os.path.join(td, "vis")
        os.makedirs(vis_cfg)
        lg_cfg = os.path.join(td, "lazygit")
        os.makedirs(lg_cfg)
        with open(os.path.join(lg_cfg, "config.yml"), "w") as f:
            f.write("disableStartupPopups: true\nnotARepository: quit\n")
        opened_log = os.path.join(td, "opened.txt")
        exit_log = os.path.join(td, "exits.txt")

        for mode in ("float", "fullscreen"):
            for pth in (opened_log, exit_log):
                if os.path.exists(pth): os.remove(pth)
            with open(os.path.join(vis_cfg, "visrc.lua"), "w") as f:
                f.write(f"""
package.path = {ROOT!r} .. "/?.lua;" .. package.path
require("vis")
local lg = require("init")
lg.mode = {mode!r}
vis.events.subscribe(vis.events.WIN_OPEN, function(w)
  if w.file and w.file.path then
    local fp = assert(io.open({opened_log!r}, "a"))
    fp:write(w.file.path .. "\\n")
    fp:close()
  end
end)
vis.events.subscribe(vis.events.PROCESS_RESPONSE, function(name, kind)
  if kind == "EXIT" or kind == "SIGNAL" then
    local fp = assert(io.open({exit_log!r}, "a"))
    fp:write(name .. "\\n")
    fp:close()
  end
end, 1)
""")
            m_fd, s_fd = pty.openpty()
            set_winsize(m_fd, 34, 118)
            env = os.environ.copy()
            env["TMPDIR"] = td
            env["XDG_CONFIG_HOME"] = td
            env["VIS_PATH"] = vis_cfg
            env["TERM"] = "xterm-256color"
            env.pop("TMUX", None)
            env.pop("LG_CONFIG_FILE", None)

            def make_ctty(fd=s_fd):
                os.setsid()
                fcntl.ioctl(fd, termios.TIOCSCTTY, 0)

            def exit_count():
                if not os.path.exists(exit_log): return 0
                return len([l for l in open(exit_log).read().splitlines() if l.strip()])

            proc = subprocess.Popen(
                ["vis", af], cwd=repo, stdin=s_fd, stdout=s_fd, stderr=s_fd,
                env=env, preexec_fn=make_ctty,
            )
            os.close(s_fd)
            try:
                _, ok = read_until(m_fd, lambda b: b"alpha_2" in b, timeout=4.0)
                assert ok
                os.write(m_fd, b" gg")
                _, ok = read_until(m_fd, lambda b: b"beta.lua" in b and b"Keybindings: ?" in b, timeout=6.0)
                assert ok, f"real lazygit ({mode}) failed to render"
                time.sleep(0.3)
                os.write(m_fd, b"e")
                deadline = time.time() + 5.0
                while time.time() < deadline:
                    read_until(m_fd, lambda _: False, timeout=0.1)
                    if os.path.exists(opened_log) and "beta.lua" in open(opened_log).read():
                        break
                assert os.path.exists(opened_log) and "beta.lua" in open(opened_log).read(), \
                    f"real lazygit ({mode}) edit-back failed"

                if mode == "float":
                    before_ex = exit_count()
                    os.write(m_fd, b" gg")
                    _, ok = read_until(m_fd, lambda b: b"Keybindings: ?" in b, timeout=4.0, buf=b"")
                    assert ok
                    os.write(m_fd, b"q")
                    deadline = time.time() + 4.0
                    while time.time() < deadline and exit_count() == before_ex:
                        read_until(m_fd, lambda _: False, timeout=0.1)
                    assert exit_count() > before_ex

                for keys in (b" gf", b" gb", b" gl"):
                    before_ex = exit_count()
                    os.write(m_fd, keys)
                    _, ok = read_until(m_fd, lambda b: b"Initial" in b and b"Keybindings" in b, timeout=6.0, buf=b"")
                    assert ok, f"real lazygit ({mode}) {keys!r} failed"
                    time.sleep(0.25)
                    os.write(m_fd, b"q")
                    if mode == "float":
                        deadline = time.time() + 4.0
                        while time.time() < deadline and exit_count() == before_ex:
                            read_until(m_fd, lambda _: False, timeout=0.1)
                        assert exit_count() > before_ex
                    else:
                        _, ok = read_until(m_fd, lambda b: b"beta.lua" in b and b"1, 1" in b, timeout=4.0, buf=b"")
                        assert ok

                os.write(m_fd, b":q!\r")
                read_until(m_fd, lambda _: proc.poll() is not None, timeout=4.0)
                proc.wait(timeout=1.0)
                assert proc.returncode == 0
            finally:
                kill_group(proc)
                os.close(m_fd)
    print("  OK")
else:
    print("[6/6] Skipping real lazygit test (lazygit not in PATH)")

print("All vis-lazygit tests passed.")
PY
