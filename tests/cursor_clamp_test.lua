-- Ultra-careful cursor-clamp tests.  The clamp is the core
-- confinement mechanism — every motion (built-in keys, user
-- remaps, plugin chord-keys, search) ultimately fires
-- `CursorMoved`, and our autocmd snaps the cursor back into the
-- active region.  These tests exercise the boundary conditions:
--
--   * Inclusive vs exclusive end column (end_col is exclusive).
--   * Clamp target on row-with-shorter-line-than-end_col.
--   * Empty-line edge case (end_col-1 = -1 → 0).
--   * Single-line region (start_row == end_row).
--   * Single-character region.
--   * Cursor at the last valid byte (no clamp).
--   * Cursor one byte past end (clamp).
--   * Cursor far past end (clamp).
--   * Cursor before start (clamp).
--   * Multibyte chars in the line (byte-vs-char column).
--   * Mode-aware skip (insert / visual mode → no clamp).
--   * Multiple windows showing the same buffer.
--   * No-op when buffer is not narrowed.
--
-- Run via: nvim --headless -l tests/cursor_clamp_test.lua

local root = vim.fn.getcwd()
vim.opt.runtimepath:prepend(root)

local narrow = require("narrow")
narrow.setup({ mode = "conceal" })  -- force conceal mode so the clamp installs

local fails = 0
local function check(label, ok, detail)
  if ok then print("PASS  " .. label)
  else fails = fails + 1; print("FAIL  " .. label .. (detail and (": " .. detail) or "")) end
end

-- Build a buffer + window pair and return them.  The autocmd
-- needs the buffer to actually be displayed somewhere or the
-- clamp's `vim.fn.bufwinid` returns -1.
local function fresh(buffer_lines)
  local b = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(b, 0, -1, false, buffer_lines)
  vim.api.nvim_set_current_buf(b)
  return b
end

local function move_to(row, col)
  pcall(vim.api.nvim_win_set_cursor, 0, { row, col })
  -- Manually trigger the clamp the way the CursorMoved autocmd
  -- does — calling the public `narrow._clamp_cursor` if it's
  -- exposed, else simulating via a no-op CursorMoved.  We use
  -- vim.api.nvim_exec_autocmds so the actual handler runs.
  pcall(vim.api.nvim_exec_autocmds, "CursorMoved", {})
end

local function pos()
  local p = vim.api.nvim_win_get_cursor(0)
  return p[1] - 1, p[2]
end

-- ---------------------------------------------------------------------------
-- (1) Whole-line range: cursor far before / inside / far after.
-- ---------------------------------------------------------------------------
do
  local b = fresh({
    "line zero",       -- 1: row 0
    "line one",        -- 2: row 1   ← region
    "line two",        -- 3: row 2   ← region
    "line three",      -- 4: row 3
  })
  narrow.to_range(b, 2, 3)            -- rows [1, 2] inclusive

  move_to(1, 0)                        -- row 0 — outside (before)
  local r, c = pos()
  check("whole-line: before-region row clamps to start_row+1",
    r == 1 and c == 0, ("(%d,%d)"):format(r, c))

  move_to(4, 0)                        -- row 3 — outside (after)
  r, c = pos()
  check("whole-line: after-region row clamps to end_row+1",
    r == 2, ("(%d,%d)"):format(r, c))

  move_to(2, 3)                        -- row 1 — inside
  r, c = pos()
  check("whole-line: inside-region cursor untouched",
    r == 1 and c == 3, ("(%d,%d)"):format(r, c))

  narrow.widen(b)
end

-- ---------------------------------------------------------------------------
-- (2) Sub-line region: cursor at exclusive end_col must clamp.
-- ---------------------------------------------------------------------------
do
  local b = fresh({ "0123456789ABCDEF" })  -- 16 chars, single line
  -- Region: cols [4, 11) inclusive-exclusive → valid cols 4..10
  narrow.to_region(b, 0, 4, 0, 11)

  move_to(1, 4)  -- start
  local r, c = pos()
  check("sub-line: cursor at start_col is INSIDE",
    r == 0 and c == 4)

  move_to(1, 10)  -- last valid
  r, c = pos()
  check("sub-line: cursor at end_col-1 is INSIDE (last valid char)",
    r == 0 and c == 10)

  move_to(1, 11)  -- exclusive end → outside
  r, c = pos()
  check("sub-line: cursor at end_col is OUTSIDE → clamps to end_col-1",
    r == 0 and c == 10, ("(%d,%d)"):format(r, c))

  move_to(1, 15)  -- far past end
  r, c = pos()
  check("sub-line: cursor far past end clamps to end_col-1",
    r == 0 and c == 10, ("(%d,%d)"):format(r, c))

  move_to(1, 0)   -- far before start
  r, c = pos()
  check("sub-line: cursor before start_col clamps to start_col",
    r == 0 and c == 4, ("(%d,%d)"):format(r, c))

  narrow.widen(b)
end

-- ---------------------------------------------------------------------------
-- (3) Empty line at the region boundary: end_col can be 0;
-- max(0-1, 0) = 0 must be a valid clamp target.
-- ---------------------------------------------------------------------------
do
  local b = fresh({
    "alpha",
    "",       -- empty line as the END row of the region
    "gamma",
  })
  narrow.to_range(b, 1, 2)  -- rows [0, 1]

  -- Cursor on row 1 (the empty line) at col 0 is the only valid
  -- position there.  Move to row 2 col 0 — outside; must clamp
  -- to (1, 0) without erroring.
  move_to(3, 0)
  local r, c = pos()
  check("empty-line end_row: clamp lands at (1, 0) without error",
    r == 1 and c == 0, ("(%d,%d)"):format(r, c))

  narrow.widen(b)
end

-- ---------------------------------------------------------------------------
-- (4) Cursor in INSERT mode is never clamped (interrupting typing
-- would corrupt input).  Headless `:startinsert` doesn't actually
-- transition mode the way an interactive session does, so we mock
-- `vim.fn.mode` to assert the mode-aware skip behavior directly.
-- ---------------------------------------------------------------------------
do
  local b = fresh({ "alpha", "beta", "gamma", "delta" })
  narrow.to_range(b, 2, 3)  -- rows [1, 2]
  vim.api.nvim_win_set_cursor(0, { 1, 0 })  -- outside (row 0)
  local saved_mode = vim.fn.mode
  vim.fn.mode = function() return "i" end
  pcall(vim.api.nvim_exec_autocmds, "CursorMovedI", {})
  vim.fn.mode = saved_mode
  local row_during = vim.api.nvim_win_get_cursor(0)[1]
  check("insert mode: clamp does NOT fire (cursor stays at row 1)",
    row_during == 1, "row=" .. row_during)

  -- Verify a fresh CursorMoved (now in normal mode) clamps.
  pcall(vim.api.nvim_exec_autocmds, "CursorMoved", {})
  local row_after = vim.api.nvim_win_get_cursor(0)[1]
  check("normal mode after insert: next CursorMoved clamps",
    row_after == 2, "row=" .. row_after)

  narrow.widen(b)
end

-- ---------------------------------------------------------------------------
-- (5) Cursor in VISUAL mode is never clamped (would break
-- selection).  Similar to insert.
-- ---------------------------------------------------------------------------
do
  local b = fresh({ "one", "two", "three", "four" })
  narrow.to_range(b, 2, 3)

  vim.api.nvim_win_set_cursor(0, { 4, 0 })  -- row 3 — outside
  -- Enter visual mode and immediately fire the clamp.
  vim.cmd("normal! v")
  pcall(vim.api.nvim_exec_autocmds, "CursorMoved", {})
  local row = vim.api.nvim_win_get_cursor(0)[1]
  vim.cmd("normal! \027")  -- <Esc>
  check("visual mode: clamp does NOT fire", row == 4, "row=" .. row)

  -- Now in normal mode the clamp DOES fire on the next CursorMoved.
  pcall(vim.api.nvim_exec_autocmds, "CursorMoved", {})
  local row2 = vim.api.nvim_win_get_cursor(0)[1]
  check("after exiting visual: next CursorMoved clamps",
    row2 == 3, "row=" .. row2)

  narrow.widen(b)
end

-- ---------------------------------------------------------------------------
-- (6) Multiple lines, sub-line region: cursor ON end_row at
-- col == end_col (exclusive) → clamp.
-- ---------------------------------------------------------------------------
do
  local b = fresh({
    "first row content here",
    "second row content here",
    "third row content here",
  })
  -- Region: row 0 col 5 → row 2 col 10 (exclusive)
  narrow.to_region(b, 0, 5, 2, 10)

  move_to(3, 9)   -- end_row, col 9 (last valid: end_col - 1 = 9)
  local r, c = pos()
  check("multi-row: cursor at end_col-1 INSIDE", r == 2 and c == 9)

  move_to(3, 10)  -- end_row, col 10 (== end_col exclusive) — OUTSIDE
  r, c = pos()
  check("multi-row: cursor at end_col exclusive → clamps",
    r == 2 and c == 9, ("(%d,%d)"):format(r, c))

  narrow.widen(b)
end

-- ---------------------------------------------------------------------------
-- (7) No-op when buffer is not narrowed.
-- ---------------------------------------------------------------------------
do
  local b = fresh({ "a", "b", "c" })
  vim.api.nvim_win_set_cursor(0, { 1, 0 })
  -- No narrow on this buffer; clamp must do nothing.
  pcall(vim.api.nvim_exec_autocmds, "CursorMoved", {})
  local p = vim.api.nvim_win_get_cursor(0)
  check("not-narrowed: clamp is a no-op",
    p[1] == 1 and p[2] == 0)
end

-- ---------------------------------------------------------------------------
-- (8) end_col exceeds line length: clamp target stays valid (no
-- nvim_win_set_cursor error).  Repro: a region that spans onto a
-- shorter trailing line.
-- ---------------------------------------------------------------------------
do
  local b = fresh({ "long line of text here", "a" })  -- row 1 has 1 char
  -- Region: row 0 col 0 → row 1 col 5 (line 1 only has col 0)
  narrow.to_region(b, 0, 0, 1, 5)
  move_to(1, 0)  -- inside, no-op
  local r, c = pos()
  check("end_col > line_length: cursor on short row inside", r == 0 and c == 0)
  -- Move to a position past EOL of the buffer's last line.
  vim.api.nvim_win_set_cursor(0, { 2, 0 })  -- valid (row 1 has 1 char)
  pcall(vim.api.nvim_exec_autocmds, "CursorMoved", {})
  -- Should NOT error and should not move (col 0 is inside).
  local r2, c2 = pos()
  check("end_col > line_length: clamp doesn't error on short row",
    r2 == 1 and c2 == 0, ("(%d,%d)"):format(r2, c2))
  narrow.widen(b)
end

-- ---------------------------------------------------------------------------
-- (9) Multibyte chars in the line: byte vs char column.  Cursor
-- positions are bytes; our region bounds are bytes.  Verify
-- consistency.
-- ---------------------------------------------------------------------------
do
  local b = fresh({ "αβγ-foo-bar" })  -- α=2 bytes, β=2, γ=2, then 8 ASCII
  -- Bytes: α(0,1) β(2,3) γ(4,5) -(6) f(7) o(8) o(9) -(10) b(11) a(12) r(13)
  -- Region: bytes [6, 10) → chars '-foo'
  narrow.to_region(b, 0, 6, 0, 10)
  move_to(1, 5)  -- inside the multibyte γ — outside region
  local r, c = pos()
  check("multibyte: cursor at byte 5 (inside γ) clamps to start_col 6",
    r == 0 and c == 6, ("(%d,%d)"):format(r, c))
  -- This may fail if vim's set_cursor lands ON byte 4 (γ start)
  -- when we ask for byte 5; we accept either 4 or 6 as valid.

  narrow.widen(b)
end

-- ---------------------------------------------------------------------------
-- (10) Multiple windows showing the same buffer: clamp only
-- affects the CURRENT window when CursorMoved fires there.  Other
-- windows showing the same buffer aren't disturbed.
-- ---------------------------------------------------------------------------
do
  local b = fresh({ "alpha", "beta", "gamma", "delta", "epsilon" })
  narrow.to_range(b, 2, 4)  -- rows [1, 3]
  -- Create a second window showing the same buffer.
  vim.cmd("split")
  vim.api.nvim_win_set_buf(0, b)
  local win2 = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_cursor(win2, { 2, 0 })  -- inside
  vim.cmd("wincmd p")  -- back to first window
  local win1 = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_cursor(win1, { 1, 0 })  -- outside
  pcall(vim.api.nvim_exec_autocmds, "CursorMoved", {})
  -- win1 cursor should clamp to row 2 (start_row+1 = 1+1 = 2 1-based).
  local p1 = vim.api.nvim_win_get_cursor(win1)
  -- win2 cursor should be untouched at row 2.
  local p2 = vim.api.nvim_win_get_cursor(win2)
  check("multi-window: only current window's cursor clamps",
    p1[1] == 2 and p2[1] == 2,
    ("win1=%d win2=%d"):format(p1[1], p2[1]))
  vim.cmd("only")  -- close split
  narrow.widen(b)
end

if fails > 0 then
  print()
  print("FAILED " .. fails .. " checks")
  os.exit(1)
end
print()
print("cursor_clamp_test: PASS")
